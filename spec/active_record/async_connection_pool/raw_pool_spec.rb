# frozen_string_literal: true

require 'spec_helper'
require 'async'
require 'active_record'
require 'active_record/async_connection_pool'

RSpec.describe ActiveRecord::AsyncConnectionPool::RawPool do
  let(:handler) do
    Class.new do
      attr_reader :closed
      attr_accessor :healthy, :expirable

      def initialize
        @closed = []
        @healthy = true
        @expirable = true
      end

      def close(raw) = @closed << raw
      def close_entry(entry) = close(entry.raw)
      def healthy?(_raw) = healthy
      def expirable?(_entry) = expirable
    end.new
  end
  let(:size) { 2 }
  let(:timeout) { 0.2 }
  let(:pool) { described_class.new(handler:, size:, checkout_timeout: timeout) }
  let(:build) { -> { Object.new } }

  def checkout(*args) = pool.checkout(*args, &build)

  def wait_for_waiting(count)
    Timeout.timeout(2) { sleep 0.005 until pool.stat[:waiting] == count }
  end

  it 'yields once per new connection up to size' do
    yields = 0
    2.times { pool.checkout { (yields += 1) && Object.new } }
    expect(yields).to eq(2)
  end

  it 'reuses the entry on checkin then checkout without yielding' do
    entry = checkout
    pool.checkin(entry)
    expect(pool.checkout { raise 'should not build' }).to be(entry)
  end

  it 'ignores a checkin of an entry that is not checked out', :aggregate_failures do
    entry = checkout
    pool.checkin(entry)
    pool.checkin(entry)
    expect(pool.stat).to include(connections: 1, idle: 1, busy: 0)

    stranger = ActiveRecord::AsyncConnectionPool::RawEntry.new(Object.new)
    pool.checkin(stranger)
    expect(pool.stat).to include(connections: 1, idle: 1, busy: 0)
  end

  it 'does not hand an entry that is not checked out to a waiter', :aggregate_failures do
    first = checkout
    checkout
    stranger = ActiveRecord::AsyncConnectionPool::RawEntry.new(Object.new)
    result = nil
    thread = Thread.new { result = checkout(2) }
    wait_for_waiting(1)
    pool.checkin(stranger)
    expect(pool.stat[:waiting]).to eq(1)
    pool.checkin(first)
    thread.join
    expect(result).to be(first)
  end

  it 'hands the first checked-in entry to a third checkout on size 2' do
    first = checkout
    checkout
    result = nil
    thread = Thread.new { result = checkout(2) }
    wait_for_waiting(1)
    pool.checkin(first)
    thread.join
    expect(result).to be(first)
  end

  it 'serves waiters FIFO' do
    entries = Array.new(2) { checkout }
    received = []
    Async do |task|
      waiters = Array.new(3) do |i|
        task.async { received << [i, checkout(2)] }.tap { task.yield }
      end
      expect(pool.stat[:waiting]).to eq(3)
      pool.checkin(entries[0])
      pool.checkin(entries[1])
      task.yield
      pool.checkin(entries[0])
      waiters.each(&:wait)
    end
    expect(received.map(&:first)).to eq([0, 1, 2])
    expect(received.map(&:last)).to eq([entries[0], entries[1], entries[0]])
  end

  it 'yields to the fiber scheduler while waiting' do
    entries = Array.new(2) { checkout }
    ticks = 0
    Async do |task|
      blocked = task.async { checkout(2) }
      sibling = task.async { 5.times { sleep 0.01 and ticks += 1 } }
      sibling.wait
      expect(ticks).to eq(5)
      pool.checkin(entries.first)
      blocked.wait
    end
  end

  it 'raises ConnectionTimeoutError mentioning the raw connection on timeout' do
    2.times { checkout }
    expect { checkout(0.05) }.to raise_error(ActiveRecord::ConnectionTimeoutError, /raw connection/)
    expect(pool.stat[:waiting]).to eq(0)
  end

  it 'instruments waits' do
    2.times { checkout }
    payloads = []
    sub = ActiveSupport::Notifications.subscribe('wait.active_record_async_connection_pool') do |*, payload|
      payloads << payload
    end
    expect { checkout(0.02) }.to raise_error(ActiveRecord::ConnectionTimeoutError)
    expect(payloads.size).to eq(1)
    expect(payloads.first[:wait_time]).to be >= 0.02
  ensure
    ActiveSupport::Notifications.unsubscribe(sub)
  end

  it 'frees a slot for a waiter on remove' do
    first = checkout
    checkout
    result = nil
    thread = Thread.new { result = checkout(2) }
    wait_for_waiting(1)
    pool.remove(first)
    thread.join
    expect(result).not_to be(first)
    expect(handler.closed).to eq([first.raw])
    expect(pool.stat).to include(busy: 2, idle: 0)
  end

  it 'build failure frees the slot' do
    expect { pool.checkout { raise 'boom' } }.to raise_error('boom')
    expect(pool.stat).to include(busy: 0, idle: 0)
    expect(Array.new(2) { checkout }.size).to eq(2)
  end

  it 'build failure hands the slot to a waiter' do
    first = checkout
    checkout
    failing = Thread.new do
      Thread.current.report_on_exception = false
      pool.checkout(2) { raise 'boom' }
    end
    wait_for_waiting(1)
    second = Thread.new { checkout(2) }
    wait_for_waiting(2)
    pool.remove(first)
    expect { failing.value }.to raise_error('boom')
    expect(second.value).to be_a(ActiveRecord::AsyncConnectionPool::RawEntry)
    expect(pool.stat).to include(busy: 2, waiting: 0)
  end

  it 'does not lose an entry handed over as the waiter times out' do
    first = checkout
    checkout
    thread = Thread.new do
      checkout(0.05)
    rescue ActiveRecord::ConnectionTimeoutError
      nil
    end
    wait_for_waiting(1)
    sleep 0.049
    pool.checkin(first)
    got = thread.value
    # Either the waiter got the entry, or it timed out and the entry went idle: never lost.
    expect(pool.stat.values_at(:busy, :idle)).to eq(got ? [2, 0] : [1, 1])
  end

  it 'does not lose the entry when a waiting fiber is stopped' do
    entry = checkout(0.1)
    other = checkout
    Async do |task|
      waiter = task.async { checkout(5) }
      task.yield
      expect(pool.stat[:waiting]).to eq(1)
      waiter.stop
      pool.checkin(entry)
    end
    expect(pool.stat).to include(busy: 1, idle: 1, waiting: 0)
    expect(other).not_to be_nil
  end

  it 'does not exceed size on double remove with a waiter queued' do
    first = checkout
    checkout
    pool.remove(first)
    pool.remove(first)
    expect(handler.closed).to eq([first.raw])
    expect(pool.stat).to include(busy: 1)
    checkout
    expect { checkout(0.02) }.to raise_error(ActiveRecord::ConnectionTimeoutError)
  end

  it 'closes tainted entries on checkin instead of reusing them' do
    entry = checkout
    entry.taint!
    pool.checkin(entry)
    expect(handler.closed).to eq([entry.raw])
    expect(pool.stat).to include(busy: 0, idle: 0)
  end

  describe '#maintain' do
    it 'closes idle entries past idle_timeout and leaves busy ones' do
      busy = checkout
      idle = checkout
      pool.checkin(idle)
      sleep 0.03
      pool.maintain(idle_timeout: 0.01, max_age: nil, keepalive: nil)
      expect(handler.closed).to eq([idle.raw])
      expect(pool.stat).to include(busy: 1, idle: 0)
      expect(busy.raw).not_to be_nil
    end

    it 'retires idle entries older than max_age' do
      entry = checkout
      pool.checkin(entry)
      sleep 0.03
      pool.maintain(idle_timeout: nil, max_age: 0.01, keepalive: nil)
      expect(handler.closed).to eq([entry.raw])
    end

    it 'keeps entries the handler finds not expirable past idle_timeout and max_age, but still checks health' do
      entry = checkout
      pool.checkin(entry)
      handler.expirable = false
      sleep 0.03
      pool.maintain(idle_timeout: 0.01, max_age: 0.01, keepalive: nil)
      expect(handler.closed).to be_empty
      expect(pool.stat[:idle]).to eq(1)
      handler.healthy = false
      pool.maintain(idle_timeout: 0.01, max_age: 0.01, keepalive: 0.01)
      expect(handler.closed).to eq([entry.raw])
    end

    context 'with min_connections' do
      let(:pool) { described_class.new(handler:, size:, checkout_timeout: timeout, min_connections: 1) }

      it 'does not expire idle entries below it', :aggregate_failures do
        older = checkout
        newer = checkout
        pool.checkin(older)
        sleep 0.01
        pool.checkin(newer)
        sleep 0.03
        pool.maintain(idle_timeout: 0.01, max_age: 0.01, keepalive: nil)
        expect(handler.closed).to eq([older.raw])
        pool.maintain(idle_timeout: 0.01, max_age: 0.01, keepalive: nil)
        expect(handler.closed).to eq([older.raw])
        expect(pool.stat).to include(connections: 1, idle: 1)
      end

      it 'counts busy entries towards it' do
        checkout
        idle = checkout
        pool.checkin(idle)
        sleep 0.03
        pool.maintain(idle_timeout: 0.01, max_age: nil, keepalive: nil)
        expect(handler.closed).to eq([idle.raw])
      end

      it 'still closes unhealthy entries below it' do
        entry = checkout
        pool.checkin(entry)
        handler.healthy = false
        sleep 0.03
        pool.maintain(idle_timeout: nil, max_age: nil, keepalive: 0.01)
        expect(handler.closed).to eq([entry.raw])
      end

      it 'closes every idle entry for a non-positive idle_timeout, as flush! does' do
        entry = checkout
        pool.checkin(entry)
        pool.maintain(idle_timeout: -1, max_age: nil, keepalive: nil)
        expect(handler.closed).to eq([entry.raw])
      end
    end

    it 'keeps healthy keepalive candidates and closes unhealthy ones' do
      entry = checkout
      pool.checkin(entry)
      sleep 0.03
      pool.maintain(idle_timeout: nil, max_age: nil, keepalive: 0.01)
      expect(handler.closed).to be_empty
      expect(pool.stat[:idle]).to eq(1)
      handler.healthy = false
      pool.maintain(idle_timeout: nil, max_age: nil, keepalive: 0.01)
      expect(handler.closed).to eq([entry.raw])
      expect(pool.stat).to include(idle: 0, busy: 0)
    end
  end

  it 'reports stat counts' do
    expect(pool.stat).to eq(size: 2, connections: 0, busy: 0, idle: 0, waiting: 0, pinned: 0)
    first = checkout
    second = checkout
    second.pinned = true
    expect(pool.stat).to eq(size: 2, connections: 2, busy: 2, idle: 0, waiting: 0, pinned: 1)
    thread = Thread.new { checkout(2) }
    wait_for_waiting(1)
    pool.checkin(first)
    thread.join
    pool.checkin(second)
    expect(pool.stat).to eq(size: 2, connections: 2, busy: 1, idle: 1, waiting: 0, pinned: 0)
  end

  it 'closes idle entries on disconnect! and leaves busy ones' do
    busy = checkout
    idle = checkout
    pool.checkin(idle)
    pool.disconnect!
    expect(handler.closed).to eq([idle.raw])
    expect(pool.stat).to include(connections: 1, busy: 1, idle: 0)
    expect(busy).not_to be_nil
  end

  it 'closes idle entries on recycle!, and busy ones when they are checked in', :aggregate_failures do
    busy = checkout
    idle = checkout
    pool.checkin(idle)
    pool.recycle!
    expect(handler.closed).to eq([idle.raw])
    expect(pool.stat).to include(connections: 1, busy: 1)

    pool.checkin(busy)
    expect(handler.closed).to eq([idle.raw, busy.raw])
    expect(pool.stat).to include(connections: 0)
  end

  it 'does not retire entries built after recycle!' do
    pool.recycle!
    entry = checkout
    pool.checkin(entry)
    expect(handler.closed).to be_empty
    expect(pool.stat[:idle]).to eq(1)
  end

  it 'keeps an entry whose taint was cleared' do
    entry = checkout
    entry.taint!
    entry.clear_taint!
    pool.checkin(entry)
    expect(handler.closed).to be_empty
    expect(pool.stat[:idle]).to eq(1)
  end

  it 'never calls handler.close on discard!' do
    entry = checkout
    pool.checkin(checkout)
    pool.discard!
    expect(handler.closed).to be_empty
    expect(pool.stat).to include(busy: 0, idle: 0)
    expect(entry).not_to be_nil
  end
end
