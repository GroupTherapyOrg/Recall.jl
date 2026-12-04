# Sync.jl — Ported Convex Sync Protocol (ModifyQuerySet / Transition / Mutation)
#
# Deduplicated reactive subscription broker:
# - Groups identical (query_name, canonical_args, auth_partition) across clients
#   so N viewers watching the same query execute ONCE per invalidation batch.
# - Uses pre_image ∪ post_image interval overlap (`change_overlaps_read_set`) so
#   predicate transitions (`done: false -> true`), transfers, and deletes never leave stale UI.

mutable struct QuerySubscription
    sub_id::String
    client_id::String
    query_name::Symbol
    args::Vector{Any}
    kwargs::Dict{Symbol, Any}
    auth::Union{Nothing, AuthContext}
    read_set::ReadSet
    last_hash::String
    last_ver::Int64
end

mutable struct SyncBroker{B <: AbstractRecallBackend}
    backend::B
    schema::Schema
    registry::FunctionRegistry
    lock::ReentrantLock
    subs::Dict{String, Dict{String, QuerySubscription}} # client_id -> (sub_id -> sub)
    senders::Dict{String, Function}                     # client_id -> (json_str::String -> Nothing)
    send_locks::Dict{String, ReentrantLock}             # per-client serialization lock
end

function SyncBroker(
    backend::B,
    schema::Schema;
    registry::FunctionRegistry = default_registry(),
) where {B <: AbstractRecallBackend}
    return SyncBroker{B}(
        backend,
        schema,
        registry,
        ReentrantLock(),
        Dict{String, Dict{String, QuerySubscription}}(),
        Dict{String, Function}(),
        Dict{String, ReentrantLock}(),
    )
end

function register_client!(broker::SyncBroker, client_id::AbstractString, send_fn::Function)::Nothing
    lock(broker.lock) do
        cid = String(client_id)
        broker.subs[cid] = Dict{String, QuerySubscription}()
        broker.senders[cid] = send_fn
        broker.send_locks[cid] = ReentrantLock()
    end
    return nothing
end

function unregister_client!(broker::SyncBroker, client_id::AbstractString)::Nothing
    lock(broker.lock) do
        cid = String(client_id)
        delete!(broker.subs, cid)
        delete!(broker.senders, cid)
        delete!(broker.send_locks, cid)
    end
    return nothing
end

function _serialize_query_result(val)
    if val === nothing
        return nothing
    elseif val isa AbstractVector
        return [_serialize_query_result(x) for x in val]
    elseif val isa PageResult
        return Dict{String, Any}(
            "items" => _serialize_query_result(val.items),
            "next_cursor" => val.next_cursor,
            "has_more" => val.has_more,
        )
    elseif _is_recall_table(typeof(val))
        return row_to_wire(val)
    elseif val isa Id
        return val.val
    elseif val isa EpochMs
        return val.ms
    elseif val isa Enum
        return Int32(val)
    elseif val isa JSONValue
        return val.value
    elseif val isa Vector{UInt8}
        return Base64.base64encode(val)
    elseif val isa AbstractDict
        return Dict{String, Any}(String(k) => _serialize_query_result(v) for (k, v) in val)
    elseif val isa NamedTuple
        return Dict{String, Any}(String(k) => _serialize_query_result(v) for (k, v) in pairs(val))
    else
        return val
    end
end

function _dedup_key(sub::QuerySubscription, fdef::FunctionDef)::String
    # Always partition by authenticated uid (even on :public queries) so a public
    # query that optionally personalizes output from ctx.auth never leaks across users.
    auth_part = sub.auth === nothing ? "__anon__" : sub.auth.uid
    return bytes2hex(SHA.sha256(_canonical_json(Dict{String, Any}(
        "q" => String(sub.query_name),
        "a" => _serialize_query_result(sub.args),
        "k" => Dict{String, Any}(String(k) => _serialize_query_result(v) for (k, v) in sub.kwargs),
        "p" => auth_part,
    ))))
end

const _RESERVED_CTRL_KWARGS = Set{Symbol}([:auth, :max_rows_read, :max_writes, :max_retries, :registry])

function _lookup_function_by_name(reg::FunctionRegistry, kind::Symbol, raw_name::AbstractString)::FunctionDef
    dict = kind === :query ? reg.queries : (kind === :mutation ? reg.mutations : reg.actions)
    for (k, fdef) in dict
        String(k) == raw_name && return fdef
    end
    throw(RecallError(:unknown_function, "Unknown Recall @$kind `$raw_name`"; status = 404))
end

