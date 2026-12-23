-module(tsuzuki_effect_schema).
-moduledoc false.

-behaviour(kura_schema).

-include_lib("kura/include/kura.hrl").

-export([table/0, fields/0, indexes/0]).

table() -> ~"tsuzuki_effects".

fields() ->
    [
        #kura_field{name = key, type = string, primary_key = true, nullable = false},
        #kura_field{name = instance_id, type = string, nullable = false},
        #kura_field{name = seq, type = bigint, nullable = false},
        #kura_field{name = name, type = string, nullable = false},
        #kura_field{name = result, type = binary, nullable = false},
        #kura_field{name = mac, type = binary, nullable = false},
        #kura_field{name = inserted_at, type = utc_datetime_usec}
    ].

indexes() ->
    [{[instance_id], #{}}].
