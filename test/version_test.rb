require "minitest/autorun"
require_relative "../lib/spinoff/version"

# Keeps Spinoff::VERSION, the changelog and the gemspec from drifting apart, so a release
# cannot ship under the previous version's number.
class VersionTest < Minitest::Test
  CHANGELOG = File.read(File.expand_path("../CHANGELOG.md", __dir__))

  def test_source_version_format
    assert_match(/\A\d+\.\d+\.\d+(?:\.dev|\.pre\d+)?\z/, Spinoff::VERSION)
  end

  def test_newest_release_is_dated_and_consistent_with_source
    heading = CHANGELOG[/^## \[(\d+\.\d+\.\d+(?:\.pre\d+)?)\][^\n]*/]
    refute_nil heading, "CHANGELOG.md has no release heading"
    released = heading[/\d+\.\d+\.\d+(?:\.pre\d+)?/]
    if Spinoff::VERSION.end_with?(".dev")
      assert_operator Gem::Version.new(Spinoff::VERSION), :>, Gem::Version.new(released)
    else
      assert_equal Spinoff::VERSION, released
    end
    assert_match(/ - \d{4}-\d{2}-\d{2}\z/, heading, "the release heading needs a date")
  end

  def test_unreleased_comes_first
    assert_operator CHANGELOG.index("## [Unreleased]"), :<, CHANGELOG.index(/^## \[\d/)
  end

  def test_gemspec_uses_the_version
    spec = Gem::Specification.load(File.expand_path("../spinoff.gemspec", __dir__))
    assert_equal Spinoff::VERSION, spec.version.to_s
  end
end
