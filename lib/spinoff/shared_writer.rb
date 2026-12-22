# One writing connection for a process, whose threads share commits.
#
#   WRITER = Spinoff::SharedWriter.new("app.sqlite3") do
#     Spinoff.sqlite("app.sqlite3", journal_mode: "wal", synchronous: "normal", busy_timeout: 5000)
#   end
#
#   WRITER.transaction do |db|
#     db[:messages].insert(body: "hi")
#   end                               # returns once it is committed
#
# SQLite takes one writer at a time, and a small write spends most of its time around the
# write: taking the lock, reading pages another connection changed, and committing. Here
# threads that are already waiting write one after another in a single transaction, and one
# commit serves them all. A thread that writes alone commits at once, as before.
#
# Each block runs on the thread that called, one at a time, and transaction returns, or
# raises, only when the shared commit is done:
#
# - A block that raises undoes its own writes and no one else's.
# - If the commit fails, every transaction in it raises: none of them was saved.
# - after_commit and after_rollback blocks run on the thread that registered them.
# - A transaction inside another on the same thread is a savepoint, as in Database.
#
# Use the db the block is given: another connection does not see these writes until they
# are committed, and its own writes would wait for this one. Keep blocks short, and never
# wait in one for another thread that is itself about to write.
#
# Processes take turns through a FileWriteLock, the one write_lock: :file uses.
require_relative "errors"
require_relative "file_write_lock"

