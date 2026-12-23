-module(tsuzuki_codec).
-moduledoc false.

-export([seal/3, open/4]).

-type sealed() :: {Blob :: binary(), Mac :: binary()}.

-export_type([sealed/0]).

-spec seal(binary(), [binary()], term()) -> {ok, sealed()} | {error, term()}.
seal(Domain, Parts, Term) ->
    Blob = term_to_binary(Term),
    Max = tsuzuki_config:max_bytes(),
    case tsuzuki_config:key() of
        _ when byte_size(Blob) > Max -> {error, {too_large, byte_size(Blob)}};
        {ok, Key} -> {ok, {Blob, tsuzuki_key:mac(Key, Domain, Parts ++ [Blob])}};
        {error, _} = Err -> Err
    end.

-spec open(binary(), [binary()], term(), term()) -> {ok, term()} | {error, term()}.
open(Domain, Parts, Blob, Mac) when is_binary(Blob), is_binary(Mac) ->
    case tsuzuki_config:key() of
        {ok, Key} -> verify(Key, Domain, Parts, Blob, Mac);
        {error, _} = Err -> Err
    end;
open(_Domain, _Parts, _Blob, _Mac) ->
    {error, unauthenticated}.

verify(Key, Domain, Parts, Blob, Mac) ->
    Expected = tsuzuki_key:mac(Key, Domain, Parts ++ [Blob]),
    case byte_size(Blob) =< tsuzuki_config:max_bytes() andalso tsuzuki_key:equal(Expected, Mac) of
        true -> decode(Blob);
        false -> {error, tampered}
    end.

decode(Blob) ->
    try binary_to_term(Blob, [safe]) of
        Term -> {ok, Term}
    catch
        error:badarg -> {error, undecodable}
    end.
