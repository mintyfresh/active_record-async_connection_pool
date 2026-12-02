# frozen_string_literal: true

# Plain Rails, as an app would write it: the slowness is in the database (see Post).
class PostsController < ApplicationController
  before_action :set_post

  def show
    render json: @post
  end

private

  def set_post
    @post = Post.find(params[:id]) # rubocop:disable Rails/StrongParametersExpect -- as apps write it
  end
end
