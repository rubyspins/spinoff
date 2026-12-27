# frozen_string_literal: true

# PostgreSQL DDL and advisory-locked migrations probe.
# CRuby and Spinel native must print the exact same lines byte for byte.
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"

url = ARGV[0] || ENV.fetch("SPINOFF_PG_URL")
schema_name = "probe_pg_mig"

db = Spinoff.postgres(url)
db.run("DROP SCHEMA IF EXISTS #{Spinoff.quote(schema_name)} CASCADE")
db.run("CREATE SCHEMA #{Spinoff.quote(schema_name)}")
db.run("SET search_path TO #{Spinoff.quote(schema_name)}")

def show(label, value) = puts "#{label}: #{value.inspect}"

m1 = Spinoff::Migration.new(1) do |schema|
  schema.create_table(:accounts) do |t|
    t.primary_key :id
    t.string :email, null: false, unique: true
    t.boolean :active, null: false, default: true
    t.column :raw, :blob
    t.check :email_nonempty, "length(\"email\") > 0"
  end
end

m2 = Spinoff::Migration.new(2) do |schema|
  schema.add_column(:accounts, :note, :string)
  schema[:accounts].where(note: nil).update(note: "ok")
  schema.set_column_not_null(:accounts, :note)
  schema.add_index(:accounts, :note)
end

m3_bad = Spinoff::Migration.new(3) do |schema|
  schema.create_table(:ghost) { |t| t.primary_key :id }
  schema.run("SELECT * FROM no_such_table_for_rollback")
end

# Refuses backup:
begin
  Spinoff::Migrator.run(db, [m1], backup: "/tmp/no-pg-backup.bak")
rescue Spinoff::MigrationError => e
  show "backup_refused", e.message.include?("operator")
end

# Concurrent deploy race with advisory lock
c1 = Spinoff.postgres(url)
c2 = Spinoff.postgres(url)
c1.run("SET search_path TO #{Spinoff.quote(schema_name)}")
c2.run("SET search_path TO #{Spinoff.quote(schema_name)}")

t1 = Thread.new { Spinoff::Migrator.run(c1, [m1, m2]) }
t2 = Thread.new { Spinoff::Migrator.run(c2, [m1, m2]) }
show "concurrent_versions", [t1.value, t2.value]
c1.close
c2.close

id = db[:accounts].insert(email: "a@test", note: "hi", raw: Spinoff.blob("\x00\x01".b))
row = db[:accounts].where(id: id).first
show "row", [row["id"], row["email"], row["active"], row["note"], row["raw"].bytes]

# Failed migration rolls back DDL transactionally
begin
  Spinoff::Migrator.run(db, [m1, m2, m3_bad])
rescue Spinoff::PostgresError => e
  show "ddl_rollback", [e.class.name, Spinoff::Migrator.current(db), db.table_exists?(:ghost)]
end

schema = Spinoff::Schema.new(db)
schema.run("CREATE COLLATION ignore_case (provider = icu, locale = 'und-u-ks-level2', deterministic = false)")
schema.create_table(:members) { |t| t.string :username, unique: true, collate: :ignore_case }
db[:members].insert(username: "Bob")
show "collation", [db[:members].where(username: "bob").count, Spinoff::Schema.dump(db).lines.grep(/username/)]

db.run("DROP SCHEMA #{Spinoff.quote(schema_name)} CASCADE")
db.close
