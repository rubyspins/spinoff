# Parity probe: CRuby and the Spinel native binary must print the same lines.
#
#   ruby probe/probe.rb build/ruby.db > build/ruby.txt
#   $SPINEL_ROOT/bin/spinel --strict-require probe/probe.rb -o build/probe
#   build/probe build/native.db | diff build/ruby.txt -
#
# bin/probe does all three.
require_relative "../lib/spinoff"
require_relative "migrations"

path = ARGV.fetch(0, "build/spinoff.db")
File.delete(path) if File.exist?(path)
DB = Spinoff.sqlite(path)
DB.run("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price INTEGER, weight REAL, status TEXT)")

def show(label, value) = puts("#{label}: #{value.inspect}")

items = DB[:items]
DB.transaction do
  [["Pen", 120, 0.02, "active"], ["Ink \"blue\"", 450, nil, "active"], ["Pad", nil, 0.3, "gone"],
   ["Book's end", 1999, 1.25, "active"], ["Café ✓", 300, 0.5, nil]].each do |name, price, weight, status|
    show "insert", items.insert(name: name, price: price, weight: weight, status: status)
  end
end

show "all", items.all
show "first by id", items.where(id: 2).first
show "missing", items.where(id: 99).first
show "count", items.count
show "active count", items.where(status: "active").count
show "IN", items.where(id: [1, 3, 5]).select(:id, :name).all
show "ranges", [items.where(price: 120..450).order(:id).select_sql, items.where(price: 120..450).count,
                items.where(price: 120...450).count, items.where(price: 300..).count, items.where(price: ..300).count,
                items.where(weight: 0.3...1.25).count, items.exclude(price: 0..300).count]
show "IS NULL", items.where(price: nil).select(:name).all
show "exclude", items.exclude(status: "gone").exclude(status: nil).order(Spinoff.desc(:price)).select(:name, :price).all
show "string where", items.where("price > ? AND weight < ?", 200, 1.0).order(:name).select(:name).all
show "limit offset", items.order(:id).limit(2, 1).select(:id).all
show "reverse_order", items.reverse_order(:status, :id).select_map(:id)
show "map", items.order(:id).map { |row| "#{row["id"]}:#{row["name"]}" }
show "offset only", items.order(:id).offset(3).select(:id).all
show "get", items.where(id: 4).get(:name)
show "empty?", [items.where(id: 1).empty?, items.where(id: 99).empty?]
show "sql", items.where(name: "Book's end", id: [1, 2]).exclude(price: nil).order(:name, Spinoff.desc(:id)).limit(3).sql
show "select_sql", items.where(status: "active").where("price > ?", 10).select_sql
show "update", items.where(status: "active").update(status: "sold", price: 5)
show "after update", items.where(status: "sold").select(:id, :price).order(:id).all
show "lit insert", items.where(id: items.insert(name: Spinoff.lit("upper(?)", "lit"), price: Spinoff.lit("? * 3", 7))).select(:name, :price).first
show "lit update", [items.where(price: nil).update(price: Spinoff.lit("coalesce(\"price\", ?) + ?", 40, 2)), items.where(price: 42).count]
DB.run("CREATE TABLE tags (item INTEGER NOT NULL, tag TEXT NOT NULL, hits INTEGER, UNIQUE (item, tag))")
tags = DB[:tags]
show "upsert new", tags.insert_conflict.insert(item: 1, tag: "red", hits: 1)
show "upsert skip", tags.insert_conflict.insert(item: 1, tag: "red", hits: 9)
bump = tags.insert_conflict(target: [:item, :tag], update: {hits: Spinoff.lit("\"tags\".\"hits\" + ?", 1)},
                            update_where: Spinoff.lit("excluded.\"hits\" > ?", 0))
bump.insert(item: 1, tag: "red", hits: 5)
bump.insert(item: 1, tag: "red", hits: 0)
tags.insert_conflict(target: [:item, :tag], update: {hits: Spinoff.excluded(:hits)}).insert(item: 2, tag: "red", hits: 4)
show "upserts", tags.order(:item).all
show "delete", items.where(id: [2, 3]).delete
show "left", items.order(:id).select(:id, :status).all
show "each", (items.select(:id).each { |row| print row["id"], " " }).table
puts
rolled = begin
  DB.transaction do
    items.insert(name: "temp", price: 1, weight: 1.0, status: "x")
    raise ArgumentError, "roll back"
  end
rescue ArgumentError => e
  e.message
