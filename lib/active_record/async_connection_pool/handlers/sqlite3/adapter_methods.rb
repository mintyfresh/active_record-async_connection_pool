# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      class SQLite3 < Handler
        # Prepended to `SQLite3Adapter` after `AdapterExtension`. With a raw pool, the raw connection stays attached
        # for as long as the adapter uses it, `disable_referential_integrity` pins, and a `read_uncommitted`
        # transaction restores the setting on its own raw connection before detaching. Without one, every method
        # defers to ActiveRecord.
        module AdapterMethods
          # ActiveRecord reads the encoding from `any_raw_connection`, which would detach before reading it.
          #
          #: () -> String
          def encoding
            return super unless async_raw_pool

            with_raw_connection(materialize_transactions: false) { |raw| raw.encoding.to_s }
          end

          # Pinned for its block, since `PRAGMA foreign_keys` is set outside a transaction. ActiveRecord sets and
          # restores the pragmas itself, so they are not detected; the block's own statements are. If the pragmas may
          # not have been restored, the raw connection is tainted.
          #
          #: [T] () { () -> T } -> T
          def disable_referential_integrity(&block)
            return super unless async_raw_pool

            detection = @async_detection_disabled
            failures = [] #: Array[Exception]
            pin do
              without_session_state_detection do
                super() { async_sqlite_referential_block(detection, failures, &block) }
              end
            rescue Exception => error # rubocop:disable Lint/RescueException
              @async_entry&.taint! unless failures.any? { |failure| failure.equal?(error) }
              raise
            end
          end

          #: () -> untyped
          def commit_db_transaction
            return super unless async_raw_pool

            async_sqlite_ending_transaction(transaction_over: false) { super }
          end

          #: () -> untyped
          def rollback_db_transaction
            return super unless async_raw_pool

            async_sqlite_ending_transaction(transaction_over: true) { super }
          end

          # Clears the attached raw connection's statements, as ActiveRecord does, and bumps the raw pool's statement
          # generation so every other raw connection, idle or attached elsewhere, clears its own before its next
          # attach. A detached adapter has no statements of its own to clear.
          #
          #: (?new_connection: bool) -> void
          def clear_cache!(new_connection: false)
            super
            return if new_connection || !(raw_pool = async_raw_pool)

            generation = raw_pool.bump_statement_generation!
            @async_entry&.state&.store(:generation, generation)
          end

          # Restored by `commit_db_transaction` or `rollback_db_transaction` instead, while still attached.
          #
          #: () -> void
          def reset_isolation_level
            super unless async_raw_pool
          end

        private

          # Runs the block of `disable_referential_integrity` with detection as it was outside, and records what it
          # raises: any other error means the pragmas may not have been restored.
          #
          #: [T] (bool detection, Array[Exception] failures) { () -> T } -> T
          def async_sqlite_referential_block(detection, failures)
            inner = @async_detection_disabled
            @async_detection_disabled = detection
            yield
          rescue Exception => error # rubocop:disable Lint/RescueException
            failures << error
            raise
          ensure
            @async_detection_disabled = inner
          end

          # Keeps the value to restore with the raw connection rather than the adapter, which may detach first.
          # `PRAGMA read_uncommitted=ON` is part of the transaction, so it is not session state.
          #
          #: (untyped mode, untyped isolation) -> void
          def internal_begin_transaction(mode, isolation)
            return super unless async_raw_pool && isolation

            without_session_state_detection { super }
            @async_entry&.state&.store(:previous_read_uncommitted, @previous_read_uncommitted)
            @previous_read_uncommitted = nil
          end

          # Restores `read_uncommitted` once `COMMIT` or `ROLLBACK` succeeds, before the raw connection detaches.
          #
          #: [T] (transaction_over: bool) { () -> T } -> T
          def async_sqlite_ending_transaction(transaction_over:)
            @async_depth += 1
            begin
              result = yield
              async_sqlite_restore_read_uncommitted
              result
            ensure
              @async_depth -= 1
              async_detach_if_idle(transaction_over:)
            end
          end

          # The transaction is over, so a failure must not look like one of `COMMIT`: the setting stays recorded,
          # and the handler taints the raw connection on release.
          #
          #: () -> void
          def async_sqlite_restore_read_uncommitted
            return unless (entry = @async_entry) && entry.state.key?(:previous_read_uncommitted)

            previous = entry.state[:previous_read_uncommitted]
            without_session_state_detection do
              internal_execute("PRAGMA read_uncommitted=#{previous}", 'TRANSACTION', materialize_transactions: false)
            end
            entry.state.delete(:previous_read_uncommitted)
          rescue StandardError
            nil
          end
        end
      end
    end
  end
end

ActiveSupport.on_load(:active_record_sqlite3adapter) do
  prepend ActiveRecord::AsyncConnectionPool::Handlers::SQLite3::AdapterMethods
end
