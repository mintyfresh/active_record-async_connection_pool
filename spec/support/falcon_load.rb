# frozen_string_literal: true

require 'json'
require_relative 'falcon_observers'

# Drives a FalconServer: opens long-lived SSE streams, runs a burst of /work and /work_unleased requests while they
# stream, and samples the server's physical connection count every 50ms throughout, from outside the server's request
# path.
class FalconLoad
  STREAMS = 100
  WORK_REQUESTS = 300
  UNLEASED_WORK_REQUESTS = 100
  SAMPLE_INTERVAL = 0.05
  STREAM_EVENTS = 6

  Result = Struct.new(:work, :unleased_work, :streams, :samples, :idle_samples, :idle_finished_at, :work_finished_at,
                      :final_stats, keyword_init: true)
  Stream = Struct.new(:status, :events, :opened_at, :first_event_at, :closed_at, keyword_init: true)
  Sample = Struct.new(:at, :connections, :stats, keyword_init: true)

  def initialize(server, adapter: ENV.fetch('DATABASE_ADAPTER', 'sqlite3'))
    @server = server
    @observer_class = FalconObservers.for(adapter)
  end

  def run
    require 'async'
    require 'async/http'

    Sync do |task|
      # Opens the connections concurrently, as separate clients would, rather than one at a time.
      concurrency = STREAMS + WORK_REQUESTS + UNLEASED_WORK_REQUESTS
      client = Async::HTTP::Client.new(Async::HTTP::Endpoint.parse(@server.url), concurrency:)
      run_with(task, client)
    ensure
      client&.close
    end
  end

private

  def run_with(task, client)
    samples = []
    sampler = task.async { sample_forever(client, samples) }

    @streams_open = Async::Condition.new
    @opened = 0
    stream_tasks = Array.new(STREAMS) { task.async { read_stream(client) } }
    task.with_timeout(30) { @streams_open.wait while @opened < STREAMS }

    work, unleased_work = burst(task, client)
    work_finished_at = monotonic

    idle_samples = sample_idle(client)
    idle_finished_at = monotonic
    # The streams stay open past the idle window, however long it took, until released here.
    request(client, '/release_streams', method: :post)
    streams = stream_tasks.map(&:wait)
    sampler.stop

    Result.new(work:, unleased_work:, streams:, samples:, idle_samples:, idle_finished_at:, work_finished_at:,
               final_stats: settled_stats(client))
  end

  # Sends the /work and /work_unleased requests all at once, and returns their responses.
  def burst(task, client)
    work = Array.new(WORK_REQUESTS) { task.async { request(client, '/work') } }
    unleased = Array.new(UNLEASED_WORK_REQUESTS) { task.async { request(client, '/work_unleased') } }
    [work.map(&:wait), unleased.map(&:wait)]
  end

  # Counts the stream as open once its response headers arrive, which the app sends after its query.
  def read_stream(client)
    response = client.get('/stream')
    stream = Stream.new(status: response.status, events: [], opened_at: monotonic)
    @opened += 1
    @streams_open.signal
    buffer = +''
    response.body&.each do |chunk|
      buffer << chunk
      while (index = buffer.index("\n\n"))
        stream.events << buffer.slice!(0, index + 2)
        stream.first_event_at ||= monotonic
      end
    end
    stream.closed_at = monotonic
    stream
  ensure
    response&.close
  end

  def request(client, path, method: :get)
    response = client.public_send(method, path)
    [response.status, response.read]
  ensure
    response&.close
  end

  def stats(client)
    status, body = request(client, '/_stats')
    raise "GET /_stats returned #{status}: #{body}" unless status == 200

    JSON.parse(body, symbolize_names: true)
  end

  # Samples while only the streams are open: the /work burst has finished and the streams are mid-way.
  def sample_idle(client)
    Array.new(5) do
      sleep SAMPLE_INTERVAL
      stats(client)
    end
  end

  # Counts connections with the adapter's server-side observer when it has one, otherwise from /_stats.
  def sample_forever(client, samples)
    observer = @observer_class&.new
    loop do
      stat = stats(client)
      connections = observer ? observer.connections : stat.dig(:raw, :connections) || stat[:connections]
      samples << Sample.new(at: monotonic, connections:, stats: stat)
      sleep SAMPLE_INTERVAL
    end
  ensure
    observer&.close
  end

  # The pool settles once Falcon has closed every response body, which completes its request's executor.
  def settled_stats(client)
    deadline = monotonic + 2
    loop do
      stat = stats(client)
      return stat if (stat[:busy].zero? && stat.dig(:raw, :busy).to_i.zero?) || monotonic > deadline

      sleep SAMPLE_INTERVAL
    end
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
