# One writer at a time across the processes that share a database file.
#
#   WRITES = Spinoff::FileWriteLock.new("app.sqlite3")
#   db = Spinoff.sqlite("app.sqlite3", busy_timeout: 5000, write_lock: WRITES)
#
# Spinoff.sqlite(..., write_lock: :file) makes one per file for you.
#
# A Mutex keeps the threads of one process in line; flock on a lock file beside the
# database keeps the processes in line. Without it the loser of a race waits in SQLite's
# busy handler, which retries on a timer and, on CRuby, holds the global interpreter lock
# while it sleeps, so every other thread of that process stops too. flock waits in the
# kernel and wakes as soon as the holder lets go.
#
# SQLite's own locking still decides the outcome, and writers that do not share this lock
# (another app, the sqlite3 command, a Rails app on the same file) are unaffected: keep a
# busy timeout for them.
require_relative "errors"

module Spinoff
  class FileWriteLock
    SUFFIX = "-writer"
    GUARD = Mutex.new # held only while a new process swaps in its own Mutex

    attr_reader :path

    # path is the database file; the lock file is path + "-writer". Pass lock_path: to put
    # it elsewhere, for a read-only directory or a backup that must not copy it.
    def initialize(path, lock_path: nil)
      @path = path.to_s
      raise ArgumentError, "FileWriteLock needs a database path" if @path.empty?

      @lock_path = (lock_path || "#{@path}#{SUFFIX}").to_s
      @mutex = Mutex.new
      @file = nil
      @pid = nil
    end

    def lock_path = @lock_path

    def lock
      # fork copies the Mutex as it stands: a child of a process that was holding the lock
      # would block on it for ever, and nothing in the child can unlock it. A new process
      # starts from a fresh Mutex, and its own file handle below. GUARD is only ever held
      # for these few lines, so it is never the thing a writer waits on.
      mutex = @mutex
      if @pid != Process.pid
        GUARD.synchronize { mutex = @mutex = Mutex.new if @pid != Process.pid }
      end
      mutex.lock
      # Only the holder reaches here, so one slot is enough: unlock releases the Mutex this
      # thread took, even if a fork has since put a new one in @mutex.
      @held = mutex
      begin
        # An flock belongs to the open file, which fork duplicates: a child that inherited
        # the parent's handle would hold the parent's lock. Reopen whenever the pid changes.
        if @pid != Process.pid
          close_file
          @file = File.open(@lock_path, File::RDWR | File::CREAT, 0o666)
          @file.close_on_exec = true
          @pid = Process.pid
        end
        @file.flock(File::LOCK_EX)
      rescue StandardError => e
        close_file
        @pid = nil
        @held = nil
        mutex.unlock
        raise Spinoff::SQLiteError, "cannot take the write lock at #{@lock_path}: #{e.message}"
      end
      nil
    end

    def unlock
      mutex = @held # the Mutex this thread took, which a fork may since have replaced
      @held = nil
      begin
        @file&.flock(File::LOCK_UN)
      ensure
        mutex&.unlock
      end
      nil
    end

    # Closes the lock file. The next lock reopens it. Not for use while a write runs.
    def close
      @mutex.synchronize do
        close_file
        @pid = nil
      end
      nil
    end

    private

    def close_file
      @file&.close
    rescue StandardError
      nil
    ensure
      @file = nil
    end
  end
end
