-module(tsuzuki).
-moduledoc """
A durable `gen_statem`.

A callback module declares `-behaviour(tsuzuki)` and is written as a
`gen_statem` callback module: `callback_mode/0`, `init/1`, and `StateName/3`
or `handle_event/4`, with `gen_statem`'s return tuples and actions. Each
instance runs as a `gen_statem` process. tsuzuki commits every transition to
PostgreSQL before its actions run, and resumes an instance after a restart
from its last commit.

## Durable and not durable

- State, data and state enter calls are durable.
- `state_timeout`, generic `{timeout, Name}` and event `timeout` timers are
  stored as deadlines and armed again on resume with the time left.
- `{next_event, Type, Content}` is durable: events not yet handled are
  inserted again on resume. Postponing an inserted event is not supported
  and crashes the instance with `{tsuzuki, postpone_inserted_event}`.
- Events sent with `send/2` are durable once it returns, postponed ones too.
- Calls (`call/2,3`) and `info` messages are not durable inputs. A transition
  they cause is committed before its reply is sent; after a restart the
  caller is gone and so is the reply.
- `stop` is final: the instance is `done` after `normal`, `failed` after any
  other reason, and is never resumed. A crash is not a stop: the instance is
  resumed once its lease lapses.
- `change_callback_module`, `push_callback_module` and `pop_callback_module`
  are not supported.

## Effects

Side effects go through `effect/4`, which records the result so a transition
retried after a crash does not run the effect again. The function gets an
idempotency key as its first argument; a crash after the effect and before
its result is recorded runs it again with the same key.

## Versions

A module may export `data_vsn/0`. A snapshot written under a lower version is
passed through `code_change(OldVsn, State, Data, tsuzuki)` on resume; one
written under a higher version is refused, so an old node in a rolling
deployment leaves it to a new one.
""".

-include_lib("kernel/include/logger.hrl").

-export([start/3, send/2, call/2, call/3, whereis/1, get/1, journal/1, effect/4]).
-export([resume/1]).

-export_type([id/0, status/0]).

-doc "An instance id: a binary of 1 to 255 bytes.".
-type id() :: binary().
-doc "`running` until the instance stops; `done` after a `normal` stop, `failed` after any other.".
-type status() :: running | done | failed.

-doc "As `gen_statem`: `state_functions` or `handle_event_function`, optionally with `state_enter`.".
-callback callback_mode() -> gen_statem:callback_mode_result().
-doc "As `gen_statem`. Called once, when the instance is started; its result is committed before its actions run.".
-callback init(Args :: term()) -> gen_statem:init_result(term(), term()).
-doc "As `gen_statem`, for `handle_event_function` modules. `state_functions` modules export `StateName/3` instead.".
-callback handle_event(gen_statem:event_type(), Content :: term(), State :: term(), Data :: term()) ->
    gen_statem:event_handler_result(term(), term()).
-doc "The version of the state and data this module writes. Defaults to 0.".
-callback data_vsn() -> non_neg_integer().
-doc "Convert a snapshot written under the lower version `OldVsn` on resume. Without it such a snapshot is refused.".
-callback code_change(OldVsn :: non_neg_integer(), State :: term(), Data :: term(), tsuzuki) ->
    {ok, NewState :: term(), NewData :: term()}.
-doc "As `gen_statem`. Called when the instance process terminates; its return value is ignored.".
-callback terminate(Reason :: term(), State :: term(), Data :: term()) -> term().
-doc "As `gen_statem`, given and returning the callback module's own data.".
-callback format_status(gen_statem:format_status()) -> gen_statem:format_status().

-optional_callbacks([handle_event/4, data_vsn/0, code_change/4, terminate/3, format_status/1]).

-define(MAX_ID, 255).

-doc """
Start a new instance under `Id` on this node and commit its `init/1`.

Fails with `{error, already_started}` when an instance with this id exists,
running or finished.
""".
-spec start(id(), module(), term()) -> {ok, pid()} | ignore | {error, term()}.
start(Id, Module, Args) when is_atom(Module) ->
    case valid(Id) of
        true -> started(tsuzuki_instance_sup:start_child({new, Id, Module, Args}));
        false -> {error, bad_id}
    end.

started({ok, undefined}) -> ignore;
started({ok, Pid}) when is_pid(Pid) -> {ok, Pid};
started({ok, Pid, _}) when is_pid(Pid) -> {ok, Pid};
started({error, {already_started, _}}) -> {error, already_started};
started({error, _} = Err) -> Err.

-doc """
Send `Event` to instance `Id`; it arrives as a `cast` event. Once this
returns `ok` the event is stored and will be handled, whichever node runs the
instance, and also after restarts.
""".
-spec send(id(), term()) -> ok | {error, not_found | stopped | bad_id | term()}.
send(Id, Event) ->
    case valid(Id) andalso tsuzuki_store:enqueue(Id, Event) of
        false ->
            {error, bad_id};
        ok ->
            wake(Id),
            ok;
        {error, _} = Err ->
            Err
    end.

wake(Id) ->
    case tsuzuki_registry:lookup(Id) of
        undefined -> claim(Id);
        Pid -> Pid ! tsuzuki_poll
    end,
    ok.

claim(Id) ->
    case tsuzuki_store:claim(Id, tsuzuki_config:owner()) of
        true -> resume(Id);
        false -> ok
    end.

-doc "As `call/3` with the default `gen_statem` timeout.".
-spec call(id(), term()) -> term().
call(Id, Request) ->
    call(Id, Request, 5000).

