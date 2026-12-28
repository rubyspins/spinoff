source "https://rubygems.org"
gemspec
gem "minitest", "~> 5.25"
gem "rake", "~> 13.0"

group :test do
  gem "pg", "~> 1.5", require: false # optional PostgreSQL driver tests
  gem "sequel", "~> 5.100" # only to produce and read the old-app fixture in test/fixtures
end

# bin/lint
group :lint do
  gem "spin-lint", "~> 0.1", require: false
end
