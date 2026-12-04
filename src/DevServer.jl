# DevServer.jl — Agent-first JSON introspection & RPC dispatch (mirroring Therapy's /_therapy/status)

mutable struct RecallApp{B <: AbstractRecallBackend}
    backend::B
    schema::Schema
    registry::FunctionRegistry
    broker::SyncBroker{B}
    target::Symbol
    migrations_dir::String
    last_error::Union{Nothing, Dict{String, Any}}
end

function RecallApp(
    backend::B,
    schema::Schema;
    registry::FunctionRegistry = default_registry(),
    target::Symbol = :edge,
    migrations_dir::AbstractString = "recall/migrations",
) where {B <: AbstractRecallBackend}
    broker = SyncBroker(backend, schema; registry = registry)
    return RecallApp{B}(backend, schema, registry, broker, target, String(migrations_dir), nothing)
end

"""Machine-readable status payload for `GET /_recall/status` (coding agents & dev overlay)."""
function status_payload(app::RecallApp)::Dict{String, Any}
    v = verify(app.schema; target = app.target)
    return Dict{String, Any}(
        "ok" => v["ok"] && app.last_error === nothing,
        "engine" => String(nameof(typeof(app.backend))),
        "target" => String(app.target),
        "schema_sha256" => v["schema_sha256"],
        "commit_version" => backend_version(app.backend),
        "queries" => sort([String(k) for k in keys(app.registry.queries)]),
        "mutations" => sort([String(k) for k in keys(app.registry.mutations)]),
        "actions" => sort([String(k) for k in keys(app.registry.actions)]),
        "active_ws_clients" => lock(app.broker.lock) do; length(app.broker.senders); end,
        "diagnostics" => v["diagnostics"],
        "last_error" => app.last_error,
    )
end

"""Handle a JSON RPC request (`POST /_recall/rpc`) returning `(status::Int, body::Dict)`."""
function handle_rpc_request(
    app::RecallApp,
    payload::AbstractDict;
    auth::Union{Nothing, AuthContext} = nothing,
)::Tuple{Int, Dict{String, Any}}
    kind = Symbol(String(Base.get(payload, "kind", "query")))
    fname = Symbol(String(Base.get(payload, "udfPath", "")))
    raw_args = Base.get(payload, "args", Any[])
    raw_kwargs = Base.get(payload, "kwargs", Dict{String, Any}())
    kw = Dict{Symbol, Any}(Symbol(k) => v for (k, v) in raw_kwargs)

    try
        fdef = get_function_def(app.registry, kind, fname)
        coerced_args = _coerce_call_args(fdef.arg_types, raw_args)
        coerced_kw = _coerce_call_kwargs(fdef.kwarg_names, fdef.kwarg_types, kw)
        if kind === :query
            qr = run_query(app.backend, app.schema, fdef, coerced_args...; auth = auth, coerced_kw...)
            return (200, Dict{String, Any}(
                "ok" => true,
                "ts" => qr.snapshot_ver,
                "result" => _serialize_query_result(qr.result),
            ))
        elseif kind === :mutation
            mr = run_mutation(app.backend, app.schema, fdef, coerced_args...; auth = auth, coerced_kw...)
            broadcast_changes!(app.broker, mr.changes, mr.commit_ver)
            return (200, Dict{String, Any}(
                "ok" => true,
                "ts" => mr.commit_ver,
                "result" => _serialize_query_result(mr.result),
            ))
        elseif kind === :action
            res = run_action(app.backend, app.schema, fdef, coerced_args...; registry = app.registry, auth = auth, coerced_kw...)
            return (200, Dict{String, Any}(
                "ok" => true,
                "result" => _serialize_query_result(res),
            ))
        else
            return (400, Dict{String, Any}("ok" => false, "errorCode" => "invalid_kind", "errorMessage" => "Unknown kind: $kind"))
        end
    catch e
        if e isa RecallError
            return (e.status, Dict{String, Any}("ok" => false, "errorCode" => String(e.code), "errorMessage" => e.message))
        end
        app.last_error = Dict{String, Any}("message" => sprint(showerror, e), "function" => String(fname))
        return (500, Dict{String, Any}("ok" => false, "errorCode" => "internal_error", "errorMessage" => sprint(showerror, e)))
    end
end
