# frozen_string_literal: true

# Test-only: the pool's counters, for the Falcon specs. It runs no SQL, so it never attaches a raw connection.
class StatsController < ApplicationController
  def show
    pool = ActiveRecord::Base.connection_pool

    render json: pool.stat.merge(leased_by_request: pool.active_connection?)
  end
end
