# Developing Spinoff

## How it stays compilable

- No `method_missing`, string `eval`, `define_method`, runtime `extend` or computed
  `send`; requires are literal.
- Values are always bound through `?` placeholders. `sql` writes them in only for reading.
- Statements are prepared once per SQL text and reused, up to 256 per connection.
- Rows are Hashes of Integer, Float, String or nil.
- `Spinoff::SQLite` defaults to the FFI adapter on Spinel. It avoids retaining Ruby C API
  handles per row. With `-D SPINOFF_BUNDLED_SQLITE`, it uses the compiler's bundled sqlite3
  package and the same adapter as CRuby. The flag selects the adapter at build time.

## Verify

```bash
bundle exec rake test                               # CRuby (SQLite)
SPINOFF_PG_URL=postgres://... bundle exec rake test # CRuby (SQLite + PostgreSQL)
bundle exec rbs -I sig validate                     # the RBS signatures in sig/
SPINEL_ROOT=/path/to/spinel bin/probe
SPINEL_ROOT=/path/to/spinel bin/probe --rbs         # the FFI probes built with sig/
SPINEL_ROOT=/path/to/spinel bin/probe --bundled-sqlite
SPINEL_ROOT=/path/to/spinel SPINOFF_PG_URL=postgres://... bin/probe --postgres
```

The probes compare native output with CRuby. `--rbs` builds the FFI probes with the
signatures in `sig/` (`--no-inline-rbs --rbs sig --strict-rbs`, and the C compiled with
`-DSP_RBS_CHECK`), so a signature the code contradicts or drops fails the build, and a
value that reaches a signed slot with another type aborts the run; its outputs go to
build/rbs. The default probe covers datasets, migrations,
models and typed date columns. The bundled adapter probe covers datasets and migrations and
requires the compiler's sqlite3 C extension. On [Spinoff’s CI revision](https://github.com/rubyspins/spinel/commit/4179478788f298873e8206d07c503f664bd90723),
the bundled package refuses models and date columns: Spinel's date package, which it loads
with `Date`, has conditional defs (`packages/date/date/time.rb`). Use the default adapter
for native models. docs/contract.md lists the exact bundled subset. The two modes write to
build/ffi and build/bundled, so both sets of outputs survive a run of the other.

CI runs the tests and the CRuby side of the probe on Ruby 3.3, 3.4 and 4.0, and both
native modes on macOS arm64 and Linux amd64 (`.github/workflows/ci.yml`), the bundled one
only after a merge to `main`. CI checks the compiler revision and
archives each driver’s text output and compiler logs separately. Run both modes locally
before a release.

## Versioning

Spinoff follows [Semantic Versioning](https://semver.org). `Spinoff::VERSION` is the
current version and [CHANGELOG.md](CHANGELOG.md) records each release. To release, move
the Unreleased entries under a new dated `## [X.Y.Z] - YYYY-MM-DD` heading, set
`Spinoff::VERSION` to match. For a numeric release, update `spin.toml` too. Tag the merged
commit `vX.Y.Z` and push the tag. A prerelease is `X.Y.Z.preN`, with the same steps. Apps pin a tag, never a branch.

The Release workflow (`.github/workflows/release.yml`) then builds the gem with `bin/package`,
pushes it to RubyGems and publishes the GitHub release with the version's changelog notes,
so the two always match. Never `gem push` by hand.

`rdoc --server` previews the API reference at http://localhost:4000 (RDoc 8.1 or later). The released one is at https://rubyspins.org/api/spin-off/.

## Spin index preparation

The default native SQLite driver links the system SQLite library. To test the
bundled driver, pass `-D SPINOFF_BUNDLED_SQLITE` after `--` in the build command.
Use `spinoff` or `spin-off` to load the library. The compiled subpaths include
`spinoff/sqlite`, `spinoff/migration` and the optional `spinoff/postgres`
(requires libpq on native builds and the `pg` gem on CRuby). The model emitter
runs on the host.

Test the optional `spinoff/model` import separately with the pinned compiler.
The upstream compiler at `04418afb1d` rejected dynamically named
`define_method` calls when the consumer required `spinoff` and then
`spinoff/model`.

For a local index check, add `probe/index_consumer.rb` as the test or executable
of a fresh app and add `spin-off` from a disposable index. Compare its output
against `probe/index_consumer.expected` in both SQLite build modes. Use a
manifest with the chosen numeric release version at the commit being indexed.
