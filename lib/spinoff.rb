# frozen_string_literal: true

# Spinoff: Sequel's dataset API, cut down to what compiles with Spinel. Datasets are
# immutable and chainable, build SQL with ? placeholders, and run through prepared
# statements that are cached per SQL text. There is no metaprogramming: no
# method_missing, no string eval, no runtime extend, so the same code runs on CRuby
# and as a native binary.
#
#   DB = Spinoff.sqlite("app.sqlite3")
#   items = DB[:items]
#   id = items.insert(name: "Pen", price: 120)
#   items.where(id: id).first                  # => {"id" => 1, "name" => "Pen", "price" => 120}
#   items.where(status: "active").exclude(price: nil).order(:name, Spinoff.desc(:price)).limit(10).all
#   items.where("price > ?", 100).count
#   items.where(id: [1, 2, 3]).update(status: "sold")   # => rows changed
#   items.where(id: 2).sql                     # => SELECT * FROM "items" WHERE ("id" = 2)
#
# The connection is Spinoff::SQLite (lib/spinoff/sqlite.rb), or any object with its
# interface: prepare(sql), exec(sql), last_insert_id, changes, and statements with
# reset, bind_*, step, column_count, column_name, column_type, int, float and text.
# Row values are Integer, Float, String or nil, keyed by column name.
require_relative "spinoff/version"
require_relative "spinoff/blob"
require_relative "spinoff/values"
require_relative "spinoff/file_write_lock"
require_relative "spinoff/shared_writer"
require_relative "spinoff/sqlite"
require_relative "spinoff/dialect"
require_relative "spinoff/schema"
require_relative "spinoff/migration"
require_relative "spinoff/query"
require_relative "spinoff/page"

