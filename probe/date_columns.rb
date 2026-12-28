require_relative "../lib/spinoff/model"
require_relative "../lib/spinoff/schema"

class Pair < Spinoff::Model
  def self.db = DB

  table :pairs
  column :id, :integer
  column :meeting_date, :date, null: false
end

DB = Spinoff.sqlite(":memory:")
table = Spinoff::TableBuilder.new(:pairs)
table.primary_key :id
table.date :meeting_date, null: false
DB.run(table.create_sql)
raise "wrong declared type" unless DB[:pairs].count.zero? && table.create_sql.include?('"meeting_date" date NOT NULL')

pair = Pair.create(meeting_date: Date.new(2028, 2, 29))
raise "date did not round-trip" unless Pair[pair.id].meeting_date == Date.new(2028, 2, 29)

DB[:pairs].insert(meeting_date: "2026-12-12")
raise "existing date failed" unless Pair[2].meeting_date == Date.new(2026, 12, 12)

raise "invalid date accepted" if Pair.new(meeting_date: "2026-02-29").valid?
raise "timestamp accepted as a date" if Pair.new(meeting_date: "2026-12-12 13:15:00").valid?

puts "date columns round-trip"
