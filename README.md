# kura_sqlite

[![Hex](https://img.shields.io/hexpm/v/kura_sqlite.svg)](https://hex.pm/packages/kura_sqlite)
[![Docs](https://img.shields.io/badge/hex-docs-purple.svg)](https://hexdocs.pm/kura_sqlite)
[![CI](https://github.com/Taure/kura_sqlite/actions/workflows/ci.yml/badge.svg)](https://github.com/Taure/kura_sqlite/actions/workflows/ci.yml)
[![License](https://img.shields.io/hexpm/l/kura_sqlite.svg)](LICENSE)

kura_sqlite is the SQLite backend for [Kura](https://github.com/Taure/kura), the Erlang database layer.

## What is it?

It runs Kura's schemas, changesets, queries and migrations on SQLite
through [esqlite](https://hex.pm/packages/esqlite), which compiles SQLite
in as a NIF (the build needs a C compiler). It ships the pool, driver and
dialect, and `kura_backend_sqlite`, the one name a repo's config points
at. Use it for embedded and single-node applications, tests, or next to a
PostgreSQL repo in the same app.

## Use

```erlang
{deps, [kura, kura_sqlite]}.
```

```erlang
[{kura, [
    {repos, #{
        my_repo => #{
            backend => kura_backend_sqlite,
            database => <<"priv/my_app.db">>,   %% or <<":memory:">>
            pool_size => 4
        }
    }}
]}].
```

kura_sqlite needs kura 2.31.1 or a later 2.x.

## How it differs from PostgreSQL

Schemas, queries, migrations, upserts, `RETURNING`, transactions and
savepoints work as on PostgreSQL. Where SQLite differs:

- Booleans are stored as `0`/`1` and dates and times as text; reads
  through a schema return the Erlang values that were written.
- `decimal` is not exact past 15 significant digits. Keep money in an
  `integer` field of its smallest unit.
- JSON is stored as text. No JSONB operators, arrays, full-text search,
  `DISTINCT ON` or vector search.
- No server-side cursors, so no `kura_stream`; page with `kura_paginator`.
- SQLite locks the whole database, so there are no row locks.
- `<<":memory:">>` is one database per connection.

A query that needs a missing capability raises
`{kura, {unsupported_capability, Capability, kura_pool_sqlite}}`.

## Documentation

- [Capabilities and caveats](guides/caveats.md): every difference, in
  detail
- [Upgrading](guides/upgrading.md)
- [Kura's guides](https://hexdocs.pm/kura) and its
  [compatibility guide](https://hexdocs.pm/kura/compatibility.html)

## License

MIT. See [LICENSE](LICENSE).
