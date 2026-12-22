# frozen_string_literal: true

# JSON and PostgreSQL array values as the text a database takes and gives. Written here, not
# with the json library, so an app that needs no JSON doesn't compile it.
module Spinoff
  # A value that binds as JSON. Made by Spinoff.json.
  class Json
    attr_reader :text

    def initialize(text)
      @text = text
    end

    def to_s = @text
  end

  # value as JSON, for a json or jsonb column on PostgreSQL and a text one on SQLite:
  #   items.insert(data: Spinoff.json(["a", 1, nil]))
  # A Hash binds as JSON without it. Read a column back with JSON.parse(row["data"]).
  def self.json(value) = Json.new(json_text_of(value))

  def self.json_text_of(value)
    case value
    when nil then "null"
    when true then "true"
    when false then "false"
    when Integer then value.to_s
    when Float
      raise ArgumentError, "JSON holds only finite numbers" unless value.finite?
      value.to_s
    when Time then "\"#{timestamp(value)}\""
    when Json then value.text
    when Array then "[#{value.map { |item| json_text_of(item) }.join(",")}]"
    when Hash then "{#{value.map { |key, item| "#{json_string(key.to_s)}:#{json_text_of(item)}" }.join(",")}}"
    when Blob, Literal, Arg then raise ArgumentError, "not a JSON value: #{value.class}"
    else json_string(value.to_s)
    end
  end

  def self.json_string(text)
    "\"#{text.gsub(/["\\\x00-\x1f]/) { |char| "\\u#{char.ord.to_s(16).rjust(4, "0")}" }}\""
  end

  # The Array given for a LIST, checked: a flat one of plain values.
  def self.check_list(values)
    raise ArgumentError, "Spinoff::LIST takes an Array" unless values.is_a?(Array)
    values.each do |value|
      case value
      when Array, Hash, Json, Blob, Literal, Arg
        raise ArgumentError, "Spinoff::LIST takes numbers, text, times, booleans and nil"
      end
    end
    values
  end

  # values as PostgreSQL writes an array: {1,2}, {"a b",NULL}. An Array binds this way.
  def self.array_text(values)
    items = values.map do |value|
      case value
      when nil then "NULL"
      when true then "t"
      when false then "f"
      when Integer, Float then value.to_s
      when Array then array_text(value)
      when Time then array_item(timestamp(value))
      when Blob then array_item("\\x#{value.bytes.unpack1("H*")}")
      when Hash then array_item(json_text_of(value))
      when Literal, Arg then raise ArgumentError, "not a value for an array: #{value.class}"
      else array_item(value.to_s)
      end
    end
    "{#{items.join(",")}}"
  end

  def self.array_item(text)
    return text unless text.empty? || text.match?(/[{}",\\\s]/) || text.casecmp("NULL") == 0
    "\"#{text.gsub(/["\\]/) { |char| "\\#{char}" }}\""
  end

  # The Array of a PostgreSQL array column, which a row holds as text, or nil for nil:
  #   Spinoff.array(row["tags"])               # => ["a", "b"]
  #   Spinoff.array(row["scores"], :integer)   # => [1, 2]
  # type is :text, :integer, :float, :boolean or :datetime.
  def self.array(text, type = :text)
    return nil if text.nil?
    raise ArgumentError, "unknown array type: #{type}" unless [:text, :integer, :float, :boolean, :datetime].include?(type)
    ArrayReader.new(text, type).read
  end

  class ArrayReader
    def initialize(text, type)
      @text = text
      @type = type
      @chars = text.chars
      # An array that doesn't start at 1 says so first: [0:1]={a,b}.
      @at = text.start_with?("[") ? (text.index("=") || -1) + 1 : 0
    end

    def read
      list = read_list
      bad! unless @at == @chars.size
      list
    end

    private

    def bad! = raise(ArgumentError, "not a PostgreSQL array: #{@text}")

    def read_list
      bad! unless @chars[@at] == "{"
      @at += 1
      list = []
      if @chars[@at] == "}"
        @at += 1
        return list
      end
      while true
        list << read_item
        mark = @chars[@at]
        @at += 1
        return list if mark == "}"
        bad! unless mark == ","
      end
    end

    def read_item
      return read_list if @chars[@at] == "{"
      return convert(read_quoted) if @chars[@at] == "\""
      item = +""
      while @at < @chars.size && @chars[@at] != "," && @chars[@at] != "}"
        item << @chars[@at]
        @at += 1
      end
      bad! if item.empty?
      item == "NULL" ? nil : convert(item)
    end

    def read_quoted
      item = +""
      @at += 1
      while @at < @chars.size && @chars[@at] != "\""
        @at += 1 if @chars[@at] == "\\"
        bad! if @at >= @chars.size
        item << @chars[@at]
        @at += 1
      end
      bad! if @at >= @chars.size
      @at += 1
      item
    end

    def convert(item)
      case @type
      when :integer then item.to_i
      when :float then item.to_f
      when :boolean then item == "t"
      when :datetime then Spinoff.time(item)
      else item
      end
    end
  end
end
