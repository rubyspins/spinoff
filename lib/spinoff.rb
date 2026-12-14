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
require_relative "spinoff/sqlite"
require_relative "spinoff/schema"
require_relative "spinoff/migration"

module Spinoff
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
  #   update(category: Spinoff.lit("coalesce(\"category\", ?)", "barre"))
  # The SQL text is written in as is, so build it only from code, never from input.
  class Literal
    attr_reader :sql, :binds

    def initialize(sql, binds)
      @sql = sql
      @binds = binds
    end
  end

  def self.lit(sql, *binds) = Literal.new(sql, binds)

  # Binary SQLite values are explicit so a binary-encoded HTTP String still binds as TEXT.
  class Blob
    attr_reader :bytes

    def initialize(bytes)
      @bytes = bytes.b
    end
  end

  def self.blob(bytes) = Blob.new(bytes)

  # column LIKE pattern as a condition, with \\ escaping: where(Spinoff.like(:name, "pen%")).
  # column may be an SQL expression: Spinoff.like(Spinoff.lit("replace(\"reading\", '.', '')"), "ta%").
  # SQLite folds the case of ASCII letters only.
  def self.like(column, pattern)
    return Literal.new("#{column.sql} LIKE ? ESCAPE '\\'", column.binds + [pattern]) if column.is_a?(Literal)
    Literal.new("#{quote(column)} LIKE ? ESCAPE '\\'", [pattern])
  end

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
    parts = condition.map { |column, value| comparison_sql(quote(column), value, binds) }
    parts.empty? ? "(1)" : "(#{parts.join(" AND ")})"
  end

  # name compared with one where value: nil, an Array, a Range, a Dataset or a plain value.
  def self.comparison_sql(name, value, binds)
    case value
    when nil then "#{name} IS NULL"
    when Array
      binds.concat(value)
      "#{name} IN (#{Array.new(value.size, "?").join(", ")})"
    when Range then range_sql(name, value, binds)
    when Dataset
      binds.concat(value.query_binds)
      "#{name} IN (#{value.select_sql})"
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
  # journal_mode cannot be set on a read-only connection.
  def self.sqlite(path, readonly: false, foreign_keys: nil, busy_timeout: nil, journal_mode: nil, synchronous: nil)
    settings = ConnectionSettings.new(readonly, foreign_keys, busy_timeout, journal_mode, synchronous)
    db = Database.new(SQLite.new(path, readonly: readonly))
    begin
      settings.apply(db)
    rescue StandardError => e
      db.close
      raise e
    end
    db
  end

  # The per-connection options of Spinoff.sqlite, checked before the file is opened.
  class ConnectionSettings
    JOURNAL_MODES = ["wal", "delete", "truncate", "persist", "memory", "off"].freeze
    SYNCHRONOUS = ["off", "normal", "full", "extra"].freeze # PRAGMA synchronous reports the index

    def initialize(readonly, foreign_keys, busy_timeout, journal_mode, synchronous)
      unless foreign_keys.nil? || foreign_keys == true || foreign_keys == false
        raise ArgumentError, "foreign_keys must be true, false or nil"
      end
      unless busy_timeout.nil? || (busy_timeout.is_a?(Integer) && busy_timeout >= 0)
        raise ArgumentError, "busy_timeout must be a non-negative Integer of milliseconds"
      end
      unless journal_mode.nil? || JOURNAL_MODES.include?(journal_mode.to_s.downcase)
        raise ArgumentError, "journal_mode must be one of #{JOURNAL_MODES.join(", ")}"
      end
      unless synchronous.nil? || SYNCHRONOUS.include?(synchronous.to_s.downcase)
        raise ArgumentError, "synchronous must be one of #{SYNCHRONOUS.join(", ")}"
      end
      if readonly && !journal_mode.nil?
        raise ArgumentError, "journal_mode cannot be set on a read-only connection"
      end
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
      nil
    end

    private

    def mismatch(name, expected, actual)
      raise SQLiteError, "#{name} #{expected} was not applied: the connection reports #{actual}"
    end
  end

  # A Time as it is stored: UTC, "2026-12-10 10:00:00.500000". This is the text Sequel writes
  # in a process whose zone is UTC, and it sorts in time order.
  def self.timestamp(time) = time.getutc.strftime("%Y-%m-%d %H:%M:%S.%6N")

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
    raise ArgumentError, "an SQL literal is not a column here: #{name.sql}" if name.is_a?(Literal)
    "\"#{name.to_s.gsub("\"", "\"\"")}\""
  end

  # A column name already written as SQL: a qualified column, an alias or table.*.
  # Accepted wherever a column name is (select, order, where Hash keys, join conditions).
  class Identifier
    attr_reader :sql

    def initialize(sql)
      @sql = sql
    end
  end

  # "table"."column"
  def self.qualify(table, column) = Identifier.new("#{quote(table)}.#{quote(column)}")

  # "table".*
  def self.all_columns(table) = Identifier.new("#{quote(table)}.*")

  # An SQL function over columns, for select, order and having:
  #   Spinoff.function(:count, :video_id), Spinoff.function(:min, :reviewed_at)
  #   Spinoff.function(:count) is count(*).
  def self.function(name, *columns)
    args = columns.empty? ? "*" : columns.map { |c| quote(c) }.join(", ")
    Identifier.new("#{name}(#{args})")
  end

  # column AS "name", for select.
  def self.as(column, name) = Identifier.new("#{quote(column)} AS #{quote(name)}")

  # A value as an SQL literal, for Dataset#sql and logs. Queries themselves bind values.
  def self.literal(value)
    case value
    when nil then "NULL"
    when true then "1"
    when false then "0"
    when Integer, Float then value.to_s
    when Time then "'#{timestamp(value)}'"
    when Blob then "X'#{value.bytes.unpack1("H*")}'"
    else "'#{value.to_s.gsub("'", "''")}'"
    end
  end

  class Database
    MAX_STATEMENT_IDS = 1024

    attr_reader :observer, :observer_errors

    def initialize(connection)
      @connection = connection
      @depth = 0
      @statements = {}
      @leased = {} # SQL text whose cached statement a running query is still stepping
      @observer = nil
      @observer_errors = 0
      @observing = false
      @statement_ids = {}
      @statement_ops = {}
      @next_statement_id = 0
    end

    # Boot-time instrumentation observer (default nil). nil detaches; spans already open
    # finish on the observer that saw them start.
    def observer=(sink)
      @observer = sink
      notify_hello(sink) unless sink.nil? || @observing
      sink
    end

    def [](table) = Dataset.new(self, table.to_s)

    # Runs SQL without rows (DDL, PRAGMA, several statements).
    def run(sql)
      sink = active_observer
      if sink.nil?
        @connection.exec(sql)
        return nil
      end
      key = sql.dup
      notify_query_start(sink, key, "unknown")
      outcome = "ok"
      begin
        @connection.exec(key)
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        notify_query_finish(sink, -1, outcome)
      end
      nil
    end

    def table_exists?(name)
      !single_value("SELECT 1 FROM sqlite_master WHERE type IN ('table', 'view') AND name = ?", [name.to_s]).nil?
    end

    # Runs the block in a transaction: COMMIT when it returns, ROLLBACK when it raises
    # anything, a Road halt (an Exception, not a StandardError) included.
    #
    # A transaction inside another is a savepoint: raising out of it undoes only its own
    # writes. immediate: true takes the write lock at once. Use it when the block reads and
    # then writes and several processes share the file: SQLite refuses to turn a read
    # transaction into a write one ("database is locked", whatever the busy timeout) after
    # another process wrote. rollback: true always rolls back, for tests.
    def transaction(immediate: false, rollback: false)
      depth = @depth
      savepoint = "spinoff_#{depth}"
      sink = active_observer
      notify_transaction_start(sink, depth + 1) unless sink.nil?
      outcome = "error"
      begin
        @connection.exec(depth > 0 ? "SAVEPOINT #{savepoint}" : immediate ? "BEGIN IMMEDIATE" : "BEGIN")
      rescue Exception => e # rubocop:disable Lint/RescueException
        notify_transaction_finish(sink, "error") unless sink.nil?
        raise e
      end
      @depth = depth + 1
      open = true
      committing = false
      begin
        result = yield
        committing = true
        finish(depth, savepoint, rollback)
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
            outcome = rollback ? "rollback" : "ok"
          ensure
            notify_transaction_finish(sink, outcome) unless sink.nil?
          end
        else
          notify_transaction_finish(sink, outcome) unless sink.nil?
        end
      end
    end

    # Finalizes the cached statements and closes the connection. Refused from inside a
    # query's row callback: the running query's statement would be finalized under it.
    def close
      raise SQLiteError, "close called while a query is running" unless @leased.empty?
      @statements.each_value { |st| st.close }
      @statements.clear
      @statement_ids.clear
      @statement_ops.clear
      @connection.close
      nil
    end

    # Each row of sql with binds, as an Array of its values in SELECT order.
    def each_values(sql, binds)
      sql = sql.dup
      sink = active_observer
      if sink.nil?
        st = acquire(sql)
        begin
          bind(st, binds)
          yield (0...st.column_count).map { |i| value_at(st, i) } while st.step
        ensure
          release(sql, st)
        end
        return nil
      end
      cache = cache_state(sql)
      notify_query_start(sink, sql, cache)
      st = nil
      rows = 0
      outcome = "ok"
      begin
        st = acquire(sql)
        bind(st, binds)
        while st.step
          values = (0...st.column_count).map { |i| value_at(st, i) }
          rows += 1
          row_outcome = "ok"
          notify_phase_start(sink, "row")
          begin
            yield values
          rescue Exception => e # rubocop:disable Lint/RescueException
            row_outcome = "error"
            raise e
          ensure
            notify_phase_finish(sink, row_outcome)
          end
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        begin
          release(sql, st) if st
        ensure
          notify_query_finish(sink, outcome == "ok" ? rows : -1, outcome)
        end
      end
      nil
    end

    # Each row of sql with binds, as a Hash keyed by column name.
    def each_row(sql, binds)
      sql = sql.dup
      sink = active_observer
      if sink.nil?
        st = acquire(sql)
        names = nil
        begin
          bind(st, binds)
          while st.step
            names ||= (0...st.column_count).map { |i| st.column_name(i) }
            row = {}
            names.each_with_index { |name, i| row[name] = value_at(st, i) }
            yield row
          end
        ensure
          release(sql, st) # also when the block raises: an open statement would hold its snapshot
        end
        return nil
      end
      cache = cache_state(sql)
      notify_query_start(sink, sql, cache)
      st = nil
      names = nil
      rows = 0
      outcome = "ok"
      begin
        st = acquire(sql)
        bind(st, binds)
        while st.step
          names ||= (0...st.column_count).map { |i| st.column_name(i) }
          row = {}
          names.each_with_index { |name, i| row[name] = value_at(st, i) }
          rows += 1
          row_outcome = "ok"
          notify_phase_start(sink, "row")
          begin
            yield row
          rescue Exception => e # rubocop:disable Lint/RescueException
            row_outcome = "error"
            raise e
          ensure
            notify_phase_finish(sink, row_outcome)
          end
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        begin
          release(sql, st) if st # also when the block raises: an open statement would hold its snapshot
        ensure
          notify_query_finish(sink, outcome == "ok" ? rows : -1, outcome)
        end
      end
      nil
    end

    # Every row of sql with binds, in order, as an Array of Hashes keyed by column name
    # (each_row's rows); [] when there are none. Values bind as each_row binds them, never
    # into the SQL text. It holds the whole result in memory: use each_row to stream a
    # large one, and a dataset (db[:table].where(...).all) when the query fits one.
    def fetch_all(sql, binds = [])
      sql = sql.dup
      sink = active_observer
      if sink.nil?
        rows = []
        st = acquire(sql)
        names = nil
        begin
          bind(st, binds)
          while st.step
            names ||= (0...st.column_count).map { |i| st.column_name(i) }
            row = {}
            names.each_with_index { |name, i| row[name] = value_at(st, i) }
            rows << row
          end
        ensure
          release(sql, st)
        end
        return rows
      end
      cache = cache_state(sql)
      notify_query_start(sink, sql, cache)
      st = nil
      names = nil
      rows = []
      outcome = "ok"
      begin
        st = acquire(sql)
        bind(st, binds)
        while st.step
          names ||= (0...st.column_count).map { |i| st.column_name(i) }
          row = {}
          names.each_with_index { |name, i| row[name] = value_at(st, i) }
          rows << row
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        begin
          release(sql, st) if st
        ensure
          notify_query_finish(sink, outcome == "ok" ? rows.length : -1, outcome)
        end
      end
      rows
    end

    # Every row of sql with binds, in order, as an Array of value Arrays. Used by Dataset
    # column readers so materializing reads emit one query span without per-row callback phases.
    def fetch_values(sql, binds = [])
      sql = sql.dup
      sink = active_observer
      if sink.nil?
        rows = []
        st = acquire(sql)
        begin
          bind(st, binds)
          rows << (0...st.column_count).map { |i| value_at(st, i) } while st.step
        ensure
          release(sql, st)
        end
        return rows
      end
      cache = cache_state(sql)
      notify_query_start(sink, sql, cache)
      st = nil
      rows = []
      outcome = "ok"
      begin
        st = acquire(sql)
        bind(st, binds)
        rows << (0...st.column_count).map { |i| value_at(st, i) } while st.step
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        begin
          release(sql, st) if st
        ensure
          notify_query_finish(sink, outcome == "ok" ? rows.length : -1, outcome)
        end
      end
      rows
    end

    # The first column of the first row, or nil.
    def single_value(sql, binds)
      sql = sql.dup
      sink = active_observer
      if sink.nil?
        st = acquire(sql)
        begin
          bind(st, binds)
          return st.step ? value_at(st, 0) : nil
        ensure
          release(sql, st) # also after an error: an unreset statement keeps its transaction open
        end
      end
      cache = cache_state(sql)
      notify_query_start(sink, sql, cache)
      st = nil
      rows = 0
      outcome = "ok"
      begin
        st = acquire(sql)
        bind(st, binds)
        if st.step
          rows = 1
          value_at(st, 0)
        else
          nil
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        begin
          release(sql, st) if st # also after an error: an unreset statement keeps its transaction open
        ensure
          notify_query_finish(sink, outcome == "ok" ? rows : -1, outcome)
        end
      end
    end

    # Runs a statement without rows; returns the rows changed.
    def write(sql, binds)
      sql = sql.dup
      sink = active_observer
      if sink.nil?
        st = acquire(sql)
        begin
          bind(st, binds)
          st.step
        ensure
          release(sql, st) # also after an error: an unreset statement keeps its transaction open
        end
        return @connection.changes
      end
      cache = cache_state(sql)
      notify_query_start(sink, sql, cache)
      st = nil
      rows = -1
      outcome = "ok"
      begin
        st = acquire(sql)
        bind(st, binds)
        st.step
        rows = @connection.changes
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = "error"
        raise e
      ensure
        begin
          release(sql, st) if st # also after an error: an unreset statement keeps its transaction open
        ensure
          notify_query_finish(sink, outcome == "ok" ? rows : -1, outcome)
        end
      end
      rows
    end

    def last_insert_id = @connection.last_insert_id

    private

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
          while i + 1 < len && !(sql.getbyte(i) == 42 && sql.getbyte(i + 1) == 47)
            i += 1
          end
          i = i + 1 < len ? i + 2 : len
        else
          break
        end
      end
      i
    end

    def sql_letter?(b)
      (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
    end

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
      @connection.exec(depth > 0 ? "RELEASE #{savepoint}" : "COMMIT")
    end

    # SQLite may have rolled back by itself already (a full disk, a failed COMMIT): then
    # there is nothing to undo, and the first error is the one to raise.
    def undo(depth, savepoint)
      @connection.exec(depth > 0 ? "ROLLBACK TO #{savepoint}; RELEASE #{savepoint}" : "ROLLBACK")
    rescue SQLiteError
      nil
    end

    # Callers snapshot SQL before acquiring. A callback may edit the original String
    # before ensure releases the lease, which must still use the original cache key.
    # The statement for sql, reset and leased to the caller until release. The cached one
    # is used unless a query still running further up the stack holds it (a nested query
    # with the same SQL text, from a row callback): then a temporary statement, so the
    # outer cursor keeps its place. Every acquire is paired with release in an ensure.
    def acquire(sql)
      return @connection.prepare(sql) if @leased[sql]
      st = (@statements[sql] ||= @connection.prepare(sql))
      st.reset
      @leased[sql] = true
      st
    end

    # Resets the cached statement and ends its lease, or finalizes a temporary one.
    def release(sql, st)
      if @statements[sql] == st
        @leased.delete(sql)
        st.reset
      else
        st.close
      end
      nil
    end

    def bind(st, binds)
      binds.each_with_index do |value, i|
        case value
        when nil then st.bind_null(i + 1)
        when true then st.bind_int(i + 1, 1)
        when false then st.bind_int(i + 1, 0)
        when Integer then st.bind_int(i + 1, value)
        when Float then st.bind_float(i + 1, value)
        when Time then st.bind_text(i + 1, Spinoff.timestamp(value))
        when Blob then st.bind_blob(i + 1, value.bytes)
        else st.bind_text(i + 1, value.to_s)
        end
      end
      nil
    end

    def value_at(st, i)
      case st.column_type(i)
      when SQLite::INTEGER then st.int(i)
      when SQLite::FLOAT then st.float(i)
      when SQLite::NULL then nil
      when SQLite::BLOB then st.blob(i)
      else st.text(i)
      end
    end
  end

  # A query on one table. Every method that narrows it returns a new Dataset.
  class Dataset
    attr_reader :table

    def initialize(db, table, columns = [], conditions = [], binds = [], orders = [], limit = nil, offset = nil,
                   conflict = nil, joins = [], last_table = nil, groups = [], having = [], having_binds = [],
                   order_binds = [], distinct = false)
      @db = db
      @order_binds = order_binds
      @distinct = distinct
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
    # where(Spinoff.or({status: "sold"}, {price: 0}))
    def where(conditions = nil, *args)
      return where_sql(conditions, args) if conditions.is_a?(String)
      filtered(conditions, false)
    end

    # The negation of where for a Hash: exclude(a: 1, b: 2) is NOT (a = 1 AND b = 2).
    def exclude(conditions) = filtered(conditions, true)

    def select(*columns) = copy(columns: columns.map { |c| Spinoff.quote(c) })

    # SELECT DISTINCT: select(:status).distinct.
    def distinct = copy(distinct: true)

    # order(:name), order(:name, Spinoff.desc(:price)), order(Spinoff.lit("length(\"name\")")).
    # Replaces any earlier order.
    def order(*columns)
      binds = []
      orders = columns.map do |c|
        if c.is_a?(Literal)
          binds.concat(c.binds)
          c.sql
        else
          c.is_a?(Order) ? c.to_sql : Spinoff.quote(c)
        end
      end
      copy(orders: orders, order_binds: binds)
    end

    # join(:users, id: :user_id) is INNER JOIN "users" ON ("users"."id" = "items"."user_id"):
    # each key is a column of the joined table, each value a column of the table joined
    # before it (or the dataset's own). Qualify columns the tables share:
    #   items.join(:users, id: :user_id).select(Spinoff.all_columns(:items), Spinoff.as(Spinoff.qualify(:users, :name), :owner))
    def join(table, conditions) = joined("INNER JOIN", table, conditions)
    def left_join(table, conditions) = joined("LEFT JOIN", table, conditions)

    # reverse_order(:day, :id) is order(Spinoff.desc(:day), Spinoff.desc(:id)).
    def reverse_order(*columns) = copy(orders: columns.map { |c| Spinoff.desc(c).to_sql }, order_binds: [])

    def limit(count, offset = nil) = copy(limit: count, offset: offset || @offset)
    def offset(count) = copy(offset: count)

    def all
      @db.fetch_all(select_sql, query_binds)
    end

    def each(&block)
      @db.each_row(select_sql, query_binds, &block)
      self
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
      @db.fetch_all(select_sql, query_binds).each { |row| rows[row[key]] = row }
      rows
    end

    # The rows grouped by one column's value, each group in order: what a one-to-many load needs.
    def to_hash_groups(column)
      key = column.to_s
      groups = {}
      @db.fetch_all(select_sql, query_binds).each { |row| (groups[row[key]] ||= []) << row }
      groups
    end

    # The values of one column, in order: select_map(:id) => [1, 2, 3].
    def select_map(column)
      fetch_selected([column]).map { |row| row[0] }
    end

    # The values of several columns, an Array for each row: select_rows(:id, :name) =>
    # [[1, "Pen"], [2, "Ink"]]. Sequel's select_map([:id, :name]).
    def select_rows(*columns)
      fetch_selected(columns)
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
      @db.fetch_all(limit(1).select_sql, query_binds).first
    end

    def count = @db.single_value("SELECT count(*) FROM (#{select_sql})", query_binds)

    # The value of one column in the first row.
    def get(column) = @db.single_value(select(column).limit(1).select_sql, query_binds)

    # Aggregates over the rows this dataset selects: nil when there are none.
    def max(column) = aggregate("max", column)
    def min(column) = aggregate("min", column)
    def sum(column) = aggregate("sum", column)

    # group(:day) is GROUP BY "day"; having("count(*) > ?", 1) filters the groups.
    def group(*columns) = copy(groups: columns.map { |c| Spinoff.quote(c) })

    def having(fragment, *args)
      copy(having: @having + ["(#{fragment})"], having_binds: @having_binds + args)
    end

    # group_and_count(:day) selects each day and its row count as "count".
    def group_and_count(*columns)
      group(*columns).select(*(columns + [Spinoff.as(Spinoff.function(:count), :count)]))
    end

    def empty? = @db.single_value("SELECT 1 FROM (#{select_sql}) LIMIT 1", query_binds).nil?
    def any? = !empty?
    def none? = empty?

    # An upsert for the next insert (SQLite ON CONFLICT):
    #   insert_conflict                                   # DO NOTHING
    #   insert_conflict(target: [:user_id, :day], update: {notes: Spinoff.excluded(:notes)})
    #   insert_conflict(target: [:user_id, :term_id], update: {...},
    #                   update_where: Spinoff.lit("excluded.\"updated_at\" > \"items\".\"updated_at\""))
    def insert_conflict(target: [], update: {}, update_where: nil)
      raise ArgumentError, "insert_conflict(update:) needs a target" if target.empty? && !update.empty?
      copy(conflict: Conflict.new(target, update, update_where))
    end

    # Inserts one row; returns its rowid, or nil when an insert_conflict skipped it. After an
    # upsert that updated instead, SQLite leaves last_insert_rowid as it was: query the row.
    def insert(values)
      columns = values.keys.map { |k| Spinoff.quote(k) }
      binds = []
      marks = values.values.map { |v| value_sql(v, binds) }
      sql = +"INSERT INTO #{Spinoff.quote(@table)} (#{columns.join(", ")}) VALUES (#{marks.join(", ")})"
      sql << conflict_sql(binds) if @conflict
      return nil if @db.write(sql, binds).zero?
      @db.last_insert_id
    end

    # Updates the rows this dataset selects; returns how many changed.
    def update(values)
      refuse_joined("update")
      binds = []
      sets = values.map { |k, v| "#{Spinoff.quote(k)} = #{value_sql(v, binds)}" }
      @db.write("UPDATE #{Spinoff.quote(@table)} SET #{sets.join(", ")}#{where_clause}", binds + @binds)
    end

    # Deletes the rows this dataset selects; returns how many.
    def delete
      refuse_joined("delete")
      @db.write("DELETE FROM #{Spinoff.quote(@table)}#{where_clause}", @binds)
    end

    # The binds of the SELECT: WHERE's, then HAVING's, then ORDER BY's.
    def query_binds = @having_binds.empty? && @order_binds.empty? ? @binds : @binds + @having_binds + @order_binds

    # The SELECT with ? placeholders, as it is prepared.
    def select_sql
      sql = +"SELECT #{"DISTINCT " if @distinct}#{@columns.empty? ? "*" : @columns.join(", ")} FROM #{Spinoff.quote(@table)}"
      @joins.each { |join| sql << join }
      sql << where_clause
      sql << " GROUP BY #{@groups.join(", ")}" unless @groups.empty?
      sql << " HAVING #{@having.join(" AND ")}" unless @having.empty?
      sql << " ORDER BY #{@orders.join(", ")}" unless @orders.empty?
      sql << " LIMIT #{@limit}" if @limit
      sql << " LIMIT -1" if @offset && !@limit
      sql << " OFFSET #{@offset}" if @offset
      sql
    end

    # The SELECT with its values written in as literals, for reading and logs.
    def sql
      i = -1
      binds = query_binds
      select_sql.gsub("?") { Spinoff.literal(binds[i += 1]) }
    end

    private

    def fetch_selected(columns)
      scope = select(*columns)
      @db.fetch_values(scope.select_sql, scope.query_binds)
    end

    def aggregate(function, column)
      @db.single_value("SELECT #{function}(#{Spinoff.quote(column)}) FROM (#{select_sql})", query_binds)
    end

    def conflict_sql(binds)
      conflict = @conflict
      target = conflict.target.empty? ? "" : " (#{conflict.target.map { |c| Spinoff.quote(c) }.join(", ")})"
      return " ON CONFLICT#{target} DO NOTHING" if conflict.update.empty?
      sets = conflict.update.map { |k, v| "#{Spinoff.quote(k)} = #{value_sql(v, binds)}" }
      sql = +" ON CONFLICT#{target} DO UPDATE SET #{sets.join(", ")}"
      guard = conflict.update_where
      if guard
        sql << " WHERE (#{guard.sql})"
        binds.concat(guard.binds)
      end
      sql
    end

    def joined(kind, table, conditions)
      on = conditions.map do |column, other|
        joined_column = column.is_a?(Identifier) ? column.sql : Spinoff.qualify(table, column).sql
        other_column = other.is_a?(Identifier) ? other.sql : Spinoff.qualify(@last_table, other).sql
        "#{joined_column} = #{other_column}"
      end
      join = " #{kind} #{Spinoff.quote(table)} ON (#{on.join(" AND ")})"
      copy(joins: @joins + [join], last_table: table.to_s)
    end

    def refuse_joined(action)
      raise ArgumentError, "#{action} on a joined dataset is not supported by SQLite" unless @joins.empty?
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
      copy(conditions: @conditions + ["(#{fragment})"], binds: @binds + args)
    end

    def filtered(conditions, negate)
      return self if conditions.is_a?(Hash) && conditions.empty?
      binds = []
      clause = Spinoff.condition_sql(conditions, binds)
      copy(conditions: @conditions + [negate ? "NOT #{clause}" : clause], binds: @binds + binds)
    end

    def copy(columns: @columns, conditions: @conditions, binds: @binds, orders: @orders, limit: @limit, offset: @offset,
             conflict: @conflict, joins: @joins, last_table: @last_table, groups: @groups, having: @having,
             having_binds: @having_binds, order_binds: @order_binds, distinct: @distinct)
      Dataset.new(@db, @table, columns, conditions, binds, orders, limit, offset, conflict, joins, last_table,
                  groups, having, having_binds, order_binds, distinct)
    end
  end
end
