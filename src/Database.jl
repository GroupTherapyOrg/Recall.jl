# Database.jl — Convex-style 6-primitive typed ctx.db API + OCC ReadSet/WriteSet
#
# Index-by-construction: every range/list query MUST name `:pk` or a declared `@index`
# / `@unique` on the `@table` struct, making unindexed full-table scans impossible.

abstract type AbstractRecallBackend end

"""A single point read or index range read recorded during query/mutation execution."""
struct ReadEntry
    table::String
    index::String          # ":pk" or index name
    eq_values::Vector{Any} # prefix equality bindings
    range_lo::Any
    range_hi::Any
end

"""A single buffered mutation operation validated and committed atomically under OCC."""
struct WriteOp
    kind::Symbol           # :insert | :patch | :replace | :delete
    table::String
    id::String
    data::Dict{String, Any}
end

"""A committed invalidation record capturing pre-image ∪ post-image keys."""
struct ChangeRecord
    seq::Int64
    table::String
    id::String
    pre_row::Union{Nothing, Dict{String, Any}}
    post_row::Union{Nothing, Dict{String, Any}}
end

mutable struct ReadSet
    entries::Vector{ReadEntry}
    ReadSet() = new(ReadEntry[])
end

mutable struct WriteSet
    ops::Vector{WriteOp}
    WriteSet() = new(WriteOp[])
end

struct OccConflictError <: Exception
    snapshot_ver::Int64
    latest_ver::Int64
end

"""Read-only reactive query context."""
mutable struct QueryCtx{B <: AbstractRecallBackend}
    backend::B
    schema::Schema
    auth::Union{Nothing, AuthContext}
    snapshot_ver::Int64
    now_ms::EpochMs
    read_set::ReadSet
    rows_read::Int
    max_rows_read::Int
end

"""Atomic transactional mutation context (pure of external I/O so OCC retries are safe)."""
mutable struct MutationCtx{B <: AbstractRecallBackend}
    backend::B
    schema::Schema
    auth::Union{Nothing, AuthContext}
    snapshot_ver::Int64
    now_ms::EpochMs
    read_set::ReadSet
    write_set::WriteSet
    pending_rows::Dict{Tuple{String, String}, Union{Nothing, Dict{String, Any}}}
    rows_read::Int
    max_rows_read::Int
    max_writes::Int
end

"""Unconstrained external side-effect context (cannot mutate DB directly; calls @query/@mutation)."""
struct ActionCtx{B <: AbstractRecallBackend}
    backend::B
    schema::Schema
    auth::Union{Nothing, AuthContext}
    registry::Any
end

const AnyDbCtx = Union{QueryCtx, MutationCtx}

"""Enforce an authorization or business invariant inside a query or mutation."""
@inline function require(cond::Bool, code::Symbol = :forbidden, msg::AbstractString = string(code))::Nothing
    cond || throw(RecallError(code, msg))
    return nothing
end

"""Validate user input inside a query or mutation (returns HTTP 400 by default)."""
@inline function validate(cond::Bool, code::Symbol = :invalid_input, msg::AbstractString = string(code))::Nothing
    cond || throw(RecallError(code, msg; status = 400))
    return nothing
end

"""Return authenticated `AuthContext` or throw `RecallError(:unauthenticated, ..., 401)`."""
@inline function require_auth(ctx::Union{QueryCtx, MutationCtx, ActionCtx})::AuthContext
    ctx.auth === nothing && throw(RecallError(:unauthenticated, "Authentication required"; status = 401))
    return ctx.auth
end

function _find_index(td::TableDef, index_name::Symbol)::Union{Nothing, IndexDef}
    index_name === :pk && return IndexDef(:pk, [:id], true)
    for ix in td.indexes
        ix.name === index_name && return ix
    end
    return nothing
end

function _validate_index_query(td::TableDef, index_name::Symbol, eq::Tuple, range_bounds)
    ix = _find_index(td, index_name)
    ix === nothing && throw(RecallError(
        :missing_index,
        "Table `$(td.name)` has no index `:$index_name`. Add `@index $index_name (...)` to `@table $(nameof(td.type))`.",
    ))
    neq = length(eq)
    if neq > length(ix.columns)
        throw(RecallError(:invalid_index_prefix, "Index `:$index_name` on `$(td.name)` has $(length(ix.columns)) columns, got $neq equality bindings"))
    end
    if range_bounds !== nothing && neq >= length(ix.columns)
        throw(RecallError(:invalid_index_range, "Index `:$index_name` on `$(td.name)` has no remaining column for range bounds after $neq equality bindings"))
    end
    return ix
