-module(tsuzuki_journal_schema).
-moduledoc false.

-behaviour(kura_schema).

-include_lib("kura/include/kura.hrl").

-export([table/0, fields/0]).

table() -> ~"tsuzuki_journal".

fields() ->
    [
        #kura_field{name = instance_id, type = string, primary_key = true, nullable = false},
        #kura_field{name = seq, type = bigint, primary_key = true, nullable = false},
        #kura_field{name = kind, type = string, nullable = false},
        #kura_field{name = entry, type = binary, nullable = false},
        #kura_field{name = mac, type = binary, nullable = false},
        #kura_field{name = inserted_at, type = utc_datetime_usec}
    ].
