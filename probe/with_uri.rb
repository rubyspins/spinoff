# Spinoff in a program that also loads uri (as net/http does). Spinel 2cee0d0120 stopped
# folding the driver switch in lib/spinoff/sqlite.rb when it was one `&&` condition and
# uri was loaded: it compiled the sqlite3 gem's driver too and refused the build. This
# probe has to build in both modes; its output says which driver ran.
#
#   ruby probe/with_uri.rb build/with_uri.db
require "uri"
require_relative "../lib/spinoff"

path = ARGV.length > 0 ? ARGV[0] : "build/with_uri.db"
[path, "#{path}-wal", "#{path}-shm"].each { |f| File.delete(f) if File.exist?(f) }
db = Spinoff.sqlite(path, journal_mode: "wal", busy_timeout: 1000)
db.run("CREATE TABLE links (id INTEGER PRIMARY KEY, host TEXT NOT NULL)")
url = URI("https://api.example.test:8443/v1/send?x=1")
db[:links].insert(host: url.host)
puts "host: #{db[:links].get(:host)}"
puts "port: #{url.port}"
puts "journal_mode: #{db.single_value("PRAGMA journal_mode", [])}"
db.close