end

# ── 6-Primitive Typed ctx.db API ─────────────────────────────────────────────

"""Fetch a single row by primary key `Id{T}`, or `nothing` if absent."""
function Base.get(ctx::AnyDbCtx, ::Type{T}, id::Id{T})::Union{Nothing, T} where {T}
    td = ctx.schema[T]
    push!(ctx.read_set.entries, ReadEntry(td.name, "pk", Any[id.val], nothing, nothing))
    if ctx isa MutationCtx
        k = (td.name, id.val)
        if haskey(ctx.pending_rows, k)
            raw = ctx.pending_rows[k]
            return raw === nothing ? nothing : lift_row(T, raw)
        end
    end
    raw = backend_get(ctx.backend, td, id.val)
    ctx.rows_read += 1
    ctx.rows_read > ctx.max_rows_read && throw(RecallError(:query_too_expensive, "Exceeded max rows_read ($(ctx.max_rows_read))"; status = 422))
    return raw === nothing ? nothing : lift_row(T, raw)
end

"""Fetch a single row by primary key `Id{T}` or throw `RecallError(:not_found, ..., 404)`."""
function Base.get!(ctx::AnyDbCtx, ::Type{T}, id::Id{T})::T where {T}
    row = Base.get(ctx, T, id)
    row === nothing && throw(RecallError(:not_found, "$(nameof(T)) $(id.val) not found"; status = 404))
    return row
end

"""
    query(ctx, Table, index_name; eq=(), range=nothing, order=:asc, limit=100) -> Vector{Table}

Index-by-construction typed range query. Every query names `:pk` or a declared
`@index`/`@unique`, records its exact read-set interval for OCC & reactivity,
and enforces the hard `limit <= 1000` ceiling.
"""
function query(
    ctx::AnyDbCtx,
    ::Type{T},
    index_name::Symbol = :pk;
    eq::Tuple = (),
    range::Union{Nothing, Tuple{Any, Any}} = nothing,
    order::Symbol = :asc,
    limit::Int = 100,
)::Vector{T} where {T}
    (order === :asc || order === :desc) || throw(RecallError(:invalid_order, "order must be :asc or :desc"))
    (1 <= limit <= 1000) || throw(RecallError(:invalid_limit, "limit must be between 1 and 1000"))
    td = ctx.schema[T]
    ix = _validate_index_query(td, index_name, eq, range)
    dialect = backend_dialect(ctx.backend)
    eq_vals = Any[lower_value(v, dialect) for v in eq]
    rlo = range === nothing ? nothing : lower_value(range[1], dialect)
    rhi = range === nothing ? nothing : lower_value(range[2], dialect)
    entry = ReadEntry(td.name, String(ix.name), eq_vals, rlo, rhi)
    push!(ctx.read_set.entries, entry)
    raw_rows = backend_query(ctx.backend, td, ix, eq_vals, rlo, rhi, order, limit)
    if ctx isa MutationCtx && !isempty(ctx.pending_rows)
        has_table_pending = any(k -> k[1] == td.name, keys(ctx.pending_rows))
        if has_table_pending
            merged = Dict{String, Dict{String, Any}}()
            for r in raw_rows
                rid = String(Base.get(r, "id", ""))
                merged[rid] = r
            end
            for ((tname, rid), prow) in ctx.pending_rows
                tname == td.name || continue
                if prow === nothing
                    delete!(merged, rid)
                elseif _row_matches_read_entry(prow, td, entry)
                    merged[rid] = prow
                else
                    delete!(merged, rid)
                end
            end
            raw_rows = collect(values(merged))
            sort!(raw_rows; lt = (a, b) -> begin
                for col in ix.columns
                    c = _compare_sql_val(Base.get(a, String(col), nothing), Base.get(b, String(col), nothing))
                    c != 0 && return order === :asc ? (c < 0) : (c > 0)
                end
                cid = _compare_sql_val(Base.get(a, "id", ""), Base.get(b, "id", ""))
                return order === :asc ? (cid < 0) : (cid > 0)
            end)
            if length(raw_rows) > limit
                raw_rows = raw_rows[1:limit]
            end
        end
    end
    ctx.rows_read += max(1, length(raw_rows))
    ctx.rows_read > ctx.max_rows_read && throw(RecallError(:query_too_expensive, "Exceeded max rows_read ($(ctx.max_rows_read))"; status = 422))
    out = Vector{T}(undef, length(raw_rows))
    for i in eachindex(raw_rows)
        out[i] = lift_row(T, raw_rows[i])
    end
    return out