function _extract_whitelisted_kwargs(fdef::FunctionDef, raw_kwargs)::Dict{Symbol, Any}
    raw_kwargs isa AbstractDict || throw(RecallError(:invalid_kwargs, "kwargs must be a JSON object"; status = 400))
    isempty(raw_kwargs) && return Dict{Symbol, Any}()
    allowed = Dict{String, Tuple{Symbol, Type}}()
    for i in eachindex(fdef.kwarg_names)
        ksym = fdef.kwarg_names[i]
        ksym in _RESERVED_CTRL_KWARGS && continue
        allowed[String(ksym)] = (ksym, fdef.kwarg_types[i])
    end
    out = Dict{Symbol, Any}()
    for (k, v) in raw_kwargs
        kstr = String(k)
        entry = Base.get(allowed, kstr, nothing)
        entry === nothing && throw(RecallError(:unknown_kwarg, "Unknown keyword argument `$kstr` for `$(fdef.name)`"; status = 400))
        ksym, T = entry
        out[ksym] = T === Any ? v : lift_value(T, v)
    end
    return out
end

"""
    handle_sync_message!(broker, client_id, msg; auth) -> Union{Nothing, Dict{String, Any}}

Process a single Convex-grammar WebSocket client frame:
- `ModifyQuerySet`: add/remove active subscriptions and emit initial `Transition`
- `Mutation`: execute OCC mutation, emit `MutationResponse`, and push coalesced `Transition`s
"""
function handle_sync_message!(
    broker::SyncBroker,
    client_id::AbstractString,
    msg::AbstractDict;
    auth::Union{Nothing, AuthContext} = nothing,
    dev_mode::Bool = false,
    max_subs_per_client::Int = 64,
)::Dict{String, Any}
    mtype = String(Base.get(msg, "type", ""))
    cid = String(client_id)

    if mtype == "ModifyQuerySet"
        mods = Base.get(msg, "modifications", Any[])
        if !(mods isa AbstractVector) || length(mods) > 32
            return Dict{String, Any}("type" => "Error", "errorCode" => "too_many_modifications", "errorMessage" => "ModifyQuerySet modifications must be an array of at most 32 items")
        end
        updates = Dict{String, Any}[]
        end_ver = backend_version(broker.backend)
        for m in mods
            m isa AbstractDict || continue
            op = String(Base.get(m, "type", ""))
            sid = String(Base.get(m, "queryId", ""))
            if op == "Remove"
                lock(broker.lock) do
                    haskey(broker.subs, cid) && delete!(broker.subs[cid], sid)
                end
                push!(updates, Dict{String, Any}("type" => "QueryRemoved", "queryId" => sid))
            elseif op == "Add"
                raw_qname = String(Base.get(m, "udfPath", ""))
                raw_args = Base.get(m, "args", Any[])
                raw_kwargs = Base.get(m, "kwargs", Dict{String, Any}())
                try
                    fdef = _lookup_function_by_name(broker.registry, :query, raw_qname)
                    coerced_args = _coerce_call_args(fdef.arg_types, raw_args)
                    coerced_kw = _extract_whitelisted_kwargs(fdef, raw_kwargs)
                    cur_count = lock(broker.lock) do
                        csubs = Base.get(broker.subs, cid, nothing)
                        csubs === nothing ? 0 : (haskey(csubs, sid) ? length(csubs) - 1 : length(csubs))
                    end
                    cur_count >= max_subs_per_client && throw(RecallError(:too_many_subscriptions, "Exceeded max subscriptions ($max_subs_per_client)"; status = 429))
                    qr = run_query(broker.backend, broker.schema, fdef, coerced_args...; auth = auth, coerced_kw...)
                    wire_val = _serialize_query_result(qr.result)
                    val_hash = bytes2hex(SHA.sha256(_canonical_json(wire_val)))
                    end_ver = max(end_ver, qr.snapshot_ver)
                    sub = QuerySubscription(sid, cid, fdef.name, coerced_args, coerced_kw, auth, qr.read_set, val_hash, qr.snapshot_ver)
                    lock(broker.lock) do
                        csubs = get!(broker.subs, cid) do
                            Dict{String, QuerySubscription}()
                        end
                        csubs[sid] = sub
                    end
                    push!(updates, Dict{String, Any}("type" => "QueryUpdated", "queryId" => sid, "value" => wire_val))
                catch e
                    err_code = e isa RecallError ? String(e.code) : "internal_error"
                    err_msg = e isa RecallError ? e.message : (dev_mode ? sprint(showerror, e) : "Internal server error")
                    push!(updates, Dict{String, Any}("type" => "QueryFailed", "queryId" => sid, "errorCode" => err_code, "errorMessage" => err_msg))
                end
            end
        end
        return Dict{String, Any}(
            "type" => "Transition",
            "endVersion" => end_ver,
            "modifications" => updates,
        )

    elseif mtype == "Mutation"
        req_id = Base.get(msg, "requestId", 0)
        raw_mname = String(Base.get(msg, "udfPath", ""))
        raw_args = Base.get(msg, "args", Any[])
        raw_kwargs = Base.get(msg, "kwargs", Dict{String, Any}())
        try
            fdef = _lookup_function_by_name(broker.registry, :mutation, raw_mname)
            coerced_args = _coerce_call_args(fdef.arg_types, raw_args)
            coerced_kw = _extract_whitelisted_kwargs(fdef, raw_kwargs)
            mr = run_mutation(broker.backend, broker.schema, fdef, coerced_args...; auth = auth, coerced_kw...)
            try
                broadcast_changes!(broker, mr.changes, mr.commit_ver)
            catch
            end
            return Dict{String, Any}(
                "type" => "MutationResponse",
                "requestId" => req_id,
                "success" => true,
                "ts" => mr.commit_ver,
                "result" => _serialize_query_result(mr.result),
            )
        catch e
            err_code = e isa RecallError ? String(e.code) : "internal_error"
            err_msg = e isa RecallError ? e.message : (dev_mode ? sprint(showerror, e) : "Internal server error")
            return Dict{String, Any}(
                "type" => "MutationResponse",
                "requestId" => req_id,
                "success" => false,
                "errorCode" => err_code,
                "errorMessage" => err_msg,
            )
        end
    else
        return Dict{String, Any}("type" => "Error", "errorCode" => "unknown_message_type", "errorMessage" => "Unsupported type: $mtype")
    end
