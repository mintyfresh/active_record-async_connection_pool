# frozen_string_literal: true

require 'rails_helper'
require 'active_record/connection_adapters/sqlite3_adapter'

RSpec.describe ActiveRecord::AsyncConnectionPool::Handler do
  let(:sqlite_adapter) { ActiveRecord::ConnectionAdapters::SQLite3Adapter }
  let(:subclass)       { stub_const('AsyncConnectionPoolSpecAdapter', Class.new(sqlite_adapter)) }

  it 'resolves an adapter subclass to the nearest registered handler' do
    expect(described_class.for(subclass)).to eq(ActiveRecord::AsyncConnectionPool::Handlers::SQLite3)
  end

  it 'raises for an adapter without a handler' do
    unregistered = stub_const('AsyncConnectionPoolSpecUnregistered',
                              Class.new(ActiveRecord::ConnectionAdapters::AbstractAdapter))

    expect { described_class.for(unregistered) }
      .to raise_error(ActiveRecord::AsyncConnectionPool::UnsupportedAdapterError, /AsyncConnectionPoolSpecUnregistered/)
  end

  context 'when the handler excludes the subclass' do
    around(:each) do |example|
      saved = described_class.registrations.dup
      example.run
    ensure
      described_class.registrations.replace(saved)
    end

    before(:each) do
      described_class.register(sqlite_adapter.name, ActiveRecord::AsyncConnectionPool::Handlers::SQLite3,
                               load_hook: :async_connection_pool_handler_spec, excludes: [subclass])
    end

    it 'raises naming the subclass' do
      expect { described_class.for(subclass) }
        .to raise_error(ActiveRecord::AsyncConnectionPool::UnsupportedAdapterError, /AsyncConnectionPoolSpecAdapter/)
    end

    it 'still resolves the registered class itself' do
      expect(described_class.for(sqlite_adapter)).to eq(ActiveRecord::AsyncConnectionPool::Handlers::SQLite3)
    end
  end
end
