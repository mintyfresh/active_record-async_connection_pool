# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ActiveRecord::AsyncConnectionPool::AdapterExtension do
  include_context 'with a raw pool database'

  let(:raw_pool) { pool.raw_pool }

  it 'exception from the driver mid-statement closes the entry when clean? is false', :aggregate_failures do
    allow(raw_pool.handler).to receive(:clean?).and_return(false)
    conn = pool.lease_connection
    allow(conn).to receive(:perform_query).and_raise(ActiveRecord::StatementInvalid, 'boom')

    expect { conn.execute('SELECT 1') }.to raise_error(ActiveRecord::StatementInvalid, 'boom')
    expect(conn).not_to be_attached
    expect(raw_pool.stat[:connections]).to eq(0)
  end

  it 'exception from the driver mid-statement returns the entry when clean? is true', :aggregate_failures do
    conn = pool.lease_connection
    expect { conn.execute('SELECT * FROM missing_table') }.to raise_error(ActiveRecord::StatementInvalid)

    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(connections: 1, idle: 1)
  end

  # ActiveRecord's own test of this stubs configure_connection on a new adapter, which then attaches a raw connection
  # another adapter configured; here the raw pool is empty, so the adapter builds one.
  it 'configure_connection failure closes the new raw connection and the next statement recovers',
     :aggregate_failures do
    conn = pool.lease_connection
    failures = [ActiveRecord::ConnectionFailed.new('Oops')]
    conn.singleton_class.define_method(:configure_connection) { (error = failures.pop) ? raise(error) : super() }

    expect { conn.execute('SELECT 1') }.to raise_error(ActiveRecord::ConnectionFailed, 'Oops')
    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(connections: 0)

    expect(conn.select_value('SELECT 1')).to eq(1)
    expect(raw_pool.stat).to include(connections: 1, idle: 1)
  end

  it 'interruption mid-statement removes the entry even when clean? is true', :aggregate_failures do
    interrupt = Class.new(Exception) # rubocop:disable Lint/InheritException
    conn = pool.lease_connection
    conn.execute('SELECT 1')
    allow(conn).to receive(:perform_query).and_raise(interrupt)

    expect { conn.execute('SELECT 1') }.to raise_error(interrupt)
    expect(conn).not_to be_attached
    expect(raw_pool.stat[:connections]).to eq(0)
  end

  it 'error mid-statement removes the entry when the handler says a statement is still running',
     :aggregate_failures do
    allow(raw_pool.handler).to receive(:in_flight?).and_return(true)
    conn = pool.lease_connection
    conn.execute('SELECT 1')
    allow(conn).to receive(:perform_query).and_raise(ActiveRecord::StatementInvalid, 'timeout')

    expect { conn.execute('SELECT 1') }.to raise_error(ActiveRecord::StatementInvalid, 'timeout')
    expect(raw_pool.stat[:connections]).to eq(0)
  end

  context 'when a statement inside a transaction is interrupted' do
    let(:interrupt) { Class.new(Exception) } # rubocop:disable Lint/InheritException
    let(:conn)      { pool.lease_connection.tap { |leased| leased.execute('SELECT 1') } }
    let(:attaches)  { [] }

    def counting_attaches(&)
      callback = -> (*) { attaches << true }
      ActiveSupport::Notifications.subscribed(callback, 'attach.active_record_async_connection_pool', &)
    end

    def interrupt_next_statement
      allow(conn).to receive(:perform_query).and_raise(interrupt)
    end

    it 'rolls back without attaching another raw connection', :aggregate_failures do
      conn
      counting_attaches do
        expect do
          conn.transaction do
            conn.execute('SELECT 1')
            conn.transaction(requires_new: true) do
              interrupt_next_statement
              conn.execute('SELECT 1')
            end
          end
        end.to raise_error(interrupt)
      end

      expect(attaches.size).to eq(1)
      expect(raw_pool.stat[:connections]).to eq(0)
      expect(conn.transaction_open?).to be(false)
      allow(conn).to receive(:perform_query).and_call_original
      expect(conn.select_value('SELECT 1')).to eq(1)
    end

    [false, true].each do |savepoint|
      it "refuses COMMIT once the interrupt is rescued#{' in a savepoint' if savepoint}", :aggregate_failures do
        conn.execute('CREATE TABLE t (id integer)')
        committed = false
        counting_attaches do
          expect do
            conn.transaction do
              conn.execute('INSERT INTO t VALUES (1)')
              conn.current_transaction.after_commit { committed = true }
              rescued = lambda do
                interrupt_next_statement
                conn.execute('SELECT 1')
              rescue interrupt
                allow(conn).to receive(:perform_query).and_call_original
              end
              savepoint ? conn.transaction(requires_new: true) { rescued.call } : rescued.call
            end
          end.to raise_error(ActiveRecord::ConnectionFailed, /transaction was lost/)
        end

        expect(attaches.size).to eq(1)
        expect(committed).to be(false)
        expect(pool.with_connection { |other| other.select_value('SELECT count(*) FROM t') }).to eq(0)
      end
    end

    it 'forgets a lost transaction when the lease ends', :aggregate_failures do
      conn.instance_variable_set(:@async_transaction_lost, true)
      conn.instance_variable_set(:@async_in_transaction, true)
      pool.release_connection

      expect(conn.instance_variable_get(:@async_transaction_lost)).to be(false)
      expect(conn.instance_variable_get(:@async_in_transaction)).to be(false)
    end

    it 'refuses further statements in the lost transaction', :aggregate_failures do
      expect do
        conn.transaction do
          conn.execute('SELECT 1')
          interrupt_next_statement
          begin
            conn.execute('SELECT 1')
          rescue interrupt
            nil
          end
          allow(conn).to receive(:perform_query).and_call_original
          conn.execute('SELECT 1')
        end
      end.to raise_error(ActiveRecord::ConnectionFailed, /transaction was lost/)

      expect(conn.transaction_open?).to be(false)
      expect(conn.select_value('SELECT 1')).to eq(1)
    end
  end

  it 'nested transactions detach only after the outermost commit', :aggregate_failures do
    conn = pool.lease_connection
    conn.transaction do
      conn.transaction do
        conn.execute('SELECT 1')
      end

      expect(conn).to be_attached
    end

    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(busy: 0, idle: 1)
  end

  it 'requires_new savepoint rollback keeps the connection attached', :aggregate_failures do
    conn = pool.lease_connection
    conn.transaction do
      conn.execute('SELECT 1')
      conn.transaction(requires_new: true) do
        conn.execute('SELECT 1')
        raise ActiveRecord::Rollback
      end

      expect(conn).to be_attached
      expect(conn.select_value('SELECT 1')).to eq(1)
    end

    expect(conn).not_to be_attached
  end

  it 'exception in a transaction block rolls back and detaches', :aggregate_failures do
    conn = pool.lease_connection
    expect do
      conn.transaction do
        conn.execute('SELECT 1')
        raise 'oops'
      end
    end.to raise_error('oops')

    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(connections: 1, idle: 1)
  end

  it 'exception in after_commit callback still leaves the adapter detached', :aggregate_failures do
    conn = pool.lease_connection
    expect do
      conn.transaction do
        conn.execute('SELECT 1')
        conn.current_transaction.after_commit { raise 'callback failed' }
      end
    end.to raise_error('callback failed')

    expect(conn).not_to be_attached
    expect(raw_pool.stat).to include(busy: 0, idle: 1)
  end

  it 'with_connection non-sticky lease releases both adapter and raw on block exit', :aggregate_failures do
    adapter = nil
    pool.with_connection do |conn|
      adapter = conn
      conn.execute('SELECT 1')
    end

    expect(adapter).not_to be_attached
    expect(pool.stat[:busy]).to eq(0)
    expect(raw_pool.stat).to include(busy: 0, idle: 1)
  end
end
