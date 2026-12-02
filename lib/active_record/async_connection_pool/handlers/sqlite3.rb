# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      # SQLite runs in-process, so a query blocks the thread; pooling still frees idle fibers' connections.
      class SQLite3 < Handler
        # Prepared statements belong to the raw connection they were prepared on, so the adapter uses that
        # connection's statement pool while attached.
        #
        #: (untyped adapter, RawEntry entry) -> void
        def adopt(adapter, entry)
          statements = entry.state[:statements] ||= adapter.send(:build_statement_pool)
          adapter.instance_variable_set(:@statements, statements)
        end

        #: () -> Symbol
        def sql_dialect
          :sqlite
        end

        #: (untyped adapter, RawEntry _entry) -> void
        def release(adapter, _entry)
          adapter.instance_variable_set(:@statements, nil)
        end

        #: (RawEntry entry) -> bool
        def clean?(entry)
          !entry.raw.closed? && !entry.raw.transaction_active?
        end

        #: (untyped raw) -> void
        def close(raw)
          raw.close unless raw.closed?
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
