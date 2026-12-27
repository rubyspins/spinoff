# frozen_string_literal: true

module Spinoff
  # Validation rules to call from Model#validate, with Rails' default messages.
  # Every rule takes message: to override the text, and value: for non-column attributes.
  module Validations
    LENGTH_OPTIONS = [
      :minimum, :maximum, :is, :in, :within,
      :allow_nil, :allow_blank, :value,
      :message, :too_short, :too_long, :wrong_length
    ].freeze

    INCLUSION_OPTIONS = [:in, :within, :allow_nil, :allow_blank, :value, :message].freeze

    NUMERICALITY_COMPARES = [
      :greater_than, :greater_than_or_equal_to, :equal_to,
      :less_than, :less_than_or_equal_to, :other_than
    ].freeze

    NUMERICALITY_OPTIONS = (
      NUMERICALITY_COMPARES + [:only_integer, :in, :odd, :even, :allow_nil, :allow_blank, :value, :message]
    ).freeze

    INTEGER_TEXT = /\A[+-]?\d+\z/
    FLOAT_TEXT = /\A\s*[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\s*\z/

    # Fails when the attribute is nil, false, empty, or whitespace-only text.
    def validates_presence(*columns, value: NO_ARG, message: nil)
      raise ArgumentError, "validates_presence needs at least one column" if columns.empty?
      raise ArgumentError, "value: cannot be used with multiple columns" if !value.equal?(NO_ARG) && columns.length > 1
      columns.each do |column|
        val = validation_value(column, value)
        errors.add(column, message || "can't be blank") if blank_value?(val)
      end
      nil
    end

    # Checks character (or Array element) length against minimum:, maximum:, is:, or in:/within:.
    def validates_length(column, **options)
      check_validation_options(options, LENGTH_OPTIONS)
      raise ArgumentError, "pass only one of in: or within:" if options.key?(:in) && options.key?(:within)
      range = options.key?(:in) ? options[:in] : options[:within]
      min = options[:minimum]
      max = options[:maximum]
      exact = options[:is]
      unless range.nil?
        raise ArgumentError, "in: and within: must be a Range" unless range.is_a?(Range)
        min = range.begin if min.nil? && !range.begin.nil?
        if max.nil? && !range.end.nil?
          raise ArgumentError, "maximum: must be a non-negative Integer" unless range.end.is_a?(Integer)
          max = range.exclude_end? ? range.end - 1 : range.end
        end
      end
      if min.nil? && max.nil? && exact.nil?
        raise ArgumentError, "validates_length needs minimum:, maximum:, is:, in:, or within:"
      end
      check_length_bound(:minimum, min) unless min.nil?
      check_length_bound(:maximum, max) unless max.nil?
      check_length_bound(:is, exact) unless exact.nil?

      val = validation_value(column, options.key?(:value) ? options[:value] : NO_ARG)
      return nil if options[:allow_nil] && val.nil?
      return nil if options[:allow_blank] && blank_value?(val)

      len = (val.is_a?(String) || val.is_a?(Array)) ? val.length : val.to_s.length
      msg = options[:message]
      if !exact.nil? && (val.nil? || len != exact)
        errors.add(column, msg || options[:wrong_length] || "is the wrong length (should be #{pluralize_characters(exact)})")
      end
      if !min.nil? && (val.nil? || len < min)
        errors.add(column, msg || options[:too_short] || "is too short (minimum is #{pluralize_characters(min)})")
      end
      if !max.nil? && ((val.nil? && (options[:allow_nil] == false || options[:allow_blank] == false)) || len > max)
        errors.add(column, msg || options[:too_long] || "is too long (maximum is #{pluralize_characters(max)})")
      end
      nil
    end

    # Checks that the attribute matches with: or does not match without:.
    def validates_format(column, with: nil, without: nil, allow_nil: false, allow_blank: false, value: NO_ARG, message: nil)
      if with.nil? == without.nil?
        raise ArgumentError, "validates_format needs either with: or without: (not both)"
      end
      pattern = with || without
      raise ArgumentError, "with: / without: must be a Regexp" unless pattern.is_a?(Regexp)

      val = validation_value(column, value)
      return nil if allow_nil && val.nil?
      return nil if allow_blank && blank_value?(val)

      matched = pattern.match?(val.to_s)
      failed = with ? !matched : matched
      errors.add(column, message || "is invalid") if failed
      nil
    end

    # Checks that the attribute is contained in in: (or within:), an Array or Range.
    def validates_inclusion(column, **options)
      check_validation_options(options, INCLUSION_OPTIONS)
      raise ArgumentError, "pass only one of in: or within:" if options.key?(:in) && options.key?(:within)
      has_list = options.key?(:in) || options.key?(:within)
      list = options.key?(:in) ? options[:in] : options[:within]
      unless has_list && (list.is_a?(Array) || list.is_a?(Range))
        raise ArgumentError, "validates_inclusion needs in: (or within:) as an Array or Range"
      end

      val = validation_value(column, options.key?(:value) ? options[:value] : NO_ARG)
      return nil if options[:allow_nil] && val.nil?
      return nil if options[:allow_blank] && blank_value?(val)

      unless list_includes?(list, val)
        errors.add(column, options[:message] || "is not included in the list")
      end
      nil
    end

    # Checks that the attribute is a number and satisfies any numeric constraints.
    def validates_numericality(column, **options)
      check_validation_options(options, NUMERICALITY_OPTIONS)
      NUMERICALITY_COMPARES.each do |key|
        next unless options.key?(key)
        bound = options[key]
        raise ArgumentError, "#{key}: must be a number" unless bound.is_a?(Integer) || bound.is_a?(Float)
      end
      if options.key?(:in) && !options[:in].is_a?(Range)
        raise ArgumentError, "in: must be a Range"
      end

      val = validation_value(column, options.key?(:value) ? options[:value] : NO_ARG)
      return nil if options[:allow_nil] && val.nil?
      return nil if options[:allow_blank] && blank_value?(val)

      msg = options[:message]
      num = parse_number(val)
      if num.nil?
        errors.add(column, msg || "is not a number")
        return nil
      end
      if options[:only_integer] && !integer_value?(val)
        errors.add(column, msg || "must be an integer")
        return nil
      end

      check_numeric_bound(column, num, options, :greater_than, "must be greater than", msg) { |n, b| n > b }
      check_numeric_bound(column, num, options, :greater_than_or_equal_to, "must be greater than or equal to", msg) { |n, b| n >= b }
      check_numeric_bound(column, num, options, :equal_to, "must be equal to", msg) { |n, b| n == b }
      check_numeric_bound(column, num, options, :less_than, "must be less than", msg) { |n, b| n < b }
      check_numeric_bound(column, num, options, :less_than_or_equal_to, "must be less than or equal to", msg) { |n, b| n <= b }
      check_numeric_bound(column, num, options, :other_than, "must be other than", msg) { |n, b| n != b }

      if options.key?(:in)
        range = options[:in]
        errors.add(column, msg || "must be in #{range}") unless range.cover?(num)
      end
      if options[:odd] && !(finite_number?(num) && num.to_i.odd?)
        errors.add(column, msg || "must be odd")
      end
      if options[:even] && !(finite_number?(num) && num.to_i.even?)
        errors.add(column, msg || "must be even")
      end
      nil
    end

    # Checks that column matches confirmation when confirmation is not nil.
    # Adds the error on :"#{column}_confirmation" (e.g. :password_confirmation).
    def validates_confirmation(column, confirmation, value: NO_ARG, case_sensitive: true, message: nil)
      return nil if confirmation.nil?
      val = validation_value(column, value)
      matched = if !case_sensitive && val.is_a?(String) && confirmation.is_a?(String)
                  val.casecmp(confirmation) == 0
                else
                  val == confirmation
                end
      unless matched
        errors.add(:"#{column}_confirmation", message || "doesn't match #{human_column(column)}")
      end
      nil
    end

    # Checks that no other row has the same value in column, optionally within scope:
    # (one column or an Array of columns) and case-insensitively with case_sensitive: false.
    # Persisted records exclude their own row (including composite primary keys).
    def validates_uniqueness(column, scope: nil, case_sensitive: true, allow_nil: false, allow_blank: false, message: nil)
      col_name = column.to_s
      col = self.class.column!(col_name)
      val = validation_value(column, NO_ARG)
      return nil if allow_nil && val.nil?
      return nil if allow_blank && blank_value?(val)

      stored_val = stored_value(col_name)
      return nil if !stored_val.nil? && !queryable_value?(col, stored_val)

      ds = self.class.rows
      ds = if !case_sensitive && stored_val.is_a?(String)
             if self.class.db.database_type == :sqlite
               ds.where(Spinoff.lit("#{Spinoff.quote(col_name)} COLLATE NOCASE = ?", stored_val))
             else
               ds.where(Spinoff.lit("LOWER(#{Spinoff.quote(col_name)}) = LOWER(?)", stored_val))
             end
           else
             ds.where({ col_name => stored_val })
           end

      unless scope.nil?
        scopes = scope.is_a?(Array) ? scope : [scope]
        scopes.each do |sc|
          sc_name = sc.to_s
          sc_col = self.class.column!(sc_name)
          sc_val = stored_value(sc_name)
          return nil if !sc_val.nil? && !queryable_value?(sc_col, sc_val)
          ds = ds.where({ sc_name => sc_val })
        end
      end

      unless @new
        own = {}
        was = @was
        self.class.key_columns.each do |k|
          own[k] = (!was.nil? && was.key?(k)) ? was[k] : stored_value(k)
        end
        ds = ds.exclude(own) if own.values.none?(&:nil?)
      end

      errors.add(column, message || "has already been taken") if ds.any?
      nil
    end

    private

    def validation_value(column, value)
      return value unless value.equal?(NO_ARG)
      name = column.to_s
      col = self.class.columns[name]
      raise ArgumentError, "#{self.class.name} has no column #{column} (pass value: for a non-column attribute)" if col.nil?
      raw = stored_value(name)
      return nil if raw.nil?
      return raw unless col.problem(raw).nil?
      cast(name, raw)
    end

    def blank_value?(val)
      return true if val.nil? || val == false
      return val.strip.empty? if val.is_a?(String)
      return val.empty? if val.is_a?(Array) || val.is_a?(Hash)
      false
    end

    def check_validation_options(options, allowed)
      options.each_key do |key|
        raise ArgumentError, "unknown option: #{key.inspect}" unless allowed.include?(key)
      end
      nil
    end

    def check_length_bound(name, value)
      unless value.is_a?(Integer) && value >= 0
        raise ArgumentError, "#{name}: must be a non-negative Integer"
      end
      nil
    end

    def pluralize_characters(count)
      count == 1 ? "1 character" : "#{count} characters"
    end

    def list_includes?(list, val)
      if list.is_a?(Range)
        edge = list.begin.nil? ? list.end : list.begin
        if edge.is_a?(Integer) || edge.is_a?(Float) || edge.is_a?(Time) || edge.is_a?(Date)
          return list.cover?(val)
        end
      end
      list.include?(val)
    end

    def parse_number(val)
      return val if val.is_a?(Integer)
      return val.nan? ? nil : val if val.is_a?(Float)
      if val.is_a?(String)
        return val.to_i if INTEGER_TEXT.match?(val)
        return val.to_f if FLOAT_TEXT.match?(val)
      end
      nil
    end

    def integer_value?(val)
      return true if val.is_a?(Integer)
      return INTEGER_TEXT.match?(val) if val.is_a?(String)
      false
    end

    def finite_number?(num)
      num.is_a?(Integer) || num.finite?
    end

    def check_numeric_bound(column, num, options, key, phrase, msg)
      return nil unless options.key?(key)
      bound = options[key]
      errors.add(column, msg || "#{phrase} #{bound}") unless yield(num, bound)
      nil
    end

    def human_column(column)
      text = column.to_s.delete_suffix("_id").tr("_", " ")
      text.empty? ? text : "#{text[0].upcase}#{text[1..]}"
    end

    def queryable_value?(col, stored_val)
      return stored_val.is_a?(String) if col.type == :string || col.type == :text
      col.problem(stored_val).nil?
    end
  end
end
