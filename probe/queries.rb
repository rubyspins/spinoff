# Parity probe for Batch 1 query features: multi_insert/import, after_commit/after_rollback,
# paged_each, union/exists/avg/last, with/with_recursive CTEs, and window functions (over).
require_relative "../lib/spinoff"

path = ARGV.fetch(0, "build/queries.db")
File.delete(path) if File.exist?(path)
DB = Spinoff.sqlite(path)
DB.create_table(:items) do |t|
  t.primary_key :id
  t.text :name, null: false, unique: true
  t.text :kind
  t.integer :price
end

def show(label, value) = puts("#{label}: #{value.inspect}")

items = DB[:items]

# 1. multi_insert & import (empty, quotes, NULL, > bind limit, rollback on chunk error, conflict + returning)
show "empty_multi", [items.multi_insert([]), items.import(%i[name price], []), items.returning(:id).multi_insert([])]
show "multi_insert", items.multi_insert([
                                          { name: "Pen", kind: "write", price: 100 },
                                          { name: "O'Neil \"q\"", price: nil },
                                          { name: "Ink", kind: "write", price: 300 }
                                        ])
show "import_ret", items.returning(:name, :price).import(%i[name kind price], [
                                                           ["Pad", "paper", 200],
                                                           ["Card", "paper", Spinoff.lit("? * 2", 25)]
                                                         ])
show "upsert_import", items.insert_conflict(target: [:name], update: { price: Spinoff.excluded(:price) })
  .returning(:name, :price)
  .import(%i[name kind price], [["Pen", "write", 120], ["Nib", "write", 180]], slice: 1)

# Split across SQLite bind limit (> 999 variables) inside one transaction
DB.create_table(:bulk) do |t|
  t.primary_key :id
  t.text :a
  t.integer :b
  t.integer :c
end
bulk_rows = []
i = 1
while i <= 400
  bulk_rows << ["row-#{i}", i, i * 2]
  i += 1
end
show "bulk_import", [DB[:bulk].import(%i[a b c], bulk_rows), DB[:bulk].count, DB[:bulk].where(b: 400).get(:c)]

begin
  items.import(%i[name kind price], [["Tmp1", "x", 1], ["Tmp2", "x", 2], ["Pen", "dup", 3]], slice: 2)
rescue Spinoff::UniqueConstraintViolation
  show "import_atomic", items.where(name: "Tmp1").count
end

# 2. after_commit / after_rollback (savepoint-aware)
hooks = []
DB.after_commit { hooks << "outside_c" }
DB.after_rollback { hooks << "outside_r" }
DB.transaction do
  DB.after_commit { hooks << "outer_c" }
  DB.after_rollback { hooks << "outer_r" }
  begin
    DB.transaction do
      DB.after_commit { hooks << "sp_bad_c" }
      DB.after_rollback { hooks << "sp_bad_r" }
      raise ArgumentError, "sp"
    end
  rescue ArgumentError
    nil
  end
  DB.transaction do
    DB.after_commit { hooks << "sp_ok_c" }
    DB.after_rollback { hooks << "sp_ok_r" }
  end
end
show "hooks_commit", hooks

hooks2 = []
DB.transaction(rollback: true) do
  DB.after_commit { hooks2 << "outer_c" }
  DB.after_rollback { hooks2 << "outer_r" }
  DB.transaction do
    DB.after_commit { hooks2 << "sp_c" }
    DB.after_rollback { hooks2 << "sp_r" }
  end
end
show "hooks_rollback", hooks2

# 3. paged_each (single key and composite DESC/ASC)
paged = []
items.order(:id).paged_each(rows_per_fetch: 2) { |r| paged << r["name"] }
begin
  items.order(Spinoff.function(:lower, :name)).paged_each(rows_per_fetch: 2) { |r| paged << r["name"] }
rescue ArgumentError => e
  paged << e.message
end
show "paged_asc", paged

paged_comp = []
items.exclude(price: nil).order(Spinoff.desc(:price), :id).paged_each(rows_per_fetch: 2) do |r|
  paged_comp << [r["price"], r["name"]]