end
show "rollback", [rolled, items.count]
show "literal", [Spinoff.literal(nil), Spinoff.literal(true), Spinoff.literal(1.5), Spinoff.literal("it's")]
show "quote", Spinoff.quote("we\"ird")
begin
  items.where("nope = ?", 1).all
rescue Spinoff::SQLiteError => e
  show "error", e.message
end

schema = Spinoff::Schema.new(DB)
schema.create_table(:members) do |t|
  t.primary_key :id
  t.integer :telegram_id, unique: true
  t.string :name, null: false, default: "it's"
  t.float :ratio, default: 1.5
end
schema.create_table(:visits) do |t|
  t.foreign_key :member_id, :members, null: false, on_delete: :cascade
  t.string :day, null: false
  t.foreign_key :ref_id, :members, type: :string
  t.primary_key [:member_id, :day]
  t.unique [:day, :ref_id]
  t.index [:member_id, :day]
  t.index :day, unique: true, name: "visits_by_day"
end
schema.add_column(:members, :score, :integer, null: false, default: 0)
schema.add_index(:members, :score)
schema.rename_column(:members, :ratio, :weight)
show "schema", DB[:sqlite_master].where("name LIKE ? OR name LIKE ?", "members%", "visits%").order(:name).select_map(:sql)
schema.drop_index(:members, :score)
schema.drop_table(:visits)
show "schema left", DB[:sqlite_master].where("name LIKE ? OR name LIKE ?", "members%", "visits%").select_map(:name)

MIGRATIONS = [
  Spinoff::Migration.new(1) do |s|
    s.create_table(:notes) do |t|
      t.primary_key :id
      t.string :body, null: false
    end
  end,
  Spinoff::Migration.new(3) { |s| s.add_column(:notes, :stars, :integer, null: false, default: 0) },
  Spinoff::Migration.new(2) { |s| s[:notes].insert(body: "seed") }
].freeze
show "migrated", [Spinoff::Migrator.current(DB), Spinoff::Migrator.run(DB, MIGRATIONS, target: 2), Spinoff::Migrator.run(DB, MIGRATIONS)]
show "rerun", [Spinoff::Migrator.run(DB, MIGRATIONS), DB[:notes].select(:body, :stars).all, DB[:schema_info].all]
show "ahead?", [Spinoff::Migrator.ahead?(DB, MIGRATIONS), Spinoff::Migrator.ahead?(DB, MIGRATIONS.first(1))]
begin
  Spinoff::Migrator.run(DB, MIGRATIONS.first(1))
rescue Spinoff::MigrationError => e
  show "refused", e.message
end

DB.run("CREATE TABLE owners (id INTEGER PRIMARY KEY, name TEXT)")
DB.run("CREATE TABLE tracks (id INTEGER PRIMARY KEY, owner_id INTEGER, title TEXT, public INTEGER)")
[["Aya"], ["Ben"]].each { |(name)| DB[:owners].insert(name: name) }
[[1, "Adagio", 1], [2, "Barre", 1], [2, "Mine", 0], [9, "Orphan", 1]].each do |owner, title, pub|
  DB[:tracks].insert(owner_id: owner, title: title, public: pub)
end
public_tracks = DB[:tracks].join(:owners, id: :owner_id)
                           .where(Spinoff.qualify(:tracks, :public) => 1)
                           .order(Spinoff.desc(Spinoff.qualify(:tracks, :id)))
                           .select(Spinoff.all_columns(:tracks), Spinoff.as(Spinoff.qualify(:owners, :name), :owner))
show "join sql", public_tracks.sql
show "join", public_tracks.all
show "left join", DB[:tracks].left_join(:owners, id: :owner_id).where(Spinoff.qualify(:owners, :id) => nil).select_map(:title)

DB.run("CREATE TABLE plays (user_id INTEGER, term TEXT, day TEXT, at INTEGER)")
[[1, "plie", "d1", 10], [1, "plie", "d2", 30], [1, "tendu", "d2", 20], [2, "plie", "d3", 5]].each do |u, t, d, a|
  DB[:plays].insert(user_id: u, term: t, day: d, at: a)
end
plays = DB[:plays]
show "aggregates", [plays.max(:at), plays.min(:at), plays.sum(:at), plays.where(user_id: 9).max(:at)]
show "group_and_count", plays.where(user_id: 1).group_and_count(:day).order(:day).all
show "having", plays.where(user_id: 1).group(:term).select(:term, Spinoff.as(Spinoff.function(:min, :at), :first_at))
                    .having("min(\"at\") >= ?", 15).all
