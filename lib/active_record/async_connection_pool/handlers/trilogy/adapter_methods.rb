# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      class Trilogy < Handler
        # Prepended to `TrilogyAdapter` after `AdapterExtension`. With a raw pool, the handler learns each raw
        # connection's `sql_mode` when it is configured, advisory locks pin, and `disable_referential_integrity` pins
        # for its block. Without one, every method defers to ActiveRecord.
        module AdapterMethods
          #: (*untyped args) -> void
          def initialize(*args)
            super
            @async_trilogy_advisory_locks = 0
            @async_trilogy_configured = nil #: [untyped, Symbol]?
          end

          # Pinned from the first lock taken until the last is released, or the lease ends.
          #
          #: (untyped lock_name, ?Integer timeout) -> bool
          def get_advisory_lock(lock_name, timeout = 0)
            return super unless async_raw_pool

            lease_pin!(:advisory_lock)
            acquired = false
            begin
              acquired = without_session_state_detection { super }
            ensure
              if acquired
                @async_trilogy_advisory_locks += 1
              elsif @async_trilogy_advisory_locks.zero?
                release_lease_pin!(:advisory_lock)
              end
            end
            acquired
          end

          #: (untyped lock_name) -> bool
          def release_advisory_lock(lock_name)
            return super unless async_raw_pool

            released = without_session_state_detection { super }
            if released && @async_trilogy_advisory_locks.positive?
              @async_trilogy_advisory_locks -= 1
              release_lease_pin!(:advisory_lock) if @async_trilogy_advisory_locks.zero?
            end
            released
          end

          # A lock still held when the lease ends taints the raw connection, so it is closed, which releases the lock.
          #
          #: () -> void
          def release_lease_pins! # :nodoc:
            if @async_trilogy_advisory_locks.positive?
              @async_entry&.taint!
              @async_trilogy_advisory_locks = 0
            end
            super
          end

          # Pinned for its block, since `FOREIGN_KEY_CHECKS` is set in the session. ActiveRecord sets and restores it
          # itself, so that is not detected; the block's own statements are. If it may not have been restored, the raw
          # connection is tainted.
          #
          #: [T] () { () -> T } -> T
          def disable_referential_integrity(&block)
            return super unless async_raw_pool

            detection = @async_detection_disabled
            failures = [] #: Array[Exception]
            pin do
              without_session_state_detection do
                super() { async_trilogy_referential_block(detection, failures, &block) }
              end
            rescue Exception => error # rubocop:disable Lint/RescueException
              @async_entry&.taint! unless failures.any? { |failure| failure.equal?(error) }
              raise
            end
          end

          # ActiveRecord's `SET TRANSACTION ISOLATION LEVEL` is spent by the `BEGIN` it sends right after, so it is not
          # detected. If either fails, the setting may still be pending for the session's next transaction, so the raw
          # connection is tainted before it can detach.
          #
          #: (untyped isolation) -> untyped
          def begin_isolated_db_transaction(isolation)
            return super unless async_raw_pool

            with_raw_connection(materialize_transactions: false) do
              without_session_state_detection { super }
            rescue Exception # rubocop:disable Lint/RescueException
              @async_entry&.taint!
              raise
            end
          end

        private

          # Lets the handler read the `sql_mode` the session was configured with.
          #
          #: () -> void
          def configure_connection
            return super unless (raw_pool = async_raw_pool)

            super
            raw_pool.handler.configured(self, @async_entry)
          end

          # Runs the block of `disable_referential_integrity` with detection as it was outside, and records what it
          # raises: any other error means `FOREIGN_KEY_CHECKS` may not have been restored.
          #
          #: [T] (bool detection, Array[Exception] failures) { () -> T } -> T
          def async_trilogy_referential_block(detection, failures)
            inner = @async_detection_disabled
            @async_detection_disabled = detection
            yield
          rescue Exception => error # rubocop:disable Lint/RescueException
            failures << error
            raise
          ensure
            @async_detection_disabled = inner
          end

          # The advisory locks were the raw connection's, so they go with it.
          #
          #: (RawEntry entry) -> void
          def async_forget(entry)
            super
            @async_trilogy_advisory_locks = 0
          end
        end
      end
    end
  end
end

ActiveSupport.on_load(:active_record_trilogyadapter) do
  prepend ActiveRecord::AsyncConnectionPool::Handlers::Trilogy::AdapterMethods
end
