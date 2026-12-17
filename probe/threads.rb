# A writer waiting on SQLite's lock in one thread while the holder allocates in another,
# run as a native binary and compared with probe/threads.expected. A thread in a
# busy wait must let the garbage collector run without it, or the holder stops at the
# collection and the waiter's timeout runs out: "database is locked".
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
