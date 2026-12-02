# frozen_string_literal: true

require 'json'

# Drives a FalconServer: opens long-lived SSE streams, runs a burst of /work requests while they stream, and samples
# the server's physical connection count every 50ms throughout, from outside the server's request path.
class FalconLoad
  STREAMS = 100
  WORK_REQUESTS = 300
  SAMPLE_INTERVAL = 0.05
  STREAM_EVENTS = 6
  # The app's PostgreSQL application_name (spec/falcon_app/config/database.yml).
  APPLICATION_NAME = 'async_connection_pool_falcon'

  Result = Struct.new(:work, :streams, :samples, :idle_samples, :idle_finished_at, :work_finished_at,
                      :final_stats, keyword_init: true)
  Stream = Struct.new(:status, :events, :opened_at, :first_event_at, :closed_at, keyword_init: true)
  Sample = Struct.new(:at, :connections, :stats, keyword_init: true)

  def initialize(server, adapter: ENV.fetch('DATABASE_ADAPTER', 'sqlite3'))
    @server = server
    @adapter = adapter
  end

  def run
    require 'async'
    require 'async/http'

    Sync do |task|
      # Opens the connections concurrently, as separate clients would, rather than one at a time.
      client = Async::HTTP::Client.new(Async::HTTP::Endpoint.parse(@server.url), concurrency: STREAMS + WORK_REQUESTS)
      run_with(task, client)
    ensure
      client&.close
    end
  end

  def postgresql?
    @adapter == 'postgresql'
  end

private

  def run_with(task, client)
    samples = []
    sampler = task.async { sample_forever(client, samples) }

    @streams_open = Async::Condition.new
    @opened = 0
    stream_tasks = Array.new(STREAMS) { task.async { read_stream(client) } }
    task.with_timeout(30) { @streams_open.wait while @opened < STREAMS }

    work = Array.new(WORK_REQUESTS) { task.async { request(client, '/work') } }.map(&:wait)
    work_finished_at = monotonic

    idle_samples = sample_idle(client)
    idle_finished_at = monotonic
    streams = stream_tasks.map(&:wait)
    sampler.stop

    Result.new(work:, streams:, samples:, idle_samples:, idle_finished_at:, work_finished_at:,
               final_stats: settled_stats(client))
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

  def request(client, path)
    response = client.get(path)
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

  def sample_forever(client, samples)
    observer = pg_observer if postgresql?
    loop do
      stat = stats(client)
      connections = observer ? pg_connections(observer) : stat.dig(:raw, :connections) || stat[:connections]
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

  def pg_observer
    require 'pg'

    PG.connect(host: ENV.fetch('DATABASE_HOST', 'localhost'), port: ENV.fetch('DATABASE_PORT', 5432),
               user: ENV.fetch('DATABASE_USERNAME', nil), password: ENV.fetch('DATABASE_PASSWORD', nil),
               dbname: ENV.fetch('DATABASE', 'async_connection_pool_test'),
               application_name: "#{APPLICATION_NAME}_observer")
  end

  def pg_connections(observer)
    observer.exec_params('SELECT count(*) FROM pg_stat_activity WHERE application_name = $1',
                         [APPLICATION_NAME]).getvalue(0, 0).to_i
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
