# frozen_string_literal: true

class DataloaderSchema < GraphQL::Schema
  query DataloaderQueryType
  use GraphQL::Dataloader::AsyncDataloader
end
