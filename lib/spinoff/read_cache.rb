# frozen_string_literal: true

# What was read from a database, kept in the process until anyone commits.
# Opt-in: require "spinoff/read_cache".
#
#   READS = Spinoff::ReadCache.new { Spinoff.sqlite("app.sqlite3", readonly: true) }  # or Spinoff.postgres(url)
#
#   READS.fetch("room:1") { DB[:rooms].where(id: 1).first }   # reads once per commit
#   READS.pinned do                                           # one version check for the whole page
#     READS.fetch("room:1") { ... }
#     READS.fetch("members:1") { ... }
#   end
#
# The block opens a connection of the cache's own, as DataVersion's does. A value is handed to
# every caller, so don't change one. Within a transaction read the database instead: what it has
# written may still be rolled back, and a rollback empties nothing.
require_relative "data_version"

module Spinoff
  class ReadCache
    MISS = Object.new.freeze

    # entries: how many values to keep. The oldest makes room for a new one.
    def initialize(entries: 512, &connect)
      raise ArgumentError, "ReadCache needs a block that opens a connection" if connect.nil?
      raise ArgumentError, "entries: must be a positive Integer" unless entries.is_a?(Integer) && entries.positive?

      @limit = entries
      @source = DataVersion.new(&connect)
      @lock = Mutex.new
      @pid = Process.pid
      @seen = -1
      @entries = {}
      @pins = {} # Thread#object_id => version
    end

    # The database's version, an Integer that changes when another connection commits.
    def version = @source.version

    # Checks the version once for every fetch of this thread within the block, which gets it.
    def pinned
      current = version
      id = Thread.current.object_id
      previous = @lock.synchronize do
        settle(current)
        was = @pins[id]
        @pins[id] = current
        was
      end
      begin
        yield current
      ensure
        @lock.synchronize { previous.nil? ? @pins.delete(id) : @pins[id] = previous }
      end
    end

    # The value kept under key, or the block's. That is kept too, unless someone committed while
    # the block ran.
    def fetch(key)
      before = @lock.synchronize { @pid == Process.pid ? @pins[Thread.current.object_id] : nil }
      before = version if before.nil?
      found = @lock.synchronize do
        settle(before)
        @entries.fetch(key, MISS)
      end
      return found unless found.equal?(MISS)

      value = yield
      after = version
      return value if after != before

      @lock.synchronize do
        settle(after)
        @entries.shift while @entries.length >= @limit && !@entries.key?(key)
        @entries[key] = value
      end
      value
    end

    private

    # Versions are only comparable within a process, so a forked one starts empty.
    def settle(current)
      if @pid != Process.pid
        @pid = Process.pid
        @pins = {}
        @seen = -1
      end
      return if @seen == current

      @entries = {}
      @seen = current
    end
  end
end
