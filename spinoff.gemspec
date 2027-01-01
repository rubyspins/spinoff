require_relative "lib/spinoff/version"

Gem::Specification.new do |s|
  s.name = "spin-off"
  s.version = Spinoff::VERSION
  s.summary = "Sequel-like datasets, models and migrations that Spinel compiles natively"
  s.description = "Immutable, chainable datasets (where, exclude, select, order, limit, insert, " \
                  "update, delete, transactions) over prepared statements, written without " \
                  "metaprogramming so the same code runs on CRuby and as a Spinel native binary."
  s.authors = ["Spinoff contributors"]
  s.license = "MIT"
  s.homepage = "https://github.com/rubyspins/spinoff"
  s.metadata = { "changelog_uri" => "https://github.com/rubyspins/spinoff/blob/main/CHANGELOG.md",
                "source_code_uri" => "https://github.com/rubyspins/spinoff",
                "rubygems_mfa_required" => "true" }
  s.files = Dir["lib/**/*.rb", "spinoff/*.rb", "sig/**/*.rbs"] + ["spin.toml", "spinoff.rb", "spin-off.rb"] +
            ["README.md", "LICENSE", "CHANGELOG.md"] + Dir["docs/*.md"] # guides for people and agents without a connection
  s.required_ruby_version = ">= 3.4"
  s.add_dependency "sqlite3", ">= 2.0" # Spinel bundles sqlite3 for builds that select it
  # rbs -I sig validate checks the signatures in sig/ (CI runs it).
  s.add_development_dependency "rbs", ">= 3.4", "< 5"
end
