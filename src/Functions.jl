# Functions.jl — Convex-style @query, @mutation, @action + fail-closed auth
#
# Auth is fail-closed by default (`auth = :required`, PocketBase pattern) so
# AI coding agents can never accidentally ship an unauthenticated endpoint.

struct FunctionDef
    name::Symbol
    kind::Symbol              # :query | :mutation | :action
    fn::Function
    auth::Symbol              # :required | :public
    return_type::Type
    arg_names::Vector{Symbol}
    arg_types::Vector{Type}
    kwarg_names::Vector{Symbol}
    kwarg_types::Vector{Type}
    source_file::String
    source_line::Int
end

mutable struct FunctionRegistry
    queries::Dict{Symbol, FunctionDef}
    mutations::Dict{Symbol, FunctionDef}
    actions::Dict{Symbol, FunctionDef}
end

FunctionRegistry() = FunctionRegistry(
    Dict{Symbol, FunctionDef}(),
    Dict{Symbol, FunctionDef}(),
    Dict{Symbol, FunctionDef}(),
)

const _GLOBAL_REGISTRY = FunctionRegistry()
default_registry() = _GLOBAL_REGISTRY

function register_function!(reg::FunctionRegistry, def::FunctionDef)::FunctionDef
    if def.kind === :query
        reg.queries[def.name] = def
    elseif def.kind === :mutation
        reg.mutations[def.name] = def
    elseif def.kind === :action
        reg.actions[def.name] = def
    else
        throw(ArgumentError("Unknown Recall function kind: $(def.kind)"))
    end
    return def
end

function _parse_fn_macro_args(kind::Symbol, args...)
    auth = :required
    fn_ex = nothing
    for a in args
        if a isa Expr && a.head === :(=) && a.args[1] === :auth
            v = a.args[2]
            val = v isa QuoteNode ? v.value : v
            (val === :required || val === :public) || throw(ArgumentError("auth must be :required or :public, got $v"))
            auth = val
        else
            fn_ex = a
        end
    end
    fn_ex isa Expr && fn_ex.head === :function || throw(ArgumentError("@$kind expects a `function ... end` definition"))
    return auth, fn_ex
end

function _extract_signature_meta(fn_ex::Expr)
    sig = fn_ex.args[1]
    ret_type_ex = :(Any)
    call_ex = sig
    if sig isa Expr && sig.head === :(::)
        call_ex = sig.args[1]
        ret_type_ex = sig.args[2]
    end
    call_ex isa Expr && call_ex.head === :call || throw(ArgumentError("Invalid function signature: $sig"))
    fname = call_ex.args[1]
    fname isa Symbol || throw(ArgumentError("Function name must be a Symbol, got $fname"))

    arg_names = Symbol[]
    arg_type_exprs = Any[]
    kw_names = Symbol[]
    kw_type_exprs = Any[]

    pos_idx = 0
    for a in call_ex.args[2:end]
        if a isa Expr && a.head === :parameters
            for kw in a.args
                decl = (kw isa Expr && kw.head === :kw) ? kw.args[1] : kw
                if decl isa Expr && decl.head === :(::)
                    push!(kw_names, decl.args[1])
                    push!(kw_type_exprs, decl.args[2])
                elseif decl isa Symbol
                    push!(kw_names, decl)
                    push!(kw_type_exprs, :Any)
                end
            end
        else
            pos_idx += 1
            pos_idx == 1 && continue # skip ctx::QueryCtx / MutationCtx / ActionCtx
            decl = (a isa Expr && a.head === :kw) ? a.args[1] : a
            if decl isa Expr && decl.head === :(::)
                push!(arg_names, decl.args[1])
                push!(arg_type_exprs, decl.args[2])
            elseif decl isa Symbol
                push!(arg_names, decl)
                push!(arg_type_exprs, :Any)
            end
        end
    end
    return fname, ret_type_ex, arg_names, arg_type_exprs, kw_names, kw_type_exprs
