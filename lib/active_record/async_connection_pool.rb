# typed: true
# frozen_string_literal: true

require 'active_record'
require 'active_record/async_connection_pool/version'
require 'active_record/async_connection_pool/errors'
require 'active_record/async_connection_pool/database_options'
require 'active_record/async_connection_pool/raw_entry'
require 'active_record/async_connection_pool/raw_pool'
require 'active_record/async_connection_pool/session_state'
require 'active_record/async_connection_pool/handler'
require 'active_record/async_connection_pool/adapter_extension'
require 'active_record/async_connection_pool/pool_extension'
require 'active_record/async_connection_pool/handlers/sqlite3'
require 'active_record/async_connection_pool/handlers/postgresql'
require 'active_record/async_connection_pool/handlers/trilogy'

module ActiveRecord
  # Lets fibers share a small pool of physical database connections, attaching one to a fiber only while it runs
  # a query. Enabled per database with `raw_pool: true` in database.yml.
  module AsyncConnectionPool
    SESSION_STATES = %i[pin raise].freeze
    POSTGRESQL_DETECTORS = %i[auto pg_query lexer].freeze
    POSTGRESQL_DETECTOR_ENV = 'ASYNC_CONNECTION_POOL_POSTGRESQL_DETECTOR'

    class << self
      # What to do when a fiber changes session state (eg. advisory locks, `SET`): `:pin` keeps the connection
      # attached to the fiber, `:raise` raises. A database's `session_state` key overrides this.
      #
      #: () -> Symbol
      attr_reader :session_state

      # Whether connections are reset when they return to the raw pool, by default.
      #
      #: bool
      attr_accessor :reset_on_checkin

      #: (Symbol | String) -> void
      def session_state=(value)
        @session_state = DatabaseOptions.validate_session_state!(value)
      end

      # How PostgreSQL statements are checked for session state: `:pg_query` parses them with the pg_query gem,
      # `:lexer` matches them with the gem's own lexer, and `:auto` uses pg_query when it can be loaded.
      #
      #: () -> Symbol
      attr_reader :postgresql_detector

      # Raises `DetectorUnavailableError` for `:pg_query` when the pg_query gem can't be loaded.
      #
      #: (Symbol | String) -> void
      def postgresql_detector=(value)
        detector = validate_postgresql_detector!(value)
        Handlers::PostgreSQL::PgQueryDetector.load! if detector == :pg_query
        @postgresql_detector = detector
      end

      # The detector `ASYNC_CONNECTION_POOL_POSTGRESQL_DETECTOR` names, or `:auto` when it is unset or empty.
      #
      #: (?untyped env) -> Symbol
      def default_postgresql_detector(env = ENV)
        value = env[POSTGRESQL_DETECTOR_ENV].to_s
        value.empty? ? :auto : validate_postgresql_detector!(value)
      end

    private

      #: (untyped value) -> Symbol
      def validate_postgresql_detector!(value)
        detector = value.to_s.to_sym
        return detector if POSTGRESQL_DETECTORS.include?(detector)

        raise ArgumentError,
              "postgresql_detector must be one of #{POSTGRESQL_DETECTORS.join(', ')} (got #{value.inspect})"
      end
    end

    @session_state = :pin
    @postgresql_detector = default_postgresql_detector
    @reset_on_checkin = false
  end
end

ActiveSupport.on_load(:active_record) do
  ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(ActiveRecord::AsyncConnectionPool::PoolExtension)
end
