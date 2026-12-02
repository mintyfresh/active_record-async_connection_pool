# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    # The pool's settings for one database, read from its database.yml entry.
    class DatabaseOptions
      DEFAULT_MAX_RAW_CONNECTIONS = 5
      DEFAULT_ADAPTER_POOL_SIZE = 1024

      # Raises ArgumentError unless the value is a supported session state, and returns it as a symbol.
      #
      #: (untyped value) -> Symbol
      def self.validate_session_state!(value)
        state = value.to_s.to_sym
        return state if SESSION_STATES.include?(state)

        raise ArgumentError, "session_state must be one of #{SESSION_STATES.join(', ')} (got #{value.inspect})"
      end

      # Validates the session state only when enabled, so a pool without `raw_pool` never raises.
      #
      #: (ActiveRecord::DatabaseConfigurations::DatabaseConfig db_config) -> void
      def initialize(db_config)
        @config = db_config.configuration_hash
        state = @config.fetch(:session_state) { AsyncConnectionPool.session_state }
        @session_state = enabled? ? self.class.validate_session_state!(state) : AsyncConnectionPool.session_state
      end

      #: () -> bool
      def enabled?
        @config[:raw_pool] ? true : false
      end

      #: () -> Integer
      def max_raw_connections
        Integer(@config.fetch(:max_raw_connections, DEFAULT_MAX_RAW_CONNECTIONS))
      end

      #: () -> Symbol
      attr_reader :session_state

      #: () -> bool
      def reset_on_checkin?
        @config.fetch(:reset_on_checkin, AsyncConnectionPool.reset_on_checkin) ? true : false
      end

      # The adapter pool is sized by `max_connections` when set, otherwise it is raised to a large default when
      # enabled, as the raw pool is what limits real connections. Nil leaves ActiveRecord's value alone.
      #
      #: () -> Integer?
      def adapter_pool_size
        return unless enabled?
        return if @config.key?(:max_connections) || @config.key?(:pool)

        DEFAULT_ADAPTER_POOL_SIZE
      end
    end
  end
end
