# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ActiveRecord::AsyncConnectionPool::SessionState do
  describe '.statements' do
    def statements(sql, dialect: :postgresql)
      described_class.statements(sql, dialect:)
    end

    it 'splits on semicolons outside single quotes' do
      expect(statements("SELECT 'a;b'; SET x = 1")).to eq(["SELECT 'a;b'", 'SET x = 1'])
    end

    it 'keeps doubled single quotes inside the string' do
      expect(statements("SELECT 'it''s;'; SET x = 1")).to eq(["SELECT 'it''s;'", 'SET x = 1'])
    end

    it 'does not split inside double-quoted identifiers' do
      expect(statements('SELECT "a;""b" FROM t')).to eq(['SELECT "a;""b" FROM t'])
    end

    it 'strips leading line comments' do
      expect(statements("-- SET x\nSELECT 1")).to eq(['SELECT 1'])
    end

    it 'strips leading block comments, nested ones included' do
      expect(statements('/* a /* ; */ b */ SET x = 1; /* c */ SELECT 1')).to eq(['SET x = 1', 'SELECT 1'])
    end

    it 'does not split inside comments' do
      expect(statements("SELECT 1 -- ; SET x = 1\n")).to eq(['SELECT 1 -- ; SET x = 1'])
    end

    it 'does not split inside dollar-quoted strings' do
      expect(statements('SELECT $$;$$')).to eq(['SELECT $$;$$'])
    end

    it 'does not split inside tagged dollar-quoted strings' do
      expect(statements('SELECT $fn$ $$; SET x $fn$; SET y = 1')).to eq(['SELECT $fn$ $$; SET x $fn$', 'SET y = 1'])
    end

    it 'treats a dollar sign inside an identifier as part of it' do
      expect(statements('SELECT a$b$ FROM t; SET x = 1')).to eq(['SELECT a$b$ FROM t', 'SET x = 1'])
    end

    it 'treats positional parameters as plain text' do
      expect(statements('SELECT $1; SET x = $2')).to eq(['SELECT $1', 'SET x = $2'])
    end

    it 'drops empty statements' do
      expect(statements(" ; SELECT 1;;\n")).to eq(['SELECT 1'])
    end

    it 'keeps an unterminated string to the end' do
      expect(statements("SELECT 'a; SET x = 1")).to eq(["SELECT 'a; SET x = 1"])
    end

    it 'does not nest block comments in SQLite' do
      expect(statements('/* /* */ SET x = 1; /* */ */', dialect: :sqlite)).to eq(['SET x = 1', '*/'])
    end

    it 'runs the content of MySQL executed comments' do
      expect(statements('/*!40101 SET x = 1 */; SELECT 1', dialect: :mysql)).to eq(['SET x = 1 */', 'SELECT 1'])
    end

    it 'reads the SQL as every dialect with :any' do
      expect(statements("SELECT 'a\\'; SET x = 1'",
                        dialect: :any)).to include('SET x = 1\'', "SELECT 'a\\'; SET x = 1'")
    end

    it 'rejects an unknown dialect' do
      expect { statements('SELECT 1', dialect: :oracle) }.to raise_error(ArgumentError, /oracle/)
    end
  end

  describe '.matches?' do
    def matches?(sql, dialect:, patterns: [/SET /, /LISTEN /])
      described_class.matches?(sql, patterns, dialect:)
    end

    it 'is true when any statement starts with a pattern' do
      expect(matches?('SELECT 1; SET x = 1', dialect: :postgresql)).to be(true)
    end

    it 'is case-insensitive and anchored' do
      expect([matches?('set x = 1', dialect: :postgresql), matches?('RESET x', dialect: :postgresql)])
        .to eq([true, false])
    end

    it 'accepts string patterns' do
      expect(matches?('/* c */ listen foo', dialect: :postgresql, patterns: ['LISTEN '])).to be(true)
    end

    it 'is true after a leading comment' do
      expect(matches?("-- note\nSET x = 1", dialect: :postgresql)).to be(true)
    end

    it 'is false without patterns' do
      expect(matches?('SET x = 1', dialect: :any, patterns: [])).to be(false)
    end

    # Each is dangerous where the dialect's own lexing differs from the others'. All must also match under :any.
    {
      "SELECT E'\\''; SET search_path = evil" => %i[postgresql],
      'SELECT a$b$ FROM t; SET x = 1'         => %i[postgresql],
      "SELECT 'a\\'; SET x = 1'"              => %i[postgresql sqlite],
      "SELECT 'O\\'Brien'; SET @x = 1"        => %i[mysql],
      '/* /* */ SET x = 1'                    => %i[mysql sqlite],
      '/* /* */ SET x = 1; /* */ */'          => %i[mysql sqlite],
      "SELECT `it's`; SET x = 1"              => %i[mysql sqlite],
      "SELECT [it's]; SET x = 1"              => %i[sqlite],
      "# note\nSET x = 1"                     => %i[mysql],
      "SELECT 1 # it's\n; SET x = 1"          => %i[mysql],
      '/*! SET x = 1 */'                      => %i[mysql],
      '/*!40101 SET x = 1 */'                 => %i[mysql],
      'SELECT 1--1; SET x = 1'                => %i[mysql],
      '/*M! SET x = 1 */'                     => %i[mysql],
      '/*M!100100 SET x = 1 */'               => %i[mysql],
      '/*+ x */ SET x = 1'                    => %i[mysql],
    }.each do |sql, dialects|
      [*dialects, :any].each do |dialect|
        it "is true for #{sql.inspect} as #{dialect}" do
          expect(matches?(sql, dialect:)).to be(true)
        end
      end
    end

    # Each only mentions a keyword, in a string or comment, in every dialect where it is well-formed.
    all = %i[postgresql sqlite mysql]
    {
      "INSERT INTO t (body) VALUES ('hello; set the table')" => all,
      "SELECT 1 -- done; listen later\n"                     => all,
      'SELECT 1 -- done; listen later'                       => all,
      "SELECT 'SET x = 1'"                                   => all,
      %q(INSERT INTO t (body) VALUES ('{"a":"x\"; set y"}')) => %i[postgresql sqlite],
      %q(INSERT INTO t (body) VALUES ('O\'Brien; set y'))    => %i[mysql],
      'SELECT 1 /*+ ; set y */'                              => all,
    }.each do |sql, dialects|
      dialects.each do |dialect|
        it "is false for #{sql.inspect} as #{dialect}" do
          expect(matches?(sql, dialect:)).to be(false)
        end
      end
    end

    # PostgreSQL ends a `--` comment at a carriage return as well as a line feed.
    %i[postgresql any].each do |dialect|
      it "ends a line comment at a carriage return as #{dialect}" do
        expect(matches?("SELECT 1 -- x\r; SET x = 1", dialect:)).to be(true)
      end
    end

    # The MySQL dialects for the session's `sql_mode`: NO_BACKSLASH_ESCAPES makes a backslash plain text in strings,
    # and ANSI_QUOTES makes `"` quote identifiers, which take no backslash escapes.
    describe 'with the MySQL sql_mode dialects' do
      {
        %q('a\'; SET x = 1') => { mysql: false, mysql_no_backslash_escapes: true, mysql_ansi_quotes: false,
                                   mysql_ansi_quotes_no_backslash_escapes: true, any: true, },
        %q("a\"; SET x = 1") => { mysql: false, mysql_no_backslash_escapes: true, mysql_ansi_quotes: true,
                                   mysql_ansi_quotes_no_backslash_escapes: true, any: true, },
        'SELECT "a; SET x"'  => { mysql: false, mysql_no_backslash_escapes: false, mysql_ansi_quotes: false,
                                   mysql_ansi_quotes_no_backslash_escapes: false, },
      }.each do |sql, expected|
        expected.each do |dialect, result|
          it "is #{result} for #{sql.inspect} as #{dialect}" do
            expect(matches?(sql, dialect:)).to be(result)
          end
        end
      end
    end
  end

  describe '.code' do
    def code(sql, dialect: :postgresql)
      described_class.code(sql, dialect:)
    end

    it 'blanks strings, quoted identifiers and dollar-quoted strings' do
      expect(code(%q(SELECT 'a;b', "c d", $x$ e $x$, E'\\'' FROM t; SET y = 1)))
        .to eq(["SELECT '', '', '', '' FROM t", 'SET y = 1'])
    end

    it 'turns comments into a space' do
      expect(code("SET/* c */LOCAL x = 1 -- t\n; SELECT 1")).to eq(['SET LOCAL x = 1', 'SELECT 1'])
    end

    it 'leaves plain SQL as it is' do
      expect(code('SELECT pg_try_advisory_lock(1)')).to eq(['SELECT pg_try_advisory_lock(1)'])
    end

    it 'reads the SQL as every dialect with :any' do
      expect(code('SELECT `a` FROM t', dialect: :any)).to include("SELECT '' FROM t", 'SELECT `a` FROM t')
    end
  end

  describe '.code_matches?' do
    def code_matches?(sql, dialect: :postgresql, patterns: [/\bpg_advisory_lock\s*\(/])
      described_class.code_matches?(sql, patterns, dialect:)
    end

    it 'matches anywhere in a statement, ignoring case' do
      expect(code_matches?('SELECT * FROM jobs WHERE PG_ADVISORY_LOCK(id)')).to be(true)
    end

    {
      'string'               => "INSERT INTO t VALUES ('call pg_advisory_lock(1)')",
      'quoted identifier'    => 'SELECT "pg_advisory_lock(1)" FROM t',
      'dollar-quoted string' => 'SELECT $$pg_advisory_lock(1)$$',
      'line comment'         => 'SELECT 1 -- pg_advisory_lock(1)',
      'block comment'        => 'SELECT 1 /* pg_advisory_lock(1) */',
    }.each do |where, sql|
      it "does not match inside a #{where}" do
        expect(code_matches?(sql)).to be(false)
      end
    end

    it 'is false without patterns' do
      expect(code_matches?('SELECT pg_advisory_lock(1)', patterns: [])).to be(false)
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
        define_method(:session_state_patterns) { [/SET /] }
        define_method(:session_state_code_patterns) { [] }
        # The base check, without the SQLite handler's keyword hint.
        define_method(:session_state_statement?) do |sql|
          ActiveRecord::AsyncConnectionPool::Handler.instance_method(:session_state_statement?).bind_call(self, sql)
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

        expect(conn).to be_raw_pinned
        expect(conn).to be_attached
        expect(events).to eq([{ sql: 'SET x = 1', policy: :pin }])
        expect(statements).to include('SET x = 1')

        pool.release_connection

        expect(conn).not_to be_raw_pinned
        expect(raw_pool.stat).to include(connections: 0, busy: 0)
      end

      it "matches with the handler's SQL dialect" do
        allow(described_class).to receive(:matches?).and_call_original
        lease.execute('SET x = 1')

        expect(described_class).to have_received(:matches?).with('SET x = 1', [/SET /], dialect: :sqlite)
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

        expect(conn).to be_raw_pinned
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
        expect(conn).not_to be_raw_pinned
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
        expect(conn).not_to be_raw_pinned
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
        expect(conn).not_to be_raw_pinned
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
        expect(conn).not_to be_raw_pinned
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
        expect(conn).not_to be_raw_pinned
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
        expect(conn).not_to be_raw_pinned
      end
    end
  end
end
