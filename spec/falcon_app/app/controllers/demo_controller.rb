# frozen_string_literal: true

# The endpoints the Falcon specs drive. Since Rails 7.2 a model query borrows a connection only for that query, so
# the endpoints that query lease one for the whole request, as an app calling `ActiveRecord::Base.connection` does:
# the lease outlives each query, but a raw connection is attached only while one runs. The executor returns the
# lease when Falcon closes the response body.
class DemoController < ApplicationController
  SLOW_SECONDS = 0.2
  STREAM_EVENTS = 6
  STREAM_INTERVAL = 0.5

  before_action :lease_connection, except: :slow

  # A query, an outbound HTTP call back into this server, then a different query (so the query cache cannot answer
  # it).
  def work
    names = FalconItem.order(:id).pluck(:name)
    slow = fetch_slow
    count = FalconItem.count

    render json: { names:, slow:, count: }
  end

  def slow
    sleep SLOW_SECONDS
    render plain: 'slow'
  end

  # Queries once, then streams server-sent events without touching the database.
  def stream
    count = FalconItem.count

    response.headers['Content-Type'] = 'text/event-stream'
    response.headers['Cache-Control'] = 'no-cache'
    self.response_body = Enumerator.new do |events|
      STREAM_EVENTS.times do |index|
        sleep STREAM_INTERVAL
        events << "id: #{index}\ndata: #{count}\n\n"
      end
    end
  end

private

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
