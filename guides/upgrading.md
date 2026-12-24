# Upgrading

## From 1.2

- **Booleans** bind as 1/0. 1.2 and earlier bound `true`/`false` as the text
  `'true'`/`'false'`, which an INTEGER column keeps as TEXT, so a filter
  on such a column misses the rows they wrote. Repair each boolean column
  once:

  ```sql
  UPDATE "posts" SET "published" = ("published" = 'true') WHERE typeof("published") = 'text';
  ```

- **Dates and datetimes** can now be written and filtered; 1.2 refused
  a date or datetime tuple with `{error, {unsupported_param, N}}`.

## From 0.5

- **`file:` URIs** are refused with `{error, uri_not_supported}`, except
  the in-memory forms listed under [Caveats](caveats.md#caveats). This breaks any other URI
  `database` setting.
- **Checkout waits** for a connection to come free, up to
  `#{timeout => Ms}`, 5000 by default, instead of returning
  `{error, no_conns}` at once. A caller whose time runs out gets
  `{error, checkout_timeout}`; `#{timeout => 0}` keeps the old behaviour.
- **`DROP TABLE`** on a table another table references is refused with
  `{error, {referenced_by, Table, Referencing}}`, so a migration rollback
  that drops a parent before its children fails instead of deleting the
  children's rows. A `DROP TABLE` the check cannot read is refused with
  `{error, unrecognised_drop_table}`, and outside a transaction the check
  and the drop run in one `BEGIN IMMEDIATE` transaction.
- **Dangling symbolic links** as the database path are refused with
  `{error, 14}`. SQLite used to follow the link and create its target.
- **Busy database**: a statement that waits out the busy timeout returns
  `{error, busy}` instead of crashing the caller. esqlite is now `~> 0.10`.
- **Foreign keys** are on for every pooled connection, and the pool opens
  only UTF-8 databases.
- **Parameters** bind by position only. A `{Name, Value}` or
  `{Type, Name, Value}` parameter, which esqlite took as a named bind when
  it came first, and any other value the driver cannot bind, returns
  `{error, {unsupported_param, Index}}` instead of binding or crashing.
- **Byte fields** are written as BLOB instead of TEXT. A row written
  before holds TEXT, which a query on the field no longer matches, and a
  UNIQUE index treats TEXT `'abc'` and BLOB `'abc'` as different values.
  So until a column is converted, an upsert whose conflict target is that
  column misses the old row and inserts a second one, and a lookup finds
  only the new one. See below for how to convert, how to handle rows
  written before converting, and how to check that none are left.
- **Migrations** declare new byte columns with
  `CHECK (typeof(col) IN ('blob', 'null'))`. Columns created before keep
  no check.
- **NULL** reads as `null` in driver results, as kura_postgres returns it,
  instead of `undefined`. Rows loaded through a schema still hold
  `undefined`, and a NULL `{encrypted, _}` field now loads instead of
  crashing. A raw `kura_db:query/3` sees `null`, and so does
  `kura_repo_worker:aggregate/3`: a `sum`, `min`, `max` or `avg` over no
  rows returns `{ok, null}` rather than `{ok, undefined}`.
  `aggregate/4` returns its default for either.
- **Row counts**: an `INSERT`, `UPDATE`, `DELETE` or `REPLACE` without
  `RETURNING`, also after a `WITH`, reports the rows it changed, so
  `update_all`, `delete_all` and `insert_all` return the real count
  instead of `{ok, 0}`.
- **Raw query results**: a raw `kura_db:query/3` write without
  `RETURNING` now reports its real `num_rows` instead of 0, and a
  `WITH ... SELECT` reports `command := select` instead of `other`.
  Callers matching on the old values need updating.

### Converting byte columns

Convert every `binary`, encrypted and BLOB custom column before
the new version writes anything. The safest way is a kura migration
that ships in the same deploy, so it runs before any other write:

```erlang
up() ->
    [{execute, ~"UPDATE t SET col = CAST(col AS BLOB) WHERE typeof(col) = 'text'"}].

down() ->
    [].
```

On a UTF-8 database the cast keeps the bytes exactly as they are.

If the new version has already written to a UNIQUE column, the column
can hold the same bytes twice, once as TEXT and once as BLOB, and the
conversion fails with `UNIQUE constraint failed`. To list the pairs:

```sql
SELECT old.rowid AS text_row, new.rowid AS blob_row
FROM t AS old
JOIN t AS new ON new.col = CAST(old.col AS BLOB)
WHERE typeof(old.col) = 'text' AND typeof(new.col) = 'blob';
```

For each pair, keep one row and delete the other, first moving over
anything that references the row you delete. The BLOB row is the newer
one. Then run the conversion.

After the upgrade, check that no byte column still holds TEXT, for
example when the application starts, and refuse to serve until it does
not:

```erlang
ok = kura_sqlite:check_blob_columns(my_repo, [my_user, my_api_key]).
```

It returns `{error, [{text_in_blob_column, Table, Column}]}` for each
column that still holds a TEXT value, and
`{error, [{check_failed, Table, Column, Reason}]}` for one it could not
read. A column created by an earlier kura_sqlite has no CHECK, so raw
SQL can still write TEXT to it; to add one, rebuild the table as SQLite's
[ALTER TABLE](https://www.sqlite.org/lang_altertable.html#otheralter)
page describes.
