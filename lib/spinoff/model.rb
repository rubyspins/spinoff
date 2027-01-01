# Rows as objects, shaped like Sequel::Model. Opt-in: require "spinoff/model".
#
#   class Book < Spinoff::Model
#     def self.db = DB
#     table :books
#     column :id, :integer
#     column :title, :string, null: false
#     column :sold, :boolean, null: false, default: false
#     column :added_at, :datetime
#     many_to_one :author, class_name: "Author"           # books.author_id
#     one_to_many :reviews, class_name: "Review", key: :book_id, order: :id
#
#     def validate
#       errors.add(:title, "is too short") if title && title.length < 2
#     end
#   end
#
#   book = Book.create(title: "Botchan")
#   book.update(sold: true)
#   Book.where(sold: true).order(:title).eager(:author).all.map { |b| b.author.name }
#
# Sequel reads the columns from the database when the class loads. A native binary has no
# methods to add by then, so each column is named in the class: `column` is a macro, which
# Spinel expands into the reader and writer at compile time. Model.schema_problems compares
# the classes with the database, for a test or a start-up check.
require_relative "../spinoff"
require_relative "validations"
require "json"
require "date"

module Spinoff
  # What a record was refused for. errors is the record's Errors.
  class ValidationFailed < StandardError
    attr_reader :errors

    def initialize(errors)
      @errors = errors
      super(errors.full_messages.join(", "))
    end
  end

  # No row with this key any more.
  class NoExistingObject < StandardError; end

  # sole / find_sole_by matched more than one row.
  class SoleRecordExceeded < StandardError; end

  # Update or destroy refused because another writer changed the row's lock version.
  class StaleObject < NoExistingObject; end

  # The problems found by validation, by column.
  class Errors
    def initialize = @list = []

    def add(column, problem)
      @list << [column.to_s, problem.to_s]
      nil
    end

    def empty? = @list.empty?

    # The problems of one column.
    def on(column)
      name = column.to_s
      @list.select { |entry| entry[0] == name }.map { |entry| entry[1] }
    end

    # ["title is not present", ...]; a problem added on :base stands alone.
    def full_messages = @list.map { |entry| entry[0] == "base" ? entry[1] : "#{entry[0]} #{entry[1]}" }

    def clear = @list.clear
    def entries = @list
  end

  # One column of a model: its type, whether it may be null, its default and its longest text.
  class ModelColumn
    LIMIT = 255
    TYPES = %i[integer string text float boolean date datetime json text_array integer_array].freeze

    attr_reader :name, :type, :null, :default, :limit

    def initialize(name, type, null, default, limit)
      raise ArgumentError, "unknown column type: #{type}" unless TYPES.include?(type)

      @name = name
      @type = type
      @null = null
      @default = default
      @limit = limit || (type == :string ? LIMIT : nil)
    end

    # The Ruby value of a stored one.
    def load(stored)
      return nil if stored.nil?

      case @type
      when :boolean then stored == 1 || stored == true
      when :date then Date.iso8601(stored)
      when :datetime then stored.is_a?(Time) ? stored : Spinoff.time(stored)
      when :json then JSON.parse(stored)
      when :text_array then Spinoff.array(stored)
      when :integer_array then Spinoff.array(stored, :integer)
      else stored
      end
    end

    # The value to store for a Ruby one. A value that cannot be one of this type is kept as
    # it is, for problem to report.
    def dump(value)
      return nil if value.nil?
      return value if value.is_a?(Literal)

      case @type
      when :integer then value.is_a?(String) && value.match?(/\A-?\d{1,18}\z/) ? value.to_i : value
      when :float then value.is_a?(Integer) ? value.to_f : value
      when :boolean then boolean(value)
      when :date then value.is_a?(Date) ? value.iso8601 : value
      when :datetime then value.is_a?(Time) ? Spinoff.timestamp(value) : value
      when :json then JSON.generate(value)
      when :text_array, :integer_array then value.is_a?(Array) ? Spinoff.array_text(value) : value
      else value.is_a?(Symbol) ? value.to_s : value
      end
    end

    # Why a stored value does not fit this column, or nil.
    def problem(stored)
      return @null ? nil : "is not present" if stored.nil?
      return nil if stored.is_a?(Literal)

      case @type
      when :integer then stored.is_a?(Integer) ? nil : "is not a whole number"
      when :float then stored.is_a?(Float) ? nil : "is not a number"
      when :boolean then stored == true || stored == false || stored == 0 || stored == 1 ? nil : "is not true or false"
      when :date then date?(stored) ? nil : "is not a date"
      when :datetime then stored.is_a?(String) && stored.match?(/\A\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d/) ? nil : "is not a time"
      when :text_array, :integer_array then stored.is_a?(String) && stored.start_with?("{", "[") ? nil : "is not a list"
      else text_problem(stored)
      end
    end

    # Whether two stored representations denote the same column value (e.g. SQLite 0/1 vs boolean).
    def same?(a, b)
      return a == b unless @type == :boolean

      boolean(a) == boolean(b)
    end

    private

    def date?(value)
      value.is_a?(String) && value.match?(/\A\d{4}-\d\d-\d\d\z/) && !Date.iso8601(value).nil?
    rescue Date::Error
      false
    end

    def boolean(value)
      return true if value == true || value == 1 || value == "true" || value == "1"
      return false if value == false || value == 0 || value == "false" || value == "0"

      value
    end

    def text_problem(stored)
      return "is not text" unless stored.is_a?(String)

      longest = @limit
      longest && stored.length > longest ? "is longer than #{longest} characters" : nil
    end
  end

  # How a model reaches another one. kind is :many_to_one, :one_to_many, :one_to_one or
  # :many_to_many; key is the column that holds the other table's primary key (for
  # many_to_many, join_table, left_key and right_key name the join table and its columns).
  class Association
    attr_reader :name, :kind, :class_name, :key, :join_table, :left_key, :right_key, :dependent

    def initialize(name, kind, class_name, key, order = nil, reverse_order = nil,
                   join_table = nil, left_key = nil, right_key = nil, dependent = nil)
      unless dependent.nil?
        raise ArgumentError, "dependent: is not supported on #{kind}" unless kind == :one_to_many || kind == :one_to_one
        raise ArgumentError, "unsupported dependent: #{dependent.inspect} (only :destroy is supported)" unless dependent == :destroy
      end
      @name = name
      @kind = kind
      @class_name = class_name
      @key = key
      @order = [order].flatten.compact
      @reverse_order = [reverse_order].flatten.compact
      @join_table = join_table
      @left_key = left_key
      @right_key = right_key
      @dependent = dependent
    end

    # scope in this association's order. When table is given, plain column names are qualified
    # with it (needed for joined many_to_many queries).
    def ordered(scope, table: nil)
      return scope.reverse_order(*qualify_columns(@reverse_order, table)) unless @reverse_order.empty?

      @order.empty? ? scope : scope.order(*qualify_columns(@order, table))
    end

    private

    def qualify_columns(columns, table)
      return columns if table.nil?

      columns.map do |col|
        if col.is_a?(Order)
          c = col.column.is_a?(Identifier) ? col.column : Spinoff.qualify(table, col.column)
          Order.new(c, col.descending)
        elsif col.is_a?(Identifier) || col.is_a?(Literal)
          col
        else
          Spinoff.qualify(table, col)
        end
      end
    end
  end

  # Returned by Model.where / ModelDataset#where with no arguments:
  #   Order.where.not(status: "draft")
  #   Order.where.associated(:line_items)
  #   Order.where.missing(:line_items)
  class ModelWhereChain
    def initialize(dataset) = @dataset = dataset

    def not(conditions) = @dataset.exclude(conditions)

    def associated(*associations) = filter_presence(associations, present: true)

    def missing(*associations) = filter_presence(associations, present: false)

    private

    def filter_presence(associations, present:)
      raise ArgumentError, "association name required" if associations.empty?

      scope = @dataset
      model = @dataset.model
      associations.each do |name|
        assoc = model.associations[name.to_s]
        raise ArgumentError, "#{model.name} has no association #{name}" if assoc.nil?

        other = model.related_class(assoc)
        scope = scope.left_joins(name)
        cond = { other.table_name => { other.key_columns.first => nil } }
        scope = present ? scope.exclude(cond) : scope.where(cond)
      end
      scope
    end
  end

  # A prebuilt model query made by ModelDataset#query. Keeps its SQL written once and
  # hydrates Model records directly on any connection, with Spinoff::ARG / LIST placeholders:
  #
  #   RECENT = Order.from
  #     .joins(:customer, line_items: :product)
  #     .where(status: "paid", placed_at: Spinoff::ARG..)
  #     .where(customers: { country: "DK" })
  #     .where(products: { category: "Books" })
  #     .distinct.order(placed_at: :desc).limit(10).query
  #
  #   RECENT.all(db, since)
  class ModelQuery
    attr_reader :model

    def initialize(model, query, eager = [])
      @model = model
      @query = query
      @eager = eager.dup.freeze
    end

    def sql = @query.sql

    def all(db, *values)
      records = db.fetch_all_values_into(@query.written(db, @query.sql), @query.values_for(db, values), @model)
      @eager.each { |name| @model.load_association(records, name) } unless @eager.empty?
      records
    end

    def first(db, *values)
      records = db.fetch_all_values_into(@query.written(db, @query.first_sql), @query.values_for(db, values), @model)
      @eager.each { |name| @model.load_association(records, name) } unless @eager.empty? || records.empty?
      records[0]
    end

    def each(db, *values)
      all(db, *values).each { |record| yield record }
      self
    end

    def count(db, *values) = @query.count(db, *values)
    def any?(db, *values) = @query.any?(db, *values)
    def empty?(db, *values) = @query.empty?(db, *values)
  end

  # A dataset whose rows are records. Narrowing it returns another one; select gives a plain
  # Dataset of rows, and so does rows, for what models do not cover.
  class ModelDataset
    attr_reader :model, :rows

    def initialize(model, rows, eager = [], joined_tables = nil)
      @model = model
      @rows = rows
      @eager = eager
      @joined_tables = joined_tables
    end

    def where(conditions = NO_ARG, *args)
      return ModelWhereChain.new(self) if conditions.equal?(NO_ARG) && args.empty?
      raise ArgumentError, "where condition cannot be nil" if conditions.nil?

      if conditions.is_a?(String)
        check_condition_args(args)
        return with(@rows.where(conditions, *args))
      end
      with(@rows.where(qualify_conditions(conditions)))
    end

    def exclude(conditions) = with(@rows.exclude(qualify_conditions(conditions)))
    def distinct = with(@rows.distinct)
    def group(*columns) = with(@rows.group(*qualify_columns(columns)))

    def having(conditions, *args)
      return with(@rows.having(conditions, *args)) if conditions.is_a?(String)

      with(@rows.having(conditions))
    end

    def excluding(*records)
      list = records.flatten.compact
      return self if list.empty?

      pk_col = @model.key_columns.first
      pks = list.map { |r| r.is_a?(Model) ? r.stored(pk_col) : r }
      exclude({ pk_col => pks })
    end

    def joins(*specs) = apply_joins(:inner, specs)
    def left_joins(*specs) = apply_joins(:left, specs)
    def left_outer_joins(*specs) = apply_joins(:left, specs)

    def order(*columns) = with(@rows.order(*qualify_order(columns)))
    def reorder(*columns) = order(*columns)
    def reverse_order(*columns) = with(@rows.reverse_order(*qualify_columns(columns)))
    def limit(count, offset = nil) = with(@rows.limit(count, offset))
    def offset(count) = with(@rows.offset(count))
    def for_update = with(@rows.for_update)
    def for_share = with(@rows.for_share)
    def skip_locked = with(@rows.skip_locked)
    def nowait = with(@rows.nowait)

    # Loads these associations for all the records in one query each.
    def eager(*names) = ModelDataset.new(@model, @rows, @eager + names, @joined_tables)
    def includes(*names) = eager(*names)
    def preload(*names) = eager(*names)

    def all
      records = @rows.fetch_values_into(@model)
      @eager.each { |name| @model.load_association(records, name) } unless @eager.empty?
      records
    end

    def to_a = all

    # Builds a reusable ModelQuery whose SQL is written once and run on any connection.
    def query = ModelQuery.new(@model, @rows.query, @eager)

    def each
      all.each { |record| yield record }
      self
    end

    # Iterates through records in keyset batches, running eager loads once per batch. The primary
    # key is added to the order, so records that tie are never skipped.
    def paged_each(rows_per_fetch: 1000)
      @rows.paged_each_batch(rows_per_fetch:, tie_breakers: @model.key_columns) do |batch|
        records = batch.map { |row| @model.load(row) }
        @eager.each { |name| @model.load_association(records, name) }
        records.each { |record| yield record }
      end
      self
    end

    # One page of records, numbered from 1, as a Spinoff::Page. The primary key is added to the
    # order, so records that tie keep their place.
    def page(number, per: 25)
      Page.check(number, per)
      found = with(@rows.order_for_pages(@model.key_columns)).limit(per + 1, (number - 1) * per).all
      Page.new(@rows.without_order, found, number, per)
    end

    # The records that come after one in this order, never by OFFSET: after(record), or a value for
    # each column of the order. End the order with the primary key, as in order(:price, :id).
    def after(*values)
      record = values[0]
      return with(@rows.after(*values)) unless record.is_a?(Model)

      columns = @rows.order_columns.map do |sql|
        name = (@model.columns.keys + @model.key_columns).find { |column| @model.qualified_column(column).sql == sql }
        raise ArgumentError, "after(record) needs an order by columns of #{@model.name}: give the values instead of #{sql}" if name.nil?

        name
      end
      missing = @model.key_columns - columns
      raise ArgumentError, "after(record) needs an order that ends with the primary key: add #{missing.join(", ")}" unless missing.empty?

      with(@rows.after(*columns.map { |name| record.stored(name) }))
    end

    # ActiveRecord-style batched iteration in primary-key order (never OFFSET).
    def find_each(batch_size: 1000, &block) = order(*@model.key_columns).paged_each(rows_per_fetch: batch_size, &block)

    def map = all.map { |record| yield record }

    # The first record, or nil: first, first(slug: "pen").
    def first(conditions = nil)
      return where(conditions).first unless conditions.nil?

      limit(1).all.first
    end

    def find_by(conditions) = where(conditions).first

    def find_by!(conditions) = find_by(conditions) || raise(NoExistingObject, "no #{@model.name} matching #{conditions.inspect}")

    def sole
      found = limit(2).all
      raise NoExistingObject, "no #{@model.name} found" if found.empty?
      raise SoleRecordExceeded, "more than one #{@model.name} found" if found.length > 1

      found[0]
    end

    def find_sole_by(conditions) = where(conditions).sole

    # The last record (or last count records, in reverse order); requires an order.
    def last(count = nil)
      inverted = ModelDataset.new(@model, @rows.invert_order, @eager, @joined_tables)
      count.nil? ? inverted.first : inverted.limit(count).all
    end

    def where_enum(column, label) = where({ column => @model.enum_value(column, label) })

    # {1 => record, ...} by one column's stored value.
    def as_hash(column)
      records = {}
      all.each { |record| records[record.stored(column)] = record }
      records
    end

    def select(*columns)
      rows = @rows
      rows.select(*columns)
    end

    def count = @rows.count
    def empty? = @rows.empty?
    def any? = !@rows.empty?
    def none? = @rows.empty?

    def exists?(conditions = NO_ARG, *args)
      return any? if conditions.equal?(NO_ARG) && args.empty?
      return false if conditions.nil? || conditions == false

      if conditions.is_a?(Hash) || conditions.is_a?(Literal)
        where(conditions).any?
      elsif conditions.is_a?(String)
        where(conditions, *args).any?
      elsif args.empty? && @model.key_columns.length == 1 && !conditions.is_a?(Array) && !conditions.is_a?(Model)
        where({ @model.key_columns.first => conditions }).any?
      else
        raise ArgumentError, "exists? takes a Hash, SQL string, or single primary key value (got #{conditions.inspect})"
      end
    end

    def get(column) = @rows.get(column)
    def max(column) = @rows.max(column)
    def min(column) = @rows.min(column)
    def sum(column) = @rows.sum(column)
    def avg(column) = @rows.avg(column)
    def select_map(column) = @rows.select_map(qualify_column(column))
    def select_rows(*columns) = @rows.select_rows(*qualify_columns(columns))
    def pluck(*columns) = @rows.pluck(*qualify_columns(columns))
    def pick(*columns) = @rows.pick(*qualify_columns(columns))
    def ids = select_map(@model.key_columns.first)
    def select_hash(key, value) = @rows.select_hash(key, value)
    def select_hash_groups(key, value) = @rows.select_hash_groups(key, value)
    def group_and_count(*columns) = @rows.group_and_count(*columns)
    def sql = @rows.sql

    # Writes to every row at once, without validation or hooks. update takes Ruby values.
    def update(values) = @rows.update(@model.dump(values))
    def delete = @rows.delete

    private

    def with(rows) = ModelDataset.new(@model, rows, @eager, @joined_tables)

    def apply_joins(kind, specs)
      raise ArgumentError, "joins needs at least one association" if specs.empty?

      base_table = @model.table_name.to_s
      seen = @joined_tables ? @joined_tables.dup : { base_table => [base_table, :base, nil] }
      clauses = []
      replacements = {}
      last_table = [base_table]
      walk_joins(clauses, replacements, @model, kind, specs, seen, last_table)
      default_cols = @joined_tables.nil? ? @model.select_all_columns : nil
      reps = replacements.empty? ? nil : replacements
      rows = if clauses.empty? && reps.nil? && default_cols.nil?
               @rows
             else
               @rows.append_joins(clauses, last_table[0], default_cols, reps)
             end
      ModelDataset.new(@model, rows, @eager, seen)
    end

    def walk_joins(clauses, replacements, from_model, kind, specs, seen, last_table)
      specs.each do |spec|
        if spec.is_a?(Array)
          walk_joins(clauses, replacements, from_model, kind, spec, seen, last_table)
        elsif spec.is_a?(Hash)
          spec.each do |assoc_name, nested|
            other = join_one(clauses, replacements, from_model, kind, assoc_name, seen, last_table)
            walk_joins(clauses, replacements, other, kind, nested.is_a?(Array) ? nested : [nested], seen, last_table)
          end
        else
          join_one(clauses, replacements, from_model, kind, spec, seen, last_table)
        end
      end
      nil
    end

    def join_one(clauses, replacements, from_model, kind, assoc_name, seen, last_table)
      plan = from_model.join_plan(assoc_name, kind)
      other = plan[0]
      steps = plan[1]
      origin = plan[2]
      i = 0
      n = steps.length
      while i < n
        step = steps[i]
        table = step[0]
        sql = step[1]
        prev = seen[table]
        if prev.nil?
          clauses << sql
          seen[table] = [origin, kind, sql]
        elsif prev[1] == :base
          raise ArgumentError, "cannot self-join #{origin} onto #{table} (table aliases are not supported yet; use rows.join(..., table_alias: ...))"
        elsif prev[0] != origin
          raise ArgumentError,
            "cannot join #{origin} onto table #{table}: already joined via #{prev[0]} (table aliases are not supported yet; use rows.join(..., table_alias: ...))"
        elsif prev[1] == :left && kind == :inner
          replacements[prev[2]] = sql
          seen[table] = [origin, :inner, sql]
        end
        last_table[0] = table
        i += 1
      end
      other
    end

    def qualify_conditions(conditions)
      return conditions unless conditions.is_a?(Hash)

      model = @model
      enums = model.enums
      has_enums = !enums.empty?
      qualified = {}
      conditions.each do |key, value|
        if value.is_a?(Hash)
          value.each { |sub_k, sub_v| check_condition_value(sub_k, sub_v) }
          qualified[key] = value
        elsif key.is_a?(Symbol) || key.is_a?(String)
          check_condition_value(key, value)
          val = if has_enums
                  col_name = key.to_s
                  enums.key?(col_name) ? map_enum_condition(enums[col_name], value) : value
                else
                  value
                end
          qualified[model.qualified_column(key)] = val
        else
          check_condition_value(key, value)
          qualified[key] = value
        end
      end
      qualified
    end

    def check_condition_args(args)
      args.each do |val|
        check_condition_value("SQL parameter", val)
      end
      nil
    end

    def check_condition_value(key, value)
      if value.is_a?(Model)
        raise ArgumentError, "cannot pass #{value.class.name} record for #{key}: pass its primary key (e.g. record.id)"
      elsif value.is_a?(Array)
        value.each { |v| check_condition_value(key, v) if v.is_a?(Model) }
      elsif value.is_a?(Range)
        check_condition_value(key, value.begin) if value.begin.is_a?(Model)
        check_condition_value(key, value.end) if value.end.is_a?(Model)
      end

      nil
    end

    def map_enum_condition(mapping, value)
      if value.is_a?(Symbol)
        key = value.to_s
        mapping.key?(key) ? mapping[key] : value
      elsif value.is_a?(Array)
        value.map { |v| v.is_a?(Symbol) && mapping.key?(v.to_s) ? mapping[v.to_s] : v }
      else
        value
      end
    end

    def qualify_column(col) = col.is_a?(Symbol) || col.is_a?(String) ? @model.qualified_column(col) : col

    def qualify_columns(columns) = columns.map { |col| qualify_column(col) }

    def qualify_order(columns)
      model = @model
      columns.flat_map do |col|
        if col.is_a?(Symbol) || col.is_a?(String)
          [model.qualified_column(col)]
        elsif col.is_a?(Order)
          c = col.column.is_a?(Symbol) || col.column.is_a?(String) ? model.qualified_column(col.column) : col.column
          [Order.new(c, col.descending)]
        elsif col.is_a?(Hash)
          col.map do |k, v|
            dir = Spinoff.order_direction(v)
            dir.nil? ? { k => v } : Order.new(model.qualified_column(k), dir == :desc)
          end
        else
          [col]
        end
      end
    end
  end

  class Model
    include Validations

    # Every model class with a table, for associations and Model.problems.
    def self.models = Model.subclasses_seen.reject { |model| model.table_name.nil? }

    def self.subclasses_seen = (@subclasses_seen ||= [])

    def self.inherited(model)
      super
      Model.subclasses_seen << model
    end

    # The Database the rows live in. Define it once, in a base class of the app's own.
    def self.db = raise(NotImplementedError, "def self.db = ... in #{name}")

    # Names the table. A base class an app shares, like its own db, has none.
    def self.table(table_name) = @table_name = Spinoff.table_name(table_name)

    def self.table_name = @table_name

    # primary_key :player_id, or a composite one: primary_key :list_id, :word_id. Otherwise :id.
    def self.primary_key(*names) = @key_columns = names.map { |n| n.to_s }

    # The names of the primary key's columns.
    def self.key_columns = (@key_columns ||= ["id"])

    # Fills created_at when a record is created and updated_at whenever it is written.
    def self.timestamps = @timestamps = true
    def self.timestamps? = @timestamps == true

    # Enables optimistic locking on column (default :lock_version). Every update checks the
    # current version in WHERE and increments it; destroy checks it too. A mismatch raises
    # Spinoff::StaleObject.
    def self.optimistic_locking(column = :lock_version) = @lock_column = column.to_s

    def self.lock_column = @lock_column

    # Spinel runs the macros below when it compiles, so they take literals and record only
    # literals: the arguments each was called with, by name. columns, enums and associations
    # turn them into objects on first use.
    def self.column_arguments = (@column_arguments ||= {})
    def self.association_arguments = (@association_arguments ||= {})
    def self.enum_entries = (@enum_entries ||= [])

    # Declares allowed enum values for column: an Array of labels ([:draft, :open, :closed])
    # stored as strings, or a Hash ({low: 0, normal: 1, high: 2}) mapping labels to stored values.
    def self.enum(name, values) = @enum_entries = (@enum_entries || []) + [[name.to_s, values]]

    def self.enums
      return @enums if @enums

      found = {}
      enum_entries.each do |entry|
        name = entry[0]
        values = entry[1]
        mapping = {}
        if values.is_a?(Array)
          values.each { |v| mapping[v.to_s] = v.to_s }
        else
          values.each { |k, v| mapping[k.to_s] = v }
        end
        found[name] = mapping
      end
      @enums = found
    end

    def self.enum_values(column)
      mapping = enums[column.to_s]
      raise ArgumentError, "#{name} has no enum #{column}" if mapping.nil?

      mapping.dup
    end

    def self.enum_value(column, label)
      mapping = enums[column.to_s]
      raise ArgumentError, "#{name} has no enum #{column}" if mapping.nil?

      key = label.to_s
      raise ArgumentError, "unknown #{name}.#{column} enum value: #{label.inspect}" unless mapping.key?(key)

      mapping[key]
    end

    def self.enum_label(column, stored)
      mapping = enums[column.to_s]
      return nil if mapping.nil?

      mapping.each { |label, val| return label if val == stored }
      nil
    end

    # A column: its reader returns the Ruby value (true, a Time, parsed JSON), its writer takes
    # one. Types: :integer, :string (up to 255 characters, or limit:), :text, :float, :boolean,
    # :date, :datetime, :json, and PostgreSQL's :text_array and :integer_array. A default is set on new records.
    def self.column(name, type, null: true, default: nil, limit: nil)
      column_arguments[name.to_s] = [type, null, default, limit]
      define_method(name) { read(name.to_s) }
      define_method("#{name}=") { |value| write(name.to_s, value) }
    end

    # The record this one's key column points at: many_to_one :author, class_name: "Author"
    # reads author_id, or the column key: names. The class is given by name, since the two
    # often refer to each other: in full, or as seen from this class's own module.
    def self.many_to_one(name, class_name:, key: nil, dependent: nil)
      raise ArgumentError, "dependent: is not supported on many_to_one" unless dependent.nil?

      association_arguments[name.to_s] = [:many_to_one, class_name, (key || "#{name}_id").to_s, nil, nil, nil, nil, nil, nil]
      define_method(name) { related(name.to_s) }
    end

    # The records whose key column points at this one, and the dataset of them:
    # one_to_many :items, class_name: "Item", key: :list_id, order: :position gives items
    # and items_dataset. order: takes one column or several; reverse_order: is descending.
    def self.one_to_many(name, class_name:, key:, order: nil, reverse_order: nil, dependent: nil)
      raise ArgumentError, "unsupported dependent: #{dependent.inspect} (only :destroy is supported)" unless dependent.nil? || dependent == :destroy

      association_arguments[name.to_s] = [:one_to_many, class_name, key.to_s, order, reverse_order, nil, nil, nil, dependent]
      define_method(name) { related(name.to_s) }
      define_method("#{name}_dataset") { related_dataset(name.to_s) }
    end

    # The one record whose key column points at this one, or nil.
    def self.one_to_one(name, class_name:, key:, dependent: nil)
      raise ArgumentError, "unsupported dependent: #{dependent.inspect} (only :destroy is supported)" unless dependent.nil? || dependent == :destroy

      association_arguments[name.to_s] = [:one_to_one, class_name, key.to_s, nil, nil, nil, nil, nil, dependent]
      define_method(name) { related(name.to_s) }
    end

    # The records linked through join_table (left_key points to this table's primary key,
    # right_key points to the associated table's primary key). Supports eager loading.
    def self.many_to_many(name, class_name:, join_table:, left_key:, right_key:, order: nil, reverse_order: nil, dependent: nil)
      raise ArgumentError, "dependent: is not supported on many_to_many" unless dependent.nil?

      association_arguments[name.to_s] = [
        :many_to_many, class_name, nil, order, reverse_order, join_table.to_s, left_key.to_s, right_key.to_s, nil
      ]
      define_method(name) { related(name.to_s) }
      define_method("#{name}_dataset") { related_dataset(name.to_s) }
    end

    # ActiveRecord-style association macros. Missing class_name and foreign_key are inferred
    # lazily from the association/model name, so the macros only record literals for Spinel.
    def self.belongs_to(name, class_name: nil, key: nil, foreign_key: nil, dependent: nil)
      raise ArgumentError, "dependent: is not supported on belongs_to" unless dependent.nil?

      association_arguments[name.to_s] = [:many_to_one, class_name, foreign_key || key, nil, nil, nil, nil, nil, nil]
      define_method(name) { related(name.to_s) }
    end

    def self.has_many(name, class_name: nil, key: nil, foreign_key: nil, order: nil, reverse_order: nil, dependent: nil)
      raise ArgumentError, "unsupported dependent: #{dependent.inspect} (only :destroy is supported)" unless dependent.nil? || dependent == :destroy

      association_arguments[name.to_s] = [:one_to_many, class_name, foreign_key || key, order, reverse_order, nil, nil, nil, dependent]
      define_method(name) { related(name.to_s) }
      define_method("#{name}_dataset") { related_dataset(name.to_s) }
    end

    def self.has_one(name, class_name: nil, key: nil, foreign_key: nil, dependent: nil)
      raise ArgumentError, "unsupported dependent: #{dependent.inspect} (only :destroy is supported)" unless dependent.nil? || dependent == :destroy

      association_arguments[name.to_s] = [:one_to_one, class_name, foreign_key || key, nil, nil, nil, nil, nil, dependent]
      define_method(name) { related(name.to_s) }
    end

    # The columns by name.
    def self.columns
      return @columns if @columns

      found = {}
      column_arguments.each { |name, args| found[name] = ModelColumn.new(name, args[0], args[1], args[2], args[3]) }
      @columns = found
    end

    # The associations by name.
    def self.associations
      return @associations if @associations

      found = {}
      association_arguments.each do |name, args|
        kind = args[0]
        klass = args[1] || infer_class_name(name, plural: kind == :one_to_many)
        fk = if !args[2].nil?
               args[2].to_s
             elsif kind == :many_to_one
               "#{name}_id"
             elsif kind == :one_to_many || kind == :one_to_one
               infer_foreign_key
             end
        found[name] = Association.new(name, kind, klass, fk, args[3], args[4], args[5], args[6], args[7], args[8])
      end
      @associations = found
    end

    def self.infer_class_name(assoc_name, plural: false)
      word = assoc_name.to_s
      if plural
        word = if word.end_with?("ies") && word.length > 3
                 "#{word[0..-4]}y"
               elsif word.end_with?("ches", "shes", "sses", "xes", "zes")
                 word[0..-3]
               elsif word.end_with?("s") && !word.end_with?("ss")
                 word[0..-2]
               else
                 word
               end
      end
      word.split("_").map { |part| part.empty? ? "" : "#{part[0].upcase}#{part[1..]}" }.join
    end

    def self.infer_foreign_key
      base = name.split("::").last.to_s
      snake = base.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      "#{snake}_id"
    end

    # The class an association names, looked up as a constant in this class's module would be.
    def self.related_class(association)
      cache = (@related_classes ||= {})
      cached = cache[association.name]
      return cached unless cached.nil?

      wanted = association.class_name
      scope = name.split("::")
      until scope.empty?
        scope.pop
        full = (scope + [wanted]).join("::")
        found = Model.models.find { |model| model.name == full }
        if found
          cache[association.name] = found
          return found
        end
      end
      raise ArgumentError, "#{name}.#{association.name}: no model #{wanted} (require its file; it needs a table)"
    end

    def self.qualified_column(col)
      cache = (@qualified_columns ||= {})
      cache[col] ||= Spinoff.qualify(table_name, col)
    end

    def self.select_all_columns = @select_all_columns ||= [Spinoff.all_columns(table_name).sql.freeze].freeze

    # Cached [other_model, [[table_name, join_sql], ...]] for ModelDataset#joins / left_joins.
    def self.join_plan(assoc_name, kind)
      cache = (@join_plans ||= {})
      key = "#{kind}:#{assoc_name}"
      cached = cache[key]
      return cached unless cached.nil?

      assoc = associations[assoc_name.to_s]
      raise ArgumentError, "#{name} has no association #{assoc_name}" if assoc.nil?

      other = related_class(assoc)
      join_kw = kind == :left ? "LEFT JOIN" : "INNER JOIN"
      from_q = Spinoff.quote(table_name)
      other_t = other.table_name.to_s
      other_q = Spinoff.quote(other.table_name)
      steps =
        if assoc.kind == :many_to_one
          sql = " #{join_kw} #{other_q} ON (#{other_q}.#{Spinoff.quote(other.key_columns.first)} = #{from_q}.#{Spinoff.quote(assoc.key)})".freeze
          [[other_t, sql]]
        elsif assoc.kind == :many_to_many
          jt = assoc.join_table.to_s
          jt_q = Spinoff.quote(jt)
          s1 = " #{join_kw} #{jt_q} ON (#{jt_q}.#{Spinoff.quote(assoc.left_key)} = #{from_q}.#{Spinoff.quote(key_columns.first)})".freeze
          s2 = " #{join_kw} #{other_q} ON (#{other_q}.#{Spinoff.quote(other.key_columns.first)} = #{jt_q}.#{Spinoff.quote(assoc.right_key)})".freeze
          [[jt, s1], [other_t, s2]]
        else
          sql = " #{join_kw} #{other_q} ON (#{other_q}.#{Spinoff.quote(assoc.key)} = #{from_q}.#{Spinoff.quote(key_columns.first)})".freeze
          [[other_t, sql]]
        end
      cache[key] = [other, steps.freeze, "#{name}##{assoc_name}".freeze].freeze
    end

    # The rows of its table, and the records of them.
    def self.rows = db[table_name]
    def self.dataset = ModelDataset.new(self, rows)

    # A ModelDataset on no connection, to build a reusable ModelQuery at class-load time.
    def self.from = ModelDataset.new(self, Spinoff.from(table_name))

    def self.where(conditions = NO_ARG, *args)
      return dataset.where if conditions.equal?(NO_ARG) && args.empty?

      conditions.is_a?(String) ? dataset.where(conditions, *args) : dataset.where(conditions)
    end

    def self.exclude(conditions) = dataset.exclude(conditions)
    def self.excluding(*records) = dataset.excluding(*records)
    def self.distinct = dataset.distinct
    def self.group(*columns) = dataset.group(*columns)
    def self.having(conditions, *args) = dataset.having(conditions, *args)
    def self.joins(*specs) = dataset.joins(*specs)
    def self.left_joins(*specs) = dataset.left_joins(*specs)
    def self.left_outer_joins(*specs) = dataset.left_outer_joins(*specs)
    def self.order(*names) = dataset.order(*names)
    def self.reorder(*names) = dataset.reorder(*names)
    def self.reverse_order(*names) = dataset.reverse_order(*names)
    def self.limit(count) = dataset.limit(count)
    def self.offset(count) = dataset.offset(count)
    def self.page(number, per: 25) = dataset.page(number, per:)
    def self.eager(*names) = dataset.eager(*names)
    def self.includes(*names) = dataset.includes(*names)
    def self.preload(*names) = dataset.preload(*names)
    def self.where_enum(column, label) = dataset.where_enum(column, label)
    def self.all = dataset.all
    def self.first(conditions = nil) = dataset.first(conditions)
    def self.find_by(conditions) = dataset.find_by(conditions)
    def self.find_by!(conditions) = dataset.find_by!(conditions)
    def self.sole = dataset.sole
    def self.find_sole_by(conditions) = dataset.find_sole_by(conditions)
    def self.find(*key) = with_pk!(*key)
    def self.count = rows.count
    def self.empty? = rows.empty?
    def self.any? = !rows.empty?

    def self.exists?(conditions = NO_ARG, *args)
      return dataset.exists? if conditions.equal?(NO_ARG) && args.empty?

      dataset.exists?(conditions, *args)
    end

    def self.select_map(column) = dataset.select_map(column)
    def self.pluck(*columns) = dataset.pluck(*columns)
    def self.pick(*columns) = dataset.pick(*columns)
    def self.ids = dataset.ids
    def self.find_each(batch_size: 1000, &block) = dataset.find_each(batch_size:, &block)

    # The record with this primary key, or nil: Book[1], ListItem[list_id, word_id].
    def self.[](*key)
      conds = key_conditions(key)
      return nil if key.include?(nil)

      first(conds)
    end

    # As [], but raises NoExistingObject.
    def self.with_pk!(*key) = self[*key] || raise(NoExistingObject, "no #{name} #{key.join(", ")}")

    def self.key_conditions(key)
      expected = key_columns.length
      if key.length != expected
        hint = expected == 1 ? " (use where(#{key_columns.first}: [...]).all for multiple records)" : ""
        raise ArgumentError, "#{name} has #{expected} primary key column(s), got #{key.length}#{hint}"
      end
      conditions = {}
      key_columns.each_with_index do |column, i|
        val = key[i]
        raise ArgumentError, "#{name} primary key lookup takes a single value, not an Array (use where(#{column}: ids).all)" if val.is_a?(Array)

        conditions[column] = val
      end
      conditions
    end

    # A saved record of these values; raises ValidationFailed.
    def self.create(values = {})
      record = new(values)
      yield record if block_given?
      record.save
    end

    # The first record with these values, or one created with them; the block completes it.
    def self.find_or_create(values)
      found = first(values)
      return found if found

      record = new(values)
      yield record if block_given?
      record.save
    end

    # The record of a row Hash read from the table.
    def self.load(row) = new(row, true)

    # The record of a flat value Array paired with a shared {column_name => index} map.
    def self.load_values(values, col_map) = new(values, col_map)

    # Ruby values as they are stored, for a write that goes past the records.
    def self.dump(values)
      stored = {}
      values.each { |name, value| stored[name.to_s] = dump_column(name.to_s, value) }
      stored
    end

    def self.dump_column(name, value)
      col = column!(name)
      mapping = enums[name]
      if mapping && !value.nil? && !value.is_a?(Literal)
        key = value.to_s
        return mapping[key] if mapping.key?(key)
        return value if mapping.values.include?(value)
      end
      col.dump(value)
    end

    def self.column!(name) = columns[name.to_s] || raise(ArgumentError, "#{self.name} has no column #{name}")

    # Loads one association for many records in one query.
    def self.load_association(records, name)
      association = associations[name.to_s] || raise(ArgumentError, "#{self.name} has no association #{name}")
      other = related_class(association)
      if association.kind == :many_to_one
        keys = records.map { |r| r.stored(association.key) }.compact.uniq
        found = keys.empty? ? {} : other.where({ other.key_columns.first => keys }).as_hash(other.key_columns.first)
        records.each { |r| r.remember(association.name, found[r.stored(association.key)]) }
        return nil
      end
      if association.kind == :many_to_many
        keys = records.map { |r| r.stored(key_columns.first) }.compact.uniq
        groups = {}
        unless keys.empty?
          join_table = association.join_table
          other_table = other.table_name
          other_pk = other.key_columns.first
          owner_alias = "_spinoff_m2m_key"
          scope = other.rows
            .join(join_table, association.right_key => other_pk)
            .where(Spinoff.qualify(join_table, association.left_key) => keys)
            .select(Spinoff.all_columns(other_table),
              Spinoff.as(Spinoff.qualify(join_table, association.left_key), owner_alias))
          scope = association.ordered(scope, table: other_table)
          scope.all.each do |row|
            owner_key = row.delete(owner_alias)
            (groups[owner_key] ||= []) << other.load(row)
          end
        end
        records.each { |r| r.remember(association.name, groups[r.stored(key_columns.first)] || []) }
        return nil
      end
      groups = {}
      keys = records.map { |r| r.stored(key_columns.first) }
      scope = association.ordered(other.where({ association.key => keys }))
      scope.all.each { |r| (groups[r.stored(association.key)] ||= []) << r } unless keys.empty?
      records.each do |r|
        list = groups[r.stored(key_columns.first)] || []
        r.remember(association.name, association.kind == :one_to_one ? list.first : list)
      end
      nil
    end

    # How every model differs from the database, as sentences: what Sequel would refuse or
    # read for itself. Empty when they agree.
    def self.problems = Model.models.flat_map { |model| model.schema_problems }

    def self.schema_problems
      actual = {}
      db.dialect.table_columns(db, table_name).each { |row| actual[row["name"]] = row }
      return ["#{name}: no table #{table_name}"] if actual.empty?

      found = (actual.keys - columns.keys).map { |column| "#{name}: #{table_name}.#{column} has no column in the class" }
      columns.each_value do |declared|
        column = declared.name # as the block's key, Spinel 2026.12.22.1 mistypes the sentences below
        row = actual[column]
        if row.nil?
          found << "#{name}: #{table_name} has no column #{column}"
        elsif !row["pk"] && (!row["notnull"]) != declared.null
          found << "#{name}: #{table_name}.#{column} #{row["notnull"] ? "may not" : "may"} be null"
        end
      end
      found
    end

    # A record that is not saved yet, with the defaults of its columns.
    def initialize(values = nil, loaded = false)
      if loaded == true
        @new = false
        @stored = values
        @values = nil
        @col_map = nil
        @changed = nil
        @was = nil
        @previous = nil
        @related = nil
        @errors = nil
        return
      elsif loaded
        @new = false
        @stored = nil
        @values = values
        @col_map = loaded
        @changed = nil
        @was = nil
        @previous = nil
        @related = nil
        @errors = nil
        return
      end
      @new = true
      @stored = {}
      @values = nil
      @col_map = nil
      @changed = []
      @was = nil
      @previous = nil
      @related = nil
      @errors = nil
      self.class.columns.each { |name, column| @stored[name] = column.dump(column.default) unless column.default.nil? }
      @changed = @stored.keys
      set(values) unless values.nil?
    end

    def errors = (@errors ||= Errors.new)

    def new? = @new

    # The primary key: one value, or an Array for a composite key.
    def pk
      keys = self.class.key_columns.map { |column| stored_value(column) }
      keys.length == 1 ? keys[0] : keys
    end

    # A column's Ruby value, by name.
    def [](name) = read(name.to_s)

    # A column's value as the table holds it.
    def stored(name) = stored_value(name.to_s)

    # A column's Ruby value before the last save, or its value now when that save left it as it was.
    # after_update_commit can compare the two. refresh forgets it.
    def previous(name)
      name = name.to_s
      before = @previous
      !before.nil? && before.key?(name) ? cast(name, before[name]) : read(name)
    end

    # Every column's Ruby value, keyed by Symbol.
    def to_h
      values = {}
      self.class.columns.each { |name, _column| values[name.to_sym] = read(name) }
      values
    end

    # Checks whether an enum column currently holds label (validates label is declared).
    def enum?(column, label)
      expected = self.class.enum_value(column, label)
      stored_value(column.to_s) == expected
    end

    # Two records are equal when they are the same row with the same values.
    def ==(other) = other.is_a?(Model) && other.class == self.class && other.to_h == to_h

    # Takes these values without saving them.
    def set(values)
      values.each { |name, value| write(name.to_s, value) }
      self
    end

    # Takes these values and saves them; raises ValidationFailed.
    def update(values)
      set(values)
      save
    end

    def changed? = !@changed.nil? && !@changed.empty?
    def changed_columns = @changed.nil? ? [] : @changed.map { |name| name.to_sym }

    # The app's rules: add to errors. The columns' own (present, type, length) come first.
    def validate = nil

    # Hooks: they run inside the save's transaction, so raising in one undoes the write.
    def before_validation = nil
    def before_create = nil
    def before_save = nil
    def after_create = nil
    def after_update = nil
    def after_save = nil
    def before_destroy = nil
    def after_destroy = nil

    # Post-commit hooks: run only after the outermost transaction commits (never on rollback).
    def after_create_commit = nil
    def after_update_commit = nil
    def after_destroy_commit = nil
    def after_commit = nil

    def valid?
      before_validation
      errors.clear
      lock_col = self.class.lock_column
      col_problems = []
      self.class.columns.each do |name, column|
        val = stored_value(name)
        next if @new && val.nil? && self.class.key_columns == [name] && column.type == :integer # numbered by SQLite
        next if @new && val.nil? && name == lock_col
        next if val.nil? && self.class.timestamps? && ((@new && name == "created_at") || ((@new || changed?) && name == "updated_at"))

        mapping = self.class.enums[name]
        if mapping
          if val.nil?
            col_problems << [name, "is not present", true] unless column.null
          elsif !mapping.values.include?(val)
            col_problems << [name, "must be one of #{mapping.keys.join(", ")}", false]
          end
          next
        end
        problem = column.problem(val)
        col_problems << [name, problem, val.nil?] if problem
      end
      validate
      unless col_problems.empty?
        app_entries = errors.entries.dup
        errors.clear
        col_problems.each do |entry|
          name = entry[0]
          problem = entry[1]
          missing = entry[2]
          next if missing && missing_covered_by_app?(app_entries, name)

          errors.add(name, problem)
        end
        app_entries.each { |entry| errors.add(entry[0], entry[1]) }
      end
      errors.empty?
    end

    # Writes a new record, or the columns that changed, and reads the row back when the
    # database filled something in. Raises ValidationFailed, or a constraint error.
    def save
      self.class.db.transaction do
        touch
        raise ValidationFailed, errors unless valid?

        created = @new
        before_create if created
        before_save
        was = @was
        created ? insert_row : update_row
        @previous = was
        @was = nil
        created ? after_create : after_update
        after_save
        self.class.db.after_commit do
          created ? after_create_commit : after_update_commit
          after_commit
        end
      end
      self
    end

    # save, answering false when this record is refused; errors says why. Everything else
    # still raises, also the ValidationFailed of another record saved in a hook.
    def try_save
      save
    rescue ValidationFailed => e
      raise e unless e.errors.equal?(errors)

      false
    end

    # Reads the row again and forgets what was loaded with it.
    def refresh
      row = this.first
      raise NoExistingObject, "#{self.class.name} #{pk.inspect} is gone" unless row

      adopt(row)
      self
    end

    # Deletes the row, with the destroy hooks and dependent: :destroy children (in the same
    # transaction: before_destroy runs first, then children are destroyed one by one, then the
    # row is deleted, then after_destroy and commit hooks). delete goes without hooks or children.
    def destroy
      db = self.class.db
      set = db.destroying_set
      key = "#{self.class.table_name}:#{pk.inspect}"
      return self if set[key]

      set[key] = true
      begin
        db.transaction do
          before_destroy
          destroy_dependents
          delete_row
          after_destroy
          db.after_commit do
            after_destroy_commit
            after_commit
          end
        end
      ensure
        set.delete(key)
      end
      self
    end

    def delete
      delete_row
      self
    end

    # This record's own row, as a Dataset.
    def this = self.class.rows.where(self.class.key_conditions(self.class.key_columns.map { |column| stored_value(column) }))

    # For Model: takes a row as read, and what an eager load found.
    def adopt(row)
      @stored = row
      @values = nil
      @col_map = nil
      @changed = nil
      @was = nil
      @previous = nil
      @related = nil
      @new = false
    end

    def remember(name, found) = ((@related ||= {})[name] = found)

    private

    def missing_covered_by_app?(app_entries, name)
      return true if app_entries.any? { |entry| entry[0] == name }

      self.class.associations.each_value do |assoc|
        return true if assoc.kind == :many_to_one && assoc.key == name && app_entries.any? { |entry| entry[0] == assoc.name }
      end
      false
    end

    def destroy_dependents
      pk_val = stored_value(self.class.key_columns.first)
      return if pk_val.nil?

      self.class.associations.each_value do |assoc|
        next unless assoc.dependent == :destroy

        if assoc.kind == :one_to_many
          related_dataset(assoc.name).all.each { |child| child.destroy }
        elsif assoc.kind == :one_to_one
          other = self.class.related_class(assoc)
          child = other.first({ assoc.key => pk_val })
          child.destroy if child
        end
      end
      nil
    end

    def stored_value(name)
      s = @stored
      return s[name] unless s.nil?

      idx = @col_map[name]
      idx.nil? ? nil : @values[idx]
    end

    def ensure_stored!
      s = @stored
      return s unless s.nil?

      row = {}
      vals = @values
      @col_map.each { |name, idx| row[name] = vals[idx] }
      @stored = row
      @values = nil
      @col_map = nil
      row
    end

    def read(name) = cast(name, stored_value(name))

    def cast(name, stored)
      enums = self.class.enums
      if !stored.nil? && !enums.empty? && enums.key?(name)
        label = self.class.enum_label(name, stored)
        return label unless label.nil?
      end
      self.class.column!(name).load(stored)
    end

    def write(name, value)
      col = self.class.column!(name)
      stored = self.class.dump_column(name, value)
      row = ensure_stored!
      return if row.key?(name) && col.same?(row[name], stored)

      was = (@was ||= {})
      was[name] = row[name] unless was.key?(name)
      row[name] = stored
      @changed = (@changed || []) | [name]
      @related = nil
    end

    # created_at and updated_at, when the class keeps them.
    def touch
      return unless self.class.timestamps? && (@new || changed?)

      now = Time.now
      write("created_at", now) if @new && stored_value("created_at").nil?
      write("updated_at", now) if self.class.columns.key?("updated_at") && !(@changed && @changed.include?("updated_at"))
    end

    def insert_row
      row = ensure_stored!
      lock_col = self.class.lock_column
      row[lock_col] = 0 if lock_col && row[lock_col].nil?
      id = self.class.rows.insert(row)
      first = self.class.key_columns.first
      row[first] = id if row[first].nil?
      refresh
    end

    def update_row
      return if @changed.nil? || @changed.empty?

      row = ensure_stored!
      values = {}
      @changed.each { |name| values[name] = row[name] }
      lock_col = self.class.lock_column
      if lock_col
        current_version = row[lock_col]
        next_version = (current_version || 0) + 1
        values[lock_col] = next_version
        if this.where({ lock_col => current_version }).update(values).zero?
          raise StaleObject, "#{self.class.name} #{pk.inspect} was modified or deleted"
        end

        row[lock_col] = next_version
      elsif this.update(values).zero?
        raise NoExistingObject, "#{self.class.name} #{pk.inspect} is gone"
      end
      literal = values.values.any? { |value| value.is_a?(Literal) }
      literal ? refresh : @changed = nil
    end

    def delete_row
      lock_col = self.class.lock_column
      if lock_col
        if this.where({ lock_col => stored_value(lock_col) }).delete.zero?
          raise StaleObject, "#{self.class.name} #{pk.inspect} was modified or deleted"
        end
      else
        this.delete
      end
      nil
    end

    def related(name)
      return @related[name] if @related && @related.key?(name)

      self.class.load_association([self], name)
      @related[name]
    end

    def related_dataset(name)
      association = self.class.associations[name]
      other = self.class.related_class(association)
      pk_val = stored_value(self.class.key_columns.first)
      if association.kind == :many_to_many
        other_table = other.table_name
        rows = other.rows
          .join(association.join_table, association.right_key => other.key_columns.first)
          .where(Spinoff.qualify(association.join_table, association.left_key) => pk_val)
          .select(Spinoff.all_columns(other_table))
        return ModelDataset.new(other, association.ordered(rows, table: other_table))
      end
      association.ordered(other.where({ association.key => pk_val }))
    end
  end
end