module Spinoff
  NO_ARG = Object.new.freeze

  # A column in ORDER BY, ascending or descending.
  class Order
    attr_reader :column, :descending

    def initialize(column, descending)
      @column = column
      @descending = descending
    end

    def to_sql = descending ? "#{Spinoff.quote(column)} DESC" : Spinoff.quote(column)
  end

  # An SQL expression used as a value in insert and update, with its own ? binds:
  #   update(category: Spinoff.lit("trim(\"category\") || ?", "!"))
  # The SQL text is written in as is, so build it only from code, never from input.
  class Literal
    attr_reader :sql, :binds

    def initialize(sql, binds)
      @sql = sql
      @binds = binds
    end

    def as(name) = Spinoff.as(self, name)
  end

  def self.lit(sql, *binds) = Literal.new(sql, binds)

  # A value or condition built from columns, for where, update, insert and order:
  #   items.where(id: 1).update(stock: Spinoff[:stock] - 1)
  #   items.where((Spinoff[:price] > 100) & {kind: "pen"})
  # In an operation a Symbol is a column, a Hash a condition as where takes it, and anything
  # else a bound value. Ruby binds & and | tighter than >, so put comparisons in brackets.
  class Expression < Literal
    def +(other) = operation("+", other)
    def -(other) = operation("-", other)
    def *(other) = operation("*", other)
    def /(other) = operation("/", other)
    def >(other) = operation(">", other)
    def >=(other) = operation(">=", other)
    def <(other) = operation("<", other)
    def <=(other) = operation("<=", other)
    def &(other) = operation("AND", other)
    def |(other) = operation("OR", other)
    def filter(conditions) = Spinoff.filter(self, conditions)

    private

    def operation(operator, other)
      values = binds.dup
      right = Spinoff.term_sql(other, values)
      Expression.new("(#{sql} #{operator} #{right})", values)
    end
  end

  # The column as an Expression. Takes what select does: Spinoff[Spinoff.qualify(:items, :price)].
  def self.[](column) = Expression.new(quote(column), [])

  # CASE: the value of the first condition that holds, else default.
  #   Spinoff.case({{status: "sold"} => 0, (Spinoff[:price] > 100) => :price}, nil)
  def self.case(branches, default)
    raise ArgumentError, "Spinoff.case needs a condition" if branches.empty?

    binds = []
    sql = +"CASE"
    branches.each do |condition, value|
      test = term_sql(condition, binds)
      sql << " WHEN #{test} THEN #{term_sql(value, binds)}"
    end
    sql << " ELSE #{term_sql(default, binds)} END"
    Expression.new(sql, binds)
  end

  # value as another SQL type, written as the database spells it:
  #   items.select(Spinoff.cast(:price, :text).as(:price))
  #   Spinoff.case({{status: "sold"} => Spinoff.cast(1, :integer)}, nil)
  # Of a column it is an Identifier, for select and order; of anything else, an Expression.
  def self.cast(value, type)
    unless type.to_s.match?(/\A[a-z_][a-z0-9_ ]*(\(\d+(, ?\d+)?\))?\z/i)
      raise ArgumentError, "Spinoff.cast needs the name of an SQL type, got #{type.inspect}"
    end
    return Identifier.new("CAST(#{quote(value)} AS #{type})") if value.is_a?(Symbol) || value.is_a?(Identifier)

    binds = []
    Expression.new("CAST(#{term_sql(value, binds)} AS #{type})", binds)
  end

  # One operand of an Expression, its values added to binds.
  def self.term_sql(value, binds)
    case value
    when nil then "NULL"
    when Symbol, Identifier then quote(value)
    when Hash then condition_sql(value, binds)
    when Expression
      binds.concat(value.binds)
      value.sql
    when Literal then condition_sql(value, binds)
    else
      binds << value
      "?"
    end
  end

  # column LIKE pattern as a condition, with \\ escaping: where(Spinoff.like(:name, "pen%")).
  # column may be an SQL expression: Spinoff.like(Spinoff.lit("replace(\"reading\", '.', '')"), "ta%").
  # SQLite folds the case of ASCII letters only.
  def self.like(column, pattern)
    return Literal.new("#{column.sql} LIKE ? ESCAPE '\\'", column.binds + [pattern]) if column.is_a?(Literal)

    Literal.new("#{quote(column)} LIKE ? ESCAPE '\\'", [pattern])
  end

  # like, matching any case on both databases. It compares LOWER of each side, so an index for
  # it is on lower(column).
  def self.ilike(column, pattern)
    return Literal.new("LOWER(#{column.sql}) LIKE LOWER(?) ESCAPE '\\'", column.binds + [pattern]) if column.is_a?(Literal)

    Literal.new("LOWER(#{quote(column)}) LIKE LOWER(?) ESCAPE '\\'", [pattern])
  end

  # What a JSON column holds at path, as text on PostgreSQL and as its own type on SQLite. Keys
  # are names, or Integers into an array:
  #   items.where(Spinoff.json_at(:data, :address, :city) => "Kyiv")
  #   items.select(Spinoff.json_at(:data, :tags, 0).as(:tag))
  def self.json_at(column, *path)
    raise ArgumentError, "Spinoff.json_at needs a key" if path.empty?

    steps = path.map { |key| key.is_a?(Integer) ? key.to_s : "'#{key.to_s.gsub("'", "''")}'" }
    last = steps.pop
    Identifier.new("(#{([quote(column)] + steps).join(" -> ")} ->> #{last})")
  end

  # Whether a PostgreSQL array or jsonb column holds all of value (@>):
  #   items.where(Spinoff.contains(:tags, ["new"]))
  #   items.where(Spinoff.contains(:data, {kind: "pen"}))
  # A jsonb array takes Spinoff.json(["new"]). An index for it is index(:tags, using: :gin).
  def self.contains(column, value) = Literal.new("#{quote(column)} @> ?", [value])

  # text for use inside a like pattern, its own %, _ and \\ taken literally.
  def self.escape_like(text) = text.gsub(/[\\%_]/) { |char| "\\#{char}" }

  # A condition that holds when any of these does: where(Spinoff.or({id: 1}, Spinoff.lit("price > ?", 5))).
  # Each is a Hash, as where takes it, or a literal.
  def self.or(*conditions)
    raise ArgumentError, "Spinoff.or needs a condition" if conditions.empty?

    binds = []
    parts = conditions.map { |condition| condition_sql(condition, binds) }
    Literal.new(parts.join(" OR "), binds)
  end

  # The SQL of a Hash or literal condition in brackets, its values added to binds.
  def self.condition_sql(condition, binds)
    if condition.is_a?(Literal)
      binds.concat(condition.binds)
      return "(#{condition.sql})"
    end
    return "(1 = 1)" if condition.empty?

    parts = condition.map do |column, value|
      next table_condition_sql(column, value, binds) if value.is_a?(Hash)

      if column.is_a?(Literal)
        binds.concat(column.binds)
        next comparison_sql(column.sql, value, binds)
      end
      comparison_sql(quote(column), value, binds)
    end
    "(#{parts.join(" AND ")})"
  end

  def self.table_condition_sql(table, conditions, binds)
    return "(1 = 1)" if conditions.empty?

    prefix = "#{quote(table)}."
    parts = conditions.map do |column, value|
      comparison_sql("#{prefix}#{quote(column)}", value, binds)
    end
    "(#{parts.join(" AND ")})"
  end

  # {memberships: {user_id: 1}} with its columns qualified.
  def self.table_conditions(table, conditions)
    qualified = {}
    conditions.each { |column, value| qualified[qualify(table, column)] = value }
    qualified
  end

  # select's arguments with each {table => columns} Hash written out: a column, an
  # Array of them, :* for all, or {column => name} to rename.
  def self.expand_columns(list)
    return list unless list.any? { |item| item.is_a?(Hash) }

    list.flat_map { |item| item.is_a?(Hash) ? table_columns(item) : [item] }
  end

  def self.table_columns(tables)
    tables.flat_map do |table, columns|
      case columns
      when :* then [all_columns(table)]
      when Hash then columns.map { |column, name| as(qualify(table, column), name) }
      when Array then columns.map { |column| qualify(table, column) }
      else [qualify(table, columns)]
      end
    end
  end

  # order's arguments: columns, Order, Literal, direction Hashes ({placed_at: :desc}),
  # table-qualified direction Hashes ({orders: {placed_at: :desc}}), or {table => columns}.
  def self.expand_order(list)
    return list unless list.any? { |item| item.is_a?(Hash) }

    list.flat_map { |item| item.is_a?(Hash) ? order_hash_items(item) : [item] }
  end

  def self.order_direction(value)
    return :asc if value == :asc || (value.is_a?(String) && value.downcase == "asc")
    return :desc if value == :desc || (value.is_a?(String) && value.downcase == "desc")

    nil
  end

  def self.order_hash_items(hash)
    hash.flat_map do |key, value|
      dir = order_direction(value)
      if !dir.nil?
        [Order.new(key, dir == :desc)]
      elsif value.is_a?(Hash)
        value.map do |column, nested_dir|
          d = order_direction(nested_dir)
          raise ArgumentError, "unknown order direction: #{nested_dir.inspect}" if d.nil?

          Order.new(qualify(key, column), d == :desc)
        end
      elsif value.is_a?(Array)
        value.map { |column| qualify(key, column) }
      else
        [qualify(key, value)]
      end
    end
  end

  # name compared with one where value: nil, an Array, a Range, a Dataset, another column
  # (qualify(:posts, :id)), an expression or a plain value.
  def self.comparison_sql(name, value, binds)
    case value
    when nil then "#{name} IS NULL"
    when Array
      return "(1 = 0)" if value.empty?

      binds.concat(value)
      "#{name} IN (#{Array.new(value.size, "?").join(", ")})"
    when Range then range_sql(name, value, binds)
    when Dataset
      binds.concat(value.query_binds)
      "#{name} IN (#{value.select_sql})"
    when ListArg
      binds << value
      "#{name} #{LIST_SQL}"
    when Identifier then "#{name} = #{value.sql}"
    when Literal
      binds.concat(value.binds)
      "#{name} = (#{value.sql})"
    else
      binds << value
      "#{name} = ?"
    end
  end

  # a..b is BETWEEN, a...b is >= and <, and an open end drops that bound.
  def self.range_sql(name, range, binds)
    low = range.begin
    high = range.end
    if !low.nil? && !high.nil? && !range.exclude_end?
      binds << low
      binds << high
      return "#{name} BETWEEN ? AND ?"
    end
    bounds = []
    unless low.nil?
      bounds << "#{name} >= ?"
      binds << low
    end
    unless high.nil?
      bounds << (range.exclude_end? ? "#{name} < ?" : "#{name} <= ?")
      binds << high
    end
    bounds.empty? ? "#{name} IS NOT NULL" : bounds.join(" AND ")
  end

  # The value an upsert tried to insert into column, for insert_conflict(update:).
  def self.excluded(column) = Literal.new("excluded.#{quote(column)}", [])

  # What insert does when a row hits a unique constraint: nothing, or update.
  class Conflict
    attr_reader :target, :update, :update_where

    def initialize(target, update, update_where)
      @target = target
      @update = update
      @update_where = update_where
    end
  end

  # A Database on a new Spinoff::SQLite connection to path. readonly: true opens a file
  # that must exist and refuses writes, for another app's database.
  #
  # The other options are SQLite settings that every new connection starts without, so
  # pass them on each open (docs/connections.md). nil leaves SQLite's default:
  #
  #   Spinoff.sqlite("app.sqlite3", journal_mode: "wal", synchronous: "normal",
  #                  foreign_keys: true, busy_timeout: 2000)
  #
  # foreign_keys and busy_timeout (milliseconds) last for this connection only.
  # journal_mode is stored in the file ("wal" persists); synchronous is per connection.
  # Each is applied before anything else runs, then read back. Invalid options raise
  # ArgumentError before the file is opened. A setting SQLite does not apply (WAL on an
  # in-memory database) raises SQLiteError, and the connection is closed first.
  # journal_mode cannot be set on a read-only connection. statement_cache_size (default 256)
  # caps the prepared statements the connection keeps; Database#statement_cache_size= changes it.
  # write_lock is a Mutex (anything with lock and unlock) that the connections of one process
  # to this file share; see Database#transaction. :file makes a Spinoff::FileWriteLock for
  # this path instead, which also keeps the processes sharing the file in line; one is made
  # per path, so every connection in this process gets the same one.
  #
  # autocheckpoint is PRAGMA wal_autocheckpoint in pages: how long the write-ahead log grows
  # before a COMMIT on this connection stops to copy it back. Give the connections that serve
  # requests a high value and call Database#checkpoint from elsewhere, so no request pays for
  # that copy. 0 turns it off, and then nothing bounds the log if your checkpointer stops.
  #
  # cache_size (pages, or KiB when negative), mmap_size (bytes; SQLite may allow less) and temp_store
  # ("file" or "memory") are the PRAGMAs of those names. locking_mode: "exclusive" keeps the file's
  # lock once taken, for a database only this connection opens: every other one is refused.
  def self.sqlite(path, readonly: false, foreign_keys: nil, busy_timeout: nil, journal_mode: nil, synchronous: nil,
                  statement_cache_size: Database::STATEMENT_CACHE_SIZE, write_lock: nil, autocheckpoint: nil,
                  cache_size: nil, mmap_size: nil, temp_store: nil, locking_mode: nil)
    write_lock = file_write_lock(path) if write_lock == :file
    settings = ConnectionSettings.new(readonly, foreign_keys, busy_timeout, journal_mode, synchronous, autocheckpoint,
      cache_size, mmap_size, temp_store, locking_mode)
    Database.check_statement_cache_size(statement_cache_size)
    db = Database.new(SQLite.new(path, readonly:), Spinoff.sqlite_dialect, statement_cache_size:,
      write_lock:)
    begin
      settings.apply(db)
    rescue StandardError => e
      db.close
      raise e
    end
    db
  end

  FILE_WRITE_LOCKS = {} # path => FileWriteLock, so one process has one lock per file
  FILE_WRITE_LOCKS_GUARD = Mutex.new

  # The process's FileWriteLock for path, made on first use.
  def self.file_write_lock(path)
    key = path.to_s
    FILE_WRITE_LOCKS_GUARD.synchronize { FILE_WRITE_LOCKS[key] ||= FileWriteLock.new(key) }
  end

  # The per-connection options of Spinoff.sqlite, checked before the file is opened.
  class ConnectionSettings
    JOURNAL_MODES = %w[wal delete truncate persist memory off].freeze
    SYNCHRONOUS = %w[off normal full extra].freeze # PRAGMA synchronous reports the index
    TEMP_STORES = %w[default file memory].freeze # and so does PRAGMA temp_store
    LOCKING_MODES = %w[normal exclusive].freeze

    def initialize(readonly, foreign_keys, busy_timeout, journal_mode, synchronous, autocheckpoint = nil,
                   cache_size = nil, mmap_size = nil, temp_store = nil, locking_mode = nil)
      raise ArgumentError, "foreign_keys must be true, false or nil" unless foreign_keys.nil? || foreign_keys == true || foreign_keys == false
      unless busy_timeout.nil? || (busy_timeout.is_a?(Integer) && busy_timeout >= 0)
        raise ArgumentError, "busy_timeout must be a non-negative Integer of milliseconds"
      end
      unless journal_mode.nil? || JOURNAL_MODES.include?(journal_mode.to_s.downcase)
        raise ArgumentError, "journal_mode must be one of #{JOURNAL_MODES.join(", ")}"
      end
      unless synchronous.nil? || SYNCHRONOUS.include?(synchronous.to_s.downcase)
        raise ArgumentError, "synchronous must be one of #{SYNCHRONOUS.join(", ")}"
      end
      raise ArgumentError, "journal_mode cannot be set on a read-only connection" if readonly && !journal_mode.nil?
      unless autocheckpoint.nil? || (autocheckpoint.is_a?(Integer) && autocheckpoint >= 0)
        raise ArgumentError, "autocheckpoint must be a non-negative Integer of pages"
      end
      raise ArgumentError, "cache_size must be an Integer: pages, or KiB when negative" unless cache_size.nil? || cache_size.is_a?(Integer)
      raise ArgumentError, "mmap_size must be a non-negative Integer of bytes" unless mmap_size.nil? || (mmap_size.is_a?(Integer) && mmap_size >= 0)
      unless temp_store.nil? || TEMP_STORES.include?(temp_store.to_s.downcase)
        raise ArgumentError, "temp_store must be one of #{TEMP_STORES.join(", ")}"
      end
      unless locking_mode.nil? || LOCKING_MODES.include?(locking_mode.to_s.downcase)
        raise ArgumentError, "locking_mode must be one of #{LOCKING_MODES.join(", ")}"
      end

      @cache_size = cache_size
      @mmap_size = mmap_size
      @temp_store = temp_store.nil? ? "" : temp_store.to_s.downcase
      @locking_mode = locking_mode.nil? ? "" : locking_mode.to_s.downcase
      @autocheckpoint = autocheckpoint
      @foreign_keys = foreign_keys
      @busy_timeout = busy_timeout
      @journal_mode = journal_mode.nil? ? "" : journal_mode.to_s.downcase
      @synchronous = synchronous.nil? ? "" : synchronous.to_s.downcase
    end

    # Sets each option, then reads it back. The busy timeout goes first: the others can
    # need a lock (another process opening the same WAL file rebuilds its index under
    # one), and without the timeout they would fail at once instead of waiting.
    def apply(db)
      unless @busy_timeout.nil?
        db.run("PRAGMA busy_timeout = #{@busy_timeout}")
        actual = db.single_value("PRAGMA busy_timeout", [])
        mismatch("busy_timeout", @busy_timeout.to_s, actual.to_s) unless actual == @busy_timeout
      end
      unless @locking_mode.empty?
        actual = db.single_value("PRAGMA locking_mode = #{@locking_mode}", []).to_s.downcase
        mismatch("locking_mode", @locking_mode, actual) unless actual == @locking_mode
      end
      unless @journal_mode.empty?
        actual = db.single_value("PRAGMA journal_mode = #{@journal_mode}", []).to_s.downcase
        mismatch("journal_mode", @journal_mode, actual) unless actual == @journal_mode
      end
      unless @synchronous.empty?
        db.run("PRAGMA synchronous = #{@synchronous}")
        actual = db.single_value("PRAGMA synchronous", [])
        expected = SYNCHRONOUS.index(@synchronous)
        mismatch("synchronous", @synchronous, actual.to_s) unless actual == expected
      end
      unless @foreign_keys.nil?
        db.run("PRAGMA foreign_keys = #{@foreign_keys ? "ON" : "OFF"}")
        actual = db.single_value("PRAGMA foreign_keys", [])
        mismatch("foreign_keys", @foreign_keys.to_s, actual.to_s) unless actual == (@foreign_keys ? 1 : 0)
      end
      unless @autocheckpoint.nil?
        db.run("PRAGMA wal_autocheckpoint = #{@autocheckpoint}")
        actual = db.single_value("PRAGMA wal_autocheckpoint", [])
        mismatch("autocheckpoint", @autocheckpoint.to_s, actual.to_s) unless actual == @autocheckpoint
      end
      unless @cache_size.nil?
        db.run("PRAGMA cache_size = #{@cache_size}")
        actual = db.single_value("PRAGMA cache_size", [])
        mismatch("cache_size", @cache_size.to_s, actual.to_s) unless actual == @cache_size
      end
      unless @temp_store.empty?
        db.run("PRAGMA temp_store = #{@temp_store}")
        actual = db.single_value("PRAGMA temp_store", [])
        mismatch("temp_store", @temp_store, actual.to_s) unless actual == TEMP_STORES.index(@temp_store)
      end
      db.run("PRAGMA mmap_size = #{@mmap_size}") unless @mmap_size.nil? # a build's own limit may be lower
      nil
    end

    private

    def mismatch(name, expected, actual) = raise SQLiteError, "#{name} #{expected} was not applied: the connection reports #{actual}"
  end

  # A Time as it is stored: UTC, "2026-12-10 10:00:00.500000". This is the text Sequel writes
  # in a process whose zone is UTC, and it sorts in time order.
  def self.timestamp(time) = (time.utc? ? time : time.getutc).strftime("%Y-%m-%d %H:%M:%S.%6N")

  # The Time of a stored timestamp, in UTC, or nil for nil. The fraction may be missing.
  def self.time(text)
    return nil if text.nil?

    parts = text.match(/\A(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)(?:\.(\d{1,6}))?/)
    raise ArgumentError, "not a timestamp: #{text}" if parts.nil?

    micros = (parts[7] || "").ljust(6, "0").to_i
    Time.utc(parts[1].to_i, parts[2].to_i, parts[3].to_i, parts[4].to_i, parts[5].to_i, parts[6].to_i, micros)
  end

  def self.asc(column) = Order.new(column, false)
  def self.desc(column) = Order.new(column, true)

  # "name" with embedded double quotes doubled.
  def self.quote(name)
    return name.sql if name.is_a?(Identifier)
    raise ArgumentError, "not a column name: #{name.inspect}" if name.is_a?(Hash)
    raise ArgumentError, "an SQL literal is not a column here: #{name.sql}" if name.is_a?(Literal)

    s = name.to_s
    s.include?("\"") ? "\"#{s.gsub("\"", "\"\"")}\"" : "\"#{s}\""
  end

  # A column name already written as SQL: a qualified column, an alias or table.*.
  # Accepted wherever a column name is (select, order, where Hash keys, join conditions).
  class Identifier
    attr_reader :sql

    def initialize(sql) = @sql = sql

    def as(name) = Spinoff.as(self, name)
    def filter(conditions) = Spinoff.filter(self, conditions)
    def to_s = @sql

    def over(partition: nil, order: nil, frame: nil) = Spinoff.over(self, partition:, order:, frame:)
  end

  # A table as a Dataset keeps it: its name, or an Identifier such as qualify(:auth, :users).
  def self.table_name(table) = table.is_a?(Identifier) ? table : table.to_s

  # "table"."column"
  def self.qualify(table, column) = Identifier.new("#{quote(table)}.#{quote(column)}")

  # "table".*
  def self.all_columns(table) = Identifier.new("#{quote(table)}.*")

  # An SQL function over columns, for select, order and having:
  #   Spinoff.function(:count, :video_id), Spinoff.function(:min, :reviewed_at)
  #   Spinoff.function(:count) is count(*).
  # With an argument that isn't a column it is an Expression, a value for where and update:
  #   Spinoff.function(:max, Spinoff[:stock] - 1, 0)
  # A String argument names a column; a text value is Spinoff.lit("?", text).
  # max and min of several arguments are the greatest and least of them, on both databases (where
  # one is NULL, SQLite answers NULL and PostgreSQL passes over it).
  def self.function(name, *args)
    if args.size > 1
      name = "GREATEST" if name.to_s == "max" || name.to_s == "greatest"
      name = "LEAST" if name.to_s == "min" || name.to_s == "least"
    end
    return Identifier.new("#{name}(*)") if args.empty?
    if args.all? { |arg| arg.is_a?(Symbol) || arg.is_a?(String) || arg.is_a?(Identifier) }
      return Identifier.new("#{name}(#{args.map { |arg| quote(arg) }.join(", ")})")
    end

    binds = []
    list = args.map { |arg| arg.is_a?(String) ? quote(arg) : term_sql(arg, binds) }
    Expression.new("#{name}(#{list.join(", ")})", binds)
  end

  # An aggregate over the rows that meet conditions, for having and order:
  #   Spinoff.function(:count).filter(status: "sold")
  def self.filter(aggregate, conditions)
    binds = aggregate.is_a?(Literal) ? aggregate.binds.dup : []
    Expression.new("#{aggregate.sql} FILTER (WHERE #{condition_sql(conditions, binds)})", binds)
  end

  # column AS "name", for select. An expression keeps its values: as(Spinoff.lit("?", "Pen"), :kind).
  def self.as(column, name)
    return Literal.new("#{column.sql} AS #{quote(name)}", column.binds) if column.is_a?(Literal)

    Identifier.new("#{quote(column)} AS #{quote(name)}")
  end

  # A window expression:
  #   Spinoff.function(:row_number).over(partition: :kind, order: Spinoff.desc(:price))
  #   Spinoff.over(Spinoff.function(:sum, :price), order: :id, frame: :rows)
  def self.over(expression, partition: nil, order: nil, frame: nil)
    parts = []
    unless partition.nil?
      cols = partition.is_a?(Array) ? partition : [partition]
      parts << "PARTITION BY #{cols.map { |c| quote(c) }.join(", ")}" unless cols.empty?
    end
    unless order.nil?
      cols = order.is_a?(Array) ? order : [order]
      unless cols.empty?
        items = cols.map { |c| c.is_a?(Order) ? c.to_sql : quote(c) }
        parts << "ORDER BY #{items.join(", ")}"
      end
    end
    unless frame.nil?
      frame_sql =
        case frame
        when :all then "ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"
        when :rows then "ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW"
        when String then frame
        else raise ArgumentError, "unknown window frame: #{frame.inspect}"
        end
      parts << frame_sql
    end
    Identifier.new("#{quote(expression)} OVER (#{parts.join(" ")})")
  end

  # One ORDER BY term, keeping its base SQL, result-row key name (nil for literals), and direction.
  class OrderSpec
    attr_reader :sql, :key, :descending

    def initialize(sql, key, descending)
      @sql = sql
      @key = key
      @descending = descending
    end

    def to_sql = @descending ? "#{@sql} DESC" : @sql
    def invert = OrderSpec.new(@sql, @key, !@descending)
  end

  # A Common Table Expression attached to a Dataset via with / with_recursive.
  class CTE
    attr_reader :name, :columns, :sql, :binds, :recursive

    def initialize(name, columns, sql, binds, recursive)
      @name = name
      @columns = columns
      @sql = sql
      @binds = binds
      @recursive = recursive
    end

    def to_sql
      cols = @columns.empty? ? "" : " (#{@columns.join(", ")})"
      "#{Spinoff.quote(@name)}#{cols} AS (#{@sql})"
    end
  end

  # Optional rare dataset state (returning, compound FROM, CTEs, values in SELECT and JOIN) kept off hot datasets.
  class DatasetExtra
    attr_reader :returning, :from_sql, :from_binds, :ctes, :cte_binds, :lock, :select_binds, :join_binds

    def initialize(returning: nil, from_sql: nil, from_binds: [], ctes: [], cte_binds: [], lock: nil, select_binds: [], join_binds: [])
      @lock = lock
      @select_binds = select_binds
      @join_binds = join_binds
      @returning = returning
      @from_sql = from_sql
      @from_binds = from_binds
      @ctes = ctes
      @cte_binds = cte_binds
    end

    def with(returning: @returning, from_sql: @from_sql, from_binds: @from_binds, ctes: @ctes, cte_binds: @cte_binds,
             lock: @lock, select_binds: @select_binds, join_binds: @join_binds)
      DatasetExtra.new(returning:, from_sql:, from_binds:, ctes:, cte_binds:, lock:,
        select_binds:, join_binds:)
    end
  end

  # The unquoted result column name for a column reference (Symbol, String or Identifier), or nil
  # for an expression such as lower("name"), whose value is not in the row.
  def self.column_key(column)
    return column.to_s unless column.is_a?(Identifier)

    raw = column.sql
    return nil unless raw.end_with?("\"")

    i = raw.length - 2
    out = []
    while i >= 0
      ch = raw[i]
      if ch == "\""
        break unless i > 0 && raw[i - 1] == "\""

        out << "\""
        i -= 2

      else
        out << ch
        i -= 1
      end
    end
    out.reverse.join
  end

  # A value as an SQL literal, for Dataset#sql and logs. Queries themselves bind values.
  def self.literal(value)
    case value
    when nil then "NULL"
    when true then "1"
    when false then "0"
    when Integer, Float then value.to_s
    when Time then "'#{timestamp(value)}'"
    when Blob then "X'#{value.bytes.unpack1("H*")}'"
    when Literal then value.sql
    when Hash then "'#{json_text_of(value).gsub("'", "''")}'"
    else "'#{value.to_s.gsub("'", "''")}'"
    end
  end

  class Database
    MAX_STATEMENT_IDS = 1024
    # Prepared statements kept per connection by default. The least recently used one is
    # finalized when a new SQL text would pass the cap.
    STATEMENT_CACHE_SIZE = 256

    attr_reader :observer, :observer_errors, :dialect, :connection, :statement_cache_size

    def initialize(connection, dialect = Spinoff.sqlite_dialect, statement_cache_size: STATEMENT_CACHE_SIZE, write_lock: nil)
      @connection = connection
      @dialect = dialect
      @write_lock = write_lock
      @statement_cache_size = Database.check_statement_cache_size(statement_cache_size)
      @depth = 0
      @commit_hooks = []
      @rollback_hooks = []
      @statements = {}
      @statement_columns = {}
      @statement_col_maps = {}
      @last_sql = nil
      @leased = {} # SQL text whose cached statement a running query is still stepping
      @observer = nil
      @observer_errors = 0
      @observing = false
      @statement_ids = {}
      @statement_ops = {}
      @next_statement_id = 0
      @destroying_set = {}
    end

    attr_reader :destroying_set

    # :sqlite or :postgres.
    def database_type = @dialect.name.to_sym

    def in_transaction? = @depth > 0

    # Runs block after the outermost transaction commits. Outside a transaction it runs
    # immediately. Registered inside a savepoint, it is discarded if that savepoint rolls back
    # and promoted to the parent transaction if the savepoint releases.
    def after_commit(&block)
      raise ArgumentError, "after_commit requires a block" if block.nil?

      if @depth == 0
        yield
        return nil
      end
      slot = @depth - 1
      (@commit_hooks[slot] ||= []) << block
      nil
    end

    # Runs block after the enclosing transaction or savepoint rolls back. Outside a transaction
    # it does nothing. Registered inside a savepoint that releases, it is promoted to the parent
    # transaction and runs only if that parent later rolls back.
    def after_rollback(&block)
      raise ArgumentError, "after_rollback requires a block" if block.nil?
      return nil if @depth == 0

      slot = @depth - 1
      (@rollback_hooks[slot] ||= []) << block
      nil
    end

    # Raises ArgumentError unless size is a positive Integer.
    def self.check_statement_cache_size(size)
      return size if size.is_a?(Integer) && size > 0

      raise ArgumentError, "statement_cache_size must be a positive Integer"
    end

    # Changes the cap on cached statements, finalizing the least recently used ones over it.
    def statement_cache_size=(size)
      @statement_cache_size = Database.check_statement_cache_size(size)
      evict_statements
      size
    end

    # How many prepared statements this connection holds in its cache now.
    def cached_statement_count = @statements.size

    def clear_statements!(close_handles: true)
      keys = @statements.keys
      keys.each do |sql|
        next if @leased[sql]

        st = @statements.delete(sql)
        @statement_columns.delete(sql)
        @statement_col_maps.delete(sql)
        st.close if close_handles && st
      end
      @last_sql = nil
      nil
    end

    # Boot-time instrumentation observer (default nil). nil detaches; spans already open
    # finish on the observer that saw them start.
    def observer=(sink)
      @observer = sink
      notify_hello(sink) unless sink.nil? || @observing
      sink
    end

    # db[:items], or a table in another PostgreSQL schema: db[Spinoff.qualify(:auth, :users)].
    def [](table) = Dataset.new(self, Spinoff.table_name(table))

    # A table, its indexes and constraints without a migration, for scripts and tests:
    #   db.create_table(:items) { |t| t.primary_key :id; t.string :name, null: false }
    def create_table(name, &) = Schema.new(self).create_table(name, &)
    # create_table, for a table that may be there already: it creates what is missing of the table and its indexes.
    def create_table?(name, &) = Schema.new(self).create_table?(name, &)
    def drop_table(name) = Schema.new(self).drop_table(name)

    def add_index(table, columns, unique: false, name: nil, using: nil) = Schema.new(self).add_index(table, columns, unique:, name:, using:)

    # An Integer that changes when another connection commits, so what was read while it stays the
    # same is still current. Compare it, don't order it. Read it outside a transaction, and only
    # against the same connection's: Spinoff::DataVersion (require "spinoff/data_version") keeps one.
    # On PostgreSQL, commits elsewhere on the server and this connection's own change it too.
    def data_version = @dialect.data_version(self).to_i

    # Waits until no other transaction holds the lock called key, a name or an Integer, then
    # holds it until this one ends. For code that looks and then writes:
    #   db.transaction(immediate: true) { db.advisory_lock("signup"); ... }
    # SQLite has no such locks and one writer at a time, so there immediate: true does the work.
    def advisory_lock(key)
      raise ArgumentError, "advisory_lock needs a transaction, which holds it" unless in_transaction?

      @dialect.advisory_lock(self, key)
    end

    # Sends payload to the connections listening on channel, when the transaction commits
    # (PostgreSQL only).
    def notify(channel, payload = nil) = @dialect.notify(self, channel, payload)

    # Waits for a notification on one or more channels (PostgreSQL only) and returns the channel
    # it came on, or nil after timeout: seconds. The block is given the channel, the sender's
    # process id and the payload.
    #   db.listen(:jobs, loop: true) { |channel, pid, payload| run(payload) }
    # loop: true goes on until the block breaks; a loop: that responds to call is called after
    # each notification and each timeout, and ends it by returning :stop. The connection does
    # nothing else meanwhile, so give it its own. What is sent while nobody listens is lost.
    def listen(channels, timeout: nil, loop: false, &block) = @dialect.listen(self, channels, timeout, loop, block)

    # The version an app keeps in the file for itself (PRAGMA user_version), 0 at first. Migrator has its own table.
    # SQLite only, as are the foreign key methods below.
    def user_version = @dialect.user_version(self)

    def user_version=(version)
      @dialect.set_user_version(self, version)
    end

    # Runs the block without the checks of foreign keys, which rebuilding a table needs, and answers its value.
    # They are on again after it if they were before. SQLite cannot turn them off inside a transaction, so open
    # it in the block, and look at foreign_key_violations before it commits:
    #   db.without_foreign_keys do
    #     db.transaction(immediate: true) do
    #       ...
    #       raise "a row refers to nothing" if db.foreign_key_violations.any?
    #     end
    #   end
    def without_foreign_keys
      raise ArgumentError, "without_foreign_keys has no effect inside a transaction: open it in the block" if in_transaction?

      enforced = @dialect.foreign_keys?(self)
      begin
        @dialect.enforce_foreign_keys(self, false) if enforced
        yield
      ensure
        @dialect.enforce_foreign_keys(self, true) if enforced
      end
    end

    # The rows that refer to a row that is not there, each with "table", "rowid", "parent" and "fkid".
    def foreign_key_violations = @dialect.foreign_key_violations(self)

    # Runs SQL without rows (DDL, PRAGMA, several statements).
    def run(sql)
      @dialect.prepare_for_query(self)
      sink = active_observer
      if sink.nil?
        begin
          @connection.exec(sql)
          @statement_columns.clear
          @statement_col_maps.clear
          @dialect.on_run(self, sql)
        rescue Exception => e # rubocop:disable Lint/RescueException
          @dialect.after_error(self, e)
          raise e
        end
        return nil
      end
      key = sql.frozen? ? sql : sql.dup
      notify_query_start(sink, key, "unknown")
      outcome = "ok"
      begin
        @connection.exec(key)
        @statement_columns.clear
        @statement_col_maps.clear
        @dialect.on_run(self, key)
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        notify_query_finish(sink, -1, outcome)
      end
      nil
    end

    def table_exists?(name) = @dialect.table_exists?(self, name)

    # Runs the block in a transaction: COMMIT when it returns, ROLLBACK when it raises
    # anything, a Road halt (an Exception, not a StandardError) included.
    #
    # A transaction inside another is a savepoint: raising out of it undoes only its own
    # writes. immediate: true takes the write lock at once. Use it when the block reads and
    # then writes and several processes share the file: SQLite refuses to turn a read
    # transaction into a write one ("database is locked", whatever the busy timeout) after
    # another process wrote. rollback: true always rolls back, for tests.
    #
    # With a write_lock, an outermost immediate transaction holds it from BEGIN until COMMIT
    # or ROLLBACK, so the threads of a process that share it take turns: the next one begins
    # as soon as the last ends, instead of each waiting in SQLite's busy handler, which
    # retries on a timer. Savepoints don't take it again; other transactions don't take it.
    # It is free again before the after_commit blocks run.
    def transaction(immediate: false, rollback: false, isolation: nil)
      depth = @depth
      savepoint = "spinoff_#{depth}"
      sink = active_observer
      notify_transaction_start(sink, depth + 1) unless sink.nil?
      outcome = "error"
      lock = immediate && depth == 0 ? @write_lock : nil
      lock.lock unless lock.nil?
      begin
        @dialect.prepare_for_query(self) if depth == 0
        @connection.exec(depth > 0 ? "SAVEPOINT #{savepoint}" : @dialect.begin_sql(immediate, isolation))
      rescue Exception => e # rubocop:disable Lint/RescueException
        lock.unlock unless lock.nil?
        @dialect.after_error(self, e)
        notify_transaction_finish(sink, "error") unless sink.nil?
        raise e
      end
      @depth = depth + 1
      @commit_hooks << nil
      @rollback_hooks << nil
      open = true
      committing = false
      committed = false
      begin
        result = yield
        committing = true
        finish(depth, savepoint, rollback)
        committed = !rollback
        open = false
        outcome = rollback ? "rollback" : "ok"
        result
      rescue Exception => e # rubocop:disable Lint/RescueException
        undo(depth, savepoint)
        open = false
        outcome = committing ? "error" : "rollback"
        raise e
      ensure
        @depth = depth
        if open # left by return, break or throw
          begin
            finish_after_jump(depth, savepoint, rollback)
            committed = !rollback
            outcome = rollback ? "rollback" : "ok"
          ensure
            lock.unlock unless lock.nil?
            notify_transaction_finish(sink, outcome) unless sink.nil?
            run_transaction_hooks(depth, committed)
          end
        else
          lock.unlock unless lock.nil?
          notify_transaction_finish(sink, outcome) unless sink.nil?
          run_transaction_hooks(depth, committed)
        end
      end
    end

    # For Spinoff::SharedWriter, which keeps one transaction open while several threads take
    # turns in it. begin_shared opens it, end_shared commits or rolls it back, and
    # take_shared_hooks hands over what the turn just finished registered, so that each
    # thread runs its own hooks.
    def begin_shared
      sink = active_observer
      notify_transaction_start(sink, 1) unless sink.nil?
      begin
        @dialect.prepare_for_query(self)
        @connection.exec(@dialect.begin_sql(true, nil))
      rescue Exception => e # rubocop:disable Lint/RescueException
        @dialect.after_error(self, e)
        notify_transaction_finish(sink, "error") unless sink.nil?
        raise e
      end
      @depth = 1
      @commit_hooks << nil
      @rollback_hooks << nil
      nil
    end

    def end_shared(commit)
      outcome = "error"
      begin
        commit ? finish_after_jump(0, "", false) : undo(0, "")
        outcome = commit ? "ok" : "rollback"
      ensure
        @depth = 0
        @commit_hooks.pop
        @rollback_hooks.pop
        sink = active_observer
        notify_transaction_finish(sink, outcome) unless sink.nil?
      end
      nil
    end

    # False once SQLite has rolled the shared transaction back by itself (a full disk).
    def shared_open? = @connection.transaction_active?

    def take_shared_hooks
      hooks = [@commit_hooks[0] || [], @rollback_hooks[0] || []]
      @commit_hooks[0] = nil
      @rollback_hooks[0] = nil
      hooks
    end

    # Copies the write-ahead log back into the database and reclaims its space, outside any
    # request.
    #
    #   db.checkpoint                      # from a timer, a jobs process or a plain Thread
    #   db.checkpoint(truncate_above: 2048)
    #
    # In WAL mode SQLite checkpoints by itself inside whichever COMMIT crosses
    # wal_autocheckpoint pages (1,000 by default), so one unlucky writer pays for everyone's
    # cleanup. Open the connections that serve requests with a high autocheckpoint, or 0, and
    # call this from somewhere that is not answering a request.
    #
    # It always runs a PASSIVE checkpoint, which copies what it can while reads and writes go
    # on. That copies the frames but never shortens the file, and a copied log is only reused
    # from its start once a writer finds it fully copied, which under steady writes it never
    # does. So once the log is longer than truncate_above pages this follows up with a
    # TRUNCATE, which empties the file. TRUNCATE needs a moment with no other writer, so it
    # runs holding the connection's write_lock, and writers queue for it instead of retrying.
    # Without a write_lock it is tried anyway and gives up (SQLITE_BUSY) if a writer is in the
    # way, leaving the log for the next call.
    #
    # Returns the log's length in pages afterwards.
    #
    # One process should run this for a database file, on its own connection rather than one
    # serving requests: a statement left mid-row holds a read snapshot, and no checkpoint can
    # pass it.
    def checkpoint(truncate_above: 2048)
      raise ArgumentError, "truncate_above must be a non-negative Integer of pages" unless truncate_above.is_a?(Integer) && truncate_above >= 0

      pages = checkpoint_pages("PASSIVE")
      return pages if pages <= truncate_above

      lock = @write_lock
      return checkpoint_pages("TRUNCATE") if lock.nil?

      lock.lock
      begin
        checkpoint_pages("TRUNCATE")
      ensure
        lock.unlock
      end
    end

    # Finalizes the cached statements and closes the connection. Refused from inside a
    # query's row callback: the running query's statement would be finalized under it.
    def close
      raise @dialect.error_class, "close called while a query is running" unless @leased.empty?

      @statements.each_value { |st| st.close }
      @statements.clear
      @statement_columns.clear
      @statement_col_maps.clear
      @last_sql = nil
      @statement_ids.clear
      @statement_ops.clear
      @connection.close
      nil
    end

    # Each row of sql with binds, as an Array of its values in SELECT order.
    def each_values(sql, binds)
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      rows = 0
      outcome = "ok"
      begin
        while st.step
          rows += 1
          yield_row(sink, row_values(st)) { |values| yield values }
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, rows, outcome)
      end
      nil
    end

    # Each row of sql with binds, as a Hash keyed by column name.
    def each_row(sql, binds)
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      names = nil
      rows = 0
      outcome = "ok"
      begin
        while st.step
          names ||= cached_column_names(sql, st)
          rows += 1
          yield_row(sink, row_hash(st, names)) { |row| yield row }
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, rows, outcome) # also when the block raises: an open statement would hold its snapshot
      end
      nil
    end

    # Every row of sql with binds, in order, as an Array of Hashes keyed by column name
    # (each_row's rows); [] when there are none. Values bind as each_row binds them, never
    # into the SQL text. It holds the whole result in memory: use each_row to stream a
    # large one, and a dataset (db[:table].where(...).all) when the query fits one.
    def fetch_all(sql, binds = [])
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      names = nil
      rows = []
      outcome = "ok"
      begin
        while st.step
          names ||= cached_column_names(sql, st)
          rows << row_hash(st, names)
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, rows.length, outcome)
      end
      rows
    end

    # Like fetch_all, but transforms each row Hash through loader.load(row) in one pass,
    # avoiding an intermediate rows Array allocation (used by ModelDataset and ModelQuery).
    def fetch_all_into(sql, binds, loader)
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      names = nil
      results = []
      outcome = "ok"
      begin
        while st.step
          names ||= cached_column_names(sql, st)
          results << loader.load(row_hash(st, names))
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, results.length, outcome)
      end
      results
    end

    # Like fetch_all_into, but reads each row into a flat value Array paired with a shared
    # frozen {column_name => index} map and passes them to loader.load_values(values, col_map),
    # eliminating per-row Hash allocation for Spinoff::Model loads.
    def fetch_all_values_into(sql, binds, loader)
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      col_map = nil
      count = 0
      results = []
      outcome = "ok"
      dialect = @dialect
      begin
        while st.step
          if col_map.nil?
            col_map = cached_column_map(sql, st)
            count = st.column_count
          end
          values = Array.new(count)
          i = 0
          while i < count
            values[i] = dialect.read_value(st, i)
            i += 1
          end
          results << loader.load_values(values, col_map)
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, results.length, outcome)
      end
      results
    end

    # Every row of sql with binds, in order, as an Array of value Arrays. Used by Dataset
    # column readers so materializing reads emit one query span without per-row callback phases.
    def fetch_values(sql, binds = [])
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      rows = []
      outcome = "ok"
      begin
        rows << row_values(st) while st.step
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, rows.length, outcome)
      end
      rows
    end

    # The first column of the first row, or nil.
    def single_value(sql, binds)
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      rows = 0
      outcome = "ok"
      begin
        return nil unless st.step

        rows = 1
        value_at(st, 0)
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, rows, outcome) # also after an error: an unreset statement keeps its transaction open
      end
    end

    # Runs a statement without rows; returns the rows changed. Outside a transaction it holds
    # the write_lock, if there is one, as an immediate transaction does.
    def write(sql, binds)
      lock = @depth == 0 ? @write_lock : nil
      return write_statement(sql, binds) if lock.nil?

      lock.lock
      begin
        write_statement(sql, binds)
      ensure
        lock.unlock
      end
    end

    def last_insert_id = @dialect.last_insert_id(self).to_i

    # Makes the next generated id follow the highest one in table, after rows were inserted with
    # ids of their own. SQLite does this itself; PostgreSQL's sequence does not see them.
    def reset_primary_key_sequence(table) = @dialect.reset_primary_key_sequence(self, table)

    private

    # The log's length in pages after this checkpoint. A busy checkpoint (another writer was
    # in the way) is not an error: the next call tries again.
    def checkpoint_pages(mode)
      row = fetch_all("PRAGMA wal_checkpoint(#{mode})").first
      row.nil? ? 0 : row["log"].to_i
    end

    def write_statement(sql, binds)
      sql = sql.dup unless sql.frozen?
      sink = active_observer
      st = start_statement(sink, sql, binds)
      rows = -1
      outcome = "ok"
      begin
        st.step
        rows = @connection.changes
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        @dialect.after_error(self, e)
        raise e
      ensure
        finish_statement(sink, sql, st, rows, outcome) # also after an error: an unreset statement keeps its transaction open
      end
      rows
    end

    def active_observer
      sink = @observer
      return nil if sink.nil? || @observing

      sink
    end

    def cache_state(sql)
      return "temporary" if @leased[sql]

      @statements.key?(sql) ? "hit" : "miss"
    end

    def statement_id(sql)
      found = @statement_ids[sql]
      return found if found
      return 0 if @statement_ids.size >= MAX_STATEMENT_IDS

      @next_statement_id += 1
      @statement_ids[sql] = @next_statement_id
      @statement_ops[sql] = classify_operation(sql)
      @next_statement_id
    end

    def statement_operation(sql, id)
      return classify_operation(sql) if id == 0

      @statement_ops[sql]
    end

    def notify_hello(sink)
      @observing = true
      begin
        sink.hello("spinoff", "query,transaction,rows,phase")
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    def notify_query_start(sink, sql, cache)
      id = statement_id(sql)
      op = statement_operation(sql, id)
      @observing = true
      begin
        sink.query_start(id, op, cache, "")
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    def notify_query_finish(sink, rows, outcome)
      @observing = true
      begin
        sink.query_finish(rows, outcome)
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    def notify_phase_start(sink, name)
      @observing = true
      begin
        sink.phase_start(name)
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    def notify_phase_finish(sink, outcome)
      @observing = true
      begin
        sink.phase_finish(outcome)
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    def notify_transaction_start(sink, depth)
      @observing = true
      begin
        sink.transaction_start(depth, "")
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    def notify_transaction_finish(sink, outcome)
      @observing = true
      begin
        sink.transaction_finish(outcome)
      rescue StandardError
        @observer_errors += 1
      ensure
        @observing = false
      end
      nil
    end

    # Maps the leading SQL verb to the profiling contract's allowlist, skipping leading
    # whitespace, semicolons and SQL comments. Never exposes SQL text.
    def classify_operation(sql)
      i = skip_sql_trivia(sql, 0)
      word, next_i = sql_word_at(sql, i)
      return "other" if word.empty?

      case word
      when "select", "values" then "select"
      when "insert", "replace" then "insert"
      when "update" then "update"
      when "delete" then "delete"
      when "begin" then "begin"
      when "commit", "end" then "commit"
      when "rollback" then "rollback"
      when "savepoint", "release" then "savepoint"
      when "create", "alter", "drop" then "ddl"
      when "pragma" then "pragma"
      when "with" then classify_cte_operation(sql, next_i)
      else "other"
      end
    end

    def classify_cte_operation(sql, i)
      len = sql.bytesize
      depth = 0
      while i < len
        i = skip_sql_trivia(sql, i)
        break if i >= len

        b = sql.getbyte(i)
        if b == 40 # (
          depth += 1
          i += 1
        elsif b == 41 # )
          depth -= 1 if depth > 0
          i += 1
        elsif b == 39 || b == 34 || b == 96 # ', ", `
          quote = b
          i += 1
          while i < len
            if sql.getbyte(i) == quote
              i += 1
              break unless i < len && sql.getbyte(i) == quote
            end
            i += 1
          end
        elsif b == 91 # [
          i += 1
          i += 1 while i < len && sql.getbyte(i) != 93
          i += 1 if i < len
        elsif sql_letter?(b)
          word, i = sql_word_at(sql, i)
          if depth == 0
            case word
            when "select", "values" then return "select"
            when "insert", "replace" then return "insert"
            when "update" then return "update"
            when "delete" then return "delete"
            end
          end
        else
          i += 1
        end
      end
      "other"
    end

    def skip_sql_trivia(sql, i)
      len = sql.bytesize
      while i < len
        b = sql.getbyte(i)
        if b == 32 || b == 9 || b == 10 || b == 13 || b == 59 # space, \t, \n, \r, ;
          i += 1
        elsif b == 45 && i + 1 < len && sql.getbyte(i + 1) == 45 # --
          i += 2
          i += 1 while i < len && sql.getbyte(i) != 10
        elsif b == 47 && i + 1 < len && sql.getbyte(i + 1) == 42 # /*
          i += 2
          i += 1 while i + 1 < len && !(sql.getbyte(i) == 42 && sql.getbyte(i + 1) == 47)
          i = i + 1 < len ? i + 2 : len
        else
          break
        end
      end
      i
    end

    def sql_letter?(b) = (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95

    def sql_word_at(sql, i)
      len = sql.bytesize
      start = i
      i += 1 while i < len && sql_letter?(sql.getbyte(i))
      [sql.byteslice(start, i - start).downcase, i]
    end

    # A block left by return, break or throw commits (or rolls back with rollback: true),
    # as a normal end does. When that COMMIT fails, the transaction is undone as after an
    # error, so the connection is not left inside it.
    def finish_after_jump(depth, savepoint, rollback)
      finish(depth, savepoint, rollback)
    rescue Exception => e # rubocop:disable Lint/RescueException
      undo(depth, savepoint)
      raise e
    end

    def finish(depth, savepoint, rollback)
      return undo(depth, savepoint) if rollback

      @dialect.check_commit!(self) if depth == 0
      @connection.exec(depth > 0 ? "RELEASE #{savepoint}" : "COMMIT")
    rescue Exception => e # rubocop:disable Lint/RescueException
      @dialect.after_error(self, e)
      raise e
    end

    # SQLite may have rolled back by itself already (a full disk, a failed COMMIT), or a
    # PostgreSQL connection may already be lost: then there is nothing to undo, and the first
    # error is the one to raise.
    def undo(depth, savepoint)
      return nil unless @dialect.needs_rollback?(self, depth)

      @connection.exec(depth > 0 ? "ROLLBACK TO #{savepoint}; RELEASE #{savepoint}" : "ROLLBACK")
    rescue Error => e
      @dialect.after_error(self, e)
      nil
    end

    def run_transaction_hooks(depth, committed)
      commits = @commit_hooks.pop
      rollbacks = @rollback_hooks.pop
      if committed
        if depth > 0
          parent = depth - 1
          (@commit_hooks[parent] ||= []).concat(commits) if commits
          (@rollback_hooks[parent] ||= []).concat(rollbacks) if rollbacks
        elsif commits
          commits.each { |hook| hook.call }
        end
      elsif rollbacks
        rollbacks.each { |hook| hook.call }
      end
      nil
    end

    # Callers snapshot SQL before acquiring. A callback may edit the original String
    # before ensure releases the lease, which must still use the original cache key.
    # The statement for sql, reset and leased to the caller until release. The cached one
    # is used unless a query still running further up the stack holds it (a nested query
    # with the same SQL text, from a row callback): then a temporary statement, so the
    # outer cursor keeps its place. Every acquire is paired with release in an ensure.
    # The cache is least recently used first: a hit moves its entry to the end, and a miss
    # that passes statement_cache_size finalizes the oldest entries no query is stepping.
    def acquire(sql)
      @dialect.prepare_for_query(self)
      return @connection.prepare(@dialect.translate_sql(sql)) if @leased[sql]

      if sql == @last_sql
        st = @statements[sql]
        unless st.nil?
          @leased[sql] = true
          return st
        end
      end
      st = @statements.delete(sql)
      missed = st.nil?
      st = @connection.prepare(@dialect.translate_sql(sql)) if missed
      @statements[sql] = st
      @last_sql = sql
      @leased[sql] = true
      evict_statements if missed
      st
    end

    # Finalizes the least recently used cached statements until the cache fits its cap.
    # A leased statement (a query further up the stack still stepping it) is skipped, so
    # nested queries can hold the cache over the cap until they release.
    def evict_statements
      while @statements.size > @statement_cache_size
        victim = nil
        @statements.each_key do |sql|
          next if @leased[sql]

          victim = sql
          break
        end
        return nil if victim.nil?

        @last_sql = nil if victim == @last_sql
        @statement_columns.delete(victim)
        @statement_col_maps.delete(victim)
        @statements.delete(victim).close
      end
      nil
    end

    # Acquires sql's statement and binds it, opening a query span when sink is set.
    def start_statement(sink, sql, binds)
      notify_query_start(sink, sql, cache_state(sql)) unless sink.nil?
      st = nil
      begin
        st = acquire(sql)
        bind(st, binds)
      rescue Exception => e # rubocop:disable Lint/RescueException
        @dialect.after_error(self, e)
        finish_statement(sink, sql, st, -1, "error")
        raise e
      end
      st
    end

    # Releases st (nil when acquire failed) and closes the query span opened for it.
    def finish_statement(sink, sql, st, rows, outcome)
      release(sql, st) unless st.nil?
    ensure
      notify_query_finish(sink, outcome == "ok" ? rows : -1, outcome) unless sink.nil?
    end

    # Yields one row, inside a "row" phase when sink is set.
    def yield_row(sink, row)
      return yield(row) if sink.nil?

      outcome = "ok"
      notify_phase_start(sink, "row")
      begin
        yield row
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        notify_phase_finish(sink, outcome)
      end
    end

    def column_names(st)
      count = st.column_count
      names = Array.new(count)
      i = 0
      while i < count
        names[i] = st.column_name(i).freeze
        i += 1
      end
      names.freeze
    end

    def cached_column_names(sql, st)
      cached = @statement_columns[sql]
      return cached if !cached.nil? && cached.length == st.column_count

      names = column_names(st)
      @statement_columns[sql] = names if @statements[sql] == st
      names
    end

    def cached_column_map(sql, st)
      cached = @statement_col_maps[sql]
      return cached if !cached.nil? && cached.size == st.column_count

      names = cached_column_names(sql, st)
      map = {}
      i = 0
      n = names.length
      while i < n
        map[names[i]] = i
        i += 1
      end
      map.freeze
      @statement_col_maps[sql] = map if @statements[sql] == st
      map
    end

    def row_values(st)
      count = st.column_count
      values = Array.new(count)
      dialect = @dialect
      i = 0
      while i < count
        values[i] = dialect.read_value(st, i)
        i += 1
      end
      values
    end

    def row_hash(st, names)
      row = {}
      dialect = @dialect
      i = 0
      n = names.length
      while i < n
        row[names[i]] = dialect.read_value(st, i)
        i += 1
      end
      row
    end

    # Resets the cached statement and ends its lease, or finalizes a temporary one. A cache
    # that nested queries held over its cap shrinks back once their leases end.
    def release(sql, st)
      if @statements[sql] == st
        @leased.delete(sql)
        st.reset
        evict_statements if @statements.size > @statement_cache_size
      else
        st.close
      end
      nil
    end

    # The index is counted here, so it stays an Integer however binds is typed (sig/spinoff.rbs).
    def bind(st, binds)
      i = 0
      n = binds.length
      dialect = @dialect
      while i < n
        dialect.bind_value(st, i + 1, binds[i])
        i += 1
      end
      nil
    end

    def value_at(st, i) = @dialect.read_value(st, i)
  end

  # Returned by Dataset#where with no arguments: dataset.where.not(status: "draft").
  class WhereChain
    def initialize(dataset) = @dataset = dataset

    def not(conditions) = @dataset.exclude(conditions)
  end

  # A query on one table. Every method that narrows it returns a new Dataset.
  class Dataset
    attr_reader :table

    def initialize(db, table, columns = [], conditions = [], binds = [], orders = [], limit = nil, offset = nil,
                   conflict = nil, joins = [], last_table = nil, groups = [], having = [], having_binds = [],
                   order_binds = [], distinct = false, order_items = nil, extra = nil)
      @db = db
      @order_binds = order_binds
      @order_items = order_items
      @distinct = distinct
      @extra = extra
      @groups = groups
      @having = having
      @having_binds = having_binds
      @conflict = conflict
      @joins = joins
      @last_table = last_table || table
      @table = table
      @columns = columns
      @conditions = conditions
      @binds = binds
      @orders = orders
      @limit = limit
      @offset = offset
    end

    # where(id: 1, status: "active"), where(id: [1, 2]), where(note: nil),
    # where(price: 100..200), where(day: from...to), where(price: 100..),
    # where(id: tagged.select(:product_id)) is IN (SELECT ...),
    # where("price > ? AND price < ?", 100, 200), where(Spinoff.like(:name, "pen%")),
    # where(Spinoff.or({status: "sold"}, {price: 0})), or where.not(status: "draft").
    def where(conditions = NO_ARG, *args)
      return WhereChain.new(self) if conditions.equal?(NO_ARG) && args.empty?
      raise ArgumentError, "where condition cannot be nil" if conditions.nil?
      return where_sql(conditions, args) if conditions.is_a?(String)

      filtered(conditions, false)
    end

    # The negation of where for a Hash: exclude(a: 1, b: 2) is NOT (a = 1 AND b = 2).
    def exclude(conditions) = filtered(conditions, true)

    # Columns of joined tables are written by table:
    #   select(rooms: :*, memberships: [:unread_at], users: {name: :owner})
    # An expression may hold values, bound like any other:
    #   select(:id, Spinoff.case({{status: "sold"} => 0}, 1).as(:open))
    def select(*columns)
      binds = []
      list = Spinoff.expand_columns(columns).map do |column|
        next Spinoff.quote(column) unless column.is_a?(Literal)

        binds.concat(column.binds)
        column.sql
      end
      extra = binds.empty? && (@extra.nil? || @extra.select_binds.empty?) ? @extra : (@extra || DatasetExtra.new).with(select_binds: binds)
      Dataset.new(@db, @table, list, @conditions, @binds, @orders, @limit, @offset, @conflict, @joins, @last_table,
        @groups, @having, @having_binds, @order_binds, @distinct, @order_items, extra)
    end

    # Locks the rows it reads until the transaction ends, so no other can change or lock them:
    #   db.transaction { job = jobs.where(done: false).order(:id).for_update.skip_locked.first ... }
    # SQLite has one writer at a time and no row locks, so there these change nothing: use
    # transaction(immediate: true).
    def for_update = locked("FOR UPDATE")

    # Lets others read and share the rows but not change them.
    def for_share = locked("FOR SHARE")

    # After for_update or for_share: passes over rows another transaction has locked.
    def skip_locked = lock_option("SKIP LOCKED")

    # After for_update or for_share: raises DatabaseBusy at once instead of waiting.
    def nowait = lock_option("NOWAIT")

    # SELECT DISTINCT: select(:status).distinct.
    def distinct
      Dataset.new(@db, @table, @columns, @conditions, @binds, @orders, @limit, @offset, @conflict, @joins, @last_table,
        @groups, @having, @having_binds, @order_binds, true, @order_items, @extra)
    end

    # order(:name), order(:name, Spinoff.desc(:price)), order(placed_at: :desc),
    # order(orders: {placed_at: :desc}), order(rooms: :name),
    # order(Spinoff.lit("length(\"name\")")). Replaces any earlier order.
    def order(*columns)
      columns = Spinoff.expand_order(columns)
      binds = []
      orders = columns.map do |c|
        if c.is_a?(Literal)
          binds.concat(c.binds)
          c.sql
        else
          c.is_a?(Order) ? c.to_sql : Spinoff.quote(c)
        end
      end
      Dataset.new(@db, @table, @columns, @conditions, @binds, orders, @limit, @offset, @conflict, @joins, @last_table,
        @groups, @having, @having_binds, binds, @distinct, columns, @extra)
    end

    # Alias of order, for ActiveRecord-style call sites.
    def reorder(*columns) = order(*columns)

    # join(:users, id: :user_id) is INNER JOIN "users" ON ("users"."id" = "items"."user_id"):
    # each key is a column of the joined table, each value a column of the table joined
    # before it (or the dataset's own). Qualify columns the tables share:
    #   items.join(:users, id: :user_id).select(items: :*, users: {name: :owner})
    # A value may name an earlier table, {users: :id}, or be a number, true, false or ARG,
    # which binds: {seat: 0}. A Symbol or String is a column, so text is an expression:
    # {kind: Spinoff.lit("?", "Message")}. table_alias: names the joined table, as
    # join(:users, {id: :author_id}, table_alias: :author). options is a positional Hash, as
    # in Sequel, so that braceless conditions stay conditions.
    def join(table, conditions, options = {}) = joined("INNER JOIN", table, conditions, options)
    def left_join(table, conditions, options = {}) = joined("LEFT JOIN", table, conditions, options)

    # Internal fast path used by ModelDataset#joins with prebuilt frozen join SQL clauses.
    def append_joins(clauses, last_table, default_columns = nil, replacements = nil)
      cols = default_columns && @columns.empty? ? default_columns : @columns
      base_joins = replacements ? @joins.map { |j| replacements[j] || j } : @joins
      new_joins = clauses.empty? ? base_joins : base_joins + clauses
      Dataset.new(@db, @table, cols, @conditions, @binds, @orders, @limit, @offset, @conflict,
        new_joins, last_table, @groups, @having, @having_binds, @order_binds,
        @distinct, @order_items, @extra)
    end

    # reverse_order(:day, :id) is order(Spinoff.desc(:day), Spinoff.desc(:id)).
    def reverse_order(*columns)
      items = Spinoff.expand_columns(columns).map { |c| Spinoff.desc(c) }
      copy(orders: items.map { |c| c.to_sql }, order_binds: [], order_items: items)
    end

    # Combines this dataset with other using UNION (or UNION ALL with all: true).
    # The result is a chainable Dataset that accepts where, order, limit, offset and count.
    def union(other, all: false)
      op = all ? "UNION ALL" : "UNION"
      left_sql = compound_branch_sql
      right_sql = other.compound_branch_sql
      from_sql = "(#{left_sql} #{op} #{right_sql}) AS \"_spinoff_union\""
      extra = DatasetExtra.new(from_sql:, from_binds: query_binds + other.query_binds)
      Dataset.new(@db, @table, [], [], [], [], nil, nil, nil, [], "_spinoff_union", [], [], [], [], false, nil, extra)
    end

    # Attaches a Common Table Expression (WITH "name" AS (...)) to this dataset.
    def with(name, dataset, args: nil, recursive: false)
      cols = args ? args.map { |c| Spinoff.quote(c) } : []
      cte = CTE.new(name.to_s, cols, dataset.select_sql, dataset.query_binds, recursive)
      base = @extra || DatasetExtra.new
      copy(extra: base.with(ctes: base.ctes + [cte], cte_binds: base.cte_binds + cte.binds))
    end

    # Attaches a recursive CTE (WITH RECURSIVE "name" AS (nonrecursive UNION [ALL] recursive)).
    def with_recursive(name, nonrecursive, recursive, union_all: true, args: nil)
      cols = args ? args.map { |c| Spinoff.quote(c) } : []
      op = union_all ? "UNION ALL" : "UNION"
      sql = "#{nonrecursive.select_sql} #{op} #{recursive.select_sql}"
      binds = nonrecursive.query_binds + recursive.query_binds
      cte = CTE.new(name.to_s, cols, sql, binds, true)
      base = @extra || DatasetExtra.new
      copy(extra: base.with(ctes: base.ctes + [cte], cte_binds: base.cte_binds + binds))
    end

    # An EXISTS (SELECT ...) Literal for use in where(...) or exclude(...).
    def exists = Literal.new("EXISTS (#{select_sql})", query_binds.dup)

    # This query's one value as a column of another's select:
    #   likes = Spinoff.from(:likes).where(post_id: Spinoff.qualify(:posts, :id)).select(Spinoff.function(:count))
    #   posts.select(:id, likes.as(:like_count))
    def as(name)
      sql = "(#{select_sql}) AS #{Spinoff.quote(name)}"
      query_binds.empty? ? Identifier.new(sql) : Literal.new(sql, query_binds.dup)
    end

    def limit(count, offset = nil)
      Dataset.new(@db, @table, @columns, @conditions, @binds, @orders, count, offset || @offset, @conflict, @joins,
        @last_table, @groups, @having, @having_binds, @order_binds, @distinct, @order_items, @extra)
    end

    def offset(count)
      Dataset.new(@db, @table, @columns, @conditions, @binds, @orders, @limit, count, @conflict, @joins, @last_table,
        @groups, @having, @having_binds, @order_binds, @distinct, @order_items, @extra)
    end

    def all = db.fetch_all(select_sql, query_binds)

    def to_a = all

    def fetch_into(loader) = db.fetch_all_into(select_sql, query_binds, loader)

    def fetch_values_into(loader) = db.fetch_all_values_into(select_sql, query_binds, loader)

    def each(&)
      db.each_row(select_sql, query_binds, &)
      self
    end

    # Iterates through rows in keyset batches (WHERE key > last_key LIMIT rows_per_fetch),
    # never OFFSET. Requires an explicit column order (order(:id) or composite keys) with
    # non-null order column values present in the selected rows. The order must be unique: end
    # it with a key, as in order(:price, :id), or rows that tie across two batches are skipped.
    def paged_each(rows_per_fetch: 1000)
      paged_each_batch(rows_per_fetch:) do |batch|
        batch.each { |row| yield row }
      end
      self
    end

    # Yields each keyset batch as an Array of row Hashes (used by paged_each and ModelDataset).
    # tie_breakers are columns added to the end of the order unless it already has them.
    def paged_each_batch(rows_per_fetch: 1000, tie_breakers: [])
      raise ArgumentError, "rows_per_fetch must be positive" unless rows_per_fetch.is_a?(Integer) && rows_per_fetch > 0

      specs = build_order_specs
      raise ArgumentError, "paged_each requires an order" if specs.empty?
      raise ArgumentError, "paged_each cannot be used with limit or offset" if @limit || @offset

      specs.each do |spec|
        raise ArgumentError, "paged_each requires column orders, not SQL expressions" if spec.key.nil?
      end
      specs = with_tie_breakers(specs, tie_breakers)
      pages = copy(orders: specs.map { |spec| spec.to_sql }, order_items: specs)
      batch = pages.limit(rows_per_fetch).all
      until batch.empty?
        yield batch
        break if batch.length < rows_per_fetch

        batch = pages.after(batch.last).limit(rows_per_fetch).all
      end
      self
    end

    # One page of the list, numbered from 1, as a Spinoff::Page. It reads one row more than it
    # keeps, to know whether another page follows. High page numbers get slow, because the
    # database reads and drops every row before them: after stays fast. The order must be unique,
    # as in order(:price, :id), or rows that tie can move between pages.
    def page(number, per: 25)
      Page.check(number, per)
      Page.new(without_order, order_for_pages([]).limit(per + 1, (number - 1) * per).all, number, per)
    end

    # The same rows in no order, which is all that counting them needs.
    def without_order = copy(orders: [], order_binds: [], order_items: nil)

    # The SQL of each column in the order, for ModelDataset#after.
    def order_columns = build_order_specs.map { |spec| spec.sql }

    # The dataset with its order ended by these columns, for page and ModelDataset#page.
    def order_for_pages(tie_breakers)
      raise ArgumentError, "page cannot be used with limit or offset" if @limit || @offset

      specs = with_tie_breakers(build_order_specs, tie_breakers)
      raise ArgumentError, "page requires an order" if specs.empty?

      copy(orders: specs.map { |spec| spec.to_sql }, order_items: specs)
    end

    # The rows that come after a row in this order, found by its values and never by OFFSET:
    #   items.order(:id).after(120).limit(25).all
    #   items.order(Spinoff.desc(:price), :id).after(30, 120)  # a value for each column of the order
    #   items.order(Spinoff.desc(:price), :id).after(row)      # or a row that has them
    # The order must be unique: end it with a key. For the rows before one, reverse the order.
    def after(*values)
      specs = build_order_specs
      raise ArgumentError, "after requires an order" if specs.empty?
      raise ArgumentError, "after cannot be used with offset" if @offset
      raise ArgumentError, "after requires column orders, not SQL expressions" if specs.any? { |spec| spec.key.nil? }

      row = values[0]
      values = specs.map { |spec| row_value(row, spec.key) } if row.is_a?(Hash)
      if values.length != specs.length
        raise ArgumentError, "after takes a value for each column of the order (#{specs.map { |spec| spec.key }.join(", ")}), got #{values.length}"
      end

      specs.each_with_index do |spec, i|
        raise ArgumentError, "after cannot start from a NULL #{spec.key}" if values[i].nil?
      end
      where(after_condition(specs, values))
    end

    # The block's value for each row, in order.
    def map
      values = []
      each { |row| values << yield(row) }
      values
    end

    # The rows by one column's value: as_hash(:id) => {1 => {"id" => 1, ...}}. The last row wins.
    def as_hash(column)
      key = column.to_s
      rows = {}
      db.fetch_all(select_sql, query_binds).each { |row| rows[row[key]] = row }
      rows
    end

    # The rows grouped by one column's value, each group in order: what a one-to-many load needs.
    def to_hash_groups(column)
      key = column.to_s
      groups = {}
      db.fetch_all(select_sql, query_binds).each { |row| (groups[row[key]] ||= []) << row }
      groups
    end

    # The values of one column, in order: select_map(:id) => [1, 2, 3].
    def select_map(column) = fetch_selected([column]).map { |row| row[0] }

    # The values of several columns, an Array for each row: select_rows(:id, :name) =>
    # [[1, "Pen"], [2, "Ink"]]. Sequel's select_map([:id, :name]).
    def select_rows(*columns) = fetch_selected(columns)

    # ActiveRecord-style pluck: one column returns a flat Array, several return row Arrays.
    def pluck(*columns)
      raise ArgumentError, "pluck needs a column" if columns.empty?

      columns.length == 1 ? select_map(columns[0]) : select_rows(*columns)
    end

    # ActiveRecord-style pick: the first row's plucked value (or values Array), or nil.
    def pick(*columns)
      raise ArgumentError, "pick needs a column" if columns.empty?

      limit(1).pluck(*columns).first
    end

    # One column's values by another's: select_hash(:id, :name) => {1 => "Pen"}. The last row
    # wins.
    def select_hash(key, value)
      values = {}
      fetch_selected([key, value]).each { |row| values[row[0]] = row[1] }
      values
    end

    # One column's values by another's, all of them: select_hash_groups(:shelf_id, :name) =>
    # {1 => ["Pen", "Ink"]}.
    def select_hash_groups(key, value)
      groups = {}
      fetch_selected([key, value]).each { |row| (groups[row[0]] ||= []) << row[1] }
      groups
    end

    # The first row, or nil: first, first(slug: "pen").
    def first(conditions = nil)
      return where(conditions).first unless conditions.nil?

      db.fetch_all(limit(1).select_sql, query_binds).first
    end

    # The last row (or last count rows, in reverse order), inverting the dataset's order.
    # Requires an explicit order.
    def last(count = nil)
      inverted = invert_order
      count.nil? ? inverted.first : inverted.limit(count).all
    end

    # Returns a copy with every ORDER BY direction flipped; raises ArgumentError when unordered.
    def invert_order
      specs = build_order_specs
      raise ArgumentError, "last requires an order" if specs.empty?

      flipped = specs.map { |s| s.invert }
      copy(orders: flipped.map { |s| s.to_sql }, order_items: flipped)
    end

    def count = db.single_value("SELECT count(*) FROM (#{select_sql}) AS \"_spinoff\"", query_binds).to_i

    # The value of one column in the first row.
    def get(column)
      scope = select(column).limit(1)
      db.single_value(scope.select_sql, scope.query_binds)
    end

    # Aggregates over the rows this dataset selects: nil when there are none.
    def max(column) = aggregate("max", column)
    def min(column) = aggregate("min", column)
    def sum(column) = aggregate("sum", column)
    def avg(column) = aggregate("avg", column)

    # group(:day) is GROUP BY "day". having filters the groups, and takes what where does:
    #   having("count(*) > ?", 1), having(Spinoff.function(:count) => 2)
    def group(*columns) = copy(groups: Spinoff.expand_columns(columns).map { |c| Spinoff.quote(c) })

    def having(conditions, *args)
      return copy(having: @having + ["(#{conditions})"], having_binds: @having_binds + args) if conditions.is_a?(String)

      binds = []
      clause = Spinoff.condition_sql(conditions, binds)
      copy(having: @having + [clause], having_binds: @having_binds + binds)
    end

    # group_and_count(:day) selects each day and its row count as "count".
    def group_and_count(*columns) = group(*columns).select(*(columns + [Spinoff.as(Spinoff.function(:count), :count)]))

    def empty? = db.single_value(exists_sql, exists_binds).nil?
    def any? = !empty?
    def none? = empty?

    # The SQL that empty? and any? run: SELECT 1 ... LIMIT 1 on the dataset's own tables, or
    # around the whole query where its rows are not those of its WHERE (group, having, limit,
    # offset, union, CTE, a selected value, or a selected function, which may be an aggregate).
    def exists_sql
      return "SELECT 1 FROM (#{select_sql}) AS \"_spinoff\" LIMIT 1" unless plain_rows?

      "SELECT 1 FROM #{Spinoff.quote(@table)}#{@joins.join}#{where_clause} LIMIT 1"
    end

    # The values of exists_sql's placeholders.
    def exists_binds
      return query_binds unless plain_rows?

      @extra.nil? ? @binds : @extra.join_binds + @binds
    end

    # An upsert for the next insert (SQLite ON CONFLICT):
    #   insert_conflict                                   # DO NOTHING
    #   insert_conflict(target: [:user_id, :day], update: {notes: Spinoff.excluded(:notes)})
    #   insert_conflict(target: [:user_id, :term_id], update: {...},
    #                   update_where: Spinoff.lit("excluded.\"updated_at\" > \"items\".\"updated_at\""))
    def insert_conflict(target: [], update: {}, update_where: nil)
      raise ArgumentError, "insert_conflict(update:) needs a target" if target.empty? && !update.empty?

      copy(conflict: Conflict.new(target, update, update_where))
    end

    # Returns affected rows from insert, update or delete instead of a rowid or count:
    #   items.returning.insert(name: "Pen")                    # RETURNING *
    #   items.returning(:id, :name).insert(name: "Pen")        # RETURNING "id", "name"
    #   items.where(status: "draft").returning(:id).delete     # [{"id" => 1}, ...]
    # Pass a block to insert, update or delete to stream each row and return nil.
    # Requires SQLite 3.35 or later (or PostgreSQL).
    def returning(*columns)
      clause =
        if columns.empty?
          "*"
        else
          columns.map do |c|
            raise ArgumentError, "returning column cannot be nil" if c.nil?

            Spinoff.quote(c)
          end.join(", ")
        end
      base = @extra || DatasetExtra.new
      copy(extra: base.with(returning: clause))
    end

    # Inserts one row; returns its primary key / rowid, or nil when an insert_conflict skipped it.
    # After an upsert that updated instead, SQLite leaves last_insert_rowid as it was: use returning
    # (or query by the conflict key) to identify the row. When returning is set, returns the
    # matching rows as an Array of Hashes (or yields each row and returns nil when given a block).
    def insert(values, &)
      refuse_compound("insert")
      columns = values.keys.map { |k| Spinoff.quote(k) }
      binds = []
      marks = values.values.map { |v| value_sql(v, binds) }
      sql = "INSERT INTO #{Spinoff.quote(@table)} (#{columns.join(", ")}) VALUES (#{marks.join(", ")})"
      sql << conflict_sql(binds) if @conflict
      ret = @extra&.returning
      return returning_rows(sql, binds, ret, &) if ret

      db.dialect.insert(@db, @table, sql, binds)
    end

    # Inserts many rows from an Array of Hashes in one transaction, automatically splitting
    # batches at the dialect's bind limit (or slice:, whichever is smaller). Supports
    # insert_conflict and returning. Returns the total rows inserted (or returned rows when
    # returning is set, yielding each row and returning nil with a block).
    def multi_insert(hashes, slice: nil, &block)
      refuse_compound("multi_insert")
      ret = @extra&.returning
      if hashes.empty?
        return nil if ret && !block.nil?
        return [] if ret

        return 0
      end
      columns = []
      seen = {}
      hashes.each do |hash|
        hash.each_key do |k|
          name = k.to_s
          unless seen[name]
            seen[name] = true
            columns << name
          end
        end
      end
      rows = hashes.map do |hash|
        columns.map do |col|
          if hash.key?(col)
            hash[col]
          elsif hash.key?(col.to_sym)
            hash[col.to_sym]
          end
        end
      end
      import(columns, rows, slice:, &block)
    end

    # Inserts many rows given column names and an Array of value Arrays in one transaction,
    # splitting batches so each statement stays within the dialect's bind limit. Supports
    # insert_conflict and returning.
    def import(columns, values, slice: nil, &block)
      refuse_compound("import")
      raise ArgumentError, "import requires at least one column" if columns.empty?
      raise ArgumentError, "slice must be a positive Integer" unless slice.nil? || (slice.is_a?(Integer) && slice > 0)

      ret = @extra&.returning
      if values.empty?
        return nil if ret && !block.nil?
        return [] if ret

        return 0
      end
      quoted_cols = columns.map { |c| Spinoff.quote(c) }.join(", ")
      col_count = columns.length
      conflict_binds = []
      conflict_clause = @conflict ? conflict_sql(conflict_binds) : ""
      max_binds = db.dialect.max_bind_variables - conflict_binds.length
      raise ArgumentError, "too many conflict bind variables for dialect limit" if max_binds < 1

      prefix = "INSERT INTO #{Spinoff.quote(@table)} (#{quoted_cols}) VALUES "
      suffix = ret ? "#{conflict_clause} RETURNING #{ret}" : conflict_clause
      total = 0
      returned = ret && block.nil? ? [] : nil
      db.transaction do
        batch_tuples = []
        batch_binds = []
        values.each do |row|
          raise ArgumentError, "expected #{col_count} values, got #{row.length}" unless row.length == col_count

          row_binds = []
          marks = row.map { |v| value_sql(v, row_binds) }
          raise ArgumentError, "row requires #{row_binds.length} binds, exceeding dialect limit #{max_binds}" if row_binds.length > max_binds

          if !batch_tuples.empty? &&
             (batch_binds.length + row_binds.length > max_binds || (slice && batch_tuples.length >= slice))
            total += flush_import_batch(prefix, suffix, batch_tuples, batch_binds, conflict_binds, ret, returned, &block)
            batch_tuples = []
            batch_binds = []
          end
          batch_tuples << "(#{marks.join(", ")})"
          batch_binds.concat(row_binds)
        end
        total += flush_import_batch(prefix, suffix, batch_tuples, batch_binds, conflict_binds, ret, returned, &block) unless batch_tuples.empty?
      end
      return nil if ret && !block.nil?

      ret ? returned : total
    end

    # Updates the rows this dataset selects; returns how many changed, or the returned rows when
    # returning is set (yielding each row and returning nil when given a block).
    def update(values, &)
      refuse_compound("update")
      refuse_joined("update")
      refuse_limited("update")
      binds = []
      sets = values.map { |k, v| "#{Spinoff.quote(k)} = #{value_sql(v, binds)}" }
      sql = "UPDATE #{Spinoff.quote(@table)} SET #{sets.join(", ")}#{where_clause}"
      ret = @extra&.returning
      return returning_rows(sql, binds + @binds, ret, &) if ret

      db.write(sql, binds + @binds)
    end

    # Deletes the rows this dataset selects; returns how many, or the returned rows when
    # returning is set (yielding each row and returning nil when given a block).
    def delete(&)
      refuse_compound("delete")
      refuse_joined("delete")
      refuse_limited("delete")
      sql = "DELETE FROM #{Spinoff.quote(@table)}#{where_clause}"
      ret = @extra&.returning
      return returning_rows(sql, @binds, ret, &) if ret

      db.write(sql, @binds)
    end

    # The dataset as a Query, its SQL written once (lib/spinoff/query.rb). Values given as
    # Spinoff::ARG are taken when it runs.
    def query
      raise ArgumentError, "limit and offset are written into a query's SQL: give Integers" unless whole?(@limit) && whole?(@offset)

      Query.new(select_sql, query_binds, limit(1).select_sql, exists_sql, exists_binds)
    end

    # A query that answers with JSON text under root, written by the database: see JsonQuery.
    # Select the columns by name; an expression needs as(:name).
    def json_query(root)
      raise ArgumentError, "json_query needs its columns: call select first" if @columns.empty?

      names = @columns.map do |column|
        Spinoff.column_key(Identifier.new(column)) || raise(ArgumentError, "json_query needs a name for #{column}: use as")
      end
      raise ArgumentError, "json_query has two columns of one name: #{names.join(", ")}" unless names.uniq.size == names.size

      JsonQuery.new(query, names, root)
    end

    # The binds of the SELECT, in the order of its placeholders: CTE's, the columns', FROM's, the joins',
    # WHERE's, HAVING's, then ORDER BY's.
    def query_binds
      if @extra.nil?
        @having_binds.empty? && @order_binds.empty? ? @binds : @binds + @having_binds + @order_binds
      else
        @extra.cte_binds + @extra.select_binds + @extra.from_binds + @extra.join_binds + @binds + @having_binds + @order_binds
      end
    end

    # The SELECT with ? placeholders, as it is prepared.
    def select_sql
      from = (@extra && @extra.from_sql) || Spinoff.quote(@table)
      sql = "SELECT #{"DISTINCT " if @distinct}#{@columns.empty? ? "*" : @columns.join(", ")} FROM #{from}"
      sql = "#{cte_sql} #{sql}" if @extra && !@extra.ctes.empty?
      @joins.each { |join| sql << join }
      sql << where_clause
      sql << " GROUP BY #{@groups.join(", ")}" unless @groups.empty?
      sql << " HAVING #{@having.join(" AND ")}" unless @having.empty?
      sql << " ORDER BY #{@orders.join(", ")}" unless @orders.empty?
      sql << " LIMIT #{@limit}" if @limit
      sql << db.dialect.offset_without_limit_sql if @offset && !@limit
      sql << " OFFSET #{@offset}" if @offset
      if @extra && @extra.lock
        raise ArgumentError, "a row lock needs a connection: build it from db[:table]" if @db.nil?

        sql << db.dialect.lock_sql(@extra.lock)
      end
      sql
    end

    # SQL suitable as a branch of UNION / UNION ALL (wrapped when it carries ORDER BY, LIMIT or OFFSET).
    def compound_branch_sql
      has_ctes = !@extra.nil? && !@extra.ctes.empty?
      if @orders.empty? && @limit.nil? && @offset.nil? && !has_ctes
        select_sql
      else
        "SELECT * FROM (#{select_sql}) AS \"_spinoff_branch\""
      end
    end

    # The SELECT with its values written in as literals, for reading and logs.
    def sql
      i = -1
      binds = query_binds
      db.dialect.translate_sql(select_sql.gsub("?") { db.dialect.literal(binds[i += 1]) })
    end

    private

    def db = @db || raise(ArgumentError, "a dataset from Spinoff.from has no connection: run its query")

    def locked(clause)
      base = @extra || DatasetExtra.new
      copy(extra: base.with(lock: clause))
    end

    def lock_option(option)
      lock = @extra && @extra.lock
      raise ArgumentError, "#{option} comes after for_update or for_share" unless ["FOR UPDATE", "FOR SHARE"].include?(lock)

      locked("#{lock} #{option}")
    end

    def whole?(number) = number.nil? || number.is_a?(Integer)

    def plain_rows?
      return false unless @groups.empty? && @having.empty? && @limit.nil? && @offset.nil?
      return false if @extra && !(@extra.from_sql.nil? && @extra.ctes.empty? && @extra.select_binds.empty?)

      @columns.none? { |column| column.include?("(") }
    end

    def fetch_selected(columns)
      scope = select(*columns)
      db.fetch_values(scope.select_sql, scope.query_binds)
    end

    def aggregate(function, column)
      db.single_value("SELECT #{function}(#{Spinoff.quote(column)}) FROM (#{select_sql}) AS \"_spinoff\"", query_binds)
    end

    def conflict_sql(binds)
      conflict = @conflict
      target = conflict.target.empty? ? "" : " (#{conflict.target.map { |c| Spinoff.quote(c) }.join(", ")})"
      return " ON CONFLICT#{target} DO NOTHING" if conflict.update.empty?

      sets = conflict.update.map { |k, v| "#{Spinoff.quote(k)} = #{value_sql(own_columns(v), binds)}" }
      sql = " ON CONFLICT#{target} DO UPDATE SET #{sets.join(", ")}"
      guard = own_columns(conflict.update_where)
      if guard
        sql << " WHERE (#{guard.sql})"
        binds.concat(guard.binds)
      end
      sql
    end

    # An upsert's update sees two rows, the table's and excluded, and PostgreSQL asks which one a
    # column is of. In an expression it is the table's, as in any update.
    def own_columns(value)
      return value unless value.is_a?(Expression) && !value.sql.include?("SELECT ")

      table = Spinoff.quote(@table)
      sql = value.sql.gsub(/'(?:[^']|'')*'|(?:excluded\.)?(?:"(?:[^"]|"")*"\.)*"(?:[^"]|"")*"/) do |token|
        token.start_with?("'", "excluded.") || token.include?("\".\"") ? token : "#{table}.#{token}"
      end
      Expression.new(sql, value.binds)
    end

    def joined(kind, table, conditions, options)
      unless options.empty?
        unknown = options.keys - [:table_alias]
        raise ArgumentError, "unknown join option: #{unknown.first}" unless unknown.empty?
      end
      name = options[:table_alias] || table
      binds = []
      on = conditions.map do |column, other|
        joined_column = column.is_a?(Identifier) ? column.sql : Spinoff.qualify(name, column).sql
        "#{joined_column} = #{join_value_sql(other, binds)}"
      end
      target = options[:table_alias] ? "#{Spinoff.quote(table)} AS #{Spinoff.quote(name)}" : Spinoff.quote(table)
      join = " #{kind} #{target} ON (#{on.empty? ? "1 = 1" : on.join(" AND ")})"
      base = @extra
      base = (base || DatasetExtra.new).with(join_binds: (base ? base.join_binds : []) + binds) unless binds.empty?
      Dataset.new(@db, @table, @columns, @conditions, @binds, @orders, @limit, @offset, @conflict, @joins + [join],
        Spinoff.table_name(name), @groups, @having, @having_binds, @order_binds, @distinct, @order_items, base)
    end

    # The right side of a join condition: a column of the table before, an expression or a value.
    def join_value_sql(value, binds)
      case value
      when Identifier then value.sql
      when Literal
        binds.concat(value.binds)
        value.sql
      when Numeric, true, false, Arg
        binds << value
        "?"
      when Hash then value.map { |table, column| Spinoff.qualify(table, column).sql }.join
      else Spinoff.qualify(@last_table, value).sql
      end
    end

    def refuse_joined(action)
      raise ArgumentError, "#{action} on a joined dataset is not supported by SQLite" unless @joins.empty?
    end

    def refuse_limited(action)
      return if @limit.nil? && @offset.nil?

      raise ArgumentError,
        "#{action} with limit or offset is not supported: select the primary keys first (e.g. where(id: select_map(:id)).#{action})"
    end

    def refuse_compound(action)
      raise ArgumentError, "#{action} on a compound dataset is not supported" if @extra && !@extra.from_sql.nil?
    end

    def cte_sql
      ctes = @extra.ctes
      recursive = ctes.any? { |c| c.recursive }
      "WITH #{"RECURSIVE " if recursive}#{ctes.map { |c| c.to_sql }.join(", ")}"
    end

    def row_value(row, key)
      raise ArgumentError, "the order's column #{key} is missing from the row" unless row.key?(key)

      row[key]
    end

    # Adds these columns to the end of the order unless it has them.
    def with_tie_breakers(specs, names)
      names.each do |name|
        sql = Spinoff.qualify(@table, name).sql
        specs += [OrderSpec.new(sql, name, false)] unless specs.any? { |spec| spec.sql == sql }
      end
      specs
    end

    # In one direction the columns compare as a whole, which an index on them answers. Otherwise
    # the first column's own bound gives an index its place to start.
    def after_condition(specs, values)
      first = specs[0]
      if specs.all? { |spec| spec.descending == first.descending }
        columns = specs.map { |spec| spec.sql }.join(", ")
        marks = specs.map { |_spec| "?" }.join(", ")
        return Literal.new("(#{columns}) #{first.descending ? "<" : ">"} (#{marks})", values)
      end
      raise ArgumentError, "after takes ARG only when every column of the order goes the same way" if values.any? { |value| value.equal?(ARG) }

      binds = [values[0]]
      choices = specs.each_with_index.map do |spec, i|
        same = specs[0, i].map { |earlier| "#{earlier.sql} = ?" }
        binds.concat(values[0, i + 1])
        "(#{(same + ["#{spec.sql} #{spec.descending ? "<" : ">"} ?"]).join(" AND ")})"
      end
      Literal.new("#{first.sql} #{first.descending ? "<=" : ">="} ? AND (#{choices.join(" OR ")})", binds)
    end

    def build_order_specs
      return [] if @order_items.nil?

      @order_items.map do |c|
        if c.is_a?(OrderSpec)
          c
        elsif c.is_a?(Literal)
          OrderSpec.new(c.sql, nil, false)
        elsif c.is_a?(Order)
          OrderSpec.new(Spinoff.quote(c.column), Spinoff.column_key(c.column), c.descending)
        else
          OrderSpec.new(Spinoff.quote(c), Spinoff.column_key(c), false)
        end
      end
    end

    def flush_import_batch(prefix, suffix, tuples, batch_binds, conflict_binds, ret, returned, &block)
      sql = "#{prefix}#{tuples.join(", ")}#{suffix}"
      binds = conflict_binds.empty? ? batch_binds : batch_binds + conflict_binds
      if ret
        if block.nil?
          rows = db.fetch_all(sql, binds)
          returned.concat(rows)
          rows.length
        else
          db.each_row(sql, binds, &block)
          0
        end
      else
        db.write(sql, binds)
      end
    end

    # "?" with value added to binds, or a Literal's SQL with its binds.
    def value_sql(value, binds)
      unless value.is_a?(Literal)
        binds << value
        return "?"
      end
      binds.concat(value.binds)
      "(#{value.sql})"
    end

    def where_clause = @conditions.empty? ? "" : " WHERE #{@conditions.join(" AND ")}"

    def where_sql(fragment, args)
      next_binds = @binds.empty? ? args : @binds + args
      Dataset.new(@db, @table, @columns, @conditions + ["(#{fragment})"], next_binds, @orders, @limit, @offset,
        @conflict, @joins, @last_table, @groups, @having, @having_binds, @order_binds, @distinct,
        @order_items, @extra)
    end

    def filtered(conditions, negate)
      return self if conditions.is_a?(Hash) && conditions.empty?

      binds = []
      clause = Spinoff.condition_sql(conditions, binds)
      next_binds = @binds.empty? ? binds : @binds + binds
      Dataset.new(@db, @table, @columns, @conditions + [negate ? "NOT #{clause}" : clause], next_binds, @orders,
        @limit, @offset, @conflict, @joins, @last_table, @groups, @having, @having_binds, @order_binds,
        @distinct, @order_items, @extra)
    end

    def returning_rows(sql, binds, ret, &block)
      full_sql = "#{sql} RETURNING #{ret}"
      return db.fetch_all(full_sql, binds) if block.nil?

      db.each_row(full_sql, binds, &block)
      nil
    end

    def copy(columns: @columns, conditions: @conditions, binds: @binds, orders: @orders, limit: @limit, offset: @offset,
             conflict: @conflict, joins: @joins, last_table: @last_table, groups: @groups, having: @having,
             having_binds: @having_binds, order_binds: @order_binds, distinct: @distinct,
             order_items: @order_items, extra: @extra)
      Dataset.new(@db, @table, columns, conditions, binds, orders, limit, offset, conflict, joins, last_table,
        groups, having, having_binds, order_binds, distinct, order_items, extra)
    end
  end
end
