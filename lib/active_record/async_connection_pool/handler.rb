# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    # What differs between database drivers: health checks, cleanliness, reset, closing and per-session state.
    # Subclasses register themselves for an adapter class; the core supplies attach, detach, pinning and the pool.
    class Handler
      Registration = Struct.new(:adapter_class_name, :handler_class, :excludes)

      @registrations = {} #: Hash[String, Registration]

      class << self
        # Registered handlers by adapter class name.
        #
        #: () -> Hash[String, Registration]
        attr_reader :registrations # :nodoc:

        # Registers the handler for the named adapter class and its subclasses, except those in `excludes` (classes
        # or class names). The adapter extension is prepended when the adapter class loads.
        #
        #: (String adapter_class_name, Class handler_class, load_hook: Symbol, ?excludes: Array[Class | String]) -> void
        def register(adapter_class_name, handler_class, load_hook:, excludes: [])
          registrations[adapter_class_name] = Registration.new(adapter_class_name, handler_class, excludes)
          ActiveSupport.on_load(load_hook) { prepend AdapterExtension }
        end

        # The handler class of the nearest registered ancestor of the adapter class.
        #
        #: (Class adapter_class) -> Class
        def for(adapter_class)
          registration, = registrations.values.filter_map do |reg|
            registered = reg.adapter_class_name.safe_constantize
            [reg, adapter_class.ancestors.index(registered)] if registered.is_a?(Class) && adapter_class <= registered
          end.min_by(&:last)

          unless registration
            raise UnsupportedAdapterError, "#{adapter_class.name} does not support raw_pool: no handler is registered"
          end
          if excluded?(adapter_class, registration.excludes)
            raise UnsupportedAdapterError,
                  "#{adapter_class.name} does not support raw_pool: #{registration.handler_class.name} excludes it"
          end

          registration.handler_class
        end

      private

        #: (Class adapter_class, Array[Class | String] excludes) -> bool
        def excluded?(adapter_class, excludes)
          excludes.any? do |excluded|
            excluded = excluded.safe_constantize if excluded.is_a?(String)
            excluded.is_a?(Class) && adapter_class <= excluded
          end
        end
      end

      #: ActiveRecord::DatabaseConfigurations::DatabaseConfig
      attr_reader :db_config

      #: DatabaseOptions
      attr_reader :options

      #: (ActiveRecord::DatabaseConfigurations::DatabaseConfig db_config, DatabaseOptions options) -> void
      def initialize(db_config, options)
        @db_config = db_config
        @options = options
      end

      # The raw pool's size, given the size the database config asked for.
      #
      #: (Integer requested) -> Integer
      def max_raw_connections(requested)
        requested
      end

      # Called after the adapter attaches the entry, before it runs anything on it.
      #
      #: (untyped adapter, RawEntry entry) -> void
      def adopt(adapter, entry); end

      # Called while the adapter is still attached, before the entry goes back to the pool or is closed.
      #
      #: (untyped adapter, RawEntry entry) -> void
      def release(adapter, entry); end

      # Whether the entry can be reused by another adapter as it is.
      #
      #: (RawEntry _entry) -> bool
      def clean?(_entry)
        true
      end

      # Brings the entry back to a known state through the still-attached adapter. False means it must be closed.
      #
      #: (untyped _adapter, RawEntry _entry) -> bool
      def reset(_adapter, _entry) # rubocop:disable Naming/PredicateMethod
        false
      end

      #: (untyped _raw) -> void
      def close(_raw)
        raise NotImplementedError, "#{self.class.name}#close"
      end

      # Closes the raw connection of an entry the raw pool is done with, given the state kept with it.
      #
      #: (RawEntry entry) -> void
      def close_entry(entry)
        close(entry.raw)
      end

      # Whether the raw pool may close the idle entry for `idle_timeout` or `max_age`. Health checks apply regardless.
      #
      #: (RawEntry _entry) -> bool
      def expirable?(_entry)
        true
      end

      #: (untyped _raw) -> bool
      def healthy?(_raw)
        raise NotImplementedError, "#{self.class.name}#healthy?"
      end

      # Lets go of a raw connection inherited across fork without closing it, so the parent's session is untouched
      # even when the child later frees the driver object.
      #
      #: (untyped _raw) -> void
      def discard(_raw); end

      # Whether a statement is still running on the raw connection, as when the fiber that sent it was interrupted.
      #
      #: (untyped _raw) -> bool
      def in_flight?(_raw)
        false
      end

      # How the database lexes quotes and comments, for `SessionState`: `:postgresql`, `:sqlite`, `:mysql` (or one of
      # its `sql_mode` variants), or `:any` to read SQL as all of them would.
      #
      #: () -> Symbol
      def sql_dialect
        :any
      end

      # Patterns for statements that leave state in the database session, matched case-insensitively at the start of
      # each statement.
      #
      #: () -> Array[Regexp | String]
      def session_state_patterns
        []
      end

      # Patterns matched case-insensitively anywhere in each statement's code, with quoted text and comments blanked
      # (see `SessionState.code`), for forms such as function calls that need not start the statement. `\A` anchors
      # one at the start of the statement.
      #
      #: () -> Array[Regexp | String]
      def session_state_code_patterns
        []
      end

      # Whether the statement leaves state in the database session that later statements may depend on. `sql` may hold
      # several statements. Not called for statements Rails or the handler issue themselves (`configure_connection`,
      # `reset`).
      #
      #: (String sql) -> bool
      def session_state_statement?(sql)
        SessionState.matches?(sql, session_state_patterns, dialect: sql_dialect) ||
          SessionState.code_matches?(sql, session_state_code_patterns, dialect: sql_dialect)
      end

      # As `session_state_statement?`, for SQL about to run on the entry's raw connection: the core detects through
      # this, so a handler whose lexing depends on the session (MySQL's `sql_mode`) can read it from the entry.
      #
      #: (String sql, RawEntry _entry) -> bool
      def session_state_statement_on?(sql, _entry)
        session_state_statement?(sql)
      end
    end
  end
end