-doc """
`gen_statem:call/3` to the instance, which must run on this node or be
claimable by it. Not durable. Returns `{error, not_found}`, `{error,
stopped}` or `{error, {owned_elsewhere, Owner}}` when it cannot be called
here.
""".
-spec call(id(), term(), timeout()) -> term().
call(Id, Request, Timeout) ->
    case local(Id) of
        {ok, Pid} -> gen_statem:call(Pid, Request, Timeout);
        {error, _} = Err -> Err
    end.

local(Id) ->
    case tsuzuki_registry:lookup(Id) of
        undefined -> local_claim(Id);
        Pid -> {ok, Pid}
    end.

local_claim(Id) ->
    case valid(Id) andalso tsuzuki_store:claim(Id, tsuzuki_config:owner()) of
        false ->
            unavailable(Id);
        true ->
            case tsuzuki_instance_sup:start_child({resume, Id}) of
                {ok, Pid} when is_pid(Pid) -> {ok, Pid};
                {error, {already_started, Pid}} -> {ok, Pid};
                {error, _} = Err -> Err;
                Other -> {error, Other}
            end
    end.

unavailable(Id) ->
    case valid(Id) andalso tsuzuki_store:load(Id) of
        false -> {error, bad_id};
        {ok, #{status := ~"running", owner_id := Owner}} -> {error, {owned_elsewhere, Owner}};
        {ok, _} -> {error, stopped};
        {error, _} = Err -> Err
    end.

-doc "The pid of instance `Id` if it runs on this node.".
-spec whereis(id()) -> pid() | undefined.
whereis(Id) ->
    tsuzuki_registry:lookup(Id).

-doc "The last committed state, data, status and sequence number of `Id`.".
-spec get(id()) ->
    {ok, #{state := term(), data := term(), status := status(), seq := pos_integer()}}
    | {error, term()}.
get(Id) ->
    case valid(Id) andalso tsuzuki_store:load(Id) of
        false -> {error, bad_id};
        {ok, Row} -> view(tsuzuki_store:snapshot(Row));
        {error, _} = Err -> Err
    end.

view({ok, #{state := State, data := Data, status := Status, seq := Seq}}) ->
    {ok, #{state => State, data => Data, status => Status, seq => Seq}};
view({error, _} = Err) ->
    Err.

-doc "The journal of `Id`, oldest first: one entry per committed transition.".
-spec journal(id()) -> {ok, [map()]} | {error, term()}.
journal(Id) ->
    tsuzuki_store:journal(Id).

-doc """
Run `Module:Function(Key, Args...)` once for the current event, and return
its result. Call it from a callback of an instance.

`Key` is an idempotency key: the same for the same instance, transition,
event and `Name`, so a transition retried after a crash gets the result
recorded the first time and the function is not called. If the crash came
after the function ran but before its result was recorded, it is called again
with the same key, so pass the key on to the system the effect reaches.

An exception is not recorded: it crashes the instance, and the transition is
retried after its lease lapses. Return errors as values to have them
recorded. `Name` must be unique within one callback call.
""".
-spec effect(atom() | binary(), module(), atom(), [term()]) -> term().
effect(Name, Module, Function, Args) when is_atom(Module), is_atom(Function), is_list(Args) ->
    case erlang:get({tsuzuki, scope}) of
        #{id := Id, seq := Seq, event := Event, names := Names} = Scope ->
            Text = name(Name),
            case lists:member(Text, Names) of
                true -> error({tsuzuki, duplicate_effect, Name});
                false -> put({tsuzuki, scope}, Scope#{names := [Text | Names]})
            end,
            Key = key(Id, Seq, Event, Text),
            run_effect(Key, Id, Seq, Text, Module, Function, Args);
        _ ->
            error({tsuzuki, not_in_instance})
    end.

run_effect(Key, Id, Seq, Name, Module, Function, Args) ->
    Meta = #{id => Id, seq => Seq, name => Name},
    case tsuzuki_store:effect(Key) of
        {ok, Result} ->
            telemetry:execute([tsuzuki, effect, replayed], #{count => 1}, Meta),
            Result;
        not_found ->
            Result = erlang:apply(Module, Function, [Key | Args]),
            telemetry:execute([tsuzuki, effect, executed], #{count => 1}, Meta),
            case tsuzuki_store:record_effect(Key, Id, Seq, Name, Result) of
                {ok, Recorded} -> Recorded;
                {error, Reason} -> error({tsuzuki, effect_not_recorded, Name, Reason})
            end;
        {error, Reason} ->
            error({tsuzuki, effect_refused, Name, Reason})
    end.

name(Name) when is_atom(Name) -> atom_to_binary(Name);
name(Name) when is_binary(Name), byte_size(Name) =< ?MAX_ID -> Name;
name(Name) -> error({tsuzuki, bad_effect_name, Name}).

key(Id, Seq, Event, Name) ->
    Parts = [Id, integer_to_binary(Seq), term_to_binary(Event, [deterministic]), Name],
    Digest = crypto:hash(sha256, [[<<(byte_size(P)):64>>, P] || P <- Parts]),
    binary:encode_hex(Digest, lowercase).

-doc false.
-spec resume(id()) -> ok.
resume(Id) ->
    case tsuzuki_instance_sup:start_child({resume, Id}) of
        {ok, _} ->
            ok;
        {error, {already_started, _}} ->
            ok;
        {error, Reason} ->
            ?LOG_WARNING(#{event => tsuzuki_resume_failed, id => Id, reason => Reason}),
            ok
    end.

valid(Id) ->
    is_binary(Id) andalso byte_size(Id) > 0 andalso byte_size(Id) =< ?MAX_ID.
