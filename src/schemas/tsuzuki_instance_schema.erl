-module(tsuzuki_instance_schema).
-moduledoc false.

-behaviour(kura_schema).

-include_lib("kura/include/kura.hrl").

-export([table/0, fields/0, indexes/0]).

table() -> ~"tsuzuki_instances".

fields() ->
    [
        #kura_field{name = id, type = string, primary_key = true, nullable = false},
        #kura_field{name = module, type = string, nullable = false},
        #kura_field{name = status, type = string, nullable = false},
        #kura_field{name = seq, type = bigint, nullable = false},
        #kura_field{name = snapshot, type = binary, nullable = false},
        #kura_field{name = mac, type = binary, nullable = false},
        #kura_field{name = owner_id, type = string},
        #kura_field{name = lease_expires_at, type = bigint},
        #kura_field{name = inserted_at, type = utc_datetime_usec},
        #kura_field{name = updated_at, type = utc_datetime_usec}
    ].

indexes() ->
    [{[status, lease_expires_at], #{}}].