end
show "paged_comp", paged_comp

# page and after
page = items.order(:id).page(2, per: 2)
show "page", [page.rows.map { |r| r["name"] }, page.previous_page, page.next_page, page.total, page.last_page]
priced = items.exclude(price: nil).order(Spinoff.desc(:price), :id)
show "after", [
  items.order(:id).after(2).limit(2).map { |r| r["name"] },
  priced.after(priced.first).map { |r| r["name"] },
  Spinoff.from(:items).order(:id).after(Spinoff::ARG).limit(1).query.all(DB, 1).map { |r| r["name"] }
]
page_refusals = []
begin
  items.order(:id).page(0)
rescue ArgumentError => e
  page_refusals << e.message
end
begin
  priced.after(3)
rescue ArgumentError => e
  page_refusals << e.message
end
show "page_refusals", page_refusals

# 4. avg, last, exists, union
show "avg", items.avg(:price)
show "last", [items.order(:id).last["name"], items.order(:id).last(2).map { |r| r["name"] }]

DB.create_table(:tags) do |t|
  t.primary_key :id
  t.integer :item_id
  t.text :label
end
DB[:tags].import(%i[item_id label], [[1, "hot"], [4, "new"]])
has_hot = DB[:tags].where("\"tags\".\"item_id\" = \"items\".\"id\"").where(label: "hot")
show "exists", [items.where(has_hot.exists).select_map(:name), items.exclude(has_hot.exists).count]

u1 = items.where(kind: "write").select(:name, :price)
u2 = items.where(price: 120..200).select(:name, :price)
show "union", u1.union(u2).order(:name).select_map(:name)
show "union_all", u1.union(u2, all: true).order(:name).select_map(:name)

# 5. with CTE, with_recursive, and window functions (over)
hi = items.where("price >= ?", 150).select(:name, :kind, :price)
show "cte", DB[:hi].with(:hi, hi).where(kind: "write").order(:price).select_map(:name)

DB.create_table(:nodes) do |t|
  t.primary_key :id
  t.integer :parent_id
  t.text :name, null: false
end
DB[:nodes].import(%i[id parent_id name], [
                    [1, nil, "root"], [2, 1, "a"], [3, 1, "b"], [4, 2, "a1"], [5, nil, "other"]
                  ])
base = DB[:nodes].where(id: 1).select(:id, :name)
step = DB[:nodes].join(:tree, id: :parent_id).select(Spinoff.qualify(:nodes, :id), Spinoff.qualify(:nodes, :name))
show "cte_recursive", DB[:tree].with_recursive(:tree, base, step, args: %i[id name]).order(:id).select_map(:name)

rn = Spinoff.function(:row_number).over(partition: :kind, order: [Spinoff.desc(:price), :id]).as(:rn)
running = Spinoff.over(Spinoff.function(:sum, :price), partition: :kind, order: :id, frame: :rows).as(:running)
show "window_over", items.exclude(kind: nil).select(:name, :kind, :price, rn, running).order(:kind, :rn).all

stock = Spinoff[:price]
pen = items.where(name: "Pen")
pen.update(price: Spinoff.case({ (stock >= 100) & { kind: "write" } => Spinoff.function(:max, stock - 500, 0) }, 1))
show "expression_case", pen.get(:price)
pen.update(price: Spinoff.case({ (stock > 0) | { kind: nil } => "text" }, nil), kind: Spinoff.function(:coalesce, :price, 7))
show "expression_null", pen.select_rows(:price, :kind)
show "expression_where", items.where(((stock + :id) * 2 > 300) | Spinoff.like(:name, "Pe%")).order(:id).select_map(:name)
show "expression_upsert", items.insert_conflict(target: [:name], update: { price: Spinoff[Spinoff.qualify(:items, :id)] + Spinoff.excluded(:price) })
  .returning(:price).insert(name: "Pen", price: 5)

