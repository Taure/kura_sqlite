-module(kura_pool_sqlite).
-moduledoc """
SQLite pool implementation. Holds N pre-opened `esqlite3` database
connections. Each `checkout/2` hands out a connection; `checkin/2`
returns it.

## Pool process

Each pool is a `gen_server` registered under the pool name, under a
supervisor of its own that restarts it. It owns the connections, hands
each one to a single borrower at a time, and monitors the borrower. A
borrower that dies without checking in, for example one killed
mid-transaction, gets its connection reclaimed.

A checkout's token names that one lease, so a checkin or `give_away/3`
with a token from an earlier lease of the same connection does nothing.

A lease handed on with `give_away/3` can still be checked in by its token.
If the pool reclaims it instead, because the new owner died, the process
that handed it on may still be using it, so the connection is dropped
rather than lent again.

A connection coming back, by `checkin/2` or by its borrower dying, is
reset before anyone else can check it out. The reset runs in a process of
its own, so a slow one does not hold up the pool, and `checkin/2` returns
once it is done. It first waits for any statement still running on the
connection to finish: a borrower killed during a `COMMIT` that is waiting
on a lock leaves that `COMMIT` running, and it can fail and leave the
transaction open after the borrower is gone. A transaction still open
after that is rolled back. If the rollback fails, or the reset raises, for
example because the borrower closed the connection itself, the pool drops
the connection and opens a fresh one in its place, or, if that fails, on
a later checkout. On `:memory:` a fresh connection is an empty database.

A dropped connection is not closed by the pool: it is closed when the last
process holding it lets it go. The pool first puts it back in NORMAL
locking mode, so a lease that set EXCLUSIVE does not keep the database
locked meanwhile. A connection dropped because its rollback failed keeps
that transaction, and its write lock, until then.

A lease that ran anything other than `SELECT`, `INSERT`, `UPDATE` or
`DELETE`, in any letter case and with or without a leading `WITH`, through
`kura_driver_sqlite` gets a closer look on return. If it
left TEMP tables, views or triggers, an attached database, or a
`query_only`, `writable_schema`, `foreign_keys`, `trusted_schema`,
`ignore_check_constraints`, `locking_mode`, `synchronous`,
`recursive_triggers`, `max_page_count`, `busy_timeout`, `journal_mode` or
`encoding` setting different from what a new connection has, the connection is
dropped and a fresh one opened. WAL is kept in the database file, so a
lease that switches the journal mode into or out of WAL changes what a new
connection has, and that is not counted against it. A reopened connection
starts from the defaults, so settings a consumer made on the old one,
checked or not (`cache_size`, for example), are not kept. On `:memory:`
the reopened connection is an empty database, so such a lease loses the
data that connection held. Statements run on the connection directly
through `esqlite3` are not seen.

Foreign keys are on for every connection the pool opens, so `REFERENCES`
and `ON DELETE` rules are enforced. SQLite leaves them off by default, and
the setting belongs to the connection, not the database. A lease that turns
them off, through the driver or directly through `esqlite3`, has them off
for that lease only: the pool turns them back on when the connection comes
back, also when the lease ended with an exception.

With foreign keys on, `DROP TABLE` on a table other tables reference would
first delete its rows and run the children's `ON DELETE` rules, so
`kura_driver_sqlite` refuses it the way Postgres does; see its
documentation.

The pool opens only UTF-8 databases. SQLite stores a bound binary as TEXT,
and in a UTF-16 database TEXT is transcoded, so a binary that is not valid
text, ciphertext from an encrypted field among them, would not come
back as it was written. `start_pool/2` on a database in another encoding
returns `{error, {unsupported_encoding, Encoding}}`, `Encoding` being, for
example, `~"UTF-16le"`. The encoding is checked when the pool starts and
each time a connection comes back. A connection opened to replace a
dropped one is not checked until its first lease returns, so the pool
does not wait on a locked database while it opens one. A lease that sets
the encoding of an empty file database and creates its first table
changes it for every connection on that file. The first connection to
come back reading another encoding stops the pool: it logs
`database_not_utf8`, drops its idle connections, opens no more, and every
checkout returns `{error, no_conns}`. Leases out at that moment, and the
lease that switched it, can still write in that encoding. Other ways
a binary stored as TEXT is changed are outside the pool: statements run
directly through `esqlite3`, a database file replaced under open
connections, and SQL text functions (`lower`, `||`, `substr`) applied to
the value.

`last_insert_rowid()` and `changes()` belong to the connection and are not
reset, so a lease can read the values the previous lease left.

One window remains: a borrower killed after it has called into esqlite but
before the call has taken the connection's lock. That call can still run
after the reset. Closing it needs a process that owns each connection and
runs every statement on it, or support from esqlite.

`checkout/2` waits up to `#{timeout => Ms}`, 5000 by default, for a
connection to come free; `infinity` waits for as long as it takes, and
so does a timeout within 500 ms of the Erlang timer limit.
Callers wait in the order they came, and a connection that comes back, or
one opened in place of a dropped one, goes to the first of them. A caller
whose time runs out gets `{error, checkout_timeout}`, and one that dies
stops waiting. `#{timeout => 0}` does not wait and returns
`{error, no_conns}` when no connection is free. Nor does any checkout
wait when nothing could come back to it: with no connection out or being
reset, or once the pool has stopped opening connections, it returns
`{error, no_conns}` at once, and so does every caller still waiting.

A connection out counts as one that can come back, even when the caller
holds it itself, so a process that holds the last connection and checks
out again waits out its timeout and gets `{error, checkout_timeout}`, or,
with `infinity`, waits for ever. Check out with `#{timeout => 0}` where
that can happen.

A pool too busy to answer within the timeout and another 500 ms also
returns `{error, checkout_timeout}`. A checkout carries its deadline, so
one the pool only reaches after it has passed does not wait and gets
`{error, checkout_timeout}`, and one that times out that way gives its
lease or its place in the queue back, so a connection the pool hands out
after the caller stopped waiting is not lost to it.

esqlite frees the handle twice when an open fails, which can corrupt the
memory of the whole node, so the pool checks a database path before
esqlite sees it. A path must name a regular file the node can read, or a
missing file in a directory the node can read and write, which SQLite
then creates; anything else, such as a directory, a missing directory or a
dangling symbolic link, is refused with `{error, 14}`
(`SQLITE_CANTOPEN`). So is a path SQLite could not resolve: one that,
made absolute and with its symbolic links followed, comes to 500 bytes or
more, or takes more than 100 symbolic links. A path holding a NUL byte,
or a string path holding a character above 255, is refused with
`{error, invalid_filename}`. `":memory:"` and `""` open as they are.
The checks cannot stop an open that fails on a path that passed them: the
path changed between the check and the open, or the node ran out of file
descriptors or memory. Those still reach the esqlite bug until esqlite
fixes it.

SQLite resolves a `file:` URI itself, so the pool cannot check what one
names, and refuses it with `{error, uri_not_supported}`. The in-memory
forms, which touch no file, are let through: `file::memory:`, optionally
followed by `?cache=shared` or `?cache=private`, and `file:Name?mode=memory`,
`Name` made of ASCII letters, digits, `_`, `-` and `.`, with
`cache=shared` or `cache=private` as the only other parameter, in either
order. With `cache=shared` every connection of the pool, and any other
connection in the node opened with the same URI, shares one database,
which lasts as long as one of them is open.

A restarted pool opens new connections. Connections leased before the
restart are no longer the pool's: their checkins are ignored, and they
are closed when garbage collected. A stopping pool closes only the
connections nobody holds.

`pool_size` from `start_pool/2` opts pre-opens N connections.

## Example

```erlang
{ok, _Pid} = kura_pool_sqlite:start_pool(my_pool, #{
    database => <<":memory:">>,
    pool_size => 1
}).
```
""".

