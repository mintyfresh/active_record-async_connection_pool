# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module Handlers
      class PostgreSQL < Handler
        # Prepended to `PostgreSQLAdapter` after `AdapterExtension`. With a raw pool, the session setters record the
        # adapter's value and the handler applies it to whichever raw connection is attached; advisory locks pin;
        # clearing the statement cache reaches idle raw connections too. Without one, every method defers to
        # ActiveRecord.
        module AdapterMethods
          #: (*untyped args) -> void
          def initialize(*args)
            super
            @async_pg_advisory_locks = 0
            @async_pg_configuring = false
            @async_pg_loading_types = false
            @async_pg_configured = nil #: Hash[Symbol, untyped]?
            @async_pg_min_messages = nil #: String?
            @async_pg_session_auth = nil #: String?
          end

          # The value is applied now, on the attached raw connection, and again on every raw connection this adapter
          # attaches to later. It never pins.
          #
          #: (String? schema_csv) -> void
          def schema_search_path=(schema_csv)
            if !async_raw_pool || @async_pg_configuring
              super
            elsif schema_csv
              async_pg_session_setting(:search_path, :@schema_search_path, schema_csv)
            end
          end

          #: (untyped level) -> void
          def client_min_messages=(level)
            if !async_raw_pool || @async_pg_configuring
              super
            else
              async_pg_session_setting(:client_min_messages, :@async_pg_min_messages, level.to_s)
            end
          end

          #: (String? user) -> void
          def session_auth=(user)
            if !async_raw_pool || @async_pg_configuring
              super
            else
              clear_cache!
              async_pg_session_setting(:session_auth, :@async_pg_session_auth, user)
            end
          end

          # Pinned from the first lock taken until the last is released, or the lease ends.
          #
          #: (Integer lock_id) -> bool
          def get_advisory_lock(lock_id)
            return super unless async_raw_pool

            lease_pin!(:advisory_lock)
            acquired = false
            begin
              acquired = without_session_state_detection { super }
            ensure
              if acquired
                @async_pg_advisory_locks += 1
              elsif @async_pg_advisory_locks.zero?
                release_lease_pin!(:advisory_lock)
              end
            end
            acquired
          end

          #: (Integer lock_id) -> bool
          def release_advisory_lock(lock_id)
            return super unless async_raw_pool

            released = without_session_state_detection { super }
            if released && @async_pg_advisory_locks.positive?
              @async_pg_advisory_locks -= 1
              release_lease_pin!(:advisory_lock) if @async_pg_advisory_locks.zero?
            end
            released
          end

          # A lock still held when the lease ends taints the raw connection, so `DISCARD ALL` releases it.
          #
          #: () -> void
          def release_lease_pins! # :nodoc:
            if @async_pg_advisory_locks.positive?
              @async_entry&.taint!
              @async_pg_advisory_locks = 0
            end
            super
          end

          # Clears the attached raw connection's statements, as ActiveRecord does, and bumps the raw pool's
          # statement generation so idle raw connections clear theirs before their next use. A new connection also
          # forgets the session settings, as ActiveRecord does for `schema_search_path`.
          #
          #: (?new_connection: bool) -> void
          def clear_cache!(new_connection: false)
            super
            return unless (raw_pool = async_raw_pool)

            if new_connection
              @async_pg_min_messages = nil
              @async_pg_session_auth = nil
            else
              generation = raw_pool.bump_statement_generation!
              @async_entry&.state&.store(:generation, generation)
            end
          end

          # Types may have changed, so prepared statements may be stale on every raw connection.
          #
          #: () -> untyped
          def reload_type_map
            result = super
            async_raw_pool&.bump_statement_generation! unless @async_pg_configuring || @async_pg_loading_types
            result
          end

        private

          # A new raw connection has no result decoders until `configure_connection` adds them, so the adapter forgets
          # the previous raw connection's: its statements before then must not update a decoder it does not have.
          #
          #: () -> void
          def connect
            if async_raw_pool
              @mapped_default_timezone = nil
              @timestamp_decoder = nil
            end
            super
          end

          # Configures the raw connection as ActiveRecord does, from the configured search path rather than the
          # adapter's, and records the result for the handler. The adapter's own values are applied on attach.
          #
          #: () -> void
          def configure_connection
            return super unless (raw_pool = async_raw_pool)

            desired = @schema_search_path
            @schema_search_path = nil
            @async_pg_configured = nil
            @async_pg_configuring = true
            begin
              super
              @async_pg_configured = raw_pool.handler.configuration(self)
            ensure
              @async_pg_configuring = false
              # Without its own value, the adapter takes the search path the session really has (`variables:` may
              # override `schema_search_path:`).
              @schema_search_path = desired || @async_pg_configured&.dig(:settings, :search_path) || @schema_search_path
            end
            raw_pool.handler.configured(self, @async_entry) if @async_entry
          end

          # Switching the session timezone to match `default_timezone` is the adapter's own doing, not session state.
          #
          #: () -> untyped
          def update_typemap_for_default_timezone
            return super unless async_raw_pool

            without_session_state_detection { super }
          end

          # Loads the adapter's type map without invalidating prepared statements, for an adapter that has not
          # configured a raw connection itself.
          #
          #: () -> void
          def async_pg_load_type_map
            @async_pg_loading_types = true
            reload_type_map
          ensure
            @async_pg_loading_types = false
          end

          # Records the value as the adapter's, then applies it on the attached raw connection. If it cannot be
          # applied, the previous value is kept.
          #
          #: (Symbol key, Symbol ivar, untyped value) -> void
          def async_pg_session_setting(key, ivar, value)
            previous = instance_variable_get(ivar)
            instance_variable_set(ivar, value)
            begin
              with_raw_connection do
                without_session_state_detection do
                  async_raw_pool.handler.set_session(self, @async_entry, key, value)
                end
              end
            rescue Exception # rubocop:disable Lint/RescueException
              instance_variable_set(ivar, previous)
              raise
            end
          end

          # The advisory locks were the raw connection's, so they go with it.
          #
          #: (RawEntry entry) -> void
          def async_forget(entry)
            super
            @async_pg_advisory_locks = 0
          end
        end
      end
    end
  end
end

ActiveSupport.on_load(:active_record_postgresqladapter) do
  prepend ActiveRecord::AsyncConnectionPool::Handlers::PostgreSQL::AdapterMethods
end
