# frozen_string_literal: true

require 'spec_helper'
require_relative '../support/falcon_server'
require_relative '../support/falcon_probe'

module FalconQueries
  # Post::QUERY_SECONDS and Post::COUNT in the app (spec/falcon_app/app/models/post.rb).
  QUERY_SECONDS = 0.2
  POSTS = 50
  RAW_CONNECTIONS = 10
  LOOKUPS = 20
  # Generous for a loaded CI runner (few vCPUs that also host the database, and only ~36 pings in the shortest burst),
  # yet about half of what a stalled reactor shows (190-400ms with a query blocking the thread).
  PING_P95_LIMIT = QUERY_SECONDS / 2
  PING_MEDIAN_LIMIT = 0.05
  WALL_SLACK = 1.0
  SKIP = if ENV.fetch('DATABASE_ADAPTER', 'sqlite3') == 'sqlite3'
           'SQLite queries run in-process and block the thread (see README), so they cannot overlap or yield'
         end
end

# Plain Rails code under Falcon, with queries that are slow in the database: a `before_action` that runs
# `Post.find(params[:id])`, and a GraphQL endpoint with and without graphql-ruby's AsyncDataloader. Post's default
# scope sleeps QUERY_SECONDS server-side, and this server has RAW_CONNECTIONS raw connections. Each burst runs while a
# stream of /ping requests (no database) measures whether the reactor stalls.
# Excluded from the default run; run with `bin/rspec spec/falcon`.
RSpec.describe 'Falcon app server: slow queries and GraphQL', :falcon do # rubocop:disable RSpec/DescribeClass
  # rubocop:disable RSpec/BeforeAfterAll, RSpec/InstanceVariable
  before(:all) do
    @server = FalconServer.new(env: { 'MAX_RAW_CONNECTIONS' => FalconQueries::RAW_CONNECTIONS.to_s },
                               log_path: File.expand_path('../../tmp/falcon_queries_server.log', __dir__)).start
    @probe = FalconProbe.new(@server)
  end

  after(:all) { @server&.stop }

  after(:each) do |example|
    warn "Falcon server log (#{@server&.log_path}):\n#{@server&.log_tail}" if example.exception
  end

  let(:result) { @result }
  let(:query_seconds) { FalconQueries::QUERY_SECONDS }
  let(:raw_connections) { FalconQueries::RAW_CONNECTIONS }
  let(:lookups) { FalconQueries::LOOKUPS }
  let(:wall_slack) { FalconQueries::WALL_SLACK }

  # Runs a burst and reports its numbers, which the timing bounds below are checked against.
  def measure(label, requests)
    @probe.run(requests).tap { |result| RSpec.configuration.reporter.message("#{label}: #{result.summary}") }
  end
  # rubocop:enable RSpec/BeforeAfterAll, RSpec/InstanceVariable

  def bodies(result)
    result.responses.map { |response| [response.status, JSON.parse(response.body)] }
  end

  def post_json(id)
    { 'id' => id, 'title' => "post #{id}" }
  end

  def posts_query(ids)
    "{ posts(ids: #{ids.map(&:to_s)}) { id title } }"
  end

  def posts_data(ids)
    { 'data' => { 'posts' => ids.map { |id| post_json(id).merge('id' => id.to_s) } } }
  end

  shared_examples 'a reactor that keeps serving' do
    it 'keeps answering /ping quickly while the queries run' do
      expect(result.pings.size).to be >= 10
      expect(result.ping_median).to be < FalconQueries::PING_MEDIAN_LIMIT
      expect(result.ping_p95).to be < FalconQueries::PING_P95_LIMIT
    end

    it 'never opens more physical connections than the raw pool allows' do
      expect(result.connections).not_to be_empty, 'the connection sampler recorded no samples'
      expect(result.peak_connections).to be_between(1, raw_connections)
    end

    it 'returns every lease and raw connection afterwards' do
      expect(result.final_stats).to include(busy: 0, raw: include(busy: 0, waiting: 0))
    end
  end

  # rubocop:disable RSpec/BeforeAfterAll, RSpec/InstanceVariable
  describe "a before_action's Post.find, rendered as JSON", skip: FalconQueries::SKIP do
    let(:expected_wall) { FalconQueries::POSTS.fdiv(raw_connections).ceil * query_seconds }

    before(:all) do
      @single = measure('one find', [FalconProbe.get('/posts/1')])
      @result = measure("#{FalconQueries::POSTS} concurrent finds",
                        (1..FalconQueries::POSTS).map { |id| FalconProbe.get("/posts/#{id}") })
    end

    it_behaves_like 'a reactor that keeps serving'

    it 'is slow in the database: one find takes QUERY_SECONDS' do
      expect(@single.wall).to be_between(query_seconds, query_seconds + 0.5)
    end

    it 'answers every request with its post' do
      expect(bodies(result)).to eq((1..FalconQueries::POSTS).map { |id| [200, post_json(id)] })
    end

    # Each raw connection runs one query at a time, so ceil(N / R) rounds of QUERY_SECONDS is the floor, and fibers
    # queue for a raw connection; one query at a time would take N * QUERY_SECONDS.
    it 'runs the queries concurrently, RAW_CONNECTIONS at a time' do
      expect(result.wall).to be_between(expected_wall * 0.95, expected_wall + wall_slack)
      expect(result.peak_raw_waiting).to be_positive
      expect(result.peak_connections).to be > 2
    end
  end

  describe 'GraphQL with plain resolvers', skip: FalconQueries::SKIP do
    before(:all) do
      @result = measure("GraphQL plain, #{FalconQueries::LOOKUPS} lookups",
                        [FalconProbe.graphql('plain', posts_query(1..FalconQueries::LOOKUPS))])
    end

    it_behaves_like 'a reactor that keeps serving'

    it "answers with every post, looked up one after another in the request's fiber" do
      expect(bodies(result)).to eq([[200, posts_data(1..lookups)]])
      expect(result.wall).to be_between(lookups * query_seconds * 0.95, (lookups * query_seconds) + wall_slack)
    end
  end

  describe 'GraphQL with AsyncDataloader, a source per id', skip: FalconQueries::SKIP do
    let(:expected_wall) { lookups.fdiv(raw_connections).ceil * query_seconds }

    before(:all) do
      @result = measure("GraphQL dataloader, #{FalconQueries::LOOKUPS} lookups",
                        [FalconProbe.graphql('dataloader', posts_query(1..FalconQueries::LOOKUPS))])
    end

    it_behaves_like 'a reactor that keeps serving'

    it 'answers with every post, its lookups overlapping RAW_CONNECTIONS at a time' do
      expect(bodies(result)).to eq([[200, posts_data(1..lookups)]])
      expect(result.wall).to be_between(expected_wall * 0.95, expected_wall + wall_slack)
      expect(result.peak_raw_waiting).to be_positive
    end
  end
  # rubocop:enable RSpec/BeforeAfterAll, RSpec/InstanceVariable

  # Per-request Rails state: GraphqlController sets Current.request_tag = request.uuid (the X-Request-Id header), and
  # also passes the tag explicitly in the GraphQL context. Ten concurrent requests, so a leak between them would show.
  # These run on SQLite too: they don't depend on queries overlapping.
  describe 'Current attributes in GraphQL resolvers' do
    def tags(result)
      result.responses.map do |response|
        data = JSON.parse(response.body).fetch('data')
        [response.status, Array(response.headers.fetch('x-request-id')).first, data.except('post', 'posts')]
      end
    end

    it "are visible to plain resolvers, which run in the request's fiber" do
      query = '{ post(id: 1) { id } requestTag contextRequestTag }'
      result = measure('GraphQL plain, Current', Array.new(10) { FalconProbe.graphql('plain', query) })

      expect(tags(result)).to all(satisfy { |(status, request_id, data)|
        status == 200 && data == { 'requestTag' => request_id, 'contextRequestTag' => request_id }
      })
    end

    # AsyncDataloader runs every resolver, not just sources, in an Async task of its own (a new fiber), and
    # ActiveSupport::IsolatedExecutionState (:fiber) keeps Current per fiber, without inheritance.
    it 'are not visible in async dataloader resolvers or sources, which run in child fibers' do
      query = '{ post(id: 1) { id } requestTag contextRequestTag sourceRequestTag }'
      result = measure('GraphQL dataloader, Current', Array.new(10) { FalconProbe.graphql('dataloader', query) })

      expect(tags(result)).to all(satisfy { |(status, request_id, data)|
        status == 200 && data == { 'requestTag' => nil, 'contextRequestTag' => request_id, 'sourceRequestTag' => nil }
      })
    end

    it "releases every dataloader child fiber's lease and raw connection" do
      requests = Array.new(10) { |index| FalconProbe.graphql('dataloader', posts_query([index + 1, index + 2])) }
      result = measure('GraphQL dataloader, leases', requests)

      expect(result.responses.map(&:status).uniq).to eq([200])
      expect(result.final_stats).to include(busy: 0, dead: 0, raw: include(busy: 0, waiting: 0, pinned: 0))
      expect(result.final_stats.dig(:raw, :connections)).to be <= raw_connections
    end
  end
end