show "having count", plays.group(:term).having("count(*) > ?", 1).count
# A query with the same SQL inside a row callback keeps the outer cursor in place
# (probe/nested_reads.rb covers the cases one by one).
nested = []
DB[:plays].order(:at).select(:at).each do |row|
  nested << [row["at"], DB[:plays].order(:at).select(:at).all.length]
  break if nested.length > 8
end
show "nested", nested
show "fetch_all", DB.fetch_all("SELECT term, count(*) AS n FROM plays WHERE user_id = ? GROUP BY term ORDER BY term", [1])
show "fetch_all empty", DB.fetch_all("SELECT * FROM plays WHERE user_id = ?", [99])

backup_path = "#{path}.pre-4"
File.delete(backup_path) if File.exist?(backup_path)
with_four = MIGRATIONS + [Spinoff::Migration.new(4) { |s| s.add_column(:notes, :pinned, :integer, null: false, default: 0) }]
show "backup run", [Spinoff::Migrator.run(DB, with_four, backup: backup_path), Spinoff::Migrator.current(Spinoff.sqlite(backup_path))]
show "backup unused", [Spinoff::Migrator.run(DB, with_four, backup: "#{path}.unused"), File.exist?("#{path}.unused")]
begin
  Spinoff::Migrator.run(DB, with_four + [Spinoff::Migration.new(5) { |s| s.add_column(:notes, :x, :string) }], backup: backup_path)
rescue Spinoff::MigrationError => e
  show "backup refused", e.message.sub(path, "DB")
end
File.delete(backup_path)

# What an app moved from Sequel relies on.
class ProbeHalt < Exception; end
DB.run("PRAGMA foreign_keys = ON")
DB.run("CREATE TABLE shelves (id INTEGER PRIMARY KEY, slug TEXT NOT NULL UNIQUE, at TEXT)")
DB.run("CREATE TABLE goods (id INTEGER PRIMARY KEY, shelf_id INTEGER NOT NULL REFERENCES shelves, name TEXT)")
shelves = DB[:shelves]
goods = DB[:goods]
begin
  DB.transaction do
    shelves.insert(slug: "halted")
    raise ProbeHalt, "halt"
  end
rescue ProbeHalt => e
  show "halt rolls back", [e.message, shelves.count]
end
DB.transaction(immediate: true) do
  shelves.insert(slug: "outer")
  begin
    DB.transaction do
      shelves.insert(slug: "inner")
      raise ArgumentError, "inner"
    end
  rescue ArgumentError
    nil
  end
end
show "savepoint", shelves.select_map(:slug)
show "always rolls back", [DB.transaction(rollback: true) { shelves.delete }, shelves.count]
begin
  shelves.insert(slug: "outer")
rescue Spinoff::UniqueConstraintViolation => e
  show "unique", e.message
end
begin
  goods.insert(shelf_id: 99, name: "x")
rescue Spinoff::ForeignKeyConstraintViolation => e
  show "foreign key", e.message
end
at = Time.utc(2026, 12, 10, 10, 0, 0, 500_000)
shelf = shelves.insert(slug: "timed", at: at)
show "time", [shelves.where(id: shelf).get(:at), Spinoff.time(shelves.where(id: shelf).get(:at)) == at, Spinoff.time(nil)]
show "time compares", [shelves.where(at: (at - 1)..).count, shelves.where("\"at\" > ?", at).count]
show "time short", Spinoff.timestamp(Spinoff.time("2026-01-02 03:04:05"))
goods.insert(shelf_id: shelf, name: "pen")
goods.insert(shelf_id: shelf, name: "ink")
show "subquery", shelves.where(id: goods.where(name: "pen").select(:shelf_id)).select_map(:slug)
show "first with", [shelves.first(slug: "timed")["id"] == shelf, shelves.first(slug: "none")]
show "groups", goods.order(:id).to_hash_groups(:shelf_id).map { |_, rows| rows.map { |r| r["name"] } }
show "as_hash", shelves.as_hash(:slug).keys.sort
reader = Spinoff.sqlite(path, readonly: true)
begin
  show "readonly reads", reader[:goods].count
  reader[:goods].insert(shelf_id: shelf, name: "no")
rescue Spinoff::SQLiteError => e
  show "readonly refuses", e.message
end
reader.close
begin
  Spinoff.sqlite("#{path}.absent", readonly: true)
rescue Spinoff::SQLiteError => e
  show "readonly absent", e.message.sub(path, "DB")
end

