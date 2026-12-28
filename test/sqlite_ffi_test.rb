# frozen_string_literal: true

require "minitest/autorun"
require "open3"

# Native builds call libsqlite3 through the ffi_func lines in lib/spinoff/sqlite.rb, which
# Spinel does not compare with sqlite3.h. This does: each argument and result must have
# the kind and size the header gives it.
class SQLiteFFITest < Minitest::Test
  SOURCE = File.read(File.expand_path("../lib/spinoff/sqlite.rb", __dir__))
  CALL = /ffi_func :(sqlite3_\w+), (?:%i)?\[([^\]]*)\], :(\w+)/
  CHECK = <<~CPP
    #include <sqlite3.h>
    #include <type_traits>
    struct spec_long; struct spec_int; struct spec_double; struct spec_str; struct spec_binstr;
    template <class S, class T> constexpr bool fits() {
      constexpr bool text = std::is_same<T, const char *>::value || std::is_same<T, const void *>::value;
      if (std::is_same<S, spec_long>::value) return sizeof(T) == sizeof(long) && (std::is_pointer<T>::value || std::is_integral<T>::value);
      if (std::is_same<S, spec_int>::value) return std::is_same<T, int>::value;
      if (std::is_same<S, spec_double>::value) return std::is_same<T, double>::value;
      return text;
    }
    template <class... S> struct Args {
      template <class R, class T, class... A> static constexpr bool match(T (*)(A...)) {
        if constexpr (sizeof...(S) != sizeof...(A)) return false;
        else return fits<R, T>() && (fits<S, A>() && ...);
      }
    };
  CPP

  def test_declarations_match_the_header
    calls = SOURCE.scan(CALL)
    assert_equal SOURCE.scan("ffi_func :sqlite3_").size, calls.size
    refute_empty calls
    checks = calls.map do |name, args, result|
      specs = args.scan(/\w+/).map { |spec| "spec_#{spec}" }.join(", ")
      %(static_assert(Args<#{specs}>::match<spec_#{result}>(&#{name}), "#{name}");)
    end
    checks << %(static_assert(SQLITE_ROW == #{constant(:ROW)} && SQLITE_DONE == #{constant(:DONE)}, "step results");)
    assert_empty compile(checks)
  end

  def test_a_wrong_declaration_is_caught
    refute_empty compile(["static_assert(Args<spec_int>::match<spec_int>(&sqlite3_step));"])
    refute_empty compile(["static_assert(Args<spec_long>::match<spec_int>(&sqlite3_bind_null));"])
  end

  private

  def constant(name) = Integer(SOURCE[/^ +#{name} = (\d+)/, 1])

  def compile(checks)
    out, status = Open3.capture2e("c++", "-std=c++17", "-fsyntax-only", "-x", "c++", "-", stdin_data: CHECK + checks.join("\n"))
    skip "no sqlite3.h" if out.include?("sqlite3.h") && out.match?(/not found|No such file/) && !ENV["CI"]
    status.success? ? "" : out
  end
end
