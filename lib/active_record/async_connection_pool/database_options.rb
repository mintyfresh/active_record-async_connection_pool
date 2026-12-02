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

      # Validates `session_state` and `max_raw_connections` only when enabled, so a pool without `raw_pool` never
      # raises. Options from a database URL arrive as strings, so they are cast: booleans as ActiveModel casts them
      # (`"false"`, `"0"`, `"off"` and `""` are false), integers in base 10.
      #
      #: (ActiveRecord::DatabaseConfigurations::DatabaseConfig db_config) -> void
      def initialize(db_config)
        @config = db_config.configuration_hash
        @enabled = boolean(@config[:raw_pool])
        state = @config.fetch(:session_state) { AsyncConnectionPool.session_state }
        @session_state = enabled? ? self.class.validate_session_state!(state) : AsyncConnectionPool.session_state
        @max_raw_connections = enabled? ? cast_max_raw_connections : DEFAULT_MAX_RAW_CONNECTIONS
      end

      #: () -> bool
      def enabled?
        @enabled
      end

      #: Integer
      attr_reader :max_raw_connections

      #: () -> Symbol
      attr_reader :session_state

      #: () -> bool
      def reset_on_checkin?
        boolean(@config.fetch(:reset_on_checkin, AsyncConnectionPool.reset_on_checkin))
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

    private

      #: (untyped value) -> bool
      def boolean(value)
        ActiveModel::Type::Boolean.new.cast(value) ? true : false
      end

      # Raises ArgumentError unless the value is a positive integer.
      #
      #: () -> Integer
      def cast_max_raw_connections
        value = @config.fetch(:max_raw_connections, DEFAULT_MAX_RAW_CONNECTIONS)
        count = value.is_a?(String) ? Integer(value, 10, exception: false) : Integer(value, exception: false)
        return count if count&.positive?

        raise ArgumentError, "max_raw_connections must be a positive integer (got #{value.inspect})"
      end
    end
  end
end
