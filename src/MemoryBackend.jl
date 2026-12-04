# MemoryBackend.jl — Pure-Julia ACID + Convex OCC in-memory backend
#
# Zero external driver dependencies: provides exact OCC read-set overlap validation,
# declared-index range queries, unique-constraint enforcement, and pre∪post
# changelog tracking for instant local testing and reference differential checks.

mutable struct MemoryBackend <: AbstractRecallBackend
    lock::ReentrantLock
    version::Int64
    min_retained_seq::Int64
    tables::Dict{String, Dict{String, Dict{String, Any}}}
    changelog::Vector{ChangeRecord}
end

function MemoryBackend(schema::Schema)
    tbls = Dict{String, Dict{String, Dict{String, Any}}}()
    for td in schema.tables
        tbls[td.name] = Dict{String, Dict{String, Any}}()
    end
    return MemoryBackend(ReentrantLock(), Int64(0), Int64(0), tbls, ChangeRecord[])
end

backend_version(b::MemoryBackend)::Int64 = lock(b.lock) do
    return b.version
end

function backend_with_snapshot(f::Function, b::MemoryBackend)
    return lock(b.lock) do
        return f(b.version)
    end
end

function backend_get(b::MemoryBackend, td::TableDef, id::String)::Union{Nothing, Dict{String, Any}}
    return lock(b.lock) do
        tbl = Base.get(b.tables, td.name, nothing)
        tbl === nothing && return nothing
        row = Base.get(tbl, id, nothing)
        return row === nothing ? nothing : deepcopy(row)
    end
end

function _compare_sql_val(a, b)::Int
    a === b && return 0
    a === nothing && return -1
    b === nothing && return 1
    if a isa Number && b isa Number
        return a < b ? -1 : (a > b ? 1 : 0)
    end
    sa, sb = string(a), string(b)
    return sa < sb ? -1 : (sa > sb ? 1 : 0)
end

function _row_matches_read_entry(row::Dict{String, Any}, td::TableDef, entry::ReadEntry)::Bool
    if entry.index == "pk"
        idv = Base.get(row, "id", nothing)
        if !isempty(entry.eq_values)
            return idv == entry.eq_values[1]
        end
        if entry.range_lo !== nothing || entry.range_hi !== nothing
            idv === nothing && return false
            if entry.range_lo !== nothing && _compare_sql_val(idv, entry.range_lo) < 0
                return false
            end
            if entry.range_hi !== nothing && _compare_sql_val(idv, entry.range_hi) >= 0
                return false
            end
        end
        return true
    end
    ix = _find_index(td, Symbol(entry.index))
    ix === nothing && return true
    for (i, eqv) in enumerate(entry.eq_values)
        col = String(ix.columns[i])
        Base.get(row, col, nothing) == eqv || return false
    end
    if entry.range_lo !== nothing || entry.range_hi !== nothing
        rcol_idx = length(entry.eq_values) + 1
        if rcol_idx <= length(ix.columns)
            v = Base.get(row, String(ix.columns[rcol_idx]), nothing)
            v === nothing && return false # SQL range comparisons with NULL are always false
            if entry.range_lo !== nothing && _compare_sql_val(v, entry.range_lo) < 0
                return false
            end
            if entry.range_hi !== nothing && _compare_sql_val(v, entry.range_hi) >= 0
                return false
            end
        end
    end
    return true
end

"""
    change_overlaps_read_set(change::ChangeRecord, schema::Schema, rs::ReadSet) -> Bool

Exact Convex pre-image ∪ post-image interval overlap check!
Returns `true` if EITHER `change.pre_row` OR `change.post_row` intersects any
`ReadEntry` in `rs`, catching predicate transitions (`done: false -> true`),
ownership transfers, inserts, and deletes.
"""
function change_overlaps_read_set(change::ChangeRecord, schema::Schema, rs::ReadSet)::Bool
    td = Base.get(schema.by_name, change.table, nothing)
    for entry in rs.entries
        entry.table == change.table || continue
        td === nothing && return true
        if change.pre_row !== nothing && _row_matches_read_entry(change.pre_row, td, entry)
            return true
        end
        if change.post_row !== nothing && _row_matches_read_entry(change.post_row, td, entry)
            return true
        end
    end
    return false
end