end

"""
    broadcast_changes!(broker, changes, commit_ver)

Re-evaluate ONLY subscriptions whose `read_set` overlaps `changes` (pre∪post),
deduplicating identical queries across sockets so N viewers execute ONCE!
"""
function broadcast_changes!(broker::SyncBroker, changes::Vector{ChangeRecord}, commit_ver::Int64)::Int
    isempty(changes) && return 0
    # Snapshot affected subscriptions
    affected = QuerySubscription[]
    lock(broker.lock) do
        for (_, csubs) in broker.subs
            for (_, sub) in csubs
                if any(ch -> change_overlaps_read_set(ch, broker.schema, sub.read_set), changes)
                    push!(affected, sub)
                end
            end
        end
    end
    isempty(affected) && return 0

    # Deduplicate by (query, args, auth_partition)
    eval_cache = Dict{String, Any}()
    per_client = Dict{String, Vector{Dict{String, Any}}}()
    for sub in affected
        fdef = try
            get_function_def(broker.registry, :query, sub.query_name)
        catch
            continue
        end
        dkey = _dedup_key(sub, fdef)
        cached = Base.get(eval_cache, dkey, nothing)
        if cached === nothing
            cached = try
                qr = run_query(broker.backend, broker.schema, fdef, sub.args...; auth = sub.auth, sub.kwargs...)
                wire_val = _serialize_query_result(qr.result)
                val_hash = bytes2hex(SHA.sha256(_canonical_json(wire_val)))
                (ok = true, wire_val = wire_val, val_hash = val_hash, read_set = qr.read_set, ver = qr.snapshot_ver)
            catch e
                err_code = e isa RecallError ? String(e.code) : "query_failed"
                err_msg = e isa RecallError ? e.message : "Query re-evaluation failed"
                (ok = false, err_code = err_code, err_msg = err_msg)
            end
            eval_cache[dkey] = cached
        end
        if !cached.ok
            mods = get!(per_client, sub.client_id) do
                Dict{String, Any}[]
            end
            push!(mods, Dict{String, Any}("type" => "QueryFailed", "queryId" => sub.sub_id, "errorCode" => cached.err_code, "errorMessage" => cached.err_msg))
            continue
        end
        cached.ver < sub.last_ver && continue
        sub.read_set = cached.read_set
        sub.last_ver = max(sub.last_ver, cached.ver)
        if cached.val_hash != sub.last_hash
            sub.last_hash = cached.val_hash
            mods = get!(per_client, sub.client_id) do
                Dict{String, Any}[]
            end
            push!(mods, Dict{String, Any}("type" => "QueryUpdated", "queryId" => sub.sub_id, "value" => cached.wire_val))
        end
    end

    pushed = 0
    for (cid, mods) in per_client
        sender, slock = lock(broker.lock) do
            (Base.get(broker.senders, cid, nothing), Base.get(broker.send_locks, cid, nothing))
        end
        if sender !== nothing
            frame = JSON.json(Dict{String, Any}(
                "type" => "Transition",
                "endVersion" => commit_ver,
                "modifications" => mods,
            ))
            try
                if slock !== nothing
                    lock(slock) do
                        sender(frame)
                    end
                else
                    sender(frame)
                end
                pushed += 1
            catch
            end
        end
    end
    return pushed
end

function _coerce_call_args(arg_types::Vector{Type}, raw_args)::Vector{Any}
    out = Vector{Any}(undef, length(raw_args))
    for i in eachindex(raw_args)
        T = i <= length(arg_types) ? arg_types[i] : Any
        out[i] = T === Any ? raw_args[i] : lift_value(T, raw_args[i])
    end
    return out
end

function _coerce_call_kwargs(kw_names::Vector{Symbol}, kw_types::Vector{Type}, raw_kw::Dict{Symbol, Any})::Dict{Symbol, Any}
    tmap = Dict{Symbol, Type}(kw_names[i] => kw_types[i] for i in eachindex(kw_names))
    out = Dict{Symbol, Any}()
    for (k, v) in raw_kw
        T = Base.get(tmap, k, Any)
        out[k] = T === Any ? v : lift_value(T, v)
    end
    return out
end
