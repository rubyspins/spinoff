# The per-connection statement cache stays at statement_cache_size, least recently used
# first, and never finalizes a statement a running query is still stepping. Before the cap,
# every distinct SQL text stayed prepared until the connection closed.
#
#   ruby probe/statement_cache.rb build/statement_cache.db
require_relative "../lib/spinoff"

path = ARGV.length > 0 ? ARGV[0] : "build/statement_cache.db"
[path, "#{path}-journal", "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }

class CacheLog
  attr_reader :caches

  def initialize = @caches = []

  def hello(_host, _capabilities) = nil
  def query_start(_statement, _operation, cache, _source) = @caches << cache
  def query_finish(_rows, _outcome) = nil
  def phase_start(_name) = nil
  def phase_finish(_outcome) = nil
  def transaction_start(_depth, _source) = nil
  def transaction_finish(_outcome) = nil
end

def show(label, value) = puts("#{label}: #{value.inspect}")

db = Spinoff.sqlite(path, statement_cache_size: 8)
show "cap", db.statement_cache_size
show "default", Spinoff::Database::STATEMENT_CACHE_SIZE
db.run("CREATE TABLE nums (n INTEGER PRIMARY KEY)")
db.write("INSERT INTO nums (n) VALUES (1), (2), (3)", [])

sum = 0
100.times { |n| sum += db.single_value("SELECT #{n} AS n", []).to_i }
show "distinct sum", sum
show "count after 100", db.cached_statement_count

db.statement_cache_size = 3
show "count after lowering", db.cached_statement_count
log = CacheLog.new
db.observer = log
db.single_value("SELECT 1001", [])
db.single_value("SELECT 1002", [])
db.single_value("SELECT 1003", [])
db.single_value("SELECT 1001", [])
db.single_value("SELECT 1004", [])
db.single_value("SELECT 1001", [])
db.single_value("SELECT 1002", [])
show "lru", log.caches

ids = "SELECT n FROM nums ORDER BY n"
seen = []
inner = 0
db.each_row(ids, []) do |row|
  seen << row["n"]
  10.times { |i| inner += db.single_value("SELECT #{row["n"].to_i * 100 + i}", []).to_i }
end
show "leased outer", seen
show "inner sum", inner
show "count after nested", db.cached_statement_count
log.caches.clear
db.each_row(ids, []) { |row| row }
show "outer again", log.caches

db.statement_cache_size = 1
held = []
db.each_row("SELECT n FROM nums WHERE n = 1", []) do
  db.each_row("SELECT n FROM nums WHERE n = 2", []) { held << db.cached_statement_count }
end
show "held over cap", held
show "after release", db.cached_statement_count

begin
  db.statement_cache_size = 0
rescue ArgumentError => e
  show "zero", e.message
end
db.observer = nil
db.close
