# frozen_string_literal: true

Rails.application.routes.draw do
  get 'work', to: 'demo#work'
  get 'slow', to: 'demo#slow'
  get 'stream', to: 'demo#stream'
  get '_stats', to: 'stats#show'
end
