# frozen_string_literal: true

require 'rails_helper'
require 'async'

RSpec.describe ActiveRecord::AsyncConnectionPool::Handlers::SQLite3 do
  def handler_for(config)
    db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new('test', 'primary',
                                                                     { adapter: 'sqlite3' }.merge(config))
    described_class.new(db_config, ActiveRecord::AsyncConnectionPool::DatabaseOptions.new(db_config))
  end

  describe '#max_raw_connections' do
    [':memory:', 'file::memory:', 'file::memory:?mode=memory', 'file:spec?mode=memory&cache=private'].each do |database|
      it "is one for #{database.inspect}, a separate database per connection" do
        expect(handler_for(database:).max_raw_connections(10)).to eq(1)
      end
    end

    ['db/test.sqlite3', 'file:db/test.sqlite3', 'file::memory:?cache=shared', 'file:spec?mode=memory&cache=shared']
      .each do |database|
      it "is the requested size for #{database.inspect}" do
        expect(handler_for(database:).max_raw_connections(10)).to eq(10)
      end
    end
  end

  describe '#session_state_statement?' do
    let(:handler) { handler_for(database: ':memory:') }

    it 'reads SQL as SQLite does' do
      expect(handler.sql_dialect).to eq(:sqlite)
    end

    [
      'PRAGMA foreign_keys = OFF',
      'PRAGMA foreign_keys=OFF',
      "PRAGMA\tforeign_keys\n=\n0",
      'pragma main.cache_size = 100',
      'PRAGMA main . cache_size=100',
      'PRAGMA "main".foreign_keys = 0',
      'PRAGMA foreign_keys(0)',
      'PRAGMA temp.cache_size (100)',
      'ATTACH DATABASE \'other.sqlite3\' AS other',
      "ATTACH 'other.sqlite3' AS other",
      'DETACH DATABASE other',
      'DETACH other',
      'CREATE TEMP TABLE t (c)',
      'CREATE TEMPORARY TABLE t (c)',
      'CREATE  TEMP  VIEW v AS SELECT 1',
      'CREATE TEMP TRIGGER t AFTER INSERT ON widgets BEGIN SELECT 1; END',
      'CREATE TEMP INDEX i ON t (c)',
      'CREATE TABLE temp.t (c)',
      'CREATE UNIQUE INDEX IF NOT EXISTS temp.i ON t (c)',
      'CREATE TABLE "temp"."t" (c)',
      "SELECT load_extension('ext')",
      'SELECT 1; PRAGMA foreign_keys = OFF',
      '/* c */ ATTACH DATABASE x AS y',
    ].each do |sql|
      it "matches #{sql.inspect}" do
        expect(handler.session_state_statement?(sql)).to be(true)
      end
    end

    [
      'PRAGMA foreign_keys',
      'PRAGMA main.foreign_keys',
      'PRAGMA table_info(widgets)',
      'PRAGMA table_info("widgets")',
      "PRAGMA table_xinfo('a=b')",
      'PRAGMA main.index_list(widgets)',
      "PRAGMA index_info('index_widgets_on_name')",
      'PRAGMA foreign_key_list(widgets)',
      'PRAGMA foreign_key_check',
      'PRAGMA integrity_check(10)',
      'CREATE TABLE t (c)',
      'CREATE TABLE "temporary" (c)',
      'CREATE INDEX temp_i ON widgets (name)',
      'SELECT * FROM widgets',
      "SELECT 'PRAGMA foreign_keys = OFF'",
      "INSERT INTO widgets (name) VALUES ('ATTACH DATABASE x AS y')",
      "INSERT INTO widgets (name) VALUES ('x'); SELECT 'CREATE TEMP TABLE t (c)'",
      "SELECT 1 -- PRAGMA foreign_keys = OFF\n",
      'SELECT "load_extension(x)" FROM widgets',
      'UPDATE widgets SET name = [detach]',
    ].each do |sql|
      it "does not match #{sql.inspect}" do
        expect(handler.session_state_statement?(sql)).to be(false)
      end
    end
  end

  describe '#reset' do
    let(:entry) { ActiveRecord::AsyncConnectionPool::RawEntry.new(nil) }

    it 'returns false, so a tainted raw connection is closed' do
      expect(handler_for(database: 'db/test.sqlite3').reset(nil, entry)).to be(false)
    end

    it 'returns false for a shared in-memory database' do
      expect(handler_for(database: 'file::memory:?cache=shared').reset(nil, entry)).to be(false)
    end

    it 'returns true for a private in-memory database, whose only raw connection holds the data' do
      expect(handler_for(database: ':memory:').reset(nil, entry)).to be(true)
    end
  end

  context 'with a raw pool' do
    include_context 'with a raw pool database'

    let(:raw_pool) { pool.raw_pool }
    let(:events) { [] }

    def with_events(*names, &)
      names = ['session_state.active_record_async_connection_pool'] if names.empty?
      callback = -> (name, *, payload) { events << [name, payload] }
      ActiveSupport::Notifications.subscribed(callback, Regexp.union(names), &)
    end

    describe 'a tainted raw connection' do
      it 'is closed when the pin ends' do
        conn = pool.lease_connection
        conn.pin { conn.execute('CREATE TEMP TABLE t (c)') }

        expect(conn).not_to be_attached
        expect(raw_pool.stat).to include(connections: 0)
      end
    end

    # The driver keeps a prepared statement's columns from when it was prepared, so after a schema change a cached
    # statement reads rows with the old columns until the statement cache is cleared.
    describe 'clear_cache!' do
      let(:raw_pool_config) { super().merge(max_raw_connections: 2) }

      def select_t(conn) = conn.select_all('SELECT * FROM t', 'SQL', [], preparable: true).columns

      def change_t(conn)
        conn.execute('DROP TABLE t')
        conn.execute('CREATE TABLE t (x, y)')
      end

      before(:each) { pool.lease_connection.execute('CREATE TABLE t (x)') }

      it 'clears the statements of the raw connection a detached adapter last used', :aggregate_failures do
        conn = pool.lease_connection
        expect(select_t(conn)).to eq(['x'])
        change_t(conn)
        conn.clear_cache!

        expect(select_t(conn)).to eq(%w[x y])
      end

      it 'clears the statements of idle raw connections', :aggregate_failures do
        a = pool.checkout
        b = pool.checkout
        b.pin do
          expect(select_t(a)).to eq(['x'])
          change_t(b)
          b.clear_cache!
        end

        a.pin { b.pin { expect([select_t(a), select_t(b)]).to all(eq(%w[x y])) } }
      end
    end

    describe 'SQL that is not valid in its encoding' do
      it 'runs, as the driver takes it' do
        expect(pool.lease_connection.select_all("SELECT '\xC8'").rows.size).to eq(1)
      end

      it 'is still checked for session state', :aggregate_failures do
        conn = pool.lease_connection
        conn.execute("CREATE TEMP TABLE t (c) /* \xC8 */")

        expect(conn).to be_raw_pinned
        expect(conn.instance_variable_get(:@async_entry).tainted).to be(true)
      end
    end

    describe 'SQL that is not a string' do
      it 'fails in the driver, as without a raw pool' do
        expect { pool.lease_connection.execute(nil) }
          .to raise_error(ActiveRecord::StatementInvalid) { |error| expect(error.cause).to be_a(TypeError) }
      end
    end

    describe 'a raw connection removed in a transaction' do
      let(:raw_pool_config) { super().merge(timeout: 100) }

      # SQLite only closes a connection once its statements are finalized, so with cached statements the removed raw
      # connection would keep its transaction, and its lock on the database, open.
      it 'releases its lock on the database, even with prepared statements cached', :aggregate_failures do
        conn = pool.lease_connection
        conn.execute('CREATE TABLE locked (c)')
        expect(conn.select_all('SELECT ?', 'SQL', [1], preparable: true).rows).to eq([[1]])
        conn.transaction do
          conn.materialize_transactions
          conn.reconnect!(restore_transactions: true)
          conn.execute('INSERT INTO locked VALUES (2)')
        end

        expect(conn.select_values('SELECT c FROM locked')).to eq([2])
      end
    end

    describe '#encoding' do
      it 'uses the raw connection while it is attached', :aggregate_failures do
        conn = pool.lease_connection
        attached = []
        allow_any_instance_of(SQLite3::Database).to receive(:encoding).and_wrap_original do |original| # rubocop:disable RSpec/AnyInstance
          attached << (conn.attached? && raw_of(conn).equal?(original.receiver))
          original.call
        end

        expect(conn.encoding).to eq('UTF-8')
        expect(attached).to eq([true])
        expect(conn).not_to be_attached
      end
    end

    describe '#disable_referential_integrity' do
      it 'pins for its block and leaves foreign keys on for the next adapter', :aggregate_failures do
        conn = pool.lease_connection
        inside = nil
        with_events('session_state.active_record_async_connection_pool', 'pin.active_record_async_connection_pool') do
          conn.disable_referential_integrity do
            inside = [conn.attached?, conn.raw_pinned?, conn.select_value('PRAGMA foreign_keys')]
          end
        end

        expect(inside).to eq([true, true, 0])
        expect(events.map(&:first)).to eq(['pin.active_record_async_connection_pool'])
        expect(conn).not_to be_attached
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
        other = pool.checkout
        expect(other.select_value('PRAGMA foreign_keys')).to eq(1)
        pool.checkin(other)
      end

      it 'still detects session state in its block' do
        conn = pool.lease_connection
        conn.disable_referential_integrity { conn.execute('CREATE TEMP TABLE t (c)') }

        expect(raw_pool.stat).to include(connections: 0)
      end

      it 'closes the raw connection if foreign keys cannot be restored', :aggregate_failures do
        conn = pool.lease_connection
        allow(conn).to receive(:execute).and_call_original
        allow(conn).to receive(:execute).with('PRAGMA foreign_keys = 1').and_raise(ActiveRecord::StatementInvalid)

        expect { conn.disable_referential_integrity { nil } }.to raise_error(ActiveRecord::StatementInvalid)
        expect(raw_pool.stat).to include(connections: 0)
      end

      it 'keeps the raw connection when only its block raises', :aggregate_failures do
        conn = pool.lease_connection

        expect { conn.disable_referential_integrity { raise ArgumentError } }.to raise_error(ArgumentError)
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end
    end

    describe 'a read_uncommitted transaction' do
      let(:raw_pool_config) do
        flags = SQLite3::Constants::Open::READWRITE | SQLite3::Constants::Open::CREATE |
                SQLite3::Constants::Open::SHAREDCACHE
        super().merge(max_raw_connections: 2, flags:)
      end

      # Another adapter takes the raw connection as soon as the first one gives it back.
      it 'restores read_uncommitted on the same raw connection before it goes back', :aggregate_failures do
        conn = pool.checkout
        other = pool.checkout
        raw = nil
        taken = nil
        callback = lambda do |*, payload|
          next unless payload[:connection].equal?(conn) && taken.nil?

          other.lease_pin!(:spec)
          taken = raw_of(other)
        end
        ActiveSupport::Notifications.subscribed(callback, 'detach.active_record_async_connection_pool') do
          conn.transaction(isolation: :read_uncommitted) do
            expect(conn.select_value('PRAGMA read_uncommitted')).to eq(1)
            raw = raw_of(conn)
          end
        end

        expect(taken).to equal(raw)
        expect(other.select_value('PRAGMA read_uncommitted')).to eq(0)
        expect(conn).not_to be_attached
        other.release_lease_pins!
        pool.checkin(conn)
        pool.checkin(other)
      end

      it 'is not session state', :aggregate_failures do
        conn = pool.lease_connection
        with_events { conn.transaction(isolation: :read_uncommitted) { conn.select_value('SELECT 1') } }

        expect(events).to be_empty
        expect(conn).not_to be_raw_pinned
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      it 'restores read_uncommitted after a rollback', :aggregate_failures do
        conn = pool.lease_connection
        raw = nil
        conn.transaction(isolation: :read_uncommitted) do
          conn.select_value('SELECT 1')
          raw = raw_of(conn)
          raise ActiveRecord::Rollback
        end

        expect(conn).not_to be_attached
        expect(raw.get_first_value('PRAGMA read_uncommitted')).to eq(0)
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end
    end

    describe 'an in-memory database' do
      let(:pool) do
        ActiveRecord::Base.connection_handler.establish_connection(
          { adapter: 'sqlite3', database: ':memory:', raw_pool: true, max_raw_connections: 5, checkout_timeout: 1 },
          owner_name: raw_pool_owner
        )
      end

      # The reader queries while the writer still holds a raw connection, so it could only get another one.
      it 'is one database for every fiber', :aggregate_failures do
        writer = pool.checkout
        reader = pool.checkout
        value = Sync do |task|
          task.async do
            writer.pin do
              writer.execute('CREATE TABLE shared (c)')
              writer.execute('INSERT INTO shared VALUES (42)')
              sleep(0.01)
            end
          end
          task.async { reader.select_value('SELECT c FROM shared') }.wait
        end

        expect(value).to eq(42)
        expect(raw_pool.stat).to include(size: 1, connections: 1)
      ensure
        pool.checkin(writer) if writer
        pool.checkin(reader) if reader
      end

      describe 'a tainted raw connection' do
        let(:log) { StringIO.new }

        def lease_with_data
          conn = pool.lease_connection
          allow(conn).to receive(:logger).and_return(ActiveSupport::Logger.new(log))
          conn.execute('CREATE TABLE kept (c)')
          conn.execute('INSERT INTO kept VALUES (42)')
          conn
        end

        it 'is kept after session state outside a pin, with a warning', :aggregate_failures do
          lease_with_data.execute('PRAGMA foreign_keys = OFF')
          pool.release_connection

          expect(raw_pool.stat).to include(connections: 1, idle: 1)
          expect(pool.lease_connection.select_value('SELECT c FROM kept')).to eq(42)
          expect(log.string).to include('cannot be reset')
        end

        it 'is kept after the raw_connection accessor', :aggregate_failures do
          lease_with_data.raw_connection
          pool.release_connection

          expect(raw_pool.stat).to include(connections: 1, idle: 1)
          expect(pool.lease_connection.select_value('SELECT c FROM kept')).to eq(42)
          expect(log.string.scan('cannot be reset').size).to eq(1)
        end

        it 'warns once per raw connection' do
          conn = lease_with_data
          2.times do
            conn.pin { conn.execute('PRAGMA cache_size = 100') }
          end

          expect(log.string.scan('cannot be reset').size).to eq(1)
        end

        it 'is kept, rolled back, when left in a transaction', :aggregate_failures do
          conn = lease_with_data
          conn.pin do
            conn.raw_connection.execute('BEGIN')
            conn.raw_connection.execute('INSERT INTO kept VALUES (1)')
          end
          pool.release_connection

          expect(raw_pool.stat).to include(connections: 1, idle: 1)
          expect(pool.lease_connection.select_values('SELECT c FROM kept')).to eq([42])
        end

        it 'is closed when it cannot be rolled back, rather than leak uncommitted writes', :aggregate_failures do
          conn = lease_with_data
          conn.pin do
            raw = conn.raw_connection
            allow(raw).to receive(:rollback).and_raise(SQLite3::BusyException)
            raw.execute('BEGIN')
            raw.execute('INSERT INTO kept VALUES (1)')
          end
          pool.release_connection

          expect(raw_pool.stat).to include(connections: 0)
        end
      end

      describe 'pool maintenance' do
        before(:each) do
          conn = pool.lease_connection
          conn.execute('CREATE TABLE kept (c)')
          conn.execute('INSERT INTO kept VALUES (42)')
          sleep(0.03)
        end

        it 'does not flush the raw connection past idle_timeout' do
          pool.flush(0.01)

          expect(pool.lease_connection.select_value('SELECT c FROM kept')).to eq(42)
        end

        it 'does not retire the raw connection past max_age' do
          pool.retire_old_connections(0.01)

          expect(pool.lease_connection.select_value('SELECT c FROM kept')).to eq(42)
        end

        it 'still closes a raw connection that fails its health check' do
          allow(raw_pool.handler).to receive(:healthy?).and_return(false)
          pool.keep_alive(0.01)

          expect(raw_pool.stat).to include(connections: 0)
        end
      end
    end
  end
end
