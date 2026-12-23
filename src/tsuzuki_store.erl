-module(tsuzuki_store).
-moduledoc false.

-export([
    create/1,
    load/1,
    snapshot/1,
    commit/1,
    claim/2,
    claimable/1,
    renew/2,
    release/3,
    enqueue/2,
    pending/2,
    pending_for/1,
    effect/1,
    record_effect/5,
    journal/1
]).

-export_type([row/0, commit/0]).

-type row() :: #{atom() => term()}.
-type commit() :: #{
    id := binary(),
    owner := binary(),
    seq := pos_integer(),
    snapshot := tsuzuki_instance:snapshot(),
    kind := binary(),
    entry := map(),
    inbox := pos_integer() | undefined
}.

-define(SNAPSHOT, ~"tsuzuki/snapshot/v1").
-define(JOURNAL, ~"tsuzuki/journal/v1").
-define(INBOX, ~"tsuzuki/inbox/v1").
-define(EFFECT, ~"tsuzuki/effect/v1").
-define(PAGE, 100).

-spec create(#{
    id := binary(),
    module := module(),
    owner := binary(),
    snapshot := tsuzuki_instance:snapshot(),
    entry := map()
}) -> ok | {error, term()}.
create(#{id := Id, module := Mod, owner := Owner, snapshot := Snapshot, entry := Entry}) ->
    Repo = tsuzuki_config:repo(),
    case
        {
            tsuzuki_codec:seal(?SNAPSHOT, [Id], Snapshot),
            tsuzuki_codec:seal(?JOURNAL, [Id, ~"1"], Entry)
        }
    of
        {{ok, {Blob, Mac}}, {ok, Sealed}} -> insert(Repo, Id, Mod, Owner, Blob, Mac, Sealed);
        {{error, _} = Err, _} -> Err;
        {_, {error, _} = Err} -> Err
    end.

insert(Repo, Id, Mod, Owner, Blob, Mac, Sealed) ->
    transact(Repo, fun() ->
        SQL =
            ~"""
                INSERT INTO tsuzuki_instances
                  (id, module, status, seq, snapshot, mac, owner_id, lease_expires_at,
                   inserted_at, updated_at)
                VALUES ($1, $2, 'running', 1, $3, $4, $5, $6, now(), now())
                ON CONFLICT (id) DO NOTHING
                RETURNING id
                """,
        Params = [Id, atom_to_binary(Mod), Blob, Mac, Owner, expires()],
        case kura_repo_worker:query(Repo, SQL, Params, #{keys => binary}) of
            {ok, [_]} -> journal_row(Repo, Id, 1, ~"init", Sealed);
            {ok, []} -> abort(already_started);
            {error, Reason} -> abort(Reason)
        end
    end).

-spec load(binary()) -> {ok, row()} | {error, not_found | term()}.
load(Id) ->
    kura_repo_worker:get(tsuzuki_config:repo(), tsuzuki_instance_schema, Id).

-doc "Verify and decode a row's snapshot, and check it agrees with the row.".
-spec snapshot(row()) -> {ok, tsuzuki_instance:snapshot()} | {error, term()}.
snapshot(#{id := Id, snapshot := Blob, mac := Mac, seq := Seq, status := Status}) when
    is_binary(Id)
->
    case tsuzuki_codec:open(?SNAPSHOT, [Id], Blob, Mac) of
        {ok, Term} -> agrees(shape(Term), Seq, Status);
        {error, Reason} -> {error, {snapshot, Reason}}
    end;
snapshot(_Row) ->
    {error, bad_row}.

agrees({ok, #{seq := Seq, status := Stored} = Snapshot}, Seq, Status) ->
    case atom_to_binary(Stored) =:= Status of
        true -> {ok, Snapshot};
        false -> {error, snapshot_mismatch}
    end;
agrees({ok, _}, _Seq, _Status) ->
    {error, snapshot_mismatch};
agrees({error, _} = Err, _Seq, _Status) ->
    Err.

shape(
    #{
        module := Mod,
        vsn := Vsn,
        seq := Seq,
        status := Status,
        state := State,
        data := Data,
        timers := Timers,
        next := Next,
        entered := Entered,
        prev := Prev
    } = Term
) when
    is_atom(Mod),
    is_integer(Vsn),
    Vsn >= 0,
    is_integer(Seq),
    Seq > 0,
    is_map(Timers),
    is_list(Next),
    is_boolean(Entered),
    (Status =:= running orelse Status =:= done orelse Status =:= failed)
->
    Snapshot = #{
        module => Mod,
        vsn => Vsn,
        seq => Seq,
        status => Status,
        state => State,
        data => Data,
        timers => maps:from_list(lists:append([timer(K, V) || K := V <- Timers])),
        next => [{Type, Content} || {Type, Content} <- Next],
        entered => Entered,
        prev => Prev
    },
    case Term of
        #{reason := Reason} -> {ok, Snapshot#{reason => Reason}};
        #{} -> {ok, Snapshot}
    end;
shape(_Term) ->
    {error, snapshot_shape}.

timer(state_timeout, {Deadline, Msg}) when is_integer(Deadline) ->
    [{state_timeout, {Deadline, Msg}}];
timer(timeout, {Deadline, Msg}) when is_integer(Deadline) -> [{timeout, {Deadline, Msg}}];
timer({timeout, Name}, {Deadline, Msg}) when is_integer(Deadline) ->
    [{{timeout, Name}, {Deadline, Msg}}];
timer(_Kind, _Value) ->
    [].

-doc """
Commit one transition: the snapshot under a compare-and-set on owner and
sequence, the journal row, and the inbox row it consumed.
""".
-spec commit(commit()) -> ok | {error, lease_lost | term()}.
commit(#{id := Id, seq := Seq, snapshot := Snapshot} = C) ->
    Repo = tsuzuki_config:repo(),
    Next = Seq + 1,
    #{status := Status} = Snapshot,
    case
        {
            tsuzuki_codec:seal(?SNAPSHOT, [Id], Snapshot#{seq := Next}),
            tsuzuki_codec:seal(?JOURNAL, [Id, integer_to_binary(Next)], maps:get(entry, C))
        }
    of
        {{ok, {Blob, Mac}}, {ok, Sealed}} -> write(Repo, C, Status, Blob, Mac, Sealed);
        {{error, _} = Err, _} -> Err;
        {_, {error, _} = Err} -> Err
    end.

write(Repo, #{id := Id, owner := Owner, seq := Seq} = C, Status, Blob, Mac, Sealed) ->
    Next = Seq + 1,
    transact(Repo, fun() ->
        Q = where(tsuzuki_instance_schema, [
            {id, '=', Id}, {owner_id, '=', Owner}, {seq, '=', Seq}
        ]),
        {Holder, Lease} =
            case Status of
                running -> {Owner, expires()};
                _ -> {undefined, undefined}
            end,
        Updates = #{
            seq => Next,
            status => atom_to_binary(Status),
            snapshot => Blob,
            mac => Mac,
            owner_id => Holder,
            lease_expires_at => Lease,
            updated_at => os:system_time(microsecond)
        },
        ok = updated(kura_repo_worker:update_all(Repo, Q, Updates)),
        ok = journal_row(Repo, Id, Next, maps:get(kind, C), Sealed),
        consume(Repo, maps:get(inbox, C), Next)
    end).

updated({ok, 1}) -> ok;
updated({ok, 0}) -> abort(lease_lost);
updated({error, Reason}) -> abort(Reason).

consume(_Repo, undefined, _Seq) ->
    ok;
consume(Repo, InboxId, Seq) ->
    Q = where(tsuzuki_inbox_schema, [{id, '=', InboxId}, {consumed_seq, is_nil}]),
    case kura_repo_worker:update_all(Repo, Q, #{consumed_seq => Seq}) of
        {ok, 1} -> ok;
        {ok, 0} -> abort(inbox_consumed);
        {error, Reason} -> abort(Reason)
    end.

journal_row(Repo, Id, Seq, Kind, {Blob, Mac}) ->
    Params = #{instance_id => Id, seq => Seq, kind => Kind, entry => Blob, mac => Mac},
    CS = kura_changeset:cast(tsuzuki_journal_schema, #{}, Params, maps:keys(Params)),
    case kura_repo_worker:insert(Repo, CS) of
        {ok, _} -> ok;
        {error, Reason} -> abort(Reason)
    end.

-doc "Take an instance that has no owner or whose lease has expired.".
-spec claim(binary(), binary()) -> boolean().
claim(Id, Owner) ->
    Q = claimable_query(where(tsuzuki_instance_schema, [{id, '=', Id}])),
    Updates = #{owner_id => Owner, lease_expires_at => expires()},
    kura_repo_worker:update_all(tsuzuki_config:repo(), Q, Updates) =:= {ok, 1}.

-spec claimable(pos_integer()) -> [binary()].
claimable(Limit) ->
    Q0 = claimable_query(kura_query:from(tsuzuki_instance_schema)),
    Q1 = kura_query:order_by(kura_query:select(Q0, [id]), [{updated_at, asc}]),
    case kura_repo_worker:all(tsuzuki_config:repo(), kura_query:limit(Q1, Limit)) of
        {ok, Rows} -> [Id || #{id := Id} <- Rows];
        {error, _} -> []
    end.

claimable_query(Q) ->
    Q1 = kura_query:where(Q, {status, '=', ~"running"}),
    kura_query:where(
        Q1,
        {'or', [{owner_id, is_nil}, {lease_expires_at, '<', erlang:system_time(millisecond)}]}
    ).

-doc "Extend the leases `Owner` holds on `Ids`, and return the ids it still holds.".
-spec renew(binary(), [binary()]) -> {ok, [binary()]} | {error, term()}.
renew(_Owner, []) ->
    {ok, []};
renew(Owner, Ids) ->
    Repo = tsuzuki_config:repo(),
    Q = where(tsuzuki_instance_schema, [{owner_id, '=', Owner}, {id, in, Ids}]),
    case kura_repo_worker:update_all(Repo, Q, #{lease_expires_at => expires()}) of
        {ok, N} when N =:= length(Ids) ->
            {ok, Ids};
        {ok, _} ->
            case kura_repo_worker:all(Repo, kura_query:select(Q, [id])) of
                {ok, Rows} -> {ok, [Id || #{id := Id} <- Rows]};
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

-doc "Give up ownership so another node can claim at once.".
-spec release(binary(), binary(), pos_integer()) -> ok.
release(Id, Owner, Seq) ->
    Q = where(tsuzuki_instance_schema, [{id, '=', Id}, {owner_id, '=', Owner}, {seq, '=', Seq}]),
    _ = kura_repo_worker:update_all(
        tsuzuki_config:repo(), Q, #{owner_id => undefined, lease_expires_at => undefined}
    ),
    ok.

-spec enqueue(binary(), term()) -> ok | {error, not_found | stopped | term()}.
enqueue(Id, Event) ->
    case tsuzuki_codec:seal(?INBOX, [Id], Event) of
        {ok, {Blob, Mac}} -> inbox(tsuzuki_config:repo(), Id, Blob, Mac);
        {error, _} = Err -> Err
    end.

inbox(Repo, Id, Blob, Mac) ->
    transact(Repo, fun() ->
        Q0 = where(tsuzuki_instance_schema, [{id, '=', Id}]),
        Q = kura_query:lock(kura_query:select(Q0, [status]), ~"FOR SHARE"),
        ok = running(kura_repo_worker:all(Repo, Q)),
        Params = #{instance_id => Id, event => Blob, mac => Mac},
        CS = kura_changeset:cast(tsuzuki_inbox_schema, #{}, Params, maps:keys(Params)),
        case kura_repo_worker:insert(Repo, CS) of
            {ok, _} -> ok;
            {error, Reason} -> abort(Reason)
        end
    end).

running({ok, [#{status := ~"running"}]}) -> ok;
running({ok, [_]}) -> abort(stopped);
running({ok, []}) -> abort(not_found);
running({error, Reason}) -> abort(Reason).

-doc "Unconsumed inbox events of `Id`, oldest first, leaving out `Skip`.".
-spec pending(binary(), [pos_integer()]) -> {ok, [{pos_integer(), term()}]} | {error, term()}.
pending(Id, Skip) ->
    Q0 = where(tsuzuki_inbox_schema, [{instance_id, '=', Id}, {consumed_seq, is_nil}]),
    Q1 = kura_query:order_by(kura_query:select(Q0, [id, event, mac]), [{id, asc}]),
    case kura_repo_worker:all(tsuzuki_config:repo(), kura_query:limit(Q1, ?PAGE)) of
        {ok, Rows} ->
            open_events(Id, [R || #{id := RowId} = R <- Rows, not lists:member(RowId, Skip)], []);
        {error, _} = Err ->
            Err
    end.

open_events(_Id, [], Acc) ->
    {ok, lists:reverse(Acc)};
open_events(Id, [#{id := RowId, event := Blob, mac := Mac} | Rest], Acc) ->
    case tsuzuki_codec:open(?INBOX, [Id], Blob, Mac) of
        {ok, Event} -> open_events(Id, Rest, [{RowId, Event} | Acc]);
        {error, Reason} -> {error, {inbox, RowId, Reason}}
    end.

-doc "The ids among `Ids` that have unconsumed inbox events.".
-spec pending_for([binary()]) -> [binary()].
pending_for([]) ->
    [];
pending_for(Ids) ->
    Q = where(tsuzuki_inbox_schema, [{instance_id, in, Ids}, {consumed_seq, is_nil}]),
    case kura_repo_worker:all(tsuzuki_config:repo(), kura_query:select(Q, [instance_id])) of
        {ok, Rows} -> lists:usort([Id || #{instance_id := Id} <- Rows]);
        {error, _} -> []
    end.

-spec effect(binary()) -> {ok, term()} | not_found | {error, term()}.
effect(Key) ->
    case kura_repo_worker:get(tsuzuki_config:repo(), tsuzuki_effect_schema, Key) of
        {ok, #{result := Blob, mac := Mac}} ->
            case tsuzuki_codec:open(?EFFECT, [Key], Blob, Mac) of
                {ok, _} = Ok -> Ok;
                {error, Reason} -> {error, {effect, Reason}}
            end;
        {error, not_found} ->
            not_found;
        {error, _} = Err ->
            Err
    end.

-doc """
Record an effect's result. When another process recorded the key first, its
result is returned instead.
""".
-spec record_effect(binary(), binary(), pos_integer(), binary(), term()) ->
    {ok, term()} | {error, term()}.
record_effect(Key, Id, Seq, Name, Result) ->
    case tsuzuki_codec:seal(?EFFECT, [Key], Result) of
        {ok, {Blob, Mac}} -> recorded(Key, Id, Seq, Name, Result, Blob, Mac);
        {error, _} = Err -> Err
    end.

recorded(Key, Id, Seq, Name, Result, Blob, Mac) ->
    Repo = tsuzuki_config:repo(),
    SQL =
        ~"""
            INSERT INTO tsuzuki_effects (key, instance_id, seq, name, result, mac, inserted_at)
            VALUES ($1, $2, $3, $4, $5, $6, now())
            ON CONFLICT (key) DO NOTHING
            RETURNING key
            """,
    Params = [Key, Id, Seq, Name, Blob, Mac],
    case kura_repo_worker:query(Repo, SQL, Params, #{keys => binary}) of
        {ok, [_]} -> {ok, Result};
        {ok, []} -> stored(effect(Key));
        {error, _} = Err -> Err
    end.

stored({ok, _} = Ok) -> Ok;
stored(not_found) -> {error, effect_vanished};
stored({error, _} = Err) -> Err.

-spec journal(binary()) -> {ok, [map()]} | {error, term()}.
journal(Id) ->
    Q0 = where(tsuzuki_journal_schema, [{instance_id, '=', Id}]),
    Q = kura_query:order_by(Q0, [{seq, asc}]),
    case kura_repo_worker:all(tsuzuki_config:repo(), Q) of
        {ok, Rows} -> entries(Id, Rows, []);
        {error, _} = Err -> Err
    end.

entries(_Id, [], Acc) ->
    {ok, lists:reverse(Acc)};
entries(Id, [#{seq := Seq, kind := Kind, entry := Blob, mac := Mac} | Rest], Acc) ->
    case tsuzuki_codec:open(?JOURNAL, [Id, integer_to_binary(Seq)], Blob, Mac) of
        {ok, Entry} when is_map(Entry) ->
            entries(Id, Rest, [Entry#{seq => Seq, kind => Kind} | Acc]);
        {ok, _} ->
            {error, {journal, Seq, undecodable}};
        {error, Reason} ->
            {error, {journal, Seq, Reason}}
    end.

where(Schema, Clauses) ->
    where_all(kura_query:from(Schema), Clauses).

where_all(Q, []) -> Q;
where_all(Q, [Clause | Rest]) -> where_all(kura_query:where(Q, Clause), Rest).

expires() ->
    erlang:system_time(millisecond) + tsuzuki_config:ttl().

-spec abort(term()) -> no_return().
abort(Reason) ->
    throw({tsuzuki_abort, Reason}).

transact(Repo, Fun) ->
    try kura_repo_worker:transaction(Repo, Fun) of
        ok -> ok;
        Other -> {error, {transaction, Other}}
    catch
        throw:{tsuzuki_abort, Reason} -> {error, Reason}
    end.
