# Capabilities and caveats

What kura_sqlite supports and where SQLite behaves differently from PostgreSQL.

## What works

Working: schemas, queries, migrations, `INSERT … ON CONFLICT`,
`RETURNING`, transactions, JSON storage as TEXT, boolean as `0`/`1`,
dates and datetimes as TEXT.

Not yet: `kura_sandbox` test fixtures, JSONB operators (`->`, `->>`,
`@>`), arrays.

`kura_pool_sqlite:capabilities/0`:

```
[returning, json, partial_indexes, window_functions, transactions, savepoints,
 prepared_statements]
```

PG-only features (`advisory_locks`, `listen_notify`, `arrays`, `jsonb`,
`select_for_update_skip_locked`, `row_locks`, `distinct_on`, `cursors`,
`concurrent_indexes`, `full_text_search`, `vector`) are deliberately absent;
`kura_pool_sqlite:capability_model/0` names the revision of kura's checks the
list is written against: model 1. Consumers that require them refuse
to start on this backend via `kura_capabilities:require/2`, and kura
refuses a query that needs one with
`{kura, {unsupported_capability, Capability, kura_pool_sqlite}}`.

## Caveats

- **Booleans** are written and filtered as INTEGER 0/1: `true` and
  `false` bind as 1 and 0, and so does a `~"1"`/`~"0"` filter value.
