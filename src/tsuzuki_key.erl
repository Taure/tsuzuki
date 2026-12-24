-module(tsuzuki_key).
-moduledoc """
The key every stored term is authenticated with, given by reference.

`{env, Name}` reads an OS environment variable; `{Module, Function}` calls a
zero-arity function, so a host can read a KMS or a file. The reference is
resolved on each use, so the key never sits in a snapshot, a state or a crash
report. A literal binary is refused for that reason, and a key must be at
least 32 bytes.
""".

-export([resolve/1, mac/3, equal/2]).

-export_type([ref/0]).

-doc "A key reference: `{env, Name}` or `{Module, Function}`.".
-type ref() :: {env, string() | binary()} | {module(), atom()}.

-define(MIN_BYTES, 32).

-doc """
Resolve a key reference. Errors are `{bad_key, Reason}`, `Reason` one of
`unset`, `too_short`, `not_binary`, `literal`, `bad_ref` or
`{unavailable, Class}` when the function raised.

```erlang
1> tsuzuki_key:resolve(<<"a literal key">>).
{error,{bad_key,literal}}
2> tsuzuki_key:resolve({tsuzuki_key, no_such_function}).
{error,{bad_key,{unavailable,error}}}
```
""".
-spec resolve(term()) -> {ok, binary()} | {error, {bad_key, term()}}.
resolve({env, Var}) when is_binary(Var); is_list(Var) ->
    from_env(Var);
resolve({Mod, Fun}) when is_atom(Mod), is_atom(Fun) ->
    try Mod:Fun() of
        Key -> check(Key)
    catch
        Class:_ -> {error, {bad_key, {unavailable, Class}}}
    end;
resolve(Key) when is_binary(Key) ->
    {error, {bad_key, literal}};
resolve(_) ->
    {error, {bad_key, bad_ref}}.

from_env(Var) ->
    case unicode:characters_to_list(Var) of
        Name when is_list(Name) ->
            case os:getenv(Name) of
                false -> {error, {bad_key, unset}};
                Value -> check(unicode:characters_to_binary(Value))
            end;
        _ ->
            {error, {bad_key, bad_ref}}
    end.

check(Key) when is_binary(Key), byte_size(Key) >= ?MIN_BYTES -> {ok, Key};
check(Key) when is_binary(Key) -> {error, {bad_key, too_short}};
check(_) -> {error, {bad_key, not_binary}}.

-doc """
HMAC-SHA256 under `Key` over `Domain` and each of `Parts`, each length-prefixed.

```erlang
1> Key = binary:copy(<<"k">>, 32).
<<"kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk">>
2> byte_size(tsuzuki_key:mac(Key, <<"domain">>, [<<"a">>, <<"b">>])).
32
3> tsuzuki_key:mac(Key, <<"d">>, [<<"ab">>]) =:= tsuzuki_key:mac(Key, <<"d">>, [<<"a">>, <<"b">>]).
false
```
""".
-spec mac(binary(), binary(), [binary()]) -> binary().
mac(Key, Domain, Parts) ->
    crypto:mac(hmac, sha256, Key, [prefixed(P) || P <- [Domain | Parts]]).

prefixed(B) -> [<<(byte_size(B)):64>>, B].

-doc """
Constant-time comparison, false on a length mismatch.

```erlang
1> tsuzuki_key:equal(<<"abc">>, <<"abc">>).
true
2> tsuzuki_key:equal(<<"abc">>, <<"abcd">>).
false
```
""".
-spec equal(binary(), binary()) -> boolean().
equal(A, B) when is_binary(A), is_binary(B) ->
    byte_size(A) =:= byte_size(B) andalso crypto:hash_equals(A, B).
