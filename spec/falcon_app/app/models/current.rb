# frozen_string_literal: true

# Per-request state, set by GraphqlController, which the GraphQL specs read back from resolvers and sources.
class Current < ActiveSupport::CurrentAttributes
  attribute :request_tag
end
