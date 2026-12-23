-module(tsuzuki_instance_sup).
-moduledoc false.

-behaviour(supervisor).

-export([start_link/0, start_child/1]).
-export([init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

-spec start_child(tsuzuki_instance:start()) -> supervisor:startchild_ret().
start_child(Start) ->
    supervisor:start_child(?MODULE, [Start]).

init([]) ->
    Child = #{
        id => tsuzuki_instance,
        start => {tsuzuki_instance, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker
    },
    {ok, {#{strategy => simple_one_for_one, intensity => 10, period => 10}, [Child]}}.
