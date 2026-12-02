# frozen_string_literal: true

class PostType < GraphQL::Schema::Object
  field :id, ID, null: false
  field :title, String, null: false
end
