# frozen_string_literal: true

# Parity probe for Spinoff::DataVersion on SQLite: what moves the version, and a forked process.
require_relative "../lib/spinoff/data_version"

path = ARGV.fetch(0, "build/data_version.db")
[path, "#{path}-wal", "#{path}-shm"].each { |file| File.delete(file) if File.exist?(file) }
DB = Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 2000)
DB.create_table(:items) { |t| t.integer :n }
DB.close
DATA = Spinoff::DataVersion.new { Spinoff.sqlite(path, readonly: true) }

def show(label, value) = puts("#{label}: #{value.inspect}")

pid = fork do
  mine = Spinoff.sqlite(path, busy_timeout: 2000)
  before = DATA.version
  mine[:items].insert(n: 2)
  show "forked", before != DATA.version
  $stdout.flush
  exit!(0)
end
Process.wait(pid)

writer = Spinoff.sqlite(path, busy_timeout: 2000)
first = DATA.version
show "same", first == DATA.version
writer[:items].insert(n: 1)
show "moved", first != DATA.version
begin
  Spinoff::DataVersion.new
rescue ArgumentError => e
  show "refused", e.message
end
