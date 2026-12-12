# The migration restore drill (docs/recovery.md), shared by probe/recovery.rb, which runs
# it on CRuby and natively, and test/recovery_test.rb, which adds Sequel's view.
#
# The old app is a database Sequel migrated to version 2 (probe/fixtures/sequel_app.rb).
# Its upgrade: 3 adds books.isbn and fills it where known; 4 makes isbn NOT NULL, a table
# rebuild. The first release of 4 forgets the books without an ISBN and fails; the
# corrected 4 fills them first.
require_relative "../lib/spinoff"
require_relative "fixtures/sequel_app"

module RecoveryDrill
  ADD_ISBN = Spinoff::Migration.new(3) do |schema|
    schema.add_column(:books, :isbn, :string)
    schema.run("UPDATE books SET isbn = '978-4-10-101001-0' WHERE title = '吾輩は猫である'")
  end
  ISBN_REQUIRED_BROKEN = Spinoff::Migration.new(4) { |schema| schema.set_column_not_null(:books, :isbn) }
  ISBN_REQUIRED = Spinoff::Migration.new(4) do |schema|
    schema.run("UPDATE books SET isbn = 'unknown' WHERE isbn IS NULL")
    schema.set_column_not_null(:books, :isbn)
  end
  # A data migration: running it twice would show as two log rows.
  LOG_UPGRADE = Spinoff::Migration.new(5) do |schema|
    schema.create_table(:upgrade_log) do |t|
      t.primary_key :id
      t.string :note, null: false
    end
    schema.run("INSERT INTO upgrade_log (note) VALUES ('isbn required')")
  end

  BROKEN = [ADD_ISBN, ISBN_REQUIRED_BROKEN].freeze
  CORRECTED = [ADD_ISBN, ISBN_REQUIRED].freeze

  def self.clean(path)
    [path, "#{path}-wal", "#{path}-shm", "#{path}-journal"].each { |f| File.delete(f) if File.exist?(f) }
    path
  end

  def self.connect(path, busy = 5000)
    Spinoff.sqlite(path, journal_mode: "wal", foreign_keys: true, busy_timeout: busy)
  end

  # The old app's database at path, from the SQL Sequel's database was dumped to.
  def self.load_fixture(path)
    db = Spinoff.sqlite(clean(path), journal_mode: "wal")
    db.transaction { db.run(SequelApp::SQL) }
    db.close
    path
  end

  # Everything the old app relies on, as lines: version, schema objects with their SQL,
  # every row as SQLite literals (quote(), so blobs are hex and NULL is NULL), the
  # AUTOINCREMENT counters, and what the trigger does to an insert (rolled back).
  def self.snapshot(db)
    lines = ["version #{Spinoff::Migrator.current(db)}"]
    tables = []
    db.each_values("SELECT type, name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' " \
                   "ORDER BY type, name", []) do |row|
      lines << "#{row[0]} #{row[1]}: #{row[2]}"
      tables << row[1] if row[0] == "table"
    end
    tables.each do |table|
      columns = []
      db.each_values("SELECT name FROM pragma_table_info(?) ORDER BY cid", [table]) { |row| columns << row[0] }
      list = columns.map { |c| "quote(#{Spinoff.quote(c)})" }.join(" || ', ' || ")
      db.each_values("SELECT #{list} FROM #{Spinoff.quote(table)} ORDER BY rowid", []) do |row|
        lines << "#{table}: #{row[0]}"
      end
    end
    db.each_values("SELECT name, seq FROM sqlite_sequence ORDER BY name", []) do |row|
      lines << "sequence #{row[0]}: #{row[1]}"
    end
    lines << "trigger: #{trigger_effect(db)}"
    lines
  end

  # book_count of author 1 before and after inserting a book, in a rolled-back transaction.
  def self.trigger_effect(db)
    effect = ""
    db.transaction(rollback: true) do
      before = db.single_value("SELECT book_count FROM authors WHERE id = 1", [])
      insert_book(db, 1, "trigger probe")
      effect = "book_count #{before} -> #{db.single_value("SELECT book_count FROM authors WHERE id = 1", [])}"
    end
    effect
  end

  # A book as the current schema wants it: with an ISBN once the column exists.
  def self.insert_book(db, author, title)
    if isbn_column(db) == "absent"
      db.write("INSERT INTO books (author_id, title) VALUES (?, ?)", [author, title])
    else
      db.write("INSERT INTO books (author_id, title, isbn) VALUES (?, ?, 'x')", [author, title])
    end
  end

  # The old binary's write: a book without an ISBN, as release 2 inserts it. Rolled back.
  def self.old_app_insert(db)
    db.transaction(rollback: true) do
      db.write("INSERT INTO books (author_id, title) VALUES (2, 'old release write')", [])
    end
    "ok"
  rescue Spinoff::SQLiteError => e
    e.class.name
  end

  def self.integrity(db)
    ok = db.single_value("PRAGMA integrity_check", [])
    broken = 0
    db.each_values("PRAGMA foreign_key_check", []) { |_| broken += 1 }
    "integrity_check #{ok}, foreign_key_check #{broken} rows"
  end

  def self.foreign_keys(db)
    enforced = db.single_value("PRAGMA foreign_keys", [])
    begin
      db.transaction(rollback: true) { insert_book(db, 99, "orphan") }
      "foreign_keys=#{enforced}, orphan accepted"
    rescue Spinoff::ForeignKeyConstraintViolation
      "foreign_keys=#{enforced}, orphan refused"
    end
  end

  def self.isbn_column(db)
    info = "absent"
    db.each_values("SELECT \"notnull\" FROM pragma_table_info('books') WHERE name = 'isbn'", []) do |row|
      info = row[0] == 1 ? "NOT NULL" : "nullable"
    end
    info
  end

  def self.files(dir)
    Dir.children(dir).sort.join(", ")
  end

  # Runs the drill in dir (made empty first) and yields each result line.
  def self.run(dir)
    Dir.mkdir(dir) unless Dir.exist?(dir)
    live_dir = File.join(dir, "live")
    restore_dir = File.join(dir, "restore")
    [live_dir, restore_dir].each do |d|
      Dir.mkdir(d) unless Dir.exist?(d)
      Dir.children(d).each { |f| File.delete(File.join(d, f)) }
    end
    path = load_fixture(File.join(live_dir, "app.db"))

    # 1. The old app is running: its last writes are committed but still in the WAL.
    app = connect(path)
    app.run("PRAGMA wal_autocheckpoint = 0")
    app.transaction do
      app.write("INSERT INTO authors (name, bio) VALUES (?, ?)", ["Ada Lovelace", "écrit en WAL"])
      app.write("INSERT INTO books (author_id, title, cover) VALUES (3, 'Notes', ?)", [Spinoff.blob("\x00WAL\xff".b)])
    end
    yield "wal: #{File.size("#{path}-wal") > 0 ? "committed rows not checkpointed" : "empty"}"
    reader = connect(path)
    original = snapshot(reader)
    reader.close
    yield "original: #{original.length} lines, #{original[0]}, #{original.last}"
    original.each { |line| yield "  #{line}" }

    # 2. Upgrade with a backup: 3 commits, the first release of 4 fails mid-rebuild.
    db = connect(path)
    backup = File.join(live_dir, "app.db.pre-upgrade")
    message = ""
    begin
      Spinoff::Migrator.run(db, BROKEN, backup: backup)
    rescue Spinoff::MigrationError => e
      message = e.message
    end
    yield "upgrade: #{message.sub(dir, "DIR")}"
    yield "after failure: version #{Spinoff::Migrator.current(db)}, isbn #{isbn_column(db)}, #{foreign_keys(db)}"
    yield "after failure: #{integrity(db)}, trigger #{trigger_effect(db)}"
    # Inspect a scratch copy: the trigger check writes (and rolls back).
    scratch = clean(File.join(live_dir, "backup-check.db"))
    File.write(scratch, File.binread(backup))
    copy = Spinoff.sqlite(scratch)
    from_backup = snapshot(copy)
    copy.close
    clean(scratch)
    yield "backup equals the original: #{from_backup == original}"

    # 3. Close every handle, restore the copy alone into a clean directory, start the old app.
    db.close
    app.close
    restored = File.join(restore_dir, "app.db")
    File.write(restored, File.binread(backup))
    yield "restore dir before opening: #{files(restore_dir)}"
    old = connect(restored)
    yield "restored equals the original: #{snapshot(old) == original}"
    yield "restored: #{integrity(old)}, #{foreign_keys(old)}, old app insert #{old_app_insert(old)}"

    # The corrected upgrade, twice: the second run is a no-op and writes no second backup.
    first = Spinoff::Migrator.run(old, CORRECTED, backup: "#{restored}.pre-upgrade")
    second = Spinoff::Migrator.run(old, CORRECTED, backup: "#{restored}.pre-upgrade-2")
    yield "corrected upgrade: #{first}, again: #{second}, files #{files(restore_dir)}"
    yield "upgraded: isbn #{isbn_column(old)}, #{integrity(old)}, #{foreign_keys(old)}"
    yield "upgraded: trigger #{trigger_effect(old)}, old app insert #{old_app_insert(old)}"
    isbns = []
    old.each_values("SELECT id, isbn FROM books ORDER BY id", []) { |row| isbns << "#{row[0]}=#{row[1]}" }
    yield "upgraded isbns: #{isbns.join(" ")}"
    old.close
    nil
  end

  # Two processes run the same migrations on one database at once. Each says which
  # version it ended at; the parent checks every migration ran once.
  def self.race(dir, rounds)
    Dir.mkdir(dir) unless Dir.exist?(dir)
    results = []
    rounds.times do |round|
      path = load_fixture(File.join(dir, "race.db"))
      go_r, go_w = IO.pipe
      done_r, done_w = IO.pipe
      pids = ["a", "b"].map do |name|
        fork do
          go_w.close
          done_r.close
          db = connect(path, 10_000)
          go_r.read(1)
          outcome = begin
            "#{name}=#{Spinoff::Migrator.run(db, CORRECTED + [LOG_UPGRADE])}"
          rescue StandardError => e
            "#{name}=#{e.class}"
          end
          db.close
          done_w.write("#{outcome};")
          done_w.close
          exit!(0)
        end
      end
      go_r.close
      done_w.close
      go_w.write("gg")
      go_w.close
      outcomes = done_r.read.split(";").sort.join(" ")
      done_r.close
      pids.each { |pid| Process.wait(pid) }
      db = connect(path)
      logs = db.single_value("SELECT count(*) FROM upgrade_log", [])
      results << "#{outcomes} version=#{Spinoff::Migrator.current(db)} log_rows=#{logs} isbn=#{isbn_column(db)}"
      db.close
      clean(path)
    end
    results
  end
end
