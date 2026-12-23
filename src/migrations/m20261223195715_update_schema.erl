-module(m20261223195715_update_schema).
-moduledoc false.
-behaviour(kura_migration).
-include_lib("kura/include/kura.hrl").
-export([up/0, down/0]).

-spec up() -> [kura_migration:operation()].
up() ->
    [
        {create_table, ~"tsuzuki_effects", [
            #kura_column{name = key, type = string, primary_key = true, nullable = false},
            #kura_column{name = instance_id, type = string, nullable = false},
            #kura_column{name = seq, type = bigint, nullable = false},
            #kura_column{name = name, type = string, nullable = false},
            #kura_column{name = result, type = binary, nullable = false},
            #kura_column{name = mac, type = binary, nullable = false},
            #kura_column{name = inserted_at, type = utc_datetime_usec}
        ]},
        {create_table, ~"tsuzuki_inbox", [
            #kura_column{name = id, type = id, primary_key = true, nullable = false},
            #kura_column{name = instance_id, type = string, nullable = false},
            #kura_column{name = event, type = binary, nullable = false},
            #kura_column{name = mac, type = binary, nullable = false},
            #kura_column{name = consumed_seq, type = bigint},
            #kura_column{name = inserted_at, type = utc_datetime_usec}
        ]},
        {create_table, ~"tsuzuki_instances", [
            #kura_column{name = id, type = string, primary_key = true, nullable = false},
            #kura_column{name = module, type = string, nullable = false},
            #kura_column{name = status, type = string, nullable = false},
            #kura_column{name = seq, type = bigint, nullable = false},
            #kura_column{name = snapshot, type = binary, nullable = false},
            #kura_column{name = mac, type = binary, nullable = false},
            #kura_column{name = owner_id, type = string},
            #kura_column{name = lease_expires_at, type = bigint},
            #kura_column{name = inserted_at, type = utc_datetime_usec},
            #kura_column{name = updated_at, type = utc_datetime_usec}
        ]},
        {create_table, ~"tsuzuki_journal",
            [
                #kura_column{name = instance_id, type = string, nullable = false},
                #kura_column{name = seq, type = bigint, nullable = false},
                #kura_column{name = kind, type = string, nullable = false},
                #kura_column{name = entry, type = binary, nullable = false},
                #kura_column{name = mac, type = binary, nullable = false},
                #kura_column{name = inserted_at, type = utc_datetime_usec}
            ],
            [{primary_key, [instance_id, seq]}]},
        {create_index, ~"tsuzuki_effects", [instance_id], #{}},
        {create_index, ~"tsuzuki_inbox", [instance_id, consumed_seq], #{}},
        {create_index, ~"tsuzuki_instances", [status, lease_expires_at], #{}}
    ].

-spec down() -> [kura_migration:operation()].
down() ->
    [
        {drop_table, ~"tsuzuki_journal"},
        {drop_table, ~"tsuzuki_instances"},
        {drop_table, ~"tsuzuki_inbox"},
        {drop_table, ~"tsuzuki_effects"}
    ].
