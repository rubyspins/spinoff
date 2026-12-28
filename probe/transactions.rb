# Every way out of Database#transaction, and the values a transaction carries, on CRuby
# and both native drivers (docs/contract.md, "Transactions"). A second connection reads
# what was persisted after each exit. test/transaction_exits_test.rb has the same cases.
#
#   ruby probe/transactions.rb build/transactions.db
require_relative "../lib/spinoff"

path = ARGV.length > 0 ? ARGV[0] : "build/transactions.db"
[path, "#{path}-journal", "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
DB = Spinoff.sqlite(path, busy_timeout: 0, foreign_keys: true)
OTHER = Spinoff.sqlite(path, busy_timeout: 0)
DB.run("CREATE TABLE t (v INTEGER)")

# A Road halt: an Exception that is not a StandardError.
class Halt < Exception # rubocop:disable Lint/InheritException
end

def show(label, value) = puts("#{label}: #{value.inspect}")

def rows
  out = []
  OTHER.each_values("SELECT v FROM t ORDER BY v", []) { |r| out << r[0] }
  out
end

def add(v) = DB.write("INSERT INTO t VALUES (?)", [v])

def reset_rows = DB.write("DELETE FROM t", [])

def outcome(label, reset: true)
  result = yield
  show label, [result, rows]
rescue Exception => e # rubocop:disable Lint/RescueException
  show label, ["#{e.class}: #{e.message}", rows]
ensure
  reset_rows if reset
end

def leave_by_return
  DB.transaction do
    add(1)
    return "returned"
  end
  "not reached"
end

outcome("normal end") do
  DB.transaction do
    add(1)
    "done"
  end
end
outcome("next") do
  DB.transaction do
    add(1)
    next "next"
  end
end
outcome("break") do
  DB.transaction do
    add(1)
    break "broke"
  end
end
outcome("return") { leave_by_return }
outcome("StandardError") do
  DB.transaction do
    add(1)
    raise ArgumentError, "no"
  end
end
outcome("halt (Exception)") do
  DB.transaction do
    add(1)
    raise Halt, "halt"
  end
end
outcome("rollback: true") do
  DB.transaction(rollback: true) do
    add(1)
    "kept"
  end
end
outcome("rollback: true, break") do
  DB.transaction(rollback: true) do
    add(1)
    break "broke"
  end
end
outcome("inner rollback, outer commit") do
  DB.transaction do
    add(1)
    begin
      DB.transaction do
        add(2)
        raise "inner"
      end
    rescue RuntimeError
      nil
    end
    add(3)
    "outer"
  end
end
outcome("inner success, outer rollback") do
  DB.transaction do
    DB.transaction { add(1) }
    raise "outer"
  end
end
outcome("nested rollback: true and break") do
  DB.transaction do
    DB.transaction(rollback: true) { add(1) }
    DB.transaction do
      add(2)
      break
    end
    add(3)
    "outer"
  end
end
outcome("immediate blocks another writer") do
  DB.transaction(immediate: true) do
    blocked = begin
      OTHER.write("INSERT INTO t VALUES (5)", [])
      "written"
    rescue Spinoff::DatabaseBusy => e
      e.message
    end
    add(1)
    blocked
  end
end

OTHER.run("BEGIN IMMEDIATE")
ran = false
begun = begin
  DB.transaction(immediate: true) { ran = true }
  "began"
rescue Spinoff::DatabaseBusy => e
  e.message
end
OTHER.run("COMMIT")
show "failed BEGIN", [begun, ran, DB.instance_variable_get(:@depth), rows]
outcome("failed BEGIN, then a transaction") do
  DB.transaction do
    add(2)
    "ok"
  end
end

# Rollback journal: a reader's shared lock makes COMMIT fail at once (busy_timeout 0).
def with_reader
  OTHER.run("BEGIN")
  OTHER.single_value("SELECT count(*) FROM t", [])
  yield
ensure
  OTHER.run("COMMIT")
end

[["failed COMMIT", lambda {
  DB.transaction do
    add(1)
    "done"
  end
}],
 ["failed COMMIT after break", lambda {
   DB.transaction do
     add(1)
     break "broke"
   end
 }],
 ["failed COMMIT after return", -> { leave_by_return }]].each do |label, run|
  with_reader { outcome(label, reset: false) { run.call } }
  show "#{label}: rows once the reader is gone", rows
  outcome("#{label}, then a transaction") do
    DB.transaction do
      add(2)
      "ok"
    end
  end
end

# Values through a transaction.
DB.run("CREATE TABLE owners (id INTEGER PRIMARY KEY)")
DB.run("CREATE TABLE items (id INTEGER PRIMARY KEY, owner INTEGER REFERENCES owners (id), note TEXT, data BLOB, at TEXT, price REAL)")
stamp = Time.utc(2026, 12, 10, 10, 0, 0, 500_000)
DB.transaction do
  DB[:owners].insert(id: 1)
  DB[:items].insert(owner: 1, note: nil, data: Spinoff.blob("\x00\xFFbin".b), at: stamp, price: 1.5)
end
show "values", DB[:items].select(:owner, :note, :at, :price).first
show "blob bytes", DB[:items].get(:data).bytes
fk = begin
  DB.transaction { DB[:items].insert(owner: 9) }
  "inserted"
rescue Spinoff::ConstraintViolation => e
  e.class.name
end
show "foreign key in a transaction", [fk, DB[:items].count]

# Binds: a missing value is NULL, never the previous call's; an extra one raises.
show "binds", [DB.single_value("SELECT ? || '/' || ?", [1, 2]), DB.single_value("SELECT coalesce(?, 'null')", [nil])]
second = []
DB.each_values("SELECT ?, ?", [3]) { |r| second.concat(r) }
show "missing bind", second
extra = begin
  DB.single_value("SELECT ?", [1, 2])
  "accepted"
rescue Spinoff::SQLiteError => e
  e.message
end
show "extra bind", extra

# Migration history: each migration runs in an immediate transaction.
migrations = [Spinoff::Migration.new(1) { |s| s.create_table(:notes) { |t| t.primary_key(:id) } },
              Spinoff::Migration.new(2) { |s| s.add_column(:notes, :body, :string) }]
show "migrated to", Spinoff::Migrator.run(DB, migrations)
show "schema_info", OTHER.single_value("SELECT version FROM schema_info", [])
show "depth after everything", DB.instance_variable_get(:@depth)
2.times do
  DB.create_table?(:drafts) do |t|
    t.primary_key(:id)
    t.integer(:note_id)
    t.index(:note_id)
  end
end
DB.user_version = DB.user_version + 3
show "user_version", [DB.user_version, OTHER.user_version]
show "without_foreign_keys", DB.without_foreign_keys { DB.transaction(immediate: true) { DB[:drafts].insert(note_id: 1) } }
show "violations", DB.foreign_key_violations
OTHER.close
DB.close
