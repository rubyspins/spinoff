# frozen_string_literal: true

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
  # The class of ARG. Implements <=> so ranges like Spinoff::ARG.. and ..Spinoff::ARG work.
  class Arg
    def <=>(_other) = 0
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
      @arg_positions = []
      @exists_arg_positions = []
      binds.each_with_index do |bind, i|
        if bind.is_a?(Arg)
          @arity += 1
          @arg_positions << i
        end
        @lists = true if bind.is_a?(ListArg)
      end
      exists_binds.each_with_index do |bind, i|
        @exists_arg_positions << i if bind.is_a?(Arg)
      end
      @arg_positions.freeze
      @exists_arg_positions.freeze
    end

    def all(db, *values) = db.fetch_all(written(db, @sql), bound(db, @binds, @arg_positions, values))

    def each(db, *values, &)
      db.each_row(written(db, @sql), bound(db, @binds, @arg_positions, values), &)
      self
    end

    # The first row, or nil.
    def first(db, *values) = db.fetch_all(written(db, @first_sql), bound(db, @binds, @arg_positions, values)).first

    # The first column of the first row, or nil: select one column.
    def get(db, *values) = db.single_value(written(db, @first_sql), bound(db, @binds, @arg_positions, values))

    # The first column of every row.
    def select_map(db, *values) = db.fetch_values(written(db, @sql), bound(db, @binds, @arg_positions, values)).map { |row| row[0] }

    # Every row as an Array of its values.
    def select_rows(db, *values) = db.fetch_values(written(db, @sql), bound(db, @binds, @arg_positions, values))

    def count(db, *values) = db.single_value(written(db, @count_sql), bound(db, @binds, @arg_positions, values)).to_i

    def empty?(db, *values) = db.single_value(written(db, @exists_sql), bound(db, @exists_binds, @exists_arg_positions, values)).nil?
    def any?(db, *values) = !db.single_value(written(db, @exists_sql), bound(db, @exists_binds, @exists_arg_positions, values)).nil?

    # What a JsonQuery or ModelQuery needs to run the same SELECT.
    attr_reader :first_sql

    def values_for(db, values) = bound(db, @binds, @arg_positions, values)
    def written(db, sql) = @lists ? db.dialect.list_sql(sql) : sql

    private

    # template with each ARG and LIST replaced by the next of values. exists_binds is the start of
    # binds (an order's values are not in it), so both take the same values.
    def bound(db, template, positions, values)
      raise ArgumentError, "the query takes #{@arity} values, got #{values.size}" unless values.size == @arity
      return template if @arity == 0
      return values if !@lists && template.size == @arity && @binds.size == @arity

      out = template.dup
      i = 0
      n = positions.length
      if @lists
        while i < n
          pos = positions[i]
          val = values[i]
          out[pos] = template[pos].is_a?(ListArg) ? db.dialect.list_value(val) : val
          i += 1
        end
      else
        while i < n
          out[positions[i]] = values[i]
          i += 1
        end
      end
      out
    end
  end

  # A query whose answer is JSON text the database writes, so no Ruby object is made for a row:
  #
  #   POSTS = Spinoff.from(:posts).select(:id, :body).order(:id).json_query("posts")
  #   POSTS.all(db)     # => {"posts":[{"id":1,"body":"Hi"}]}
  #   POSTS.first(db)   # => {"posts":{"id":1,"body":"Hi"}}, or nil without a row
  #
  # Keys are the selected columns, in order. Made by Dataset#json_query.
  class JsonQuery
    # The two statements as one dialect writes them.
    class Statements
      attr_reader :dialect, :all, :first

      def initialize(dialect, all, first)
        @dialect = dialect
        @all = all.freeze
        @first = first.freeze
      end
    end

    def initialize(query, columns, root)
      @query = query
      @columns = columns
      @start = "{#{Spinoff.json_string(root.to_s)}:"
      @statements = nil
    end

    # Every row: {"posts":[...]}.
    def all(db, *values) = db.single_value(statements(db).all, @query.values_for(db, values))

    # The first row, {"post":{...}}, or nil.
    def first(db, *values) = db.single_value(statements(db).first, @query.values_for(db, values))

    private

    # Written on first use, since a query from Spinoff.from has no connection to ask before.
    def statements(db)
      dialect = db.dialect
      kept = @statements
      return kept if !kept.nil? && kept.dialect == dialect.name

      start = "'#{@start.gsub("'", "''")}'"
      @statements = Statements.new(dialect.name,
        "SELECT #{start} || #{dialect.json_rows_sql(@columns)} || '}' FROM (#{@query.written(db, @query.sql)}) AS \"_spinoff\"",
        "SELECT #{start} || #{dialect.json_row_sql(@columns)} || '}' FROM (#{@query.written(db, @query.first_sql)}) AS \"_spinoff\"")
    end
  end
end
