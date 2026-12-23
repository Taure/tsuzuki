-module(tsuzuki_app).
-moduledoc false.

-behaviour(application).

-export([start/2, stop/1]).

start(_Type, _Args) ->
    case tsuzuki_config:check() of
        ok ->
            _ = tsuzuki_config:init_owner(),
            tsuzuki_sup:start_link();
        {error, _} = Err ->
            Err
    end.

stop(_State) ->
    ok.
