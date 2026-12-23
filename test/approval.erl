-module(approval).
-moduledoc false.

-behaviour(tsuzuki).

-export([callback_mode/0, init/1, requested/3, approved/3]).

callback_mode() -> [state_functions, state_enter].

init(#{order := Order, amount := Amount} = Args) ->
    Timeout = maps:get(timeout, Args, 2 * 24 * 60 * 60 * 1000),
    Crash = maps:get(crash_after_charge, Args, false),
    {ok, requested, #{
        order => Order, amount => Amount, timeout => Timeout, crash_after_charge => Crash
    }}.

requested(enter, _Old, #{order := Order, timeout := Timeout}) ->
    ok = tsuzuki:effect(ask, tsz_effects, ask, [Order]),
    {keep_state_and_data, [{state_timeout, Timeout, expire}]};
requested(cast, {approve, By}, Data) ->
    {next_state, approved, Data#{approved_by => By}};
requested(cast, reject, Data) ->
    {stop, normal, Data#{outcome => rejected}};
requested(state_timeout, expire, Data) ->
    {stop, normal, Data#{outcome => expired}}.

approved(enter, _Old, #{order := Order, amount := Amount} = Data) ->
    {ok, Receipt} = tsuzuki:effect(charge, tsz_effects, charge, [Order, Amount]),
    ok = tsz_effects:maybe_crash(Data),
    {stop, normal, Data#{outcome => charged, receipt => Receipt}}.
