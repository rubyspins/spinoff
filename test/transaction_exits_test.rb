require "minitest/autorun"
require "tmpdir"
require "fileutils"
require_relative "../lib/spinoff"

# Every way out of Database#transaction, checked from a second connection
# (docs/contract.md, "Transactions"). probe/transactions.rb runs the same on both
# native drivers.
class TransactionExitsTest < Minitest::Test
  # A Road halt: an Exception that is not a StandardError.
  class Halt < Exception # rubocop:disable Lint/InheritException
  end

  def setup
    @dir = Dir.mktmpdir("spinoff-tx")
    @path = File.join(@dir, "tx.db")
    @db = Spinoff.sqlite(@path, busy_timeout: 0)
    @db.run("CREATE TABLE t (v INTEGER)")
    @other = Spinoff.sqlite(@path, busy_timeout: 0)
  end

  def teardown
    @other.close
    @db.close
    FileUtils.remove_entry(@dir)
  end

  def rows
    out = []
    @other.each_values("SELECT v FROM t ORDER BY v", []) { |r| out << r[0] }
    out
  end

  def values(sql, binds)
    out = []
    @db.each_values(sql, binds) { |r| out.concat(r) }
    out
  end

  def add(v) = @db.write("INSERT INTO t VALUES (?)", [v])
  def depth = @db.instance_variable_get(:@depth)

  def assert_usable
    @db.transaction { add(99) }
    assert_includes rows, 99
    @db.write("DELETE FROM t WHERE v = 99", [])
    assert_equal 0, depth
  end

  def test_a_normal_end_commits_and_returns_the_block_value
    assert_equal :done, @db.transaction {
      add(1)
      :done
    }
    assert_equal [1], rows
    assert_usable
  end

  def test_next_commits_with_its_value
    assert_equal :next, @db.transaction {
      add(1)
      next :next
    }
    assert_equal [1], rows
  end

  def leave_by_return
    @db.transaction do
      add(1)
      return :returned
    end
    :not_reached
  end

  def test_return_commits
    assert_equal :returned, leave_by_return
    assert_equal [1], rows
    assert_usable
  end

  def test_break_commits
    # break leaves the method that yielded, transaction, with break's value.
    result = @db.transaction do
      add(1)
      break :broke
      add(2)
    end
    assert_equal :broke, result
    assert_equal [1], rows
    assert_usable
  end

  def test_throw_commits
    caught = catch(:out) do
      @db.transaction do
        add(1)
        throw :out, :thrown
      end
    end
    assert_equal :thrown, caught
    assert_equal [1], rows
  end

  def test_a_standard_error_rolls_back_and_is_raised
    error = assert_raises(ArgumentError) do
      @db.transaction do
        add(1)
        raise ArgumentError, "no"
      end
    end
    assert_equal "no", error.message
    assert_equal [], rows
    assert_usable
  end

  def test_an_exception_like_a_road_halt_rolls_back_and_is_raised
    assert_raises(Halt) do
      @db.transaction do
        add(1)
        raise Halt
      end
    end
    assert_equal [], rows
    assert_usable
  end

  def test_rollback_true_rolls_back_every_exit
    assert_equal :kept, @db.transaction(rollback: true) {
      add(1)
      :kept
    }
    [1].each do
      @db.transaction(rollback: true) do
        add(2)
        break
      end
    end
    assert_raises(RuntimeError) do
      @db.transaction(rollback: true) do
        add(3)
        raise "x"
      end
    end
    assert_equal [], rows
    assert_usable
  end

  def test_inner_rollback_outer_commit
    @db.transaction do
      add(1)
      assert_raises(RuntimeError) do
        @db.transaction do
          add(2)
          raise "inner"
        end
      end
      add(3)
    end
    assert_equal [1, 3], rows
  end

  def test_inner_success_outer_rollback
    assert_raises(RuntimeError) do
      @db.transaction do
        @db.transaction { add(1) }
        raise "outer"
      end
    end
    assert_equal [], rows
    assert_usable
  end

  def test_nested_rollback_true_and_break_and_depth
    @db.transaction do
      @db.transaction(rollback: true) { add(1) }
      [1].each do
        @db.transaction do
          add(2)
          break
        end
      end
      assert_equal 1, depth
      add(3)
    end
    assert_equal [2, 3], rows
    assert_equal 0, depth
  end

  def test_immediate_takes_the_write_lock_at_begin
    @db.transaction(immediate: true) do
      assert_raises(Spinoff::DatabaseBusy) { @other.write("INSERT INTO t VALUES (5)", []) }
      add(1)
    end
    assert_equal [1], rows
  end

  def test_a_failed_begin_runs_nothing_and_leaves_depth
    @other.run("BEGIN IMMEDIATE")
    ran = false
    assert_raises(Spinoff::DatabaseBusy) { @db.transaction(immediate: true) { ran = true } }
    @other.run("COMMIT")
    refute ran
    assert_equal 0, depth
    assert_usable
  end

  # Rollback journal: a reader's shared lock makes COMMIT fail with busy_timeout 0.
  def with_reader
    @other.run("BEGIN")
    @other.single_value("SELECT count(*) FROM t", [])
    yield
  ensure
    @other.run("COMMIT")
  end

  def test_a_failed_commit_rolls_back_and_the_next_transaction_works
    with_reader { assert_raises(Spinoff::DatabaseBusy) { @db.transaction { add(1) } } }
    assert_equal [], rows
    assert_usable
  end

  def test_a_failed_commit_after_break_rolls_back_too
    with_reader do
      assert_raises(Spinoff::DatabaseBusy) do
        [1].each do
          @db.transaction do
            add(1)
            break
          end
        end
      end
    end
    assert_equal [], rows
    assert_usable
  end

  def test_a_failed_commit_after_return_rolls_back_too
    with_reader { assert_raises(Spinoff::DatabaseBusy) { leave_by_return } }
    assert_equal [], rows
    assert_usable
  end

  def test_binds_missing_values_are_null_and_never_stale
    assert_equal [1, 2], values("SELECT ?, ?", [1, 2])
    assert_equal [3, nil], values("SELECT ?, ?", [3]), "the second value from the previous call must not stay bound"
    assert_raises(Spinoff::SQLiteError) { @db.single_value("SELECT ?", [1, 2]) }
  end
end
