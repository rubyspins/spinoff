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
      when :unique_plain
        validates_uniqueness :username
      when :unique_case_insensitive
        validates_uniqueness :username, case_sensitive: false
      when :unique_scoped
        validates_uniqueness :code, scope: :role
      when :unique_multi_scope
        validates_uniqueness :code, scope: [:role, :age], case_sensitive: false
      when :unique_allow
        validates_uniqueness :email, allow_nil: true
        validates_uniqueness :bio, allow_blank: true
      when :unique_custom
        validates_uniqueness :username, message: "is already in use"
      end
    end
  end

  class Membership < Base
    table :memberships
    primary_key :org_id, :user_id
    column :org_id, :integer, null: false
    column :user_id, :integer, null: false
    column :handle, :string, null: false

    def validate
      validates_uniqueness :handle, scope: :org_id, case_sensitive: false
    end
  end
end

VALIDATION_FIXTURE_CLASSES = [ValidationFixtures::Base, ValidationFixtures::Account, ValidationFixtures::Membership].freeze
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
      CREATE TABLE memberships (
        org_id INTEGER NOT NULL,
        user_id INTEGER NOT NULL,
        handle TEXT NOT NULL,
        PRIMARY KEY (org_id, user_id)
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

  def test_numericality_non_finite_floats_do_not_raise
    rec = build(:numericality_extra, username: "ada", age: 10, score: Float::INFINITY)
    refute rec.valid?
    assert_equal ["must be in 1..10", "must be even"], rec.errors.on(:score)

    rec = build(:numericality_extra, username: "ada", age: 10, score: -Float::INFINITY)
    refute rec.valid?
    assert_equal ["must be in 1..10", "must be even"], rec.errors.on(:score)

    rec = build(:numericality_extra, username: "ada", age: 10, score: Float::NAN)
    refute rec.valid?
    assert_equal ["is not a number"], rec.errors.on(:score)

    rec = build(:numericality_virtual, username: "ada")
    rec.password = Float::INFINITY
    refute rec.valid?
    assert_equal ["must be an integer"], rec.errors.on(:password)

    # Non-finite float with odd: fails validation cleanly instead of raising FloatDomainError.
    odd_rec = ValidationFixtures::Account.new(username: "ada")
    odd_rec.validates_numericality(:score, value: Float::INFINITY, odd: true)
    assert_equal ["must be odd"], odd_rec.errors.on(:score)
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

  def test_uniqueness_own_row_case_scope_and_composite_key
    first = build(:unique_plain, username: "Ada", email: "ada@example.com")
    first.save

    # Updating the same record leaves its own row out.
    first.check_mode = :unique_plain
    assert first.valid?
    first.update(email: "ada2@example.com")

    # Case-sensitive by default: exact duplicate fails, different case passes.
    dup = build(:unique_plain, username: "Ada")
    refute dup.valid?
    assert_equal ["has already been taken"], dup.errors.on(:username)

    other_case = build(:unique_plain, username: "ada")
    assert other_case.valid?

    # Case-insensitive rejects different case, still excludes own row on update.
    ci_dup = build(:unique_case_insensitive, username: "ADA")
    refute ci_dup.valid?
    assert_equal ["has already been taken"], ci_dup.errors.on(:username)
    first.check_mode = :unique_case_insensitive
    assert first.valid?

    # Single-column scope.
    scoped1 = build(:unique_scoped, username: "u1", role: "admin", code: "x1")
    scoped1.save
    assert build(:unique_scoped, username: "u2", role: "member", code: "x1").valid?
    refute build(:unique_scoped, username: "u3", role: "admin", code: "x1").valid?
    scoped1.check_mode = :unique_scoped
    assert scoped1.valid?

    # Multi-column scope + case_sensitive: false, including nil scope values.
    ms1 = build(:unique_multi_scope, username: "m1", role: "admin", age: 20, code: "Abc")
    ms1.save
    assert build(:unique_multi_scope, username: "m2", role: "admin", age: 21, code: "abc").valid?
    refute build(:unique_multi_scope, username: "m3", role: "admin", age: 20, code: "ABC").valid?

    ms_nil = build(:unique_multi_scope, username: "m4", role: "admin", age: nil, code: "NilScope")
    ms_nil.save
    refute build(:unique_multi_scope, username: "m5", role: "admin", age: nil, code: "nilscope").valid?

    # allow_nil and allow_blank skip the check.
    build(:unique_allow, username: "a1", email: nil, bio: "").save
    assert build(:unique_allow, username: "a2", email: nil, bio: "   ").valid?

    # Custom message.
    custom = build(:unique_custom, username: "Ada")
    refute custom.valid?
    assert_equal ["is already in use"], custom.errors.on(:username)

    # Composite primary key excludes its own row without hiding sibling rows in the same org.
    m1 = ValidationFixtures::Membership.create(org_id: 1, user_id: 10, handle: "Alice")
    assert m1.valid?
    assert ValidationFixtures::Membership.new(org_id: 2, user_id: 10, handle: "alice").valid?
    m2 = ValidationFixtures::Membership.new(org_id: 1, user_id: 11, handle: "alice")
    refute m2.valid?
    assert_equal ["has already been taken"], m2.errors.on(:handle)

    # Unqueryable value on an integer scope column skips the DB lookup cleanly.
    bad_scope = build(:unique_multi_scope, username: "m6", role: "admin", age: "many", code: "Abc")
    refute bad_scope.valid?
    assert_equal ["is not a whole number"], bad_scope.errors.on(:age)
    assert_empty bad_scope.errors.on(:code)

    # On SQLite, case_sensitive: false uses COLLATE NOCASE so a NOCASE index is used.
    @db.run("CREATE INDEX idx_accounts_username_nocase ON accounts (username COLLATE NOCASE)")
    @db.clear_statements!
    refute build(:unique_case_insensitive, username: "ADA").valid?
    sql = @db.instance_variable_get(:@statements).keys.find { |q| q.include?("COLLATE NOCASE") }
    assert sql, "expected COLLATE NOCASE uniqueness query"
    plan = @db.fetch_all("EXPLAIN QUERY PLAN #{sql}", ["ADA"]).map { |r| r["detail"] }.join(" ")
    assert_includes plan, "idx_accounts_username_nocase"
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
    assert_raises(ArgumentError) { rec.validates_length(:username, in: "a"..."z") }
    assert_raises(ArgumentError) { rec.validates_format(:username) }
    assert_raises(ArgumentError) { rec.validates_format(:username, with: /a/, without: /b/) }
    assert_raises(ArgumentError) { rec.validates_format(:username, with: "not-a-regex") }
    assert_raises(ArgumentError) { rec.validates_inclusion(:role) }
    assert_raises(ArgumentError) { rec.validates_inclusion(:role, in: "abc") }
    assert_raises(ArgumentError) { rec.validates_numericality(:age, min: 1) }
    assert_raises(ArgumentError) { rec.validates_numericality(:age, greater_than: "5") }
    assert_raises(ArgumentError) { rec.validates_numericality(:age, in: [1, 2]) }
    assert_raises(ArgumentError) { rec.validates_uniqueness(:ghost) }
    assert_raises(ArgumentError) { rec.validates_uniqueness(:username, scope: :ghost) }
  end
end