# A connection the compiler can't type (apps keep one per thread in a Hash), with bind arrays
# of one type each. bin/probe --rbs checks that the signatures still let these calls through.
held = { 1 => DB }
held[2] = "not a connection" if ARGV.size > 5
db = held[1]
show "untyped_receiver", [
  db.write("INSERT INTO items (name) VALUES (?)", ["Held"]),
  db.single_value("SELECT id FROM items WHERE name = ?", ["Held"]).is_a?(Integer),
  db.fetch_values("SELECT name FROM items WHERE name = ?", ["Held"]),
  db.fetch_all("SELECT count(*) AS n FROM items WHERE length(name) > ?", [100])
]

mine = items.where(name: "Pen").order(:id)
show "exists_sql", [mine.exists_sql, mine.exists_binds, mine.any?, items.where(name: "none").empty?]
show "exists_wrapped", [items.limit(0).any?, items.group(:kind).any?, items.where(name: "none").select(Spinoff.function(:max, :id)).any?]

# A query built once, with no connection, then run with values.
NAMED = Spinoff.from(:items).where(name: Spinoff::ARG).order(:id).query
DEARER = Spinoff.from(:items).where("price > ?", 0).where("price > ? AND length(name) > ?", Spinoff::ARG, Spinoff::ARG)
  .select(:name).order(Spinoff.lit("abs(price - ?), id", Spinoff::ARG)).query
show "query_sql", [NAMED.sql, DEARER.sql]
show "query_rows", [NAMED.all(DB, "Pen"), NAMED.first(DB, "Ink"), NAMED.first(DB, "none"), NAMED.count(DB, "Pen")]
show "query_values", [NAMED.get(DB, "Pen"), NAMED.any?(DB, "Pen"), NAMED.empty?(DB, "none"), NAMED.select_map(DB, "Ink")]
show "query_mixed", [DEARER.select_map(DB, 100, 2, 200), DEARER.select_rows(DB, 1, 3, 0).size, DEARER.any?(DB, 1, 2, 0)]
NAMED.each(DB, "Pen") { |row| show "query_each", row["name"] }
begin
  NAMED.all(DB)
rescue ArgumentError => e
  show "query_arity", e.message
end
begin
  Spinoff.from(:items).all
rescue ArgumentError => e
  show "query_detached", e.message
end

# Answers as JSON the database writes.
PRICED = Spinoff.from(:items).select(:id, :name, :price).order(:id).limit(2).json_query("items")
ITEM = Spinoff.from(:items).where(name: Spinoff::ARG).select(:name, Spinoff.function(:length, :name).as("it's")).json_query("item")
show "json_query", [PRICED.all(DB), PRICED.first(DB), ITEM.first(DB, "O'Neil \"q\""), ITEM.first(DB, "none"), ITEM.all(DB, "none")]
begin
  Spinoff.from(:items).select(Spinoff.function(:count)).json_query("n")
rescue ArgumentError => e
  show "json_query_refused", e.message
end

# Joins: aliases, columns by table, and a constant in ON.
DB.create_table(:owners) do |t|
  t.primary_key :id
  t.text :name
  t.integer :item_id
  t.text :kind
end
DB[:owners].insert(name: "Aya", item_id: 1, kind: "Item")
joined = items.join(:owners, { item_id: :id, kind: Spinoff.lit("'Item'") }, table_alias: :owner)
  .where(owner: { name: "Aya" }, items: { id: 1 })
  .select(:price, items: %i[id name], owner: { name: :owner_name })
  .order(owner: :id)
show "join_sql", joined.sql
show "join_rows", [joined.all, joined.any?, joined.select_map(owner: :name), joined.get(items: :price)]
left = items.left_join(:owners, item_id: :id).left_join(:bulk, id: { items: :id }).where(items: { name: %w[Pen Ink] })
show "join_left", left.select({ items: :name }, { owners: :name, bulk: :a }).order(items: :id).select_rows({ items: :name }, { owners: :name })
show "join_column",
  items.join(:owners, item_id: :id).where(owners: { item_id: Spinoff.qualify(:items, :id) },
    items: { id: Spinoff[Spinoff.qualify(:owners, :id)] + 0 }).select_map(owners: :name)
