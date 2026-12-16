# frozen_string_literal: true

# Parity probe for Dataset#returning on insert, upsert, update and delete.
# CRuby, native FFI and native bundled SQLite must print identical bytes.
require_relative "../lib/spinoff"

path = ARGV.fetch(0, "build/returning.db")
File.delete(path) if File.exist?(path)
DB = Spinoff.sqlite(path)
DB.run(
  "CREATE TABLE items (" \
  "id INTEGER PRIMARY KEY AUTOINCREMENT, " \
  "name TEXT NOT NULL UNIQUE, " \
  "price INTEGER, " \
  "weight REAL, " \
  "status TEXT NOT NULL DEFAULT 'draft', " \
  "raw BLOB)"
)

def show(label, value) = puts("#{label}: #{value.inspect}")

items = DB[:items]

# Basic insert returning * and selected columns, while plain insert still returns rowid.
show "insert_all", items.returning.insert(name: "Pen", price: 120, weight: 0.5)
show "insert_cols", items.returning(:id, :name).insert(name: "Ink", price: 300)
plain_id = items.insert(name: "Pad", price: nil)
show "plain_insert", plain_id

# Alias, function, qualified column, and replacing an earlier returning clause.
show "alias_fn", items.returning(:id)
                      .returning(Spinoff.as(:id, :item_id), Spinoff.as(Spinoff.function(:upper, :name), :uname))
                      .insert(name: "Nib", price: 50)
show "qualified", items.returning(Spinoff.qualify(:items, :id)).insert(name: "Cap", price: 75)

# Validation errors.
begin
  items.returning(nil)
rescue ArgumentError => e
  show "nil_err", e.message
end
begin
  items.returning(Spinoff.lit("1"))
rescue ArgumentError => e
  show "lit_err", e.message
end

# Upsert returning fixes the wrong last_insert_rowid after updating an earlier row.
upsert = items.insert_conflict(
  target: [:name],
  update: { price: Spinoff.excluded(:price), status: "updated" },
  update_where: Spinoff.lit("excluded.\"price\" > coalesce(\"items\".\"price\", ?)", 0)
)
show "upsert_update", upsert.returning(:id, :price, :status).insert(name: "Pen", price: 500)
show "upsert_guard_skip", upsert.returning(:id, :price).insert(name: "Ink", price: 1)
show "conflict_nothing_skip", items.insert_conflict.returning(:id, :name).insert(name: "Pen", price: 1)
show "conflict_nothing_new", items.insert_conflict.returning(:id, :name).insert(name: "Lead", price: 40)

# Update returning multiple rows, literal expression binds, zero matches, and plain update count.
updated = items.where(name: ["Pen", "Pad"]).returning(:id, :price, :status)
               .update(price: Spinoff.lit("coalesce(\"price\", ?) + ?", 0, 10), status: "sold")
show "update_ret", updated.sort_by { |r| r["id"] }
show "update_empty", items.where(name: "Missing").returning(:id).update(price: 1)
show "plain_update", items.where(name: "Cap").update(status: "kept")

# Delete returning multiple rows, empty list, zero matches, and plain delete count.
deleted = items.where(name: ["Nib", "Lead"]).returning(:id, :name).delete
show "delete_ret", deleted.sort_by { |r| r["id"] }
show "delete_empty_in", items.where(id: []).returning(:id).delete
show "update_empty_in", items.where(id: []).returning(:id).update(price: 999)
show "delete_miss", items.where(name: "Missing").returning.delete
show "plain_delete", items.where(name: "Cap").delete

# Streaming block mode: returns nil, supports nested reads and early break.
stream_in = []
in_res = items.returning(:id, :name).insert(name: "Quill", price: 80) { |r| stream_in << r }
show "block_insert", [in_res, stream_in]

stream_up = []
up_res = items.where(name: ["Pen", "Ink"]).returning(:id, :price).update(price: 77) do |r|
  stream_up << [r["id"], r["price"], items.count]
end
show "block_update", [up_res, stream_up.sort_by { |x| x[0] }]

broke = []
items.where(name: ["Pad", "Quill"]).returning(:id).delete do |r|
  broke << r["id"]
  break
end
show "block_break", [broke.length, items.count]

# Bound values: quotes, NULL, Unicode, Time, BLOB, and exceeding SQLite's bind limit.
tricky = "O'Neil \"quoted\" Café ✓ ; DROP TABLE items; --"
blob = "\x00\x01\x7f\x80\xff\x00".b
ts = Time.utc(2026, 12, 16, 5, 30, 0, 123_456)
bound_rows = items.returning(:name, :price, :status, :raw)
                  .insert(name: tricky, price: nil, status: ts, raw: Spinoff.blob(blob))
r0 = bound_rows.first
show "bound_roundtrip", [r0["name"], r0["price"], r0["status"], r0["raw"].bytes]

max_vars = 32_766
DB.fetch_all("PRAGMA compile_options").each do |opt|
  val = opt["compile_options"].to_s
  if val.start_with?("MAX_VARIABLE_NUMBER=")
    max_vars = val.delete_prefix("MAX_VARIABLE_NUMBER=").to_i
  end
end
too_many = Array.new(max_vars + 1) { |idx| 1_000_000 + idx }
begin
  items.where(id: too_many).returning(:id).delete
rescue Spinoff::SQLiteError => e
  show "too_many_binds", [e.message.include?("too many SQL variables"), items.count]
end

# Transaction rollback undoes returning writes cleanly.
DB.transaction(rollback: true) do
  show "tx_rollback_ret", items.returning(:name).insert(name: "Temp", price: 1)
end
show "after_rollback_count", items.count

# Dataset without returning still builds identical SELECT SQL.
show "select_sql", items.where(status: "sold").order(:id).limit(2).sql

DB.close
