# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    # A physical driver connection and the bookkeeping the raw pool and adapters keep about it.
    class RawEntry
      #: untyped
      attr_reader :raw

      # The adapter currently attached to this connection, if any.
      #
      #: untyped
      attr_accessor :owner

      #: Float
      attr_reader :created_at

      #: Float
      attr_accessor :last_used_at

      # Whether the owning adapter has pinned this connection to its fiber.
      #
      #: bool
      attr_accessor :pinned

      # Scratch space for the handler (statement pool, applied session settings, configured timezone).
      #
      #: Hash[Symbol, untyped]
      attr_reader :state

      #: (untyped raw) -> void
      def initialize(raw)
        @raw = raw
        @owner = nil
        @created_at = @last_used_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @pinned = false
        @tainted = false
        @retired = false
        @state = {}
      end

      # A tainted connection is in an unknown state and is closed instead of reused.
      #
      #: () -> bool
      attr_reader :tainted

      #: () -> void
      def taint!
        @tainted = true
      end

      # A retired connection is closed when it is next checked in, as by `ConnectionPool#recycle!`.
      #
      #: () -> bool
      attr_reader :retired

      #: () -> void
      def retire!
        @retired = true
      end

      # For a handler that reset the connection to a known state.
      #
      #: () -> void
      def clear_taint!
        @tainted = false
      end

      # Whether, at monotonic time `now`, it has been idle past `idle_timeout` or open past `max_age`.
      #
      #: (Float now, Numeric? idle_timeout, Numeric? max_age) -> bool
      def expired?(now, idle_timeout, max_age)
        return true if idle_timeout && now - last_used_at > idle_timeout

        max_age ? now - created_at > max_age : false
      end
    end
  end
end
