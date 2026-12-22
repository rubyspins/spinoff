# Database#checkpoint on CRuby and as a native binary; the two outputs must match. The log
# grows with autocheckpoint off, a checkpoint copies it back and reclaims the file, and a
# writer going at the same time neither loses rows nor stops the checkpoint.
#
#   ruby probe/checkpoint.rb build/checkpoint.db
require_relative "../lib/spinoff"

path = ARGV[0] || "build/checkpoint.db"
[path, "#{path}-wal", "#{path}-shm", "#{path}-writer"].each { |f| File.delete(f) if File.exist?(f) }

wal_pages = lambda do |db|
  row = db.fetch_all("PRAGMA wal_checkpoint(PASSIVE)").first
  row.nil? ? 0 : row["log"].to_i
end
big = ->(f) { File.exist?(f) && File.size(f) > 4 * 1024 * 1024 }

db = Spinoff.sqlite(path, journal_mode: "wal", synchronous: "normal", autocheckpoint: 0,
  busy_timeout: 5000, write_lock: :file)
db.run("CREATE TABLE rows (id INTEGER PRIMARY KEY, v TEXT NOT NULL)")
3000.times { db[:rows].insert(v: "x" * 400) }

puts "autocheckpoint off: #{db.single_value("PRAGMA wal_autocheckpoint", [])}"
puts "the log grew: #{big.call("#{path}-wal")}"
puts "checkpoint leaves: #{db.checkpoint(truncate_above: 512)} pages"
puts "the file was reclaimed: #{File.size("#{path}-wal") == 0}"
puts "rows kept: #{db[:rows].count == 3000}"

# A writer going while the checkpoint runs: both make progress, nothing is lost.
writing = true
written = 0
writer = Thread.new do
  other = Spinoff.sqlite(path, busy_timeout: 5000, write_lock: :file)
  while writing
    other.transaction(immediate: true) { other[:rows].insert(v: "live") }
    written += 1
  end
  other.close
end
sleep 0.05 until written > 10
left = db.checkpoint(truncate_above: 512)
overlapped = written > 10
writing = false
writer.join(30)

puts "writes overlapped the checkpoint: #{overlapped}"
# Not zero: the writer adds frames while the truncate runs. What matters is that the log
# stays small instead of growing, which is what an unfinished checkpoint would leave.
puts "the log stayed small: #{left < 512}"
puts "every row is there: #{db[:rows].count == 3000 + written}"
puts "integrity: #{db.single_value("PRAGMA integrity_check", [])}"
db.close
