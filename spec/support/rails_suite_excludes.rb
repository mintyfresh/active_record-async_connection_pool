# frozen_string_literal: true

# Loaded through RUBYOPT by bin/rails-adapter-tests alongside force_raw_pool.rb. Skips the ActiveRecord tests listed
# in rails_suite_excludes.yml, which assert stock internals the gem changes by design. Inert elsewhere, as
# force_raw_pool.rb is.
return unless ENV['ASYNC_CONNECTION_POOL_RAILS_SUITE'] && defined?(Bundler)

require 'active_support/lazy_load_hooks'

# Adapts ActiveRecord's test helpers that reach for an adapter's own physical connection, which a detached adapter
# does not have.
module AsyncConnectionPoolAdapterHelper
  # Tests that identify, stub or break the leased adapter's physical connection themselves, without a helper below.
  # Every adapter they lease keeps its raw connection until the test ends.
  PINNED_TESTS = %w[
    ActiveRecord::ConnectionAdapters::PostgreSQLAdapterTest#test_translate_no_connection_exception_to_not_established
    ActiveRecord::TransactionTest#test_begins_isolated_transactions_with_separate_queries_if_multi_statement_disabled
    ActiveRecord::TransactionTest#test_begins_isolated_transactions_with_one_query_if_multi_statement_enabled
  ].freeze

  # Tests that hold three transactions open at once on threads that wait for each other, which needs three physical
  # connections, as it would from a stock pool. They run with a raw pool of three instead of the forced two.
  WIDER_RAW_POOL_TESTS = %w[
    test_three_concurrent_find_or_create_by_within_repeatable_read_transactions
    test_three_concurrent_find_or_create_by_bang_within_repeatable_read_transactions
    test_three_concurrent_find_or_create_by_within_savepoints_in_repeatable_read_transactions
    test_three_concurrent_find_or_create_by_within_read_committed_transactions
    test_three_concurrent_find_or_create_by_bang_within_read_committed_transactions
  ].map { |test| "CreateOrFindByWithinTransactions##{test}" }.freeze
  WIDER_RAW_POOL_SIZE = 3

  class << self
    # The running test from PINNED_TESTS, if any, whose leases are pinned.
    #: untyped
    attr_accessor :pinning_test
  end

  # Pins each adapter leased while a test from PINNED_TESTS runs, eg. from a pool it established itself.
  module PoolLeases
    #: () -> untyped
    def lease_connection
      connection = super
      AsyncConnectionPoolAdapterHelper.pinning_test&.async_pin_for_test(connection)
      connection
    end
  end

  # Asks the adapter's `@raw_connection` whether the server has a transaction open. A detached adapter has no raw
  # connection, so none is open; without this, the helper calls `nil` and reads the error as an open transaction
  # (SQLite) or raises (PostgreSQL).
  #
  #: (untyped connection) -> bool
  def raw_transaction_open?(connection)
    return false if connection.async_raw_pool && !connection.attached?

    super
  end

  # These break or identify the adapter's physical connection and then test what the adapter does with it, so the
  # adapter keeps one raw connection for the rest of the test, as a stock adapter does.
  #
  #: (untyped connection) -> untyped
  def remote_disconnect(connection)
    async_pin_for_test(connection)
    super
  end

  #: (untyped connection) -> untyped
  def connection_id_from_server(connection)
    async_pin_for_test(connection)
    super
  end

  #: () -> void
  def before_setup
    super
    test = "#{self.class}##{name}"
    if PINNED_TESTS.include?(test)
      AsyncConnectionPoolAdapterHelper.pinning_test = self
      async_pin_for_test(ActiveRecord::Base.lease_connection)
    end
    async_widen_raw_pool if WIDER_RAW_POOL_TESTS.include?(test)
  end

  #: () -> void
  def after_teardown
    super
  ensure
    AsyncConnectionPoolAdapterHelper.pinning_test = nil
    @async_pinned_for_test&.each { |connection| connection.release_lease_pin!(:rails_suite) }
    async_restore_raw_pool
  end

  #: (untyped connection) -> void
  def async_pin_for_test(connection)
    return unless connection.async_raw_pool

    connection.lease_pin!(:rails_suite)
    (@async_pinned_for_test ||= []) << connection unless @async_pinned_for_test&.include?(connection)
  end

private

  #: () -> void
  def async_widen_raw_pool
    return unless (raw_pool = ActiveRecord::Base.connection_pool.raw_pool)

    @async_widened = [raw_pool, raw_pool.size]
    raw_pool.instance_variable_set(:@size, WIDER_RAW_POOL_SIZE)
  end

  # Closes the extra raw connection along with the others, so the raw pool is back to its own size.
  #
  #: () -> void
  def async_restore_raw_pool
    return unless @async_widened

    raw_pool, size = @async_widened
    raw_pool.instance_variable_set(:@size, size)
    raw_pool.recycle!
  end
end

ActiveSupport.on_load(:active_support_test_case) do
  require 'yaml'

  # An entry with an `adapter` only applies to that adapter's run (ActiveRecord's rake task sets ARCONN to it).
  excluded = YAML.load_file(File.expand_path('rails_suite_excludes.yml', __dir__)).filter_map do |entry|
    next if entry.key?('adapter') && entry['adapter'] != ENV['ARCONN']

    [entry.fetch('test'), entry.fetch('reason')]
  end.to_h

  Minitest::Runnable.singleton_class.prepend(Module.new do
    define_method(:filter_runnable_methods) do |*args|
      super(*args).reject { |method| excluded.key?("#{self}##{method}") }
    end
  end)

  # ActiveRecord::TestCase is defined after this hook runs, so it is adapted once the tests are loaded.
  Minitest.singleton_class.prepend(Module.new do
    define_method(:run) do |*args|
      ActiveRecord::TestCase.prepend(AsyncConnectionPoolAdapterHelper) if defined?(ActiveRecord::TestCase)
      ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(AsyncConnectionPoolAdapterHelper::PoolLeases)
      super(*args)
    end
  end)
end
