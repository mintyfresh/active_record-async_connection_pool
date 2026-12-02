# frozen_string_literal: true

RSpec.configure do |config|
  config.filter_run_excluding :postgresql unless ENV['DATABASE_ADAPTER'] == 'postgresql'
end

# A pool with `raw_pool: true` on the dummy app's PostgreSQL database, kept apart from the dummy app's own pool.
# Transactional fixtures are off, since they pin the connection and would hide every detach.
RSpec.shared_context 'with a raw pool postgresql database' do
  self.use_transactional_tests = false

  let(:raw_pool_owner)  { 'AsyncConnectionPoolPostgreSQLSpec' }
  let(:raw_pool_config) { { raw_pool: true, max_raw_connections: 1, checkout_timeout: 0.2 } }
  let(:pool) do
    ActiveRecord::Base.connection_handler.establish_connection(
      ActiveRecord::Base.connection_db_config.configuration_hash.merge(raw_pool_config),
      owner_name: raw_pool_owner
    )
  end
  let(:raw_pool) { pool.raw_pool }

  after(:each) do
    ActiveRecord::Base.connection_handler.remove_connection_pool(raw_pool_owner)
  end

  # The raw connection the adapter holds right now, if any.
  def raw_of(conn)
    conn.instance_variable_get(:@raw_connection)
  end

  # The raw pool entry the adapter holds right now, if any.
  def entry_of(conn)
    conn.instance_variable_get(:@async_entry)
  end

  # The SQL of every statement run during the block.
  def capture_sql(&)
    sqls = []
    callback = -> (event) { sqls << event.payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, 'sql.active_record', &)
    sqls
  end
end