# Migrations in files of their own.
File.delete("#{path}.files") if File.exist?("#{path}.files")
files = Spinoff.sqlite("#{path}.files")
show "migration files", [Spinoff.migrations.map { |m| m.version }, Spinoff::Migrator.run(files, Spinoff.migrations), files[:pages].all]
files.close

# Conditions, orders and selections beyond plain columns.
extra = Spinoff.sqlite("#{path}.features")
extra.run("DROP TABLE IF EXISTS words; CREATE TABLE words (id INTEGER PRIMARY KEY, term TEXT, kind TEXT, rank INTEGER)")
words = extra[:words]
[["pen", "n", 3], ["pencil", "n", 1], ["run", "v", 2], ["50%", "n", nil]].each { |t, k, r| words.insert(term: t, kind: k, rank: r) }
show "or", words.where(Spinoff.or({ term: "pen" }, { kind: "v", rank: 2 })).select_map(:id)
show "or with like and dataset", words.where(Spinoff.or(Spinoff.like(:term, "run%"), { id: words.where(rank: 1).select(:id) })).order(:id).select_map(:id)
show "like escaped", words.where(Spinoff.like(:term, "%#{Spinoff.escape_like("0%")}")).select_map(:term)
show "exclude or", words.exclude(Spinoff.or(Spinoff.like(:term, "pen%"), { rank: nil })).select_map(:id)
exact = Spinoff.lit("CASE WHEN \"term\" = ? THEN 0 ELSE 1 END", "run")
show "order by expression", words.where(kind: %w[n v]).order(exact, Spinoff.lit("coalesce(\"rank\", 9)")).select_map(:term)
show "distinct", words.select(:kind).distinct.order(:kind).select_map(:kind)
show "select_rows", words.order(:id).limit(2).select_rows(:term, :rank)
show "select_hash", words.select_hash(:term, :id)
show "select_hash_groups", words.order(:id).select_hash_groups(:kind, :term)
show "presence", [words.any?, words.where(id: 9).none?, extra.table_exists?(:words), extra.table_exists?("verbs")]
extra.close

# A migration that rebuilds a table other rows refer to.
File.delete("#{path}.alter") if File.exist?("#{path}.alter")
altered = Spinoff.sqlite("#{path}.alter")
altered.run("PRAGMA foreign_keys = ON")
steps = [
  Spinoff::Migration.new(1) do |schema|
    schema.create_table(:edits) do |t|
      t.primary_key :id
      t.integer :word_id, null: false
      t.string :status, null: false, default: "open"
      t.check :edits_status, status: %w[open closed]
      t.index :word_id
    end
    schema.create_table(:events) { |t| t.foreign_key :edit_id, :edits, on_delete: :cascade }
  end,
  Spinoff::Migration.new(2) { |schema| schema.set_column_allow_null(:edits, :word_id) }
]
Spinoff::Migrator.run(altered, steps, target: 1)
altered[:edits].insert(word_id: 5)
altered[:events].insert(edit_id: 1)
show "rebuilt", [Spinoff::Migrator.run(altered, steps), altered[:edits].insert(word_id: nil), altered[:events].count]
show "rebuilt sql", altered[:sqlite_master].where(tbl_name: "edits").order(:name).select_map(:sql)
altered.close

DB.run("CREATE TABLE payloads (id INTEGER PRIMARY KEY, data BLOB)")
payloads = DB[:payloads]
payloads.insert(id: 1, data: Spinoff.blob([0, 255, 1, 0, 128].pack("C*")))
payloads.insert(id: 2, data: Spinoff.blob(""))
payloads.insert(id: 3, data: "text".b)
show "binary values", payloads.order(:id).select_map(:data).map(&:bytes)
show "SQLite storage classes", DB.single_value("SELECT group_concat(typeof(data), ',') FROM payloads", [])

DB.run("CREATE TABLE nul_notes (body TEXT)")
DB[:nul_notes].insert(body: "a\0b")
show "text with a NUL", DB[:nul_notes].where(body: "a\0b").select_map(:body).map(&:bytes)
show "two columns of one name", DB.fetch_all("SELECT 1 AS n, 2 AS n, 3 AS m")

# Reopen the same file through SQLite's read-only path. In production, several apps
# can read the same data while only the owner of the schema runs writes.
DB.close
readonly = Spinoff.sqlite(path, readonly: true)
show "read-only reopen", [readonly[:schema_info].first, readonly[:payloads].count]
begin
  readonly[:payloads].insert(id: 4, data: "read-only")
  raise "read-only insert unexpectedly succeeded"
rescue Spinoff::SQLiteError
  show "read-only insert refused", readonly[:payloads].count
ensure
  readonly.close
end
