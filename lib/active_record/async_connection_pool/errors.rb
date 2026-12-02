# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    class Error < ActiveRecord::ActiveRecordError; end

    # Raised when the database adapter is not one the pool supports.
    class UnsupportedAdapterError < Error; end

    # Raised when a fiber changes session state while `session_state` is `:raise`.
    class UnpinnedSessionStateError < Error; end
  end
end