-behaviour(gen_server).
-behaviour(kura_pool).
-behaviour(kura_capabilities).

-export([
    start_pool/2,
    stop_pool/1,
    checkout/2,
    checkin/2,
    give_away/3,
    stats/1,
    capabilities/0,
    capability_model/0
]).

-export([start_link/4, dirty/2]).

-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, format_status/1]).

-include_lib("kernel/include/file.hrl").
-include_lib("kernel/include/logger.hrl").

-define(DEFAULT_WAIT, 5000).
-define(SQLITE_CANTOPEN, 14).
-define(MAX_PATHNAME, 500).
-define(MAX_SYMLINKS, 100).
-define(REPLY_MARGIN, 500).
-define(MAX_WAIT, (16#FFFFFFFF - ?REPLY_MARGIN)).

-define(SETTINGS, [
    ~"query_only",
    ~"writable_schema",
    ~"foreign_keys",
    ~"trusted_schema",
    ~"ignore_check_constraints",
    ~"locking_mode",
    ~"synchronous",
    ~"recursive_triggers",
    ~"max_page_count",
    ~"busy_timeout",
    ~"journal_mode",
    ~"encoding"
]).

-doc "A checked-out connection's lease: its reference, the borrower's monitor, and whether the borrower ran anything but DML or handed the lease on.".
-type lease() :: #{
    lease := reference(), monitor := reference(), dirty := boolean(), given_away := boolean()
}.

-doc "A checkout queued until a connection is free.".
-type waiter() :: #{
    lease := reference(),
    from := gen_server:from(),
    monitor := reference(),
    timer := reference() | infinity
}.

-doc "When a queued checkout stops waiting: a monotonic time in milliseconds, `infinity`, or `now` to not wait.".
-type deadline() :: integer() | infinity | now.

-type outcome() :: kept | {kept, [term()]} | dropped | not_utf8.

-doc "The settings a fresh connection has, which a returned connection is checked against.".
-type baseline() :: #{settings := [term()], db_path := binary() | string()}.

-type state() :: #{
    name := atom(),
    supervisor := pid(),
    db_path := binary() | string(),
    size := non_neg_integer(),
    short := boolean(),
    not_utf8 := boolean(),
    baseline := baseline(),
    available := [esqlite3:esqlite3()],
    out := #{esqlite3:esqlite3() => lease()},
    waiting := gb_trees:tree(integer(), waiter()),
    waiting_leases := #{reference() => integer()},
    waiting_monitors := #{reference() => integer()},
    resetting := #{pid() => {reference(), esqlite3:esqlite3(), gen_server:from() | none}}
}.

-type request() ::
    {checkout, pid(), reference(), deadline()}
    | {checkin, esqlite3:esqlite3(), reference()}
    | {give_away, esqlite3:esqlite3(), reference(), pid()}
    | {dirty, esqlite3:esqlite3()}
    | supervisor
    | stats.

%%----------------------------------------------------------------------
%% kura_pool callbacks
%%----------------------------------------------------------------------

-doc false.
-spec start_pool(kura_pool:name(), kura_pool:opts()) -> {ok, pid()} | {error, term()}.
start_pool(Name, Opts) ->
    DbPath = maps:get(database, Opts, ~":memory:"),
    Size = maps:get(pool_size, Opts, 1),
    kura_pool_sqlite_sup:start(Name, DbPath, Size).

-doc false.
-spec stop_pool(kura_pool:name()) -> ok.
stop_pool(Name) ->
    case call(Name, supervisor) of
        Supervisor when is_pid(Supervisor) -> kura_pool_sqlite_sup:stop(Supervisor);
        {exit, _} -> ok
    end.

-doc """
The pool's size and how many connections are idle, checked out and waited
for. A connection being reset after its checkin counts as neither idle nor
in use. A pool that is not running, or stops while it is asked, returns
`{error, no_pool}`, and one that does not answer within 5 seconds returns
`{error, timeout}`.
""".
-spec stats(kura_pool:name()) ->
    {ok, #{
        size := non_neg_integer(),
        idle := non_neg_integer(),
        in_use := non_neg_integer(),
        waiting := non_neg_integer()
    }}
    | {error, no_pool | timeout}.
