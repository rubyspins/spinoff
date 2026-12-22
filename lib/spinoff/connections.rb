# frozen_string_literal: true

# The connections of an app with threads: one for each, and the right one to write on.
# Opt-in: require "spinoff/connections".
#
#   STORE = Spinoff::Connections.new("app.sqlite3") do |path, write_lock|
#     Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 5000, write_lock: write_lock)
#   end
#   STORE = Spinoff::Connections.new("postgres://...") { |url| Spinoff.postgres(url) }
#
#   STORE.db[:users].where(id: 1).first       # this thread's connection
#   STORE.write do                            # a transaction; db is its connection meanwhile
#     STORE.db[:messages].insert(body: "hi")
#   end
#
# With SQLite a process writes on one connection of its own (SharedWriter), so threads that are
# waiting to write share a commit, and processes take turns. With PostgreSQL a thread writes on
# its own connection, and write("name") makes the writers that give the same name take turns.
#
# Connections open on first use, in each process, so make it before forking. Those of threads
# that have ended are closed when another thread opens one.
require_relative "../spinoff"

module Spinoff
  class Connections
    class Slot
      attr_reader :thread
      attr_accessor :db

      def initialize(thread, db)
        @thread = thread
        @db = db
      end
    end

    attr_reader :path

    # The block opens a connection. It gets the path, and what to pass as write_lock: to
    # Spinoff.sqlite: :file, or nil for the connection that is written on.
    def initialize(path, &open)
      raise ArgumentError, "Connections needs a block that opens one" if open.nil?

      @path = path.to_s
      @open = open
      @lock = Mutex.new
      @pid = Process.pid
      @slots = {} # Thread#object_id => Slot
      @writer = postgres? ? nil : SharedWriter.new(@path) { open.call(@path, nil) }
    end

    def postgres? = @path.start_with?("postgres://", "postgresql://")

    # This thread's connection, or within write the one being written on.
    def db = slot.db

    # Runs the block in a transaction and returns its value once that is committed. A write
    # inside another joins it as a savepoint.
    def write(name = "write")
      writer = @writer
      if writer.nil?
        connection = db
        return connection.transaction do
          connection.advisory_lock(name)
          yield
        end
      end

      mine = slot
      writer.transaction do |writing|
        own = mine.db
        mine.db = writing
        begin
          yield
        ensure
          mine.db = own
        end
      end
    end

    # Closes this thread's connection and the one for writing. Each opens again when used. Not
    # from within write.
    def close
      id = Thread.current.object_id
      gone = @lock.synchronize { @slots.delete(id) }
      gone&.db&.close
      @writer&.close
      nil
    end

    private

    def slot
      thread = Thread.current
      id = thread.object_id
      ended = []
      found = @lock.synchronize do
        if @pid != Process.pid # the parent's connections are not this process's to use or close
          @inherited = @slots
          @slots = {}
          @pid = Process.pid
        end
        kept = @slots[id]
        if kept.nil? || !kept.thread.equal?(thread)
          ended = @slots.values.reject { |other| other.thread.alive? }
          @slots.delete_if { |_, other| !other.thread.alive? }
          kept = nil
        end
        kept
      end
      return found unless found.nil?

      ended.each { |other| other.db.close }
      opened = Slot.new(thread, @open.call(@path, :file))
      @lock.synchronize { @slots[id] = opened }
      opened
    end
  end
end
