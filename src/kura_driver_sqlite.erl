-module(kura_driver_sqlite).
-moduledoc """
SQLite driver impl using [esqlite](https://hex.pm/packages/esqlite).

Wraps `esqlite3:q/3` and `esqlite3:exec/2` behind the `kura_driver`
behaviour so kura code does not need to know which client library is
in use.

## Result shape

Returns `#{rows := Rows, num_rows := N, command := C}`, the shape the
other kura drivers return. `Rows` are maps keyed by column name, and a
NULL column value is `null`, as kura expects of every driver. A column
name that is already an atom, such as a schema field or an alias the
calling code matches on, is the atom; any other name stays a binary, so
a query can never grow the atom table.
`command` is one of `select | insert | update | delete | other`, read
from the statement's leading keyword, `REPLACE` counting as `insert`.
After a leading `WITH` it is read from the keyword that follows the
common table expressions. `num_rows` is the number of rows returned,
except for an `INSERT`, `UPDATE` or `DELETE` without `RETURNING`, where
it is the number of rows the statement changed, as Postgres reports it.

## Parameters

Parameters bind by position: `undefined` or `null` as NULL, a 64-bit
integer as INTEGER, a float as REAL, a binary or iodata list as TEXT, any
other atom as the TEXT of its name, and `{blob, Bin}` as a BLOB.
`{text, T}`, `{int, I}` (32-bit), `{int64, I}` and `{float, F}` bind as
esqlite binds them. `kura_dialect_sqlite` passes the values of byte-typed
schema fields as `{blob, Bin}`; raw SQL can do the same. Any other
parameter, including an integer out of range or a list that is not
iodata, returns `{error, {unsupported_param, Index}}`, `Index` counting
from 1.
esqlite's named binding is not used, so no parameter can choose the
placeholder it binds to.

## Byte columns

A byte column that `kura_migrator` creates, in `CREATE TABLE` or
`ALTER TABLE ... ADD COLUMN`, gets `CHECK (typeof(col) IN ('blob',
'null'))`; see `kura_dialect_sqlite:blob_checks/1`. A statement holding a
byte column whose name cannot be read returns
`{error, unrecognised_blob_column}`.

## Errors

A statement that fails returns `{error, Reason}`, `Reason` being the
SQLite result code for most failures. A statement that waits out the
connection's busy timeout returns `{error, busy}`.

A statement a constraint refuses returns `{error, {pgsql_error, Fields}}`,
the form `kura_repo_worker` turns into a changeset error. SQLite names
what failed only in its message, so `Fields` is read from it:

| SQLite message | `Fields` |
| --- | --- |
| `UNIQUE constraint failed: t.a, t.b` | `code => ~"23505"`, `table => ~"t"`, `constraint` as below |
| `UNIQUE constraint failed: index 'i'` | `code => ~"23505"`, `constraint => ~"i"` |
| `NOT NULL constraint failed: t.c` | `code => ~"23502"`, `table => ~"t"`, `column => ~"c"` |
| `CHECK constraint failed: name` | `code => ~"23514"`, `constraint => ~"name"` |
| `FOREIGN KEY constraint failed` | `code => ~"23503"` |

`Fields` also holds `message`, SQLite's text, which names tables and
columns and quotes no value, and `sqlite_code`, the extended result code.

SQLite reports the columns of a unique violation, not the index. Its
`constraint` is `t_pkey` for the primary key, and otherwise the name of the
one index made with `CREATE UNIQUE INDEX` on exactly those columns, in that
order. Where there is none, or more than one, as with two partial indexes
on the same columns, it is the name PostgreSQL would generate for a
`UNIQUE` constraint on them, `t_a_b_key`, and a changeset that declares
the index under another name is not matched.

A foreign key violation names neither table nor constraint, so kura
reports it on `base`. A table or column whose name holds a dot is not
told apart, and such an error has no `table`. Any other constraint failure,
such as a trigger's `RAISE`, returns its result code.

## Dropping a referenced table

With foreign keys on, SQLite empties a table before it drops it, and that
runs the `ON DELETE` rules of the tables that reference it: `CASCADE`
deletes their rows and `SET NULL` clears their references. Postgres
refuses such a drop. So does this driver: a `DROP TABLE` on a table that
another table references returns
`{error, {referenced_by, Table, Referencing}}`, `Referencing` listing the
tables in that schema that reference it, and drops nothing. A table that
references only itself can be dropped. A `DROP TABLE` the driver cannot
check, because SQLite compiled it to a program it does not recognise,
returns `{error, unrecognised_drop_table}`. A statement whose leading
keyword the driver cannot read is checked as a `DROP TABLE`.

With foreign keys off on the connection the drop deletes no rows and is
not checked, which is what SQLite's table-rebuild procedure for schema
changes relies on. `PRAGMA foreign_keys` has no effect inside a
transaction, though, and `kura_migrator` runs every migration in one, so
a migration cannot turn foreign keys off and a rebuild of a referenced
table inside a migration is refused. Run such a rebuild outside a
transaction: lease a connection with `kura_pool:with_conn/3`, run
`PRAGMA foreign_keys = OFF` on it through `query_on/4` before `BEGIN`,
do the rebuild, check `PRAGMA foreign_key_check`, commit, and turn foreign
keys back on. kura has no way yet to mark a migration as not
transactional.

Outside a transaction the check and the drop run in one
`BEGIN IMMEDIATE` transaction, so no other connection can add a
reference between them. A `DROP TABLE` that waits out the busy timeout
for that transaction returns `{error, busy}`.

## Transactions

`transaction/4` wraps the fun in `BEGIN`/`COMMIT` (or `ROLLBACK` on
a raise) using `esqlite3:exec/2`. The leased connection is kept in the
process dictionary, per pool, so `query/5` calls inside the fun route
to the same connection.

A `transaction/4` on the same pool inside the fun runs on that
connection under a `SAVEPOINT`: its work is released into the outer
transaction when the fun returns, rolled back to the savepoint when it
raises, and only kept if the outermost transaction commits. A
transaction on another pool, or in another process, is independent.

Failures raise rather than return, so they cannot be mistaken for the
fun's own result:

- `{kura_driver_sqlite, {begin_failed, Reason}}` when `BEGIN` fails.
- `{kura_driver_sqlite, {savepoint_failed, Reason}}` when a nested
  `SAVEPOINT` fails. The nested fun does not run.
- `{kura_driver_sqlite, {commit_failed, Reason}}` when `COMMIT` is
  refused, for example by a deferred foreign key or `SQLITE_BUSY`. The
  transaction is rolled back and nothing it wrote is kept.
- `{kura_driver_sqlite, {commit_unknown, Code}}` when `COMMIT` fails
  with an I/O error (the `SQLITE_IOERR` family). In WAL mode that can
  come after the commit record reached the log, so the transaction may
  or may not have been kept. Do not assume either.
- `{kura_driver_sqlite, {release_failed, Reason}}` when a nested
  `RELEASE` fails while the transaction is still open.
- `{kura_driver_sqlite, {rollback_to_failed, Reason}}` when a nested
  transaction raised and its `ROLLBACK TO` failed, for example because
  the fun released the savepoint itself. The whole transaction is
  rolled back rather than keep work the nested call was meant to undo.
- `{kura_driver_sqlite, transaction_ended_by_statement}` when a
  statement run inside the transaction, such as a raw `COMMIT`, `END`
  or `ROLLBACK`, ended it. Whatever that statement committed stays
  committed; nothing after it runs. A function that catches it and
  carries on gets the same error from its next statement, its nested
  transactions and the commit.
- `{kura_driver_sqlite, {no_connection, Reason}}` when no connection
  can be checked out.
- `transaction_rolled_back` when SQLite has rolled the whole
  transaction back on its own, which it does on `ON CONFLICT ROLLBACK`,
  `INSERT OR ROLLBACK`, a full disk, an I/O error or running out of
  memory. Every statement after that, nested or not, raises it rather
  than run outside the transaction, and so does the commit. Unlike
  Postgres, where a nested `transaction_rolled_back` loses only the
  savepoint's work, on SQLite it always means the outermost
  transaction is gone.

Apart from an I/O error, `COMMIT` has no unknown outcome: SQLite runs
in this process and returns once the database has kept the transaction
or not, so there is no timeout or lost connection to leave it in doubt.

On a file database, set WAL mode (`PRAGMA journal_mode = WAL`) so
readers do not block the writer, and a `PRAGMA busy_timeout` that suits
the workload. esqlite sets 2 seconds by default.

## Caveats (phase 2 skeleton)

- Type encoding: a parameter is bound by its Erlang shape. `true` and
  `false` bind as the integers 1 and 0, the way a boolean column stores
  them, so a filter on a boolean matches whether it is given `true` or
  `~"1"`. A `{{Y, M, D}, {H, Mi, S}}` datetime binds as the text
  `YYYY-MM-DD HH:MM:SS`, the form SQLite's `datetime()` and
  `CURRENT_TIMESTAMP` produce, and a `{Y, M, D}` date whose year is above
  24 binds as `YYYY-MM-DD`. Any other three-integer tuple that is a time of
  day, `{H, M, S}` up to `{23, 59, 60}` or `{24, 0, 0}`, binds as
  `HH:MM:SS`, its clock unchanged. A date in the years 0 to 23 therefore
  binds as a time: pass such a date as text. `m:kura_dialect_sqlite` does
  so for one written to a `date` field of a schema or compared with one. A
  tuple that is neither is refused as `{error, {unsupported_param, N}}`.
  Other atoms bind as their name. The driver returns a row as SQLite stores it: a boolean as 0/1, a
  date or a time as its text.
- `query/5` always opens a fresh checkout when not in a transaction;
  there is no per-query optimization yet.
""".

