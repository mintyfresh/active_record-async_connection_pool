# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ActiveRecord::AsyncConnectionPool::SessionState do
  describe '.statements' do
    it 'splits on semicolons outside single quotes' do
      expect(described_class.statements("SELECT 'a;b'; SET x = 1")).to eq(["SELECT 'a;b'", 'SET x = 1'])
    end

    it 'keeps doubled single quotes inside the string' do
      expect(described_class.statements("SELECT 'it''s;'; SET x = 1")).to eq(["SELECT 'it''s;'", 'SET x = 1'])
    end

    it 'does not split inside double-quoted identifiers' do
      expect(described_class.statements('SELECT "a;""b" FROM t')).to eq(['SELECT "a;""b" FROM t'])
    end

    it 'strips leading line comments' do
      expect(described_class.statements("-- SET x\nSELECT 1")).to eq(['SELECT 1'])
    end

    it 'strips leading block comments, nested ones included' do
      expect(described_class.statements('/* a /* ; */ b */ SET x = 1; /* c */ SELECT 1'))
        .to eq(['SET x = 1', 'SELECT 1'])
    end

    it 'does not split inside comments' do
      expect(described_class.statements("SELECT 1 -- ; SET x = 1\n")).to eq(['SELECT 1 -- ; SET x = 1'])
    end

    it 'does not split inside dollar-quoted strings' do
      expect(described_class.statements('SELECT $$;$$')).to eq(['SELECT $$;$$'])
    end

    it 'does not split inside tagged dollar-quoted strings' do
      expect(described_class.statements('SELECT $fn$ $$; SET x $fn$; SET y = 1'))
        .to eq(['SELECT $fn$ $$; SET x $fn$', 'SET y = 1'])
    end

    it 'treats a dollar sign inside an identifier as part of it' do
      expect(described_class.statements('SELECT a$b$ FROM t; SET x = 1')).to eq(['SELECT a$b$ FROM t', 'SET x = 1'])
    end

    it 'treats positional parameters as plain text' do
      expect(described_class.statements('SELECT $1; SET x = $2')).to eq(['SELECT $1', 'SET x = $2'])
    end

    it 'drops empty statements' do
      expect(described_class.statements(" ; SELECT 1;;\n")).to eq(['SELECT 1'])
    end

    it 'keeps an unterminated string to the end' do
      expect(described_class.statements("SELECT 'a; SET x = 1")).to eq(["SELECT 'a; SET x = 1"])
    end
  end

  describe '.matches?' do
    it 'is false when the pattern only appears inside a string' do
      expect(described_class.matches?("SELECT 'SET x = 1'", [/SET /])).to be(false)
    end

    it 'is true when any statement starts with a pattern' do
      expect(described_class.matches?('SELECT 1; SET x = 1', [/SET /])).to be(true)
    end

    it 'is case-insensitive and anchored' do
      expect([described_class.matches?('set x = 1', [/SET /]), described_class.matches?('RESET x', [/SET /])])
        .to eq([true, false])
    end

    it 'accepts string patterns' do
      expect(described_class.matches?('/* c */ listen foo', ['LISTEN '])).to be(true)
    end

    it 'is true after a leading comment' do
      expect(described_class.matches?("-- note\nSET x = 1", [/SET /])).to be(true)
    end

    # Dialect syntax the scanner does not model must not hide a statement: a `;` it swallows still splits.
    {
      'a dollar sign in an identifier'            => 'SELECT a$b$ FROM t; SET x = 1',
      'a PostgreSQL escape string'                => "SELECT E'\\''; SET search_path = evil",
      'a MySQL backslash-escaped quote'           => "SELECT 'O\\'Brien'; SET @x = 1",
      'a backslash ending a standard string'      => "SELECT 'a\\'; SET x = 1'",
      'a block comment that does not nest'        => '/* /* */ SET x = 1',
      'a backquoted identifier with a quote'      => "SELECT `it's`; SET x = 1",
      'a bracketed identifier with a quote'       => "SELECT [it's]; SET x = 1",
      'a leading hash comment'                    => "# note\nSET x = 1",
      'a hash comment with a quote'               => "SELECT 1 # it's\n; SET x = 1",
      'a MySQL executed comment'                  => '/*!40101 SET x = 1 */',
      'arithmetic that looks like a line comment' => 'SELECT 1--1; SET x = 1',
    }.each do |description, sql|
      it "is true after #{description}" do
        expect(described_class.matches?(sql, [/SET /])).to be(true)
      end
    end
  end

  describe 'adapter detection' do
    include_context 'with a raw pool database'

    let(:raw_pool) { pool.raw_pool }
    let(:events)   { [] }
    let(:log)      { StringIO.new }
    let(:recorded) { [] }

    # Records every statement the driver receives. SQLite has no `SET`, so the driver runs a no-op in its place.
    let(:recorder) do
      recorded = self.recorded
      Module.new do
        define_method(:prepare) do |sql, *args, &block|
          recorded << sql
          super(sql.match?(/\ASET /i) ? 'SELECT 1' : sql, *args, &block)
        end

        define_method(:execute_batch2) do |sql, *args, &block|
          recorded << sql
          super(sql.gsub(/^SET [^;]*/i, 'SELECT 1'), *args, &block)
        end
      end
    end

    # A handler that treats `SET` as session state.
    let(:stub_handler) do
      recorder = self.recorder
      Module.new do
        define_method(:session_state_statement?) do |sql|
          ActiveRecord::AsyncConnectionPool::SessionState.matches?(sql, [/SET /])
        end

        define_method(:adopt) do |adapter, entry|
          super(adapter, entry)
          entry.raw.singleton_class.prepend(recorder) unless entry.raw.singleton_class <= recorder
        end
      end
    end

    before(:each) do
      raw_pool&.handler&.extend(stub_handler)
    end

    def statements
      recorded
    end

    def with_events(&)
      callback = -> (event) { events << event.payload }
      ActiveSupport::Notifications.subscribed(callback, 'session_state.active_record_async_connection_pool', &)
    end

    def lease
      conn = pool.lease_connection
      allow(conn).to receive(:logger).and_return(ActiveSupport::Logger.new(log))
      conn
    end

    context 'with session_state: :pin' do
      it 'pins the connection until the lease is released and fires an event' do
        conn = lease
        with_events { conn.execute('SET x = 1') }

        expect(conn).to be_pinned
        expect(conn).to be_attached
        expect(events).to eq([{ sql: 'SET x = 1', policy: :pin }])
        expect(statements).to include('SET x = 1')

        pool.release_connection

        expect(conn).not_to be_pinned
        expect(raw_pool.stat).to include(connections: 0, busy: 0)
      end

      it 'logs a warning naming the statement and pin' do
        lease.execute('SET x = 1')

        expect(log.string).to include('SET x = 1').and include('pin')
      end

      it 'only taints on later session-state statements in the same lease' do
        conn = lease
        with_events do
          conn.execute('SET x = 1')
          conn.execute('SET y = 2')
        end

        expect(events.size).to eq(1)
      end

      it 'detects a session-state statement in a batch' do
        conn = lease
        with_events { conn.send(:execute_batch, ['SELECT 1', 'SET x = 1']) }

        expect(conn).to be_pinned
        expect(events.size).to eq(1)
      end

      it 'does not detect ordinary statements' do
        conn = lease
        with_events { conn.execute("SELECT 'SET x = 1'") }
        pool.release_connection

        expect(events).to be_empty
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end
    end

    context 'with session_state: :raise' do
      let(:raw_pool_config) { super().merge(session_state: :raise) }

      it 'raises before the statement reaches the driver' do
        conn = lease

        expect { conn.execute('SET x = 1') }
          .to raise_error(ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError, /SET x = 1.*pin/m)
        expect(statements).not_to include('SET x = 1')
        expect(conn).not_to be_pinned
        expect(conn).not_to be_attached
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      it 'raises for a batch before any of it reaches the driver' do
        conn = lease

        expect { conn.send(:execute_batch, ['SELECT 1', 'SET x = 1']) }
          .to raise_error(ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError)
        expect(statements.grep(/SET/)).to be_empty
      end

      it 'only taints inside an explicit pin' do
        conn = lease
        with_events { conn.pin { conn.execute('SET x = 1') } }

        expect(events).to be_empty
        expect(raw_pool.stat[:connections]).to eq(0)
      end
    end

    context 'when pinned' do
      it 'does not fire an event, but taints the entry and closes it when the pin ends' do
        conn  = lease
        entry = nil
        with_events do
          conn.pin do
            conn.execute('SET x = 1')
            entry = conn.instance_variable_get(:@async_entry)
            expect(entry.tainted).to be(true)
          end
        end

        expect(events).to be_empty
        expect(conn).not_to be_pinned
        expect(raw_pool.stat[:connections]).to eq(0)
      end

      it 'resets a tainted entry and returns it when the handler can reset' do
        allow(raw_pool.handler).to receive(:reset).and_return(true)
        conn = lease
        conn.pin { conn.execute('SET x = 1') }

        expect(raw_pool.handler).to have_received(:reset).once
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      it 'only taints inside a lease pin' do
        conn = lease
        conn.raw_connection
        with_events { conn.execute('SET x = 1') }

        expect(events).to be_empty
        expect(conn.instance_variable_get(:@async_entry).tainted).to be(true)
      end
    end

    context 'when detection is disabled' do
      it 'neither taints, pins nor fires an event' do
        conn = lease
        with_events do
          conn.pin do
            conn.without_session_state_detection { conn.execute('SET x = 1') }
            expect(conn.instance_variable_get(:@async_entry).tainted).to be(false)
          end
          conn.without_session_state_detection { conn.execute('SET y = 2') }
        end

        expect(events).to be_empty
        expect(conn).not_to be_pinned
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      # A statement `configure_connection` runs, through `check_version`, which it calls first. The recorder is not in
      # place while a connection is built, so a real SQLite statement stands in for `SET`.
      def configure_with_session_state(conn)
        allow(raw_pool.handler).to receive(:session_state_statement?).and_wrap_original do |original, sql|
          sql.start_with?('PRAGMA cache_size') || original.call(sql)
        end
        allow(conn).to receive(:check_version).and_wrap_original do |original|
          conn.execute('PRAGMA cache_size = 100')
          original.call
        end
      end

      it 'covers configure_connection when a raw connection is built' do
        conn = lease
        configure_with_session_state(conn)
        with_events { conn.execute('SELECT 1') }

        expect(conn).to have_received(:check_version)
        expect(events).to be_empty
        expect(conn).not_to be_pinned
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      it 'covers configure_connection on reconnect' do
        conn = lease
        conn.pin do
          conn.execute('SELECT 1')
          configure_with_session_state(conn)
          conn.reconnect!
          expect(conn.instance_variable_get(:@async_entry).tainted).to be(false)
        end

        expect(conn).to have_received(:check_version)
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      it 'covers the handler reset' do
        conn = lease
        allow(raw_pool.handler).to receive(:reset) do |adapter|
          adapter.execute('SET x = 1')
          true
        end
        with_events { conn.pin { conn.execute('SET x = 1') } }

        expect(events).to be_empty
        expect(conn).not_to be_pinned
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end
    end

    describe 'raw_connection' do
      it 'taints the entry so it is not reused as is after the lease' do
        conn = lease
        conn.raw_connection
        pool.release_connection

        expect(raw_pool.stat).to include(connections: 0, busy: 0)
      end
    end

    context 'without a raw pool' do
      let(:raw_pool_config) { {} }

      it 'is inert' do
        conn = pool.lease_connection
        with_events { conn.execute('PRAGMA cache_size = 100') }

        expect(events).to be_empty
        expect(conn).not_to be_pinned
      end
    end
  end
end
