# A query run from a row callback with the same SQL text as the query around it gets a
# temporary statement, so the outer cursor keeps its place. Before 0.8.4 the nested query
# reset the shared cached statement: the outer ids came out 1, 1, 2, and a lookup repeated
# on every row never finished. Every loop here is bounded, so the bug shows as wrong lines.
#
#   ruby probe/nested_reads.rb build/nested_reads.db
require_relative "../lib/spinoff"

path = ARGV.length > 0 ? ARGV[0] : "build/nested_reads.db"
[path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
db = Spinoff.sqlite(path, journal_mode: "wal")
db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
db.write("INSERT INTO items (name) VALUES (?), (?)", ["Pen", "Pad"])
ids_sql = "SELECT id FROM items ORDER BY id"
name_sql = "SELECT name FROM items WHERE id = ?"

def show(label, value) = puts("#{label}: #{value.inspect}")

def ids(db, sql)
  out = []
  db.each_row(sql, []) { |row| out << row["id"] }
  out
end

outer = []
inner = []
db.each_row(ids_sql, []) do |row|
  outer << row["id"]
  inner << ids(db, ids_sql)
  break if outer.length > 4
end
show "outer", outer
show "inner", inner

seen = []
db.each_row(ids_sql, []) do |a|
  db.each_row(ids_sql, []) do |b|
    db.each_values(ids_sql, []) { |c| seen << "#{a["id"]}#{b["id"]}#{c[0]}" }
    break if seen.length > 20
  end
  break if seen.length > 20
end
show "two levels", seen

names = []
db.each_row(name_sql, [1]) do |o|
  db.each_row(name_sql, [2]) { |i| names << "#{o["name"]}/#{i["name"]}" }
  names << db.single_value(name_sql, [1]).to_s
end
show "binds", names

outer = []
db.each_row(ids_sql, []) do |row|
  outer << row["id"]
  db.each_row(ids_sql, []) { |_r| break }
  break if outer.length > 4
end
show "inner break", [outer, ids(db, ids_sql)]

outer = []
raised = 0
db.each_row(ids_sql, []) do |row|
  outer << row["id"]
  begin
    db.each_row(ids_sql, []) { |_r| raise ArgumentError, "inner" }
  rescue ArgumentError
    raised += 1
  end
  break if outer.length > 4
end
show "inner raise", [outer, raised, ids(db, ids_sql)]

items = db[:items]
counts = []
changed = []
items.order(:id).each do |row|
  counts << items.count
  counts << items.order(:id).first["id"]
  changed << items.where(id: row["id"]).update(name: "#{row["name"]}!")
  break if changed.length > 4
end
show "datasets", [counts, changed, items.order(:id).select_map(:name)]

def error_of
  yield
  "none"
rescue Spinoff::SQLiteError => e
  e.message
end

show "extra bind", [error_of { db.single_value("SELECT ?", [1, 2]) }, db.single_value("SELECT ?", [7])]
outer = []
refused = []
db.each_row(ids_sql, []) do |row|
  outer << row["id"]
  refused << error_of { db.close }
  break if outer.length > 4
end
show "close inside a query", [outer, refused, ids(db, ids_sql)]

mutable_sql = ids_sql.dup
db.each_row(mutable_sql, []) do |_row|
  mutable_sql << " "
  break
end
show "after caller changed the SQL", ids(db, ids_sql)

other = Spinoff.sqlite(path, busy_timeout: 0)
show "other write", other.write("INSERT INTO items (name) VALUES (?)", ["Ink"])
other.close
busy = -1
db.each_values("PRAGMA wal_checkpoint(TRUNCATE)", []) { |row| busy = row[0] }
show "checkpoint busy", busy
show "after", ids(db, ids_sql)
db.close
show "closed", true
