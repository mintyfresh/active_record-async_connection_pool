# typed: true
# frozen_string_literal: true

require 'uri'

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      # SQLite runs in-process, so a query blocks the thread; pooling still frees idle fibers' connections. State kept
      # per raw connection in `RawEntry#state`:
      #
      # - `:statements`: the raw connection's statement pool.
      # - `:previous_read_uncommitted`: the `read_uncommitted` setting to restore when the `read_uncommitted`
      #   transaction open on the raw connection ends.
      class SQLite3 < Handler
        # Every pattern below needs one of these words, so most statements skip lexing.
        HINT = /pragma|attach|detach|temp|load_extension/i

        # A schema or pragma name. Quoted names are blanked to `''` in the code view.
        NAME = %q{(?:[\p{Alnum}_]+|'')}

        # Pragmas that take an argument without changing the session: they list, check or act on the database.
        ARGUMENT_PRAGMAS = %w[
          table_info table_xinfo table_list index_info index_xinfo index_list foreign_key_list foreign_key_check
          integrity_check quick_check wal_checkpoint incremental_vacuum optimize
        ].freeze

        # `PRAGMA name` and `PRAGMA name(table)` read; `PRAGMA name = value` and `PRAGMA name(value)` set. A temp
        # object lives in the connection's `temp` schema, as does what `ATTACH` and `load_extension` add.
        SESSION_STATE_CODE_PATTERNS = [
          /\APRAGMA\s+(?:#{NAME}\s*\.\s*)?#{NAME}\s*=/o,
          /\APRAGMA\s+(?:#{NAME}\s*\.\s*)?(?!(?:#{ARGUMENT_PRAGMAS.join('|')})\s*\()#{NAME}\s*\(/o,
          /\AATTACH\b/,
          /\ADETACH\b/,
          /\ACREATE\s+TEMP(?:ORARY)?\b/,
          /\ACREATE\s+(?:UNIQUE\s+|VIRTUAL\s+)?(?:TABLE|VIEW|TRIGGER|INDEX)\s+
            (?:IF\s+NOT\s+EXISTS\s+)?(?:temp|'')\s*\./x,
          /\bload_extension\s*\(/,
        ].freeze

        # Whether the database is in memory and private to each connection, as the adapter decides for `:memory:`,
        # extended to `file:` URIs: `file::memory:` or `mode=memory`, unless `cache=shared`.
        #
        #: (String database) -> bool
        def self.memory_database?(database)
          return true if database == ':memory:'
          return false unless database.start_with?('file:')

          path, query = database.delete_prefix('file:').split('?', 2)
          params = URI.decode_www_form(query.to_s).to_h
          (path == ':memory:' || params['mode'] == 'memory') && params['cache'] != 'shared'
        end

        # Each connection to a private in-memory database sees its own database, so there is only one.
        #
        #: (Integer requested) -> Integer
        def max_raw_connections(requested)
          private_memory_database? ? 1 : requested
        end

        # Closing the only raw connection to a private in-memory database would delete the database, so it is kept
        # even when its session state is unknown. Every fiber shares that one connection by design anyway.
        #
        #: () -> bool
        def private_memory_database?
          return @private_memory_database if defined?(@private_memory_database)

          @private_memory_database = self.class.memory_database?(db_config.database.to_s)
        end

        # Prepared statements belong to the raw connection they were prepared on, so the adapter uses that
        # connection's statement pool while attached. Statements cached under an older statement generation (see
        # `RawPool#statement_generation`) are finalized first: the driver keeps the columns a statement was prepared
        # with, so after a schema change they would read rows with the old columns.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def adopt(adapter, entry)
          state = entry.state
          statements = state[:statements] ||= adapter.send(:build_statement_pool)
          adapter.instance_variable_set(:@statements, statements)

          generation = adapter.async_raw_pool.statement_generation
          statements.clear if state.key?(:generation) && state[:generation] != generation
          state[:generation] = generation
        end

        #: () -> Symbol
        def sql_dialect
          :sqlite
        end

        #: () -> Array[Regexp | String]
        def session_state_code_patterns
          SESSION_STATE_CODE_PATTERNS
        end

        #: (String sql) -> bool
        def session_state_statement?(sql)
          sql.match?(HINT) && super
        end

        # A `read_uncommitted` setting not restored leaves the raw connection in an unknown state. A transaction left
        # open on a private in-memory database is rolled back, since that raw connection is kept regardless.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def release(adapter, entry)
          entry.taint! if entry.state.key?(:previous_read_uncommitted)
          adapter.instance_variable_set(:@statements, nil)
          raw = entry.raw
          return unless private_memory_database? && !raw.closed? && raw.transaction_active?

          begin
            raw.rollback
          rescue StandardError
            nil
          end
        end

        # SQLite has no way to clear a connection's session (pragmas, temp schema, attached databases), so a tainted
        # raw connection is closed. On a private in-memory database it is kept instead, with a warning, once per raw
        # connection, that its session state carries over.
        #
        #: (untyped adapter, RawEntry entry) -> bool
        def reset(adapter, entry) # rubocop:disable Naming/PredicateMethod
          return false unless private_memory_database?

          unless entry.state[:session_state_warned]
            entry.state[:session_state_warned] = true
            (adapter&.logger || ActiveRecord::Base.logger)&.warn(
              "Session state on the in-memory SQLite database #{db_config.database.inspect} cannot be reset, so it " \
              'carries over to whichever fiber uses the database next.'
            )
          end
          true
        end

        # A raw connection still in a transaction after `release` tried to roll it back is broken, so it is closed
        # even on a private in-memory database: the next fiber would see its uncommitted writes.
        #
        #: (RawEntry entry) -> bool
        def clean?(entry)
          !entry.raw.closed? && !entry.raw.transaction_active?
        end

        # The raw connection to a private in-memory database holds the database, so idle and age limits never close
        # it. Health checks still do.
        #
        #: (RawEntry _entry) -> bool
        def expirable?(_entry)
          !private_memory_database?
        end

        #: (untyped raw) -> void
        def close(raw)
          raw.close unless raw.closed?
        end

        # SQLite defers closing a connection until its statements are finalized, and until then the connection keeps
        # any open transaction and its lock on the database, so the cached statements are finalized first.
        #
        #: (RawEntry entry) -> void
        def close_entry(entry)
          entry.state.delete(:statements)&.clear unless entry.raw.closed?
        ensure
          super
        end

        #: (untyped raw) -> bool
        def healthy?(raw)
          return false if raw.closed?

          raw.execute('SELECT 1')
          true
        end
      end
    end

    Handler.register('ActiveRecord::ConnectionAdapters::SQLite3Adapter', Handlers::SQLite3,
                     load_hook: :active_record_sqlite3adapter)
  end
end

require 'active_record/async_connection_pool/handlers/sqlite3/adapter_methods'
