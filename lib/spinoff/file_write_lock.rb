# frozen_string_literal: true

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
    GUARD = Mutex.new # held only while a new process swaps in its own State

    # Whose turn it is. Tickets are handed out in order, so no thread can take the lock
    # again while another is waiting for it.
    class State
      attr_reader :mutex, :waiting
      attr_accessor :next_ticket, :serving, :held

      def initialize
        @mutex = Mutex.new
        @waiting = ConditionVariable.new
        @next_ticket = 0
        @serving = 0
        @held = false
      end
    end

    attr_reader :path

    # path is the database file; the lock file is path + "-writer". Pass lock_path: to put
    # it elsewhere, for a read-only directory or a backup that must not copy it.
    def initialize(path, lock_path: nil)
      @path = path.to_s
      raise ArgumentError, "FileWriteLock needs a database path" if @path.empty?

      @lock_path = (lock_path || "#{@path}#{SUFFIX}").to_s
      @state = State.new
      @held_key = :"spinoff_write_lock_#{object_id}"
      @file = nil
      # The creating process, so a new Mutex is made only after a real fork. nil here would
      # make every thread of the first lock see a mismatch and swap in its own Mutex.
      @pid = Process.pid
      @opened = false # whether @file belongs to @pid
    end

    attr_reader :lock_path

    # Per thread, not per lock: with several threads one would overwrite another's slot.
    # Keyed by object_id, so two locks on one thread (two database files) stay apart.
    def lock
      Thread.current[held_key] = take
      nil
    end

    # Takes the lock and returns what give needs to release it, from this thread or another.
    def take
      # fork copies the Mutex as it stands: a child of a process that was holding the lock
      # would block on it for ever, and nothing in the child can unlock it. A new process
      # starts from a fresh Mutex, and its own file handle below. GUARD is only ever held
      # for these few lines, so it is never the thing a writer waits on.
      state = @state
      if @pid != Process.pid
        GUARD.synchronize do
          if @pid != Process.pid
            state = @state = State.new
            @opened = false
            @pid = Process.pid
          end
        end
      end

      # Take a ticket and wait for it. A plain Mutex here starves a waiter: the flock below
      # lets go of the GVL, so a thread writing in a loop is back asking for the lock before
      # the woken waiter runs, and a checkpointer could wait for ever behind busy workers.
      # Turns are handed out in the order they were asked for.
      ticket = nil
      state.mutex.synchronize do
        ticket = state.next_ticket
        state.next_ticket += 1
        state.waiting.wait(state.mutex) while state.held || ticket != state.serving
        state.held = true
      end

      begin
        unless @opened
          close_file # fork duplicates the handle, and with it the parent's lock
          @file = File.open(@lock_path, File::RDWR | File::CREAT, 0o666)
          @file.close_on_exec = true
          @opened = true
        end
        @file.flock(File::LOCK_EX) # keeps the other processes out
      rescue StandardError => e
        close_file
        @opened = false
        release(state)
        raise Spinoff::SQLiteError, "cannot take the write lock at #{@lock_path}: #{e.message}"
      end
      state
    end

    # Releases what this thread took. Does nothing when this thread does not hold the lock,
    # so a stray unlock cannot free another thread's write.
    def unlock
      state = Thread.current[held_key]
      return nil if state.nil?

      Thread.current[held_key] = nil
      give(state)
    end

    # Releases what take returned.
    def give(state)
      begin
        @file&.flock(File::LOCK_UN) # still this thread's turn: no other is at the file
      ensure
        release(state)
      end
      nil
    end

    # Closes the lock file. The next lock reopens it. Not for use while a write runs.
    def close
      @state.mutex.synchronize do
        close_file
        @opened = false
      end
      nil
    end

    private

    def held_key = @held_key ||= :"spinoff_write_lock_#{object_id}"

    # This thread's turn is over: wake whoever is next.
    def release(state)
      state.mutex.synchronize do
        state.held = false
        state.serving += 1
        state.waiting.broadcast
      end
    end

    def close_file
      @file&.close
    rescue StandardError
      nil
    ensure
      @file = nil
    end
  end
end
