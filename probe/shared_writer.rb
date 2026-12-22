# SharedWriter with real threads, which run at the same time natively: no write is lost, an
# error stays with its thread, and hooks run after the commit that saved their writes.
require "fileutils"
require_relative "../lib/spinoff"

path = ARGV.fetch(0, "build/shared_writer.db")
FileUtils.mkdir_p(File.dirname(path))
["", "-wal", "-shm", "-writer"].each { |suffix| FileUtils.rm_f(path + suffix) }

setup = Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 5000)
setup.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, who TEXT NOT NULL UNIQUE)")
setup.run("CREATE TABLE kids (id INTEGER PRIMARY KEY, row_id INTEGER REFERENCES rows(id) DEFERRABLE INITIALLY DEFERRED)")
setup.close

WRITER = Spinoff::SharedWriter.new(path) do
  Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", foreign_keys: true, busy_timeout: 5000)
end

def add(db, who) = db.write("INSERT INTO rows (who) VALUES (?)", [who])

WRITER.transaction { |db| add(db, "lone") }

# A child starts afresh and shares the file with its parent. Forked before any thread starts,
# as a server forks its workers.
WRITER.close
pid = fork do
  4.times.map { |t| Thread.new { 25.times { |i| WRITER.transaction { |db| add(db, "child-#{t}-#{i}") } } } }.each(&:join)
  exit!(0)
end
4.times.map { |t| Thread.new { 25.times { |i| WRITER.transaction { |db| add(db, "parent-#{t}-#{i}") } } } }.each(&:join)
Process.wait(pid)

module Tally
  LOCK = Mutex.new
  COUNTS = {"saved" => 0, "refused" => 0, "raised" => 0, "hooks" => 0, "undone" => 0}
  def self.add(name) = LOCK.synchronize { COUNTS[name] += 1 }
end

# Of 50 writes a thread makes, one repeats a name and one raises.
def work(t)
  50.times do |i|
    begin
      WRITER.transaction do |db|
        db.after_commit { Tally.add("hooks") }
        db.after_rollback { Tally.add("undone") }
        add(db, i == 20 ? "lone" : "#{t}-#{i}")
        raise ArgumentError, "mine" if i == 30
      end
      Tally.add("saved")
    rescue Spinoff::UniqueConstraintViolation
      Tally.add("refused")
    rescue ArgumentError
      Tally.add("raised")
    end
  end
end

8.times.map { |t| Thread.new { work(t) } }.each(&:join)
Tally::COUNTS.keys.sort.each { |name| puts "#{name}: #{Tally::COUNTS[name]}" }

begin
  WRITER.transaction { |db| db.write("INSERT INTO kids (row_id) VALUES (?)", [999_999]) }
rescue Spinoff::Error => e
  puts "commit refused: #{e.class}"
end
WRITER.transaction do |db|
  add(db, "outer")
  begin
    WRITER.transaction { |inner| add(inner, "inner"); raise ArgumentError, "undo" }
  rescue ArgumentError => e
    puts "nested: #{e.message}"
  end
end
WRITER.close

db = Spinoff.sqlite(path, readonly: true)
puts "rows: #{db.single_value("SELECT count(*) FROM rows", [])}"
puts "inner kept: #{db.single_value("SELECT count(*) FROM rows WHERE who = 'inner'", [])}"
puts "integrity: #{db.single_value("PRAGMA integrity_check", [])}"
db.close
WRITER.close
