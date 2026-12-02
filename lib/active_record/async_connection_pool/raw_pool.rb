# typed: true
# frozen_string_literal: true

require 'active_record/async_connection_pool/raw_entry'

module ActiveRecord
  module AsyncConnectionPool
    # A bounded pool of physical driver connections. Waiters block on a per-waiter `Thread::Queue`, which yields to
    # the fiber scheduler, so it serves reactor fibers, threads and the reaper alike.
    class RawPool
      NOTIFICATION = 'wait.active_record_async_connection_pool'

      # Handed to a waiter when a slot (not an entry) became free: the waiter builds the connection itself.
      SLOT = Object.new.freeze
      private_constant :SLOT

      #: Integer
      attr_reader :size

      #: Numeric
      attr_reader :checkout_timeout

      #: untyped
      attr_reader :handler

      # Bumped when an adapter clears its statement cache, eg. after a schema change. Statements prepared on a raw
      # connection under an older generation are deallocated before it is used again.
      #
      #: Integer
      attr_reader :statement_generation

      # The ActiveRecord pool that owns the raw pool, if any, is named in timeout errors.
      #
      #: untyped
      attr_reader :pool

      # Open connections that `maintain` keeps even when idle past `idle_timeout` or older than `max_age`.
      #
      #: Integer
      attr_reader :min_connections

      #: (handler: untyped, size: Integer, checkout_timeout: Numeric, ?pool: untyped, ?min_connections: Integer) -> void
      def initialize(handler:, size:, checkout_timeout:, pool: nil, min_connections: 0)
        @handler = handler
        @pool = pool
        @min_connections = min_connections
        @size = size
        @checkout_timeout = checkout_timeout
        @statement_generation = 0
        @mutex = Thread::Mutex.new
        @idle = [] #: Array[RawEntry]
        @busy = [] #: Array[RawEntry]
        @waiters = [] #: Array[Thread::Queue]
        # Slots in use that are in neither list: connections being built, closed or health checked.
        @reserved = 0
      end

      # Returns an idle entry, or builds one with the block while below `size`, or waits for one FIFO.
      #
      #: (?Numeric? timeout) { () -> untyped } -> RawEntry
      def checkout(timeout = checkout_timeout, &build)
        waiter = nil
        @mutex.synchronize do
          if (entry = @idle.pop)
            @busy << entry
            return entry
          elsif in_use_count < size
            @reserved += 1
          else
            waiter = Thread::Queue.new
            @waiters << waiter
          end
        end

        result = waiter ? await(waiter, timeout) : SLOT
        return result unless result.equal?(SLOT)

        build_entry(&build)
      end

      # Makes the entry idle, or hands it straight to the first waiter. Tainted and retired entries are closed instead.
      # An entry that is not checked out (checked in twice, or from another pool) is ignored, so it can never reach two
      # holders at once.
      #
      #: (RawEntry entry) -> void
      def checkin(entry)
        return remove(entry) if entry.tainted || entry.retired

        @mutex.synchronize do
          next unless @busy.include?(entry)

          entry.last_used_at = now
          if (waiter = @waiters.shift)
            waiter << entry
          else
            @busy.delete(entry)
            @idle << entry
          end
        end
      end

      # Closes the entry and frees its slot.
      #
      #: (RawEntry entry) -> void
      def remove(entry)
        tracked = @mutex.synchronize do
          next false unless @busy.delete(entry) || @idle.delete(entry)

          @reserved += 1
          true
        end
        close_and_release(entry) if tracked
      end

      # Closes idle entries past `idle_timeout`, retires those older than `max_age` (both only if the handler finds
      # them `expirable?`, longest idle first, and never below `min_connections` open unless `idle_timeout` is not
      # positive, as ActiveRecord's `flush!` passes), and closes those that fail `healthy?` after sitting unused for
      # longer than `keepalive`. Busy entries are never touched.
      #
      #: (idle_timeout: Numeric?, max_age: Numeric?, keepalive: Numeric?) -> void
      def maintain(idle_timeout:, max_age:, keepalive:)
        expired, checks = take_for_maintenance(idle_timeout, max_age, keepalive)

        expired.each { |entry| close_and_release(entry, quiet: true) }
        checks.each do |entry|
          if healthy?(entry)
            return_to_pool(entry)
          else
            close_and_release(entry, quiet: true)
          end
        end
      end

      #: () -> Integer
      def bump_statement_generation!
        @mutex.synchronize { @statement_generation += 1 }
      end

      # Drops every entry without closing it, for use after fork (the connections belong to the parent). The handler
      # detaches each from the parent's session.
      #
      #: () -> void
      def discard!
        entries = @mutex.synchronize do
          taken = @idle + @busy
          @idle.clear
          @busy.clear
          @reserved = 0
          taken
        end
        entries.each do |entry|
          @handler.discard(entry.raw)
        rescue StandardError
          nil
        end
      end

      # Closes every idle entry. Busy entries are closed by the adapters holding them.
      #
      #: () -> void
      def disconnect!
        expired = @mutex.synchronize do
          taken = @idle
          @idle = []
          @reserved += taken.size
          taken
        end
        expired.each { |entry| close_and_release(entry, quiet: true) }
      end

      # Retires every open entry, as if past `max_age`: idle ones are closed now, busy ones when checked in.
      #
      #: () -> void
      def recycle!
        @mutex.synchronize { @busy.each(&:retire!) }
        disconnect!
      end

      # `size` is the limit and `connections` the number open, as in ActiveRecord's `ConnectionPool#stat`.
      #
      #: () -> { size: Integer, connections: Integer, busy: Integer, idle: Integer, waiting: Integer, pinned: Integer }
      def stat
        @mutex.synchronize do
          {
            size:,
            connections: @busy.size + @idle.size,
            busy: @busy.size,
            idle: @idle.size,
            waiting: @waiters.size,
            pinned: @busy.count(&:pinned),
          }
        end
      end

    private

      # Removes idle entries due for closing or a health check, keeping their slots reserved. Returns both lists.
      #
      #: (Numeric? idle_timeout, Numeric? max_age, Numeric? keepalive) -> [Array[RawEntry], Array[RawEntry]]
      def take_for_maintenance(idle_timeout, max_age, keepalive)
        @mutex.synchronize do
          t = now
          expired = due_for_expiry(t, idle_timeout, max_age)
          checks = keepalive ? (@idle - expired).select { |e| t - e.last_used_at > keepalive } : []
          @idle -= expired + checks
          @reserved += expired.size + checks.size
          [expired, checks]
        end
      end

      # Longest idle first, down to `min_connections` open (none kept for a non-positive `idle_timeout`).
      #
      #: (Float at, Numeric? idle_timeout, Numeric? max_age) -> Array[RawEntry]
      def due_for_expiry(at, idle_timeout, max_age)
        due = @idle.select { |e| e.expired?(at, idle_timeout, max_age) && @handler.expirable?(e) }
        retained = idle_timeout && idle_timeout <= 0 ? 0 : min_connections
        due.sort_by(&:last_used_at).first([@idle.size + @busy.size - retained, 0].max)
      end

      #: () -> Integer
      def in_use_count = @idle.size + @busy.size + @reserved

      #: () -> Float
      def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      # Waits for an entry or a slot. If the wait times out as a hand-off lands, the hand-off is kept.
      #
      #: (Thread::Queue waiter, Numeric? timeout) -> untyped
      def await(waiter, timeout)
        started = now
        payload = { wait_time: 0.0 }
        ActiveSupport::Notifications.instrument(NOTIFICATION, payload) do
          result = pop_or_abandon(waiter, timeout)
          result = abandon(waiter) if result.nil?
          payload[:wait_time] = now - started
          next result if result

          raise ActiveRecord::ConnectionTimeoutError.new(timeout_message(timeout, payload[:wait_time]),
                                                         connection_pool: @pool)
        end
      end

      #: (Numeric? timeout, Float wait_time) -> String
      def timeout_message(timeout, wait_time)
        where = (pool = @pool) && " (database: #{pool.db_config.name}, role: #{pool.role}, shard: #{pool.shard})"
        "could not obtain a raw connection within #{timeout} seconds (waited #{wait_time.round(3)} seconds); all " \
          "#{size} raw connections are in use#{where}"
      end

      # Pops the hand-off. If interrupted (task stop, Timeout, Thread#raise), leaves the queue and returns anything
      # already handed over to the pool so it is not lost.
      #
      #: (Thread::Queue waiter, Numeric? timeout) -> untyped
      def pop_or_abandon(waiter, timeout)
        waiter.pop(timeout:)
      rescue Exception # rubocop:disable Lint/RescueException
        handed = abandon(waiter)
        if handed.equal?(SLOT)
          release_slot
        elsif handed
          checkin(handed)
        end
        raise
      end

      # Stops waiting after a timeout. Returns what was handed over in the meantime, if anything.
      #
      #: (Thread::Queue waiter) -> untyped
      def abandon(waiter)
        @mutex.synchronize do
          next if @waiters.delete(waiter)

          # Handed over while we were timing out: it is already in the queue, so take it.
          waiter.pop
        end
      end

      #: () { () -> untyped } -> RawEntry
      def build_entry
        entry = RawEntry.new(yield)
        @mutex.synchronize do
          @reserved -= 1
          @busy << entry
        end
        entry
      rescue Exception # rubocop:disable Lint/RescueException
        release_slot
        raise
      end

      # Reserved slot is no longer needed: give it to the first waiter, or free it.
      #
      #: () -> void
      def release_slot
        @mutex.synchronize do
          if (waiter = @waiters.shift)
            waiter << SLOT
          else
            @reserved -= 1
          end
        end
      end

      #: (RawEntry entry, ?quiet: bool) -> void
      def close_and_release(entry, quiet: false)
        @handler.close_entry(entry)
      rescue StandardError
        raise unless quiet
      ensure
        release_slot
      end

      # A kept-alive entry goes back to the first waiter if any arrived meanwhile, else idle.
      #
      #: (RawEntry entry) -> void
      def return_to_pool(entry)
        @mutex.synchronize do
          @reserved -= 1
          if (waiter = @waiters.shift)
            @busy << entry
            waiter << entry
          else
            @idle << entry
          end
        end
      end

      #: (RawEntry entry) -> bool
      def healthy?(entry)
        @handler.healthy?(entry.raw)
      rescue StandardError
        false
      end
    end
  end
end
