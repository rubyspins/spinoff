# frozen_string_literal: true

# Parity probe for Spinoff::ReadCache on SQLite: what is kept, what empties it, threads and a fork.
require_relative "../lib/spinoff/read_cache"

path = ARGV.fetch(0, "build/read_cache.db")
[path, "#{path}-wal", "#{path}-shm"].each { |file| File.delete(file) if File.exist?(file) }
SETUP = Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000)
SETUP.create_table(:items) { |t| t.integer :n }
SETUP.close
CACHE = Spinoff::ReadCache.new(entries: 2) { Spinoff.sqlite(path, readonly: true) }

def show(label, value) = puts("#{label}: #{value.inspect}")

pid = fork do
  show "in a fork", CACHE.fetch("who") { "child" }
  $stdout.flush
  exit!(0)
end
Process.wait(pid)

db = Spinoff.sqlite(path, busy_timeout: 2000)
show "read", CACHE.fetch("count") { db[:items].count }
show "kept", CACHE.fetch("count") { -1 }
db[:items].insert(n: 1)
show "after a commit", CACHE.fetch("count") { db[:items].count }
show "kinds", [CACHE.fetch("row") { db[:items].first }, CACHE.fetch("row") { nil }]
CACHE.pinned do
  CACHE.fetch("count") { db[:items].count }
  db[:items].insert(n: 2)
  show "pinned", CACHE.fetch("count") { -1 }
end
show "unpinned", CACHE.fetch("count") { db[:items].count }
show "oldest gone", CACHE.pinned { %w[a b c].map { |key| CACHE.fetch(key) { key } } + [CACHE.fetch("a") { "again" }] }
show "threads", 4.times.map { |i| Thread.new { CACHE.fetch("t#{i}") { "t#{i}" } } }.map(&:value)
begin
  Spinoff::ReadCache.new
rescue ArgumentError => e
  show "refused", e.message
end
db.close
