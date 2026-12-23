-module(tsuzuki_SUITE).
-moduledoc """
tsuzuki against PostgreSQL (`docker compose up -d`, port 5559 or
`TSUZUKI_TEST_DB_PORT`). Cases that need a second node start a `peer` that
shares nothing with this one but the database.
""".

-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-export([all/0, init_per_suite/1, end_per_suite/1, init_per_testcase/2, end_per_testcase/2]).
-export([
    approval_flow/1,
    reject_stops/1,
    duplicate_start/1,
    send_errors/1,
    journal_records_transitions/1,
    call_and_next_event/1,
    generic_timeout/1,
    killed_node_resumes_elsewhere/1,
    effect_not_rerun_after_crash/1,
    timeout_fires_after_restart/1,
    postponed_event_survives_restart/1,
    send_starts_unowned_instance/1,
    concurrent_claims_one_winner/1,
    stolen_lease_fences_commit/1,
    stolen_lease_found_by_sweep/1,
    tampered_snapshot_refused/1,
    newer_data_vsn_refused/1
]).

-define(REPO, tsuzuki_test_repo).
-define(KEY, "0123456789abcdef0123456789abcdef0123456789abcdef").

all() ->
    [
        approval_flow,
        reject_stops,
        duplicate_start,
        send_errors,
        journal_records_transitions,
        call_and_next_event,
        generic_timeout,
        killed_node_resumes_elsewhere,
        effect_not_rerun_after_crash,
        timeout_fires_after_restart,
        postponed_event_survives_restart,
        send_starts_unowned_instance,
        concurrent_claims_one_winner,
        stolen_lease_fences_commit,
        stolen_lease_found_by_sweep,
        tampered_snapshot_refused,
        newer_data_vsn_refused
    ].

init_per_suite(Config) ->
    true = os:putenv("TSUZUKI_TEST_KEY", ?KEY),
    ok = tsuzuki_ct_node:start(),
    ok = application:stop(tsuzuki),
    ok = tsuzuki_ct_node:migrate(),
    Config.

end_per_suite(_Config) ->
    _ = application:stop(tsuzuki),
    ok.

init_per_testcase(Case, Config) ->
    Dir = filename:join(?config(priv_dir, Config), atom_to_list(Case)),
    ok = filelib:ensure_path(Dir),
    true = os:putenv("TSUZUKI_TEST_DIR", Dir),
    {ok, _} = application:ensure_all_started(tsuzuki),
    {ok, _} = kura_repo_worker:query(
        ?REPO, ~"TRUNCATE tsuzuki_instances, tsuzuki_journal, tsuzuki_effects, tsuzuki_inbox", []
    ),
    [{dir, Dir} | Config].

end_per_testcase(_Case, _Config) ->
    {ok, _} = application:ensure_all_started(tsuzuki),
    ok.

%%----------------------------------------------------------------------
%% One node
%%----------------------------------------------------------------------