module Spinoff
  class SharedWriter
    # How many transactions one commit serves at most, so that other processes get a turn.
    LIMIT = 32

    # A thread waiting for its turn.
    class Waiter
      attr_reader :ready
      attr_accessor :turn

      def initialize
        @ready = ConditionVariable.new
        @turn = false
      end
    end

    # The transactions that share one commit. error is the message of a commit that failed.
    class Group
      attr_reader :settled
      attr_accessor :size, :done, :error

      def initialize
        @settled = ConditionVariable.new
        @size = 0
        @done = false
        @error = nil
      end
    end

    # What one process has: a child of fork starts from a new one, as nothing in it could
    # finish the parent's transaction.
    class State
      attr_reader :mutex, :waiting, :pid
      attr_accessor :busy, :owner, :group, :held, :db

      def initialize(pid)
        @pid = pid
        @mutex = Mutex.new
        @waiting = []
        @busy = false
        @owner = nil # the thread whose turn it is
        @group = nil
        @held = nil  # what FileWriteLock#take returned
        @db = nil
      end
    end

    GUARD = Mutex.new # held only while a new process swaps in its own State

    attr_reader :path

    # path is the database file. The block opens the connection, once in each process, on its
    # first write; leave write_lock: out of it.
    def initialize(path, &open)
      raise ArgumentError, "SharedWriter needs a block that opens its connection" if open.nil?

      @path = path.to_s
      @open = open
      @lock = Spinoff.file_write_lock(path)
      @state = State.new(Process.pid)
    end

    def transaction
      state = current_state
      me = Thread.current
      if state.owner == me # only this thread sets it to itself
        db = state.db
        return db.transaction { yield db }
      end

      # Thread#kill and Timeout may stop a thread while it waits and in its own block, but not
      # between: whoever holds the turn has others counting on it to pass it on or commit.
      Thread.handle_interrupt(Object => :never) do
        wait_for_turn(state)
        state.owner = me
        group = nil
        first = false
        begin
          group = state.group
          if group.nil?
            first = true
            group = start_group(state)
          end
          group.size += 1
        rescue Exception => e # rubocop:disable Lint/RescueException
          state.owner = nil
          pass_turn(state)
          raise e
        end

        db = state.db
        hooks = nil
        begin
          # The first has the transaction to itself so far, so it needs no savepoint: undoing its
          # work is undoing the transaction.
          first ? open_to_interrupts { yield db } : db.transaction { open_to_interrupts { yield db } }
        rescue Exception => e # rubocop:disable Lint/RescueException
          hooks = finish_failed(state, group, db, first)
          run(hooks[1])
          raise e
        ensure
          # Also when the block is left by return, break or throw, which keeps its writes.
          if hooks.nil?
            hooks = db.take_shared_hooks
            begin
              settle(state, group, db)
            rescue Exception => e # rubocop:disable Lint/RescueException
              run(hooks[1])
              raise e
            end
            run(hooks[0])
          end
        end
      end
    end

    # Closes the connection once the transactions under way are committed. The next one opens
    # it again. Not from within a transaction.
    def close
      state = current_state
      raise Spinoff::SQLiteError, "close called within a transaction" if state.owner == Thread.current

      Thread.handle_interrupt(Object => :never) do
        wait_for_turn(state)
        # The turn may come from a thread whose writes wait for this one to commit them.
        while (group = state.group)
          close_group(state, group, true)
          wait_for_turn(state)
        end
        begin
          state.db&.close
          state.db = nil
        ensure
          pass_turn(state)
        end
      end
      nil
    end

    private

    def open_to_interrupts
      Thread.handle_interrupt(Object => :immediate) { yield }
    end

    def run(hooks)
      open_to_interrupts { hooks.each { |hook| hook.call } }
    end

    def current_state
      state = @state
      return state if state.pid == Process.pid

      GUARD.synchronize do
        @state = State.new(Process.pid) if @state.pid != Process.pid
        @state
      end
    end

    def wait_for_turn(state)
      orphans = nil
      begin
        state.mutex.synchronize do
          if state.busy
            waiter = Waiter.new
            state.waiting << waiter
            taken = false
            begin
              open_to_interrupts { waiter.ready.wait(state.mutex) } until waiter.turn
              taken = true
            ensure
              # Killed or timed out while waiting: the turn must not go to a thread that left.
              orphans = leave(state, waiter) unless taken
            end
          end
          state.busy = true
        end
      ensure
        close_group(state, orphans, true) unless orphans.nil?
      end
    end

    # With the mutex held: takes a waiting thread out. If it had just been given the turn, that
    # goes to the next one. With no one next, returns the group whose threads counted on this one
    # to commit, for it to do so.
    def leave(state, waiter)
      unless waiter.turn
        state.waiting.delete(waiter)
        return nil
      end
      return state.group if state.waiting.empty? && !state.group.nil?

      wake_next(state)
      nil
    end

    def pass_turn(state)
      state.mutex.synchronize { wake_next(state) }
    end

    # With the mutex held: the turn goes straight to whoever has waited longest.
    def wake_next(state)
      waiter = state.waiting.shift
      if waiter.nil?
        state.busy = false
      else
        waiter.turn = true
        waiter.ready.signal
      end
    end

    # Every transaction after the first in a group is a savepoint, and SQLite keeps the old copy
    # of each page one changes. Past 64 KB it would write those copies to a temporary file.
    def connect
      db = @open.call
      db.run("PRAGMA temp_store = MEMORY")
      db
    end

    def start_group(state)
      state.db = connect if state.db.nil?
      held = @lock.take
      begin
        state.db.begin_shared
      rescue Exception => e # rubocop:disable Lint/RescueException
        @lock.give(held)
        raise e
      end
      state.held = held
      state.group = Group.new
    end

    # A block raised. Returns the hooks it had registered.
    def finish_failed(state, group, db, first)
      if first
        hooks = db.take_shared_hooks
        close_group(state, group, false)
      else
        hooks = [[], []] # its savepoint ran them
        begin
          settle(state, group, db)
        rescue Error
          nil # the others hear of it; this caller gets its own error
        end
      end
      hooks
    end

    # This turn's writes are in the transaction. Lets the next waiting thread add its own and
    # waits for the commit, or commits when no one is waiting.
    def settle(state, group, db)
      state.owner = nil
      last = true
      # If SQLite has rolled everything back, no one else may join: the commit will fail, and
      # every thread in the group hears of it.
      open = db.shared_open?
      state.mutex.synchronize do
        if open && !state.waiting.empty? && group.size < LIMIT
          last = false
          wake_next(state)
          open_to_interrupts { group.settled.wait(state.mutex) } until group.done
        end
      end
      close_group(state, group, true) if last
      raise Spinoff::SQLiteError.for(group.error) unless group.error.nil?
    end

    def close_group(state, group, commit)
      state.owner = nil
      begin
        state.db.end_shared(commit)
      rescue StandardError => e
        group.error = e.message
      ensure
        held = state.held
        state.held = nil
        state.group = nil
        begin
          @lock.give(held)
        ensure
          state.mutex.synchronize do
            group.done = true
            group.settled.broadcast
            wake_next(state)
          end
        end
      end
    end
  end
end