end

function _build_fn_macro(kind::Symbol, src::LineNumberNode, args...)
    auth, fn_ex = _parse_fn_macro_args(kind, args...)
    fname, ret_type_ex, arg_names, arg_type_exprs, kw_names, kw_type_exprs = _extract_signature_meta(fn_ex)
    sfile = String(src.file)
    sline = Int(src.line)
    return quote
        $(esc(fn_ex))
        Recall.register_function!(
            Recall.default_registry(),
            Recall.FunctionDef(
                $(QuoteNode(fname)),
                $(QuoteNode(kind)),
                $(esc(fname)),
                $(QuoteNode(auth)),
                $(esc(ret_type_ex)),
                $arg_names,
                Type[$(map(esc, arg_type_exprs)...)],
                $kw_names,
                Type[$(map(esc, kw_type_exprs)...)],
                $sfile,
                $sline,
            ),
        )
        $(esc(fname))
    end
end

"""
    @query [auth = :required | :public] function my_query(ctx::QueryCtx, ...)::ReturnType ... end

Register a read-only, reactive Recall query. Auth is fail-closed (`:required`) by default.
"""
macro query(args...)
    return _build_fn_macro(:query, __source__, args...)
end

"""
    @mutation [auth = :required | :public] function my_mutation(ctx::MutationCtx, ...)::ReturnType ... end

Register an atomic, serializable OCC Recall mutation (pure of external I/O).
"""
macro mutation(args...)
    return _build_fn_macro(:mutation, __source__, args...)
end

"""
    @action [auth = :required | :public] function my_action(ctx::ActionCtx, ...)::ReturnType ... end

Register an unconstrained side-effect action (HTTP, LLM APIs, SciML compute).
Cannot touch storage directly; calls `run_query` and `run_mutation`.
"""
macro action(args...)
    return _build_fn_macro(:action, __source__, args...)
end

"""Execute a registered `@query` with read-set tracking and auth enforcement."""
function run_query(
    backend::AbstractRecallBackend,
    schema::Schema,
    fdef::FunctionDef,
    args...;
    auth::Union{Nothing, AuthContext} = nothing,
    max_rows_read::Int = 5000,
    kwargs...,
)
    fdef.kind === :query || throw(RecallError(:wrong_function_kind, "`$(fdef.name)` is not a @query"))
    if fdef.auth === :required && auth === nothing
        throw(RecallError(:unauthenticated, "Query `$(fdef.name)` requires authentication"; status = 401))
    end
    return backend_with_snapshot(backend) do ver
        ctx = QueryCtx(backend, schema, auth, ver, now_utc_ms(), ReadSet(), 0, max_rows_read)
        res = fdef.fn(ctx, args...; kwargs...)
        return (result = res, snapshot_ver = ver, read_set = ctx.read_set, rows_read = ctx.rows_read)
    end
end

function run_query(
    backend::AbstractRecallBackend,
    schema::Schema,
    fn::Function,
    args...;
    registry::FunctionRegistry = default_registry(),
    auth::Union{Nothing, AuthContext} = nothing,
    max_rows_read::Int = 5000,
    kwargs...,
)
    fdef = get_function_def(registry, :query, nameof(fn))
    return run_query(backend, schema, fdef, args...; auth = auth, max_rows_read = max_rows_read, kwargs...)
end

function run_query(ctx::ActionCtx, fn::Function, args...; kwargs...)
    return run_query(ctx.backend, ctx.schema, fn, args...; registry = ctx.registry, auth = ctx.auth, kwargs...).result
end

