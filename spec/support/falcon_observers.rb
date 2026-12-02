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

  # trilogy has no connection attribute to name the app's connections by, so the observer counts the other sessions of
  # the app's user on the app's database. Without the PROCESS privilege a user sees only its own sessions, which is
  # all this needs.
  class MySQL
    def initialize
      require 'trilogy'

      @username = ENV.fetch('DATABASE_USERNAME', 'async_connection_pool')
      @database = ENV.fetch('DATABASE', 'async_connection_pool_test')
      @connection = Trilogy.new(host: ENV.fetch('DATABASE_HOST', '127.0.0.1'),
                                port: ENV.fetch('DATABASE_PORT', 3306).to_i,
                                username: @username, password: ENV.fetch('DATABASE_PASSWORD', nil),
                                database: @database)
    end

    def connections
      @connection.query(
        'SELECT count(*) FROM performance_schema.processlist ' \
        "WHERE USER = '#{@connection.escape(@username)}' AND DB = '#{@connection.escape(@database)}' " \
        'AND ID <> CONNECTION_ID()'
      ).to_a.dig(0, 0)
    end

    def close
      @connection.close
    end
  end

  BY_ADAPTER = { 'postgresql' => PostgreSQL, 'trilogy' => MySQL }.freeze

  def self.for(adapter)
    BY_ADAPTER[adapter]
  end
end
