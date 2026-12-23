-module(tsz_effects).
-moduledoc false.

-export([ask/2, charge/3, maybe_crash/1, calls/1, keys/1]).

ask(Key, _Order) ->
    note(ask, Key),
    ok.

charge(Key, _Order, Amount) ->
    note(charge, Key),
    {ok, #{key => Key, amount => Amount}}.

maybe_crash(#{crash_after_charge := true}) ->
    Marker = path(crashed),
    case filelib:is_file(Marker) of
        true ->
            ok;
        false ->
            ok = file:write_file(Marker, ~""),
            error(crash_after_charge)
    end;
maybe_crash(#{}) ->
    ok.

calls(Name) ->
    length(keys(Name)).

keys(Name) ->
    case file:read_file(path(Name)) of
        {ok, Bin} -> binary:split(Bin, ~"\n", [global, trim_all]);
        {error, enoent} -> []
    end.

note(Name, Key) ->
    ok = file:write_file(path(Name), [Key, $\n], [append]).

path(Name) ->
    filename:join(os:getenv("TSUZUKI_TEST_DIR"), atom_to_list(Name)).
