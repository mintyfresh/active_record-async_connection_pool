# frozen_string_literal: true

Rails.application.routes.draw do
  get 'work', to: 'demo#work'
  get 'work_unleased', to: 'demo#work_unleased'
  get 'slow', to: 'demo#slow'
  get 'stream', to: 'demo#stream'
  post 'release_streams', to: 'demo#release_streams'
  get 'ping', to: 'demo#ping'
  get 'posts/:id', to: 'posts#show'
  post 'graphql/:schema', to: 'graphql#execute', constraints: { schema: /plain|dataloader/ }
  get '_stats', to: 'stats#show'
end
