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
      @held_key = :"spinoff_write_lock_#{object_id}"
      @file = nil
      # The creating process, so a new Mutex is made only after a real fork. nil here would
      # make every thread of the first lock see a mismatch and swap in its own Mutex.
      @pid = Process.pid
      @opened = false # whether @file belongs to @pid
    end

    def lock_path = @lock_path

    def lock
      # fork copies the Mutex as it stands: a child of a process that was holding the lock
      # would block on it for ever, and nothing in the child can unlock it. A new process
      # starts from a fresh Mutex, and its own file handle below. GUARD is only ever held
      # for these few lines, so it is never the thing a writer waits on.
      mutex = @mutex
      if @pid != Process.pid
        GUARD.synchronize do
          if @pid != Process.pid
            mutex = @mutex = Mutex.new
            @opened = false
            @pid = Process.pid
          end
        end
      end
      # The Mutex keeps this process's threads apart, so only its holder touches the file
      # below: an flock belongs to the open file, and threads sharing one handle do not
      # exclude each other. The flock then keeps the processes apart.
      mutex.lock
      begin
        unless @opened
          close_file # fork duplicates the handle, and with it the parent's lock
          @file = File.open(@lock_path, File::RDWR | File::CREAT, 0o666)
          @file.close_on_exec = true
          @opened = true
        end
        @file.flock(File::LOCK_EX)
      rescue StandardError => e
        close_file
        @opened = false
        mutex.unlock
        raise Spinoff::SQLiteError, "cannot take the write lock at #{@lock_path}: #{e.message}"
      end
      # Per thread, not per lock: with several threads one would overwrite another's slot.
      # Keyed by object_id, so two locks on one thread (two database files) stay apart.
      Thread.current[held_key] = mutex
      nil
    end

    # Releases what this thread took. Does nothing when this thread does not hold the lock,
    # so a stray unlock cannot free another thread's write.
    def unlock
      mutex = Thread.current[held_key]
      return nil if mutex.nil?

      Thread.current[held_key] = nil
      begin
        @file&.flock(File::LOCK_UN) # still under the Mutex: no other thread is at the file
      ensure
        mutex.unlock
      end
      nil
    end

    # Closes the lock file. The next lock reopens it. Not for use while a write runs.
    def close
      @mutex.synchronize do
        close_file
        @opened = false
      end
      nil
    end

    private

    def held_key = @held_key ||= :"spinoff_write_lock_#{object_id}"

    def close_file
      @file&.close
    rescue StandardError
      nil
    ensure
      @file = nil
    end
  end
end
