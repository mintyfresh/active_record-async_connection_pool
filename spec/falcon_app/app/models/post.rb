# frozen_string_literal: true

# A model whose every query is slow in the database, not in Ruby: its default scope adds a predicate that sleeps
# server-side, so `Post.find` takes QUERY_SECONDS while the app code stays plain Rails. SQLite has no server to sleep
# in (and its queries block the thread anyway), so there it is an ordinary model.
class Post < ApplicationRecord
  QUERY_SECONDS = 0.2
  COUNT = 50

  SLEEP_PREDICATES = {
    'postgresql' => "pg_sleep(#{QUERY_SECONDS}) IS NOT NULL",
    'trilogy'    => "SLEEP(#{QUERY_SECONDS}) = 0",
  }.freeze

  default_scope do
    predicate = SLEEP_PREDICATES[connection_db_config.adapter]
    predicate ? where(predicate) : all
  end
end
