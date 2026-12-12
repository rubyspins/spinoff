# A statement whose step raised is reset, so it holds no transaction open afterwards.
# Before 0.8.3 Database#write and #single_value reset only after a successful step. On
# the native driver a write refused with "database is locked" then kept its statement
# active: once a later BEGIN IMMEDIATE was refused too, the connection stayed locked out
# of writing after the other writer had committed. The sqlite3 gem resets by itself.
#
#   ruby probe/busy_reset.rb build/busy_reset.db
require_relative "../lib/spinoff"

path = ARGV.length > 0 ? ARGV[0] : "build/busy_reset.db"
[path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
holder = Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 1000)
holder.run("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)")
db = Spinoff.sqlite(path, busy_timeout: 0)

def attempt(label)
  result = yield
  puts "#{label}: #{result.inspect}"
rescue Spinoff::DatabaseBusy
  puts "#{label}: busy"
end

holder.run("BEGIN IMMEDIATE")
holder.write("INSERT INTO notes (body) VALUES (?)", ["held"])
attempt("write while locked") { db.write("INSERT INTO notes (body) VALUES (?)", ["refused"]) }
attempt("read while locked") { db.single_value("SELECT count(*) FROM notes", []) }
attempt("transaction while locked") { db.transaction(immediate: true) { db.write("DELETE FROM notes", []) } }
holder.run("COMMIT")
attempt("write after commit") { db.write("UPDATE notes SET body = ? WHERE body = ?", ["after", "held"]) }
attempt("transaction after commit") { db.transaction(immediate: true) { db.single_value("SELECT count(*) FROM notes", []) } }
attempt("rows") { db.single_value("SELECT group_concat(body) FROM notes", []) }
db.close
holder.close
