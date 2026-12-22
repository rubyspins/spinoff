# A query built once and run many times. A Dataset copies itself and writes its SQL again on
# every where, and holds one connection; a Query keeps the SQL text of each way to read it,
# takes the connection and the values when it runs, and so can be a constant shared by
# threads that each have their own connection:
#
#   MEMBER = Spinoff.from(:memberships).where(room_id: Spinoff::ARG, user_id: Spinoff::ARG).query
#   MEMBER.any?(db, room_id, user_id)
#
# It is a plain class of plain methods, with nothing for Spinel to refuse.
module Spinoff
  # The class of ARG.
  class Arg
  end

  # A value a Query is given when it runs, in the order the placeholders come in the SQL.
  ARG = Arg.new

  # The class of LIST.
  class ListArg < Arg
  end

  # An Array a Query is given when it runs, of any length, bound as one value:
  #   NAMED = Spinoff.from(:users).where(id: Spinoff::LIST).query
  #   NAMED.all(db, [1, 2, 3])
  LIST = ListArg.new

  # How a condition on a LIST is written. PostgreSQL's dialect writes it its own way.
  LIST_SQL = "IN (SELECT value FROM json_each(?))"

  # A dataset on no connection, to build a Query from. It reads nothing itself.
  def self.from(table) = Dataset.new(nil, Spinoff.table_name(table))

  # Made by Dataset#query.
  class Query
    # The SELECT that all, each, select_map and select_rows run.
    attr_reader :sql

    def initialize(sql, binds, first_sql, exists_sql, exists_binds)
      @sql = sql.freeze
      @binds = binds.dup.freeze
      @first_sql = first_sql.freeze
      @exists_sql = exists_sql.freeze
      @exists_binds = exists_binds.dup.freeze
      @count_sql = "SELECT count(*) FROM (#{sql}) AS \"_spinoff\"".freeze
      @arity = 0
      @lists = false
      binds.each do |bind|
        @arity += 1 if bind.is_a?(Arg)
        @lists = true if bind.is_a?(ListArg)
      end
    end

    def all(db, *values) = db.fetch_all(written(db, @sql), bound(db, @binds, values))

    def each(db, *values, &block)
      db.each_row(written(db, @sql), bound(db, @binds, values), &block)
      self
    end

    # The first row, or nil.
    def first(db, *values) = db.fetch_all(written(db, @first_sql), bound(db, @binds, values)).first

    # The first column of the first row, or nil: select one column.
    def get(db, *values) = db.single_value(written(db, @first_sql), bound(db, @binds, values))

    # The first column of every row.
    def select_map(db, *values) = db.fetch_values(written(db, @sql), bound(db, @binds, values)).map { |row| row[0] }

    # Every row as an Array of its values.
    def select_rows(db, *values) = db.fetch_values(written(db, @sql), bound(db, @binds, values))

    def count(db, *values) = db.single_value(written(db, @count_sql), bound(db, @binds, values)).to_i

    def empty?(db, *values) = db.single_value(written(db, @exists_sql), bound(db, @exists_binds, values)).nil?
    def any?(db, *values) = !db.single_value(written(db, @exists_sql), bound(db, @exists_binds, values)).nil?

    private

    def written(db, sql) = @lists ? db.dialect.list_sql(sql) : sql

    # template with each ARG and LIST replaced by the next of values. exists_binds is the start of
    # binds (an order's values are not in it), so both take the same values.
    def bound(db, template, values)
      raise ArgumentError, "the query takes #{@arity} values, got #{values.size}" unless values.size == @arity
      return values if !@lists && template.size == @arity && @binds.size == @arity
      used = -1
      template.map do |bind|
        next bind unless bind.is_a?(Arg)
        value = values[used += 1]
        bind.is_a?(ListArg) ? db.dialect.list_value(value) : value
      end
    end
  end
end
