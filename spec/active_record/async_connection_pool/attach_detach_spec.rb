# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ActiveRecord::AsyncConnectionPool::AdapterExtension do
  include_context 'with a raw pool database'

  let(:raw_pool) { pool.raw_pool }

  # Runs the block in another thread with its own lease, and returns its value.
  def in_other_thread(&block)
    Thread.new do
      Thread.current.report_on_exception = false
      pool.with_connection(&block)
    end.value
  end

  it 'two leased adapters run queries alternately on one raw connection', :aggregate_failures do
    turns   = Array.new(2) { Thread::Queue.new }
    results = Array.new(2) { [] }
    conns   = []
    threads = Array.new(2) do |i|
      Thread.new do
        conns[i] = pool.lease_connection
        3.times do
          turns[i].pop
          results[i] << conns[i].select_value('SELECT 1')
          turns[1 - i] << true
        end
      ensure
        pool.release_connection
      end
    end
    turns[0] << true
    threads.each(&:join)

    expect(results).to eq([[1, 1, 1], [1, 1, 1]])
    expect(conns[0]).not_to equal(conns[1])
    expect(raw_pool.stat[:connections]).to eq(1)
  end

  it 'adapter is detached after a statement outside a transaction', :aggregate_failures do
    conn = pool.lease_connection
    conn.execute('SELECT 1')

    expect(conn).not_to be_attached
    expect(raw_of(conn)).to be_nil
    expect(raw_pool.stat[:idle]).to eq(1)
  end

  it 'names the pool in the raw connection timeout', :aggregate_failures do
    conn = pool.lease_connection
    conn.transaction do
      conn.execute('SELECT 1')
      error = begin
        in_other_thread { |other| other.execute('SELECT 1') }
      rescue ActiveRecord::ConnectionTimeoutError => error
        error
      end

      expect(error.message).to include('raw connection')
      expect(error.message).to include("database: #{pool.db_config.name}", 'role: writing', 'shard: default')
      expect(error.connection_pool).to equal(pool)
    end
  end

  it 'adapter stays attached for a materialized transaction', :aggregate_failures do
    conn = pool.lease_connection
    conn.transaction do
      conn.execute('SELECT 1')

      expect(conn).to be_attached
      expect { in_other_thread { |other| other.execute('SELECT 1') } }
        .to raise_error(ActiveRecord::ConnectionTimeoutError, /raw connection/)
    end

    expect(conn).not_to be_attached
    expect(in_other_thread { |other| other.select_value('SELECT 1') }).to eq(1)
  end

  it 'lazy transaction does not attach until first statement', :aggregate_failures do
    conn = pool.lease_connection
    conn.transaction do
      expect(conn).not_to be_attached
      expect(raw_pool.stat[:busy]).to eq(0)

      conn.execute('SELECT 1')
      expect(conn).to be_attached
    end
  end

  it 'rollback detaches after ROLLBACK' do
    conn   = pool.lease_connection
    events = []
    callback = lambda do |name, _start, _finish, _id, payload|
      events << (name == 'sql.active_record' ? payload[:sql] : name)
    end

    names = /\A(sql\.active_record|detach\.active_record_async_connection_pool)\z/
    ActiveSupport::Notifications.subscribed(callback, names) do
      conn.transaction do
        conn.execute('SELECT 1')
        raise ActiveRecord::Rollback
      end
    end

    expect(events.last(2)).to eq(['ROLLBACK TRANSACTION', 'detach.active_record_async_connection_pool'])
  end

  it 'raw_connection accessor pins until the lease is released', :aggregate_failures do
    conn = pool.lease_connection
    raw  = conn.raw_connection
    conn.execute('SELECT 1')

    expect(conn).to be_raw_pinned
    expect(raw_of(conn)).to equal(raw)
    expect(raw_pool.stat[:pinned]).to eq(1)

    pool.release_connection

    expect(conn).not_to be_raw_pinned
    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(busy: 0, pinned: 0)
  end

  it 'pin keeps the same raw connection across statements and releases after the block', :aggregate_failures do
    conn   = pool.lease_connection
    raws   = []
    events = []
    callback = -> (event) { events << event.payload }

    ActiveSupport::Notifications.subscribed(callback, 'pin.active_record_async_connection_pool') do
      conn.pin do
        2.times do
          conn.execute('SELECT 1')
          raws << raw_of(conn)
        end
        expect(conn).to be_raw_pinned
        expect(raw_pool.stat[:pinned]).to eq(1)
      end
    end

    expect(raws.uniq.size).to eq(1)
    expect(raws.first).not_to be_nil
    expect(events).to eq([{ reason: :explicit }])
    expect(conn).not_to be_raw_pinned
    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(idle: 1, pinned: 0)
  end

  it 'pool.pin yields a pinned connection' do
    expect(pool.pin { |conn| [conn.raw_pinned?, conn.attached?] }).to eq([true, true])
  end

  it 'pin_connection! pins until unpin_connection!', :aggregate_failures do
    pool.pin_connection!(false)
    conn = pool.lease_connection
    conn.execute('SELECT 1')

    expect(conn).to be_raw_pinned
    expect(conn).to be_attached

    pool.unpin_connection!

    expect(conn).not_to be_raw_pinned
    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(busy: 0, pinned: 0)
  end

  it 'connected? is true while detached', :aggregate_failures do
    conn = pool.lease_connection
    conn.execute('SELECT 1')

    expect(conn).not_to be_attached
    expect(conn).to be_connected
    expect(conn).to be_active
  end

  it 'disconnect! while attached removes the raw connection from the raw pool', :aggregate_failures do
    conn = pool.lease_connection
    conn.pin do
      conn.execute('SELECT 1')
      raw = raw_of(conn)
      conn.disconnect!

      expect(raw).to be_closed
      expect(conn).not_to be_attached
      expect(raw_pool.stat[:connections]).to eq(0)
    end

    expect(conn.select_value('SELECT 1')).to eq(1)
  end

  it 'reconnect during allow_retry replaces the raw entry', :aggregate_failures do
    conn = pool.lease_connection
    old_raw = new_raw = nil
    conn.pin do
      conn.execute('SELECT 1')
      old_raw = raw_of(conn)
      old_raw.close
      # sqlite3 2.x reports a closed database in words ActiveRecord 8.1 no longer maps to a connection error, so the
      # driver error is the one a dead network connection would raise.
      allow(conn).to receive(:perform_query).and_wrap_original do |original, raw, *args, **kwargs|
        raise ActiveRecord::ConnectionFailed, 'connection lost' if raw.closed?

        original.call(raw, *args, **kwargs)
      end

      conn.execute('SELECT 1', allow_retry: true)
      new_raw = raw_of(conn)
    end

    expect(new_raw).not_to be_nil
    expect(new_raw).not_to equal(old_raw)
    expect(new_raw).not_to be_closed
    expect(raw_pool.stat).to include(connections: 1, busy: 0, idle: 1)
    expect(conn.select_value('SELECT 1')).to eq(1)
  end

  it 'stat includes raw counts' do
    pool.with_connection { |conn| conn.execute('SELECT 1') }

    expect(pool.stat[:raw]).to eq(size: 1, connections: 1, busy: 0, idle: 1, waiting: 0, pinned: 0)
  end

  context 'with pool maintenance' do
    before(:each) { pool.with_connection { |conn| conn.execute('SELECT 1') } }

    it 'flush, keep_alive and retire_old_connections each maintain the raw pool for their own limit only',
       :aggregate_failures do
      allow(raw_pool).to receive(:maintain).and_call_original
      config = pool.db_config

      pool.reap
      expect(raw_pool).not_to have_received(:maintain)

      pool.flush
      expect(raw_pool).to have_received(:maintain).with(idle_timeout: config.idle_timeout, max_age: nil, keepalive: nil)

      pool.retire_old_connections
      expect(raw_pool).to have_received(:maintain).with(idle_timeout: nil, max_age: config.max_age, keepalive: nil)

      pool.keep_alive
      expect(raw_pool).to have_received(:maintain).with(idle_timeout: nil, max_age: nil, keepalive: config.keepalive)
      expect(raw_pool).to have_received(:maintain).exactly(3).times
    end

    it 'reap frees the raw connection of a dead thread whose adapter is removed', :aggregate_failures do
      Thread.new do
        conn = pool.lease_connection
        conn.lease_pin!(:raw_connection)
        raw_of(conn).close
      end.join
      expect(raw_pool.stat).to include(busy: 1, pinned: 1)

      pool.reap

      expect(raw_pool.stat).to include(connections: 0, busy: 0, pinned: 0)
      expect(pool.with_connection { |conn| conn.select_value('SELECT 1') }).to eq(1)
    end

    it 'flush! closes idle raw connections' do
      pool.flush!

      expect(raw_pool.stat[:connections]).to eq(0)
    end

    it 'disconnect! closes idle raw connections' do
      pool.disconnect!

      expect(raw_pool.stat[:connections]).to eq(0)
    end

    it 'recycle! closes idle raw connections, and attached ones once they detach', :aggregate_failures do
      conn = pool.lease_connection
      conn.transaction do
        conn.execute('SELECT 1')
        attached = conn.instance_variable_get(:@async_entry)
        pool.recycle!
        expect(raw_pool.stat).to include(connections: 1, busy: 1)
        expect(conn.instance_variable_get(:@async_entry)).to equal(attached)
      end

      expect(raw_pool.stat[:connections]).to eq(0)
      expect(conn.select_value('SELECT 1')).to eq(1)
      expect(raw_pool.stat).to include(connections: 1, idle: 1)
    end
  end

  describe 'preconnect' do
    let(:raw_pool_config) { super().merge(max_raw_connections: 3, min_connections: 2) }

    it 'opens raw connections up to min_connections', :aggregate_failures do
      pool.preconnect
      expect(raw_pool.stat).to include(connections: 2, idle: 2, busy: 0)

      pool.preconnect
      expect(raw_pool.stat).to include(connections: 2, idle: 2)
    end

    it 'counts the raw connections already open', :aggregate_failures do
      conn = pool.lease_connection
      conn.transaction do
        conn.execute('SELECT 1')
        pool.preconnect
        expect(raw_pool.stat).to include(connections: 2, idle: 1, busy: 1)
      end
    end

    it 'opens no more than the raw pool holds' do
      raw_pool_config[:min_connections] = 5
      pool.preconnect
      expect(raw_pool.stat).to include(connections: 3, idle: 3)
    end
  end

  it 'reconnect! while detached keeps a lazy transaction and attaches nothing', :aggregate_failures do
    conn = pool.lease_connection
    conn.transaction do
      conn.reconnect!(restore_transactions: true)

      expect(conn).not_to be_attached
      expect(conn).to be_transaction_open
    end
  end

  it 'reset! while detached attaches nothing', :aggregate_failures do
    conn = pool.lease_connection
    conn.execute('SELECT 1')
    conn.reset!

    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(busy: 0, idle: 1)
  end

  it 'reset! while attached replaces the raw connection and detaches after the pin', :aggregate_failures do
    conn = pool.lease_connection
    old_raw = new_raw = nil
    conn.pin do
      conn.execute('SELECT 1')
      old_raw = raw_of(conn)
      conn.reset!
      new_raw = raw_of(conn)
    end

    expect(old_raw).to be_closed
    expect(new_raw).not_to be_nil
    expect(new_raw).not_to equal(old_raw)
    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(connections: 1, busy: 0, idle: 1)
  end

  it 'sizes the adapter pool for many leases' do
    expect(pool.size).to eq(1024)
  end

  describe 'the adapter pool size warning' do
    let(:log) { StringIO.new }

    before(:each) { allow(ActiveRecord::Base).to receive(:logger).and_return(ActiveSupport::Logger.new(log)) }

    context 'with max_connections no larger than max_raw_connections' do
      let(:raw_pool_config) { super().merge(max_raw_connections: 5, max_connections: 5) }

      it 'is logged at boot, once' do
        pool.with_connection { |conn| conn.execute('SELECT 1') }

        expect(log.string.scan('has an adapter pool of 5').size).to eq(1)
        expect(log.string).to include('max_raw_connections (5)')
      end
    end

    context 'with a large adapter pool' do
      let(:raw_pool_config) { super().merge(max_raw_connections: 5, max_connections: 50) }

      it 'is not logged' do
        pool

        expect(log.string).to be_empty
      end
    end
  end

  context 'with two raw connections' do
    let(:raw_pool_config) { super().merge(max_raw_connections: 2) }

    it 'keeps prepared statements with the raw connection they were prepared on', :aggregate_failures do
      conn     = pool.lease_connection
      prepared = lambda do
        conn.pin do
          conn.select_all(Arel.sql('SELECT 1'), 'SQL', [], preparable: true)
          [raw_of(conn), conn.instance_variable_get(:@statements)['SELECT 1']]
        end
      end
      first_raw, first_statement = prepared.call

      held    = Thread::Queue.new
      release = Thread::Queue.new
      holder  = Thread.new do
        pool.with_connection do |other|
          other.pin do
            held << raw_of(other)
            release.pop
          end
        end
      end
      expect(held.pop).to equal(first_raw)

      second_raw, second_statement = prepared.call
      release << true
      holder.join

      expect(second_raw).not_to equal(first_raw)
      expect(second_statement).not_to equal(first_statement)
      expect(conn.instance_variable_get(:@statements)).to be_nil
    end
  end

  context 'without raw_pool' do
    let(:raw_pool_config) { { session_state: 'bogus' } }

    it 'raw_pool absent leaves stock behavior', :aggregate_failures do
      conn = pool.lease_connection
      conn.execute('SELECT 1')

      expect(pool.raw_pool).to be_nil
      expect(pool.stat).not_to have_key(:raw)
      expect(raw_of(conn)).not_to be_nil
      expect(pool.size).to eq(5)
    end
  end
end