stats(Name) ->
    case call(Name, stats) of
        {exit, timeout} -> {error, timeout};
        {exit, _} -> {error, no_pool};
        #{} = Stats -> {ok, Stats}
    end.

-doc false.
-spec checkout(kura_pool:name(), kura_pool:checkout_opts()) ->
    {ok, kura_pool:conn(), kura_pool:token()} | {error, term()}.
checkout(Name, Opts) ->
    Lease = make_ref(),
    Wait = wait(Opts),
    case call(Name, {checkout, self(), Lease, deadline(Wait)}, answered_within(Wait)) of
        {exit, timeout} ->
            gen_server:cast(Name, {abandon, Lease}),
            {error, checkout_timeout};
        {exit, _} ->
            {error, no_pool};
        Reply ->
            Reply
    end.

-doc false.
-spec checkin(kura_pool:name(), kura_pool:token()) -> ok.
checkin(Name, {Name, Conn, Lease}) ->
    _ = call(Name, {checkin, Conn, Lease}),
    ok;
checkin(_Name, _Token) ->
    ok.

-doc """
Move the watch on a borrowed connection to `NewOwner`, so the pool
reclaims the connection when `NewOwner` dies rather than the process
that checked it out.
""".
-spec give_away(kura_pool:token(), pid(), term()) -> ok | {error, term()}.
give_away({Name, Conn, Lease}, NewOwner, _GiftData) when is_pid(NewOwner) ->
    case call(Name, {give_away, Conn, Lease, NewOwner}) of
        {exit, _} -> {error, no_pool};
        Reply -> Reply
    end;
give_away(_Token, _NotPid, _GiftData) ->
    {error, badarg}.

%%----------------------------------------------------------------------
%% kura_capabilities
%%----------------------------------------------------------------------

-doc """
What the SQLite esqlite builds (3.50) supports of kura's standard
capabilities. kura refuses a query that needs one not listed here.

Left out, since SQLite has no such thing: `jsonb` (`json` stands for the
text JSON functions), `arrays`, `advisory_locks`, `listen_notify`,
`select_for_update_skip_locked`, `row_locks`, `distinct_on`, `cursors`,
`concurrent_indexes`, `vector`. Also left out is `full_text_search`: SQLite
has FTS5, but `{Field, matches, Query}` compiles to PostgreSQL's
`to_tsvector`.
""".
-spec capabilities() -> kura_capabilities:capability_set().
capabilities() ->
    [
        returning,
        json,
        partial_indexes,
        window_functions,
        transactions,
        savepoints,
        prepared_statements
    ].

-doc """
The revision of kura's capability checks that `capabilities/0` was written
against. Model 1 checks a query for `full_text_search`, `window_functions`,
`vector`, `select_for_update_skip_locked`, `row_locks` and `distinct_on`,
and `kura_stream` for `cursors`. SQLite has window functions only, so kura
refuses the rest.
""".
-spec capability_model() -> pos_integer().
capability_model() -> 1.

%%----------------------------------------------------------------------
%% gen_server
%%----------------------------------------------------------------------

-doc false.
-spec dirty(kura_pool:name(), esqlite3:esqlite3()) -> ok.
dirty(Name, Conn) ->
    _ = call(Name, {dirty, Conn}),
    ok.

-doc false.
-spec start_link(atom(), binary() | string(), non_neg_integer(), pid()) -> gen_server:start_ret().
start_link(Name, DbPath, Size, Supervisor) ->
    gen_server:start_link({local, Name}, ?MODULE, {Name, DbPath, Size, Supervisor}, []).

-doc false.
-spec init({atom(), binary() | string(), non_neg_integer(), pid()}) ->
    {ok, state()} | {stop, term()}.
init({Name, DbPath, Size, Supervisor}) ->
    process_flag(trap_exit, true),
    case open_n(DbPath, Size, []) of
        {ok, Conns} ->
            {ok, #{
                name => Name,
                supervisor => Supervisor,
                db_path => DbPath,
                size => Size,
                short => false,
                not_utf8 => false,
                baseline => baseline(Conns, DbPath),
                available => Conns,
                out => #{},
                waiting => gb_trees:empty(),
                waiting_leases => #{},
                waiting_monitors => #{},
                resetting => #{}
            }};
        {error, Reason} ->
            {stop, Reason}
    end.

-doc false.
-spec handle_call(request(), gen_server:from(), state()) ->
    {reply, term(), state()} | {noreply, state()}.
