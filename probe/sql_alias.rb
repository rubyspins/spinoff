# frozen_string_literal: true

# Parity probe for require "spinoff/sql": the expression helpers called through SQL.
require_relative "../lib/spinoff/sql"

path = ARGV.fetch(0, "build/sql_alias.db")
File.delete(path) if File.exist?(path)
DB = Spinoff.sqlite(path)
DB.create_table(:items) do |t|
  t.primary_key :id
  t.text :name, null: false, unique: true
  t.integer :price
  t.integer :stock
end

def show(label, value) = puts("#{label}: #{value.inspect}")

items = DB[:items]
items.insert(name: "Pen", price: 120, stock: 3)
items.insert(name: "Pad", price: 300, stock: 0)
items.insert(name: SQL.lit("upper(?)", "ink"), price: 500, stock: 8)

wanted = items.where((SQL[:price] > 100) & (SQL[:stock] > 0)).order(SQL.desc(:price))
show "where sql", wanted.sql
show "where", wanted.all
show "or", items.where((SQL[:price] >= 500) | { name: "Pad" }).order(:id).select_map(:name)

show "update", items.where(name: "Pen").update(price: SQL[:price] * 2, stock: SQL[:stock] - 1)
show "updated", items.where(name: "Pen").first
show "function", items.order(SQL.function(:lower, :name)).select_map(:name)
show "case", items.order(SQL.case({ (SQL[:stock] < 1) => 1 }, 0), :id).select_map(:name)

items.insert_conflict(target: [:name], update: { price: SQL.excluded(:price) }).insert(name: "Pad", price: 350, stock: 9)
show "upsert", items.where(name: "Pad").first
DB.close
