-module(tsuzuki_codec_tests).

-include_lib("eunit/include/eunit.hrl").

codec_test_() ->
    {setup, fun setup/0, fun cleanup/1, [
        fun round_trip/0,
        fun bound_to_parts/0,
        fun tampered/0,
        fun unauthenticated/0,
        fun too_large/0,
        fun unknown_atom/0
    ]}.

setup() ->
    _ = application:load(tsuzuki),
    ok = application:set_env(tsuzuki, key, {tsuzuki_key_tests, key}),
    ok = application:set_env(tsuzuki, max_bytes, 1024).

cleanup(_) ->
    ok = application:unset_env(tsuzuki, key),
    ok = application:unset_env(tsuzuki, max_bytes).

round_trip() ->
    {ok, {Blob, Mac}} = tsuzuki_codec:seal(~"d", [~"id"], #{a => [1, 2]}),
    ?assertEqual({ok, #{a => [1, 2]}}, tsuzuki_codec:open(~"d", [~"id"], Blob, Mac)).

bound_to_parts() ->
    {ok, {Blob, Mac}} = tsuzuki_codec:seal(~"d", [~"id"], x),
    ?assertEqual({error, tampered}, tsuzuki_codec:open(~"d", [~"other"], Blob, Mac)),
    ?assertEqual({error, tampered}, tsuzuki_codec:open(~"e", [~"id"], Blob, Mac)).

tampered() ->
    {ok, {Blob, Mac}} = tsuzuki_codec:seal(~"d", [], x),
    ?assertEqual({error, tampered}, tsuzuki_codec:open(~"d", [], <<Blob/binary, 0>>, Mac)).

unauthenticated() ->
    ?assertEqual({error, unauthenticated}, tsuzuki_codec:open(~"d", [], ~"x", undefined)).

too_large() ->
    ?assertMatch({error, {too_large, _}}, tsuzuki_codec:seal(~"d", [], binary:copy(~"x", 2000))).

unknown_atom() ->
    Blob = <<131, 119, 20, "tsuzuki_no_such_atom">>,
    {ok, Key} = tsuzuki_key:resolve({tsuzuki_key_tests, key}),
    Mac = tsuzuki_key:mac(Key, ~"d", [Blob]),
    ?assertEqual({error, undecodable}, tsuzuki_codec:open(~"d", [], Blob, Mac)).
