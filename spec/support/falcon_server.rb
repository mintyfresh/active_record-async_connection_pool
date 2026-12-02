# frozen_string_literal: true

require 'fileutils'
require 'net/http'
require 'rbconfig'
require 'socket'

# Runs spec/falcon_app under a real Falcon server in a subprocess, configured by its falcon.rb: one server process,
# so the pool's counters describe the whole server. Its output goes to tmp/falcon_server.log.
class FalconServer
  APP_ROOT = File.expand_path('../falcon_app', __dir__)
  LOG_PATH = File.expand_path('../../tmp/falcon_server.log', __dir__)
  BOOT_TIMEOUT = 60
  STOP_TIMEOUT = 10

  attr_reader :port

  def start
    @port = free_port
    FileUtils.mkdir_p(File.dirname(LOG_PATH))
    @pid = Process.spawn(environment, *command, chdir: APP_ROOT, in: File::NULL, %i[out err] => [LOG_PATH, 'w'],
                                                pgroup: true)
    wait_until_ready
    self
  rescue StandardError
    stop
    raise
  end

  # Stops the whole process group (falcon host forks its server process), killing it if it outlives STOP_TIMEOUT.
  def stop
    return unless @pid

    signal('TERM')
    deadline = monotonic + STOP_TIMEOUT
    sleep 0.05 until (reaped = reap) || monotonic > deadline
    signal('KILL')
    Process.waitpid(@pid) unless reaped
  rescue Errno::ECHILD
    nil
  ensure
    @pid = nil
  end

  def url(path = '')
    "http://127.0.0.1:#{port}#{path}"
  end

  def log_tail(lines = 60)
    return '' unless File.exist?(LOG_PATH)

    File.readlines(LOG_PATH).last(lines).join
  end

private

  def command
    [RbConfig.ruby, '-rbundler/setup', Gem.bin_path('falcon', 'falcon'), 'host', 'falcon.rb']
  end

  def environment
    { 'RAILS_ENV' => 'test', 'BUNDLE_GEMFILE' => File.expand_path('../../Gemfile', __dir__), 'FALCON_URL' => url }
  end

  def wait_until_ready
    deadline = monotonic + BOOT_TIMEOUT
    loop do
      raise "Falcon exited during boot:\n#{log_tail}" if reap
      return if ready?
      raise "Falcon did not answer within #{BOOT_TIMEOUT}s:\n#{log_tail}" if monotonic > deadline

      sleep 0.1
    end
  end

  def ready?
    Net::HTTP.get_response(URI(url('/_stats'))).is_a?(Net::HTTPOK)
  rescue SystemCallError, IOError, Net::ReadTimeout, Net::OpenTimeout
    false
  end

  def reap
    Process.waitpid(@pid, Process::WNOHANG)
  end

  def signal(name)
    Process.kill(name, -@pid)
  rescue Errno::ESRCH
    nil
  end

  def free_port
    server = TCPServer.new('127.0.0.1', 0)
    server.addr[1]
  ensure
    server&.close
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
