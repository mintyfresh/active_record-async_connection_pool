# frozen_string_literal: true

require_relative 'boot'

require 'rails'
require 'active_record/railtie'
require 'action_controller/railtie'
require 'async/http/internet'
require 'graphql'

require 'active_record/async_connection_pool'

module FalconApp
  class Application < Rails::Application
    config.load_defaults Rails::VERSION::STRING.to_f

    config.api_only = true
    config.eager_load = true
    config.enable_reloading = false
    config.secret_key_base = 'falcon-integration-app'

    # Falcon runs each request in its own fiber, so ActiveRecord leases connections per fiber.
    config.active_support.isolation_level = :fiber

    config.logger = ActiveSupport::Logger.new($stderr)
    config.log_level = :warn

    # The tables the endpoints read, rebuilt on every boot.
    config.after_initialize do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.create_table(:falcon_items, force: true) { |t| t.string :name }
        conn.execute("INSERT INTO falcon_items (name) VALUES ('a'), ('b')")

        conn.create_table(:posts, force: true) { |t| t.string :title }
        titles = (1..Post::COUNT).map { |id| "('post #{id}')" }
        conn.execute("INSERT INTO posts (title) VALUES #{titles.join(', ')}")
      end
    end
  end
end