- **Dates and datetimes** are written and filtered as TEXT: a
  `{{Y, M, D}, {H, Mi, S}}` datetime binds as `YYYY-MM-DD HH:MM:SS` (the
  form of SQLite's `datetime()` and `CURRENT_TIMESTAMP`) and a `{Y, M, D}`
  date whose year is above 24 as `YYYY-MM-DD`. Any other three-integer
  tuple that is a time of day (`{H, M, S}` up to `{23, 59, 60}`, or
  `{24, 0, 0}`) binds as `HH:MM:SS`, so a `time` field is written and
  filtered as TEXT too. A date in the years 0 to 23 has that shape, and
  the driver binds it as a time. Through a schema it stays a date: a date
  of the years 0 to 24 written to a `date` field, or compared with one of
  the query's `from` schema, is bound as `YYYY-MM-DD`. In a raw statement,
  a having or a condition on a joined schema's field, pass such a date as
  text.
  A binary datetime filter value is compared as text, so it matches only
  a row stored in the same form (`~"2024-01-02 01:00:00"`, not
  `~"2024-01-02T01:00:00Z"`). A day the month does not have
  (`{2024, 2, 30}`), a minute over 59 or a second over 60 is refused; a
  datetime at `24:00:00` or on a leap second is stored as the next day
  or minute, as kura's cast reads it.
- **Reads** through a schema return the values that were written: kura
  2.31 asks `kura_dialect_sqlite:load_stored/2` for each value, which turns
  a stored 0/1 into `false`/`true` and a stored date, time or datetime into
  its tuple. Text in such a column that is not a date or time stays text. A
  raw `kura_db:query/3`, which has no schema, returns the stored forms.
- **Decimals** are not exact. A `decimal` column is `NUMERIC`, which holds
  an integer or a 64-bit float: `1.25` reads back as `1.25`, `2.0` as the
  integer `2`, and a value of more than 15 significant digits is rounded
  when it is stored, also when it is written as text
  (`'12345678901234567.89'` is held as `12345678901234568`). Keep an exact
  amount in an `integer` field of its smallest unit.
- **JSON** values store as TEXT. JSONB operators (`->`, `->>`, `@>`)
  are not available; use Erlang map operations after decoding.
- **Arrays** are unsupported. A migration declaring an `{array, Inner}`
  column, and a write of a list to an array field, raise
  `{kura_sqlite, {unsupported_type, {array, Inner}}}`.
- **`like` and `ilike`** both compile to `LIKE ? ESCAPE '\'`. SQLite's
  `LIKE` ignores the case of ASCII letters, so `like` matches what `ilike`
  does, and neither folds a letter outside ASCII (`å` does not match `Å`).
  The backslash escapes `%` and `_`, as on Postgres, so
  `kura_query:escape_like/1` works.
- **Literal text matches**: `contains`, `starts_with` and `ends_with`
  compile to `GLOB` and match case exactly. `icontains`, `istarts_with`
  and `iends_with` compile to `LIKE` and ignore the case of ASCII letters
  only.
- **Row locks**: SQLite locks the whole database, so `kura_query:lock/2`
  raises `{kura, {unsupported_capability, row_locks, kura_pool_sqlite}}`
  (`select_for_update_skip_locked` for a lock that skips locked rows),
  whichever form the lock is given in: a term, a map, a list or text.
  `kura_query:distinct/2` with fields (`DISTINCT ON`) raises the same
  error with `distinct_on`, and `{Field, matches, Query}` with
  `full_text_search`.
- **`insert_all`** binds at most 32766 values in one statement
  (`SQLITE_MAX_VARIABLE_NUMBER`). More raises
  `{kura, {too_many_parameters, Count, 32766}}`; split the list.
- **`kura_stream`** declares a server-side cursor, which SQLite does not
  have: `kura_stream:stream/3,4` raises
  `{kura, {unsupported_capability, cursors, kura_pool_sqlite}}` before it
  runs a statement.
- **Constraint errors** become changeset errors, as on Postgres: a unique
  or not-null violation lands on its field, a check on the field its
  changeset declares it for. SQLite does not name the foreign key that
  failed, so that one lands on `base`. A raw `kura_db:query/3` returns
  `{error, {pgsql_error, #{code := ~"23505", ...}}}` with the PostgreSQL
  code; see "Errors" in `kura_driver_sqlite`. Before, it returned the SQLite
  result code (`{error, 2067}`), which other failures still do.
- **Composite primary and foreign keys** work the same as on Postgres
  (SQLite supports `PRIMARY KEY (a, b)` and row-value `IN`).
- **Foreign keys** are enforced. The pool turns `PRAGMA foreign_keys` on
  for every connection it opens, so `ON DELETE` rules fire and a reference
  to a missing row is refused. SQLite leaves enforcement off by default,
  so a database written without it can hold rows whose references are
  already broken; `PRAGMA foreign_key_check` lists them. Dropping a table
  that other tables reference is refused with
  `{error, {referenced_by, Table, Referencing}}`, as Postgres refuses it,
  rather than letting SQLite delete its rows and run their `ON DELETE`
  rules. `PRAGMA foreign_keys` has no effect inside a transaction and every
  kura migration runs in one, so rebuild a referenced table outside a
  migration; `kura_driver_sqlite`'s documentation has the steps.
- **Checkout waits** up to `#{timeout => Ms}` (5000 by default, or
  `infinity`) for a connection to come free, then returns
  `{error, checkout_timeout}`, as `kura_pool_minato` does.
  `#{timeout => 0}` does not wait and returns `{error, no_conns}`, and so
  does a checkout when no connection is out to come back. A process that
  already holds the last connection and checks out again waits for the
  whole timeout.
- **UTF-8 only.** `start_pool/2` refuses a database in another encoding
  with `{error, {unsupported_encoding, Encoding}}`.
- **Byte fields** (`binary`, `{encrypted, Inner}` and
  `{encrypted, Inner, Opts}`, and `{custom, Mod}` types
  whose `sqlite_type/0` is `BLOB`) are stored as BLOB, so `typeof(col)` is
  `'blob'` and the bytes do not depend on the database encoding. Queries
  on them compare against `CAST(? AS BLOB)`, including conditions on a
  byte column of a joined schema. Other binaries are stored as TEXT, and
  so are these: values written to a table named by atom or binary rather
  than a schema (including a many-to-many join table whose `join_through`
  is a binary), and values of a field, other than an encrypted one, whose
  name contains `?`. In raw SQL, pass `{blob, Bin}` to bind a BLOB.
- **Encrypted fields** cannot be compared in a query. A where or having
  condition on an encrypted field other than `is_nil`, `is_not_nil` and a
  deterministic lookup raises
  `{kura_sqlite, {encrypted_field_in_where, Field}}`, since a value
  encrypted under a fresh nonce never equals the stored ciphertext and the
  plaintext would go out with the query's parameters. An encrypted type
  kura reports `unsupported` raises
  `{kura_crypto, unsupported_encrypted_type}` when a migration declares
  it, as on Postgres.
- **Arrays of encrypted values** are not supported on SQLite. A migration
  declaring one, and a write of a list to one, raise
  `{kura_sqlite, {unsupported_type, {array, Inner}}}`, and a where or
  having condition on one other than `is_nil` and `is_not_nil` raises
  `{kura_sqlite, {encrypted_field_in_where, Field}}`.
- **Deterministic lookups**: the `encrypted_in` and `encrypted_not_in`
  conditions kura builds for a deterministic field
  (`{encrypted, Inner, #{mode => deterministic}}`) compile to `IN` and
  `NOT IN` over `CAST(? AS BLOB)`, one per ciphertext. A lookup on any
  other field raises `{kura_sqlite, {unsupported_blob_condition, Field, Op}}`:
  a randomized encrypted field, an `unsupported` encrypted type, an array
  of an encrypted type, a `binary`, TEXT or other non-encrypted field, a
  field of a table named by atom or binary, and a field whose name
  contains `?`.
- **Byte columns refuse TEXT.** A byte column a kura migration creates,
  with `create_table` or `add_column`, is declared
  `BLOB CHECK (typeof(col) IN ('blob', 'null'))`, so a TEXT value written
  by raw SQL is refused rather than stored next to a BLOB with the same
  bytes, and its `default` is written as a BLOB literal of the same bytes.
  The check is left off a column whose name contains `?`.
- **Vector distance** is unsupported. A query with `kura_query:distance/3`
  in its select, order, where or having raises
  `{unsupported, vector_distance}`, before any SQL reaches SQLite.
- **Joins and CTEs by name.** A `from` or join target named by atom or
  binary rather than a schema module, or a CTE, has no field types, so a
  where-condition on one of its BLOB columns binds TEXT. SQLite orders
  every BLOB after every TEXT value, so on such a column the exclusion
  operators `!=`, `not_in` and `NOT (=)`, and `>` and `>=`, match every
  row, while `=`, `in`, `<` and `<=` match none. Join the schema module,
  or write the condition as a fragment with `CAST(? AS BLOB)`.
- **Database paths** must name a regular file the node can read, or a
  missing file in a directory the node can read and write, which SQLite
  then creates. A directory, a missing directory, a dangling symbolic link,
  a path that comes to 500 bytes or more once made absolute and its
  symbolic links followed, or one that takes more than 100 symbolic links
  is refused with `{error, 14}`. A path holding a NUL byte, or a string
  path holding a character above 255, is refused with
  `{error, invalid_filename}`.
- **Failed opens.** esqlite 0.10.0 frees the handle twice when an open
  fails, which can corrupt the node's memory. The path checks keep bad
  paths away from it, but an open can still fail on a good path, for
  example when the node runs out of file descriptors. Give the node a
  generous `nofile` limit. The fix is in mmzeeman/esqlite#108.
- **In-memory `file:` URIs** need an esqlite built with
  `SQLITE_USE_URI`, as the default build is. Without it SQLite treats the
  URI as a file name.
- **`file:` URIs** are refused with `{error, uri_not_supported}`, since
  SQLite resolves them in ways the pool cannot check before opening. The
  in-memory forms are allowed: `file::memory:`, optionally with
  `?cache=shared` or `?cache=private`, and `file:Name?mode=memory`, `Name`
  made of ASCII letters, digits, `_`, `-` and `.`, optionally with
  `cache=shared` or `cache=private`.
- **In-memory** (`<<":memory:">>`) is per-connection. Use `pool_size: 1`
  if multiple checkouts must observe the same data, a shared-cache URI
  such as `<<"file:my_db?mode=memory&cache=shared">>`, or a file path.
