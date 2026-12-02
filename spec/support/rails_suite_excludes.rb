# frozen_string_literal: true

# Loaded through RUBYOPT by bin/rails-adapter-tests alongside force_raw_pool.rb. Skips the ActiveRecord tests listed
# in rails_suite_excludes.yml, which assert stock internals the gem changes by design. Inert elsewhere, as
# force_raw_pool.rb is.
return unless ENV['ASYNC_CONNECTION_POOL_RAILS_SUITE'] && defined?(Bundler)

require 'active_support/lazy_load_hooks'

# Adapts ActiveRecord's test helpers that reach for an adapter's own physical connection, which a detached adapter
# does not have.
module AsyncConnectionPoolAdapterHelper
  # Tests that identify or break the leased adapter's physical connection themselves, without a helper below.
  PINNED_TESTS = %w[
    ActiveRecord::ConnectionAdapters::PostgreSQLAdapterTest#test_translate_no_connection_exception_to_not_established
  ].freeze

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
    async_pin_for_test(ActiveRecord::Base.lease_connection) if PINNED_TESTS.include?("#{self.class}##{name}")
  end

  #: () -> void
  def after_teardown
    super
  ensure
    @async_pinned_for_test&.each { |connection| connection.release_lease_pin!(:rails_suite) }
  end

private

  #: (untyped connection) -> void
  def async_pin_for_test(connection)
    return unless connection.async_raw_pool

    connection.lease_pin!(:rails_suite)
    (@async_pinned_for_test ||= []) << connection
  end
end

ActiveSupport.on_load(:active_support_test_case) do
  require 'yaml'

  excluded = YAML.load_file(File.expand_path('rails_suite_excludes.yml', __dir__)).to_h do |entry|
    [entry.fetch('test'), entry.fetch('reason')]
  end

  Minitest::Runnable.singleton_class.prepend(Module.new do
    define_method(:filter_runnable_methods) do |*args|
      super(*args).reject { |method| excluded.key?("#{self}##{method}") }
    end
  end)

  # ActiveRecord::TestCase is defined after this hook runs, so it is adapted once the tests are loaded.
  Minitest.singleton_class.prepend(Module.new do
    define_method(:run) do |*args|
      ActiveRecord::TestCase.prepend(AsyncConnectionPoolAdapterHelper) if defined?(ActiveRecord::TestCase)
      super(*args)
    end
  end)
end