-behaviour(kura_driver).

-export([
    query/5,
    query_on/4,
    transaction/4
]).

-type words() :: {binary(), binary()}.
-type command() :: select | insert | update | delete | other.
-type result() :: #{rows := [#{atom() | binary() => term()}], _ => _} | {error, term()}.

-define(IS_INT64(Int), (is_integer(Int) andalso Int >= -(1 bsl 63) andalso Int < 1 bsl 63)).
-define(IS_INT32(Int), (is_integer(Int) andalso Int >= -(1 bsl 31) andalso Int < 1 bsl 31)).
-define(SQLITE_CONSTRAINT, 19).
-define(SQLITE_CONSTRAINT_CHECK, 275).
-define(SQLITE_CONSTRAINT_FOREIGNKEY, 787).
-define(SQLITE_CONSTRAINT_NOTNULL, 1299).
-define(SQLITE_CONSTRAINT_PRIMARYKEY, 1555).
-define(SQLITE_CONSTRAINT_ROWID, 2579).
-define(NOTHING_DROPPED, [~"Init", ~"Transaction", ~"JournalMode", ~"Goto", ~"Halt"]).

-define(REFERENCING,
    ~"""
    SELECT DISTINCT t.name
    FROM pragma_database_list AS d
    JOIN pragma_table_list AS t ON t.schema = d.name,
        pragma_foreign_key_list(t.name, t.schema) AS f
    WHERE d.seq = ?2
        AND t.type = 'table'
        AND f."table" = ?1 COLLATE NOCASE
        AND t.name <> ?1 COLLATE NOCASE
    ORDER BY t.name
    """
).

