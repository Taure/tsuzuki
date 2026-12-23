-module(tsuzuki_instance).
-moduledoc false.

-behaviour(gen_statem).

-include_lib("kernel/include/logger.hrl").

-export([start_link/1]).
-export([callback_mode/0, init/1, handle_event/4, terminate/3, format_status/1]).

-export_type([start/0, snapshot/0]).

-type start() :: {new, binary(), module(), term()} | {resume, binary()}.
-type snapshot() :: #{
    module := module(),
    vsn := non_neg_integer(),
    seq := pos_integer(),
    status := tsuzuki:status(),
    state := term(),
    data := term(),
    timers := tsuzuki_timers:timers(),
    next := [{term(), term()}],
    entered := boolean(),
    prev := term(),
    reason => term()
}.
-type source() ::
    init
    | enter
    | next
    | {inbox, pos_integer()}
    | {timer, tsuzuki_timers:kind(), integer()}
    | {volatile, binary()}.
-type outcome() :: next | keep | repeat | {stop, term()} | {stop_and_reply, term(), [term()]}.

-record(d, {
    id :: binary(),
    mod :: module(),
    mode :: state_functions | handle_event_function,
    enter :: boolean(),
    vsn :: non_neg_integer(),
    owner :: binary(),
    seq :: pos_integer(),
    data :: term(),
    timers = #{} :: tsuzuki_timers:timers(),
    next = [] :: [{term(), term()}],
    entered = true :: boolean(),
    prev :: term(),
    delivered = [] :: [pos_integer()],
    status = running :: tsuzuki:status(),
    fenced = false :: boolean()
}).

-define(MODE, {tsuzuki, mode}).
-define(SCOPE, {tsuzuki, scope}).

-spec start_link(start()) -> gen_statem:start_ret().
start_link(Start) ->
    gen_statem:start_link({via, tsuzuki_registry, id(Start)}, ?MODULE, Start, []).

id({new, Id, _, _}) -> Id;
id({resume, Id}) -> Id.

callback_mode() ->
    case erlang:get(?MODE) of
        true -> [handle_event_function, state_enter];
        _ -> handle_event_function
    end.

