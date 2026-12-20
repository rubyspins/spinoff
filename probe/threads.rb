# A writer waiting on SQLite's lock in one thread while the holder allocates in another,
# run as a native binary and compared with probe/threads.expected. A thread in a
# busy wait must let the garbage collector run without it, or the holder stops at the
# collection and the waiter's timeout runs out: "database is locked". Then writers that
# share a write_lock, with no busy timeout: they take turns in Ruby, so none of them meets
# SQLite's lock.
#
#   spinel probe/threads.rb -o build/threads && build/threads build/threads.db
require_relative "../lib/spinoff"

path = ARGV.fetch(0)
setup = Spinoff.sqlite(path, journal_mode: "wal")
setup.run("CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
setup.run("DELETE FROM notes")
setup.close

holding = Queue.new
holder = Thread.new do
  db = Spinoff.sqlite(path, busy_timeout: 3000)
  db.transaction(immediate: true) do
    db[:notes].insert(body: "first")
    holding << true
    sleep 0.3 # the waiter is in its busy wait by now
    kept = []
    200_000.times { |i| kept << "note #{i}" } # enough to start a collection
    kept.size
  end
  db.close
  "holder committed"
end

holding.pop
waiter = Thread.new do
  db = Spinoff.sqlite(path, busy_timeout: 3000)
  begin
    db.transaction(immediate: true) { db[:notes].insert(body: "second") }
    "waiter committed"
  rescue Spinoff::DatabaseBusy
    "waiter: database is locked"
  ensure
    db.close
  end
end

puts holder.value
puts waiter.value
check = Spinoff.sqlite(path)
puts check.fetch_all("SELECT body FROM notes ORDER BY id", []).map { |row| row["body"] }.join(", ")
check.close

lock = Mutex.new
opened = Queue.new
go = Queue.new
done = Queue.new
closing = Queue.new
writers = Array.new(4) do |t|
  Thread.new do
    # Opening a WAL file while another connection commits, or closing one (it tries a
    # checkpoint), can refuse a writer before the lock is ever reached. So the timeout is 0
    # only between every writer being open and every writer being done.
    begin
      db = Spinoff.sqlite(path, busy_timeout: 3000, write_lock: lock)
    ensure
      opened << t
    end
    go.pop
    db.run("PRAGMA busy_timeout = 0")
    25.times do |n|
      db.transaction(immediate: true) do
        db[:notes].insert(body: "#{t}-#{n}")
        sleep 0.001 # lets another thread try to begin
        db.transaction { db[:notes].insert(body: "#{t}-#{n} again") } # a savepoint
      end
    end
    "writer #{t} committed"
  ensure
    done << t
    closing.pop
    db&.close
  end
end
4.times { opened.pop }
4.times { go << true }
4.times { done.pop }
4.times { closing << true }
writers.each { |writer| puts writer.value }
check = Spinoff.sqlite(path)
puts "#{check.single_value("SELECT count(*) FROM notes", [])} notes"
check.close
