# frozen_string_literal: true

require_relative 'lib/active_record/async_connection_pool/version'

Gem::Specification.new do |spec|
  spec.name        = 'active_record-async_connection_pool'
  spec.version     = ActiveRecord::AsyncConnectionPool::VERSION
  spec.authors     = ['Minty Fresh']
  spec.email       = ['7896757+mintyfresh@users.noreply.github.com']
  spec.homepage    = 'https://github.com/mintyfresh/active_record-async_connection_pool'
  spec.summary     = 'Lets fibers share a small pool of database connections under ActiveRecord'
  spec.description = 'Attaches physical database connections to ActiveRecord fibers only while they run queries, ' \
                     'so many fibers can share a small pool of raw connections.'
  spec.license     = 'MIT'

  spec.required_ruby_version = '>= 3.3'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = spec.homepage
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    Dir['lib/**/*', 'MIT-LICENSE', 'Rakefile', 'README.md']
  end

  spec.add_dependency 'activerecord', '>= 8.1', '< 8.2'
end