function backend_query(
    b::MemoryBackend,
    td::TableDef,
    ix::IndexDef,
    eq_vals::Vector{Any},
    rlo,
    rhi,
    order::Symbol,
    limit::Int,
)::Vector{Dict{String, Any}}
    entry = ReadEntry(td.name, String(ix.name), eq_vals, rlo, rhi)
    matched = lock(b.lock) do
        tbl = Base.get(b.tables, td.name, nothing)
        tbl === nothing && return Dict{String, Any}[]
        out = Dict{String, Any}[]
        for (_, row) in tbl
            if _row_matches_read_entry(row, td, entry)
                push!(out, deepcopy(row))
            end
        end
        out
    end
    sort!(matched; lt = (a, b) -> begin
        for col in ix.columns
            c = _compare_sql_val(Base.get(a, String(col), nothing), Base.get(b, String(col), nothing))
            c != 0 && return order === :asc ? (c < 0) : (c > 0)
        end
        cid = _compare_sql_val(Base.get(a, "id", ""), Base.get(b, "id", ""))
        return order === :asc ? (cid < 0) : (cid > 0)
    end)
    return length(matched) > limit ? matched[1:limit] : matched
end

function _check_unique_constraints(td::TableDef, tbl::Dict{String, Dict{String, Any}}, id::String, candidate::Dict{String, Any})
    for ix in td.indexes
        ix.unique || continue
        cand_tuple = Tuple(Base.get(candidate, String(c), nothing) for c in ix.columns)
        any(isnothing, cand_tuple) && continue # SQL standard NULL != NULL in UNIQUE
        for (other_id, other_row) in tbl
            other_id == id && continue
            other_tuple = Tuple(Base.get(other_row, String(c), nothing) for c in ix.columns)
            if other_tuple == cand_tuple
                throw(RecallError(:unique_violation, "Unique constraint `$(ix.name)` violated on `$(td.name)`"; status = 409))
            end
        end
    end
end

function backend_commit_occ(
    b::MemoryBackend,
    schema::Schema,
    snapshot_ver::Int64,
    read_set::ReadSet,
    write_set::WriteSet,
)::Tuple{Int64, Vector{ChangeRecord}}
    return lock(b.lock) do
        # 1. Convex OCC read-set validation against changelog since snapshot_ver
        if b.version > snapshot_ver && !isempty(read_set.entries)
            # Fail closed if changelog entries after snapshot_ver were evicted
            if snapshot_ver < b.min_retained_seq
                throw(OccConflictError(snapshot_ver, b.version))
            end
            for ch in b.changelog
                ch.seq > snapshot_ver || continue
                if change_overlaps_read_set(ch, schema, read_set)
                    throw(OccConflictError(snapshot_ver, b.version))
                end
            end
        end
        isempty(write_set.ops) && return (b.version, ChangeRecord[])

        # 2. Apply writes atomically against a staged copy so any error rolls back cleanly
        staged = deepcopy(b.tables)
        next_ver = b.version + Int64(1)
        changes = ChangeRecord[]

        for op in write_set.ops
            td = schema[op.table]
            tbl = get!(staged, op.table) do
                Dict{String, Dict{String, Any}}()
            end
            pre = Base.get(tbl, op.id, nothing)
            if op.kind === :insert
                pre !== nothing && throw(RecallError(:conflict, "Duplicate primary key $(op.id) in $(op.table)"; status = 409))
                row = deepcopy(op.data)
                _check_unique_constraints(td, tbl, op.id, row)
                tbl[op.id] = row
                push!(changes, ChangeRecord(next_ver, op.table, op.id, nothing, deepcopy(row)))
            elseif op.kind === :patch
                pre === nothing && throw(RecallError(:not_found, "Row $(op.id) not found in $(op.table)"; status = 404))
                row = deepcopy(pre)
                for (k, v) in op.data
                    row[k] = v
                end
                _check_unique_constraints(td, tbl, op.id, row)
                tbl[op.id] = row
                push!(changes, ChangeRecord(next_ver, op.table, op.id, deepcopy(pre), deepcopy(row)))
            elseif op.kind === :replace
                row = deepcopy(op.data)
                _check_unique_constraints(td, tbl, op.id, row)
                tbl[op.id] = row
                push!(changes, ChangeRecord(next_ver, op.table, op.id, pre === nothing ? nothing : deepcopy(pre), deepcopy(row)))
            elseif op.kind === :delete
                if pre !== nothing
                    delete!(tbl, op.id)
                    push!(changes, ChangeRecord(next_ver, op.table, op.id, deepcopy(pre), nothing))
                end
            end
        end

        b.tables = staged
        b.version = next_ver
        append!(b.changelog, changes)
        # Bound changelog history in memory (retain last 2048 change records + watermark)
        if length(b.changelog) > 2048
            drop_n = length(b.changelog) - 2048
            evicted_max = b.changelog[drop_n].seq
            if evicted_max > b.min_retained_seq
                b.min_retained_seq = evicted_max
            end
            deleteat!(b.changelog, 1:drop_n)
        end
        return (next_ver, changes)
    end
end

function backend_changes_since(b::MemoryBackend, since_ver::Int64)::Vector{ChangeRecord}
    return lock(b.lock) do
        return ChangeRecord[c for c in b.changelog if c.seq > since_ver]
    end
end
