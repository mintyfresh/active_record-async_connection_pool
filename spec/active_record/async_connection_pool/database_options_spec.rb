# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ActiveRecord::AsyncConnectionPool::DatabaseOptions do
  subject(:options) { described_class.new(db_config) }

  let(:config)    { {} }
  let(:db_config) { ActiveRecord::DatabaseConfigurations::HashConfig.new('test', 'primary', { adapter: 'sqlite3' }.merge(config)) }

  around(:each) do |example|
    original = ActiveRecord::AsyncConnectionPool.session_state
    example.run
  ensure
    ActiveRecord::AsyncConnectionPool.session_state = original
  end

  context 'without raw_pool' do
    it 'is disabled and leaves the adapter pool size alone', :aggregate_failures do
      expect(options).not_to be_enabled
      expect(options.adapter_pool_size).to be_nil
    end

    context 'with an invalid session_state' do
      let(:config) { { session_state: 'bogus' } }

      it { expect { options }.not_to raise_error }
    end
  end

  context 'with raw_pool: true' do
    let(:config) { { raw_pool: true } }

    it 'applies the defaults', :aggregate_failures do
      expect(options).to be_enabled
      expect(options.max_raw_connections).to eq(5)
      expect(options.session_state).to eq(:pin)
      expect(options).not_to be_reset_on_checkin
      expect(options.adapter_pool_size).to eq(1024)
    end

    context 'with max_connections' do
      let(:config) { { raw_pool: true, max_connections: 50 } }

      it 'leaves the adapter pool size alone' do
        expect(options.adapter_pool_size).to be_nil
      end
    end

    context 'with max_raw_connections and reset_on_checkin' do
      let(:config) { { raw_pool: true, max_raw_connections: 9, reset_on_checkin: true } }

      it 'reads them', :aggregate_failures do
        expect(options.max_raw_connections).to eq(9)
        expect(options).to be_reset_on_checkin
      end
    end

    context 'with session_state: "raise"' do
      let(:config) { { raw_pool: true, session_state: 'raise' } }

      it { expect(options.session_state).to eq(:raise) }
    end

    context 'with an invalid session_state' do
      let(:config) { { raw_pool: true, session_state: 'bogus' } }

      it { expect { options }.to raise_error(ArgumentError, /session_state/) }
    end

    context 'with a global session_state of :raise' do
      before(:each) { ActiveRecord::AsyncConnectionPool.session_state = :raise }

      it { expect(options.session_state).to eq(:raise) }

      context 'with a session_state key' do
        let(:config) { { raw_pool: true, session_state: 'pin' } }

        it { expect(options.session_state).to eq(:pin) }
      end
    end
  end
end
