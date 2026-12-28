# Competing writers in separate processes, run on CRuby and as a native binary; the two
# outputs must match. The parent forks two workers and orders every step through pipes
# (each reply is awaited at most LIMIT seconds), so nothing depends on sleeps or on
# scheduling. Each worker opens its own connection after fork. Only outcomes are
# printed; how long a busy wait took is not (test/contention_test.rb measures that).
#
#   ruby probe/contention.rb build/contention.db
require_relative "../lib/spinoff"

LIMIT = 5

# The worker's end of its two pipes.
class Channel
  def initialize(input, output)
    @input = input
    @output = output
  end

  # The next command from the parent; "quit" when it is done or gone.
  def next_command
    line = @input.gets
    line.nil? ? "quit" : line.chomp
  end

  def reply(text)
    @output.write("#{text}\n")
    @output.flush
  end
end

# One worker process. role names the commands it understands (see handle).
class Worker
  def initialize(name, role, path, busy_ms)
    @name = name
    down_r, @down = IO.pipe
    @up, up_w = IO.pipe
    @pid = fork do
      @down.close
      @up.close
      db = Spinoff.sqlite(path)
      db.run("PRAGMA busy_timeout = #{busy_ms}")
      chan = Channel.new(down_r, up_w)
      command = chan.next_command
      while command != "quit"
        chan.reply(handle(role, db, command, chan))
        command = chan.next_command
      end
      db.close
      $stdout.flush
      exit!(0)
    end
    down_r.close
    up_w.close
  end

  # Sends a command and waits for its one-line reply.
  def ask(command)
    @down.write("#{command}\n")
    @down.flush
    ready = IO.select([@up], nil, nil, LIMIT)
    return "#{@name}: no reply within #{LIMIT}s" if ready.nil?

    line = @up.gets
    line.nil? ? "#{@name}: closed" : line.chomp
  end

  # Asks the worker to stop: the other worker inherited this pipe, so EOF never comes.
  def finish
    @down.write("quit\n")
    @down.flush
    @down.close
    Process.wait(@pid)
    status = $?.exitstatus
    @up.close
    status
  end
end

# The category of an error, the part an app branches on.
def category(error)
  case error
  when Spinoff::UniqueConstraintViolation then "unique"
  when Spinoff::ConstraintViolation then "constraint"
  when Spinoff::DatabaseBusy then "busy"
  else "sqlite: #{error.message}"
  end
end

def attempt
  "ok #{yield}"
rescue Spinoff::SQLiteError => e
  category(e)
end

def fresh(path, journal)
  [path, "#{path}-wal", "#{path}-shm", "#{path}-journal"].each { |f| File.delete(f) if File.exist?(f) }
  db = Spinoff.sqlite(path)
  db.run("PRAGMA journal_mode = #{journal}")
  db.run("CREATE TABLE items (id INTEGER PRIMARY KEY, qty INTEGER NOT NULL CHECK (qty >= 0))")
  db.run("CREATE TABLE orders (id INTEGER PRIMARY KEY, item_id INTEGER NOT NULL, buyer TEXT NOT NULL UNIQUE)")
  db[:items].insert(id: 1, qty: 1)
  mode = db.single_value("PRAGMA journal_mode", [])
  db.close
  mode
end

# Takes the last unit of item 1 for buyer, or reports it sold out. The conditional
# UPDATE and the order are one transaction, so there is never an order without stock.
def purchase(db, buyer, immediate)
  db.transaction(immediate:) do
    in_stock = db[:items].where(id: 1).where(Spinoff[:qty] > 0)
    if in_stock.update(qty: Spinoff[:qty] - 1) == 1
      db[:orders].insert(item_id: 1, buyer:)
      "bought"
    else
      "sold out"
    end
  end
end

def state(db)
  qty = db.single_value("SELECT qty FROM items WHERE id = 1", [])
  orders = db[:orders].order(:id).all.map { |o| o["buyer"].to_s }
  "qty=#{qty} orders=#{orders.join(",")}"
end

def nested(db)
  db.transaction do
    db[:orders].insert(item_id: 1, buyer: "outer")
    begin
      db.transaction do
        db[:orders].insert(item_id: 1, buyer: "inner")
        db[:orders].insert(item_id: 1, buyer: "inner") # duplicate: undoes the savepoint only
      end
    rescue Spinoff::UniqueConstraintViolation
      nil
    end
    db[:orders].where(buyer: "outer").delete
    "nested rollback kept the outer transaction"
  end
end

def twice(db)
  db.transaction(rollback: true) do
    db[:orders].insert(item_id: 1, buyer: "twice")
    db[:orders].insert(item_id: 1, buyer: "twice")
  end
  "inserted"
end

