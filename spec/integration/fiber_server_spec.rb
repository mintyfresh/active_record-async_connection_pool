# frozen_string_literal: true

require 'rails_helper'
require 'async'

# The headline behavior: many fibers or threads, each with its own adapter lease, share two physical connections.
RSpec.shared_context 'with a two-raw multiplexed pool' do
  let(:raw_pool_config) { { raw_pool: true, max_raw_connections: 2, pool: 1024, checkout_timeout: 10 } }
  let(:raw_pool)        { pool.raw_pool }
  let(:peak)            { { busy: 0, leased: 0, wait: 0.0 } }
  let(:completed)       { Concurrent::AtomicFixnum.new }
  let(:widget_class) do
    owner = pool
    Class.new(ApplicationRecord) do
      self.table_name = 'widgets'
      define_singleton_method(:connection_pool) { owner }
      define_singleton_method(:name) { 'Widget' }
    end
  end

  around(:each) do |example|
    isolation = ActiveSupport::IsolatedExecutionState.isolation_level
    executor  = ActiveRecord.async_query_executor
    ActiveSupport::IsolatedExecutionState.isolation_level = isolation_level
    ActiveRecord.async_query_executor = :global_thread_pool
    example.run
  ensure
    ActiveSupport::IsolatedExecutionState.isolation_level = isolation
    ActiveRecord.async_query_executor = executor
  end

  before(:each) do
    pool.with_connection do |conn|
      conn.create_table(:widgets, force: true) { |t| t.string :name } unless conn.table_exists?(:widgets)
      conn.execute('DELETE FROM widgets')
      conn.execute("INSERT INTO widgets (name) VALUES ('a'), ('b')")
    end
  end

  # Tracks the peak number of checked-out raws and the longest single wait, race-free, from the notifications.
  def observe
    mutex = Mutex.new
    subs  = [
      ActiveSupport::Notifications.subscribe('attach.active_record_async_connection_pool') do
        sample = { busy: raw_pool.stat[:busy], leased: pool.stat[:busy] }
        mutex.synchronize { peak.merge!(sample) { |_key, old, new| [old, new].max } }
      end,
      ActiveSupport::Notifications.subscribe('wait.active_record_async_connection_pool') do |event|
        sample = { wait: event.payload[:wait_time] }
        mutex.synchronize { peak.merge!(sample) { |_key, old, new| [old, new].max } }
      end,
    ]
    yield
  ensure
    subs.each { |sub| ActiveSupport::Notifications.unsubscribe(sub) }
  end

  def query_sleep_query
    conn = pool.lease_connection
    conn.select_value('SELECT 1')
    sleep 0.05
    conn.select_value('SELECT 1')
  ensure
    pool.release_connection
  end

  def elapsed(&block)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end
end

RSpec.shared_examples 'a multiplexed pool' do
  it 'loads rows with load_async' do
    names = Rails.application.executor.wrap { widget_class.all.load_async.map(&:name) }

    expect(names).to contain_exactly('a', 'b')
  end

  it 'leaves no leased or busy connections behind', :aggregate_failures do
    run_workers(20) { query_sleep_query }

    expect(completed.value).to eq(20)

    expect(raw_pool.stat[:busy]).to eq(0)
    expect(pool.stat[:busy]).to eq(0)
  end

  it 'serves concurrent workers from two raw connections', :aggregate_failures do
    time = elapsed { observe { run_workers(workers) { query_sleep_query } } }

    expect(time).to be < 2
    expect(completed.value).to eq(workers)
    expect(peak[:busy]).to be_between(1, 2)
    expect(peak[:leased]).to be > 2
    expect(peak[:wait]).to be < 1
    expect(raw_pool.stat[:busy]).to eq(0)
    expect(pool.stat[:busy]).to eq(0)
  end
end

RSpec.shared_examples 'an idle-fiber server' do
  it 'holds no raw connection while 100 leased fibers sleep', :aggregate_failures do
    asleep = 0
    busy_while_asleep = nil
    Async do |task|
      all_asleep = Async::Condition.new
      fibers = Array.new(100) do
        task.async do
          pool.lease_connection.select_value('SELECT 1')
          asleep += 1
          if asleep == 100
            busy_while_asleep = raw_pool.stat[:busy]
            all_asleep.signal
          end
          all_asleep.wait while busy_while_asleep.nil?
        ensure
          pool.release_connection
        end
      end
      task.with_timeout(20) { fibers.each(&:wait) }
    end

    expect(busy_while_asleep).to eq(0)
    expect(raw_pool.stat[:busy]).to eq(0)
    expect(pool.stat[:busy]).to eq(0)
  end
end

RSpec.shared_examples 'multiplexing under both isolation levels' do
  include_context 'with a two-raw multiplexed pool'

  context 'with fiber isolation' do
    let(:isolation_level) { :fiber }
    let(:workers)         { 200 }

    def run_workers(count, &block)
      Sync do |task|
        task.with_timeout(20) do
          Array.new(count) { task.async { yield.tap { completed.increment } } }.each(&:wait)
        end
      end
    end

    it_behaves_like 'a multiplexed pool'
    it_behaves_like 'an idle-fiber server'
  end

  context 'with thread isolation' do
    let(:isolation_level) { :thread }
    let(:workers)         { 10 }

    def run_workers(count, &block)
      Array.new(count) { Thread.new { yield.tap { completed.increment } } }.each(&:join)
    end

    it_behaves_like 'a multiplexed pool'
  end
end

RSpec.describe ActiveRecord::AsyncConnectionPool do
  context 'with SQLite', unless: ENV['DATABASE_ADAPTER'] == 'postgresql' do
    include_context 'with a raw pool database'

    it_behaves_like 'multiplexing under both isolation levels'
  end

  context 'with PostgreSQL', :postgresql do
    include_context 'with a raw pool postgresql database'

    it_behaves_like 'multiplexing under both isolation levels'
  end

  context 'with MySQL through trilogy', :trilogy do
    include_context 'with a raw pool trilogy database'

    it_behaves_like 'multiplexing under both isolation levels'
  end
end
