# Spinoff (SQLite). Run from a directory with an `items` table: ruby -I lib examples/query/db.rb
require "spinoff"

DB = Spinoff.sqlite("app.sqlite3")

items = DB[:items]
items.insert(name: "Ruby", price: 120)
items
  .where("price > ?", 100)
  .order(Spinoff.desc(:price))
  .all
