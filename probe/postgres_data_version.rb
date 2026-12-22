# frozen_string_literal: true

# Parity probe for Spinoff::DataVersion on PostgreSQL. Only changes are shown: the server may
# commit something of its own at any time.
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/postgres"
require_relative "../lib/spinoff/data_version"

URL = ARGV[0] || ENV.fetch("SPINOFF_PG_URL")
DB = Spinoff.postgres(URL)
DB.run("SET client_min_messages TO warning; DROP TABLE IF EXISTS probe_dv")
DB.create_table(:probe_dv) { |t| t.integer :n }
DATA = Spinoff::DataVersion.new { Spinoff.postgres(URL) }

def show(label, value) = puts("#{label}: #{value.inspect}")

first = DATA.version
show "integer", first.is_a?(Integer)
DB[:probe_dv].insert(n: 1)
second = DATA.version
show "moved", first != second
during = 0
DB.transaction do
  DB[:probe_dv].insert(n: 2)
  during = DATA.version
end
show "moved by the commit", during != DATA.version
DB.run("DROP TABLE probe_dv")
DB.close
