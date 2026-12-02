# typed: true
# frozen_string_literal: true

require 'active_record/async_connection_pool/adapter_extension/attachment'
require 'active_record/async_connection_pool/adapter_extension/detection'

module ActiveRecord
  module AsyncConnectionPool
    # Prepended to each supported adapter class. An adapter whose pool has a raw pool holds a physical connection
    # only while a statement runs, a materialized transaction is open, or it is pinned. Without a raw pool every
    # method defers to ActiveRecord.
    module AdapterExtension
      ATTACH = 'attach.active_record_async_connection_pool'
      DETACH = 'detach.active_record_async_connection_pool'
      PIN = 'pin.active_record_async_connection_pool'
      SESSION_STATE = 'session_state.active_record_async_connection_pool'

      include Attachment
      include Detection

      #: (*untyped args) -> void
      def initialize(*args)
        super
        @async_entry = nil #: RawEntry?
        @async_depth = 0
        @async_pins = 0
        @async_lease_pins = [] #: Array[Symbol]
        @async_building = false
        @async_in_transaction = false
        @async_detection_disabled = false
        @async_transaction_lost = false
      end

      # Whether a raw connection is attached right now.
      #
      #: () -> bool
      def attached?
        async_raw_pool ? !@async_entry.nil? : !@raw_connection.nil?
      end

      # Keeps the same raw connection attached for the block, for session state such as `SET`, `LISTEN` or temp
      # tables.
      #
      #: [T] () { () -> T } -> T
      def pin
        return yield unless async_raw_pool

        ActiveSupport::Notifications.instrument(PIN, reason: :explicit) do
          @async_pins += 1
          begin
            @lock.synchronize { async_attach! } unless @async_entry
            async_sync_pinned
            yield
          ensure
            @async_pins -= 1
            async_sync_pinned
            async_detach_if_idle
          end
        end
      end

      # Whether the raw connection is pinned, by `pin { }` or until the lease ends. Not ActiveRecord's own `pinned`
      # flag, which `pin_connection!` sets on the adapter.
      #
      #: () -> bool
      def raw_pinned?
        @async_pins.positive? || @async_lease_pins.any?
      end

      # The raw pool of this adapter's connection pool. Nil means the extension is inert.
      #
      #: () -> RawPool?
      def async_raw_pool # :nodoc:
        pool = @pool
        pool.raw_pool if pool.is_a?(PoolExtension)
      end

      # Gives the raw connection back to the raw pool: reset first if tainted or `reset_on_checkin`, closed instead
      # unless the handler finds it clean.
      #
      #: () -> void
      def detach! # :nodoc:
        return unless (entry = @async_entry)

        @lock.synchronize { async_detach(entry) }
      end

      # Drops the attached raw connection, whatever its state, without taking the adapter lock: the pool removed the
      # adapter (eg. its owner died), so nothing else will give the raw connection back.
      #
      #: () -> void
      def drop_raw_connection! # :nodoc:
        @async_lease_pins.clear
        return unless (entry = @async_entry)

        async_drop(entry)
      end

      # Pins the raw connection until the lease ends.
      #
      #: (Symbol reason) -> void
      def lease_pin!(reason) # :nodoc:
        return unless async_raw_pool

        @lock.synchronize do
          async_attach! unless @async_entry
          unless @async_lease_pins.include?(reason)
            @async_lease_pins << reason
            ActiveSupport::Notifications.instrument(PIN, reason:)
          end
          async_sync_pinned
        end
      end

      #: () -> void
      def release_lease_pins! # :nodoc:
        async_forget_lost_transaction
        return if @async_lease_pins.empty?

        @async_lease_pins.clear
        async_sync_pinned
        async_detach_if_idle
      end

      # Runs the block without session-state detection, for statements the gem or a handler issues itself.
      #
      #: [T] () { () -> T } -> T
      def without_session_state_detection # :nodoc:
        previous = @async_detection_disabled
        @async_detection_disabled = true
        yield
      ensure
        @async_detection_disabled = previous
      end

      # A detached adapter can attach at any time, so it counts as connected.
      #
      #: () -> bool
      def connected?
        return true if async_detached?

        super
      end

      #: () -> bool?
      def active?
        return true if async_detached?

        super
      end

      #: () -> untyped
      def verify!
        return true if async_detached?

        super
      end

      # Attached, it replaces the raw connection. Detached, there is none, so only the adapter's state is reset.
      #
      #: (?restore_transactions: bool) -> untyped
      def reconnect!(restore_transactions: false)
        return super unless async_raw_pool

        @lock.synchronize do
          next async_hold { super } if @async_entry

          async_reset_detached(restore_transactions)
        end
      end

      # Overridden on its own because SQLite3Adapter aliases it to the original `reconnect!`, which bypasses the
      # override above. Detached, there is no connection to reset.
      #
      #: () -> untyped
      def reset!
        return super unless async_raw_pool

        @lock.synchronize do
          next async_hold { super } if @async_entry

          async_reset_detached(false)
        end
      end

      # Closes the attached raw connection, if any, and removes it from the raw pool.
      #
      #: () -> void
      def disconnect!
        return super unless async_raw_pool

        @lock.synchronize do
          entry = @async_entry
          super
        ensure
          @async_lease_pins.clear
          async_drop(entry) if entry
        end
      end

      # Forgets the attached raw connection without closing it; the pool discards the raw pool after.
      #
      #: () -> void
      def discard!
        super
      ensure
        if (entry = @async_entry)
          async_forget(entry)
          @async_lease_pins.clear
        end
      end

      # The handle can be used for anything, so the raw connection stays pinned until the lease ends, and is tainted:
      # its session state is unknown after, so it is reset or closed.
      #
      #: () -> untyped
      def raw_connection
        lease_pin!(:raw_connection)
        @async_entry&.taint!
        super
      end

      # The raw connection stays attached from `BEGIN` until `COMMIT` or `ROLLBACK`. Transaction objects only count
      # as materialized after `BEGIN` returns, and a rolled back one stays on the stack until after `ROLLBACK`, so
      # these track the database transaction itself.
      #
      #: () -> untyped
      def begin_db_transaction
        async_beginning { super }
      end

      #: (?untyped isolation) -> untyped
      def begin_deferred_transaction(isolation = nil)
        async_beginning { super }
      end

      #: (untyped isolation) -> untyped
      def begin_isolated_db_transaction(isolation)
        async_beginning { super }
      end

      # A failed `COMMIT` keeps the connection, for the `ROLLBACK` that follows.
      #
      #: () -> untyped
      def commit_db_transaction
        async_refuse_lost_commit!
        result = super
        @async_in_transaction = false
        async_detach_if_idle
        result
      end

      #: () -> untyped
      def rollback_db_transaction
        super unless async_lost_transaction_rolled_back?
      ensure
        @async_in_transaction = false
        async_detach_if_idle(transaction_over: true)
      end

    private

      # Every statement passes here, attached, before it reaches the driver.
      #
      #: (untyped raw_connection, untyped sql, *untyped, **untyped) -> untyped
      def perform_query(raw_connection, sql, *, **)
        async_detect_session_state(sql) if @async_entry && !@async_detection_disabled
        super
      end

      # Rails sets this state itself, and undoes it on reconnect, so it is not session state to detect.
      #
      #: () -> untyped
      def configure_connection
        without_session_state_detection { super }
      end

      #: (?allow_retry: bool, ?materialize_transactions: bool) { (untyped) -> untyped } -> untyped
      def with_raw_connection(allow_retry: false, materialize_transactions: true)
        return super if @async_building || !async_raw_pool

        @lock.synchronize do
          async_check_transaction_lost!
          async_attach! unless @async_entry
          async_hold { async_in_flight { super } }
        end
      end

      # Removes the attached entry, then attaches a replacement. `reconnect!` configures it.
      #
      #: () -> void
      def reconnect
        return super unless async_raw_pool

        async_drop(@async_entry) if @async_entry
        async_attach!(configure: false)
      end

      #: (bool restore_transactions) -> void
      def async_reset_detached(restore_transactions)
        enable_lazy_transactions!
        reset_transaction(restore: restore_transactions) { clear_cache!(new_connection: true) }
      end

      #: () -> bool
      def async_detached?
        !async_raw_pool.nil? && @async_entry.nil?
      end

      # Counts as a statement in flight for the block, then detaches if nothing else holds the connection.
      #
      #: [T] () { () -> T } -> T
      def async_hold
        @async_depth += 1
        begin
          yield
        ensure
          @async_depth -= 1
          async_detach_if_idle
        end
      end

      #: [T] () { () -> T } -> T
      def async_beginning
        return yield unless async_raw_pool

        async_hold do
          result = yield
          @async_in_transaction = true
          result
        end
      end

      #: (?transaction_over: bool) -> void
      def async_detach_if_idle(transaction_over: false)
        return unless (entry = @async_entry)
        return if @async_depth.positive? || raw_pinned? || @async_in_transaction
        return if !transaction_over && async_materialized_transaction?

        @lock.synchronize { async_detach(entry) }
      end

      # Materialized transactions are a prefix of the stack, but a lazy savepoint can sit on a materialized parent.
      #
      #: () -> bool
      def async_materialized_transaction?
        return false unless transaction_open?

        transaction_manager.instance_variable_get(:@stack).any?(&:materialized?)
      end
    end
  end
end
