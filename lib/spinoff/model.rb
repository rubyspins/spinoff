# frozen_string_literal: true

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

  # The problems found by validation, by column.
  class Errors
    def initialize
      @list = []
    end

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
    def full_messages
      @list.map { |entry| entry[0] == "base" ? entry[1] : "#{entry[0]} #{entry[1]}" }
    end

    def clear = @list.clear
  end

  # One column of a model: its type, whether it may be null, its default and its longest text.
  class ModelColumn
    LIMIT = 255
    TYPES = [:integer, :string, :text, :float, :boolean, :date, :datetime, :json].freeze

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
      when :boolean then (stored == true || stored == false || stored == 0 || stored == 1) ? nil : "is not true or false"
      when :date then date?(stored) ? nil : "is not a date"
      when :datetime then stored.is_a?(String) && stored.match?(/\A\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d/) ? nil : "is not a time"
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

  # How a model reaches another one. kind is :many_to_one, :one_to_many or :one_to_one; key is
  # the column that holds the other table's primary key.
  class Association
    attr_reader :name, :kind, :class_name, :key

    def initialize(name, kind, class_name, key, order = nil, reverse_order = nil)
      @name = name
      @kind = kind
      @class_name = class_name
      @key = key
      @order = [order].flatten.compact
      @reverse_order = [reverse_order].flatten.compact
    end

    # scope in this association's order.
    def ordered(scope)
      return scope.reverse_order(*@reverse_order) unless @reverse_order.empty?
      @order.empty? ? scope : scope.order(*@order)
    end
  end

  # A dataset whose rows are records. Narrowing it returns another one; select gives a plain
  # Dataset of rows, and so does rows, for what models do not cover (joins, grouping).
  class ModelDataset
    attr_reader :model, :rows

    def initialize(model, rows, eager = [])
      @model = model
      @rows = rows
      @eager = eager
    end

    def where(conditions = nil, *args)
      return with(@rows.where(conditions, *args)) if conditions.is_a?(String)
      with(@rows.where(conditions))
    end

    def exclude(conditions) = with(@rows.exclude(conditions))
    def order(*columns) = with(@rows.order(*columns))
    def reverse_order(*columns) = with(@rows.reverse_order(*columns))
    def limit(count, offset = nil) = with(@rows.limit(count, offset))
    def offset(count) = with(@rows.offset(count))

    # Loads these associations for all the records in one query each.
    def eager(*names) = ModelDataset.new(@model, @rows, @eager + names)

    def all
      records = @rows.all.map { |row| @model.load(row) }
      @eager.each { |name| @model.load_association(records, name) }
      records
    end

    def each
      all.each { |record| yield record }
      self
    end

    def map = all.map { |record| yield record }

    # The first record, or nil: first, first(slug: "pen").
    def first(conditions = nil)
      return where(conditions).first unless conditions.nil?
      limit(1).all.first
    end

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
    def get(column) = @rows.get(column)
    def max(column) = @rows.max(column)
    def min(column) = @rows.min(column)
    def sum(column) = @rows.sum(column)
    def select_map(column) = @rows.select_map(column)
    def select_hash(key, value) = @rows.select_hash(key, value)
    def select_hash_groups(key, value) = @rows.select_hash_groups(key, value)
    def group_and_count(*columns) = @rows.group_and_count(*columns)
    def sql = @rows.sql

    # Writes to every row at once, without validation or hooks. update takes Ruby values.
    def update(values) = @rows.update(@model.dump(values))
    def delete = @rows.delete

    private

    def with(rows) = ModelDataset.new(@model, rows, @eager)
  end

  class Model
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
    def self.table(table_name)
      @table_name = table_name.to_s
    end

    def self.table_name = @table_name

    # primary_key :player_id, or a composite one: primary_key :list_id, :word_id. Otherwise :id.
    def self.primary_key(*names)
      @key_columns = names.map { |n| n.to_s }
    end

    # The names of the primary key's columns.
    def self.key_columns = (@key_columns ||= ["id"])

    # Fills created_at when a record is created and updated_at whenever it is written.
    def self.timestamps = @timestamps = true
    def self.timestamps? = @timestamps == true

    # Spinel runs the macros below when it compiles, so they take literals and record only
    # literals: the arguments each was called with, by name. columns and associations turn
    # them into objects on first use.
    def self.column_arguments = (@column_arguments ||= {})
    def self.association_arguments = (@association_arguments ||= {})

    # A column: its reader returns the Ruby value (true, a Time, parsed JSON), its writer takes
    # one. Types: :integer, :string (up to 255 characters, or limit:), :text, :float, :boolean,
    # :date, :datetime and :json. A default is set on new records.
    def self.column(name, type, null: true, default: nil, limit: nil)
      column_arguments[name.to_s] = [type, null, default, limit]
      define_method(name) { read(name.to_s) }
      define_method("#{name}=") { |value| write(name.to_s, value) }
    end

    # The record this one's key column points at: many_to_one :author, class_name: "Author"
    # reads author_id, or the column key: names. The class is given by name, since the two
    # often refer to each other: in full, or as seen from this class's own module.
    def self.many_to_one(name, class_name:, key: nil)
      association_arguments[name.to_s] = [:many_to_one, class_name, (key || "#{name}_id").to_s, nil, nil]
      define_method(name) { related(name.to_s) }
    end

    # The records whose key column points at this one, and the dataset of them:
    # one_to_many :items, class_name: "Item", key: :list_id, order: :position gives items
    # and items_dataset. order: takes one column or several; reverse_order: is descending.
    def self.one_to_many(name, class_name:, key:, order: nil, reverse_order: nil)
      association_arguments[name.to_s] = [:one_to_many, class_name, key.to_s, order, reverse_order]
      define_method(name) { related(name.to_s) }
      define_method("#{name}_dataset") { related_dataset(name.to_s) }
    end

    # The one record whose key column points at this one, or nil.
    def self.one_to_one(name, class_name:, key:)
      association_arguments[name.to_s] = [:one_to_one, class_name, key.to_s, nil, nil]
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
        found[name] = Association.new(name, args[0], args[1], args[2], args[3], args[4])
      end
      @associations = found
    end

    # The class an association names, looked up as a constant in this class's module would be.
    def self.related_class(association)
      wanted = association.class_name
      scope = name.split("::")
      until scope.empty?
        scope.pop
        full = (scope + [wanted]).join("::")
        found = Model.models.find { |model| model.name == full }
        return found if found
      end
      raise ArgumentError, "#{name}.#{association.name}: no model #{wanted} (require its file; it needs a table)"
    end

    # The rows of its table, and the records of them.
    def self.rows = db[table_name]
    def self.dataset = ModelDataset.new(self, rows)

    def self.where(conditions = nil, *args)
      conditions.is_a?(String) ? dataset.where(conditions, *args) : dataset.where(conditions)
    end

    def self.exclude(conditions) = dataset.exclude(conditions)
    def self.order(*names) = dataset.order(*names)
    def self.reverse_order(*names) = dataset.reverse_order(*names)
    def self.limit(count) = dataset.limit(count)
    def self.eager(*names) = dataset.eager(*names)
    def self.all = dataset.all
    def self.first(conditions = nil) = dataset.first(conditions)
    def self.count = rows.count
    def self.empty? = rows.empty?
    def self.select_map(column) = rows.select_map(column)

    # The record with this primary key, or nil: Book[1], ListItem[list_id, word_id].
    def self.[](*key)
      return nil if key.include?(nil)
      first(key_conditions(key))
    end

    # As [], but raises NoExistingObject.
    def self.with_pk!(*key)
      self[*key] || raise(NoExistingObject, "no #{name} #{key.join(", ")}")
    end

    def self.key_conditions(key)
      conditions = {}
      key_columns.each_with_index { |column, i| conditions[column] = key[i] }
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

    # The record of a row read from the table.
    def self.load(row)
      record = new
      record.adopt(row)
      record
    end

    # Ruby values as they are stored, for a write that goes past the records.
    def self.dump(values)
      stored = {}
      values.each { |name, value| stored[name.to_s] = column!(name).dump(value) }
      stored
    end

    def self.column!(name)
      columns[name.to_s] || raise(ArgumentError, "#{self.name} has no column #{name}")
    end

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
      columns.each do |column, declared|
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
    def initialize(values = {})
      @new = true
      @stored = {}
      @changed = []
      @related = {}
      @errors = Errors.new
      self.class.columns.each { |name, column| @stored[name] = column.dump(column.default) unless column.default.nil? }
      @changed = @stored.keys
      set(values)
    end

    attr_reader :errors

    def new? = @new

    # The primary key: one value, or an Array for a composite key.
    def pk
      keys = self.class.key_columns.map { |column| @stored[column] }
      keys.length == 1 ? keys[0] : keys
    end

    # A column's Ruby value, by name.
    def [](name) = read(name.to_s)

    # A column's value as the table holds it.
    def stored(name) = @stored[name.to_s]

    # Every column's Ruby value, keyed by Symbol.
    def to_h
      values = {}
      self.class.columns.each { |name, column| values[name.to_sym] = column.load(@stored[name]) }
      values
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

    def changed? = !@changed.empty?
    def changed_columns = @changed.map { |name| name.to_sym }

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

    def valid?
      before_validation
      errors.clear
      self.class.columns.each do |name, column|
        next if @new && @stored[name].nil? && self.class.key_columns == [name] && column.type == :integer # numbered by SQLite
        problem = column.problem(@stored[name])
        errors.add(name, problem) if problem
      end
      validate if errors.empty?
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
        created ? insert_row : update_row
        created ? after_create : after_update
        after_save
      end
      self
    end

    # Reads the row again and forgets what was loaded with it.
    def refresh
      row = this.first
      raise NoExistingObject, "#{self.class.name} #{pk.inspect} is gone" unless row
      adopt(row)
      self
    end

    # Deletes the row, with the destroy hooks; delete goes without them.
    def destroy
      self.class.db.transaction do
        before_destroy
        this.delete
        after_destroy
      end
      self
    end

    def delete
      this.delete
      self
    end

    # This record's own row, as a Dataset.
    def this = self.class.rows.where(self.class.key_conditions(self.class.key_columns.map { |column| @stored[column] }))

    # For Model: takes a row as read, and what an eager load found.
    def adopt(row)
      @stored = row
      @changed = []
      @related = {}
      @new = false
    end

    def remember(name, found) = @related[name] = found

    private

    def read(name)
      self.class.column!(name).load(@stored[name])
    end

    def write(name, value)
      col = self.class.column!(name)
      stored = col.dump(value)
      return if @stored.key?(name) && col.same?(@stored[name], stored)
      @stored[name] = stored
      @changed |= [name]
      @related = {}
    end

    # created_at and updated_at, when the class keeps them.
    def touch
      return unless self.class.timestamps? && (@new || changed?)
      now = Time.now
      write("created_at", now) if @new && @stored["created_at"].nil?
      write("updated_at", now) if self.class.columns.key?("updated_at") && !@changed.include?("updated_at")
    end

    def insert_row
      id = self.class.rows.insert(@stored)
      first = self.class.key_columns.first
      @stored[first] = id if @stored[first].nil?
      refresh
    end

    def update_row
      return if @changed.empty?
      values = {}
      @changed.each { |name| values[name] = @stored[name] }
      raise NoExistingObject, "#{self.class.name} #{pk.inspect} is gone" if this.update(values).zero?
      literal = values.values.any? { |value| value.is_a?(Literal) }
      literal ? refresh : @changed = []
    end

    def related(name)
      return @related[name] if @related.key?(name)
      self.class.load_association([self], name)
      @related[name]
    end

    def related_dataset(name)
      association = self.class.associations[name]
      association.ordered(self.class.related_class(association).where({ association.key => @stored[self.class.key_columns.first] }))
    end
  end
end
