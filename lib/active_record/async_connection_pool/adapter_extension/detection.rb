# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    module AdapterExtension
      # What happens when a statement leaves state in the database session, per the handler: pinned, the raw
      # connection is tainted so it is reset or closed when the pin ends; unpinned, it is pinned for the rest of the
      # lease, or the statement is refused, per `session_state`.
      module Detection
      private

        # The patterns are UTF-8, but SQL in another encoding (often binary) or not valid in its own still goes to the
        # driver, so it is read as UTF-8 with invalid bytes replaced, rather than raising from the pattern match. SQL
        # that is not a string is left for the driver to reject.
        #
        #: (untyped sql) -> void
        def async_detect_session_state(sql)
          return unless sql.is_a?(String)

          unless sql.encoding == Encoding::UTF_8 && sql.valid_encoding?
            sql = sql.dup.force_encoding(Encoding::UTF_8).scrub
          end
          handler = async_raw_pool.handler
          return unless handler.session_state_statement_on?(sql, @async_entry)

          if raw_pinned?
            @async_entry.taint!
          elsif handler.options.session_state == :raise
            raise UnpinnedSessionStateError,
                  "#{sql.inspect} leaves state in the database session outside a pin. Wrap it in " \
                  '`pin { ... }` so the connection stays attached, or set `session_state: :pin`.'
          else
            async_pin_for_session_state(sql)
          end
        end

        #: (String sql) -> void
        def async_pin_for_session_state(sql)
          lease_pin!(:session_state)
          @async_entry.taint!
          ActiveSupport::Notifications.instrument(SESSION_STATE, sql:, policy: :pin)
          (logger || ActiveRecord::Base.logger)&.warn(async_session_state_warning(sql))
        end

        #: (String sql) -> String
        def async_session_state_warning(sql)
          source = ActiveRecord::LogSubscriber.backtrace_cleaner.first_clean_frame
          "#{sql.inspect} leaves state in the database session, so the connection is pinned until the lease ends" \
            "#{" (called from #{source})" if source}. Wrap it in `pin { ... }` or remove it."
        end
      end
    end
  end
end
