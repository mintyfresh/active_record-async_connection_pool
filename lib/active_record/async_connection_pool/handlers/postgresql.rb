# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      # `pg` waits on sockets through the fiber scheduler, so queries yield. The adapter caches state that lives in
      # the database session (prepared statements, the notice receiver, `search_path`, the timestamp decoder), so that
      # state is kept per raw connection in `RawEntry#state` and handed to whichever adapter attaches:
      #
      # - `:statements`: the raw connection's statement pool, and `:generation`, the raw pool's statement generation
      #   it was last cleared under.
      # - `:settings`: the session settings applied on the raw connection, and `:defaults`, those it was configured
      #   with. The adapter's own values are reconciled against them on attach.
      # - `:mapped_default_timezone`, `:timestamp_decoder`, `:type_map_for_results`: the result decoding set up on the
      #   raw connection.
      class PostgreSQL < Handler
        # An applied setting whose value is not known, eg. one set inside a transaction that may roll back.
        UNKNOWN = Object.new.freeze

        # Every pattern below needs one of these words, so most statements skip lexing.
        HINT = /set|listen|prepare|temp|pg_temp|declare|advisory|load|do|call|discard|deallocate/i

        # Matched against the code view, where comments are a space, so `PREPARE/**/p` reads as `PREPARE p`.
        #
        # `DO` and `CALL` run server-side code, whose dollar-quoted body is blanked, so they count whatever they do
        # (`SET`, `set_config(..., false)`, advisory locks, temp tables).
        #
        # An object created in `pg_temp` is a temp object, and `pg_temp` is searched first, so it would shadow a table
        # of the same name for every fiber the raw connection serves next.
        #
        # Transaction-scoped forms (`SET LOCAL`, `pg_advisory_xact_lock`, `ON COMMIT DROP`, `set_config(..., true)`)
        # end with the transaction, so they are not session state. `set_config` matches unless its third argument is
        # the literal `true`.
        #
        # `DISCARD ALL` and `DEALLOCATE` clear state the raw connection's records still list (its statement pool, its
        # settings), so the raw connection is reset to bring them back in line. Other `DISCARD`s and `UNLISTEN` only
        # clear what was pinned when it was made.
        SESSION_STATE_CODE_PATTERNS = [
          /\ARESET\b/,
          /\ALISTEN\b/,
          /\APREPARE\s+(?!TRANSACTION\b)/,
          /\ALOAD\b/,
          /\ADISCARD\s+ALL\b/,
          /\ADEALLOCATE\b/,
          /\ASET\s+(?!(?:LOCAL|TRANSACTION|CONSTRAINTS)\b(?!\s*\.))/,
          /\A(?:DO|CALL)\b/,
          /\ACREATE\s+(?:OR\s+REPLACE\s+)?(?:(?:GLOBAL|LOCAL)\s+)?TEMP(?:ORARY)?\s(?!.*\bON\s+COMMIT\s+DROP\b)/m,
          /\ACREATE\s+(?:\w+\s+)*?pg_temp\s*\.(?!.*\bON\s+COMMIT\s+DROP\b)/m,
          /\A(?:SELECT|WITH)\b.*\bINTO\s+(?:(?:GLOBAL|LOCAL)\s+)?TEMP(?:ORARY)?\b/m,
          /\A(?:SELECT|WITH)\b.*(?<!\bINSERT )\bINTO\s+(?:UNLOGGED\s+)?(?:TABLE\s+)?pg_temp\s*\./m,
          /\ADECLARE\b.*?\bWITH\s+HOLD\b/m,
          /\bpg_(?:try_)?advisory_lock(?:_shared)?\s*\(/,
          /\bset_config\s*\((?![^,()]*,[^,()]*,\s*true\s*\))/,
        ].freeze

        class << self
          # Appends a notice to the warnings of the adapter attached to the raw connection, as the receiver
          # ActiveRecord installs does for the adapter that configured it. ActiveRecord installs its receiver only
          # while `db_warnings_action` is set, and relies on reconnecting to install it once it is; a raw connection
          # outlives the adapter's reconnects, so the action is checked here instead. Unset, the notice goes to
          # stderr, as libpq's default receiver prints it.
          #
          #: (untyped adapter, untyped result) -> void
          def route_notice(adapter, result) # :nodoc:
            return $stderr.write(result.error_message) unless ActiveRecord.db_warnings_action # rubocop:disable Rails/Output
            return unless adapter

            warning = ActiveRecord::SQLWarning.new(
              result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY),
              result.error_field(PG::Result::PG_DIAG_SQLSTATE),
              result.error_field(PG::Result::PG_DIAG_SEVERITY),
              nil,
              adapter.pool
            )
            adapter.instance_variable_get(:@notice_receiver_sql_warnings) << warning
          end

          # The detector `postgresql_detector` resolves to: `:pg_query` or `:lexer`. Raises
          # `DetectorUnavailableError` for `:pg_query` when the pg_query gem can't be loaded.
          #
          #: () -> Symbol
          def detector
            case AsyncConnectionPool.postgresql_detector
            when :lexer then :lexer
            when :pg_query
              PgQueryDetector.load!
              :pg_query
            else PgQueryDetector.available? ? :pg_query : :lexer
            end
          end
        end

        # Resolves the detector, so a missing pg_query is found when the pool is set up rather than on a query.
        #
        #: (ActiveRecord::DatabaseConfigurations::DatabaseConfig db_config, DatabaseOptions options) -> void
        def initialize(db_config, options)
          super
          self.class.detector
        end

        #: () -> Symbol
        def sql_dialect
          :postgresql
        end

        #: () -> Array[Regexp | String]
        def session_state_code_patterns
          SESSION_STATE_CODE_PATTERNS
        end

        # The keyword prefilter applies to both detectors: every form either one detects needs one of its words.
        #
        #: (String sql) -> bool
        def session_state_statement?(sql)
          return false unless sql.match?(HINT)

          self.class.detector == :pg_query ? PgQueryDetector.session_state?(sql) : super
        end

        # Hands the raw connection's session state to the adapter, then brings the session's settings in line with
        # the adapter's. A raw connection not configured yet (`reconnect!`) only gets its statement pool:
        # `configure_connection` follows and records the rest.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def adopt(adapter, entry)
          take_configuration(adapter, entry)
          adopt_statements(adapter, entry)
          state = entry.state
          return unless state.key?(:settings)

          adapter.instance_variable_set(:@mapped_default_timezone, state[:mapped_default_timezone])
          adapter.instance_variable_set(:@timestamp_decoder, state[:timestamp_decoder])
          adapter.instance_variable_set(:@type_map_for_results, state[:type_map_for_results])
          adapter.without_session_state_detection do
            adapter.send(:async_pg_load_type_map) unless adapter.instance_variable_get(:@type_map)
            reconcile(adapter, entry)
          end
        end

        # The timezone the raw connection decodes timestamps in may have changed while attached.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def release(adapter, entry)
          if entry.state.key?(:settings)
            entry.state[:mapped_default_timezone] = adapter.instance_variable_get(:@mapped_default_timezone)
            entry.state[:timestamp_decoder] = adapter.instance_variable_get(:@timestamp_decoder)
          end
          adapter.instance_variable_set(:@statements, nil)
        end

        # Called by the adapter after `configure_connection` runs on its attached raw connection.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def configured(adapter, entry) # :nodoc:
          take_configuration(adapter, entry)
        end

        # What `configure_connection` left on the adapter's raw connection, read before the adapter's own values are
        # restored. `variables:` are applied after the settings ActiveRecord caches, so a setting they name is read
        # back from the session. `role` is not reconciled, but `SET SESSION AUTHORIZATION` resets it, so a configured
        # one is kept to restore with the configured session user.
        #
        #: (untyped adapter) -> Hash[Symbol, untyped]
        def configuration(adapter) # :nodoc:
          config = adapter.instance_variable_get(:@config)
          variables = config.fetch(:variables, {}).to_h.transform_keys { |name| name.to_s.downcase }
          configured = lambda do |name, default|
            variables.key?(name) ? adapter.send(:query_value, "SHOW #{name}", 'SCHEMA') : default
          end
          {
            raw: adapter.instance_variable_get(:@raw_connection),
            settings: {
              session_auth: configured.call('session_authorization', nil),
              search_path: configured.call('search_path', adapter.instance_variable_get(:@schema_search_path)),
              client_min_messages: configured.call('client_min_messages', (config[:min_messages] || 'warning').to_s),
            }.freeze,
            role: configured.call('role', nil),
            mapped_default_timezone: adapter.instance_variable_get(:@mapped_default_timezone),
            timestamp_decoder: adapter.instance_variable_get(:@timestamp_decoder),
            type_map_for_results: adapter.instance_variable_get(:@type_map_for_results),
          }
        end

        # Applies a session setting through the adapter's setter, on its attached raw connection. Inside a transaction
        # the value may roll back, so it is recorded as unknown and applied again on the next attach.
        #
        #: (untyped adapter, RawEntry entry, Symbol key, untyped value) -> void
        def set_session(adapter, entry, key, value) # :nodoc:
          settings = entry.state[:settings] ||= {}
          return if settings.fetch(key, UNKNOWN) == value

          apply(adapter, entry, key, value, materialize_transactions: true)
          settings[key] = entry.raw.transaction_status == PG::PQTRANS_IDLE ? value : UNKNOWN
        end

        # `DISCARD ALL` clears every kind of session state (settings, prepared statements, temp tables, `LISTEN`,
        # advisory locks, held cursors), then the adapter configures the connection again.
        #
        #: (untyped adapter, RawEntry entry) -> bool
        def reset(adapter, entry) # rubocop:disable Naming/PredicateMethod
          raw = entry.raw
          return false if raw.finished? || raw.transaction_status != PG::PQTRANS_IDLE

          adapter.without_session_state_detection do
            adapter.send(:internal_execute, 'DISCARD ALL', 'SCHEMA', materialize_transactions: false)
            entry.state.delete(:settings)
            entry.state[:statements]&.reset
            adapter.send(:async_configure)
          end
          true
        end

        #: (RawEntry entry) -> bool
        def clean?(entry)
          raw = entry.raw
          !raw.finished? && raw.status == PG::CONNECTION_OK && raw.transaction_status == PG::PQTRANS_IDLE
        end

        #: (untyped raw) -> void
        def close(raw)
          raw.close unless raw.finished?
        end

        #: (untyped raw) -> bool
        def healthy?(raw)
          return false if raw.finished? || raw.status != PG::CONNECTION_OK

          raw.query(';')
          true
        rescue PG::Error
          false
        end

        # Points the socket at /dev/null, as `PostgreSQLAdapter#discard!` does, so freeing the connection in the
        # child cannot end the parent's session.
        #
        #: (untyped raw) -> void
        def discard(raw)
          raw.socket_io.reopen(IO::NULL)
        rescue StandardError
          nil
        end

        #: (untyped raw) -> bool
        def in_flight?(raw)
          !raw.finished? && raw.transaction_status == PG::PQTRANS_ACTIVE
        end

      private

        # Records what the adapter's `configure_connection` set up, if it ran on this raw connection, and routes its
        # notices to whichever adapter is attached.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def take_configuration(adapter, entry)
          configuration = adapter.instance_variable_get(:@async_pg_configured)
          return unless configuration && configuration[:raw].equal?(entry.raw)

          adapter.instance_variable_set(:@async_pg_configured, nil)
          state = entry.state
          state[:defaults] = configuration[:settings]
          state[:role] = configuration[:role]
          state[:settings] = configuration[:settings].dup
          state[:mapped_default_timezone] = configuration[:mapped_default_timezone]
          state[:timestamp_decoder] = configuration[:timestamp_decoder]
          state[:type_map_for_results] = configuration[:type_map_for_results]
          route_notices(entry)
        end

        #: (RawEntry entry) -> void
        def route_notices(entry)
          entry.raw.set_notice_receiver { |result| self.class.route_notice(entry.owner, result) }
        end

        # Statements prepared under an older generation may be stale (see `RawPool#statement_generation`), so they
        # are deallocated on this raw connection first.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def adopt_statements(adapter, entry)
          state = entry.state
          statements = state[:statements] ||= adapter.send(:build_statement_pool)
          statements.instance_variable_set(:@connection, adapter)
          adapter.instance_variable_set(:@statements, statements)

          generation = adapter.async_raw_pool.statement_generation
          statements.clear if state.key?(:generation) && state[:generation] != generation
          state[:generation] = generation
        end

        #: (untyped adapter, RawEntry entry) -> void
        def reconcile(adapter, entry)
          settings = entry.state[:settings]
          desired(adapter, entry).each do |key, value|
            next if settings.fetch(key, UNKNOWN) == value

            apply(adapter, entry, key, value, materialize_transactions: false)
            settings[key] = value
          end
        end

        # The adapter's values, or the configured ones where the adapter has none.
        #
        #: (untyped adapter, RawEntry entry) -> Hash[Symbol, untyped]
        def desired(adapter, entry)
          defaults = entry.state[:defaults]
          {
            session_auth: adapter.instance_variable_get(:@async_pg_session_auth) || defaults[:session_auth],
            search_path: adapter.instance_variable_get(:@schema_search_path) || defaults[:search_path],
            client_min_messages: adapter.instance_variable_get(:@async_pg_min_messages) ||
              defaults[:client_min_messages],
          }
        end

        # Values come from the adapter's setters, as ActiveRecord interpolates them, or from `SHOW` for the configured
        # session user, which is quoted. Restoring the configured session user restores the configured role too.
        #
        #: (untyped adapter, RawEntry entry, Symbol key, untyped value, materialize_transactions: bool) -> void
        def apply(adapter, entry, key, value, materialize_transactions:)
          case key
          when :search_path then statements = ["SET search_path TO #{value}"]
          when :client_min_messages then statements = ["SET client_min_messages TO '#{value}'"]
          else statements = session_auth_statements(adapter, entry, value)
          end
          statements.each { |sql| adapter.send(:internal_execute, sql, 'SCHEMA', materialize_transactions:) }
        end

        #: (untyped adapter, RawEntry entry, String? user) -> Array[String]
        def session_auth_statements(adapter, entry, user)
          defaults = entry.state[:defaults] || {}
          return ["SET SESSION AUTHORIZATION #{user || 'DEFAULT'}"] unless user == defaults[:session_auth]

          role = entry.state[:role]
          ["SET SESSION AUTHORIZATION #{user ? adapter.quote(user) : 'DEFAULT'}",
           *("SET SESSION role TO #{adapter.quote(role)}" if role),]
        end
      end
    end

    Handler.register('ActiveRecord::ConnectionAdapters::PostgreSQLAdapter', Handlers::PostgreSQL,
                     load_hook: :active_record_postgresqladapter,
                     excludes: ['ActiveRecord::ConnectionAdapters::CockroachDBAdapter'])
  end
end

require 'active_record/async_connection_pool/handlers/postgresql/adapter_methods'
require 'active_record/async_connection_pool/handlers/postgresql/pg_query_detector'
