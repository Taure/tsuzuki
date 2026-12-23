-module(tsuzuki_timers).
-moduledoc false.

-export([fired/2, step/5, rearm/2, deadline/2]).

-export_type([timers/0, kind/0, clock/0]).

-type kind() :: state_timeout | timeout | {timeout, term()}.
-type timers() :: #{kind() => {Deadline :: integer(), Msg :: term()}}.
-type clock() :: {System :: integer(), Monotonic :: integer()}.

-doc "The timer kind an event type is the firing of, if any.".
-spec fired(term(), timers()) -> {kind(), integer()} | none.
fired(state_timeout, Timers) -> found(state_timeout, Timers);
fired(timeout, Timers) -> found(timeout, Timers);
fired({timeout, _} = Kind, Timers) -> found(Kind, Timers);
fired(_, _) -> none.

found(Kind, Timers) ->
    case Timers of
        #{Kind := {Deadline, _}} -> {Kind, Deadline};
        #{} -> none
    end.

-doc """
The timers after an event, as `gen_statem` keeps them: a fired timer is gone,
any event cancels the event timeout, a state change cancels the state
timeout, then the transition's actions apply in order. `Event` is the event
type, or `enter` for a state enter call.
""".
-spec step(term(), boolean(), [term()], clock(), timers()) -> timers().
step(Event, Changed, Actions, Clock, Timers0) ->
    Timers1 =
        case fired(Event, Timers0) of
            {Kind, _} -> maps:remove(Kind, Timers0);
            none -> Timers0
        end,
    Timers2 =
        case Event of
            enter -> Timers1;
            _ -> maps:remove(timeout, Timers1)
        end,
    Timers3 =
        case Changed of
            true -> maps:remove(state_timeout, Timers2);
            false -> Timers2
        end,
    actions(Actions, Clock, Timers3).

actions([], _Clock, Timers) ->
    Timers;
actions([Action | Rest], Clock, Timers) ->
    actions(Rest, Clock, action(Action, Clock, Timers)).

action(Time, Clock, Timers) when is_integer(Time); Time =:= infinity ->
    set(timeout, Time, Time, [], Clock, Timers);
action({Kind, cancel}, _Clock, Timers) ->
    case kind(Kind) of
        true -> maps:remove(Kind, Timers);
        false -> Timers
    end;
action({Kind, update, Msg}, Clock, Timers) ->
    case {kind(Kind), Timers} of
        {true, #{Kind := {Deadline, _}}} -> Timers#{Kind := {Deadline, Msg}};
        {true, #{}} -> Timers#{Kind => {element(1, Clock), Msg}};
        {false, _} -> Timers
    end;
action({Kind, Time, Msg}, Clock, Timers) ->
    set(Kind, Time, Msg, [], Clock, Timers);
action({Kind, Time, Msg, Opts}, Clock, Timers) when is_list(Opts) ->
    set(Kind, Time, Msg, Opts, Clock, Timers);
action(_Other, _Clock, Timers) ->
    Timers.

set(Kind, Time, Msg, Opts, Clock, Timers) ->
    case kind(Kind) of
        false -> Timers;
        true when Time =:= infinity -> maps:remove(Kind, Timers);
        true when is_integer(Time) -> Timers#{Kind => {due(Time, Opts, Clock), Msg}};
        true -> Timers
    end.

due(Time, Opts, {System, Monotonic}) ->
    case proplists:get_value(abs, Opts, false) of
        true -> System + (Time - Monotonic);
        false -> System + Time
    end.

kind(state_timeout) -> true;
kind(timeout) -> true;
kind({timeout, _}) -> true;
kind(_) -> false.

-doc "The time left of a deadline, never below zero.".
-spec deadline(integer(), integer()) -> non_neg_integer().
deadline(Deadline, Now) ->
    max(0, Deadline - Now).

-doc "Actions that start the stored timers again with the time each has left.".
-spec rearm(timers(), integer()) -> [term()].
rearm(Timers, Now) ->
    [
        {Kind, deadline(Deadline, Now), Msg}
     || Kind := {Deadline, Msg} <- maps:iterator(Timers, ordered)
    ].