%%----------------------------------------------------------------------
%% kura_driver callbacks
%%----------------------------------------------------------------------

-doc false.
-spec query(module(), atom(), iodata(), [term()], map()) -> dynamic().
query(PoolMod, Pool, SQL, Params, _Opts) ->
    SQLBin = iolist_to_binary(SQL),
    Words = leading_words(SQLBin),
    case tx_conn(Pool) of
        undefined ->
            kura_pool:with_conn(PoolMod, Pool, fun(Conn) ->
                ok = touched(PoolMod, Pool, Conn, Words),
                run(Conn, SQLBin, Words, Params)
            end);
        Conn ->
            ok = still_open(Conn),
            ok = touched(PoolMod, Pool, Conn, Words),
            ended(Conn, run(Conn, SQLBin, Words, Params))
    end.

-doc """
Run a statement on a connection the caller checked out.

With `transaction => inside`, the connection is expected to be inside a
transaction begun with `transaction => starts`: a statement that ends it
raises `{kura_driver_sqlite, transaction_ended_by_statement}`, as does
one run after that, and one run after SQLite rolled the transaction
back itself raises `transaction_rolled_back`. Neither runs.
""".
-spec query_on(esqlite3:esqlite3(), iodata(), [term()], map()) -> dynamic().
query_on(Conn, SQL, Params, Opts) ->
    SQLBin = iolist_to_binary(SQL),
    Words = leading_words(SQLBin),
    case maps:get(transaction, Opts, none) of
        starts ->
            _ = erlang:erase({?MODULE, ended, Conn}),
            run(Conn, SQLBin, Words, Params);
        inside ->
            ok = still_open(Conn),
            ended(Conn, run(Conn, SQLBin, Words, Params));
        _None ->
            run(Conn, SQLBin, Words, Params)
    end.

