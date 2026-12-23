-module(tsuzuki_ct_node).
-moduledoc """
Starts kura and tsuzuki against the test database, on the suite's node or on
a peer. The two share nothing but PostgreSQL.
""".

-export([start/0, migrate/0, port/0, env/0]).

-define(REPO, tsuzuki_test_repo).

-spec start() -> ok.
start() ->
    _ = application:load(kura),
    _ = application:load(tsuzuki),
    ok = application:set_env(kura, repos, #{?REPO => repo()}),
    _ = [ok = application:set_env(tsuzuki, K, V) || K := V <- env()],
    {ok, _} = application:ensure_all_started(kura_postgres),
    {ok, _} = application:ensure_all_started(kura),
    {ok, _} = application:ensure_all_started(tsuzuki),
    ok.

-doc """
Drop and create tsuzuki's tables from its migration modules. A host runs them
with `kura_migrator:migrate/1` through a repo whose `migration_apps/0` lists
`tsuzuki`; this suite's repo belongs to no application, so it applies them
itself.
""".
-spec migrate() -> ok.
migrate() ->
    {ok, _} = kura_repo_worker:query(
        ?REPO,
        ~"DROP TABLE IF EXISTS tsuzuki_instances, tsuzuki_journal, tsuzuki_effects, tsuzuki_inbox",
        []
    ),
    _ = [apply_up(M) || M <- migrations()],
    ok.

migrations() ->
    {ok, Modules} = application:get_key(tsuzuki, modules),
    lists:sort([M || M <- Modules, re:run(atom_to_list(M), "^m[0-9]{14}_") =/= nomatch]).

apply_up(Module) ->
    [
        {ok, _} = kura_repo_worker:query(?REPO, kura_migrator:compile_operation(?REPO, Op), [])
     || Op <- Module:up()
    ].

-spec env() -> #{atom() => term()}.
env() ->
    #{
        repo => ?REPO,
        key => {env, "TSUZUKI_TEST_KEY"},
        lease_ttl_ms => 1000,
        sweep_ms => 200
    }.

repo() ->
    #{
        backend => kura_backend_postgres,
        host => "localhost",
        port => port(),
        database => "tsuzuki_test",
        user => "postgres",
        password => "root",
        pool_size => 5
    }.

-spec port() -> pos_integer().
port() ->
    case os:getenv("TSUZUKI_TEST_DB_PORT") of
        false -> 5559;
        "" -> 5559;
        Port -> list_to_integer(Port)
    end.
