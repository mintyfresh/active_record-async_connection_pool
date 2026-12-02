# frozen_string_literal: true

# Reads Current.request_tag from inside a Dataloader source's fiber.
class RequestTagSource < GraphQL::Dataloader::Source
  def fetch(keys)
    keys.map { Current.request_tag }
  end
end
