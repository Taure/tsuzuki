-module(tsuzuki_config).
-moduledoc false.

-export([check/0, repo/0, key/0, ttl/0, sweep_ms/0, claim_batch/0, max_bytes/0]).
-export([owner/0, init_owner/0]).

-define(TTL, 30000).
-define(SWEEP, 2000).
-define(BATCH, 100).
-define(MAX_BYTES, 8388608).

-spec check() -> ok | {error, term()}.
check() ->
    case {application:get_env(tsuzuki, repo), key()} of
        {{ok, Repo}, {ok, _}} when is_atom(Repo) -> ok;
        {{ok, _}, {ok, _}} -> {error, {bad_config, repo}};
        {undefined, _} -> {error, {bad_config, missing_repo}};
        {_, {error, Reason}} -> {error, {bad_config, Reason}}
    end.

-spec repo() -> module().
repo() ->
    case application:get_env(tsuzuki, repo) of
        {ok, Repo} when is_atom(Repo) -> Repo;
        _ -> error({tsuzuki, missing_repo})
    end.

-spec key() -> {ok, binary()} | {error, term()}.
key() ->
    case application:get_env(tsuzuki, key) of
        {ok, Ref} -> tsuzuki_key:resolve(Ref);
        undefined -> {error, missing_key}
    end.

-spec ttl() -> pos_integer().
ttl() -> pos(lease_ttl_ms, ?TTL).

-spec sweep_ms() -> pos_integer().
sweep_ms() -> pos(sweep_ms, ?SWEEP).

-spec claim_batch() -> pos_integer().
claim_batch() -> pos(claim_batch, ?BATCH).

-spec max_bytes() -> pos_integer().
max_bytes() -> pos(max_bytes, ?MAX_BYTES).

pos(Name, Default) ->
    case application:get_env(tsuzuki, Name) of
        {ok, V} when is_integer(V), V > 0 -> V;
        _ -> Default
    end.

-spec owner() -> binary().
owner() ->
    persistent_term:get({tsuzuki, owner}).

-spec init_owner() -> binary().
init_owner() ->
    Token = binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
    Owner = <<(atom_to_binary(node()))/binary, "/", Token/binary>>,
    ok = persistent_term:put({tsuzuki, owner}, Owner),
    Owner.
