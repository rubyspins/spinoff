<p align="center">
  <img src="docs/assets/spinoff-logo.png" alt="Spinoff" width="160">
</p>

# Spinoff

[![CI](https://github.com/rubyspins/spinoff/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/rubyspins/spinoff/actions/workflows/ci.yml)

A SQLite toolkit for Ruby with a [Sequel](https://sequel.jeremyevans.net)-style dataset API
that [Spinel](https://github.com/matz/spinel), matz's ahead-of-time Ruby compiler, compiles
to a native executable. The same code runs on CRuby and as one native binary. Spinoff is
not a port of Sequel and shares no code with it.

- **Sequel's dataset shape in plain Ruby:** immutable, chainable `where`, `exclude`, `order`,
  joins, aggregates, upserts and transactions, with every value bound through `?`
  placeholders.
- **Migrations compiled into the binary:** a literal list that continues Sequel's
  `schema_info`, so a database Sequel migrated carries on where it stopped.
- **One source, two runtimes:** the test suite runs on CRuby. `bin/probe` compares CRuby
  and native output byte for byte for each supported probe.

## Install

The gem is `spin-off` (the name `spinoff` on rubygems.org is an unrelated gem); the library
is `require "spinoff"`. Spinoff is experimental: before 1.0 a minor release may change the
API, and RubyGems has only prereleases so far. Ruby 3.3+:

```sh
bundle add spin-off
```

A bare `gem "spin-off"` is enough for `Bundler.require`: the gem's `lib/spin-off.rb` loads
`spinoff`. Packages built before 0.8.4 have no such file, so with one of those write
`gem "spin-off", require: "spinoff"`, which keeps working afterwards too.

On CRuby, Spinoff uses the sqlite3 gem. The default Spinel build calls libsqlite3 through FFI.
For datasets and migrations, `spinel -D SPINOFF_BUNDLED_SQLITE app.rb` selects Spinel's bundled
sqlite3 package while keeping the same API and SQLite migration history.
Use the default FFI adapter for native apps that use `Spinoff::Model` including typed date and
datetime attributes. The bundled build refuses the model and date probes ([docs/contract.md](docs/contract.md)
lists the exact bundled subset).

PostgreSQL support is opt-in and experimental: add `gem "pg"` on CRuby (native builds link
libpq), `require "spinoff/postgres"` after `spinoff`, then connect with
`Spinoff.postgres("postgres://localhost/app")` ([docs/contract.md](docs/contract.md) lists
the differences from SQLite).

## Quick start

```ruby
require "spinoff"

DB = Spinoff.sqlite("app.sqlite3")
Spinoff::Migrator.run(DB, [
  Spinoff::Migration.new(1) do |schema|
    schema.create_table(:items) do |t|
      t.primary_key :id
      t.string :name, null: false
      t.integer :price
    end
  end
])

items = DB[:items]
items.insert(name: "Pen", price: 120)
items.where("price > ?", 100).order(Spinoff.desc(:price)).limit(10).all
# [{"id" => 1, "name" => "Pen", "price" => 120}]
```

![Spinoff](docs/assets/spinoff-banner.png)

## Documentation

- [Documentation Index](docs/README.md)
- [Getting Started](docs/getting-started.md) (datasets, writes, transactions)
- [Migrations](docs/migrations.md) (compiled-in migrations, backups, Sequel compatibility)
- [Upgrading and restoring](docs/recovery.md) (the rehearsed restore runbook)
- [Coming from Sequel](docs/coming-from-sequel.md) (what maps across, and what does not)
- [Developing](DEVELOPING.md) (how it stays compilable, verification, releases)
- [Changelog](CHANGELOG.md)

Spinoff grew out of [Spin Road](https://github.com/rubyspins/spin-road), whose
`docs/sequel-on-spinel.md` records why porting Sequel itself is not practical.

## License

MIT, as Sequel is. See [LICENSE](LICENSE).
