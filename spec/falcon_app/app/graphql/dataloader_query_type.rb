# frozen_string_literal: true

# The same fields through Dataloader sources, which AsyncDataloader runs in child fibers (Async tasks). Each id gets a
# source of its own, so `posts` issues one query per id and the queries can overlap.
class DataloaderQueryType < PlainQueryType
  field :source_request_tag, String, description: 'Current.request_tag, as a Dataloader source sees it'

  def post(id:)
    dataloader.with(PostSource, id).load(id)
  end

  def posts(ids:)
    ids.map { |id| dataloader.with(PostSource, id).request(id) }.map(&:load)
  end

  def source_request_tag
    dataloader.with(RequestTagSource).load(:request_tag)
  end
end
