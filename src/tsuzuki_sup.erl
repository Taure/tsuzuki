-module(tsuzuki_sup).
-moduledoc false.

-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    Children = [
        #{id => tsuzuki_registry, start => {tsuzuki_registry, start_link, []}},
        #{
            id => tsuzuki_instance_sup,
            start => {tsuzuki_instance_sup, start_link, []},
            type => supervisor,
            shutdown => infinity
        },
        #{id => tsuzuki_node, start => {tsuzuki_node, start_link, []}}
    ],
    {ok, {#{strategy => rest_for_one, intensity => 5, period => 10}, Children}}.
