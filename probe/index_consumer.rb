# frozen_string_literal: true

require "spinoff"
require "spinoff/migration"
require "spinoff/sqlite"

db = Spinoff.sqlite(":memory:")
begin
  db.connection.exec("CREATE TABLE names (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
  names = db[:names]
  names.insert(name: "ルビー")
  puts names.where(name: "ルビー").first["name"]
  db.transaction(rollback: true) { names.insert(name: "rolled back") }
  puts names.count
ensure
  db.close
end