init({new, Id, Mod, Args}) ->
    process_flag(trap_exit, true),
    maybe
        {ok, {Mode, Enter}} ?= mode(Mod),
        {error, not_found} ?= tsuzuki_store:load(Id),
        D0 = #d{
            id = Id,
            mod = Mod,
            mode = Mode,
            enter = Enter,
            vsn = vsn(Mod),
            owner = tsuzuki_config:owner(),
            seq = 1
        },
        Scope = scope(Id, 1, init),
        {Result, _Ran} = scoped(Scope, Mod, init, [Args]),
        {ok, State, Data, Actions} ?= init_result(Result),
        create(D0, State, Data, Actions)
    else
        {ok, #{}} -> {stop, already_started};
        ignore -> ignore;
        {stop, _} = Stop -> Stop;
        {error, Reason} -> {stop, Reason}
    end;
init({resume, Id}) ->
    process_flag(trap_exit, true),
    Owner = tsuzuki_config:owner(),
    maybe
        {ok, Row} ?= tsuzuki_store:load(Id),
        ok ?= owned(Row, Owner),
        {ok, Snapshot} ?= tsuzuki_store:snapshot(Row),
        {ok, Mod} ?= module(Row, Snapshot),
        {ok, {Mode, Enter}} ?= mode(Mod),
        {ok, Current} ?= upgrade(Mod, Snapshot),
        resumed(Id, Owner, Mod, Mode, Enter, Current)
    else
        {error, Reason} ->
            ?LOG_WARNING(#{event => tsuzuki_resume_refused, id => Id, reason => Reason}),
            {stop, Reason}
    end.

init_result({ok, State, Data}) -> {ok, State, Data, []};
init_result({ok, State, Data, Actions}) -> {ok, State, Data, actions(Actions)};
init_result(ignore) -> ignore;
init_result({stop, _} = Stop) -> Stop;
init_result(Other) -> {error, {bad_return_from_init, Other}}.

create(D0, State, Data, Actions) ->
    #d{id = Id, mod = Mod, enter = Enter} = D0,
    ok = supported(Actions),
    {GenActions, Next} = rewrite(Actions),
    Timers = tsuzuki_timers:step(enter, false, Actions, clock(), #{}),
    D = D0#d{data = Data, timers = Timers, next = Next, entered = not Enter, prev = State},
    Snapshot = snapshot(State, D),
    Entry = #{type => init, event => undefined, state => State},
    Create = #{id => Id, module => Mod, owner => D#d.owner, snapshot => Snapshot, entry => Entry},
    case tsuzuki_store:create(Create) of
        ok ->
            erlang:put(?MODE, Enter),
            telemetry:execute([tsuzuki, instance, started], #{count => 1}, #{
                id => Id, module => Mod
            }),
            {ok, State, D, GenActions};
        {error, Reason} ->
            {stop, Reason}
    end.

resumed(Id, Owner, Mod, Mode, Enter, Snapshot) ->
    #{
        seq := Seq,
        state := State,
        data := Data,
        timers := Timers,
        next := Next,
        entered := Entered,
        prev := Prev
    } = Snapshot,
    D = #d{
        id = Id,
        mod = Mod,
        mode = Mode,
        enter = Enter,
        vsn = vsn(Mod),
        owner = Owner,
        seq = Seq,
        data = Data,
        timers = Timers,
        next = Next,
        entered = Entered,
        prev = Prev
    },
    Rearm = tsuzuki_timers:rearm(Timers, erlang:system_time(millisecond)),
    Inserted = [{next_event, internal, {tsuzuki_next, T, C}} || {T, C} <- Next],
    erlang:put(?MODE, Enter),
    self() ! tsuzuki_poll,
    telemetry:execute([tsuzuki, instance, resumed], #{count => 1}, #{id => Id, seq => Seq}),
    {ok, State, D, Rearm ++ Inserted}.

owned(#{status := ~"running", owner_id := Owner}, Owner) -> ok;
owned(#{status := ~"running"}, _Owner) -> {error, not_owner};
owned(#{}, _Owner) -> {error, stopped}.

module(#{module := Name}, #{module := Mod}) ->
    case atom_to_binary(Mod) =:= Name andalso code:ensure_loaded(Mod) of
        {module, Mod} -> {ok, Mod};
        false -> {error, module_mismatch};
        {error, Reason} -> {error, {module_not_loaded, Mod, Reason}}
    end.

upgrade(Mod, #{vsn := Stored} = Snapshot) ->
    Current = vsn(Mod),
    if
        Stored =:= Current ->
            {ok, Snapshot};
        Stored > Current ->
            {error, {newer_data_vsn, Stored, Current}};
        true ->
            convert(Mod, Stored, Current, Snapshot)
    end.

convert(Mod, Stored, Current, #{state := State, data := Data} = Snapshot) ->
    case erlang:function_exported(Mod, code_change, 4) of
        true ->
            case Mod:code_change(Stored, State, Data, tsuzuki) of
                {ok, NewState, NewData} ->
                    {ok, Snapshot#{vsn := Current, state := NewState, data := NewData}};
                Other ->
                    {error, {code_change_failed, Other}}
            end;
        false ->
            {error, {no_code_change, Stored, Current}}
    end.

mode(Mod) ->
    case code:ensure_loaded(Mod) of
        {module, Mod} -> mode_result(Mod:callback_mode());
        {error, Reason} -> {error, {module_not_loaded, Mod, Reason}}
    end.

mode_result(Mode) when Mode =:= state_functions; Mode =:= handle_event_function ->
    {ok, {Mode, false}};
mode_result(Modes) when is_list(Modes) ->
    Enter = lists:member(state_enter, Modes),
    case [M || M <- Modes, M =:= state_functions orelse M =:= handle_event_function] of
        [Mode] -> {ok, {Mode, Enter}};
        _ -> {error, {bad_callback_mode, Modes}}
    end;
mode_result(Other) ->
    {error, {bad_callback_mode, Other}}.

vsn(Mod) ->
    case erlang:function_exported(Mod, data_vsn, 0) of
        true -> Mod:data_vsn();
        false -> 0
    end.

handle_event(info, tsuzuki_poll, _State, D) ->
    poll(D);
handle_event(info, tsuzuki_lease_lost, _State, D) ->
    fenced(D);
handle_event(enter, _Old, _State, #d{entered = true} = D) ->
    {keep_state, D};
handle_event(enter, _Old, State, #d{prev = Prev} = D) ->
    run(enter, Prev, State, enter, D);
handle_event(internal, {tsuzuki_inbox, RowId, Event}, State, D) ->
    run(cast, Event, State, {inbox, RowId}, D);
handle_event(internal, {tsuzuki_next, Type, Content}, State, D) ->
    run(Type, Content, State, next, D);
handle_event(Type, Content, State, #d{timers = Timers} = D) ->
    Source =
        case tsuzuki_timers:fired(Type, Timers) of
            {Kind, Deadline} -> {timer, Kind, Deadline};
            none -> {volatile, crypto:strong_rand_bytes(16)}
        end,
    run(Type, Content, State, Source, D).

poll(#d{id = Id, delivered = Delivered} = D) ->
    case tsuzuki_store:pending(Id, Delivered) of
        {ok, []} ->
            keep_state_and_data;
        {ok, Events} ->
            Ids = [RowId || {RowId, _} <- Events],
            Inserted = [{next_event, internal, {tsuzuki_inbox, R, E}} || {R, E} <- Events],
            {keep_state, D#d{delivered = Delivered ++ Ids}, Inserted};
        {error, Reason} ->
            error({tsuzuki, inbox_refused, Reason})
    end.

fenced(#d{id = Id, owner = Owner} = D) ->
    ?LOG_NOTICE(#{event => tsuzuki_lease_lost, id => Id, owner => Owner}),
    telemetry:execute([tsuzuki, instance, fenced], #{count => 1}, #{id => Id}),
    {stop, {shutdown, lease_lost}, D#d{fenced = true}}.

-spec run(term(), term(), term(), source(), #d{}) -> gen_statem:event_handler_result(term(), #d{}).
run(Type, Content, State, Source, #d{id = Id, seq = Seq, mod = Mod, data = Data} = D) ->
    Scope = scope(Id, Seq + 1, scope_event(Source)),
    {Result, Ran} = scoped(Scope, Mod, callback(State, D), [Type, Content | args(State, D)]),
    {Outcome, Next, NewData, Actions} = outcome(Result, State, Data),
    ok = supported(Actions),
    Postponed = postponed(Actions),
    case Source =:= next andalso Postponed of
        true -> error({tsuzuki, postpone_inserted_event});
        false -> ok
    end,
    {GenActions, Inserted} = rewrite(Actions),
    Changed = Next =/= State,
    Event =
        case {Type, Postponed} of
            {enter, _} -> enter;
            {_, true} -> postponed;
            {_, false} -> Type
        end,
    Timers = tsuzuki_timers:step(Event, Changed, Actions, clock(), D#d.timers),
    Queue = Inserted ++ remaining(Source, Postponed, D#d.next),
    Entered =
        if
            Type =:= enter -> true;
            Changed; Outcome =:= repeat -> not D#d.enter;
            true -> D#d.entered
        end,
    Prev =
        case Changed orelse Outcome =:= repeat of
            true -> State;
            false -> D#d.prev
        end,
    Inbox =
        case Source of
            {inbox, RowId} when not Postponed -> RowId;
            _ -> undefined
        end,
    D1 = D#d{
        data = NewData,
        timers = Timers,
        next = Queue,
        entered = Entered,
        prev = Prev,
        status = status(Outcome)
    },
    Durable =
        Ran orelse Changed orelse NewData =/= Data orelse Timers =/= D#d.timers orelse
            Queue =/= D#d.next orelse Entered =/= D#d.entered orelse Inbox =/= undefined orelse
            Outcome =/= keep,
    case Durable of
        false ->
            reply(Outcome, Next, D, GenActions);
        true ->
            commit(Type, Content, Outcome, Next, Inbox, D1, GenActions)
    end.

scope(Id, Seq, Event) ->
    #{id => Id, seq => Seq, event => Event, names => []}.

scope_event({volatile, Nonce}) -> {volatile, Nonce};
scope_event(Source) -> Source.

scoped(Scope, Mod, Fun, Args) ->
    erlang:put(?SCOPE, Scope),
    try
        Result = erlang:apply(Mod, Fun, Args),
        {Result, ran()}
    after
        erlang:erase(?SCOPE)
    end.

ran() ->
    case erlang:get(?SCOPE) of
        #{names := [_ | _]} -> true;
        _ -> false
    end.

callback(State, #d{mode = state_functions}) when is_atom(State) -> State;
callback(State, #d{mode = state_functions}) -> error({tsuzuki, bad_state_name, State});
callback(_State, #d{mode = handle_event_function}) -> handle_event.

args(_State, #d{mode = state_functions, data = Data}) -> [Data];
args(State, #d{mode = handle_event_function, data = Data}) -> [State, Data].

remaining(next, false, [_ | Rest]) -> Rest;
remaining(_Source, _Postponed, Queue) -> Queue.

status(next) -> running;
status(keep) -> running;
status(repeat) -> running;
status({stop, normal}) -> done;
status({stop, _}) -> failed;
status({stop_and_reply, normal, _}) -> done;
status({stop_and_reply, _, _}) -> failed.

-spec outcome(term(), term(), term()) -> {outcome(), term(), term(), [term()]}.
outcome({next_state, Next, Data}, _State, _Data0) ->
    {next, Next, Data, []};
outcome({next_state, Next, Data, A}, _State, _Data0) ->
    {next, Next, Data, actions(A)};
outcome({keep_state, Data}, State, _Data0) ->
    {keep, State, Data, []};
outcome({keep_state, Data, A}, State, _Data0) ->
    {keep, State, Data, actions(A)};
outcome(keep_state_and_data, State, Data0) ->
    {keep, State, Data0, []};
outcome({keep_state_and_data, A}, State, Data0) ->
    {keep, State, Data0, actions(A)};
outcome({repeat_state, Data}, State, _Data0) ->
    {repeat, State, Data, []};
outcome({repeat_state, Data, A}, State, _Data0) ->
    {repeat, State, Data, actions(A)};
outcome(repeat_state_and_data, State, Data0) ->
    {repeat, State, Data0, []};
outcome({repeat_state_and_data, A}, State, Data0) ->
    {repeat, State, Data0, actions(A)};
outcome({stop, Reason}, State, Data0) ->
    {{stop, Reason}, State, Data0, []};
outcome({stop, Reason, Data}, State, _Data0) ->
    {{stop, Reason}, State, Data, []};
outcome({stop_and_reply, Reason, Replies}, State, Data0) ->
    {{stop_and_reply, Reason, actions(Replies)}, State, Data0, []};
outcome({stop_and_reply, Reason, Replies, Data}, State, _Data0) ->
    {{stop_and_reply, Reason, actions(Replies)}, State, Data, []};
outcome(Other, _State, _Data0) ->
    error({tsuzuki, bad_return_from_state_function, Other}).

actions(A) when is_list(A) -> A;
actions(A) -> [A].

postponed(Actions) ->
    lists:member(postpone, Actions) orelse lists:member({postpone, true}, Actions).

supported([]) ->
    ok;
supported([{change_callback_module, _} = A | _]) ->
    error({tsuzuki, unsupported_action, A});
supported([{push_callback_module, _} = A | _]) ->
    error({tsuzuki, unsupported_action, A});
supported([pop_callback_module = A | _]) ->
    error({tsuzuki, unsupported_action, A});
supported([_ | Rest]) ->
    supported(Rest).

rewrite(Actions) ->
    rewrite(Actions, [], []).

rewrite([], Acc, Inserted) ->
    {lists:reverse(Acc), lists:reverse(Inserted)};
rewrite([{next_event, Type, Content} | Rest], Acc, Inserted) ->
    rewrite(Rest, [{next_event, internal, {tsuzuki_next, Type, Content}} | Acc], [
        {Type, Content} | Inserted
    ]);
rewrite([A | Rest], Acc, Inserted) ->
    rewrite(Rest, [A | Acc], Inserted).

commit(Type, Content, Outcome, Next, Inbox, D, GenActions) ->
    #d{id = Id, owner = Owner, seq = Seq, delivered = Delivered} = D,
    Snapshot = snapshot(Next, D),
    Commit = #{
        id => Id,
        owner => Owner,
        seq => Seq,
        snapshot => with_reason(Outcome, Snapshot),
        kind => kind(Type, Outcome),
        entry => entry(Type, Content, Next, Outcome),
        inbox => Inbox
    },
    case tsuzuki_store:commit(Commit) of
        ok ->
            telemetry:execute([tsuzuki, transition, committed], #{count => 1}, #{
                id => Id, seq => Seq + 1
            }),
            reply(Outcome, Next, D#d{seq = Seq + 1, delivered = Delivered -- [Inbox]}, GenActions);
        {error, lease_lost} ->
            fenced(D);
        {error, Reason} ->
            error({tsuzuki, commit_failed, Reason})
    end.

reply(next, Next, D, Actions) ->
    {next_state, Next, D, Actions};
reply(keep, _Next, D, Actions) ->
    {keep_state, D, Actions};
reply(repeat, _Next, D, Actions) ->
    {repeat_state, D, Actions};
reply({stop, Reason}, _Next, D, _Actions) ->
    {stop, Reason, D};
reply({stop_and_reply, Reason, Replies}, _Next, D, _Actions) ->
    {stop_and_reply, Reason, Replies, D}.

snapshot(State, D) ->
    #d{
        mod = Mod,
        vsn = Vsn,
        seq = Seq,
        status = Status,
        data = Data,
        timers = Timers,
        next = Next,
        entered = Entered,
        prev = Prev
    } = D,
    #{
        module => Mod,
        vsn => Vsn,
        seq => Seq,
        status => Status,
        state => State,
        data => Data,
        timers => Timers,
        next => Next,
        entered => Entered,
        prev => Prev
    }.

with_reason({stop, Reason}, Snapshot) -> Snapshot#{reason => Reason};
with_reason({stop_and_reply, Reason, _}, Snapshot) -> Snapshot#{reason => Reason};
with_reason(_, Snapshot) -> Snapshot.

kind(_Type, {stop, _}) -> ~"stop";
kind(_Type, {stop_and_reply, _, _}) -> ~"stop";
kind({call, _}, _) -> ~"call";
kind({timeout, _}, _) -> ~"timeout";
kind(Type, _) when is_atom(Type) -> atom_to_binary(Type);
kind(_Type, _) -> ~"event".

entry(Type, Content, Next, Outcome) ->
    Base = #{type => entry_type(Type), event => Content, state => Next},
    case Outcome of
        {stop, Reason} -> Base#{reason => Reason};
        {stop_and_reply, Reason, _} -> Base#{reason => Reason};
        _ -> Base
    end.

entry_type({call, _}) -> call;
entry_type(Type) -> Type.

clock() ->
    {erlang:system_time(millisecond), erlang:monotonic_time(millisecond)}.

terminate(Reason, State, #d{mod = Mod, data = Data} = D) ->
    _ =
        case erlang:function_exported(Mod, terminate, 3) of
            true -> Mod:terminate(Reason, State, Data);
            false -> ok
        end,
    release(Reason, D);
terminate(_Reason, _State, _Data) ->
    ok.

release(Reason, #d{status = running, fenced = false, id = Id, owner = Owner, seq = Seq}) when
    Reason =:= shutdown; element(1, Reason) =:= shutdown
->
    tsuzuki_store:release(Id, Owner, Seq);
release(_Reason, _D) ->
    ok.

format_status(#{data := #d{mod = Mod, data = Data} = D} = Status) ->
    User = Status#{data := Data},
    Formatted =
        case erlang:function_exported(Mod, format_status, 1) of
            true -> Mod:format_status(User);
            false -> User
        end,
    Formatted#{data := D#d{data = maps:get(data, Formatted, Data)}};
format_status(Status) ->
    Status.
