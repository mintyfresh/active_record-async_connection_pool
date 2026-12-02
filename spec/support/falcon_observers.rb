# frozen_string_literal: true

# Counts the Falcon app's open database connections from the database server, over a connection of its own, so the
# count does not depend on the pool's own bookkeeping. One class per adapter, each answering `connections` and
# `close`; an adapter without one (SQLite, which has no server) is sampled from the app's /_stats instead.
module FalconObservers
  # The app's connection name (spec/falcon_app/config/database.yml).
  APPLICATION_NAME = 'async_connection_pool_falcon'

  class PostgreSQL
    def initialize
      require 'pg'

      @connection = PG.connect(host: ENV.fetch('DATABASE_HOST', 'localhost'), port: ENV.fetch('DATABASE_PORT', 5432),
                               user: ENV.fetch('DATABASE_USERNAME', nil),
                               password: ENV.fetch('DATABASE_PASSWORD', nil),
                               dbname: ENV.fetch('DATABASE', 'async_connection_pool_test'),
                               application_name: "#{APPLICATION_NAME}_observer")
    end

    def connections
      @connection.exec_params('SELECT count(*) FROM pg_stat_activity WHERE application_name = $1',
                              [APPLICATION_NAME]).getvalue(0, 0).to_i
    end

    def close
      @connection.close
    end
  end

  # A MySQL observer goes here for trilogy and mysql2.
  BY_ADAPTER = { 'postgresql' => PostgreSQL }.freeze

  def self.for(adapter)
    BY_ADAPTER[adapter]
  end
end