end

struct PageResult{T}
    items::Vector{T}
    next_cursor::Union{Nothing, String}
    has_more::Bool
end

function _inclusive_hi_bound(val)
    val === nothing && return nothing
    if val isa Integer
        return val == typemax(typeof(val)) ? nothing : val + one(val)
    elseif val isa AbstractFloat
        return isfinite(val) ? nextfloat(Float64(val)) : nothing
    elseif val isa AbstractString
        return String(val) * "\0"
    end
    return nothing
end

"""
    paginate(ctx, Table, index_name; eq=(), cursor=nothing, order=:asc, limit=50) -> PageResult{Table}

Strict keyset cursor pagination (`(tail_col, id)`) over any declared index.
"""
function paginate(
    ctx::AnyDbCtx,
    ::Type{T},
    index_name::Symbol = :pk;
    eq::Tuple = (),
    cursor::Union{Nothing, AbstractString} = nothing,
    order::Symbol = :asc,
    limit::Int = 50,
)::PageResult{T} where {T}
    (1 <= limit <= 500) || throw(RecallError(:invalid_limit, "paginate limit must be between 1 and 500"))
    td = ctx.schema[T]
    ix = _validate_index_query(td, index_name, eq, nothing)
    tail_idx = min(length(eq) + 1, length(ix.columns))
    tail_col = ix.columns[tail_idx]
    tail_cdef = first(c for c in td.columns if c.name === tail_col)
    has_range_col = length(eq) < length(ix.columns)

    c_tail_storage = nothing
    c_id = nothing
    range_bounds = nothing
    if cursor !== nothing && !isempty(cursor)
        parsed = try
            raw = String(Base64.base64decode(String(cursor)))
            JSON.parse(raw)
        catch
            throw(RecallError(:invalid_cursor, "Malformed pagination cursor"; status = 400))
        end
        if !(parsed isa AbstractDict) || !haskey(parsed, "id") || !haskey(parsed, "v")
            throw(RecallError(:invalid_cursor, "Invalid pagination cursor payload"; status = 400))
        end
        c_id = String(parsed["id"])
        lifted_v = lift_value(tail_cdef.julia_type, parsed["v"])
        dialect = backend_dialect(ctx.backend)
        c_tail_storage = lower_value(lifted_v, dialect)
        if has_range_col && c_tail_storage !== nothing
            range_bounds = if order === :asc
                (lifted_v, nothing)
            else
                (nothing, _inclusive_hi_bound(c_tail_storage))
            end
        end
    end

    fetch_limit = cursor !== nothing && !isempty(cursor) ? min(1000, limit + 17) : (limit + 1)
    rows = query(ctx, T, index_name; eq = eq, range = range_bounds, order = order, limit = fetch_limit)
    if c_id !== nothing
        dialect = backend_dialect(ctx.backend)
        filtered = T[]
        for r in rows
            rv = lower_value(getfield(r, tail_col), dialect)
            rid = r.id.val
            cmp_v = _compare_sql_val(rv, c_tail_storage)
            after = if order === :asc
                (cmp_v > 0) || (cmp_v == 0 && rid > c_id)
            else
                (cmp_v < 0) || (cmp_v == 0 && rid < c_id)
            end
            after && push!(filtered, r)
        end
        rows = filtered
    end
    has_more = length(rows) > limit
    items = has_more ? rows[1:limit] : rows
    next_cur = if has_more && !isempty(items)
        last_item = items[end]
        Base64.base64encode(JSON.json(Dict{String, Any}(
            "v" => lower_value(getfield(last_item, tail_col), :wire),
            "id" => last_item.id.val,
        )))
    else
        nothing
    end
    return PageResult{T}(items, next_cur, has_more)
end

function _struct_to_storage_dict(td::TableDef, row::T, dialect::Symbol = :sqlite)::Dict{String, Any} where {T}
    d = Dict{String, Any}()
    for col in td.columns
        v = getfield(row, col.name)
        if v isa AbstractFloat
            check_finite(v, col.name)
        end
        d[String(col.name)] = lower_value(v, dialect)
    end
    return d
end

"""Insert a new typed `@table` record inside a `@mutation`."""
function Base.insert!(ctx::MutationCtx, ::Type{T}; kwargs...)::T where {T}
    length(ctx.write_set.ops) >= ctx.max_writes && throw(RecallError(:write_limit_exceeded, "Exceeded max writes per mutation ($(ctx.max_writes))"))
    td = ctx.schema[T]
    row = T(; kwargs...)
    d = _struct_to_storage_dict(td, row, backend_dialect(ctx.backend))
    id_str = String(row.id)
    push!(ctx.write_set.ops, WriteOp(:insert, td.name, id_str, d))
    ctx.pending_rows[(td.name, id_str)] = d
    return row
