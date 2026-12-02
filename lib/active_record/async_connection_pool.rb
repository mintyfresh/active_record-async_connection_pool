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
    end

    @session_state = :pin
    @reset_on_checkin = false
  end
end

ActiveSupport.on_load(:active_record) do
  ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(ActiveRecord::AsyncConnectionPool::PoolExtension)
end
