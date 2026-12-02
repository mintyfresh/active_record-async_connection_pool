# frozen_string_literal: true

# A pool with `raw_pool: true` on its own SQLite file, kept apart from the dummy app's connection. Transactional
# fixtures are off, since they pin the connection and would hide every detach.
RSpec.shared_context 'with a raw pool database' do
  self.use_transactional_tests = false

  let(:raw_pool_owner)  { 'AsyncConnectionPoolSpec' }
  let(:raw_pool_dir)    { Dir.mktmpdir('async_connection_pool') }
  let(:raw_pool_config) { { raw_pool: true, max_raw_connections: 1, checkout_timeout: 0.2 } }
  let(:pool) do
    ActiveRecord::Base.connection_handler.establish_connection(
      { adapter: 'sqlite3', database: File.join(raw_pool_dir, 'raw_pool.sqlite3') }.merge(raw_pool_config),
      owner_name: raw_pool_owner
    )
  end

  after(:each) do
    ActiveRecord::Base.connection_handler.remove_connection_pool(raw_pool_owner)
    FileUtils.rm_rf(raw_pool_dir)
  end

  # The raw connection the adapter holds right now, if any.
  def raw_of(conn)
    conn.instance_variable_get(:@raw_connection)
  end
end