handle_call({checkout, Borrower, Lease, Deadline}, From, State0) ->
    case served(replenished(State0)) of
        State = #{name := Name, available := [Conn | Rest]} ->
            Monitor = erlang:monitor(process, Borrower),
            {reply, {ok, Conn, {Name, Conn, Lease}},
                lent(Conn, Lease, Monitor, State#{available := Rest})};
        State ->
            case {outstanding(State), remaining(Deadline)} of
                {false, _} ->
                    {reply, {error, no_conns}, State};
                {true, now} ->
                    {reply, {error, no_conns}, State};
                {true, expired} ->
                    {reply, {error, checkout_timeout}, State};
                {true, Wait} ->
                    {noreply, queued(Borrower, Lease, Wait, From, State)}
            end
    end;
handle_call({checkin, Conn, Lease}, From, State = #{out := Out}) ->
    case Out of
        #{Conn := Held = #{lease := Lease}} ->
            {noreply, returned(Conn, Held#{given_away := false}, From, State)};
        #{} ->
            {reply, ok, State}
    end;
handle_call({give_away, Conn, Lease, NewOwner}, _From, State = #{out := Out}) ->
    case Out of
        #{Conn := Held = #{lease := Lease, monitor := Monitor}} ->
            true = erlang:demonitor(Monitor, [flush]),
            Moved = Held#{monitor := erlang:monitor(process, NewOwner), given_away := true},
            {reply, ok, State#{out := Out#{Conn := Moved}}};
        #{} ->
            {reply, {error, not_checked_out}, State}
    end;
handle_call({dirty, Conn}, _From, State = #{out := Out}) ->
    case Out of
        #{Conn := Held} -> {reply, ok, State#{out := Out#{Conn := Held#{dirty := true}}}};
        #{} -> {reply, ok, State}
    end;
handle_call(supervisor, _From, State = #{supervisor := Supervisor}) ->
    {reply, Supervisor, State};
handle_call(stats, _From, State) ->
    #{size := Size, available := Available, out := Out, waiting := Waiting} = State,
    Stats = #{
        size => Size,
        idle => length(Available),
        in_use => map_size(Out),
        waiting => gb_trees:size(Waiting)
    },
    {reply, Stats, State};
handle_call(_Request, _From, State) ->
    {reply, {error, unknown_request}, State}.

-doc false.
-spec handle_cast(term(), state()) -> {noreply, state()}.
handle_cast({abandon, Lease}, State = #{out := Out}) when is_reference(Lease) ->
    case [{Conn, Held} || Conn := Held = #{lease := L} <- Out, L =:= Lease] of
        [{Conn, Held}] -> {noreply, returned(Conn, Held, none, State)};
        [] -> {noreply, given_up(withdrawn(lease, Lease, State), State)}
    end;
handle_cast(_Request, State) ->
    {noreply, State}.

-doc false.
-spec handle_info(term(), state()) -> {noreply, state()}.
handle_info({reset, Helper, Outcome}, State = #{resetting := Resetting}) when
    is_map_key(Helper, Resetting)
->
    #{Helper := {Monitor, Conn, From}} = Resetting,
    true = erlang:demonitor(Monitor, [flush]),
    Rest = State#{resetting := maps:remove(Helper, Resetting)},
    case Outcome of
        {kept, Settings} when is_list(Settings) ->
            {noreply, restored(Conn, From, kept, learned(Settings, Rest))};
        kept ->
            {noreply, restored(Conn, From, kept, Rest)};
        not_utf8 ->
            {noreply, restored(Conn, From, not_utf8, Rest)};
        _ ->
            {noreply, restored(Conn, From, dropped, Rest)}
    end;
%% A reset helper killed before it reported back leaves the connection in an
%% unknown state.
handle_info({'DOWN', _Monitor, process, Helper, _Reason}, State = #{resetting := Resetting}) when
    is_map_key(Helper, Resetting)
->
    #{Helper := {_, Conn, From}} = Resetting,
    {noreply, restored(Conn, From, dropped, State#{resetting := maps:remove(Helper, Resetting)})};
handle_info({'DOWN', Ref, process, _Pid, _Reason}, State = #{out := Out}) when is_reference(Ref) ->
    case [{Conn, Held} || Conn := Held = #{monitor := Monitor} <- Out, Monitor =:= Ref] of
        [{Conn, Held}] -> {noreply, returned(Conn, Held, none, State)};
        [] -> {noreply, given_up(withdrawn(monitor, Ref, State), State)}
    end;
handle_info({waited, Lease}, State) when is_reference(Lease) ->
    case withdrawn(lease, Lease, State) of
        {#{from := From, monitor := Monitor}, Rest} ->
            true = erlang:demonitor(Monitor, [flush]),
            ok = gen_server:reply(From, {error, checkout_timeout}),
            {noreply, Rest};
        none ->
            {noreply, State}
    end;
handle_info(_Info, State) ->
    {noreply, State}.

-doc false.
-spec terminate(term(), state()) -> ok.
terminate(_Reason, #{available := Available}) ->
    close_each(Available).

%% A crash report would otherwise list every lease, and a lease is what a
%% checkin needs.
-doc false.
-spec format_status(gen_server:format_status()) -> gen_server:format_status().
format_status(Status) ->
    request_name(lease_counts(Status)).

%%----------------------------------------------------------------------
%% Internal
%%----------------------------------------------------------------------

%% A pool that is gone, stopping or too busy to answer must not crash the
%% caller, which may be checking in from an `after` with an exception of
%% its own on the way.
-spec call(atom(), request()) -> dynamic().
call(Name, Request) ->
    call(Name, Request, 5000).

-spec call(atom(), request(), timeout()) -> dynamic().
call(Name, Request, Timeout) ->
    try
        gen_server:call(Name, Request, Timeout)
    catch
        exit:{Reason, _} when
            Reason =:= noproc;
            Reason =:= normal;
            Reason =:= shutdown;
            Reason =:= killed;
            Reason =:= timeout
        ->
            {exit, Reason};
        exit:{{shutdown, _}, _} ->
            {exit, shutdown}
    end.

-spec wait(kura_pool:checkout_opts()) -> timeout().
wait(#{timeout := Wait}) when is_integer(Wait), Wait > ?MAX_WAIT ->
    infinity;
wait(#{timeout := Wait}) when Wait =:= infinity; is_integer(Wait), Wait >= 0 ->
    Wait;
wait(#{timeout := Wait}) ->
    error({badarg, {timeout, Wait}});
wait(#{}) ->
    ?DEFAULT_WAIT.

%% The pool answers a checkout that runs out of time itself, so the call
%% waits a little longer than that for the answer.
-spec answered_within(timeout()) -> timeout().
answered_within(infinity) ->
    infinity;
answered_within(Wait) ->
    Wait + ?REPLY_MARGIN.

%% The request can sit in the pool's mailbox for a while, so it carries
%% when the caller stops waiting rather than for how long.
-spec deadline(timeout()) -> deadline().
deadline(infinity) ->
    infinity;
deadline(0) ->
    now;
deadline(Wait) ->
    erlang:monotonic_time(millisecond) + Wait.

-spec remaining(deadline()) -> timeout() | now | expired.
remaining(infinity) ->
    infinity;
remaining(now) ->
    now;
remaining(Deadline) ->
    case Deadline - erlang:monotonic_time(millisecond) of
        Left when Left > 0 -> Left;
        _ -> expired
    end.

-spec lent(esqlite3:esqlite3(), reference(), reference(), state()) -> state().
lent(Conn, Lease, Monitor, State = #{out := Out}) ->
    State#{
        out := Out#{
            Conn => #{lease => Lease, monitor => Monitor, dirty => false, given_away => false}
        }
    }.

%% A connection can only become free by coming back from a lease or a reset,
%% and not at all once the database has left UTF-8.
-spec outstanding(state()) -> boolean().
outstanding(#{not_utf8 := true}) ->
    false;
outstanding(#{out := Out, resetting := Resetting}) ->
    map_size(Out) + map_size(Resetting) > 0.

-spec queued(pid(), reference(), timeout(), gen_server:from(), state()) -> state().
queued(
    Borrower,
    Lease,
    Wait,
    From,
    State = #{waiting := Waiting, waiting_leases := Leases, waiting_monitors := Monitors}
) ->
    Arrived = erlang:unique_integer([monotonic]),
    Monitor = erlang:monitor(process, Borrower),
    Waiter = #{lease => Lease, from => From, monitor => Monitor, timer => timer(Wait, Lease)},
    State#{
        waiting := gb_trees:insert(Arrived, Waiter, Waiting),
        waiting_leases := Leases#{Lease => Arrived},
        waiting_monitors := Monitors#{Monitor => Arrived}
    }.

-spec timer(timeout(), reference()) -> reference() | infinity.
timer(infinity, _Lease) ->
    infinity;
timer(Wait, Lease) ->
    erlang:send_after(Wait, self(), {waited, Lease}).

-spec withdrawn(lease | monitor, reference(), state()) -> {waiter(), state()} | none.
withdrawn(lease, Lease, State = #{waiting_leases := Leases}) ->
    dequeued(maps:find(Lease, Leases), State);
withdrawn(monitor, Monitor, State = #{waiting_monitors := Monitors}) ->
    dequeued(maps:find(Monitor, Monitors), State).

-spec dequeued({ok, integer()} | error, state()) -> {waiter(), state()} | none.
dequeued({ok, Arrived}, State = #{waiting := Waiting}) ->
    Waiter = gb_trees:get(Arrived, Waiting),
    {Waiter, forgotten(Arrived, Waiter, State)};
dequeued(error, _State) ->
    none.

-spec forgotten(integer(), waiter(), state()) -> state().
forgotten(
    Arrived,
    #{lease := Lease, monitor := Monitor},
    State = #{waiting := Waiting, waiting_leases := Leases, waiting_monitors := Monitors}
) ->
    State#{
        waiting := gb_trees:delete(Arrived, Waiting),
        waiting_leases := maps:remove(Lease, Leases),
        waiting_monitors := maps:remove(Monitor, Monitors)
    }.

-spec given_up({waiter(), state()} | none, state()) -> state().
given_up({#{monitor := Monitor, timer := Timer}, Rest}, _State) ->
    true = erlang:demonitor(Monitor, [flush]),
    ok = cancelled(Timer),
    Rest;
given_up(none, State) ->
    State.

-spec cancelled(reference() | infinity) -> ok.
cancelled(infinity) ->
    ok;
cancelled(Timer) ->
    _ = erlang:cancel_timer(Timer),
    ok.

%% Waiters only queue while no connection is free, so each connection that
%% becomes free goes to the first of them. Once nothing can come back, none
%% of them will be served.
-spec served(state()) -> state().
served(State = #{name := Name, available := [Conn | Rest], waiting := Waiting}) ->
    case gb_trees:is_empty(Waiting) of
        false ->
            {Arrived, Waiter} = gb_trees:smallest(Waiting),
            #{lease := Lease, from := From, monitor := Monitor, timer := Timer} = Waiter,
            ok = cancelled(Timer),
            ok = gen_server:reply(From, {ok, Conn, {Name, Conn, Lease}}),
            Others = forgotten(Arrived, Waiter, State#{available := Rest}),
            served(lent(Conn, Lease, Monitor, Others));
        true ->
            State
    end;
served(State = #{waiting := Waiting}) ->
    case outstanding(State) of
        true ->
            State;
        false ->
            _ = [refused(Waiter) || Waiter <- gb_trees:values(Waiting)],
            State#{waiting := gb_trees:empty(), waiting_leases := #{}, waiting_monitors := #{}}
    end.

-spec refused(waiter()) -> ok.
refused(#{from := From, monitor := Monitor, timer := Timer}) ->
    true = erlang:demonitor(Monitor, [flush]),
    ok = cancelled(Timer),
    gen_server:reply(From, {error, no_conns}).

-spec returned(esqlite3:esqlite3(), lease(), gen_server:from() | none, state()) -> state().
returned(
    Conn,
    Held = #{monitor := Monitor},
    From,
    State = #{name := Name, out := Out, resetting := Resetting, baseline := Baseline}
) ->
    true = erlang:demonitor(Monitor, [flush]),
    Pool = self(),
    {Helper, HelperMonitor} = spawn_monitor(fun() ->
        Pool ! {reset, self(), outcome(Name, Conn, Held, Baseline)}
    end),
    State#{
        out := maps:remove(Conn, Out),
        resetting := Resetting#{Helper => {HelperMonitor, Conn, From}}
    }.

-spec learned([term()], state()) -> state().
learned(Settings, State = #{baseline := Baseline}) ->
    State#{baseline := Baseline#{settings := Settings}}.

-spec restored(esqlite3:esqlite3(), gen_server:from() | none, kept | dropped | not_utf8, state()) ->
    state().
restored(Conn, From, kept, State = #{available := Available}) ->
    ok = replied(From),
    served(State#{available := [Conn | Available]});
%% esqlite's close is not safe against a statement another process is still
%% running on the connection, and gives up without closing when its rollback
%% fails, so a dropped connection is left to its destructor.
restored(_Conn, From, dropped, State) ->
    ok = replied(From),
    served(opened(State));
%% Every connection on the file now reads it in another encoding, the idle
%% ones included, and so would any connection opened in their place.
restored(_Conn, From, not_utf8, State = #{name := Name, not_utf8 := Logged}) ->
    ok = replied(From),
    case Logged of
        true -> ok;
        false -> ?LOG_ERROR(#{event => database_not_utf8, pool => Name})
    end,
    served(State#{available := [], not_utf8 := true}).

%% A connection that could not be replaced is opened on a later checkout.
-spec replenished(state()) -> state().
replenished(
    State = #{size := Size, available := [], out := Out, resetting := Resetting}
) when map_size(Out) + map_size(Resetting) < Size ->
    opened(State);
replenished(State) ->
    State.

-spec opened(state()) -> state().
opened(State = #{not_utf8 := true}) ->
    State;
opened(State = #{name := Name, db_path := DbPath, available := Available, short := Short}) ->
    case connected(DbPath) of
        {ok, Fresh} ->
            State#{available := [Fresh | Available], short := false};
        {error, _} when Short ->
            State;
        {error, Reason} ->
            ?LOG_WARNING(#{event => connection_not_replaced, pool => Name, reason => Reason}),
            State#{short := true}
    end.

-spec replied(gen_server:from() | none) -> ok.
replied(none) -> ok;
replied(From) -> gen_server:reply(From, ok).

%% A connection still inside a transaction would hand its open transaction,
%% and on a file database its write lock, to the next borrower.
%%
%% The empty statement first waits for the connection's mutex, so a
%% statement the borrower was running when it died, such as a COMMIT
%% waiting on a lock, has returned before the transaction state is read.
%% Until then `get_autocommit/1` can report a transaction that is still
%% open as finished.
-spec reset(esqlite3:esqlite3(), boolean(), baseline()) -> outcome().
reset(Conn, Dirty, Baseline) ->
    _ = esqlite3:exec(Conn, ~""),
    case
        rolled_back(Conn) andalso foreign_keys_restored(Conn) andalso
            esqlite3:q(Conn, ~"PRAGMA encoding")
    of
        [[~"UTF-8"]] when Dirty -> inspected(Conn, Baseline);
        [[~"UTF-8"]] -> kept;
        false -> unlocked(Conn);
        _ -> not_utf8(Conn, Baseline)
    end.

%% A lease that fixed the encoding of an empty file database changes it for
%% every connection on that file, including ones whose leases ran only DML.
%% One that only set it, on a database still empty or on `:memory:`, changed
%% its own connection, which a new connection shows.
-spec not_utf8(esqlite3:esqlite3(), baseline()) -> dropped | not_utf8.
not_utf8(Conn, #{db_path := DbPath}) ->
    dropped = unlocked(Conn),
    Opened = apart(fun() ->
        case utf8_opened(DbPath) of
            {ok, New} -> closed(New);
            {error, Reason} -> Reason
        end
    end),
    case Opened of
        {unsupported_encoding, _} -> not_utf8;
        _ -> dropped
    end.

-spec outcome(atom(), esqlite3:esqlite3(), lease(), baseline()) -> outcome().
outcome(Name, Conn, #{dirty := Dirty, given_away := GivenAway}, Baseline) ->
    try
        reclaimed(Conn, GivenAway, reset(Conn, Dirty, Baseline))
    catch
        Class:Reason ->
            ?LOG_WARNING(#{
                event => connection_reset_failed, pool => Name, class => Class, reason => Reason
            }),
            dropped
    end.

%% A lease handed on with `give_away/3` and reclaimed from its new owner may
%% still be in use by the process that handed it on.
-spec reclaimed(esqlite3:esqlite3(), boolean(), outcome()) -> outcome().
reclaimed(Conn, true, Outcome) when Outcome =/= dropped, Outcome =/= not_utf8 ->
    unlocked(Conn);
reclaimed(_Conn, _GivenAway, Outcome) ->
    Outcome.

%% A dropped connection lives on until no process holds it. In EXCLUSIVE
%% locking mode it would keep the database locked all that time; back in
%% NORMAL mode it gives the lock up on its next access.
-spec unlocked(esqlite3:esqlite3()) -> dropped.
unlocked(Conn) ->
    _ = esqlite3:exec(Conn, ~"PRAGMA locking_mode = NORMAL; SELECT count(*) FROM sqlite_schema"),
    dropped.

-spec foreign_keys_restored(esqlite3:esqlite3()) -> boolean().
foreign_keys_restored(Conn) ->
    esqlite3:exec(Conn, ~"PRAGMA foreign_keys = ON") =:= ok.

-spec rolled_back(esqlite3:esqlite3()) -> boolean().
rolled_back(Conn) ->
    case esqlite3:get_autocommit(Conn) of
        true ->
            true;
        false ->
            _ = esqlite3:exec(Conn, ~"ROLLBACK"),
            esqlite3:get_autocommit(Conn)
    end.

-spec inspected(esqlite3:esqlite3(), baseline()) -> outcome().
inspected(Conn, Baseline) ->
    case apart(fun() -> unchanged(Conn, Baseline) end) of
        true -> kept;
        {new, Settings} when is_list(Settings) -> {kept, Settings};
        _ -> unlocked(Conn)
    end.

-spec unchanged(esqlite3:esqlite3(), baseline()) -> boolean() | {new, [term()]}.
unchanged(Conn, #{settings := Opened, db_path := DbPath}) ->
    Temp = esqlite3:q(Conn, ~"SELECT count(*) FROM temp.sqlite_schema"),
    Attached = esqlite3:q(
        Conn, ~"SELECT count(*) FROM pragma_database_list WHERE name NOT IN ('main', 'temp')"
    ),
    case {Temp, Attached} =:= {[[0]], [[0]]} andalso settings(Conn) of
        false -> false;
        Opened -> true;
        Settings -> Settings =:= settings_of_new(DbPath) andalso {new, Settings}
    end.

%% WAL is kept in the database file, and a connection opened on a WAL
%% database starts from other defaults (`synchronous`), so a lease that
%% switched the journal mode changed what a new connection has. Settings
%% that differ from the baseline are held against a connection opened now,
%% and become the baseline if they match it.
-spec settings_of_new(binary() | string()) -> [term()] | {error, term()}.
settings_of_new(DbPath) ->
    case utf8_opened(DbPath) of
        {ok, New} ->
            Settings = settings(New),
            closed = closed(New),
            Settings;
        {error, Reason} ->
            {error, Reason}
    end.

-spec baseline([esqlite3:esqlite3()], binary() | string()) -> baseline().
baseline([Conn | _], DbPath) ->
    case apart(fun() -> settings(Conn) end) of
        Settings when is_list(Settings) -> #{settings => Settings, db_path => DbPath}
    end;
baseline([], DbPath) ->
    #{settings => [], db_path => DbPath}.

-spec settings(esqlite3:esqlite3()) -> [term()].
settings(Conn) ->
    [esqlite3:q(Conn, [~"PRAGMA ", Setting]) || Setting <- ?SETTINGS].

%% A statement is finalized when it is garbage collected, under its
%% connection's lock, so a process that collects one while a borrower runs
%% a long statement on that connection stalls its scheduler. Run in a
%% process of its own, the statements are finalized when it exits, and
%% erpc returns only after that.
-spec apart(fun(() -> term())) -> term().
apart(Fun) ->
    erpc:call(node(), Fun, #{timeout => infinity, always_spawn => true}).

-spec closed(esqlite3:esqlite3()) -> closed.
closed(Conn) ->
    try esqlite3:close(Conn) of
        _ -> closed
    catch
        _:_ -> closed
    end.

-spec lease_counts(gen_server:format_status()) -> gen_server:format_status().
lease_counts(
    Status = #{state := State = #{out := Out, resetting := Resetting, waiting_leases := Waiting}}
) when
    is_map(Out), is_map(Resetting), is_map(Waiting)
->
    Counted = maps:without([waiting_leases, waiting_monitors], State),
    Status#{
        state := Counted#{
            out => map_size(Out),
            resetting => map_size(Resetting),
            waiting => map_size(Waiting)
        }
    };
lease_counts(Status) ->
    Status.

-spec request_name(gen_server:format_status()) -> gen_server:format_status().
request_name(Status = #{message := Message}) when is_tuple(Message), tuple_size(Message) > 0 ->
    Status#{message := element(1, Message)};
request_name(Status) ->
    Status.

-spec open_n(binary() | string(), non_neg_integer(), [esqlite3:esqlite3()]) ->
    {ok, [esqlite3:esqlite3()]} | {error, term()}.
open_n(_DbPath, 0, Acc) ->
    {ok, Acc};
open_n(DbPath, N, Acc) when N > 0 ->
    case utf8_opened(DbPath) of
        {ok, Conn} ->
            open_n(DbPath, N - 1, [Conn | Acc]);
        {error, _} = Err ->
            close_each(Acc),
            Err
    end.

%% `foreign_keys` is a flag on the connection and reads nothing from the
%% database, so it cannot wait on a lock the way a schema read can.
-spec connected(binary() | string()) -> {ok, esqlite3:esqlite3()} | {error, term()}.
connected(DbPath) ->
    case openable(filename(DbPath)) of
        {ok, Filename} -> foreign_keys_on(esqlite3:open(binary_to_list(Filename)));
        {error, _} = Refused -> Refused
    end.

-spec filename(binary() | string()) -> binary() | {error, invalid_filename}.
filename(Path) when is_binary(Path) ->
    Path;
filename(Path) ->
    try
        list_to_binary(Path)
    catch
        error:badarg -> {error, invalid_filename}
    end.

%% esqlite closes the handle twice when SQLite cannot open a file, which
%% corrupts the heap of the whole node, so only a file that exists, or that
%% SQLite can create, reaches it. A `file:` URI names a file only SQLite
%% can resolve, so only the in-memory forms that touch no file pass.
-spec openable(binary() | {error, invalid_filename}) ->
    {ok, binary()} | {error, invalid_filename | uri_not_supported | ?SQLITE_CANTOPEN}.
openable({error, _} = Invalid) ->
    Invalid;
openable(Memory) when Memory =:= ~":memory:"; Memory =:= ~"" ->
    {ok, Memory};
openable(<<"file:", Uri/binary>> = Memory) ->
    case in_memory(binary:split(Uri, ~"?")) of
        true -> {ok, Memory};
        false -> {error, uri_not_supported}
    end;
openable(Path) ->
    case binary:match(Path, <<0>>) of
        nomatch -> reachable(Path);
        _ -> {error, invalid_filename}
    end.

%% SQLite cannot open a file whose path, made absolute and with every
%% symbolic link in it followed, does not fit its 512-byte buffer, or that
%% takes more symbolic links than it follows. Both limits are kept with a
%% margin.
-spec reachable(binary()) -> {ok, binary()} | {error, ?SQLITE_CANTOPEN}.
reachable(Path) ->
    case resolvable(Path) of
        true -> regular(Path, file:read_file_info(Path));
        false -> {error, ?SQLITE_CANTOPEN}
    end.

-spec resolvable(binary()) -> boolean().
resolvable(<<"/", _/binary>> = Path) ->
    resolved(~"", 0, elements(Path));
resolvable(Path) ->
    case file:get_cwd() of
        {ok, Cwd} -> resolvable_from(native(Cwd), Path);
        {error, _} -> false
    end.

-spec resolvable_from(binary() | error, binary()) -> boolean().
resolvable_from(Cwd, Path) when is_binary(Cwd) ->
    resolved(~"", 0, elements(Cwd) ++ elements(Path));
resolvable_from(error, _Path) ->
    false.

%% Follows SQLite's unixFullPathname: each element is appended and, if it
%% is a symbolic link, replaced by its target; `..` drops the element
%% before it as resolved so far.
-spec resolved(binary(), non_neg_integer(), [binary()]) -> boolean().
resolved(Out, _Hops, []) ->
    byte_size(Out) >= 2;
resolved(Out, Hops, [~"." | Rest]) ->
    resolved(Out, Hops, Rest);
resolved(Out, Hops, [~".." | Rest]) ->
    resolved(parent(Out), Hops, Rest);
resolved(Out, Hops, [Name | Rest]) ->
    Here = <<Out/binary, "/", Name/binary>>,
    case byte_size(Here) < ?MAX_PATHNAME andalso file:read_link_info(Here) of
        false ->
            false;
        {ok, #file_info{type = symlink}} when Hops >= ?MAX_SYMLINKS ->
            false;
        {ok, #file_info{type = symlink}} ->
            linked(Out, Hops + 1, file:read_link_all(Here), Rest);
        {ok, #file_info{}} ->
            resolved(Here, Hops, Rest);
        {error, enoent} ->
            resolved(Here, Hops, Rest);
        {error, _} ->
            false
    end.

-spec parent(binary()) -> binary().
parent(Path) ->
    parent(Path, byte_size(Path) - 1).

-spec parent(binary(), integer()) -> binary().
parent(_Path, At) when At =< 0 ->
    ~"";
parent(Path, At) ->
    case binary:at(Path, At) of
        $/ -> binary:part(Path, 0, At);
        _ -> parent(Path, At - 1)
    end.

-spec linked(binary(), non_neg_integer(), {ok, file:filename_all()} | {error, term()}, [binary()]) ->
    boolean().
linked(Out, Hops, {ok, Target}, Rest) ->
    case native(Target) of
        <<"/", _/binary>> = Absolute -> resolved(~"", Hops, elements(Absolute) ++ Rest);
        <<_, _/binary>> = Relative -> resolved(Out, Hops, elements(Relative) ++ Rest);
        _ -> false
    end;
linked(_Out, _Hops, {error, _}, _Rest) ->
    false.

-spec elements(binary()) -> [binary()].
elements(Path) ->
    [Element || Element <- binary:split(Path, ~"/", [global]), Element =/= ~""].

-spec native(file:filename_all()) -> binary() | error.
native(Name) when is_binary(Name) ->
    Name;
native(Name) ->
    case unicode:characters_to_binary(Name, unicode, file:native_name_encoding()) of
        Bytes when is_binary(Bytes) -> Bytes;
        _ -> error
    end.

-spec regular(binary(), {ok, #file_info{}} | {error, term()}) ->
    {ok, binary()} | {error, ?SQLITE_CANTOPEN}.
regular(Path, {ok, #file_info{type = regular, access = Access}}) when
    Access =:= read; Access =:= read_write
->
    {ok, Path};
%% SQLite creates a missing file itself, 0644 less the umask, and fails the
%% open if it cannot.
regular(Path, {error, enoent}) ->
    case {file:read_file_info(filename:dirname(Path)), file:read_link_info(Path)} of
        {{ok, #file_info{type = directory, access = read_write}}, {error, enoent}} ->
            {ok, Path};
        {_, _} ->
            {error, ?SQLITE_CANTOPEN}
    end;
regular(_Path, _Other) ->
    {error, ?SQLITE_CANTOPEN}.

-spec in_memory([binary()]) -> boolean().
in_memory([~":memory:"]) ->
    true;
in_memory([~":memory:", Cache]) ->
    cache(Cache);
in_memory([Name, Query]) ->
    plain(Name) andalso memory_mode(binary:split(Query, ~"&", [global]));
in_memory(_Uri) ->
    false.

-spec memory_mode([binary()]) -> boolean().
memory_mode([~"mode=memory"]) -> true;
memory_mode([~"mode=memory", Cache]) -> cache(Cache);
memory_mode([Cache, ~"mode=memory"]) -> cache(Cache);
memory_mode(_Query) -> false.

-spec cache(binary()) -> boolean().
cache(Cache) ->
    Cache =:= ~"cache=shared" orelse Cache =:= ~"cache=private".

-spec plain(binary()) -> boolean().
plain(Name) ->
    Name =/= ~"" andalso
        [
            Char
         || <<Char>> <= Name,
            not (Char >= $a andalso Char =< $z),
            not (Char >= $A andalso Char =< $Z),
            not (Char >= $0 andalso Char =< $9),
            not lists:member(Char, [$_, $-, $.])
        ] =:= [].

-spec foreign_keys_on({ok, esqlite3:esqlite3()} | {error, term()}) ->
    {ok, esqlite3:esqlite3()} | {error, term()}.
foreign_keys_on({ok, Conn}) ->
    ok = esqlite3:exec(Conn, ~"PRAGMA foreign_keys = ON"),
    {ok, Conn};
foreign_keys_on({error, _} = Error) ->
    Error.

-spec utf8_opened(binary() | string()) -> {ok, esqlite3:esqlite3()} | {error, term()}.
utf8_opened(DbPath) ->
    case connected(DbPath) of
        {ok, Conn} -> utf8(Conn);
        {error, _} = Error -> Error
    end.

-spec utf8(esqlite3:esqlite3()) -> {ok, esqlite3:esqlite3()} | {error, term()}.
utf8(Conn) ->
    case esqlite3:q(Conn, ~"PRAGMA encoding") of
        [[~"UTF-8"]] ->
            {ok, Conn};
        [[Encoding]] ->
            closed = closed(Conn),
            {error, {unsupported_encoding, Encoding}};
        {error, _} = Error ->
            closed = closed(Conn),
            Error
    end.

-spec close_each([esqlite3:esqlite3()]) -> ok.
close_each([]) ->
    ok;
close_each([Conn | Rest]) ->
    closed = closed(Conn),
    close_each(Rest).
