# The migration restore drill (probe/recovery_drill.rb, docs/recovery.md) and two
# migrators racing on one database, with identical output on CRuby and natively.
#
#   ruby probe/recovery.rb build/recovery.db
require_relative "recovery_drill"

# Its working directories sit beside the given path, named recovery-*, since bin/probe
# removes files named like that path before each run.
base = ARGV.length > 0 ? ARGV[0] : "build/recovery.db"
dir = "#{File.dirname(base)}/recovery-#{File.basename(base)}"
RecoveryDrill.run("#{dir}.drill") { |line| puts line }
counts = Hash.new(0)
RecoveryDrill.race("#{dir}.race", 10).each { |line| counts[line] += 1 }
counts.keys.sort.each { |line| puts "race x#{counts[line]}: #{line}" }
