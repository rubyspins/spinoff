require "minitest/autorun"
require "open3"
require "tmpdir"
require "fileutils"
require "rbconfig"

# The gem is spin-off and the library is spinoff. Bundler.require loads a gem by its name,
# so a bare `gem "spin-off"` needs lib/spin-off.rb, which forwards to lib/spinoff.rb. Every
# case runs in a fresh process: a load in this one would hide a missing entry point.
class EntryPointTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  PROBE = 'db = Spinoff.sqlite(":memory:"); print db.single_value("SELECT ?", [Spinoff::VERSION])'
  # Where this suite's gems are (CI's bundler cache keeps them in vendor/bundle), so the
  # fresh processes can find sqlite3 without this process's bundle.
  GEM_PATH = ([Bundler.bundle_path.to_s] + Gem.path).uniq.join(File::PATH_SEPARATOR)

  def setup
    @dir = Dir.mktmpdir("spinoff-entry")
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def run_ruby(*args, env: {})
    out, err, status = Bundler.with_unbundled_env do
      Open3.capture3({"GEM_PATH" => GEM_PATH}.merge(env), RbConfig.ruby, "-W:no-experimental", *args, chdir: @dir)
    end
    [out, err.lines.reject { |l| l.include?("RDoc::") || l.include?("rdoc") }.join, status]
  end

  # Bundler.require in an app whose Gemfile has gem_line, against this checkout.
  def bundler_require(gem_line)
    File.write(File.join(@dir, "Gemfile"), "source \"https://rubygems.org\"\n#{gem_line}\n")
    env = {"BUNDLE_GEMFILE" => File.join(@dir, "Gemfile"), "BUNDLE_PATH" => nil, "BUNDLE_FROZEN" => nil,
           "GEM_PATH" => GEM_PATH}
    _, err, status = Bundler.with_unbundled_env do
      Open3.capture3(env, "bundle", "install", "--local", "--quiet", chdir: @dir)
    end
    assert status.success?, "bundle install --local: #{err}"
    run_ruby("-e", "require \"bundler/setup\"; Bundler.require; #{PROBE}", env: env)
  end

  def test_a_bare_gem_line_loads_spinoff_with_bundler_require
    out, err, status = bundler_require("gem \"spin-off\", path: #{ROOT.inspect}")
    assert status.success?, err
    assert_equal require_version, out
  end

  def test_require_spinoff_in_the_gemfile_still_works
    out, err, status = bundler_require("gem \"spin-off\", path: #{ROOT.inspect}, require: \"spinoff\"")
    assert status.success?, err
    assert_equal require_version, out
  end

  def test_require_spinoff_is_the_library
    out, err, status = run_ruby("-I", File.join(ROOT, "lib"), "-e", "require \"spinoff\"; #{PROBE}")
    assert status.success?, err
    assert_equal require_version, out
  end

  def test_both_names_load_the_library_once
    script = "require \"spin-off\"; require \"spinoff\"; require \"spin-off\"; " \
             "print $LOADED_FEATURES.count { |f| f.end_with?(\"/lib/spinoff.rb\") }"
    out, err, status = run_ruby("-w", "-I", File.join(ROOT, "lib"), "-e", script)
    assert status.success?, err
    assert_equal "1", out
    refute_match(/already initialized|method redefined/, err)
  end

  def test_sql_is_defined_only_by_its_own_require
    script = "require \"spinoff\"; print defined?(SQL).inspect; " \
             "require \"spinoff/sql\"; print SQL.equal?(Spinoff)"
    out, err, status = run_ruby("-w", "-I", File.join(ROOT, "lib"), "-e", script)
    assert status.success?, err
    assert_equal "niltrue", out
    refute_match(/already initialized|method redefined/, err)
  end

  def test_requiring_sql_alone_loads_the_library
    out, err, status = run_ruby("-I", File.join(ROOT, "lib"), "-e", "require \"spinoff/sql\"; #{PROBE}")
    assert status.success?, err
    assert_equal require_version, out
  end

  # Spin puts the package's root on the load path, not lib/, so what an app requires needs a file there.
  def test_spin_finds_what_an_app_requires
    %w[data_version migration model sql sqlite].each do |name|
      assert_path_exists File.join(ROOT, "spinoff", "#{name}.rb"), name
      _, err, status = run_ruby("-I", ROOT, "-e", "require \"spinoff\"; require \"spinoff/#{name}\"")
      assert status.success?, "#{name}: #{err}"
    end
  end

  def test_the_package_ships_the_entry_point
    spec = Gem::Specification.load(File.join(ROOT, "spinoff.gemspec"))
    assert_includes spec.files, "lib/spin-off.rb"
    assert_includes spec.files, "lib/spinoff.rb"
    assert_includes spec.files, "lib/spinoff/sql.rb"
  end

  def require_version
    require_relative "../lib/spinoff/version"
    Spinoff::VERSION
  end
end
