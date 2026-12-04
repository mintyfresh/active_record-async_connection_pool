# frozen_string_literal: true

require 'rails_helper'
require 'async'
require 'active_record/connection_adapters/postgresql_adapter'

RSpec.describe ActiveRecord::AsyncConnectionPool::Handlers::PostgreSQL do
  let(:pg_adapter) { ActiveRecord::ConnectionAdapters::PostgreSQLAdapter }

  describe 'registration' do
    it 'handles the PostgreSQL adapter and its subclasses' do
      subclass = stub_const('AsyncConnectionPoolSpecPostGIS', Class.new(pg_adapter))

      expect(ActiveRecord::AsyncConnectionPool::Handler.for(subclass)).to eq(described_class)
    end

    it 'excludes the CockroachDB adapter' do
      stub_const('ActiveRecord::ConnectionAdapters::CockroachDBAdapter', Class.new(pg_adapter))

      expect { ActiveRecord::AsyncConnectionPool::Handler.for(ActiveRecord::ConnectionAdapters::CockroachDBAdapter) }
        .to raise_error(ActiveRecord::AsyncConnectionPool::UnsupportedAdapterError, /CockroachDBAdapter/)
    end
  end

  # The contract every PostgreSQL detector is held to.
  shared_examples 'a PostgreSQL session state detector' do
    [
      'SET x.y = 1',
      'SET SESSION x.y = 1',
      'set search_path to evil',
      'SET/* c */x.y = 1',
      'RESET x.y',
      'RESET ALL',
      "SELECT set_config('x.y', '1', false)",
      "SELECT pg_catalog.set_config('x.y', '1', now() > now())",
      'LISTEN c',
      'CREATE TEMP TABLE t ()',
      'CREATE TEMPORARY TABLE t (c text)',
      "CREATE TEMP TABLE t (c text DEFAULT 'ON COMMIT DROP')",
      'CREATE LOCAL TEMP VIEW v AS SELECT 1',
      'SELECT * INTO TEMP TABLE t FROM widgets',
      'SELECT pg_advisory_lock(1)',
      'SELECT pg_try_advisory_lock(1)',
      'SELECT pg_advisory_lock_shared(1)',
      'SELECT pg_try_advisory_lock_shared(1, 2)',
      'SELECT * FROM jobs WHERE pg_try_advisory_lock(id) LIMIT 1',
      'WITH j AS (SELECT 1) SELECT PG_ADVISORY_LOCK (1)',
      'PREPARE p AS SELECT 1',
      'DECLARE c CURSOR WITH HOLD FOR SELECT 1',
      'DECLARE c NO SCROLL CURSOR WITH  HOLD FOR SELECT 1',
      "LOAD 'auto_explain'",
      'SELECT 1; SET x.y = 1',
      "DO $$ BEGIN PERFORM set_config('x.y', '1', false); END $$",
      'do $body$ BEGIN PERFORM 1; END $body$',
      'DO LANGUAGE plpgsql $$ BEGIN NULL; END $$',
      "/* c */ -- d\n  DO $$ BEGIN NULL; END $$",
      'CALL p()',
      'call myschema.p(1)',
      "-- c\nCALL p()",
      'SELECT 1; CALL p()',
      'PREPARE/**/p AS SELECT 1',
      'LISTEN/* c */c',
      'RESET/**/ALL',
      'CREATE TABLE pg_temp.t (c int)',
      'CREATE UNLOGGED TABLE IF NOT EXISTS pg_temp.t (c int)',
      'CREATE VIEW pg_temp . v AS SELECT 1',
      "CREATE OR REPLACE FUNCTION pg_temp.f() RETURNS int AS 'SELECT 1' LANGUAGE sql",
      'SELECT * INTO pg_temp.t FROM widgets',
      'SELECT * INTO TABLE pg_temp.t FROM widgets',
      'WITH w AS (SELECT 1) SELECT * INTO pg_temp.t FROM w',
      'SET SESSION AUTHORIZATION DEFAULT',
      'SET ROLE r',
      'SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL SERIALIZABLE',
      'RESET SESSION AUTHORIZATION',
      'CREATE TEMP SEQUENCE s',
      'CREATE TEMP TABLE t AS SELECT 1',
      'CREATE TEMP TABLE t (c int) ON COMMIT DELETE ROWS',
      'SELECT 1 INTO TEMPORARY t',
      'WITH w AS (SELECT 1) SELECT * INTO TEMP t FROM w',
      'SELECT pg_catalog.pg_advisory_lock(1)',
      'SELECT * FROM pg_try_advisory_lock(1)',
      'SELECT 1; LISTEN c',
      'SELECT count(*) FILTER (WHERE pg_try_advisory_lock(id)) FROM t',
      'SELECT (SELECT pg_advisory_lock_shared(1))',
      'SET "TRANSACTION.x" = 1',
      'RESET "TRANSACTION.x"',
      'SET transaction.x = 1',
      'SET local.x = 1',
      'SET constraints.x TO 1',
      'CREATE FOREIGN TABLE pg_temp.ft (a int) SERVER s',
      'CREATE STATISTICS pg_temp.s ON a, b FROM t',
      "CREATE CONVERSION pg_temp.c FOR 'LATIN1' TO 'UTF8' FROM iso8859_1_to_utf8",
      'CREATE OPERATOR FAMILY pg_temp.f USING btree',
      'CREATE OPERATOR CLASS pg_temp.c FOR TYPE int USING btree AS OPERATOR 1 <',
      'CREATE AGGREGATE pg_temp.a (int) (sfunc = int4pl, stype = int)',
      "CREATE TYPE pg_temp.mood AS ENUM ('a')",
      'CREATE DOMAIN pg_temp.d AS int',
      'CREATE TABLE PG_TEMP.t (c int)',
      'DISCARD ALL',
      'discard all',
      'DEALLOCATE p',
      'DEALLOCATE PREPARE p',
      'DEALLOCATE ALL',
    ].each do |sql|
      it "matches #{sql.inspect}" do
        expect(handler.session_state_statement?(sql)).to be(true)
      end
    end

    [
      'SET LOCAL x.y = 1',
      'SET TRANSACTION ISOLATION LEVEL SERIALIZABLE',
      'SET CONSTRAINTS ALL DEFERRED',
      'SELECT pg_advisory_xact_lock(1)',
      'SELECT pg_try_advisory_xact_lock(1)',
      'SELECT pg_advisory_xact_lock_shared(1)',
      'SELECT pg_advisory_unlock(1)',
      'CREATE TEMP TABLE t () ON COMMIT DROP',
      'CREATE TEMP TABLE t (c) ON COMMIT DROP AS SELECT 1',
      "SELECT set_config('x.y', '1', true)",
      "SELECT set_config('x,y', '1', TRUE)",
      "INSERT INTO t VALUES ('call pg_advisory_lock(1)')",
      "INSERT INTO t VALUES ('set_config(''a'', ''b'', false)')",
      'SELECT "pg_try_advisory_lock(1)" FROM t',
      'SELECT $$pg_advisory_lock(1)$$',
      'SELECT 1 -- pg_advisory_lock(1)',
      'SELECT 1 /* pg_advisory_lock(1) */',
      'SELECT my_pg_advisory_lock(1)',
      "UPDATE widgets SET name = 'x'",
      'INSERT INTO temp (a) VALUES (1)',
      'PREPARE TRANSACTION $$t$$',
      'DECLARE c CURSOR FOR SELECT 1',
      'SELECT 1',
      "SELECT 'DO $$ x $$'",
      "SELECT 'CALL p()'",
      'SELECT done FROM t',
      'SELECT recall FROM t',
      'UPDATE t SET dodo = 1',
      'SELECT 1 -- CALL p()',
      "SELECT 'pg_temp.t'",
      "INSERT INTO t VALUES ('CREATE TABLE pg_temp.t ()')",
      'SELECT * FROM pg_temp.t',
      'INSERT INTO pg_temp.t VALUES (1)',
      'CREATE TABLE pg_temp.t () ON COMMIT DROP',
      'SELECT 1 /* PREPARE p AS SELECT 1 */',
      "SELECT 'LISTEN c'",
      "-- CALL p()\nSELECT 1",
      'SET LOCAL ROLE r',
      "SET TRANSACTION SNAPSHOT '00000003-0000001B-1'",
      "SELECT pg_catalog.set_config('x.y', '1', true)",
      'SELECT pg_advisory_unlock_all()',
      'UNLISTEN c',
      'UNLISTEN *',
      'DISCARD TEMP',
      'DISCARD PLANS',
      'DISCARD SEQUENCES',
      "NOTIFY c, 'SET x.y = 1'",
      "SELECT pg_notify('c', 'LISTEN c')",
      'SELECT 1 /* nested /* SET x.y = 1 */ still a comment */',
    ].each do |sql|
      it "does not match #{sql.inspect}" do
        expect(handler.session_state_statement?(sql)).to be(false)
      end
    end
  end

  describe '#session_state_statement?' do
    let(:handler) do
      db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new('test', 'primary', { adapter: 'postgresql' })
      described_class.new(db_config, ActiveRecord::AsyncConnectionPool::DatabaseOptions.new(db_config))
    end

    around(:each) do |example|
      saved = ActiveRecord::AsyncConnectionPool.postgresql_detector
      ActiveRecord::AsyncConnectionPool.postgresql_detector = detector
      example.run
    ensure
      ActiveRecord::AsyncConnectionPool.postgresql_detector = saved
    end

    context 'with the lexer' do
      let(:detector) { :lexer }

      it 'reads SQL as PostgreSQL does' do
        expect([handler.sql_dialect, described_class.detector]).to eq(%i[postgresql lexer])
      end

      it_behaves_like 'a PostgreSQL session state detector'
    end

    context 'with pg_query' do
      let(:detector) { :pg_query }
      let(:cache) { described_class::PgQueryDetector.cache }

      before(:each) { cache.clear }

      # A statement pg_query can't parse matches, so the matrix would pass on parse errors alone.
      around(:each) do |example|
        next example.run if example.metadata[:parse_error]

        errors = []
        callback = -> (event) { errors << event.payload[:sql] }
        ActiveSupport::Notifications.subscribed(callback, described_class::PgQueryDetector::PARSE_ERROR) do
          example.run
        end
        raise "pg_query could not parse #{errors.inspect}" unless errors.empty?
      end

      it 'detects through pg_query' do
        expect(described_class.detector).to eq(:pg_query)
      end

      it_behaves_like 'a PostgreSQL session state detector'

      # Forms the lexer documents as limitations.
      [
        'SELECT "pg_advisory_lock"(1)',
        'SELECT pg_catalog."pg_try_advisory_lock_shared"(1)',
        'SELECT * FROM t WHERE "pg_try_advisory_lock"(t.id)',
        'CREATE TABLE "pg_temp".t (c int)',
        'SELECT * INTO "pg_temp".t FROM widgets',
        'SELECT 1 INTO TEMP t UNION SELECT 2',
        'EXPLAIN ANALYZE CREATE TEMP TABLE t AS SELECT 1',
        'CREATE TYPE pg_temp.pair AS (a int, b int)',
        'CREATE STATISTICS "pg_temp".s ON a, b FROM t',
        'CREATE TABLE "PG_TEMP".t (c int)',
        'CREATE FUNCTION f() RETURNS int LANGUAGE sql RETURN 1; CREATE OPERATOR FAMILY "pg_temp".f USING btree',
      ].each do |sql|
        it "matches #{sql.inspect}" do
          expect(handler.session_state_statement?(sql)).to be(true)
        end
      end

      [
        'SELECT "PG_ADVISORY_LOCK"(1)',
        'SELECT * INTO "pg_temp_settings" FROM widgets',
      ].each do |sql|
        it "does not match #{sql.inspect}" do
          expect(handler.session_state_statement?(sql)).to be(false)
        end
      end

      describe 'SQL pg_query cannot parse', :parse_error do
        let(:events) { [] }

        def detect(sql)
          callback = -> (event) { events << event.payload }
          ActiveSupport::Notifications.subscribed(callback, described_class::PgQueryDetector::PARSE_ERROR) do
            handler.session_state_statement?(sql)
          end
        end

        it 'is treated as session state, and instrumented once per SQL', :aggregate_failures do
          expect([detect('SET x.y ='), detect('SET x.y ='), detect('SELECT 1 FROM settings WHERE')])
            .to eq([true, true, true])
          expect(events.pluck(:sql)).to eq(['SET x.y =', 'SELECT 1 FROM settings WHERE'])
          expect(events.first[:error]).to be_a(PgQuery::ParseError)
        end

        it 'does not raise on SQL the parser refuses outright', :aggregate_failures do
          expect(detect("SET x.y = 1\0")).to be(true)
          expect(events.size).to eq(1)
        end

        it 'does not raise when reading the tree fails, and counts as session state', :aggregate_failures do
          allow(described_class::PgQueryDetector).to receive(:statement?).and_raise(NoMethodError, 'unexpected node')

          expect(detect('UPDATE t SET a = 1')).to be(true)
          expect(events.map { |payload| [payload[:sql], payload[:error].message] })
            .to eq([['UPDATE t SET a = 1', 'unexpected node']])
        end
      end

      describe 'the cache' do
        it 'caches results per SQL' do
          allow(PgQuery).to receive(:parse).and_call_original
          2.times { handler.session_state_statement?('SET x.y = 1') }

          expect(PgQuery).to have_received(:parse).once
        end

        it 'keeps at most its size, dropping the least recently used', :aggregate_failures do
          small = described_class::PgQueryDetector::Cache.new(2)
          small['a'] = true
          small['b'] = false
          small['a']
          small['c'] = true

          expect([small['a'], small['b'], small['c']]).to eq([true, nil, true])
          expect(small.size).to eq(2)
        end

        it 'is bounded' do
          (described_class::PgQueryDetector::CACHE_SIZE + 10).times { |i| handler.session_state_statement?("SET x.y = #{i}") }

          expect(cache.size).to eq(described_class::PgQueryDetector::CACHE_SIZE)
        end

        it 'skips SQL without a hint word before parsing' do
          allow(PgQuery).to receive(:parse).and_call_original
          handler.session_state_statement?('SELECT 1')

          expect(PgQuery).not_to have_received(:parse)
        end
      end
    end
  end

  describe '.detector' do
    around(:each) do |example|
      saved = ActiveRecord::AsyncConnectionPool.postgresql_detector
      example.run
    ensure
      ActiveRecord::AsyncConnectionPool.postgresql_detector = saved
    end

    let(:pg_query_detector) { described_class::PgQueryDetector }

    it 'uses pg_query under :auto when it loads' do
      ActiveRecord::AsyncConnectionPool.postgresql_detector = :auto

      expect(described_class.detector).to eq(:pg_query)
    end

    it 'falls back to the lexer under :auto when pg_query does not load' do
      ActiveRecord::AsyncConnectionPool.postgresql_detector = :auto
      allow(pg_query_detector).to receive(:available?).and_return(false)

      expect(described_class.detector).to eq(:lexer)
    end

    it 'raises under :pg_query when pg_query does not load', :aggregate_failures do
      allow(pg_query_detector).to receive(:available?).and_return(false)

      expect { ActiveRecord::AsyncConnectionPool.postgresql_detector = :pg_query }
        .to raise_error(ActiveRecord::AsyncConnectionPool::DetectorUnavailableError, /gem 'pg_query'/)
    end

    it 'raises when a PostgreSQL pool is set up under :pg_query and pg_query does not load' do
      ActiveRecord::AsyncConnectionPool.postgresql_detector = :pg_query
      allow(pg_query_detector).to receive(:available?).and_return(false)
      db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new('test', 'primary', { adapter: 'postgresql' })

      expect { described_class.new(db_config, ActiveRecord::AsyncConnectionPool::DatabaseOptions.new(db_config)) }
        .to raise_error(ActiveRecord::AsyncConnectionPool::DetectorUnavailableError)
    end

    it 'accepts strings and refuses unknown detectors', :aggregate_failures do
      ActiveRecord::AsyncConnectionPool.postgresql_detector = 'lexer'

      expect(ActiveRecord::AsyncConnectionPool.postgresql_detector).to eq(:lexer)
      expect { ActiveRecord::AsyncConnectionPool.postgresql_detector = :regex }
        .to raise_error(ArgumentError, /postgresql_detector must be one of auto, pg_query, lexer/)
    end

    it 'defaults to the environment variable, or :auto', :aggregate_failures do
      env_var = 'ASYNC_CONNECTION_POOL_POSTGRESQL_DETECTOR'

      expect(ActiveRecord::AsyncConnectionPool.default_postgresql_detector({})).to eq(:auto)
      expect(ActiveRecord::AsyncConnectionPool.default_postgresql_detector(env_var => 'lexer')).to eq(:lexer)
      expect(ActiveRecord::AsyncConnectionPool.default_postgresql_detector(env_var => '')).to eq(:auto)
      expect { ActiveRecord::AsyncConnectionPool.default_postgresql_detector(env_var => 'nope') }
        .to raise_error(ArgumentError)
    end
  end

  context 'with a raw pool', :postgresql do
    include_context 'with a raw pool postgresql database'

    let(:handler) { raw_pool.handler }
    let(:a)       { pool.checkout }
    let(:b)       { pool.checkout }

    def prepared_statement_names(conn)
      conn.select_values('SELECT name FROM pg_prepared_statements ORDER BY name')
    end

    def widget_query(conn, column = 'id')
      conn.exec_query("SELECT * FROM widgets WHERE #{column} = $1", 'SQL', [1], prepare: true)
    end

    # Binary strings with bytes above ASCII, as from a driver or a serialized value, reach the driver as they are.
    describe 'SQL in a binary string' do
      it 'runs' do
        expect(a.exec_update("UPDATE widgets SET name = 'é' WHERE id = -1".b)).to eq(0)
      end

      it 'is still checked for session state', :aggregate_failures do
        a.execute("SET application_name = 'é'".b)

        expect(a).to be_raw_pinned
        expect(entry_of(a).tainted).to be(true)
      end
    end

    describe 'prepared statements' do
      it 'shares one statement pool per raw connection', :aggregate_failures do
        expect { a.select_all(Widget.where(id: 1).arel) }.not_to raise_error
        expect { b.select_all(Widget.where(id: 1).arel) }.not_to raise_error

        expect(prepared_statement_names(b).size).to eq(1)
        expect(raw_pool.stat[:connections]).to eq(1)
      end

      # The raw connection's statement pool would still list the deallocated statements, and DISCARD ALL also
      # resets the settings recorded for it, so both pin, and the raw connection is reset when the lease ends.
      ['DEALLOCATE ALL', 'DISCARD ALL'].each do |sql|
        it "keeps prepared statements working for the next lease after an unpinned #{sql}", :aggregate_failures do
          widget_query(a)
          conn = pool.lease_connection
          conn.execute(sql)

          expect(conn).to be_raw_pinned
          pool.release_connection
          expect { widget_query(b) }.not_to raise_error
          expect(raw_pool.stat[:connections]).to eq(1)
        end
      end

      context 'with a statement limit' do
        let(:raw_pool_config) { super().merge(statement_limit: 2) }

        it 'deallocates evicted statements on the raw connection they were prepared on', :aggregate_failures do
          widget_query(a, 'id')
          widget_query(a, 'length(name)')
          widget_query(b, 'id + 0')

          expect(prepared_statement_names(b).size).to eq(2)
          expect { widget_query(a, 'id') }.not_to raise_error
          expect(prepared_statement_names(a).size).to eq(2)
        end
      end

      # A schema change from another process does not bump the statement generation, so a cached plan can go stale
      # and the stale-plan handling ActiveRecord applies must still work on pooled raw connections.
      context 'when another process changes the table' do
        let(:outside) do
          config = ActiveRecord::Base.connection_pool.db_config.configuration_hash
          PG.connect(host: config[:host], port: config[:port], user: config[:username], password: config[:password],
                     dbname: config[:database])
        end

        def change_widgets = outside.exec('ALTER TABLE widgets ADD COLUMN stale_plan_spec integer')

        after(:each) do
          outside.exec('ALTER TABLE widgets DROP COLUMN IF EXISTS stale_plan_spec')
          outside.close
        end

        it 'raises PreparedStatementCacheExpired in a transaction, and the retry prepares it again',
           :aggregate_failures do
          a.transaction { widget_query(a) }
          stale = prepared_statement_names(a)
          change_widgets

          expect { a.transaction { widget_query(a) } }.to raise_error(ActiveRecord::PreparedStatementCacheExpired)
          expect { a.transaction { widget_query(a) } }.not_to raise_error
          expect(stale.size).to eq(1)
          expect(prepared_statement_names(a)).not_to include(*stale)
        end

        it 'prepares it again transparently outside a transaction', :aggregate_failures do
          widget_query(a)
          change_widgets

          expect(widget_query(a).columns).to include('stale_plan_spec')
        end
      end

      it 'deallocates statements of an idle raw connection after another adapter clears its cache',
         :aggregate_failures do
        widget_query(a)
        stale = prepared_statement_names(b)
        b.clear_cache!

        expect { widget_query(a) }.not_to raise_error
        expect(stale.size).to eq(1)
        expect(prepared_statement_names(a)).not_to include(*stale)
      end

      it 'deallocates statements of an idle raw connection after the type map is reloaded', :aggregate_failures do
        widget_query(a)
        stale = prepared_statement_names(b)
        b.send(:reload_type_map)

        expect { widget_query(a) }.not_to raise_error
        expect(prepared_statement_names(a)).not_to include(*stale)
      end
    end

    describe 'notice receiver' do
      let(:reported) { [] }

      around(:each) do |example|
        saved = ActiveRecord.db_warnings_action
        reported = self.reported
        ActiveRecord.db_warnings_action = -> (warning) { reported << warning }
        example.run
      ensure
        ActiveRecord.db_warnings_action = saved || :ignore
      end

      before(:each) do
        ActiveRecord::Base.connection.execute(<<~SQL.squish)
          CREATE OR REPLACE FUNCTION async_pool_warn(message text) RETURNS int LANGUAGE plpgsql
          AS $$ BEGIN RAISE WARNING '%', message; RETURN 1; END $$
        SQL
      end

      after(:each) { ActiveRecord::Base.connection.execute('DROP FUNCTION IF EXISTS async_pool_warn(text)') }

      def warn_sql(message) = "SELECT async_pool_warn('#{message}')"

      def pending_warnings(conn) = conn.instance_variable_get(:@notice_receiver_sql_warnings)

      it 'reports warnings to the adapter that ran the statement', :aggregate_failures do
        a.execute(warn_sql('from a'))
        expect(reported.map { |warning| [warning.message, warning.sql] }).to eq([['from a', warn_sql('from a')]])
        expect(pending_warnings(b)).to be_empty

        b.execute(warn_sql('from b'))
        expect(reported.map(&:message)).to eq(['from a', 'from b'])
        expect(reported.last.sql).to eq(warn_sql('from b'))
        expect(pending_warnings(a)).to be_empty
      end

      # Disconnecting an adapter no longer reconfigures the raw connections other adapters left idle.
      it 'reports warnings on a raw connection configured while they were ignored', :aggregate_failures do
        action = ActiveRecord.db_warnings_action
        ActiveRecord.db_warnings_action = :ignore
        expect { a.execute(warn_sql('ignored')) }.to output(/WARNING:  ignored/).to_stderr
        expect(pending_warnings(a)).to be_empty

        ActiveRecord.db_warnings_action = action
        a.execute(warn_sql('reported'))
        expect(reported.map(&:message)).to eq(['reported'])
      end
    end

    describe 'session setters' do
      def set_statements(pattern, &) = capture_sql(&).grep(pattern)

      describe 'schema_search_path=' do
        before(:each) { ActiveRecord::Base.connection.execute('CREATE SCHEMA IF NOT EXISTS a_schema') }
        after(:each)  { ActiveRecord::Base.connection.execute('DROP SCHEMA IF EXISTS a_schema') }

        it 'applies the adapter’s search path only while it is attached', :aggregate_failures do
          default = b.select_value('SHOW search_path')
          a.schema_search_path = 'a_schema,public'

          expect(a).not_to be_attached
          expect(set_statements(/SET search_path/) { expect(b.select_value('SHOW search_path')).to eq(default) })
            .to eq(["SET search_path TO #{default}"])
          expect(set_statements(/SET search_path/) do
            expect(a.select_value('SHOW search_path')).to eq('a_schema, public')
          end).to eq(['SET search_path TO a_schema,public'])
          expect(set_statements(/SET search_path/) { a.select_value('SELECT 1') }).to be_empty
          expect(a.schema_search_path).to eq('a_schema,public')
        end

        it 'never pins or taints', :aggregate_failures do
          a.schema_search_path = 'a_schema,public'

          expect(a).not_to be_raw_pinned
          expect(raw_pool.stat[:connections]).to eq(1)
          expect(set_statements(/DISCARD/) { b.select_value('SELECT 1') }).to be_empty
        end
      end

      describe 'client_min_messages=' do
        it 'applies the adapter’s level only while it is attached', :aggregate_failures do
          a.client_min_messages = 'notice'

          expect(a).not_to be_attached
          expect(set_statements(/SET client_min_messages/) { expect(b.client_min_messages).to eq('warning') })
            .to eq(["SET client_min_messages TO 'warning'"])
          expect(set_statements(/SET client_min_messages/) { expect(a.client_min_messages).to eq('notice') })
            .to eq(["SET client_min_messages TO 'notice'"])
          expect(set_statements(/SET client_min_messages/) { a.select_value('SELECT 1') }).to be_empty
        end
      end

      describe 'session_auth=' do
        let(:role) { 'async_connection_pool_spec_role' }

        before(:each) do
          ActiveRecord::Base.connection.execute(<<~SQL.squish)
            DO $$ BEGIN CREATE ROLE #{role}; EXCEPTION WHEN duplicate_object THEN NULL; END $$
          SQL
        end

        after(:each) do
          ActiveRecord::Base.connection_handler.remove_connection_pool(raw_pool_owner)
          ActiveRecord::Base.connection.execute("DROP ROLE IF EXISTS #{role}")
        end

        it 'applies the adapter’s session user only while it is attached', :aggregate_failures do
          user = b.select_value('SELECT current_user')
          a.session_auth = role

          expect(set_statements(/SET SESSION AUTHORIZATION/) do
            expect(b.select_value('SELECT current_user')).to eq(user)
          end).to eq(['SET SESSION AUTHORIZATION DEFAULT'])
          expect(set_statements(/SET SESSION AUTHORIZATION/) do
            expect(a.select_value('SELECT current_user')).to eq(role)
          end).to eq(["SET SESSION AUTHORIZATION #{role}"])
          expect(set_statements(/SET SESSION AUTHORIZATION/) { a.select_value('SELECT 1') }).to be_empty
        end

        context 'with a role in variables' do
          let(:raw_pool_config) { super().merge(variables: { role: }) }

          it 'restores the configured role with the configured session user', :aggregate_failures do
            expect(b.select_value('SELECT current_user')).to eq(role)
            a.session_auth = 'async_connection_pool'

            expect(a.select_value('SELECT current_user')).to eq('async_connection_pool')
            expect(b.select_value('SELECT current_user')).to eq(role)
          end
        end
      end

      context 'with settings in variables' do
        before(:each) { ActiveRecord::Base.connection.execute('CREATE SCHEMA IF NOT EXISTS a_schema') }
        after(:each)  { ActiveRecord::Base.connection.execute('DROP SCHEMA IF EXISTS a_schema') }

        let(:raw_pool_config) do
          super().merge(schema_search_path: 'public',
                        variables: { client_min_messages: 'notice', search_path: 'a_schema' })
        end

        it 'restores the values variables: set, not the ones they override', :aggregate_failures do
          expect(b.client_min_messages).to eq('notice')
          expect(b.select_value('SHOW search_path')).to eq('a_schema')
          a.client_min_messages = 'debug1'
          a.schema_search_path = 'public'

          expect(b.client_min_messages).to eq('notice')
          expect(b.select_value('SHOW search_path')).to eq('a_schema')
          expect(a.client_min_messages).to eq('debug1')
          expect(a.select_value('SHOW search_path')).to eq('public')
        end
      end
    end

    describe 'default timezone' do
      around(:each) do |example|
        saved_timezone = ActiveRecord.default_timezone
        saved_tz = ENV.fetch('TZ', nil)
        ENV['TZ'] = 'America/New_York'
        example.run
      ensure
        ActiveRecord.default_timezone = saved_timezone
        ENV['TZ'] = saved_tz
      end

      let(:sql) { "SELECT TIMESTAMP '2026-01-01 12:00:00'" }

      it 'decodes timestamps per the attached adapter’s timezone', :aggregate_failures do
        ActiveRecord.default_timezone = :utc
        expect(a.select_value(sql)).to eq(Time.utc(2026, 1, 1, 12))

        ActiveRecord.default_timezone = :local
        expect(b.select_value(sql)).to eq(Time.utc(2026, 1, 1, 17)) # noon in New York

        ActiveRecord.default_timezone = :utc
        expect(a.select_value(sql)).to eq(Time.utc(2026, 1, 1, 12))
        expect(b.select_value(sql)).to eq(Time.utc(2026, 1, 1, 12))
      end

      # The new raw connection has no timestamp decoder yet, so the adapter must not reuse the old one's while
      # `configure_connection` runs its first statements.
      it 'decodes per the new timezone after reconnecting to a new raw connection', :aggregate_failures do
        ActiveRecord.default_timezone = :utc
        expect(a.select_value(sql)).to eq(Time.utc(2026, 1, 1, 12))

        ActiveRecord.default_timezone = :local
        a.pin do
          a.reconnect!
          expect(a.select_value(sql)).to eq(Time.utc(2026, 1, 1, 17))
        end
      end
    end

    describe 'SET inside a transaction' do
      it 'pins, then resets the raw connection with DISCARD ALL when the lease ends', :aggregate_failures do
        conn = pool.lease_connection
        conn.transaction { conn.execute("SET x.y = '1'") }
        raw = raw_of(conn)

        expect(conn).to be_raw_pinned
        expect(set_statements(/DISCARD ALL/) { pool.release_connection }).to eq(['DISCARD ALL'])
        expect(b.select_value('SHOW x.y')).to eq('')
        expect(b.pin { raw_of(b) }).to equal(raw)
      end

      def set_statements(pattern, &) = capture_sql(&).grep(pattern)
    end

    describe 'DO blocks and CALL' do
      let(:do_block) { "DO $$ BEGIN PERFORM set_config('app.x', '1', false); END $$" }

      def setting(conn) = conn.select_value("SELECT current_setting('app.x', true)")

      it 'pins a DO block, then resets the raw connection when the lease ends', :aggregate_failures do
        conn = pool.lease_connection
        conn.execute(do_block)

        expect(conn).to be_raw_pinned
        expect(setting(conn)).to eq('1')
        pool.release_connection
        expect(setting(b)).to be_blank
      end

      it 'pins CALL', :aggregate_failures do
        conn = pool.lease_connection
        conn.execute('CREATE OR REPLACE PROCEDURE async_connection_pool_noop() LANGUAGE sql AS $$ SELECT 1 $$')
        expect(conn).not_to be_raw_pinned

        conn.execute('CALL async_connection_pool_noop()')
        expect(conn).to be_raw_pinned
      ensure
        pool.with_connection { |other| other.execute('DROP PROCEDURE IF EXISTS async_connection_pool_noop()') }
      end

      it 'pins a procedure created in pg_temp' do
        conn = pool.lease_connection
        conn.execute('CREATE PROCEDURE pg_temp.noop() LANGUAGE sql AS $$ SELECT 1 $$')
        expect(conn).to be_raw_pinned
      end

      describe 'warnings raised inside a pinned statement' do
        let(:log) { StringIO.new }

        around(:each) do |example|
          saved = ActiveRecord.db_warnings_action
          example.run
        ensure
          ActiveRecord.db_warnings_action = saved || :ignore
        end

        before(:each, :procedure) do
          pool.with_connection do |conn|
            conn.execute(<<~SQL.squish)
              CREATE OR REPLACE PROCEDURE async_pool_warn_proc() LANGUAGE plpgsql
              AS $$ BEGIN RAISE WARNING 'from call'; END $$
            SQL
          end
        end

        after(:each, :procedure) do
          pool.with_connection { |conn| conn.execute('DROP PROCEDURE IF EXISTS async_pool_warn_proc()') }
        end

        def logged(conn)
          saved = conn.instance_variable_get(:@logger)
          saved_base = ActiveRecord::Base.logger
          conn.instance_variable_set(:@logger, ActiveRecord::Base.logger = ActiveSupport::Logger.new(log))
          yield
          log.string
        ensure
          ActiveRecord::Base.logger = saved_base
          conn.instance_variable_set(:@logger, saved)
        end

        def expect_released
          pool.release_connection
          expect(raw_pool.stat.values_at(:busy, :pinned)).to eq([0, 0])
        end

        {
          'a DO block' => ['from do', "DO $$ BEGIN RAISE WARNING 'from do'; END $$"],
          'CALL'       => ['from call', 'CALL async_pool_warn_proc()'],
        }.each do |name, (message, sql)|
          it "still logs the SQL warning of #{name} next to the pin warning", :aggregate_failures,
             procedure: name == 'CALL' do
            ActiveRecord.db_warnings_action = :log
            conn = pool.lease_connection
            output = logged(conn) { conn.execute(sql) }

            expect(output).to include("[ActiveRecord::SQLWarning] #{message}").and include('leaves state in')
            expect(conn).to be_raw_pinned
            expect_released
          end

          it "raises the SQL warning of #{name} as an SQLWarning", :aggregate_failures,
             procedure: name == 'CALL' do
            ActiveRecord.db_warnings_action = :raise
            conn = pool.lease_connection

            expect { conn.execute(sql) }.to raise_error(ActiveRecord::SQLWarning) { |error|
              expect(error.message).to eq(message)
              expect(error.connection_pool).to eq(pool)
            }
            expect(conn).to be_raw_pinned
            expect_released
          end
        end
      end

      context 'with session_state: :raise' do
        let(:raw_pool_config) { super().merge(session_state: :raise) }

        it 'raises before the DO block runs' do
          expect { a.execute(do_block) }.to raise_error(ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError)
        end

        it 'raises on CALL' do
          expect { a.execute('CALL p()') }.to raise_error(ActiveRecord::AsyncConnectionPool::UnpinnedSessionStateError)
        end
      end
    end

    describe '#reset' do
      it 'runs DISCARD ALL then configures the connection again', :aggregate_failures do
        a.pin do
          a.execute('SET intervalstyle = postgres')
          sqls = capture_sql { expect(handler.reset(a, entry_of(a))).to be(true) }

          expect(sqls.index('DISCARD ALL')).to be < sqls.index('SET intervalstyle = iso_8601')
          expect(a.select_value('SHOW intervalstyle')).to eq('iso_8601')
        end
      end
    end

    describe 'advisory locks' do
      def advisory_locks = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
        SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = 4242
      SQL

      it 'pins from get_advisory_lock until the matching release_advisory_lock', :aggregate_failures do
        expect(a.get_advisory_lock(4242)).to be(true)
        expect(a.get_advisory_lock(4242)).to be(true)
        expect([a.raw_pinned?, a.attached?]).to eq([true, true])

        expect(a.release_advisory_lock(4242)).to be(true)
        expect(a).to be_raw_pinned

        expect(a.release_advisory_lock(4242)).to be(true)
        expect([a.raw_pinned?, a.attached?]).to eq([false, false])
        expect(capture_sql { b.select_value('SELECT 1') }).not_to include('DISCARD ALL')
        expect(advisory_locks).to eq(0)
      end

      it 'does not pin when the lock is not acquired', :aggregate_failures do
        other = ActiveRecord::Base.connection
        other.get_advisory_lock(4242)

        expect(a.get_advisory_lock(4242)).to be(false)
        expect(a).not_to be_raw_pinned
      ensure
        other&.release_advisory_lock(4242)
      end

      it 'releases a lock still held when the lease ends', :aggregate_failures do
        conn = pool.lease_connection
        conn.get_advisory_lock(4242)
        pool.release_connection

        expect(advisory_locks).to eq(0)
        expect(raw_pool.stat[:connections]).to eq(1)
      end

      # The lexer documents this form as a limitation.
      context 'when taken through a quoted function name under pg_query' do
        around(:each) do |example|
          saved = ActiveRecord::AsyncConnectionPool.postgresql_detector
          ActiveRecord::AsyncConnectionPool.postgresql_detector = :pg_query
          example.run
        ensure
          ActiveRecord::AsyncConnectionPool.postgresql_detector = saved
        end

        it 'pins, and the reset releases the lock when the lease ends', :aggregate_failures do
          conn = pool.lease_connection
          conn.execute('SELECT pg_catalog."pg_advisory_lock"(4242)')

          expect(conn).to be_raw_pinned
          expect(advisory_locks).to eq(1)
          pool.release_connection
          expect(advisory_locks).to eq(0)
        end
      end

      context 'with session_state: :raise' do
        let(:raw_pool_config) { super().merge(session_state: :raise) }

        it 'takes and releases the lock' do
          expect([a.get_advisory_lock(4242), a.release_advisory_lock(4242)]).to eq([true, true])
        end
      end
    end

    describe '#clean?' do
      it 'is false while the transaction status is not idle', :aggregate_failures do
        a.transaction do
          a.execute('SELECT 1')
          expect(handler.clean?(entry_of(a))).to be(false)
        end
        a.pin { expect(handler.clean?(entry_of(a))).to be(true) }
      end
    end

    describe 'a fiber stopped inside a transaction' do
      it 'rolls back without attaching another raw connection', :aggregate_failures do
        a
        raised = nil
        attaches = 0
        callback = -> (*) { attaches += 1 }
        ActiveSupport::Notifications.subscribed(callback, 'attach.active_record_async_connection_pool') do
          Sync do |task|
            sleeper = task.async do
              a.transaction do
                a.execute('SELECT 1')
                a.transaction(requires_new: true) { a.select_value('SELECT pg_sleep(5)') }
              end
            rescue Exception => error # rubocop:disable Lint/RescueException
              raised = error
              raise
            end
            sleep(0.05)
            sleeper.stop
          end
        end

        expect(raised).to be_a(Async::Stop)
        expect(attaches).to eq(1)
        expect(raw_pool.stat[:connections]).to eq(0)
        expect(a.transaction_open?).to be(false)
        expect(a.select_value('SELECT 1')).to eq(1)
      end
    end

    describe 'a statement timed out inside a transaction' do
      after(:each) { ActiveRecord::Base.connection.execute("DELETE FROM widgets WHERE name = 'lost-commit'") }

      it 'refuses COMMIT when the timeout is rescued', :aggregate_failures do
        committed = false
        Sync do |task|
          expect do
            a.transaction do
              a.execute("INSERT INTO widgets (name) VALUES ('lost-commit')")
              a.current_transaction.after_commit { committed = true }
              begin
                task.with_timeout(0.05) { a.select_value('SELECT pg_sleep(5)') }
              rescue Async::TimeoutError, ActiveRecord::StatementInvalid
                nil
              end
            end
          end.to raise_error(ActiveRecord::ConnectionFailed, /transaction was lost/)
        end

        expect(committed).to be(false)
        expect(ActiveRecord::Base.connection.select_value(<<~SQL.squish)).to eq(0)
          SELECT count(*) FROM widgets WHERE name = 'lost-commit'
        SQL
      end
    end

    describe 'a stopped fiber' do
      it 'removes the raw connection its statement was running on', :aggregate_failures do
        a
        Sync do |task|
          sleeper = task.async { a.select_value('SELECT pg_sleep(5)') }
          sleep(0.05)
          sleeper.stop
        end

        expect(raw_pool.stat[:connections]).to eq(0)
        expect(a).not_to be_attached
        expect(b.select_value('SELECT 1')).to eq(1)
      end
    end

    describe 'fork' do
      it 'leaves the parent’s session open when the child discards and finishes its raw connections',
         :aggregate_failures do
        conn = pool.lease_connection
        conn.execute('SELECT 1')
        raw = conn.pin { raw_of(conn) }

        pid = Process.fork do
          pool.discard!
          raw.finish
          Process.exit!(0)
        end
        Process.wait(pid)

        expect(conn.select_value('SELECT 1')).to eq(1)
        expect(conn.pin { raw_of(conn) }).to equal(raw)
      end
    end
  end
end
