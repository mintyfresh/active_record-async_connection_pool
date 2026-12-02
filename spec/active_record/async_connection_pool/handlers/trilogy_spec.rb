# frozen_string_literal: true

require 'rails_helper'
require 'async'
require 'active_record/connection_adapters/trilogy_adapter'

RSpec.describe ActiveRecord::AsyncConnectionPool::Handlers::Trilogy do
  let(:trilogy_adapter) { ActiveRecord::ConnectionAdapters::TrilogyAdapter }

  describe 'registration' do
    it 'handles the Trilogy adapter and its subclasses' do
      subclass = stub_const('AsyncConnectionPoolSpecTrilogy', Class.new(trilogy_adapter))

      expect(ActiveRecord::AsyncConnectionPool::Handler.for(subclass)).to eq(described_class)
    end

    # mysql2 blocks the thread for the whole query, so it is not registered.
    it 'does not handle the mysql2 adapter' do
      mysql2 = stub_const('ActiveRecord::ConnectionAdapters::Mysql2Adapter',
                          Class.new(ActiveRecord::ConnectionAdapters::AbstractMysqlAdapter))

      expect { ActiveRecord::AsyncConnectionPool::Handler.for(mysql2) }
        .to raise_error(ActiveRecord::AsyncConnectionPool::UnsupportedAdapterError, /Mysql2Adapter/)
    end
  end

  describe '.sql_dialect_for' do
    {
      'ONLY_FULL_GROUP_BY,STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION' => :mysql,
      'STRICT_ALL_TABLES,NO_BACKSLASH_ESCAPES'                        => :mysql_no_backslash_escapes,
      'REAL_AS_FLOAT,PIPES_AS_CONCAT,ANSI_QUOTES,IGNORE_SPACE,ANSI'   => :mysql_ansi_quotes,
      'ansi_quotes,no_backslash_escapes'                              => :mysql_ansi_quotes_no_backslash_escapes,
      ''                                                              => :mysql,
    }.each do |sql_mode, dialect|
      it "reads #{sql_mode.inspect} as #{dialect}" do
        expect(described_class.sql_dialect_for(sql_mode)).to eq(dialect)
      end
    end
  end

  describe '#session_state_statement?' do
    let(:handler) do
      db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new('test', 'primary', { adapter: 'trilogy' })
      described_class.new(db_config, ActiveRecord::AsyncConnectionPool::DatabaseOptions.new(db_config))
    end

    it 'reads SQL as MySQL does in its default sql_mode' do
      expect(handler.sql_dialect).to eq(:mysql)
    end

    [
      'SET @x = 1',
      'SET SESSION sql_mode = DEFAULT',
      'SET @@SESSION.wait_timeout = 10',
      'set names latin1',
      'SET/* c */@x = 1',
      'SET SESSION TRANSACTION ISOLATION LEVEL READ COMMITTED',
      'SET autocommit = 0',
      'SET TRANSACTION ISOLATION LEVEL SERIALIZABLE',
      'set transaction read only',
      'CALL p(@x)',
      'CALL p()',
      'call db.p',
      "SELECT GET_LOCK('x', 0)",
      "SELECT get_lock ('x', 0) AS locked",
      "SELECT * FROM jobs WHERE GET_LOCK(CONCAT('job', id), 0) LIMIT 1",
      'CREATE TEMPORARY TABLE t (c int)',
      'create temporary table if not exists t (c int)',
      "PREPARE s FROM 'SELECT 1'",
      'LOCK TABLES widgets READ',
      'LOCK TABLE widgets WRITE',
      'FLUSH TABLES WITH READ LOCK',
      'USE other_db',
      'SELECT @x := 1',
      'SELECT id INTO @x FROM widgets LIMIT 1',
      'HANDLER widgets OPEN',
      '/*!40101 SET @x = 1 */',
      '/*+ BKA(t) */ SET @x = 1',
    ].each do |sql|
      it "matches #{sql.inspect}" do
        expect(handler.session_state_statement?(sql)).to be(true)
      end
    end

    [
      'SELECT @@SESSION.sql_mode',
      'SELECT @x',
      "INSERT INTO t VALUES ('CALL p(@x)')",
      'SELECT recall FROM t',
      'SELECT @@FOREIGN_KEY_CHECKS',
      "SELECT RELEASE_LOCK('x')",
      "SELECT IS_USED_LOCK('x')",
      'SELECT * FROM users',
      "INSERT INTO t VALUES ('SET @x = 1')",
      "INSERT INTO t VALUES ('call GET_LOCK(1)')",
      "INSERT INTO t VALUES ('it\\'s; SET @x = 1')",
      'SELECT `GET_LOCK(1)` FROM t',
      "SELECT 1 -- GET_LOCK('x', 0)",
      "SELECT 1 # GET_LOCK('x', 0)",
      "SELECT 1 /*+ GET_LOCK('x', 0) */",
      'UPDATE widgets SET name = 1',
      'CREATE TABLE t (c int)',
      'DEALLOCATE PREPARE s',
      'UNLOCK TABLES',
      'SELECT * FROM widgets FOR UPDATE',
      "SELECT 'a' = @x",
    ].each do |sql|
      it "does not match #{sql.inspect}" do
        expect(handler.session_state_statement?(sql)).to be(false)
      end
    end
  end

  context 'with a raw pool', :trilogy do
    include_context 'with a raw pool trilogy database'

    let(:handler) { raw_pool.handler }
    let(:a)       { pool.checkout }
    let(:b)       { pool.checkout }

    def connection_id(conn)
      conn.pin { conn.select_value('SELECT CONNECTION_ID()') }
    end

    describe 'SET outside a pin' do
      it 'pins for the lease, then closes the raw connection when the lease ends', :aggregate_failures do
        conn = pool.lease_connection
        conn.execute('SET @x = 1')

        expect([conn.raw_pinned?, entry_of(conn).tainted]).to eq([true, true])

        pool.release_connection

        expect(raw_pool.stat[:connections]).to eq(0)
        expect(b.select_value('SELECT @x')).to be_nil
      end
    end

    describe 'SET TRANSACTION' do
      after(:each) { ActiveRecord::Base.connection.execute('DELETE FROM widgets') }

      it 'neither pins nor taints through transaction(isolation:)', :aggregate_failures do
        a.transaction(isolation: :read_committed) { a.select_value('SELECT 1') }

        expect(a).not_to be_raw_pinned
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end

      it 'closes the raw connection when BEGIN fails after it', :aggregate_failures do
        allow(a).to receive(:internal_execute).and_wrap_original do |original, sql, *args, **kwargs|
          raise ActiveRecord::StatementInvalid, 'BEGIN failed' if sql == 'BEGIN'

          original.call(sql, *args, **kwargs)
        end

        expect { a.transaction(isolation: :read_committed) { a.select_value('SELECT 1') } }
          .to raise_error(ActiveRecord::StatementInvalid, /BEGIN failed/)
        expect(raw_pool.stat[:connections]).to eq(0)
      end

      # The characteristics apply to the session's next transaction, whichever fiber starts it.
      it 'does not make the next lease’s transaction read only' do
        pool.lease_connection.execute('SET TRANSACTION READ ONLY')
        pool.release_connection

        expect { b.transaction { b.execute("INSERT INTO widgets (name) VALUES ('after')") } }.not_to raise_error
      end

      it 'does not give the next lease’s transaction dirty reads' do
        pool.lease_connection.execute('SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED')
        pool.release_connection
        outside = ActiveRecord::Base.connection
        outside.begin_db_transaction
        outside.execute("INSERT INTO widgets (name) VALUES ('uncommitted')")

        expect(b.transaction { b.select_value('SELECT count(*) FROM widgets') }).to eq(0)
      ensure
        outside&.rollback_db_transaction
      end
    end

    describe '#reset' do
      it 'cannot reset the session, so the raw connection is closed', :aggregate_failures do
        a.pin { expect(handler.reset(a, entry_of(a))).to be(false) }
      end

      context 'with reset_on_checkin' do
        let(:raw_pool_config) { super().merge(reset_on_checkin: true) }

        it 'closes every raw connection on checkin' do
          first = connection_id(a)

          expect(connection_id(a)).not_to eq(first)
        end
      end
    end

    describe 'sql_mode' do
      it 'reads the raw connection’s sql_mode when it is configured' do
        a.select_value('SELECT 1')

        expect(a.pin { entry_of(a).state[:sql_dialect] }).to eq(:mysql)
      end

      context 'with NO_BACKSLASH_ESCAPES' do
        let(:raw_pool_config) do
          super().merge(session_state: :raise, variables: { sql_mode: 'STRICT_ALL_TABLES,NO_BACKSLASH_ESCAPES' })
        end

        it 'lexes a backslash in a string as plain text', :aggregate_failures do
          expect(a.pin { entry_of(a).state[:sql_dialect] }).to eq(:mysql_no_backslash_escapes)
          expect { a.execute(%q(SELECT 'a\'; SET @x = 1')) }
            .to raise_error(ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError)
        end

        it 'reads it again for the raw connection reconnect! attaches' do
          dialect = a.pin do
            a.reconnect!
            entry_of(a).state[:sql_dialect]
          end

          expect(dialect).to eq(:mysql_no_backslash_escapes)
        end
      end

      context 'with ANSI_QUOTES' do
        let(:raw_pool_config) { super().merge(session_state: :raise, variables: { sql_mode: 'ANSI' }) }

        it 'lexes double quotes as an identifier', :aggregate_failures do
          expect(a.pin { entry_of(a).state[:sql_dialect] }).to eq(:mysql_ansi_quotes)
          expect { a.execute(%q(SELECT "a\"; SET @x = 1")) }
            .to raise_error(ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError)
        end
      end

      it 'lexes as the default mode does otherwise' do
        expect(a.select_value(%q(SELECT 'a\'; SET @x = 1'))).to eq("a'; SET @x = 1")
      end
    end

    describe 'advisory locks' do
      def lock_holder = ActiveRecord::Base.connection.select_value("SELECT IS_USED_LOCK('acp_4242')")

      it 'pins from get_advisory_lock until the matching release_advisory_lock', :aggregate_failures do
        expect(a.get_advisory_lock('acp_4242')).to be(true)
        expect(a.get_advisory_lock('acp_4242')).to be(true)
        expect([a.raw_pinned?, a.attached?]).to eq([true, true])

        expect(a.release_advisory_lock('acp_4242')).to be(true)
        expect(a).to be_raw_pinned

        expect(a.release_advisory_lock('acp_4242')).to be(true)
        expect([a.raw_pinned?, a.attached?]).to eq([false, false])
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
        expect(lock_holder).to be_nil
      end

      it 'does not pin when the lock is not acquired', :aggregate_failures do
        other = ActiveRecord::Base.connection
        other.get_advisory_lock('acp_4242')

        expect(a.get_advisory_lock('acp_4242')).to be(false)
        expect(a).not_to be_raw_pinned
      ensure
        other&.release_advisory_lock('acp_4242')
      end

      it 'closes the raw connection of a lock still held when the lease ends', :aggregate_failures do
        conn = pool.lease_connection
        conn.get_advisory_lock('acp_4242')
        pool.release_connection

        expect(raw_pool.stat[:connections]).to eq(0)
        expect(lock_holder).to be_nil
      end

      context 'with session_state: :raise' do
        let(:raw_pool_config) { super().merge(session_state: :raise) }

        it 'takes and releases the lock' do
          expect([a.get_advisory_lock('acp_4242'), a.release_advisory_lock('acp_4242')]).to eq([true, true])
        end
      end
    end

    describe 'disable_referential_integrity' do
      it 'pins for its block only and restores FOREIGN_KEY_CHECKS', :aggregate_failures do
        inside = a.disable_referential_integrity { [a.raw_pinned?, a.select_value('SELECT @@FOREIGN_KEY_CHECKS')] }

        expect(inside).to eq([true, 0])
        expect([a.raw_pinned?, a.attached?]).to eq([false, false])
        expect(raw_pool.stat).to include(connections: 1, idle: 1)
        expect(b.select_value('SELECT @@FOREIGN_KEY_CHECKS')).to eq(1)
      end

      it 'still detects session state in its block, so the raw connection is closed after', :aggregate_failures do
        tainted = a.disable_referential_integrity do
          a.execute('SET @x = 1')
          entry_of(a).tainted
        end

        expect(tainted).to be(true)
        expect(raw_pool.stat[:connections]).to eq(0)
      end
    end

    describe '#clean?' do
      it 'is false while a transaction is open', :aggregate_failures do
        a.transaction do
          a.execute('SELECT 1')
          expect(handler.clean?(entry_of(a))).to be(false)
        end
        a.pin { expect(handler.clean?(entry_of(a))).to be(true) }
      end
    end

    describe '#healthy?' do
      it 'is true for an open connection and false for a closed one', :aggregate_failures do
        raw = a.pin { raw_of(a) }

        expect(handler.healthy?(raw)).to be(true)
        raw.close
        expect(handler.healthy?(raw)).to be(false)
      end
    end

    describe 'a stopped fiber' do
      it 'removes the raw connection its statement was running on', :aggregate_failures do
        a
        Sync do |task|
          sleeper = task.async { a.select_value('SELECT SLEEP(5)') }
          sleep(0.05)
          sleeper.stop
        end

        expect(raw_pool.stat[:connections]).to eq(0)
        expect(a).not_to be_attached
        expect(b.select_value('SELECT 1')).to eq(1)
      end
    end

    describe 'a statement timed out' do
      it 'removes the raw connection it was running on', :aggregate_failures do
        a
        Sync do |task|
          expect { task.with_timeout(0.05) { a.select_value('SELECT SLEEP(5)') } }
            .to raise_error(ActiveRecord::StatementInvalid, /Async::TimeoutError/)
        end

        expect(raw_pool.stat[:connections]).to eq(0)
        expect(b.select_value('SELECT 1')).to eq(1)
      end
    end

    describe 'a server error' do
      it 'keeps the raw connection', :aggregate_failures do
        expect { a.execute('SELEC 1') }.to raise_error(ActiveRecord::StatementInvalid)

        expect(raw_pool.stat).to include(connections: 1, idle: 1)
      end
    end

    describe 'queries' do
      it 'yield to the fiber scheduler', :aggregate_failures do
        ticks = 0
        Sync do |task|
          ticker = task.async { loop { (ticks += 1) && sleep(0.01) } }
          a.select_value('SELECT SLEEP(0.3)')
          ticker.stop
        end

        expect(ticks).to be > 10
      end
    end

    describe 'fork' do
      it 'leaves the parent’s session open when the child discards its raw connections', :aggregate_failures do
        conn = pool.lease_connection
        conn.execute('SELECT 1')
        id = connection_id(conn)

        pid = Process.fork do
          pool.discard!
          Process.exit!(0)
        end
        Process.wait(pid)

        expect(connection_id(conn)).to eq(id)
      end
    end
  end
end
