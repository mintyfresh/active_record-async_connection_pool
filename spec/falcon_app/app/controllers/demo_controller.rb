# frozen_string_literal: true

# The endpoints the Falcon specs drive. Since Rails 7.2 a model query borrows a connection only for that query, so
# most endpoints that query lease one for the whole request, as an app calling `ActiveRecord::Base.connection` does:
# the lease outlives each query, but a raw connection is attached only while one runs. The executor returns the
# lease when Falcon closes the response body. /work_unleased takes Rails' own per-query path instead.
class DemoController < ApplicationController
  SLOW_SECONDS = 0.2
  STREAM_EVENTS = 6
  STREAM_INTERVAL = 0.5
  # How long a finished stream waits to be released before closing anyway.
  STREAM_HOLD_LIMIT = 60

  @streams_released = false

  class << self
    attr_accessor :streams_released
  end

  before_action :lease_connection, except: %i[slow work_unleased ping release_streams]

  # A query, an outbound HTTP call back into this server, then a different query (so the query cache cannot answer
  # it).
  def work
    names = FalconItem.order(:id).pluck(:name)
    slow = fetch_slow
    count = FalconItem.count

    render json: { names:, slow:, count: }
  end

  # The same work, with each query borrowing a connection only while it runs.
  def work_unleased
    work
  end

  def slow
    sleep SLOW_SECONDS
    render plain: 'slow'
  end

  # No database: its latency shows whether the reactor is free while other requests' queries run.
  def ping
    render plain: 'pong'
  end

  # Lets the open streams close, once the spec has finished observing them.
  def release_streams
    self.class.streams_released = true
    head :no_content
  end

  # Queries once, then streams server-sent events without touching the database, and stays open until released.
  def stream
    count = FalconItem.count

    response.headers['Content-Type'] = 'text/event-stream'
    response.headers['Cache-Control'] = 'no-cache'
    self.response_body = Enumerator.new do |events|
      STREAM_EVENTS.times do |index|
        sleep STREAM_INTERVAL
        events << "id: #{index}\ndata: #{count}\n\n"
      end
      hold_open
    end
  end

private

  def hold_open
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STREAM_HOLD_LIMIT
    sleep 0.05 until self.class.streams_released || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  def lease_connection
    ActiveRecord::Base.lease_connection
  end

  def fetch_slow
    internet = Async::HTTP::Internet.new
    response = internet.get("#{request.base_url}/slow")
    response.read
  ensure
    internet&.close
  end
end
