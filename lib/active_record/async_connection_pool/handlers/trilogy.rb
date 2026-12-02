# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      # `trilogy` waits on its socket through the fiber scheduler, so queries yield. Trilogy cannot reset a session in
      # place, so a raw connection left with session state is closed rather than reset. State kept per raw connection
      # in `RawEntry#state`:
      #
      # - `:sql_dialect`: how the session lexes SQL, per the `sql_mode` it was configured with (see `sql_dialect_for`).
      #
      # `mysql2` is not registered: it blocks the thread for the whole query, so fibers sharing its connections would
      # still wait on each other's queries.
      class Trilogy < Handler
        # Every pattern below needs one of these, so most statements skip lexing.
        HINT = /set|lock|temporary|prepare|use|handler|call|@/i

        # Every `SET`, `SET TRANSACTION` included: it applies to the session's next transaction, which may be another
        # fiber's once the raw connection detaches. A procedure can do anything a statement can (and its OUT
        # parameters assign user variables), so every `CALL` counts. A user variable assigned with `:=` or `INTO` lives
        # in the session; one only read does not.
        SESSION_STATE_CODE_PATTERNS = [
          /\ASET\b/,
          /\ACALL\b/,
          /\bGET_LOCK\s*\(/,
          /\ACREATE\s+TEMPORARY\s+TABLE\b/,
          /\APREPARE\b/,
          /\ALOCK\s+(?:TABLES?|INSTANCE)\b/,
          /\AFLUSH\s+TABLES?\b.*\bWITH\s+READ\s+LOCK\b/m,
          /\AUSE\b/,
          /\AHANDLER\b/,
          /@(?:[\p{Alnum}_$.]+|'')\s*:=/,
          /\bINTO\s+@/,
        ].freeze

        SQL_MODE = 'SELECT @@SESSION.sql_mode'

        # The `SessionState` dialect for a session in `sql_mode`, as `@@SESSION.sql_mode` reports it (combination
        # modes such as `ANSI` are listed expanded): NO_BACKSLASH_ESCAPES makes a backslash plain text in strings, and
        # ANSI_QUOTES makes `"` quote identifiers.
        #
        #: (String? sql_mode) -> Symbol
        def self.sql_dialect_for(sql_mode)
          modes = sql_mode.to_s.upcase.split(',').map(&:strip)
          ansi_quotes = modes.include?('ANSI_QUOTES')
          no_backslash_escapes = modes.include?('NO_BACKSLASH_ESCAPES')
          return :mysql unless ansi_quotes || no_backslash_escapes

          :"mysql#{'_ansi_quotes' if ansi_quotes}#{'_no_backslash_escapes' if no_backslash_escapes}"
        end

        # The default `sql_mode`'s. A raw connection is lexed per its own (`session_state_statement_on?`).
        #
        #: () -> Symbol
        def sql_dialect
          :mysql
        end

        #: () -> Array[Regexp | String]
        def session_state_code_patterns
          SESSION_STATE_CODE_PATTERNS
        end

        #: (String sql) -> bool
        def session_state_statement?(sql)
          session_state_in?(sql, sql_dialect)
        end

        #: (String sql, RawEntry entry) -> bool
        def session_state_statement_on?(sql, entry)
          session_state_in?(sql, entry.state.fetch(:sql_dialect, sql_dialect))
        end

        # Called by the adapter after `configure_connection` runs on its raw connection. Reads the `sql_mode` the
        # session ended up with (`variables:` may set it), into the entry if the raw connection is attached already
        # (`reconnect!`), or for `adopt` otherwise.
        #
        #: (untyped adapter, RawEntry? entry) -> void
        def configured(adapter, entry) # :nodoc:
          sql_mode = adapter.without_session_state_detection do
            adapter.send(:query_value, SQL_MODE, 'SCHEMA', materialize_transactions: false)
          end
          dialect = self.class.sql_dialect_for(sql_mode)
          if entry
            entry.state[:sql_dialect] = dialect
          else
            raw = adapter.instance_variable_get(:@raw_connection)
            adapter.instance_variable_set(:@async_trilogy_configured, [raw, dialect])
          end
        end

        #: (untyped adapter, RawEntry entry) -> void
        def adopt(adapter, entry)
          raw, dialect = adapter.instance_variable_get(:@async_trilogy_configured)
          return unless raw

          adapter.instance_variable_set(:@async_trilogy_configured, nil)
          entry.state[:sql_dialect] = dialect if raw.equal?(entry.raw)
        end

        #: (RawEntry entry) -> bool
        def clean?(entry)
          raw = entry.raw
          !raw.closed? && !raw.in_transaction? && !in_flight?(raw)
        end

        #: (untyped raw) -> void
        def close(raw)
          raw.close unless raw.closed?
        end

        #: (untyped raw) -> bool
        def healthy?(raw)
          return false if raw.closed?

          raw.ping
          true
        rescue StandardError
          false
        end

        # Closes the socket without telling the server, so the child cannot end the parent's session.
        #
        #: (untyped raw) -> void
        def discard(raw)
          raw.discard!
        rescue StandardError
          nil
        end

        # Trilogy shuts its socket down when an exception interrupts a statement, so the statement's result is never
        # read; the socket check (local, without a round trip) then fails. A server error leaves the socket usable.
        #
        #: (untyped raw) -> bool
        def in_flight?(raw)
          return false if raw.closed?

          raw.check
          false
        rescue StandardError
          true
        end

      private

        #: (String sql, Symbol dialect) -> bool
        def session_state_in?(sql, dialect)
          sql.match?(HINT) && SessionState.code_matches?(sql, session_state_code_patterns, dialect:)
        end
      end
    end

    Handler.register('ActiveRecord::ConnectionAdapters::TrilogyAdapter', Handlers::Trilogy,
                     load_hook: :active_record_trilogyadapter)
  end
end

require 'active_record/async_connection_pool/handlers/trilogy/adapter_methods'
