<p align="center">
  <img src="docs/assets/spinoff-logo.png" alt="Spinoff" width="160">
</p>

# Spinoff

[![CI](https://github.com/rubyspins/spinoff/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/rubyspins/spinoff/actions/workflows/ci.yml)

A database toolkit for Ruby with a [Sequel](https://sequel.jeremyevans.net)-style dataset API
that [Spinel](https://github.com/matz/spinel), matz's ahead-of-time Ruby compiler, compiles
to a native executable. The same code runs on CRuby and as one native binary. Spinoff is
not a port of Sequel and shares no code with it.
It uses SQLite by default; `require "spinoff/postgres"` adds PostgreSQL.

- **Sequel's dataset shape in plain Ruby:** immutable, chainable `where`, `exclude`, `order`,
  joins, aggregates, upserts and transactions, with every value bound through `?`
  placeholders. Each connection keeps up to 256 prepared statements (`statement_cache_size:`).
- **Migrations compiled into the binary:** a literal list that continues Sequel's
  `schema_info`, so a database Sequel migrated carries on where it stopped.
- **One source, two runtimes:** the test suite runs on CRuby. `bin/probe` compares CRuby
  and native output byte for byte for each supported probe.

## Install

The gem is `spin-off` (the name `spinoff` on rubygems.org is an unrelated gem); the library
is `require "spinoff"`. Spinoff is experimental: before 1.0 a minor release may change the
API. Ruby 3.3+:

```sh
bundle add spin-off
```

A bare `gem "spin-off"` is enough for `Bundler.require`: the gem's `lib/spin-off.rb` loads
`spinoff`.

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

## Type signatures

The gem ships RBS signatures in `sig/spinoff.rbs` for the stable surface of
[docs/contract.md](docs/contract.md): the SQLite connection and its statements, `Database`,
`Dataset`, the expression helpers, the errors, migrations, the schema builder and
`Spinoff::Model` (`ModelDataset`, `ModelQuery`). The PostgreSQL driver has none yet.
Editors and type checkers that read RBS pick them up from the installed gem, and
`rbs -I sig validate` checks them.

Spinel can take them too. It trusts a signature and emits native code from it, so pass
`--strict-rbs` with it, which refuses a build where the code contradicts or silently
drops a signature, and `--no-inline-rbs`, which keeps the annotations inside Spinel's own
date package out of a model build:

```sh
lib() { ruby -e "print Gem::Specification.find_by_name('$1').full_gem_path"; }
spinel --strict-require --no-inline-rbs --rbs "$(lib spin-off)/sig" --strict-rbs \
  -I "$(lib spin-off)/lib" app.rb -o app
```

Values Spinoff takes in several shapes, such as a column (Symbol, String or Identifier), a
condition or a bound value, are `untyped`, and so are rows' values and what
`single_value`, `first` and the aggregates return. Keep `sig/` in step with the code: a
wrong signature is a wrong native program.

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
items.where(Spinoff[:price] > 100).order(Spinoff.desc(:price)).limit(10).all
# [{"id" => 1, "name" => "Pen", "price" => 120}]
```

`require "spinoff/sql"` adds `SQL` as a shorter name in expressions: `where(SQL[:price] > 100)`.

![Spinoff](docs/assets/spinoff-banner.png)

## Documentation

- [Documentation Index](docs/README.md)
- [Getting Started](docs/getting-started.md) (datasets, writes, transactions)
- [Reusable queries](docs/queries.md) (built once, run on any connection)
- [Migrations](docs/migrations.md) (compiled-in migrations, backups, Sequel compatibility)
- [PostgreSQL](docs/postgres.md) (arrays, jsonb, row locks, schemas, notifications)
- [Upgrading and restoring](docs/recovery.md) (the rehearsed restore runbook)
- [Models](docs/models.md) (ActiveRecord- and Sequel-style models, joins, associations, validations)
- [Coming from Sequel](docs/coming-from-sequel.md) (what maps across, and what does not)
- [Coming from ActiveRecord](docs/coming-from-activerecord.md) (Rails 8 ActiveRecord next to Spinoff)
- [Developing](DEVELOPING.md) (how it stays compilable, verification, releases)
- [Changelog](CHANGELOG.md)

Spinoff grew out of [Spin Road](https://github.com/rubyspins/spin-road), a web framework that uses it.

## License

MIT, as Sequel is. See [LICENSE](LICENSE).
