-module(tsuzuki_registry).
-moduledoc false.

-behaviour(gen_server).

-export([start_link/0, ids/0, lookup/1]).
-export([register_name/2, unregister_name/1, whereis_name/1, send/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-define(TAB, tsuzuki_registry).

-spec start_link() -> gen_server:start_ret().
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec ids() -> [binary()].
ids() ->
    [Id || {Id, _Pid} <- ets:tab2list(?TAB)].

-spec lookup(binary()) -> pid() | undefined.
lookup(Id) ->
    case ets:lookup(?TAB, Id) of
        [{Id, Pid}] when is_pid(Pid) -> Pid;
        _ -> undefined
    end.

-spec register_name(binary(), pid()) -> yes | no.
register_name(Id, Pid) ->
    gen_server:call(?MODULE, {register, Id, Pid}).

-spec unregister_name(binary()) -> ok.
unregister_name(Id) ->
    gen_server:call(?MODULE, {unregister, Id}).

-spec whereis_name(binary()) -> pid() | undefined.
whereis_name(Id) ->
    lookup(Id).

-spec send(binary(), term()) -> pid().
send(Id, Msg) ->
    case lookup(Id) of
        undefined ->
            exit({badarg, {Id, Msg}});
        Pid ->
            Pid ! Msg,
            Pid
    end.

init([]) ->
    ?TAB = ets:new(?TAB, [named_table, protected, set, {read_concurrency, true}]),
    {ok, #{}}.

handle_call({register, Id, Pid}, _From, Monitors) ->
    case ets:insert_new(?TAB, {Id, Pid}) of
        true -> {reply, yes, Monitors#{monitor(process, Pid) => Id}};
        false -> {reply, no, Monitors}
    end;
handle_call({unregister, Id}, _From, Monitors) ->
    true = ets:delete(?TAB, Id),
    {reply, ok, Monitors};
handle_call(_Msg, _From, Monitors) ->
    {reply, {error, unknown_call}, Monitors}.

handle_cast(_Msg, Monitors) ->
    {noreply, Monitors}.

handle_info({'DOWN', Ref, process, Pid, _}, Monitors) ->
    case maps:take(Ref, Monitors) of
        {Id, Rest} ->
            _ = ets:match_delete(?TAB, {Id, Pid}),
            {noreply, Rest};
        error ->
            {noreply, Monitors}
    end;
handle_info(_Msg, Monitors) ->
    {noreply, Monitors}.
