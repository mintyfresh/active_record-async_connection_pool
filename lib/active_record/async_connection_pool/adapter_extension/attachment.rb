# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module AdapterExtension
      # Moving a raw connection into and out of an adapter, with the bookkeeping that describes the physical
      # connection (`@verified`, `@last_activity`, `@connected_since`) moving with it.
      module Attachment
        # Releases one lease pin before the lease ends, eg. once the last advisory lock is released.
        #
        #: (Symbol reason) -> void
        def release_lease_pin!(reason) # :nodoc:
          return unless @async_lease_pins.delete(reason)

          async_instrument_unpin(reason)
          async_sync_pinned
          async_detach_if_idle
        end

        # Drops the attached raw connection, whatever its state, without taking the adapter lock: the pool removed the
        # adapter (eg. its owner died), so nothing else will give the raw connection back.
        #
        #: () -> void
        def drop_raw_connection! # :nodoc:
          async_clear_lease_pins
          return unless (entry = @async_entry)

          async_drop(entry)
        end

      private

        # Lease pins end with an `unpin` event each, as they started with a `pin` event.
        #
        #: () -> void
        def async_clear_lease_pins
          reasons = @async_lease_pins.dup
          @async_lease_pins.clear
          reasons.each { |reason| async_instrument_unpin(reason) }
        end

        #: (Symbol reason) -> void
        def async_instrument_unpin(reason)
          ActiveSupport::Notifications.instrument(UNPIN, reason:, connection: self)
        end

        #: () -> void
        def async_sync_pinned
          @async_entry&.pinned = raw_pinned?
        end

        #: (?configure: bool) -> void
        def async_attach!(configure: true)
          raw_pool = async_raw_pool
          ActiveSupport::Notifications.instrument(ATTACH, connection: self) do
            entry = raw_pool.checkout { async_build_raw_connection(configure:) }
            begin
              async_adopt(raw_pool, entry)
            rescue Exception # rubocop:disable Lint/RescueException
              async_forget(entry)
              async_remove_quietly(entry)
              raise
            end
          end
        end

        # A connection built just now is verified. A reused one is not, as after ActiveRecord's checkout, so
        # ActiveRecord verifies it unless it was used within `verify_timeout`. Statements the handler runs to adopt the
        # connection count as in flight, so finishing one does not detach it.
        #
        #: (RawPool raw_pool, RawEntry entry) -> void
        def async_adopt(raw_pool, entry)
          entry.owner = self
          @async_entry = entry
          @raw_connection = entry.raw
          @verified = !entry.state.key?(:last_activity)
          @last_activity = entry.state.fetch(:last_activity, entry.last_used_at)
          @connected_since = entry.created_at
          async_sync_pinned
          @async_depth += 1
          begin
            raw_pool.handler.adopt(self, entry)
          ensure
            @async_depth -= 1
          end
        end

        # Builds a raw connection through the adapter's own `connect` and `configure_connection`, so every
        # driver-specific setting Rails applies runs, then hands it over.
        #
        #: (configure: bool) -> untyped
        def async_build_raw_connection(configure:)
          @async_building = true
          @raw_connection = nil
          connect
          async_configure if configure
          @raw_connection
        rescue Exception # rubocop:disable Lint/RescueException
          raw = @raw_connection
          @raw_connection = nil
          begin
            async_raw_pool&.handler&.close(raw) if raw
          rescue StandardError
            nil
          end
          raise
        ensure
          @async_building = false
        end

        # As in `reconnect!`, configuration runs with no transaction state in the way: a lazy transaction must not
        # materialize on a connection that is not configured yet. It materializes once attached.
        #
        #: () -> void
        def async_configure
          transactions = @transaction_manager
          @transaction_manager = ConnectionAdapters::TransactionManager.new(self)
          @verified = true
          @last_activity = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          configure_connection
        ensure
          @transaction_manager = transactions
        end

        # Returns the entry to the pool if the handler finds it clean, after a reset if it is tainted or
        # `reset_on_checkin` is set, and closes it otherwise. A handler error counts as not clean.
        #
        #: (RawEntry entry) -> void
        def async_detach(entry)
          raw_pool = async_raw_pool
          keep = false
          @async_depth += 1
          begin
            keep = async_returnable?(raw_pool.handler, entry)
          rescue StandardError
            keep = false
          ensure
            @async_depth -= 1
            entry.state[:last_activity] = @last_activity
            async_forget(entry)
            keep ? raw_pool.checkin(entry) : async_remove_quietly(entry)
            ActiveSupport::Notifications.instrument(DETACH, connection: self, closed: !keep)
          end
        end

        #: (Handler handler, RawEntry entry) -> bool
        def async_returnable?(handler, entry)
          handler.release(self, entry)
          if entry.tainted || handler.options.reset_on_checkin?
            return false unless without_session_state_detection { handler.reset(self, entry) }

            entry.clear_taint!
          end
          handler.clean?(entry)
        end

        # An exception that interrupts a statement (a stopped task, a timeout) leaves its result unread and the
        # session's state unknown, so the raw connection is removed rather than returned. Any non-StandardError is
        # taken as such an interruption; for the rest the handler says whether a statement is still running.
        #
        #: [T] () { () -> T } -> T
        def async_in_flight
          yield
        rescue Exception => error # rubocop:disable Lint/RescueException
          entry = @async_entry
          if entry && async_interrupted?(error, entry)
            async_lose_transaction if @async_in_transaction || async_materialized_transaction?
            async_drop(entry)
          end
          raise
        end

        # The open transaction went with the removed raw connection, and the database rolls it back when that
        # connection closes. Its savepoints are invalidated so rolling them back sends nothing, and the real
        # transaction's `ROLLBACK` is skipped, so unwinding never attaches (or builds) a raw connection.
        #
        #: () -> void
        def async_lose_transaction
          @async_transaction_lost = true
          transaction_manager.instance_variable_get(:@stack).each(&:invalidate!)
        end

        # The database rolled the lost transaction back when its raw connection was closed, so `ROLLBACK` is skipped.
        #
        #: () -> bool
        def async_lost_transaction_rolled_back?
          return false unless @async_transaction_lost

          @async_transaction_lost = false
          true
        end

        # Until the lost transaction is rolled back, a statement would run outside it on another raw connection, so
        # it is refused instead.
        #
        #: () -> void
        def async_check_transaction_lost!
          return unless @async_transaction_lost
          return @async_transaction_lost = false unless open_transactions.positive?

          raise async_transaction_lost_error
        end

        # ActiveRecord pops the transaction before `COMMIT`, so no transaction looks open here: without this, `COMMIT`
        # would go to another raw connection and report success for writes the database rolled back.
        # `within_new_transaction` turns the error into a failed transaction, so `after_commit` callbacks do not run.
        #
        #: () -> void
        def async_refuse_lost_commit!
          return unless @async_transaction_lost

          async_forget_lost_transaction
          raise async_transaction_lost_error
        end

        # The lease is over (or the commit refused), so the lost transaction cannot leak into what comes next.
        #
        #: () -> void
        def async_forget_lost_transaction
          @async_transaction_lost = false
          @async_in_transaction = false unless @async_entry
        end

        #: () -> ActiveRecord::ConnectionFailed
        def async_transaction_lost_error
          ActiveRecord::ConnectionFailed.new(
            'the transaction was lost when its raw connection was removed after an interrupted statement',
            connection_pool: @pool
          )
        end

        #: (Exception error, RawEntry entry) -> bool
        def async_interrupted?(error, entry)
          !error.is_a?(StandardError) || async_raw_pool.handler.in_flight?(entry.raw)
        rescue StandardError
          true
        end

        # Drops the attached entry: its connection is gone or being replaced.
        #
        #: (RawEntry entry) -> void
        def async_drop(entry)
          async_raw_pool&.handler&.release(self, entry)
        rescue StandardError
          nil
        ensure
          async_forget(entry)
          async_remove_quietly(entry)
        end

        #: (RawEntry entry) -> void
        def async_forget(entry)
          entry.owner = nil
          entry.pinned = false
          @async_entry = nil
          @raw_connection = nil
          @raw_connection_dirty = false
          @async_in_transaction = false
          @verified = false
          @last_activity = nil
          @connected_since = nil
        end

        # The entry's state is unknown, so it is closed. A close error is moot: the slot is freed either way.
        #
        #: (RawEntry entry) -> void
        def async_remove_quietly(entry)
          async_raw_pool&.remove(entry)
        rescue StandardError
          nil
        end
      end
    end
  end
end
