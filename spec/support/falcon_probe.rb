# frozen_string_literal: true

require 'json'
require_relative 'falcon_observers'

# Sends a burst of concurrent requests to a FalconServer and measures it from outside: the burst's wall time, the
# latency of a stream of /ping requests (no database) sent one after another while the burst runs, and the server's
# physical connection count (from the database server) and pool counters (from /_stats), sampled throughout.
class FalconProbe
  PING_INTERVAL = 0.01
  SAMPLE_INTERVAL = 0.02

  # A GET, or a POST of its JSON body.
  Request = Struct.new(:path, :body)
  Response = Struct.new(:status, :headers, :body, :duration)

  Result = Struct.new(:responses, :wall, :pings, :connections, :stats, :final_stats, keyword_init: true) do
    def ping_median
      pings.sort[(pings.size - 1) / 2]
    end

    def ping_p95
      sorted = pings.sort
      sorted[((sorted.size - 1) * 0.95).ceil]
    end

    def peak_connections
      connections.max
    end

    def peak_raw_waiting
      stats.map { |stat| stat.dig(:raw, :waiting).to_i }.max
    end

    def summary
      format('wall %<wall>.3fs, ping median %<median>.1fms, p95 %<p95>.1fms (max %<max>.1fms, n=%<n>d), ' \
             'peak connections %<peak>s, peak raw waiting %<waiting>s, adapters %<adapters>s',
             wall:, median: ping_median * 1000, p95: ping_p95 * 1000, max: pings.max * 1000, n: pings.size,
             peak: peak_connections.inspect, waiting: peak_raw_waiting, adapters: final_stats[:connections])
    end
  end

  def self.get(path)
    Request.new(path, nil)
  end

  def self.graphql(schema, query)
    Request.new("/graphql/#{schema}", JSON.generate(query:))
  end

  def initialize(server, adapter: ENV.fetch('DATABASE_ADAPTER', 'sqlite3'))
    @server = server
    @observer_class = FalconObservers.for(adapter)
  end

  def run(requests)
    require 'async'
    require 'async/http'

    Sync do |task|
      endpoint = Async::HTTP::Endpoint.parse(@server.url)
      # The pings and samples get clients of their own, so they never queue behind the burst's connections.
      clients = [requests.size, 1, 1].map { |concurrency| Async::HTTP::Client.new(endpoint, concurrency:) }
      run_with(task, *clients, requests)
    ensure
      clients&.each(&:close)
    end
  end

  # The pool's counters once every lease is back, or after 2s if one never comes back.
  def settled_stats(client)
    deadline = monotonic + 2
    loop do
      stat = stats(client)
      return stat if (stat[:busy].zero? && stat.dig(:raw, :busy).to_i.zero?) || monotonic > deadline

      sleep SAMPLE_INTERVAL
    end
  end

private

  def run_with(task, client, ping_client, sample_client, requests)
    pings = []
    connections = []
    stats = []
    sampler = task.async { sample_forever(sample_client, connections, stats) }
    pinger = task.async { ping_forever(ping_client, pings) }

    started = monotonic
    responses = requests.map { |request| task.async { perform(client, request) } }.map(&:wait)
    wall = monotonic - started

    [pinger, sampler].each(&:stop)
    Result.new(responses:, wall:, pings:, connections:, stats:, final_stats: settled_stats(sample_client))
  end

  def perform(client, request)
    started = monotonic
    if request.body
      response = client.post(request.path, [%w[content-type application/json]], [request.body])
    else
      response = client.get(request.path)
    end
    body = response.read
    Response.new(response.status, response.headers.to_h, body, monotonic - started)
  ensure
    response&.close
  end

  def ping_forever(client, pings)
    loop do
      response = perform(client, self.class.get('/ping'))
      raise "GET /ping returned #{response.status}" unless response.status == 200

      pings << response.duration
      sleep PING_INTERVAL
    end
  end

  def sample_forever(client, connections, stats)
    observer = @observer_class&.new
    loop do
      stats << stats(client)
      connections << observer.connections if observer
      sleep SAMPLE_INTERVAL
    end
  ensure
    observer&.close
  end

  def stats(client)
    response = perform(client, self.class.get('/_stats'))
    raise "GET /_stats returned #{response.status}: #{response.body}" unless response.status == 200

    JSON.parse(response.body, symbolize_names: true)
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
