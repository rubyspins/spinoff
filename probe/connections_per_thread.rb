# Spinoff::Connections with threads that really run at once natively: each has a connection of
# its own, db is the writing one within write, and no write is lost across threads or processes.
require "fileutils"
require_relative "../lib/spinoff"
require_relative "../lib/spinoff/connections"

path = ARGV.fetch(0, "build/connections_per_thread.db")
FileUtils.mkdir_p(File.dirname(path))
["", "-wal", "-shm", "-writer"].each { |suffix| FileUtils.rm_f(path + suffix) }

STORE = Spinoff::Connections.new(path) do |file, write_lock|
  Spinoff.sqlite(file, journal_mode: "wal", synchronous: "normal", busy_timeout: 5000, write_lock:)
end

module Rows
  def self.add(who) = STORE.db.write("INSERT INTO rows (who) VALUES (?)", [who])
  def self.count = STORE.db.single_value("SELECT count(*) FROM rows", []).to_i
  def self.fill(name) = 4.times.map { |t| Thread.new { 25.times { |i| STORE.write { add("#{name}-#{t}-#{i}") } } } }.each(&:join)
end

STORE.db.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, who TEXT NOT NULL UNIQUE)")
mine = STORE.db
puts "same connection again: #{STORE.db.equal?(mine)}"
puts "another within write: #{STORE.write { !STORE.db.equal?(mine) }}"
puts "back afterwards: #{STORE.db.equal?(mine)}"
begin
  STORE.write do
    Rows.add("undone")
    raise ArgumentError, "no"
  end
rescue ArgumentError => e
  puts "raised: #{e.message}, rows #{Rows.count}, back again: #{STORE.db.equal?(mine)}"
end
STORE.close

pid = fork do # before any thread starts, as a server forks its workers
  Rows.fill("child")
  exit!(0)
end
Rows.fill("parent")
Process.wait(pid)
puts "another thread has its own: #{Thread.new { !STORE.db.equal?(mine) }.value}"
puts "rows: #{Rows.count}"
puts "integrity: #{STORE.db.single_value("PRAGMA integrity_check", [])}"
STORE.close
