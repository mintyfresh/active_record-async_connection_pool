# frozen_string_literal: true

# Loaded through RUBYOPT by bin/rails-adapter-tests, after bundler/setup, into every Ruby process of an ActiveRecord
# test run. Once ActiveRecord::Base loads, it loads the gem and turns `raw_pool` on for every database config whose
# adapter has a handler, with a raw pool of two, so ActiveRecord's own adapter tests run through the gem. Configs for
# adapters without one (the suite's abstract and fake adapters) are left alone.
#
# Inert elsewhere: the gem's own suite requires every file under spec/support, and `bundle` itself starts with
# RUBYOPT before Bundler has set up the load path.
return unless ENV['ASYNC_CONNECTION_POOL_RAILS_SUITE'] && defined?(Bundler)

require 'active_support/lazy_load_hooks'

$LOAD_PATH.unshift(File.expand_path('../../lib', __dir__))

# Prepended to DatabaseOptions, so only the gem sees the forced options: the adapter still gets its config as is.
module AsyncConnectionPoolForceRawPool
  OPTIONS = { raw_pool: true, max_raw_connections: 2 }.freeze

  #: (untyped db_config) -> void
  def initialize(db_config)
    if forced?(db_config)
      db_config = ActiveRecord::DatabaseConfigurations::HashConfig.new(
        db_config.env_name, db_config.name, db_config.configuration_hash.merge(OPTIONS)
      )
    end
    super
  end

private

  #: (untyped db_config) -> bool
  def forced?(db_config)
    ActiveRecord::AsyncConnectionPool::Handler.for(db_config.adapter_class)
    true
  rescue StandardError
    false
  end
end

ActiveSupport.on_load(:active_record) do
  require 'active_record/async_connection_pool'
  ActiveRecord::AsyncConnectionPool::DatabaseOptions.prepend(AsyncConnectionPoolForceRawPool)
end