-doc false.
-spec transaction(module(), atom(), fun(() -> term()), map()) -> term().
transaction(PoolMod, Pool, Fun, _Opts) ->
    case tx_conn(Pool) of
        undefined ->
            case PoolMod:checkout(Pool, #{}) of
                {ok, Conn, Token} ->
                    try
                        outermost(Pool, Conn, Fun)
                    after
                        PoolMod:checkin(Pool, Token)
                    end;
                {error, Reason} ->
                    error({kura_driver_sqlite, {no_connection, Reason}})
            end;
        Conn ->
            nested(Conn, Fun)
    end.

%%----------------------------------------------------------------------
%% Internal
%%----------------------------------------------------------------------

-spec outermost(atom(), esqlite3:esqlite3(), fun(() -> term())) -> term().
outermost(Pool, Conn, Fun) ->
    case esqlite3:exec(Conn, ~"BEGIN") of
        ok ->
            %% A sandboxed statement in this process may have noted an end.
            _ = erlang:erase({?MODULE, ended, Conn}),
            _ = erlang:put({kura_sqlite_tx_conn, Pool}, Conn),
            try Fun() of
                Result -> committed(Conn, Result)
            catch
                Class:Reason:Stack ->
                    _ = esqlite3:exec(Conn, ~"ROLLBACK"),
                    erlang:raise(Class, Reason, Stack)
            after
                _ = erlang:erase({?MODULE, ended, Conn}),
                erlang:erase({kura_sqlite_tx_conn, Pool})
            end;
        {error, Reason} ->
            error({kura_driver_sqlite, {begin_failed, Reason}})
    end.

%% A COMMIT refused by a deferred constraint leaves the transaction open.
-spec committed(esqlite3:esqlite3(), term()) -> term().
committed(Conn, Result) ->
    ok = still_open(Conn),
    case esqlite3:exec(Conn, ~"COMMIT") of
        ok ->
            Result;
        {error, Reason} ->
            _ = esqlite3:exec(Conn, ~"ROLLBACK"),
            error({kura_driver_sqlite, commit_error(Reason)})
    end.

%% The SQLITE_IOERR family can come after the commit record was written.
-spec commit_error(term()) -> {commit_failed | commit_unknown, term()}.
commit_error(Code) when is_integer(Code), Code band 16#ff =:= 10 ->
    {commit_unknown, Code};
commit_error(Reason) ->
    {commit_failed, Reason}.

-spec nested(esqlite3:esqlite3(), fun(() -> term())) -> term().
nested(Conn, Fun) ->
    Savepoint = [
        ~"kura_savepoint_", integer_to_binary(erlang:unique_integer([positive, monotonic]))
    ],
    ok = still_open(Conn),
    case esqlite3:exec(Conn, [~"SAVEPOINT ", Savepoint]) of
        ok ->
            try Fun() of
                Result -> released(Conn, Savepoint, Result)
            catch
                Class:Reason:Stack ->
                    ok = rolled_back_to(Conn, Savepoint),
                    erlang:raise(Class, Reason, Stack)
            end;
        {error, Reason} ->
            error({kura_driver_sqlite, {savepoint_failed, Reason}})
    end.

-spec released(esqlite3:esqlite3(), iodata(), term()) -> term().
released(Conn, Savepoint, Result) ->
    ok = still_open(Conn),
    case esqlite3:exec(Conn, [~"RELEASE SAVEPOINT ", Savepoint]) of
        ok -> Result;
        {error, Reason} -> error({kura_driver_sqlite, {release_failed, Reason}})
    end.

-spec rolled_back_to(esqlite3:esqlite3(), iodata()) -> ok.
rolled_back_to(Conn, Savepoint) ->
    case esqlite3:exec(Conn, [~"ROLLBACK TO SAVEPOINT ", Savepoint]) of
        ok ->
            _ = esqlite3:exec(Conn, [~"RELEASE SAVEPOINT ", Savepoint]),
            ok;
        {error, Reason} ->
            case esqlite3:get_autocommit(Conn) of
                true ->
                    ok;
                false ->
                    _ = esqlite3:exec(Conn, ~"ROLLBACK"),
                    error({kura_driver_sqlite, {rollback_to_failed, Reason}})
            end
    end.

%% A statement that succeeds and leaves the connection in autocommit was the
%% caller's own COMMIT, END or ROLLBACK.
-spec ended(esqlite3:esqlite3(), dynamic()) -> dynamic().
ended(_Conn, {error, _} = Error) ->
    Error;
ended(Conn, Result) ->
    case esqlite3:get_autocommit(Conn) of
        false ->
            Result;
        true ->
            _ = erlang:put({?MODULE, ended, Conn}, true),
            error({kura_driver_sqlite, transaction_ended_by_statement})
    end.

%% A connection back in autocommit inside a transaction was ended by a
%% statement, which `ended/2` noted, or rolled back by SQLite itself. Anything
%% run now would commit on its own.
-spec still_open(esqlite3:esqlite3()) -> ok.
still_open(Conn) ->
    case {erlang:get({?MODULE, ended, Conn}), esqlite3:get_autocommit(Conn)} of
        {true, _} -> error({kura_driver_sqlite, transaction_ended_by_statement});
        {_, false} -> ok;
        {_, true} -> error(transaction_rolled_back)
    end.

%% A statement other than DML can leave state on the connection that the
%% next borrower would inherit, so the pool checks it on return.
-spec touched(module(), atom(), esqlite3:esqlite3(), words()) -> ok.
touched(kura_pool_sqlite, Pool, Conn, {First, _}) ->
    case command_of(First) =/= other orelse First =:= ~"WITH" of
        true -> ok;
        false -> kura_pool_sqlite:dirty(Pool, Conn)
    end;
touched(_PoolMod, _Pool, _Conn, _Words) ->
    ok.

%% A statement whose leading keywords cannot be read could be a DROP TABLE
%% the reader does not recognise, so it is checked as one.
-spec run(esqlite3:esqlite3(), binary(), words(), [term()]) -> dynamic().
run(Conn, SQL, {First, Second}, Params) when
    {First, Second} =:= {~"DROP", ~"TABLE"};
    {First, Second} =:= {~"DROP", ~""};
    First =:= ~""
->
    case {skipped(SQL), esqlite3:get_autocommit(Conn)} of
        {~"", _} -> prepared(Conn, SQL, Params, other);
        {_, true} -> dropped_alone(Conn, SQL, Params);
        {_, false} -> dropped(Conn, SQL, Params)
    end;
run(Conn, SQL, {First, _}, Params) when First =:= ~"CREATE"; First =:= ~"ALTER" ->
    case kura_dialect_sqlite:blob_checks(SQL) of
        {ok, Checked} -> prepared(Conn, Checked, Params, other);
        {error, _} = Error -> Error
    end;
run(Conn, SQL, {~"WITH", _}, Params) ->
    prepared(Conn, SQL, Params, command_of(after_ctes(SQL)));
run(Conn, SQL, {First, _}, Params) ->
    prepared(Conn, SQL, Params, command_of(First)).

%% Outside a transaction the check and the drop share one, so no other
%% connection can add a reference between them.
-spec dropped_alone(esqlite3:esqlite3(), binary(), [term()]) -> dynamic().
dropped_alone(Conn, SQL, Params) ->
    case prepared(Conn, ~"BEGIN IMMEDIATE", [], other) of
        #{} -> committed_drop(Conn, dropped(Conn, SQL, Params));
        {error, _} = Error -> Error
    end.

-spec committed_drop(esqlite3:esqlite3(), dynamic()) -> dynamic().
committed_drop(Conn, {error, _} = Error) ->
    _ = esqlite3:exec(Conn, ~"ROLLBACK"),
    Error;
committed_drop(Conn, Dropped) ->
    case prepared(Conn, ~"COMMIT", [], other) of
        #{} ->
            Dropped;
        {error, _} = Error ->
            _ = esqlite3:exec(Conn, ~"ROLLBACK"),
            Error
    end.

-spec dropped(esqlite3:esqlite3(), binary(), [term()]) -> dynamic().
dropped(Conn, SQL, Params) ->
    case dependents(Conn, SQL) of
        ok -> prepared(Conn, SQL, Params, other);
        {error, _} = Refused -> Refused
    end.

-spec prepared(esqlite3:esqlite3(), binary(), [term()], command()) -> dynamic().
prepared(Conn, SQL, Params, Command) ->
    case esqlite3:prepare(Conn, SQL) of
        {ok, Stmt} ->
            run_prepared(Conn, Stmt, Params, Command);
        {error, _} = Err ->
            Err
    end.

%% With foreign keys on, SQLite empties a table before it drops it, and that
%% runs the ON DELETE rules of every table referencing it. SQLite's own
%% parser names the table: `EXPLAIN` compiles the statement without running
%% it, and its DropTable instruction carries the schema and table.
%% EXPLAIN output is not a stable interface, so a program in any other shape
%% is refused rather than let through unchecked. With foreign keys off the
%% drop deletes no rows and nothing is checked.
-spec dependents(esqlite3:esqlite3(), binary()) -> ok | {error, term()}.
dependents(Conn, SQL) ->
    case prepared(Conn, ~"PRAGMA foreign_keys", [], other) of
        #{rows := [#{foreign_keys := 0}]} ->
            ok;
        #{rows := [#{foreign_keys := 1}]} ->
            dropping(
                Conn, prepared(Conn, iolist_to_binary([~"EXPLAIN ", skipped(SQL)]), [], other)
            );
        {error, _} = Error ->
            Error;
        #{} ->
            {error, unrecognised_drop_table}
    end.

-spec dropping(esqlite3:esqlite3(), result()) -> ok | {error, term()}.
dropping(Conn, #{rows := Program}) ->
    case [{Schema, Table} || #{opcode := ~"DropTable", p1 := Schema, p4 := Table} <- Program] of
        [{Schema, Table}] when is_integer(Schema), is_binary(Table) ->
            referenced(Table, prepared(Conn, ?REFERENCING, [Table, Schema], select));
        [] ->
            nothing_dropped([maps:get(opcode, Row, undefined) || Row <- Program]);
        _ ->
            {error, unrecognised_drop_table}
    end;
dropping(_Conn, {error, _} = Error) ->
    Error.

%% `DROP TABLE IF EXISTS` on a missing table compiles to a program that
%% only opens and ends a transaction.
-spec nothing_dropped([term()]) -> ok | {error, unrecognised_drop_table}.
nothing_dropped(Ops) ->
    case [Op || Op <- Ops, not lists:member(Op, ?NOTHING_DROPPED)] of
        [] -> ok;
        _ -> {error, unrecognised_drop_table}
    end.

-spec referenced(binary(), result()) -> ok | {error, term()}.
referenced(_Table, #{rows := []}) ->
    ok;
referenced(Table, #{rows := Rows}) ->
    {error, {referenced_by, Table, [Name || #{name := Name} <- Rows, is_binary(Name)]}};
referenced(_Table, {error, _} = Error) ->
    Error.

%% A statement that stops short of `'$done'`, on an error or `'$busy'`,
%% holds its connection's implicit transaction open until it is reset, and
%% anything the next borrower writes in autocommit would stay uncommitted.
-spec run_prepared(esqlite3:esqlite3(), esqlite3:esqlite3_stmt(), [term()], command()) ->
    dynamic().
run_prepared(Conn, Stmt, Params, Cmd) ->
    case bind_params(Stmt, Params) of
        ok ->
            ColNames = esqlite3:column_names(Stmt),
            try collect_rows(Stmt, ColNames) of
                {error, Reason} ->
                    {error, violation(Conn, Reason)};
                Rows when is_list(Rows) ->
                    #{rows => Rows, num_rows => num_rows(Conn, Cmd, ColNames, Rows), command => Cmd}
            after
                _ = esqlite3:reset(Stmt)
            end;
        {error, _} = Err ->
            Err
    end.

%% The connection's error message is that of the statement that just
%% failed, until the statement is reset.
-spec violation(esqlite3:esqlite3(), term()) -> term().
violation(Conn, Code) when is_integer(Code), Code band 16#ff =:= ?SQLITE_CONSTRAINT ->
    #{errmsg := Message} = esqlite3:error_info(Conn),
    case violated(Conn, Code, Message) of
        unrecognised -> Code;
        Fields -> {pgsql_error, Fields#{message => Message, sqlite_code => Code}}
    end;
violation(_Conn, Reason) ->
    Reason.

-spec violated(esqlite3:esqlite3(), integer(), binary()) -> map() | unrecognised.
violated(_Conn, ?SQLITE_CONSTRAINT_NOTNULL, <<"NOT NULL constraint failed: ", Named/binary>>) ->
    case table_columns(Named) of
        {Table, [Column]} -> #{code => ~"23502", table => Table, column => Column};
        _ -> #{code => ~"23502"}
    end;
violated(_Conn, _Code, <<"UNIQUE constraint failed: index '", Quoted/binary>>) ->
    Size = byte_size(Quoted) - 1,
    case Quoted of
        <<Index:Size/binary, $'>> -> #{code => ~"23505", constraint => Index};
        _ -> #{code => ~"23505"}
    end;
violated(Conn, Code, <<"UNIQUE constraint failed: ", Named/binary>>) ->
    case table_columns(Named) of
        {Table, Columns} ->
            Name = unique_name(Conn, Code, Table, Columns),
            #{code => ~"23505", table => Table, constraint => Name};
        unrecognised ->
            #{code => ~"23505"}
    end;
violated(_Conn, ?SQLITE_CONSTRAINT_CHECK, <<"CHECK constraint failed: ", Name/binary>>) ->
    #{code => ~"23514", constraint => Name};
violated(_Conn, ?SQLITE_CONSTRAINT_FOREIGNKEY, _Message) ->
    #{code => ~"23503"};
violated(_Conn, _Code, _Message) ->
    unrecognised.

%% The names PostgreSQL generates for the key of a table and for a unique
%% constraint on columns, unless one created index is on those columns.
-spec unique_name(esqlite3:esqlite3(), integer(), binary(), [binary()]) -> binary().
unique_name(_Conn, Code, Table, _Columns) when
    Code =:= ?SQLITE_CONSTRAINT_PRIMARYKEY; Code =:= ?SQLITE_CONSTRAINT_ROWID
->
    <<Table/binary, "_pkey">>;
unique_name(Conn, _Code, Table, Columns) ->
    Created = rows(
        Conn,
        ~"SELECT name FROM pragma_index_list(?1) WHERE \"unique\" = 1 AND origin = 'c'",
        Table
    ),
    case [Index || [Index] <- Created, indexed(Conn, Index) =:= Columns] of
        [Index] -> Index;
        _ -> iolist_to_binary([Table, [[$_, Column] || Column <- Columns], ~"_key"])
    end.

-spec indexed(esqlite3:esqlite3(), binary()) -> [term()].
indexed(Conn, Index) ->
    [
        Column
     || [Column] <- rows(Conn, ~"SELECT name FROM pragma_index_info(?1) ORDER BY seqno", Index)
    ].

-spec rows(esqlite3:esqlite3(), binary(), binary()) -> [dynamic()].
rows(Conn, SQL, Named) ->
    case esqlite3:q(Conn, SQL, [Named]) of
        Rows when is_list(Rows) -> Rows;
        {error, _} -> []
    end.

%% `t.a, t.b`: every column is named with its table.
-spec table_columns(binary()) -> {binary(), [binary()]} | unrecognised.
table_columns(Named) ->
    case binary:split(Named, ~".") of
        [Table, _Rest] when Table =/= <<>> ->
            columns(binary:split(Named, ~", ", [global]), Table);
        _ ->
            unrecognised
    end.

-spec columns([binary()], binary()) -> {binary(), [binary()]} | unrecognised.
columns(Named, Table) ->
    Size = byte_size(Table),
    Columns = [Column || <<Prefix:Size/binary, $., Column/binary>> <- Named, Prefix =:= Table],
    Plain = [Column || Column <- Columns, Column =/= <<>>, binary:match(Column, ~".") =:= nomatch],
    case length(Plain) =:= length(Named) of
        true -> {Table, Columns};
        false -> unrecognised
    end.

%% Without RETURNING a write returns no rows, so its count is the rows it
%% changed, as Postgres reports it.
-spec num_rows(esqlite3:esqlite3(), command(), [binary()], list()) -> non_neg_integer().
num_rows(Conn, Cmd, [], []) when Cmd =:= insert; Cmd =:= update; Cmd =:= delete ->
    esqlite3:changes(Conn);
num_rows(_Conn, _Cmd, _ColNames, Rows) ->
    length(Rows).

%% Bound by position here rather than with esqlite3:bind/2, which binds by
%% name when the first parameter is a 3-tuple or a {Name, Value} pair.
%% Parameters are the caller's values, untyped; a list goes to esqlite to be
%% read as iodata, as esqlite3:bind/2 passed it.
-spec bind_params(esqlite3:esqlite3_stmt(), [dynamic()]) -> ok | {error, term()}.
bind_params(Stmt, Params) ->
    bind_params(Stmt, 1, Params).

-spec bind_params(esqlite3:esqlite3_stmt(), pos_integer(), [dynamic()]) -> ok | {error, term()}.
bind_params(_Stmt, _Index, []) ->
    ok;
bind_params(Stmt, Index, [Param | Rest]) ->
    case bind_param(Stmt, Index, Param) of
        ok -> bind_params(Stmt, Index + 1, Rest);
        {error, _} = Error -> Error
    end.

%% esqlite raises badarg for a value its bind cannot take, such as a list
%% that is not iodata.
-spec bind_param(esqlite3:esqlite3_stmt(), pos_integer(), dynamic()) -> ok | {error, term()}.
bind_param(Stmt, Index, Param) ->
    try
        bound(Stmt, Index, Param)
    catch
        error:badarg -> {error, {unsupported_param, Index}}
    end.

-spec bound(esqlite3:esqlite3_stmt(), pos_integer(), dynamic()) -> ok | {error, term()}.
bound(Stmt, Index, Null) when Null =:= null; Null =:= undefined ->
    esqlite3:bind_null(Stmt, Index);
bound(Stmt, Index, Int) when ?IS_INT64(Int) ->
    esqlite3:bind_int64(Stmt, Index, Int);
bound(Stmt, Index, Float) when is_float(Float) ->
    esqlite3:bind_double(Stmt, Index, Float);
bound(Stmt, Index, Text) when is_binary(Text); is_list(Text) ->
    esqlite3:bind_text(Stmt, Index, Text);
bound(Stmt, Index, Bool) when is_boolean(Bool) ->
    esqlite3:bind_int64(Stmt, Index, boolean_int(Bool));
bound(Stmt, Index, Atom) when is_atom(Atom) ->
    esqlite3:bind_text(Stmt, Index, atom_to_binary(Atom, utf8));
bound(Stmt, Index, {blob, Bytes}) when is_binary(Bytes); is_list(Bytes) ->
    esqlite3:bind_blob(Stmt, Index, Bytes);
bound(Stmt, Index, {text, Text}) when is_binary(Text); is_list(Text) ->
    esqlite3:bind_text(Stmt, Index, Text);
bound(Stmt, Index, {int, Int}) when ?IS_INT32(Int) ->
    esqlite3:bind_int(Stmt, Index, Int);
bound(Stmt, Index, {int64, Int}) when ?IS_INT64(Int) ->
    esqlite3:bind_int64(Stmt, Index, Int);
bound(Stmt, Index, {float, Float}) when is_float(Float) ->
    esqlite3:bind_double(Stmt, Index, Float);
bound(Stmt, Index, Tuple) when is_tuple(Tuple) ->
    case date_param(Tuple) of
        {ok, Text} -> esqlite3:bind_text(Stmt, Index, Text);
        error -> {error, {unsupported_param, Index}}
    end;
bound(_Stmt, Index, _Param) ->
    {error, {unsupported_param, Index}}.

-spec boolean_int(boolean()) -> 0 | 1.
boolean_int(true) -> 1;
boolean_int(false) -> 0.

%% A date tuple is told from a {H, M, S} time by its year, so years up to 24
%% do not bind as dates, and a three-integer tuple that is not a date binds
%% as a time when it is one. A datetime goes through gregorian seconds, so
%% 24:00:00 and a leap second are stored as the instant they name, the way
%% kura's cast reads them. A time keeps its clock, as kura's cast does.
-spec date_param(tuple()) -> {ok, binary()} | error.
date_param({{Y, Mo, D} = Date, {H, Mi, S}}) when
    is_integer(Y), is_integer(Mo), is_integer(D), is_integer(H), is_integer(Mi), is_integer(S)
->
    case Y >= 0 andalso calendar:valid_date(Date) andalso valid_time(H, Mi, S) of
        true ->
            Seconds = calendar:date_to_gregorian_days(Date) * 86400 + H * 3600 + Mi * 60 + S,
            datetime_text(calendar:gregorian_seconds_to_datetime(Seconds));
        false ->
            error
    end;
date_param({Y, Mo, D} = Date) when is_integer(Y), is_integer(Mo), is_integer(D) ->
    case Y > 24 andalso Y =< 9999 andalso calendar:valid_date(Date) of
        true -> {ok, date_text(Date)};
        false -> time_param(Date)
    end;
date_param(_) ->
    error.

-spec time_param({integer(), integer(), integer()}) -> {ok, binary()} | error.
time_param({H, Mi, S}) ->
    case valid_time(H, Mi, S) of
        true -> {ok, iolist_to_binary(io_lib:format("~2..0B:~2..0B:~2..0B", [H, Mi, S]))};
        false -> error
    end.

-spec valid_time(integer(), integer(), integer()) -> boolean().
valid_time(24, 0, 0) ->
    true;
valid_time(H, Mi, S) ->
    H >= 0 andalso H =< 23 andalso Mi >= 0 andalso Mi =< 59 andalso S >= 0 andalso S =< 60.

-spec date_text(calendar:date()) -> binary().
date_text({Y, M, D}) ->
    iolist_to_binary(io_lib:format("~4..0B-~2..0B-~2..0B", [Y, M, D])).

-spec datetime_text(calendar:datetime()) -> {ok, binary()} | error.
datetime_text({{Y, _, _} = Date, {H, Mi, S}}) when Y =< 9999 ->
    {ok, iolist_to_binary([date_text(Date), io_lib:format(" ~2..0B:~2..0B:~2..0B", [H, Mi, S])])};
datetime_text(_) ->
    error.

%% The process dictionary is untyped; what is stored is the connection put
%% there by the outermost transaction.
-spec tx_conn(atom()) -> dynamic().
tx_conn(Pool) ->
    erlang:get({kura_sqlite_tx_conn, Pool}).

-spec collect_rows(esqlite3:esqlite3_stmt(), [binary()]) ->
    [#{atom() | binary() => term()}] | {error, term()}.
collect_rows(Stmt, ColNames) ->
    case esqlite3:step(Stmt) of
        %% A '$busy' clause would be unreachable to dialyzer: esqlite3_nif's
        %% step/1 spec leaves it out.
        Finished when is_atom(Finished) ->
            maps:get(
                Finished,
                #{'$done' => [], '$busy' => {error, busy}},
                {error, {unexpected_step, Finished}}
            );
        {error, _} = Err ->
            Err;
        Row when is_list(Row) ->
            case collect_rows(Stmt, ColNames) of
                {error, _} = Err -> Err;
                Rows -> [row_to_map(Row, ColNames) | Rows]
            end
    end.

-spec row_to_map([term()], [binary()]) -> #{atom() | binary() => term()}.
row_to_map(Row, ColNames) ->
    row_to_map(Row, ColNames, #{}).

-spec row_to_map([term()], [binary()], #{atom() | binary() => term()}) ->
    #{atom() | binary() => term()}.
row_to_map([], _ColNames, Acc) ->
    Acc;
row_to_map(_Row, [], Acc) ->
    Acc;
row_to_map([Cell | RestRow], [Name | RestNames], Acc) ->
    row_to_map(RestRow, RestNames, Acc#{column_key(Name) => cell(Cell)}).

%% kura reads a NULL column as `null`, which esqlite returns as `undefined`.
-spec cell(term()) -> term().
cell(undefined) -> null;
cell(Cell) -> Cell.

-spec column_key(binary()) -> atom() | binary().
column_key(Name) ->
    try
        binary_to_existing_atom(Name, utf8)
    catch
        error:badarg -> Name
    end.

-spec command_of(binary()) -> command().
command_of(~"SELECT") -> select;
command_of(~"INSERT") -> insert;
command_of(~"REPLACE") -> insert;
command_of(~"UPDATE") -> update;
command_of(~"DELETE") -> delete;
command_of(_Keyword) -> other.

%% SQLite allows only a SELECT inside a common table expression, so the
%% statement's own keyword is the first word after a top-level group not
%% followed by `,` (another CTE) or `AS` (the group was a column list).
-spec after_ctes(binary()) -> binary().
after_ctes(SQL) ->
    case skipped(SQL) of
        <<$(, Rest/binary>> -> after_group(group(Rest, 1));
        <<>> -> ~"";
        Rest -> after_ctes(token(Rest))
    end.

-spec after_group(binary()) -> binary().
after_group(SQL) ->
    case skipped(SQL) of
        <<$,, Rest/binary>> ->
            after_ctes(Rest);
        Rest ->
            case word(Rest, ~"") of
                {~"AS", After} -> after_ctes(After);
                {Word, _} -> Word
            end
    end.

-spec group(binary(), non_neg_integer()) -> binary().
group(SQL, 0) ->
    SQL;
group(<<>>, _Depth) ->
    ~"";
group(<<$(, Rest/binary>>, Depth) ->
    group(Rest, Depth + 1);
group(<<$), Rest/binary>>, Depth) ->
    group(Rest, Depth - 1);
group(<<"--", Rest/binary>>, Depth) ->
    group(past(Rest, ~"\n"), Depth);
group(<<"/*", Rest/binary>>, Depth) ->
    group(past(Rest, ~"*/"), Depth);
group(<<Quote, _/binary>> = SQL, Depth) when
    Quote =:= $'; Quote =:= $"; Quote =:= $`; Quote =:= $[
->
    group(token(SQL), Depth);
group(<<_, Rest/binary>>, Depth) ->
    group(Rest, Depth).

%% A doubled quote inside a quoted token reads as two adjacent tokens,
%% which skips the same bytes.
-spec token(binary()) -> binary().
token(<<Quote, Rest/binary>>) when Quote =:= $'; Quote =:= $"; Quote =:= $` ->
    past(Rest, <<Quote>>);
token(<<$[, Rest/binary>>) ->
    past(Rest, ~"]");
token(SQL) ->
    case word(SQL, ~"") of
        {~"", <<_, Rest/binary>>} -> Rest;
        {_Word, Rest} -> Rest
    end.

-spec leading_words(binary()) -> words().
leading_words(SQL) ->
    {First, Rest} = word(skipped(SQL), ~""),
    {Second, _} = word(skipped(Rest), ~""),
    {First, Second}.

%% SQLite's own whitespace: space and 0x09 to 0x0D.
-spec skipped(binary()) -> binary().
skipped(<<Space, Rest/binary>>) when Space =:= $\s; Space >= $\t, Space =< $\r ->
    skipped(Rest);
skipped(<<$;, Rest/binary>>) ->
    skipped(Rest);
skipped(<<"--", Rest/binary>>) ->
    skipped(past(Rest, ~"\n"));
skipped(<<"/*", Rest/binary>>) ->
    skipped(past(Rest, ~"*/"));
skipped(SQL) ->
    SQL.

-spec past(binary(), binary()) -> binary().
past(SQL, End) ->
    case binary:split(SQL, End) of
        [_Comment, Rest] -> Rest;
        [_Unterminated] -> ~""
    end.

-spec word(binary(), binary()) -> {binary(), binary()}.
word(<<Letter, Rest/binary>>, Acc) when Letter >= $a, Letter =< $z ->
    word(Rest, <<Acc/binary, (Letter - $a + $A)>>);
word(<<Letter, Rest/binary>>, Acc) when Letter >= $A, Letter =< $Z ->
    word(Rest, <<Acc/binary, Letter>>);
word(Rest, Acc) ->
    {Acc, Rest}.
