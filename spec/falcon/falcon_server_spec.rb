# frozen_string_literal: true

require 'spec_helper'
require_relative '../support/falcon_server'
require_relative '../support/falcon_load'

# The gem under a real Falcon server and a real Rails request lifecycle (executor, query cache, streamed bodies):
# 100 open SSE streams and a burst of 300 requests, each holding an adapter lease, plus 100 that borrow one per query,
# share two raw connections.
# Excluded from the default run; run with `bin/rspec spec/falcon`.
RSpec.describe 'Falcon app server', :falcon do # rubocop:disable RSpec/DescribeClass
  # One server boot and one load run, which every example below inspects.
  # rubocop:disable RSpec/BeforeAfterAll, RSpec/InstanceVariable
  before(:all) do
    @server = FalconServer.new.start
    @result = FalconLoad.new(@server).run
  end

  after(:all) { @server&.stop }

  after(:each) do |example|
    warn "Falcon server log (#{FalconServer::LOG_PATH}):\n#{@server&.log_tail}" if example.exception
  end

  let(:result) { @result }
  # rubocop:enable RSpec/BeforeAfterAll, RSpec/InstanceVariable

  let(:expected_work) { { 'names' => %w[a b], 'slow' => 'slow', 'count' => 2 } }
  let(:expected_events) { Array.new(FalconLoad::STREAM_EVENTS) { |index| "id: #{index}\ndata: 2\n\n" } }

  it 'answers every concurrent /work request' do
    responses = result.work.map { |(status, body)| [status, status == 200 ? JSON.parse(body) : body] }

    expect(responses.tally).to eq([200, expected_work] => FalconLoad::WORK_REQUESTS)
  end

  it "answers every concurrent /work_unleased request, on Rails' per-query borrowing" do
    responses = result.unleased_work.map { |(status, body)| [status, status == 200 ? JSON.parse(body) : body] }

    expect(responses.tally).to eq([200, expected_work] => FalconLoad::UNLEASED_WORK_REQUESTS)
  end

  it 'keeps every stream open through the /work burst and delivers all its events' do
    expect(result.streams.map { |stream| [stream.status, stream.events] }.tally)
      .to eq([200, expected_events] => FalconLoad::STREAMS)
    expect(result.streams.map(&:closed_at).min).to be > result.work_finished_at
  end

  it 'streams events as they happen rather than buffering the body' do
    expect(result.streams.map { |stream| stream.first_event_at - stream.opened_at }.max).to be < 1.5
  end

  it 'never opens more than two physical connections' do
    connections = result.samples.map(&:connections)

    expect(connections.size).to be > 20
    expect(connections.max).to be_between(1, 2)
  end

  it 'holds no raw connection for idle streams, only their adapter leases' do
    stats = result.idle_samples

    expect(result.streams.map(&:closed_at).min).to be > result.idle_finished_at
    expect(stats.map { |stat| stat.dig(:raw, :busy) }.uniq).to eq([0])
    expect(stats.map { |stat| stat.fetch(:busy) }.min).to be >= FalconLoad::STREAMS
  end

  it 'leaks no lease or raw connection once everything closes' do
    expect(result.final_stats).to include(busy: 0, raw: include(busy: 0))
  end
end
