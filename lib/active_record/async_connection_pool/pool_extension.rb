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
                                      checkout_timeout: @checkout_timeout, pool: self,
                                      min_connections: @min_connections.to_i)
        async_warn_small_adapter_pool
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

      # ActiveRecord removes an adapter without checking it in (eg. `reap` when its owner died and it is not
      # active), so its raw connection, in an unknown state, is closed and its slot freed here.
      #
      #: (untyped conn) -> void
      def remove(conn)
        super
      ensure
        conn.drop_raw_connection! if raw_pool && conn.is_a?(AdapterExtension)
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
      # Idle ones are closed now, so, as with stock `recycle!` and `disconnect!`, a private in-memory SQLite database
      # (whose only raw connection is idle between statements) is closed and its data lost.
      #
      #: () -> void
      def recycle!
        super
      ensure
        raw_pool&.recycle! unless discarded?
      end

      # Each maintenance hook applies its own limit to the raw pool, so a reaper tick checks health once.
      #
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

      # `min_connections` counts raw connections, which idle adapters do not hold, so the raw pool is warmed up to it
      # as well (no further than its size).
      #
      #: () -> void
      def preconnect
        super
      ensure
        async_preconnect
      end

    private

      # An adapter pool no larger than the raw pool caps fibers at its size, so the extra ones wait on ActiveRecord's
      # queue rather than share raw connections. Rails' generated database.yml sets `max_connections` to
      # RAILS_MAX_THREADS (5) under `default:`, which `raw_pool: true` alone does not change.
      #
      #: () -> void
      def async_warn_small_adapter_pool
        raw_size = @async_raw_pool&.size
        return unless raw_size && @max_connections && @max_connections <= raw_size

        ActiveRecord::Base.logger&.warn(
          "active_record-async_connection_pool: #{db_config.env_name}/#{db_config.name} has an adapter pool of " \
          "#{@max_connections} (max_connections), no larger than max_raw_connections (#{raw_size}), so at most " \
          "#{@max_connections} fibers can hold a connection at once. Remove max_connections (or pool) from its " \
          'database.yml entry, or set it well above max_raw_connections.'
        )
      end

      # Attaches scratch adapters until enough raw connections are open, then detaches them all, which leaves the raw
      # connections idle. An attach takes an idle raw connection before it builds one, so the idle ones are held
      # until the rest are built; there are never more attaches than the raw pool's size. Failures are swallowed, as
      # ActiveRecord's preconnect does: the next checkout connects instead.
      #
      #: () -> void
      def async_preconnect
        return unless (raw = raw_pool)

        target = [@min_connections, raw.size].min
        adapters = [] #: Array[untyped]
        begin
          while raw.stat[:connections] < target && adapters.size < raw.size
            adapter = new_connection
            adapters << adapter
            adapter.lease_pin!(:preconnect)
          end
        rescue StandardError
          nil
        ensure
          adapters.each do |adapter|
            adapter.release_lease_pins!
          rescue StandardError
            nil
          end
        end
      end

      #: (?idle_timeout: Numeric?, ?max_age: Numeric?, ?keepalive: Numeric?) -> void
      def async_maintain(idle_timeout: nil, max_age: nil, keepalive: nil)
        return unless idle_timeout || max_age || keepalive

        raw_pool&.maintain(idle_timeout:, max_age:, keepalive:)
      end
    end
  end
end
