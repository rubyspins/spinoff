# frozen_string_literal: true

require "minitest/autorun"
require_relative "../lib/spinoff/model"

module ValidationFixtures
  class << self
    attr_accessor :db
  end

  class Base < Spinoff::Model
    def self.db = ValidationFixtures.db
  end

  class Account < Base
    table :accounts
    column :id, :integer
    column :username, :string, null: false
    column :email, :string
    column :bio, :text
    column :code, :string
    column :role, :string
    column :age, :integer
    column :score, :float
    column :active, :boolean
    column :tags, :json

    attr_accessor :password, :password_confirmation, :email_confirmation, :check_mode

    def validate
      case check_mode
      when :presence_multi
        validates_presence :username, :email
      when :presence_custom
        validates_presence :username, message: "must be given"
      when :presence_virtual
        validates_presence :password, value: password
      when :length_min_max
        validates_length :username, minimum: 3, maximum: 10
        validates_length :bio, maximum: 20
      when :length_singular
        validates_length :username, minimum: 1
        validates_length :code, is: 1
        validates_length :bio, maximum: 1
      when :length_range
        validates_length :username, in: 3..6
        validates_length :code, within: 2...5
      when :length_allow
        validates_length :bio, minimum: 5, allow_nil: true
        validates_length :code, minimum: 3, allow_blank: true
      when :length_custom
        validates_length :username, minimum: 3, maximum: 5, too_short: "needs more", too_long: "too big"
        validates_length :code, is: 4, wrong_length: "must be four"
        validates_length :bio, minimum: 2, message: "bad length"
      when :length_array
        validates_length :tags, minimum: 1, maximum: 3, allow_nil: true
      when :format
        validates_format :username, with: /\A[a-z0-9_]+\z/
        validates_format :email, without: /\s/, allow_blank: true
        validates_format :bio, with: /\A[A-Z]/, allow_nil: true, message: "must start uppercase"
      when :inclusion
        validates_inclusion :role, in: %w[member mod admin]
        validates_inclusion :age, within: 13..120, allow_nil: true
        validates_inclusion :active, in: [true, false]
        validates_inclusion :code, in: %w[a b], allow_blank: true, message: "is not allowed"
      when :numericality
        validates_numericality :age, only_integer: true, greater_than_or_equal_to: 0, less_than: 150
        validates_numericality :score, greater_than: 0, less_than_or_equal_to: 100.0, allow_nil: true
      when :numericality_extra
        validates_numericality :age, equal_to: 10, odd: true
        validates_numericality :score, other_than: 5, in: 1..10, even: true, allow_blank: true
      when :numericality_custom
        validates_numericality :age, greater_than: 0, message: "must be positive"
      when :numericality_virtual
        validates_numericality :password, value: password, only_integer: true
      when :confirmation
        validates_confirmation :email, email_confirmation
        validates_confirmation :password, password_confirmation, value: password
      when :confirmation_options
        validates_confirmation :email, email_confirmation, case_sensitive: false
        validates_confirmation :password, password_confirmation, value: password, message: "must match password"
      when :create_only
        validates_presence :password, value: password if new?
      end
    end
  end
end

VALIDATION_FIXTURE_CLASSES = [ValidationFixtures::Base, ValidationFixtures::Account].freeze
VALIDATION_FIXTURE_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }

