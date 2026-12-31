require "minitest/autorun"

# What the gem contains, next to what its README and guides send people to.
class PackageTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  FILES = Dir.chdir(ROOT) { Gem::Specification.load("spinoff.gemspec").files }

  def test_every_guide_that_is_linked_is_in_the_gem
    pages = FILES.grep(/\.md\z/) - ["CHANGELOG.md"]
    guides = pages.flat_map do |page|
      links = File.read(File.join(ROOT, page)).scan(/\]\(([^):#]+\.md)(?:#[^)]*)?\)/).flatten
      links.map { |link| File.expand_path(link, "/#{File.dirname(page)}").delete_prefix("/") }
    end
    assert_operator guides.uniq.length, :>, 5
    assert_empty guides.uniq - FILES - ["DEVELOPING.md"] # for work on Spinoff itself, which needs the repository
  end
end