owned = Spinoff.from(:owners).where(item_id: Spinoff.qualify(:items, :id)).select(Spinoff.function(:count)).as(:owned)
show "subquery_value", [owned.sql, items.select(:name, owned).order(:id).limit(2).all]
show "join_all", items.join(:owners, item_id: :id).select(owners: :*).all
aya = Spinoff.from(:owners).where(item_id: Spinoff.qualify(:items, :id), name: "Aya").select(Spinoff.function(:count)).as(:aya)
size = Spinoff.case({ (Spinoff[:price] > 150) => "big" }, "small").as(:size)
valued = items.where(id: [1, 3]).order(:id)
show "values_in_select", [valued.select(:name, aya, size).all, valued.select_map(size), valued.get(size), valued.select(:name, aya).any?]
show "values_in_join",
  items.join(:owners, { item_id: :id, id: 1 }, table_alias: :first).where(items: { id: 1 }).select_rows({ items: :name }, { first: :name })
VALUED = Spinoff.from(:items).join(:owners, item_id: :id, id: Spinoff::ARG).where(items: { id: Spinoff::ARG })
  .select({ items: :name }, Spinoff.lit("? || ?", Spinoff::ARG, "!").as(:mark)).query
show "values_in_query", [VALUED.all(DB, "a", 1, 1), VALUED.any?(DB, "a", 1, 1), VALUED.any?(DB, "a", 2, 1), VALUED.count(DB, "a", 1, 1)]
OWNED = Spinoff.from(:items).join(:owners, { item_id: :id }, table_alias: :owner).where(owner: { name: Spinoff::ARG })
  .select(items: :*).query
show "join_query", [OWNED.first(DB, "Aya"), OWNED.any?(DB, "Aya"), OWNED.any?(DB, "Bo")]

BY_NAMES = Spinoff.from(:items).where(name: Spinoff::LIST, kind: Spinoff::ARG).order(:id).select(:name).query
show "list", [BY_NAMES.sql, BY_NAMES.select_map(DB, ["Pen", "Ink", "a\"\\\n山"], "write"), BY_NAMES.any?(DB, [], "write")]
IDS = Spinoff.from(:items).where(id: Spinoff::LIST).query
show "list_ids", [IDS.count(DB, [1, 2, nil, 2.5]), IDS.count(DB, (1..2000).to_a) == items.count]
begin
  IDS.all(DB, 1)
rescue ArgumentError => e
  show "list_refused", e.message
end
show "cast", items.order(:id).limit(2).select_map(Spinoff.cast(:price, :text))
show "cast_value", [Spinoff.cast(1, :integer).sql, items.where(Spinoff.cast("7", :integer) > 6).any?]

DB.create_table(:hits) do |t|
  t.string :name, primary_key: true
  t.integer :n
  t.integer :top
end
add = DB[:hits].insert_conflict(target: [:name], update: { n: Spinoff[:n] + Spinoff.excluded(:n), top: Spinoff.function(:max, Spinoff[:n], 3) })
2.times { add.insert(name: "a", n: 2) }
DB[:hits].insert(name: "b", n: 9)
GROUPS = Spinoff.from(:hits).group(:top).having(Spinoff.function(:count).filter(name: Spinoff::LIST) => Spinoff::ARG).select(:top).query
show "portable", [DB[:hits].order(:name).select_rows(:n, :top), GROUPS.sql, GROUPS.select_map(DB, %w[a x], 1), DB.database_type]

# Direction-hash order, where.not, pluck/pick, reorder, to_a, and open ARG ranges.
show "ar_dataset", [
  items.where.not(kind: "paper").order(price: :desc, id: :asc).pluck(:name),
  items.order(id: :asc).reorder(id: :desc).pick(:name),
  items.where(price: 100..).order(items: { id: :asc }).to_a.map { |r| r["name"] }
]
AT_LEAST = Spinoff.from(:items).where(price: Spinoff::ARG..).select(:name).order(id: :asc).query
show "arg_range", [AT_LEAST.sql, AT_LEAST.select_map(DB, 180)]

DB.close
