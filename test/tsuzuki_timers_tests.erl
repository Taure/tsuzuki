-module(tsuzuki_timers_tests).

-include_lib("eunit/include/eunit.hrl").

-define(CLOCK, {1000, 50}).

set_test() ->
    T = tsuzuki_timers:step(
        cast, false, [{state_timeout, 10, a}, {{timeout, x}, 20, b}], ?CLOCK, #{}
    ),
    ?assertEqual(#{state_timeout => {1010, a}, {timeout, x} => {1020, b}}, T).

event_timeout_forms_test() ->
    ?assertEqual(#{timeout => {1005, 5}}, tsuzuki_timers:step(cast, false, [5], ?CLOCK, #{})),
    ?assertEqual(
        #{timeout => {1007, m}}, tsuzuki_timers:step(cast, false, [{timeout, 7, m}], ?CLOCK, #{})
    ).

abs_test() ->
    T = tsuzuki_timers:step(cast, false, [{state_timeout, 80, a, [{abs, true}]}], ?CLOCK, #{}),
    ?assertEqual(#{state_timeout => {1030, a}}, T).

state_change_cancels_state_timeout_test() ->
    T0 = #{state_timeout => {1, a}, {timeout, x} => {2, b}},
    ?assertEqual(#{{timeout, x} => {2, b}}, tsuzuki_timers:step(cast, true, [], ?CLOCK, T0)),
    ?assertEqual(T0, tsuzuki_timers:step(cast, false, [], ?CLOCK, T0)).

any_event_cancels_event_timeout_test() ->
    T0 = #{timeout => {1, a}},
    ?assertEqual(#{}, tsuzuki_timers:step(cast, false, [], ?CLOCK, T0)),
    ?assertEqual(T0, tsuzuki_timers:step(enter, false, [], ?CLOCK, T0)).

fired_is_cleared_test() ->
    T0 = #{{timeout, x} => {1, a}, {timeout, y} => {2, b}},
    ?assertEqual({{timeout, x}, 1}, tsuzuki_timers:fired({timeout, x}, T0)),
    ?assertEqual(none, tsuzuki_timers:fired(cast, T0)),
    ?assertEqual(
        #{{timeout, y} => {2, b}}, tsuzuki_timers:step({timeout, x}, false, [], ?CLOCK, T0)
    ).

cancel_update_infinity_test() ->
    T0 = #{state_timeout => {5, a}, {timeout, x} => {6, b}},
    ?assertEqual(
        #{{timeout, x} => {6, b}},
        tsuzuki_timers:step(cast, false, [{state_timeout, cancel}], ?CLOCK, T0)
    ),
    ?assertEqual(
        #{state_timeout => {5, z}, {timeout, x} => {6, b}},
        tsuzuki_timers:step(cast, false, [{state_timeout, update, z}], ?CLOCK, T0)
    ),
    ?assertEqual(
        #{state_timeout => {5, a}, {timeout, y} => {1000, n}, {timeout, x} => {6, b}},
        tsuzuki_timers:step(cast, false, [{{timeout, y}, update, n}], ?CLOCK, T0)
    ),
    ?assertEqual(
        #{state_timeout => {5, a}},
        tsuzuki_timers:step(cast, false, [{{timeout, x}, infinity, b}], ?CLOCK, T0)
    ).

other_actions_ignored_test() ->
    ?assertEqual(
        #{},
        tsuzuki_timers:step(cast, false, [postpone, {reply, self(), ok}, hibernate], ?CLOCK, #{})
    ).

rearm_test() ->
    T = #{state_timeout => {1500, a}, {timeout, x} => {900, b}},
    ?assertEqual(
        [{state_timeout, 500, a}, {{timeout, x}, 0, b}],
        lists:sort(tsuzuki_timers:rearm(T, 1000))
    ).