approval_flow(_Config) ->
    {ok, Pid} = tsuzuki:start(~"order-1", approval, #{order => 1, amount => 4900}),
    ok = wait(fun() -> tsz_effects:calls(ask) =:= 1 end),
    ?assertMatch({ok, #{state := requested, status := running}}, tsuzuki:get(~"order-1")),
    ok = tsuzuki:send(~"order-1", {approve, ~"maria"}),
    ok = wait(fun() -> not is_process_alive(Pid) end),
    {ok, #{status := done, data := Data}} = tsuzuki:get(~"order-1"),
    ?assertMatch(
        #{outcome := charged, approved_by := ~"maria", receipt := #{amount := 4900}}, Data
    ),
    ?assertEqual(1, tsz_effects:calls(charge)),
    [Key] = tsz_effects:keys(charge),
    ?assertEqual(64, byte_size(Key)),
    ?assertMatch(#{receipt := #{key := Key}}, Data).

reject_stops(_Config) ->
    {ok, Pid} = tsuzuki:start(~"order-2", approval, #{order => 2, amount => 1}),
    ok = tsuzuki:send(~"order-2", reject),
    ok = wait(fun() -> not is_process_alive(Pid) end),
    ?assertMatch({ok, #{status := done, data := #{outcome := rejected}}}, tsuzuki:get(~"order-2")),
    ?assertEqual({error, stopped}, tsuzuki:send(~"order-2", reject)),
    ?assertEqual(0, tsz_effects:calls(charge)).

duplicate_start(_Config) ->
    {ok, _} = tsuzuki:start(~"dup", counter, []),
    ?assertEqual({error, already_started}, tsuzuki:start(~"dup", counter, [])),
    ok = stop_local(~"dup"),
    ?assertEqual({error, already_started}, tsuzuki:start(~"dup", counter, [])).

send_errors(_Config) ->
    ?assertEqual({error, not_found}, tsuzuki:send(~"nobody", hello)),
    ?assertEqual({error, bad_id}, tsuzuki:send(~"", hello)),
    ?assertEqual({error, bad_id}, tsuzuki:start(binary:copy(~"x", 256), counter, [])),
    ?assertEqual({error, not_found}, tsuzuki:get(~"nobody")).

journal_records_transitions(_Config) ->
    {ok, _} = tsuzuki:start(~"j", counter, []),
    ok = tsuzuki:send(~"j", {add, 2}),
    ok = tsuzuki:send(~"j", hold),
    ok = wait(fun() -> state(~"j") =:= held end),
    {ok, Journal} = tsuzuki:journal(~"j"),
    ?assertMatch(
        [
            #{seq := 1, kind := ~"init", state := open},
            #{seq := 2, kind := ~"cast", event := {add, 2}, state := open},
            #{seq := 3, kind := ~"cast", event := hold, state := held}
        ],
        Journal
    ).

call_and_next_event(_Config) ->
    {ok, _} = tsuzuki:start(~"c", counter, []),
    ?assertEqual(5, tsuzuki:call(~"c", {add, 5})),
    ok = tsuzuki:send(~"c", {tick, 3}),
    ok = wait(fun() -> ticks(~"c") =:= 3 end),
    ?assertMatch({open, #{n := 5, ticks := 3}}, tsuzuki:call(~"c", get)).

generic_timeout(_Config) ->
    {ok, _} = tsuzuki:start(~"g", counter, []),
    ok = tsuzuki:send(~"g", {poke_in, 300}),
    ok = wait(fun() -> maps:get(poked, data(~"g"), false) end).

%%----------------------------------------------------------------------
%% Restarts
%%----------------------------------------------------------------------

killed_node_resumes_elsewhere(Config) ->
    Peer = peer(Config),
    {ok, _} = peer:call(Peer, tsuzuki, start, [~"order-k", approval, #{order => 7, amount => 100}]),
    ok = wait(fun() -> tsz_effects:calls(ask) =:= 1 end),
    Other = owner(~"order-k"),
    ?assertNotEqual(tsuzuki_config:owner(), Other),
    ok = kill_peer(Peer),
    ok = wait(fun() -> owner(~"order-k") =:= tsuzuki_config:owner() end),
    ok = wait(fun() -> is_pid(tsuzuki:whereis(~"order-k")) end),
    ok = tsuzuki:send(~"order-k", {approve, ~"lena"}),
    ok = wait(fun() -> status(~"order-k") =:= done end),
    ?assertEqual(1, tsz_effects:calls(ask)),
    ?assertEqual(1, tsz_effects:calls(charge)),
    ?assertMatch(#{outcome := charged}, data(~"order-k")).

effect_not_rerun_after_crash(_Config) ->
    Args = #{order => 8, amount => 250, crash_after_charge => true},
    {ok, Pid} = tsuzuki:start(~"order-c", approval, Args),
    ok = tsuzuki:send(~"order-c", {approve, ~"ali"}),
    ok = wait(fun() -> not is_process_alive(Pid) end),
    ?assertEqual(1, tsz_effects:calls(charge)),
    ?assertEqual(approved, state(~"order-c")),
    ok = wait(fun() -> status(~"order-c") =:= done end),
    ?assertEqual(1, tsz_effects:calls(charge)),
    [Key] = tsz_effects:keys(charge),
    ?assertMatch(#{outcome := charged, receipt := #{key := Key}}, data(~"order-c")).

timeout_fires_after_restart(Config) ->
    Peer = peer(Config),
    Args = #{order => 9, amount => 1, timeout => 2500},
    {ok, _} = peer:call(Peer, tsuzuki, start, [~"order-t", approval, Args]),
    ok = wait(fun() -> tsz_effects:calls(ask) =:= 1 end),
    ok = kill_peer(Peer),
    ok = wait(fun() -> status(~"order-t") =:= done end, 100),
    ?assertMatch(#{outcome := expired}, data(~"order-t")),
    ?assertEqual(1, tsz_effects:calls(ask)),
    {ok, Journal} = tsuzuki:journal(~"order-t"),
    ?assertMatch(#{kind := ~"stop", type := state_timeout, event := expire}, lists:last(Journal)).

postponed_event_survives_restart(_Config) ->
    {ok, Pid} = tsuzuki:start(~"p", counter, []),
    ok = tsuzuki:send(~"p", hold),
    ok = tsuzuki:send(~"p", {add, 4}),
    ok = wait(fun() -> state(~"p") =:= held end),
    ok = kill(Pid),
    ok = wait(fun() -> is_pid(tsuzuki:whereis(~"p")) end),
    ok = tsuzuki:send(~"p", release),
    ok = wait(fun() -> maps:get(n, data(~"p")) =:= 4 end),
    ?assertEqual(open, state(~"p")).

send_starts_unowned_instance(_Config) ->
    {ok, Pid} = tsuzuki:start(~"u", counter, []),
    ok = kill(Pid),
    {ok, _} = kura_repo_worker:query(
        ?REPO, ~"UPDATE tsuzuki_instances SET owner_id = NULL WHERE id = 'u'", []
    ),
    ok = tsuzuki:send(~"u", {add, 3}),
    ?assert(is_pid(tsuzuki:whereis(~"u"))),
    ok = wait(fun() -> maps:get(n, data(~"u")) =:= 3 end).

%%----------------------------------------------------------------------
%% Ownership
%%----------------------------------------------------------------------

concurrent_claims_one_winner(Config) ->
    Peer = peer(Config),
    {ok, _} = peer:call(Peer, tsuzuki, start, [~"race", counter, []]),
    ok = application:stop(tsuzuki),
    ok = kill_peer(Peer),
    {ok, _} = kura_repo_worker:query(
        ?REPO, ~"UPDATE tsuzuki_instances SET lease_expires_at = 0 WHERE id = 'race'", []
    ),
    Self = self(),
    Owners = [iolist_to_binary(io_lib:format("owner-~b", [N])) || N <- lists:seq(1, 20)],
    Claimers = [spawn_link(fun() -> claimer(Self, O) end) || O <- Owners],
    _ = [P ! go || P <- Claimers],
    Results = gather(Owners),
    ?assertEqual(1, length([O || {O, true} <- Results])),
    [Winner] = [O || {O, true} <- Results],
    ?assertEqual(Winner, owner(~"race")).

stolen_lease_fences_commit(_Config) ->
    {ok, Pid} = tsuzuki:start(~"order-s", approval, #{order => 3, amount => 10}),
    ok = wait(fun() -> seq(~"order-s") =:= 2 end),
    ok = steal(~"order-s"),
    Ref = monitor(process, Pid),
    ok = tsuzuki_store:enqueue(~"order-s", {approve, ~"eve"}),
    Pid ! tsuzuki_poll,
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual({shutdown, lease_lost}, Reason)
    after 5000 -> ct:fail(not_fenced)
    end,
    ?assertEqual(2, seq(~"order-s")),
    ?assertEqual(~"intruder", owner(~"order-s")),
    ?assertEqual(requested, state(~"order-s")),
    ?assertEqual(0, tsz_effects:calls(charge)).

stolen_lease_found_by_sweep(_Config) ->
    {ok, Pid} = tsuzuki:start(~"order-w", approval, #{order => 4, amount => 10}),
    ok = wait(fun() -> seq(~"order-w") =:= 2 end),
    Ref = monitor(process, Pid),
    ok = steal(~"order-w"),
    receive
        {'DOWN', Ref, process, Pid, Reason} -> ?assertEqual({shutdown, lease_lost}, Reason)
    after 5000 -> ct:fail(not_fenced)
    end,
    ?assertEqual(~"intruder", owner(~"order-w")).

%%----------------------------------------------------------------------
%% Stored terms
%%----------------------------------------------------------------------

tampered_snapshot_refused(_Config) ->
    {ok, Pid} = tsuzuki:start(~"x", counter, []),
    ok = kill(Pid),
    {ok, _} = kura_repo_worker:query(
        ?REPO,
        ~"UPDATE tsuzuki_instances SET snapshot = snapshot || '\\x00'::bytea, owner_id = NULL WHERE id = 'x'",
        []
    ),
    ?assertEqual({error, {snapshot, tampered}}, tsuzuki:get(~"x")),
    ok = tsuzuki_node:sweep(),
    ?assertEqual(undefined, tsuzuki:whereis(~"x")).

newer_data_vsn_refused(_Config) ->
    {ok, Pid} = tsuzuki:start(~"v", counter, []),
    ok = kill(Pid),
    {ok, Row} = tsuzuki_store:load(~"v"),
    {ok, Snapshot} = tsuzuki_store:snapshot(Row),
    ok = tsuzuki_store:commit(#{
        id => ~"v",
        owner => tsuzuki_config:owner(),
        seq => 1,
        snapshot => Snapshot#{vsn := 99},
        kind => ~"test",
        entry => #{},
        inbox => undefined
    }),
    {ok, _} = kura_repo_worker:query(
        ?REPO, ~"UPDATE tsuzuki_instances SET owner_id = NULL WHERE id = 'v'", []
    ),
    ok = tsuzuki_node:sweep(),
    ?assertEqual(undefined, tsuzuki:whereis(~"v")),
    ?assertEqual(2, seq(~"v")).

%%----------------------------------------------------------------------
%% Helpers
%%----------------------------------------------------------------------

claimer(Parent, Owner) ->
    receive
        go -> Parent ! {claimed, Owner, tsuzuki_store:claim(~"race", Owner)}
    end.

gather(Owners) ->
    [
        receive
            {claimed, O, Result} -> {O, Result}
        after 5000 -> ct:fail({no_claim_result, O})
        end
     || O <- Owners
    ].

steal(Id) ->
    {ok, _} = kura_repo_worker:query(
        ?REPO,
        ~"UPDATE tsuzuki_instances SET owner_id = 'intruder', lease_expires_at = $2 WHERE id = $1",
        [Id, erlang:system_time(millisecond) + 600000]
    ),
    ok.

stop_local(Id) ->
    ok = tsuzuki:send(Id, stop),
    wait(fun() -> status(Id) =:= done end).

kill(Pid) ->
    Ref = monitor(process, Pid),
    exit(Pid, kill),
    receive
        {'DOWN', Ref, process, Pid, _} -> ok
    after 5000 -> ct:fail(not_killed)
    end.

state(Id) -> field(Id, state).
data(Id) -> field(Id, data).
status(Id) -> field(Id, status).
seq(Id) -> field(Id, seq).
ticks(Id) -> maps:get(ticks, data(Id)).

field(Id, Field) ->
    {ok, Map} = tsuzuki:get(Id),
    maps:get(Field, Map).

owner(Id) ->
    {ok, #{owner_id := Owner}} = tsuzuki_store:load(Id),
    Owner.

wait(Fun) ->
    wait(Fun, 50).

wait(Fun, 0) ->
    case Fun() of
        true -> ok;
        _ -> ct:fail(condition_not_met)
    end;
wait(Fun, N) ->
    case Fun() of
        true ->
            ok;
        _ ->
            timer:sleep(100),
            wait(Fun, N - 1)
    end.

peer(Config) ->
    {ok, Peer, _Node} = peer:start_link(#{
        connection => standard_io,
        args => code_path_args(code:get_path()),
        env => [
            {"TSUZUKI_TEST_KEY", ?KEY},
            {"TSUZUKI_TEST_DIR", ?config(dir, Config)},
            {"TSUZUKI_TEST_DB_PORT", integer_to_list(tsuzuki_ct_node:port())}
        ]
    }),
    ok = peer:call(Peer, tsuzuki_ct_node, start, [], 30000),
    Peer.

code_path_args([]) ->
    [];
code_path_args([Dir | Dirs]) ->
    case filelib:is_dir(Dir) of
        true -> ["-pa", Dir | code_path_args(Dirs)];
        false -> code_path_args(Dirs)
    end.

kill_peer(Peer) ->
    unlink(Peer),
    Ref = monitor(process, Peer),
    ok = peer:cast(Peer, erlang, halt, [0, [{flush, false}]]),
    receive
        {'DOWN', Ref, process, Peer, _} -> ok
    after 10000 -> ct:fail(peer_did_not_die)
    end.
