# write_lock: :file across processes, run on CRuby and as a native binary; the two outputs
# must match. Steps are ordered through pipes, so nothing depends on sleeps. It checks that
# writers take turns, that a waiting process really waits, that other threads of a waiting
# process keep running, and that a killed writer leaves the lock free.
#
#   ruby probe/file_write_lock.rb build/file_write_lock.db
require_relative "../lib/spinoff"

LIMIT = 5

path = ARGV[0] || "build/file_write_lock.db"
[path, "#{path}-wal", "#{path}-shm", "#{path}-writer"].each { |f| File.delete(f) if File.exist?(f) }

db = Spinoff.sqlite(path, journal_mode: "wal")
db.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, who TEXT NOT NULL)")
db.close

# One worker: opens its own connection after fork, then answers one command per line.
def worker(path, name)
  down_r, down_w = IO.pipe
  up_r, up_w = IO.pipe
  pid = fork do
    down_w.close
    up_r.close
    db = Spinoff.sqlite(path, busy_timeout: 5000, write_lock: :file)
    held = false
    while (line = down_r.gets)
      case line.chomp
      when "hold"
        db.run("BEGIN IMMEDIATE")
        db[:rows].insert(who: name)
        held = true
        up_w.write("holding\n")
      when "release"
        db.run("COMMIT")
        held = false
        up_w.write("released\n")
      when "write" # blocks until the holder commits
        db.transaction(immediate: true) { db[:rows].insert(who: name) }
        up_w.write("wrote\n")
      when "quit"
        db.run("ROLLBACK") if held
        db.close
        up_w.write("bye\n")
        break
      end
      up_w.flush
    end
    exit!(0)
  end
  down_r.close
  up_w.close
  [pid, down_w, up_r]
end

def say(pipe, text)
  pipe.write("#{text}\n")
  pipe.flush
end

def hear(pipe)
  ready = IO.select([pipe], nil, nil, LIMIT)
  return "timeout" if ready.nil?

  line = pipe.gets
  line.nil? ? "gone" : line.chomp
end

def waiting?(pipe) = IO.select([pipe], nil, nil, 0.3).nil?

a_pid, a_in, a_out = worker(path, "a")
b_pid, b_in, b_out = worker(path, "b")

say(a_in, "hold")
puts "a holds: #{hear(a_out)}"

say(b_in, "write")
puts "b waits while a holds: #{waiting?(b_out)}"

say(a_in, "release")
puts "a releases: #{hear(a_out)}"
puts "b then writes: #{hear(b_out)}"

# A killed writer must not keep the lock: SQLite rolls its transaction back, and the next
# writer gets in without waiting out the busy timeout.
c_pid, c_in, c_out = worker(path, "c")
say(c_in, "hold")
puts "c holds: #{hear(c_out)}"
Process.kill("KILL", c_pid)
Process.wait(c_pid)
say(a_in, "write")
puts "a writes after c was killed: #{hear(a_out)}"

[[a_pid, a_in, a_out], [b_pid, b_in, b_out]].each do |pid, input, output|
  say(input, "quit")
  hear(output)
  Process.wait(pid)
end

# While one thread waits for another process's lock, the rest of this process keeps running.
# The other process takes the file lock itself: "hold" above runs BEGIN IMMEDIATE through
# Database#run, which takes SQLite's lock but not this one (docs/concurrency.md).
blocker_r, blocker_w = IO.pipe
go_r, go_w = IO.pipe
blocker_pid = fork do
  blocker_r.close
  go_w.close
  held = Spinoff::FileWriteLock.new(path)
  held.lock
  blocker_w.write("holding\n")
  blocker_w.flush
  go_r.gets
  held.unlock
  blocker_w.write("released\n")
  blocker_w.flush
  exit!(0)
end
blocker_w.close
go_r.close
hear(blocker_r)

lock = Spinoff.file_write_lock(path)
ticks = 0
got = false
ticking = Thread.new do
  loop do
    ticks += 1
    sleep 0.01
  end
end
waiter = Thread.new do
  lock.lock
  got = true
  lock.unlock
end
deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LIMIT
sleep 0.01 until ticks > 5 || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
moved = ticks > 5
still_waiting = !got # sampled while the blocker still holds the lock
say(go_w, "go")
hear(blocker_r)
took = !waiter.join(LIMIT).nil?
ticking.kill
go_w.close
blocker_r.close
Process.wait(blocker_pid)

puts "other threads run while one waits: #{moved}"
puts "the waiter was blocked: #{still_waiting}"
puts "the waiter got the lock: #{took}"

# Threads of one process: the first lock must not give each its own Mutex, or they all
# reach the flock, which one file handle cannot use to keep them apart, and deadlock.
inside = 0
overlaps = 0
guard = Mutex.new
threads = 4.times.map do
  Thread.new do
    5.times do
      lock.lock
      guard.synchronize do
        overlaps += 1 if inside > 0
        inside += 1
      end
      guard.synchronize { inside -= 1 }
      lock.unlock
    end
    true
  end
end
finished = threads.map { |t| !t.join(LIMIT).nil? }
puts "threads of one process take turns: #{finished.all?}"
puts "never two at once: #{overlaps.zero?}"

# A thread taking the lock in a loop must not starve another: flock lets go of the GVL, so
# with an unfair lock the looping thread is back in before a woken waiter runs.
looping = true
rounds = 0
loop_thread = Thread.new do
  while looping
    lock.lock
    rounds += 1
    lock.unlock
  end
end
sleep 0.05 until rounds > 100
waiter = Thread.new do
  lock.lock
  lock.unlock
  true
end
fair = !waiter.join(LIMIT).nil?
looping = false
loop_thread.join(LIMIT)
puts "a looping thread does not starve a waiter: #{fair}"

db = Spinoff.sqlite(path)
puts "rows: #{db[:rows].count}" # a, b and a; c's killed transaction is gone
puts "writers: #{db[:rows].select_map(:who).sort.join(",")}"
db.close
