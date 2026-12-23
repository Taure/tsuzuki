-module(counter).
-moduledoc false.

-behaviour(tsuzuki).

-export([callback_mode/0, init/1, handle_event/4]).

callback_mode() -> handle_event_function.

init(_) ->
    {ok, open, #{n => 0, ticks => 0}}.

handle_event({call, From}, get, State, Data) ->
    {keep_state_and_data, [{reply, From, {State, Data}}]};
handle_event({call, From}, {add, N}, open, #{n := Count} = Data) ->
    {keep_state, Data#{n := Count + N}, [{reply, From, Count + N}]};
handle_event(cast, {add, N}, open, #{n := Count} = Data) ->
    {keep_state, Data#{n := Count + N}};
handle_event(cast, {add, _}, held, _Data) ->
    {keep_state_and_data, [postpone]};
handle_event(cast, hold, open, Data) ->
    {next_state, held, Data};
handle_event(cast, release, held, Data) ->
    {next_state, open, Data};
handle_event(cast, {tick, N}, _State, Data) ->
    {keep_state, Data, [{next_event, internal, tick} || _ <- lists:seq(1, N)]};
handle_event(internal, tick, _State, #{ticks := T} = Data) ->
    {keep_state, Data#{ticks := T + 1}};
handle_event(cast, {poke_in, Ms}, _State, _Data) ->
    {keep_state_and_data, [{{timeout, poke}, Ms, poked}]};
handle_event({timeout, poke}, poked, _State, Data) ->
    {keep_state, Data#{poked => true}};
handle_event(cast, stop, _State, Data) ->
    {stop, normal, Data}.
