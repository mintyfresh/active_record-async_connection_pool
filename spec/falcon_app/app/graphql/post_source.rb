# frozen_string_literal: true

# Loads one post, by the id it was created for: a source per id, so each runs in its own fiber.
class PostSource < GraphQL::Dataloader::Source
  def initialize(id)
    super()
    @id = id
  end

  def fetch(ids)
    ids.map { |id| Post.find(id) }
  end
end
