-module(tsuzuki_node).
-moduledoc """
The per-node agent (ADR 0005, ADR 0007). Every sweep interval it renews the
leases of the instances running on this node and tells those it has lost to
stop, claims instances that have no owner or whose lease expired and resumes
them here, and wakes local instances with unconsumed inbox events.

Nodes never talk to each other; all coordination is through the database.
""".

-behaviour(gen_server).

-include_lib("kernel/include/logger.hrl").

-export([start_link/0, sweep/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-doc false.
-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-doc "Run one sweep now and wait for it.".
-spec sweep() -> ok.
sweep() ->
    gen_server:call(?MODULE, sweep, 30000).

-doc false.
init([]) ->
    self() ! sweep,
    {ok, #{}}.

-doc false.
handle_call(sweep, _From, State) ->
    ok = run(),
    {reply, ok, State};
handle_call(_Msg, _From, State) ->
    {reply, {error, unknown_call}, State}.

-doc false.
handle_cast(_Msg, State) ->
    {noreply, State}.

-doc false.
handle_info(sweep, State) ->
    ok = run(),
    _ = erlang:send_after(tsuzuki_config:sweep_ms(), self(), sweep),
    {noreply, State};
handle_info(_Msg, State) ->
    {noreply, State}.

run() ->
    Owner = tsuzuki_config:owner(),
    guarded(renew, fun() -> renew(Owner) end),
    guarded(claim, fun() -> claim(Owner) end),
    guarded(wake, fun wake/0).

guarded(Step, Fun) ->
    try
        Fun()
    catch
        Class:Reason ->
            ?LOG_WARNING(#{event => tsuzuki_sweep_failed, step => Step, reason => {Class, Reason}}),
            ok
    end.

renew(Owner) ->
    Local = tsuzuki_registry:ids(),
    case tsuzuki_store:renew(Owner, Local) of
        {ok, Held} ->
            _ = [lost(Id) || Id <- Local -- Held],
            ok;
        {error, Reason} ->
            ?LOG_WARNING(#{event => tsuzuki_renew_failed, reason => Reason}),
            ok
    end.

lost(Id) ->
    case tsuzuki_registry:lookup(Id) of
        undefined -> ok;
        Pid -> Pid ! tsuzuki_lease_lost
    end,
    ok.

claim(Owner) ->
    Ids = tsuzuki_store:claimable(tsuzuki_config:claim_batch()),
    _ = [claim(Owner, Id) || Id <- Ids],
    ok.

claim(Owner, Id) ->
    case tsuzuki_store:claim(Id, Owner) of
        true -> tsuzuki:resume(Id);
        false -> ok
    end.

wake() ->
    _ = [poll(Id) || Id <- tsuzuki_store:pending_for(tsuzuki_registry:ids())],
    ok.

poll(Id) ->
    case tsuzuki_registry:lookup(Id) of
        undefined -> ok;
        Pid -> Pid ! tsuzuki_poll
    end,
    ok.
