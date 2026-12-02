# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    # Prepended to ActiveRecord's `ConnectionPool`. With `raw_pool` on, the pool hands out adapters as before and
    # owns a raw pool of physical connections those adapters attach to. Without it, every method defers to
    # ActiveRecord.
    module PoolExtension
      # Fails here, at boot, for an adapter without a handler, before ActiveRecord sets anything up.
      #
      #: (untyped pool_config) -> void
      def initialize(pool_config)
        db_config = pool_config.db_config
        options = DatabaseOptions.new(db_config)
        handler = Handler.for(db_config.adapter_class).new(db_config, options) if options.enabled?

        super

        @async_raw_pool = nil #: RawPool?
        return unless handler

        @max_connections = options.adapter_pool_size || @max_connections
        @async_raw_pool = RawPool.new(handler:, size: handler.max_raw_connections(options.max_raw_connections),
                                      checkout_timeout: @checkout_timeout)
      end

      #: () -> RawPool?
      def raw_pool
        @async_raw_pool
      end

      # Yields a connection that keeps the same raw connection attached for the block.
      #
      #: [T] () { (untyped) -> T } -> T
      def pin
        with_connection do |conn|
          raw_pool ? conn.pin { yield conn } : yield(conn)
        end
      end

      # The lease is over, so its pins are released and the raw connection goes back.
      #
      #: (untyped conn) -> void
      def checkin(conn)
        if raw_pool && !@pinned_connection.equal?(conn)
          begin
            conn.release_lease_pins!
            conn.detach!
          ensure
            super
          end
        else
          super
        end
      end

      # Pinned until `unpin_connection!` releases the last pin: ActiveRecord then checks the connection in, which
      # releases this lease pin with the others.
      #
      #: (bool lock_thread) -> untyped
      def pin_connection!(lock_thread)
        result = super
        @pinned_connection.lease_pin!(:pin_connection) if raw_pool
        result
      end

      #: () -> Hash[Symbol, untyped]
      def stat
        raw = raw_pool
        raw ? super.merge(raw: raw.stat) : super
      end

      # After fork: the inherited raw connections belong to the parent, so they are dropped, not closed.
      #
      #: () -> void
      def discard!
        super
      ensure
        raw_pool&.discard!
      end

      #: (?bool raise_on_acquisition_timeout) -> void
      def disconnect(raise_on_acquisition_timeout = true) # rubocop:disable Style/OptionalBooleanParameter
        super
      ensure
        raw_pool&.disconnect!
      end

      # Marks the raw connections for replacement too: the adapters' own connection ages describe no raw connection.
      #
      #: () -> void
      def recycle!
        super
      ensure
        raw_pool&.recycle! unless discarded?
      end

      #: () -> void
      def reap
        super
      ensure
        async_maintain
      end

      #: (?Numeric? minimum_idle) -> void
      def flush(minimum_idle = @idle_timeout)
        super
      ensure
        async_maintain(idle_timeout: minimum_idle)
      end

      #: (?Numeric? threshold) -> void
      def keep_alive(threshold = @keepalive)
        super
      ensure
        async_maintain(keepalive: threshold)
      end

      #: (?Numeric? max_age) -> void
      def retire_old_connections(max_age = @max_age)
        super
      ensure
        async_maintain(max_age:)
      end

    private

      #: (?idle_timeout: Numeric?, ?max_age: Numeric?, ?keepalive: Numeric?) -> void
      def async_maintain(idle_timeout: @idle_timeout, max_age: @max_age, keepalive: @keepalive)
        raw_pool&.maintain(idle_timeout:, max_age:, keepalive:)
      end
    end
  end
end
