# frozen_string_literal: true

# Resolvers that query directly: `posts` looks its posts up one after another, in the request's fiber.
class PlainQueryType < GraphQL::Schema::Object
  field :post, PostType do
    argument :id, ID
  end

  field :posts, [PostType], null: false do
    argument :ids, [ID]
  end

  field :request_tag, String, description: 'Current.request_tag, as the resolver sees it'
  field :context_request_tag, String, description: 'The request tag passed explicitly in the GraphQL context'

  def post(id:)
    Post.find(id)
  end

  def posts(ids:)
    ids.map { |id| Post.find(id) }
  end

  def request_tag
    Current.request_tag
  end

  def context_request_tag
    context[:request_tag]
  end
end
