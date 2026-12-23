-module(tsuzuki_inbox_schema).
-moduledoc false.

-behaviour(kura_schema).

-include_lib("kura/include/kura.hrl").

-export([table/0, fields/0, indexes/0]).

table() -> ~"tsuzuki_inbox".

fields() ->
    [
        #kura_field{name = id, type = id, primary_key = true, nullable = false},
        #kura_field{name = instance_id, type = string, nullable = false},
        #kura_field{name = event, type = binary, nullable = false},
        #kura_field{name = mac, type = binary, nullable = false},
        #kura_field{name = consumed_seq, type = bigint},
        #kura_field{name = inserted_at, type = utc_datetime_usec}
    ].

indexes() ->
    [{[instance_id, consumed_seq], #{}}].
