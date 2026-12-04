# typed: true
# frozen_string_literal: true

module ActiveRecord
  module AsyncConnectionPool
    class Error < ActiveRecord::ActiveRecordError; end

    # Raised when the database adapter is not one the pool supports.
    class UnsupportedAdapterError < Error; end

    # Raised when a fiber changes session state while `session_state` is `:raise`.
    class UnpinnedSessionStateError < Error; end

    # Raised when `postgresql_detector` is `:pg_query` but the pg_query gem can't be loaded.
    class DetectorUnavailableError < Error; end
  end
end
