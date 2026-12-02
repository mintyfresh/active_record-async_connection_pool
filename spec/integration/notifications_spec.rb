# frozen_string_literal: true

require 'rails_helper'

RSpec.shared_examples 'raw pool notifications' do
  let(:raw_pool) { pool.raw_pool }
  let(:conn)     { pool.lease_connection }

  # The payloads of the named notification fired while the block runs.
  def payloads(name, &)
    found = []
    callback = -> (_name, _start, _finish, _id, payload) { found << payload }
    ActiveSupport::Notifications.subscribed(callback, "#{name}.active_record_async_connection_pool", &)
    found
  end

  it 'fires attach and detach around a statement', :aggregate_failures do
    attaches = payloads(:attach) { conn.select_value('SELECT 1') }
    detaches = payloads(:detach) { conn.select_value('SELECT 1') }

    expect(attaches).to contain_exactly(a_hash_including(connection: conn))
    expect(detaches).to contain_exactly(a_hash_including(connection: conn, closed: false))
  end

  it 'fires pin with an explicit reason' do
    pins = payloads(:pin) { conn.pin { conn.select_value('SELECT 1') } }

    expect(pins).to include(a_hash_including(reason: :explicit))
  end

  it 'fires pin with the raw_connection reason' do
    pins = payloads(:pin) { conn.raw_connection }

    expect(pins).to include(a_hash_including(reason: :raw_connection))
  end

  it 'spans pin { } with the pin event, from start to end', :aggregate_failures do
    events = []
    started = -> (name, _id, payload) { events << [:start, name, payload[:reason]] }
    finished = -> (name, _id, payload) { events << [:finish, name, payload[:reason]] }
    listener = Struct.new(:start, :finish) do
      def start(...) = self[:start].call(...)
      def finish(...) = self[:finish].call(...)
    end.new(started, finished)
    subscriber = ActiveSupport::Notifications.subscribe('pin.active_record_async_connection_pool', listener)
    conn.pin { events << [:inside] }

    expect(events).to eq([[:start, 'pin.active_record_async_connection_pool', :explicit], [:inside],
                          [:finish, 'pin.active_record_async_connection_pool', :explicit],])
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  it 'fires unpin with the reason when a lease pin is released', :aggregate_failures do
    conn.raw_connection
    unpins = payloads(:unpin) { pool.release_connection }

    expect(unpins).to contain_exactly(a_hash_including(reason: :raw_connection, connection: conn))
  end

  it 'fires unpin when an adapter with a lease pin is disconnected' do
    conn.raw_connection
    unpins = payloads(:unpin) { conn.disconnect! }

    expect(unpins).to contain_exactly(a_hash_including(reason: :raw_connection))
  end

  it 'fires no unpin for pin { }' do
    unpins = payloads(:unpin) { conn.pin { conn.select_value('SELECT 1') } }

    expect(unpins).to be_empty
  end

  it 'fires wait with the time spent waiting', :aggregate_failures do
    pinned  = Thread::Queue.new
    release = Thread::Queue.new
    holder  = Thread.new do
      pool.with_connection { |held| held.pin { (pinned << true) && release.pop } }
    end
    pinned.pop
    waits = payloads(:wait) do
      waiter = Thread.new { pool.with_connection { |other| other.select_value('SELECT 1') } }
      sleep 0.05
      release << true
      waiter.join
    ensure
      release << true
      holder.join
    end

    expect(waits.size).to be >= 1
    expect(waits.last[:wait_time]).to be_a(Float).and be > 0
  end

  it 'fires session_state with the statement and policy' do
    states = payloads(:session_state) { conn.execute(session_sql) }

    expect(states).to contain_exactly(a_hash_including(sql: session_sql, policy: :pin))
  end
end

RSpec.describe ActiveRecord::AsyncConnectionPool do
  context 'with SQLite', unless: ENV['DATABASE_ADAPTER'] == 'postgresql' do
    include_context 'with a raw pool database'

    let(:raw_pool_config) { { raw_pool: true, max_raw_connections: 1, checkout_timeout: 2 } }
    let(:session_sql)     { 'PRAGMA foreign_keys = ON' }

    it_behaves_like 'raw pool notifications'
  end

  context 'with PostgreSQL', :postgresql do
    include_context 'with a raw pool postgresql database'

    let(:raw_pool_config) { { raw_pool: true, max_raw_connections: 1, checkout_timeout: 2 } }
    let(:session_sql)     { 'SET application_name = notifications_spec' }

    it_behaves_like 'raw pool notifications'
  end

  context 'with MySQL through trilogy', :trilogy do
    include_context 'with a raw pool trilogy database'

    let(:raw_pool_config) { { raw_pool: true, max_raw_connections: 1, checkout_timeout: 2 } }
    let(:session_sql)     { 'SET @notifications_spec = 1' }

    it_behaves_like 'raw pool notifications'
  end
end
