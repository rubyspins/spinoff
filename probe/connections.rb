# Connection settings, read back on every kind of connection, on CRuby and natively;
# the two outputs must match. SQLite starts each connection with foreign keys off and
# no busy timeout, so they are set on every open; journal_mode is kept in the file.
#
#   ruby probe/connections.rb build/connections.db
require_relative "../lib/spinoff"

PRAGMAS = ["foreign_keys", "busy_timeout", "synchronous", "journal_mode"].freeze

def show(label, db)
  values = PRAGMAS.map { |name| "#{name}=#{db.single_value("PRAGMA #{name}", [])}" }
  puts "#{label}: #{values.join(" ")}"
end

def app_db(path)
  Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", foreign_keys: true, busy_timeout: 2000)
end

def outcome
  "ok #{yield}"
rescue ArgumentError => e
  "ArgumentError: #{e.message}"
rescue Spinoff::SQLiteError => e
  "#{e.class.name.sub("Spinoff::", "")}: #{e.message}"
end

path = ARGV.length > 0 ? ARGV[0] : "build/connections.db"
[path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }

puts "== inventory"
plain = Spinoff.sqlite(path)
show("new file, no options", plain)
plain.close
configured = app_db(path)
show("with options", configured)
# The WAL synchronous default varies by SQLite build. Request FULL alongside
# the existing NORMAL connection and verify that each retains its own setting.
other = Spinoff.sqlite(path, synchronous: "full")
show("second connection, full", other)
raise "changed first connection" unless configured.single_value("PRAGMA synchronous", []) == 1
other.close
configured.close
reopened = app_db(path)
show("reopened with options", reopened)
reopened.close
readonly = Spinoff.sqlite(path, readonly: true, foreign_keys: true, busy_timeout: 100, synchronous: "normal")
show("read-only with options", readonly)
readonly.close
memory = Spinoff.sqlite(":memory:", foreign_keys: true)
show("in-memory", memory)
memory.close

tuned = Spinoff.sqlite("#{path}.tuned", journal_mode: "wal", cache_size: -4096, mmap_size: 1_048_576, temp_store: "memory", locking_mode: "exclusive")
puts "tuned: #{["cache_size", "temp_store", "locking_mode"].map { |name| "#{name}=#{tuned.single_value("PRAGMA #{name}", [])}" }.join(" ")}"
tuned.close
["", "-wal", "-shm"].each { |suffix| File.delete("#{path}.tuned#{suffix}") if File.exist?("#{path}.tuned#{suffix}") }

# A child opens its own connection. Every connection in the parent is closed before
# fork: SQLite's locks do not survive fork, so a child must not share or inherit one.
reader, writer = IO.pipe
pid = fork do
  reader.close
  child = app_db(path)
  writer.write(PRAGMAS.map { |name| "#{name}=#{child.single_value("PRAGMA #{name}", [])}" }.join(" "))
  writer.close
  child.close
  exit!(0)
end
writer.close
line = reader.read
reader.close
Process.wait(pid)
puts "child process, with options: #{line} (exit #{$?.exitstatus})"

puts "== invalid options (nothing is opened)"
missing = "#{path}.never"
puts outcome { Spinoff.sqlite(missing, foreign_keys: "yes"); "opened" }
puts outcome { Spinoff.sqlite(missing, busy_timeout: -1); "opened" }
puts outcome { Spinoff.sqlite(missing, journal_mode: "fast"); "opened" }
puts outcome { Spinoff.sqlite(missing, synchronous: "sometimes"); "opened" }
puts outcome { Spinoff.sqlite(missing, cache_size: "big"); "opened" }
puts outcome { Spinoff.sqlite(missing, mmap_size: -1); "opened" }
puts outcome { Spinoff.sqlite(missing, temp_store: "disk"); "opened" }
puts outcome { Spinoff.sqlite(missing, locking_mode: "shared"); "opened" }
puts outcome { Spinoff.sqlite(path, readonly: true, journal_mode: "wal"); "opened" }
puts "file created: #{File.exist?(missing)}"
puts outcome { Spinoff.sqlite(":memory:", journal_mode: "wal"); "opened" }

puts "== foreign keys"
db = app_db(path)
db.run("CREATE TABLE authors (id INTEGER PRIMARY KEY)")
db.run("CREATE TABLE books (id INTEGER PRIMARY KEY, author_id INTEGER REFERENCES authors)")
puts "enforced: #{outcome { db[:books].insert(author_id: 99); "inserted" }}"
db.close
loose = Spinoff.sqlite(path)
puts "without the option: #{outcome { loose[:books].insert(author_id: 99); "inserted" }}"
loose.run("DELETE FROM books")
loose.close

puts "== migrations keep the setting"
db = app_db(path)
good = [Spinoff::Migration.new(1) { |schema| schema.add_column(:books, :title, :text) }]
puts "migrated to #{Spinoff::Migrator.run(db, good)}; foreign_keys=#{db.single_value("PRAGMA foreign_keys", [])}"
broken = good + [Spinoff::Migration.new(2) { |schema| schema.run("CREATE TABLE books (id INTEGER)") }]
puts "failing migration: #{outcome { Spinoff::Migrator.run(db, broken) }}"
puts "after the failure: version=#{Spinoff::Migrator.current(db)} foreign_keys=#{db.single_value("PRAGMA foreign_keys", [])}"
db.close