class ValidationsTest < Minitest::Test
  def setup
    @db = Spinoff.sqlite(":memory:")
    ValidationFixtures.db = @db
    VALIDATION_FIXTURE_CLASSES.each { |klass| Spinoff::Model.subclasses_seen << klass }
    @db.run(<<~SQL)
      CREATE TABLE accounts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        username TEXT NOT NULL,
        email TEXT,
        bio TEXT,
        code TEXT,
        role TEXT,
        age INTEGER,
        score REAL,
        active INTEGER,
        tags TEXT
      );
    SQL
  end

  def teardown
    VALIDATION_FIXTURE_CLASSES.each { |klass| Spinoff::Model.subclasses_seen.delete(klass) }
    @db.close
  end

  def build(mode, attrs = {})
    rec = ValidationFixtures::Account.new(attrs)
    rec.check_mode = mode
    rec
  end

  def test_presence_messages_and_null_false_override
    rec = build(:presence_multi, username: nil, email: "   ")
    refute rec.valid?
    # Column null: false "is not present" is omitted because validates_presence added "can't be blank".
    assert_equal ["can't be blank"], rec.errors.on(:username)
    assert_equal ["can't be blank"], rec.errors.on(:email)
    assert_equal ["username can't be blank", "email can't be blank"], rec.errors.full_messages

    rec = build(:presence_multi, username: "ada", email: "ada@example.com")
    assert rec.valid?

    rec = build(:presence_custom, username: "")
    refute rec.valid?
    assert_equal ["must be given"], rec.errors.on(:username)

    rec = build(:presence_virtual, username: "ada")
    rec.password = "  "
    refute rec.valid?
    assert_equal ["can't be blank"], rec.errors.on(:password)
    rec.password = "secret"
    assert rec.valid?
  end

  def test_presence_treats_false_and_empty_containers_as_blank_and_zero_as_present
    rec = build(:presence_virtual, username: "ada")
    [nil, false, "", " \t\n ", [], {}].each do |blank|
      rec.password = blank
      refute rec.valid?, "expected #{blank.inspect} to be blank"
    end
    [0, true, "x", [1], { a: 1 }].each do |present|
      rec.password = present
      assert rec.valid?, "expected #{present.inspect} to be present"
    end
  end

  def test_length_minimum_maximum_is_and_singular_wording
    rec = build(:length_min_max, username: "ab", bio: nil)
    refute rec.valid?
    assert_equal ["is too short (minimum is 3 characters)"], rec.errors.on(:username)
    assert_empty rec.errors.on(:bio)

    rec = build(:length_min_max, username: "a" * 11, bio: "b" * 21)
    refute rec.valid?
    assert_equal ["is too long (maximum is 10 characters)"], rec.errors.on(:username)
    assert_equal ["is too long (maximum is 20 characters)"], rec.errors.on(:bio)

    rec = build(:length_singular, username: "", code: "ab", bio: "ab")
    refute rec.valid?
    assert_equal ["is too short (minimum is 1 character)"], rec.errors.on(:username)
    assert_equal ["is the wrong length (should be 1 character)"], rec.errors.on(:code)
    assert_equal ["is too long (maximum is 1 character)"], rec.errors.on(:bio)

    rec = build(:length_singular, username: "a", code: "x", bio: "y")
    assert rec.valid?
  end

  def test_length_ranges_allow_options_custom_messages_and_arrays
    rec = build(:length_range, username: "ab", code: "a")
    refute rec.valid?
    assert_equal ["is too short (minimum is 3 characters)"], rec.errors.on(:username)
    assert_equal ["is too short (minimum is 2 characters)"], rec.errors.on(:code)

    rec = build(:length_range, username: "abcdefg", code: "abcde")
    refute rec.valid?
    assert_equal ["is too long (maximum is 6 characters)"], rec.errors.on(:username)
    assert_equal ["is too long (maximum is 4 characters)"], rec.errors.on(:code)

    rec = build(:length_range, username: "abcdef", code: "abcd")
    assert rec.valid?

    rec = build(:length_allow, username: "ada", bio: nil, code: "   ")
    assert rec.valid?

    rec = build(:length_allow, username: "ada", bio: "", code: "ab")
    refute rec.valid?
    assert_equal ["is too short (minimum is 5 characters)"], rec.errors.on(:bio)
    assert_equal ["is too short (minimum is 3 characters)"], rec.errors.on(:code)

    rec = build(:length_custom, username: "ab", code: "abc", bio: "a")
    refute rec.valid?
    assert_equal ["needs more"], rec.errors.on(:username)
    assert_equal ["must be four"], rec.errors.on(:code)
    assert_equal ["bad length"], rec.errors.on(:bio)

    rec = build(:length_custom, username: "abcdef", code: "abcd", bio: "ok")
    refute rec.valid?
    assert_equal ["too big"], rec.errors.on(:username)

    rec = build(:length_array, username: "ada", tags: [])
    refute rec.valid?
    assert_equal ["is too short (minimum is 1 character)"], rec.errors.on(:tags)
    rec.tags = %w[a b]
    assert rec.valid?
    rec.tags = %w[a b c d]
    refute rec.valid?
    assert_equal ["is too long (maximum is 3 characters)"], rec.errors.on(:tags)
  end

  def test_format_with_without_allow_options_and_custom_message
    rec = build(:format, username: "Ada!", email: "a b@c.com", bio: "lowercase")
    refute rec.valid?
    assert_equal ["is invalid"], rec.errors.on(:username)
    assert_equal ["is invalid"], rec.errors.on(:email)
    assert_equal ["must start uppercase"], rec.errors.on(:bio)

    rec = build(:format, username: "ada_1", email: "  ", bio: nil)
    assert rec.valid?

    rec = build(:format, username: "ada_1", email: "ada@example.com", bio: "Hello")
    assert rec.valid?
  end

  def test_inclusion_arrays_ranges_booleans_and_allow_options
    rec = build(:inclusion, username: "ada", role: "guest", age: 5, active: nil, code: "z")
    refute rec.valid?
    assert_equal ["is not included in the list"], rec.errors.on(:role)
    assert_equal ["is not included in the list"], rec.errors.on(:age)
    assert_equal ["is not included in the list"], rec.errors.on(:active)
    assert_equal ["is not allowed"], rec.errors.on(:code)

    rec = build(:inclusion, username: "ada", role: "admin", age: nil, active: false, code: "")
    assert rec.valid?

    rec = build(:inclusion, username: "ada", role: "mod", age: 30, active: true, code: "a")
    assert rec.valid?
  end

  def test_numericality_comparisons_integer_odd_even_range_and_custom_message
    rec = build(:numericality, username: "ada", age: nil, score: 10.5)
    refute rec.valid?
    assert_equal ["is not a number"], rec.errors.on(:age)
    assert_empty rec.errors.on(:score)

    rec = build(:numericality, username: "ada", age: -1, score: 0.0)
    refute rec.valid?
    assert_equal ["must be greater than or equal to 0"], rec.errors.on(:age)
    assert_equal ["must be greater than 0"], rec.errors.on(:score)

    rec = build(:numericality, username: "ada", age: 150, score: 100.5)
    refute rec.valid?
    assert_equal ["must be less than 150"], rec.errors.on(:age)
    assert_equal ["must be less than or equal to 100.0"], rec.errors.on(:score)

    rec = build(:numericality, username: "ada", age: 25, score: nil)
    assert rec.valid?

    rec = build(:numericality_extra, username: "ada", age: 8, score: 5)
    refute rec.valid?
    assert_equal ["must be equal to 10", "must be odd"], rec.errors.on(:age)
    assert_equal ["must be other than 5", "must be even"], rec.errors.on(:score)

    rec = build(:numericality_extra, username: "ada", age: 10, score: 12)
    refute rec.valid?
    assert_equal ["must be odd"], rec.errors.on(:age)
    assert_equal ["must be in 1..10"], rec.errors.on(:score)

    rec = build(:numericality_custom, username: "ada", age: 0)
    refute rec.valid?
    assert_equal ["must be positive"], rec.errors.on(:age)

    rec = build(:numericality_virtual, username: "ada")
    rec.password = "12.5"
    refute rec.valid?
    assert_equal ["must be an integer"], rec.errors.on(:password)
    rec.password = "42"
    assert rec.valid?
    rec.password = "0x10"
    refute rec.valid?
    assert_equal ["is not a number"], rec.errors.on(:password)
  end

  def test_confirmation_skips_nil_adds_on_confirmation_key_and_supports_case_and_message
    rec = build(:confirmation, username: "ada", email: "ada@example.com")
    rec.password = "secret"
    # Both confirmations are nil -> skipped just like Rails.
    assert rec.valid?

    rec.email_confirmation = "other@example.com"
    rec.password_confirmation = ""
    refute rec.valid?
    assert_equal ["doesn't match Email"], rec.errors.on(:email_confirmation)
    assert_equal ["doesn't match Password"], rec.errors.on(:password_confirmation)

    rec.email_confirmation = "ada@example.com"
    rec.password_confirmation = "secret"
    assert rec.valid?

    rec = build(:confirmation_options, username: "ada", email: "Ada@Example.com")
    rec.email_confirmation = "ada@example.com"
    rec.password = "secret"
    rec.password_confirmation = "nope"
    refute rec.valid?
    assert_empty rec.errors.on(:email_confirmation)
    assert_equal ["must match password"], rec.errors.on(:password_confirmation)
  end

  def test_plain_ruby_create_only_condition
    rec = build(:create_only, username: "ada")
    refute rec.valid?
    assert_equal ["can't be blank"], rec.errors.on(:password)

    rec.password = "secret"
    rec.save
    rec.password = nil
    assert rec.valid?
  end

  def test_invalid_arguments_raise_argument_error
    rec = ValidationFixtures::Account.new(username: "ada")
    assert_raises(ArgumentError) { rec.validates_presence }
    assert_raises(ArgumentError) { rec.validates_presence(:username, :email, value: "x") }
    assert_raises(ArgumentError) { rec.validates_presence(:ghost) }
    assert_raises(ArgumentError) { rec.validates_length(:username) }
    assert_raises(ArgumentError) { rec.validates_length(:username, min: 3) }
    assert_raises(ArgumentError) { rec.validates_length(:username, minimum: -1) }
    assert_raises(ArgumentError) { rec.validates_length(:username, in: [1, 2]) }
    assert_raises(ArgumentError) { rec.validates_format(:username) }
    assert_raises(ArgumentError) { rec.validates_format(:username, with: /a/, without: /b/) }
    assert_raises(ArgumentError) { rec.validates_format(:username, with: "not-a-regex") }
    assert_raises(ArgumentError) { rec.validates_inclusion(:role) }
    assert_raises(ArgumentError) { rec.validates_inclusion(:role, in: "abc") }
    assert_raises(ArgumentError) { rec.validates_numericality(:age, min: 1) }
    assert_raises(ArgumentError) { rec.validates_numericality(:age, greater_than: "5") }
    assert_raises(ArgumentError) { rec.validates_numericality(:age, in: [1, 2]) }
  end
end
