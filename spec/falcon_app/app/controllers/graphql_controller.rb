# frozen_string_literal: true

# A GraphQL endpoint as an app would write it. POST /graphql/plain runs PlainSchema (resolvers query directly, one
# after another); POST /graphql/dataloader runs DataloaderSchema (graphql-ruby's AsyncDataloader, child fibers).
class GraphqlController < ApplicationController
  SCHEMAS = { 'plain' => PlainSchema, 'dataloader' => DataloaderSchema }.freeze

  before_action { Current.request_tag = request.uuid }

  def execute
    render json: schema.execute(params[:query], operation_name: params[:operationName],
                                                variables: parse_variables(params[:variables]),
                                                context: build_graphql_context)
  end

private

  def schema
    SCHEMAS.fetch(params[:schema])
  end

  # The tag travels explicitly in the context too, so a resolver can tell a missing Current apart from a wrong one.
  def build_graphql_context
    { request_tag: request.uuid }
  end

  def parse_variables(variables)
    case variables
    when String then variables.empty? ? {} : JSON.parse(variables)
    when ActionController::Parameters then variables.to_unsafe_h
    else variables || {}
    end
  end
end
