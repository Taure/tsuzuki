-module(tsuzuki_key_tests).

-include_lib("eunit/include/eunit.hrl").

-export([key/0, short/0, boom/0]).

key() -> binary:copy(~"k", 32).
short() -> ~"short".
boom() -> error(boom).

resolve_test() ->
    ?assertEqual({ok, key()}, tsuzuki_key:resolve({?MODULE, key})),
    ?assertEqual({error, {bad_key, too_short}}, tsuzuki_key:resolve({?MODULE, short})),
    ?assertEqual({error, {bad_key, {unavailable, error}}}, tsuzuki_key:resolve({?MODULE, boom})),
    ?assertEqual({error, {bad_key, literal}}, tsuzuki_key:resolve(key())),
    ?assertEqual({error, {bad_key, bad_ref}}, tsuzuki_key:resolve(42)).

env_test() ->
    true = os:putenv("TSUZUKI_KEY_TEST", binary_to_list(key())),
    ?assertEqual({ok, key()}, tsuzuki_key:resolve({env, "TSUZUKI_KEY_TEST"})),
    ?assertEqual({ok, key()}, tsuzuki_key:resolve({env, ~"TSUZUKI_KEY_TEST"})),
    true = os:unsetenv("TSUZUKI_KEY_TEST"),
    ?assertEqual({error, {bad_key, unset}}, tsuzuki_key:resolve({env, "TSUZUKI_KEY_TEST"})).

mac_test() ->
    A = tsuzuki_key:mac(key(), ~"d", [~"ab", ~"c"]),
    ?assertEqual(32, byte_size(A)),
    ?assertNotEqual(A, tsuzuki_key:mac(key(), ~"d", [~"a", ~"bc"])),
    ?assertNotEqual(A, tsuzuki_key:mac(key(), ~"e", [~"ab", ~"c"])),
    ?assert(tsuzuki_key:equal(A, A)),
    ?assertNot(tsuzuki_key:equal(A, ~"short")).
