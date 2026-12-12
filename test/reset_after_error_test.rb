require "minitest/autorun"
require_relative "../lib/spinoff"

# A statement whose step raised is reset before the error leaves Database, so it holds
# no transaction open. probe/busy_reset.rb shows the native consequence: a connection
# locked out of writing after the other writer committed.
class ResetAfterErrorTest < Minitest::Test
  class FailingStatement
    attr_reader :resets

    def initialize = @resets = 0
    def reset = @resets += 1
    def step = raise(Spinoff::DatabaseBusy, "database is locked")
  end

  class Connection
    attr_reader :statement

    def initialize = @statement = FailingStatement.new
    def prepare(_sql) = @statement
    def changes = 0
  end

  def setup
    @connection = Connection.new
    @db = Spinoff::Database.new(@connection)
  end

  def test_write_resets_a_statement_that_raised
    assert_raises(Spinoff::DatabaseBusy) { @db.write("INSERT INTO t VALUES (1)", []) }
    assert_equal 2, @connection.statement.resets # before binding, and after the error
  end

  def test_single_value_resets_a_statement_that_raised
    assert_raises(Spinoff::DatabaseBusy) { @db.single_value("SELECT 1", []) }
    assert_equal 2, @connection.statement.resets
  end
end