end

"""Patch selected fields on an existing `@table` record inside a `@mutation`."""
function patch!(ctx::MutationCtx, row::T; kwargs...)::T where {T}
    length(ctx.write_set.ops) >= ctx.max_writes && throw(RecallError(:write_limit_exceeded, "Exceeded max writes per mutation ($(ctx.max_writes))"))
    td = ctx.schema[T]
    kw = Dict{Symbol, Any}(kwargs)
    isempty(kw) && return row
    haskey(kw, :id) && throw(RecallError(:immutable_id, "Cannot mutate primary key `id` via patch!"))
    valid_cols = Set{Symbol}(col.name for col in td.columns)
    for k in keys(kw)
        (k in valid_cols) || throw(RecallError(:unknown_column, "Table `$(td.name)` has no column `$k`"; status = 400))
    end
    dialect = backend_dialect(ctx.backend)
    vals = Any[]
    patch_dict = Dict{String, Any}()
    for col in td.columns
        v = haskey(kw, col.name) ? kw[col.name] : getfield(row, col.name)
        v isa AbstractFloat && check_finite(v, col.name)
        push!(vals, v)
        if haskey(kw, col.name)
            patch_dict[String(col.name)] = lower_value(v, dialect)
        end
    end
    updated = T(vals...)
    full_dict = _struct_to_storage_dict(td, updated, dialect)
    id_str = String(updated.id)
    push!(ctx.write_set.ops, WriteOp(:patch, td.name, id_str, patch_dict))
    ctx.pending_rows[(td.name, id_str)] = full_dict
    return updated
end

"""Replace an entire `@table` record by `id` inside a `@mutation`."""
function Base.replace!(ctx::MutationCtx, row::T)::T where {T}
    length(ctx.write_set.ops) >= ctx.max_writes && throw(RecallError(:write_limit_exceeded, "Exceeded max writes per mutation ($(ctx.max_writes))"))
    td = ctx.schema[T]
    d = _struct_to_storage_dict(td, row, backend_dialect(ctx.backend))
    id_str = String(row.id)
    push!(ctx.write_set.ops, WriteOp(:replace, td.name, id_str, d))
    ctx.pending_rows[(td.name, id_str)] = d
    return row
end
function Base.replace!(::MutationCtx, ::Pair)
    throw(RecallError(:invalid_row, "replace! expects a @table row struct, not a Pair"))
end

"""Delete a `@table` record by `Id{T}` or struct instance inside a `@mutation`."""
function Base.delete!(ctx::MutationCtx, ::Type{T}, id::Id{T})::Nothing where {T}
    length(ctx.write_set.ops) >= ctx.max_writes && throw(RecallError(:write_limit_exceeded, "Exceeded max writes per mutation ($(ctx.max_writes))"))
    td = ctx.schema[T]
    push!(ctx.write_set.ops, WriteOp(:delete, td.name, id.val, Dict{String, Any}()))
    ctx.pending_rows[(td.name, id.val)] = nothing
    return nothing
end
Base.delete!(ctx::MutationCtx, row::T) where {T} = Base.delete!(ctx, T, row.id)

# Backend protocol methods implemented by MemoryBackend, RecallSQLiteExt, RecallPostgresExt
backend_dialect(::AbstractRecallBackend)::Symbol = :sqlite
function backend_version(::AbstractRecallBackend)::Int64
    error("backend_version not implemented")
end
function backend_with_snapshot(f::Function, b::AbstractRecallBackend)
    return f(backend_version(b))
end
function backend_get(::AbstractRecallBackend, ::TableDef, ::String)::Union{Nothing, Dict{String, Any}}
    error("backend_get not implemented")
end
function backend_query(
    ::AbstractRecallBackend,
    ::TableDef,
    ::IndexDef,
    ::Vector{Any},
    ::Any,
    ::Any,
    ::Symbol,
    ::Int,
)::Vector{Dict{String, Any}}
    error("backend_query not implemented")
end
function backend_commit_occ(
    ::AbstractRecallBackend,
    ::Schema,
    ::Int64,
    ::ReadSet,
    ::WriteSet,
)::Tuple{Int64, Vector{ChangeRecord}}
    error("backend_commit_occ not implemented")
end
function backend_changes_since(::AbstractRecallBackend, ::Int64)::Vector{ChangeRecord}
    error("backend_changes_since not implemented")
end