# A reads with a cursor still on a row, and keeps answering commands from inside the
# loop, as an app writing while it iterates would. Leaving the loop resets the cursor.
def hold_reader(db, chan)
  db.each_values("SELECT qty FROM items", []) do |row|
    chan.reply("reading qty=#{row[0]}")
    command = chan.next_command
    while command == "write"
      chan.reply(attempt { purchase(db, "A", false) })
      command = chan.next_command
    end
  end
  "reset"
end

def handle(role, db, command, chan)
  case "#{role} #{command}"
  when "s1a hold"
    db.run("BEGIN IMMEDIATE")
    db.run("UPDATE items SET qty = qty - 1 WHERE id = 1 AND qty > 0")
    db[:orders].insert(item_id: 1, buyer: "A")
    "holding"
  when "s1a commit" then attempt do
    db.run("COMMIT")
    "committed"
  end
  when "s1b buy" then attempt { purchase(db, "B", true) }
  when "s2a buy" then attempt { purchase(db, "A", true) }
  when "s2b read"
    db.run("BEGIN")
    "read qty=#{db.single_value("SELECT qty FROM items WHERE id = 1", [])}"
  when "s2b write" then attempt do
    db.run("UPDATE items SET qty = qty - 1 WHERE id = 1 AND qty > 0")
    "updated"
  end
  when "s2b rollback" then attempt do
    db.run("ROLLBACK")
    "rolled back"
  end
  when "s2b retry" then attempt { purchase(db, "B", true) }
  when "s3a hold" then hold_reader(db, chan)
  when "s3a write" then attempt { purchase(db, "A", false) }
  when "s3a checkpoint" then "checkpoint busy=#{db.single_value("PRAGMA wal_checkpoint(TRUNCATE)", [])}"
  when "s3b buy" then attempt { purchase(db, "B", false) }
  when "s3b nested" then attempt { nested(db) }
  when "s3b duplicate" then attempt { twice(db) }
  else
    command == "state" ? state(db) : "unknown command #{role} #{command}"
  end
end

path = ARGV.length > 0 ? ARGV[0] : "build/contention.db"

%w[wal delete].each do |journal|
  # 1. A holds an immediate transaction; B's immediate purchase cannot take the write
  #    lock within its bounded wait. After A commits, B retries the whole transaction.
  puts "== #{journal}: immediate writer blocks a second buyer"
  puts "journal_mode=#{fresh(path, journal)}"
  a = Worker.new("A", "s1a", path, 0)
  b = Worker.new("B", "s1b", path, 50)
  puts "A: #{a.ask("hold")}"
  puts "B buys while A holds the lock: #{b.ask("buy")}"
  puts "A: #{a.ask("commit")}"
  puts "B retries the transaction: #{b.ask("buy")}"
  puts "B sees: #{b.ask("state")}"
  puts "exit A=#{a.finish} B=#{b.finish}"

  # 2. B reads in a deferred transaction, then A buys, then B writes. WAL: A commits and
  #    B's write on its old snapshot is busy whatever its timeout. Rollback journal: A's
  #    COMMIT cannot get past B's read and fails; Spinoff rolls A back.
  puts "== #{journal}: deferred read then write after another commit"
  fresh(path, journal)
  a = Worker.new("A", "s2a", path, 300)
  b = Worker.new("B", "s2b", path, 200)
  puts "B: #{b.ask("read")}"
  puts "A buys: #{a.ask("buy")}"
  puts "B writes on its old snapshot: #{b.ask("write")}"
  puts "B: #{b.ask("rollback")}"
  puts "B retries the transaction: #{b.ask("retry")}"
  puts "B sees: #{b.ask("state")}"
  puts "exit A=#{a.finish} B=#{b.finish}"

  # 3. A's cursor stays on a row while B buys. WAL: B commits and A's write is busy until
  #    the cursor is reset. Rollback journal: B's COMMIT fails and is rolled back. The
  #    connection that failed then runs a nested rollback and fresh transactions.
  puts "== #{journal}: held reader, then another writer"
  fresh(path, journal)
  a = Worker.new("A", "s3a", path, 0)
  b = Worker.new("B", "s3b", path, 0)
  puts "A: #{a.ask("hold")}"
  puts "B buys while A reads: #{b.ask("buy")}"
  puts "A writes with its read open: #{a.ask("write")}"
  puts "A: #{a.ask("done")}"
  puts "A writes after reset: #{a.ask("write")}"
  puts "A: #{a.ask("checkpoint")}" if journal == "wal"
  puts "B: #{b.ask("nested")}"
  puts "B inserts one buyer twice: #{b.ask("duplicate")}"
  puts "B fresh transaction: #{b.ask("buy")}"
  puts "A sees: #{a.ask("state")}"
  puts "exit A=#{a.finish} B=#{b.finish}"
end