"""
    run_mutation(backend, schema, fdef_or_fn, args...; auth, max_retries=5, kwargs...)

Execute a registered `@mutation` with Convex-style Optimistic Concurrency Control:
runs against a snapshot, buffers writes, and commits atomically via `backend_commit_occ`
with automatic bounded retry on `OccConflictError`.
"""
function run_mutation(
    backend::AbstractRecallBackend,
    schema::Schema,
    fdef::FunctionDef,
    args...;
    auth::Union{Nothing, AuthContext} = nothing,
    max_retries::Int = 5,
    max_rows_read::Int = 5000,
    max_writes::Int = 100,
    kwargs...,
)
    fdef.kind === :mutation || throw(RecallError(:wrong_function_kind, "`$(fdef.name)` is not a @mutation"))
    if fdef.auth === :required && auth === nothing
        throw(RecallError(:unauthenticated, "Mutation `$(fdef.name)` requires authentication"; status = 401))
    end
    for attempt in 1:max_retries
        ver, ctx, res = backend_with_snapshot(backend) do snap_ver
            mctx = MutationCtx(
                backend,
                schema,
                auth,
                snap_ver,
                now_utc_ms(),
                ReadSet(),
                WriteSet(),
                Dict{Tuple{String, String}, Union{Nothing, Dict{String, Any}}}(),
                0,
                max_rows_read,
                max_writes,
            )
            r = fdef.fn(mctx, args...; kwargs...)
            return (snap_ver, mctx, r)
        end
        try
            commit_ver, changes = backend_commit_occ(backend, schema, ver, ctx.read_set, ctx.write_set)
            return (result = res, commit_ver = commit_ver, changes = changes, attempts = attempt)
        catch e
            if e isa OccConflictError
                attempt < max_retries ? continue : break
            end
            rethrow(e)
        end
    end
    throw(RecallError(:occ_conflict, "Mutation `$(fdef.name)` exceeded $max_retries OCC retries"; status = 409))
end

function run_mutation(
    backend::AbstractRecallBackend,
    schema::Schema,
    fn::Function,
    args...;
    registry::FunctionRegistry = default_registry(),
    auth::Union{Nothing, AuthContext} = nothing,
    max_retries::Int = 5,
    kwargs...,
)
    fdef = get_function_def(registry, :mutation, nameof(fn))
    return run_mutation(backend, schema, fdef, args...; auth = auth, max_retries = max_retries, kwargs...)
end

function run_mutation(ctx::ActionCtx, fn::Function, args...; kwargs...)
    return run_mutation(ctx.backend, ctx.schema, fn, args...; registry = ctx.registry, auth = ctx.auth, kwargs...).result
end

"""Execute a registered `@action`."""
function run_action(
    backend::AbstractRecallBackend,
    schema::Schema,
    fdef::FunctionDef,
    args...;
    registry::FunctionRegistry = default_registry(),
    auth::Union{Nothing, AuthContext} = nothing,
    kwargs...,
)
    fdef.kind === :action || throw(RecallError(:wrong_function_kind, "`$(fdef.name)` is not an @action"))
    if fdef.auth === :required && auth === nothing
        throw(RecallError(:unauthenticated, "Action `$(fdef.name)` requires authentication"; status = 401))
    end
    ctx = ActionCtx(backend, schema, auth, registry)
    return fdef.fn(ctx, args...; kwargs...)
end

function run_action(
    backend::AbstractRecallBackend,
    schema::Schema,
    fn::Function,
    args...;
    registry::FunctionRegistry = default_registry(),
    auth::Union{Nothing, AuthContext} = nothing,
    kwargs...,
)
    fdef = get_function_def(registry, :action, nameof(fn))
    return run_action(backend, schema, fdef, args...; registry = registry, auth = auth, kwargs...)
end

function get_function_def(reg::FunctionRegistry, kind::Symbol, name::Symbol)::FunctionDef
    dict = kind === :query ? reg.queries : (kind === :mutation ? reg.mutations : reg.actions)
    haskey(dict, name) || throw(RecallError(:unknown_function, "Unknown Recall @$kind `$name`"; status = 404))
    return dict[name]
end
