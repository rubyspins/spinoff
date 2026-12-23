# frozen_string_literal: true

# What PostgreSQL has and SQLite doesn't: arrays, jsonb, row locks, schemas, notifications.
# CRuby and Spinel native must print the exact same lines byte for byte.
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"

url = ARGV[0] || ENV.fetch("SPINOFF_PG_URL")
DB = Spinoff.postgres(url)
OTHER = Spinoff.postgres(url)

def show(label, value) = puts("#{label}: #{value.inspect}")

DB.run("SET client_min_messages TO warning; DROP TABLE IF EXISTS probe_ft; DROP SCHEMA IF EXISTS probe_ft_other CASCADE")
DB.create_table(:probe_ft) do |t|
  t.uuid :id, primary_key: true
  t.string :name
  t.array :tags, :text, null: false, default: []
  t.array :scores, :integer
  t.jsonb :data, default: {}
  t.timestamptz :at
  t.column :address, Spinoff.lit("inet")
  t.index :tags, using: :gin
end
items = DB[:probe_ft]
A = "00000000-0000-0000-0000-00000000000a"
B = "00000000-0000-0000-0000-00000000000b"
show "insert", items.insert(id: A, name: "Pen", tags: ["a b", "q\"\\", "", nil, "NULL", "山"], scores: [1, nil, 3],
                            data: {kind: "pen", at: {city: "Kyiv"}, list: ["x", 1.5, true, nil]}, at: Time.utc(2026, 12, 22, 10), address: "10.0.0.1")
items.insert(id: B, name: "ink", tags: ["red"], data: Spinoff.json([1, "x\n"]))
show "row", items.where(id: A).first
show "tags", Spinoff.array(items.where(id: A).get(:tags))
show "scores", Spinoff.array(items.where(id: A).get(:scores), :integer)
show "nested", Spinoff.array("{{1,2},{3,NULL}}", :integer)
show "contains", [items.where(Spinoff.contains(:tags, ["red"])).select_map(:name), items.where(Spinoff.contains(:data, {kind: "pen"})).select_map(:name)]
city = Spinoff.json_at(:data, :at, :city)
show "json_at", [items.where(city => "Kyiv").select_map(:name), items.where(id: A).get(Spinoff.json_at(:data, :list, 0))]
show "ilike", [items.where(Spinoff.ilike(:name, "pE%")).count, items.where(Spinoff.like(:name, "pE%")).count]
show "cast", items.where(id: A).get(Spinoff.cast(:address, :text))
LISTED = Spinoff.from(:probe_ft).where(id: Spinoff::LIST, name: Spinoff::LIST).order(:name).select(:name).query
show "list", [LISTED.select_map(DB, [A, B, nil], ["Pen", "ink", "a,\"b"]), LISTED.count(DB, [A], ["ink"]), LISTED.any?(DB, [], [])]

theirs = OTHER[:probe_ft].order(:id).select(:name)
DB.transaction do
  show "locked", items.order(:id).for_update.first["name"]
  show "skipped", OTHER.transaction { theirs.for_update.skip_locked.first }
  begin
    OTHER.transaction { theirs.for_update.nowait.first }
  rescue Spinoff::DatabaseBusy => e
    show "nowait", e.message
  end
end
show "unlocked", OTHER.transaction { theirs.for_share.nowait.first }

OTHER.run("SET lock_timeout = 100")
DB.transaction do
  DB.advisory_lock("probe")
  DB.advisory_lock(7)
  ["probe", 7, "free"].each do |key|
    OTHER.transaction { OTHER.advisory_lock(key) }
    show "advisory", [key, "ours"]
  rescue Spinoff::DatabaseBusy => e
    show "advisory", [key, e.message]
  end
end
show "advisory after", OTHER.transaction { OTHER.advisory_lock("probe") }

DB.run("CREATE SCHEMA probe_ft_other")
USERS = Spinoff.qualify(:probe_ft_other, :users)
DB.create_table(USERS) do |t|
  t.primary_key :id
  t.string :name
  t.index :name
end
show "schema", [DB[USERS].insert(name: "Pen"), DB.table_exists?(USERS), items.join(USERS, name: :name).select_map(Spinoff.qualify(USERS, :id))]
puts Spinoff::Schema.dump(DB).lines.grep(/probe_ft\)|:tags|:scores|:data|:at,|:at$|uuid/)

show "quiet", DB.listen(:probe_ft, timeout: 0.01)
sender = Thread.new do
  sleep 0.3
  OTHER.transaction { OTHER.notify(:probe_ft, "héllo") }
  3.times { |n| OTHER.notify(:probe_ft, n) }
end
got = []
DB.listen([:probe_ft, "Other"], timeout: 5, loop: true) do |channel, pid, payload|
  got << [channel, pid > 0, payload]
  break if got.size == 4
end
sender.join
show "heard", got
show "after", DB.single_value("SELECT count(*) FROM pg_listening_channels()", [])
begin
  DB.transaction { DB.listen(:probe_ft) }
rescue ArgumentError => e
  show "refused", e.message
end

DB.run("DROP TABLE IF EXISTS probe_hits")
DB.create_table(:probe_hits) { |t| t.string :name, primary_key: true; t.integer :n; t.integer :top }
add = DB[:probe_hits].insert_conflict(target: [:name], update: {n: Spinoff[:n] + Spinoff.excluded(:n), top: Spinoff.function(:max, Spinoff[:n], 3)})
2.times { add.insert(name: "a", n: 2) }
DB[:probe_hits].insert(name: "b", n: 9)
GROUPS = Spinoff.from(:probe_hits).group(:top).having(Spinoff.function(:count).filter(name: Spinoff::LIST) => Spinoff::ARG).select(:top).query
show "portable", [DB[:probe_hits].order(:name).select_rows(:n, :top), GROUPS.select_map(DB, ["a", "x"], 1), DB.database_type]
HITS = Spinoff.from(:probe_hits).select(:name, :n).order(:name).json_query("hits")
show "json_query", [HITS.all(DB), HITS.first(DB), Spinoff.from(:probe_hits).where(name: Spinoff::ARG).select(:n).json_query("hit").first(DB, "none")]
DB.drop_table(:probe_hits)

DB.run("DROP TABLE probe_ft; DROP SCHEMA probe_ft_other CASCADE")
OTHER.close
DB.close
