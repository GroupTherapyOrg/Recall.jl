module RecallPostgresExt

using Recall
using Postgres
using JSON
using Downloads
using SHA

# Pure-Julia Postgres.jl backend (Pro Cloud Neon + Self-Hosted Postgres):
# - Enforces `BEGIN ISOLATION LEVEL SERIALIZABLE` with bounded retry on 40001 / 40P01
# - Appends atomic pre∪post invalidations into `_recall_changelog` inside the same tx
# - Emits an optional authenticated push webhook (`notify_url`) so Pro RecallBroker DO
#   fans out instantly WITHOUT 1s polling (preserving Neon 5-min scale-to-zero!).

mutable struct PostgresBackend <: Recall.AbstractRecallBackend
    pool::Any
    notify_url::Union{Nothing, String}
    notify_secret::Union{Nothing, String}
end

function Recall.postgres_backend(
    pool,
    schema::Recall.Schema;
    notify_url::Union{Nothing, AbstractString} = nothing,
    notify_secret::Union{Nothing, AbstractString} = nothing,
)::PostgresBackend
    b = PostgresBackend(
        pool,
        notify_url === nothing ? nothing : String(notify_url),
        notify_secret === nothing ? nothing : String(notify_secret),
    )
    Postgres.DBInterface.execute(pool, """
        CREATE TABLE IF NOT EXISTS _recall_meta (
            key TEXT PRIMARY KEY,
            val TEXT NOT NULL
        );
    """)
    Postgres.DBInterface.execute(pool, "INSERT INTO _recall_meta (key, val) VALUES ('commit_ver', '0') ON CONFLICT (key) DO NOTHING;")
    Postgres.DBInterface.execute(pool, """
        CREATE TABLE IF NOT EXISTS _recall_changelog (
            id BIGSERIAL PRIMARY KEY,
            seq BIGINT NOT NULL,
            table_name TEXT NOT NULL,
            row_id TEXT NOT NULL,
            pre_json JSONB,
            post_json JSONB,
            created_at TIMESTAMPTZ NOT NULL DEFAULT now()
        );
    """)
    Postgres.DBInterface.execute(pool, "CREATE INDEX IF NOT EXISTS idx_recall_changelog_seq ON _recall_changelog (seq);")
    mp = Recall.plan(schema)
    for stmt in Recall.compile_migration_sql(mp, :postgres)
        Postgres.DBInterface.execute(pool, stmt)
    end
    return b
end

function _pg_row_to_dict(td::Recall.TableDef, row)::Dict{String, Any}
    d = Dict{String, Any}()
    for col in td.columns
        v = getproperty(row, col.name)
        d[String(col.name)] = v === missing ? nothing : v
    end
    return d
end

function Recall.backend_version(b::PostgresBackend)::Int64
    for row in Postgres.DBInterface.execute(b.pool, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'")
        return parse(Int64, String(row.val))
    end
    return Int64(0)
end

function Recall.backend_get(b::PostgresBackend, td::Recall.TableDef, id::String)::Union{Nothing, Dict{String, Any}}
    for row in Postgres.DBInterface.execute(b.pool, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = \$1 LIMIT 1", (id,))
        return _pg_row_to_dict(td, row)
    end
    return nothing
end

function Recall.backend_query(
    b::PostgresBackend,
    td::Recall.TableDef,
    ix::Recall.IndexDef,
    eq_vals::Vector{Any},
    rlo,
    rhi,
    order::Symbol,
    limit::Int,
)::Vector{Dict{String, Any}}
    where_clauses = String[]
    params = Any[]
    pidx = 0
    for (i, v) in enumerate(eq_vals)
        cname = String(ix.columns[i])
        if v === nothing
            push!(where_clauses, "\"$cname\" IS NULL")
        else
            pidx += 1
            push!(where_clauses, "\"$cname\" IS NOT DISTINCT FROM \$$pidx")
            push!(params, v)
        end
    end
    if rlo !== nothing || rhi !== nothing
        rcol = String(ix.columns[length(eq_vals) + 1])
        if rlo !== nothing
            pidx += 1
            push!(where_clauses, "\"$rcol\" >= \$$pidx")
            push!(params, rlo)
        end
        if rhi !== nothing
            pidx += 1
            push!(where_clauses, "\"$rcol\" < \$$pidx")
            push!(params, rhi)
        end
    end
    wsql = isempty(where_clauses) ? "" : " WHERE " * join(where_clauses, " AND ")
    dir = order === :desc ? "DESC" : "ASC"
    osql = " ORDER BY " * join(["\"$(String(c))\" $dir" for c in ix.columns], ", ") * ", \"id\" $dir"
    pidx += 1
    sql = "SELECT * FROM \"$(td.name)\"$wsql$osql LIMIT \$$pidx"
    push!(params, limit)
    out = Dict{String, Any}[]
    for row in Postgres.DBInterface.execute(b.pool, sql, Tuple(params))
        push!(out, _pg_row_to_dict(td, row))
    end
    return out
end

function _is_pg_serialization_error(e)::Bool
    s = sprint(showerror, e)
    return occursin("40001", s) || occursin("40P01", s)
end

function Recall.backend_commit_occ(
    b::PostgresBackend,
    schema::Recall.Schema,
    snapshot_ver::Int64,
    read_set::Recall.ReadSet,
    write_set::Recall.WriteSet,
)::Tuple{Int64, Vector{Recall.ChangeRecord}}
    Postgres.DBInterface.execute(b.pool, "BEGIN ISOLATION LEVEL SERIALIZABLE;")
    try
        cur_ver = Int64(0)
        for r in Postgres.DBInterface.execute(b.pool, "SELECT val FROM _recall_meta WHERE key = 'commit_ver' FOR UPDATE")
            cur_ver = parse(Int64, String(r.val))
        end
        if cur_ver > snapshot_ver && !isempty(read_set.entries)
            for ch_row in Postgres.DBInterface.execute(b.pool, "SELECT seq, table_name, row_id, pre_json::text AS pre_json, post_json::text AS post_json FROM _recall_changelog WHERE seq > \$1", (snapshot_ver,))
                pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
                post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
                ch = Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post)
                if Recall.change_overlaps_read_set(ch, schema, read_set)
                    Postgres.DBInterface.execute(b.pool, "ROLLBACK;")
                    throw(Recall.OccConflictError(snapshot_ver, cur_ver))
                end
            end
        end
        if isempty(write_set.ops)
            Postgres.DBInterface.execute(b.pool, "COMMIT;")
            return (cur_ver, Recall.ChangeRecord[])
        end
        next_ver = cur_ver + Int64(1)
        changes = Recall.ChangeRecord[]
        for op in write_set.ops
            td = schema[op.table]
            pre = nothing
            for r in Postgres.DBInterface.execute(b.pool, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = \$1 LIMIT 1", (op.id,))
                pre = _pg_row_to_dict(td, r)
            end
            if op.kind === :insert || op.kind === :replace
                cols = [String(c.name) for c in td.columns]
                placeholders = join(["\$$i" for i in eachindex(cols)], ", ")
                col_list = join(["\"$c\"" for c in cols], ", ")
                suffix = op.kind === :replace ? " ON CONFLICT (\"id\") DO UPDATE SET " * join(["\"$c\" = EXCLUDED.\"$c\"" for c in cols if c != "id"], ", ") : ""
                vals = Tuple(Recall.lower_value(Base.get(op.data, c, nothing), :postgres) for c in cols)
                Postgres.DBInterface.execute(b.pool, "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($placeholders)$suffix", vals)
                push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, copy(op.data)))
            elseif op.kind === :patch
                pre === nothing && throw(Recall.RecallError(:not_found, "Row $(op.id) not found in $(td.name)"; status = 404))
                ks = sort(collect(keys(op.data)))
                sets = join(["\"$(ks[i])\" = \$$i" for i in eachindex(ks)], ", ")
                vals = Tuple(Any[Recall.lower_value(op.data[k], :postgres) for k in ks]..., op.id)
                Postgres.DBInterface.execute(b.pool, "UPDATE \"$(td.name)\" SET $sets WHERE \"id\" = \$$(length(ks) + 1)", vals)
                post = copy(pre)
                for (k, v) in op.data; post[k] = v; end
                push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
            elseif op.kind === :delete
                Postgres.DBInterface.execute(b.pool, "DELETE FROM \"$(td.name)\" WHERE \"id\" = \$1", (op.id,))
                pre !== nothing && push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, nothing))
            end
        end
        for ch in changes
            Postgres.DBInterface.execute(
                b.pool,
                "INSERT INTO _recall_changelog (seq, table_name, row_id, pre_json, post_json) VALUES (\$1, \$2, \$3, \$4::jsonb, \$5::jsonb)",
                (
                    ch.seq,
                    ch.table,
                    ch.id,
                    ch.pre_row === nothing ? missing : JSON.json(ch.pre_row),
                    ch.post_row === nothing ? missing : JSON.json(ch.post_row),
                ),
            )
        end
        Postgres.DBInterface.execute(b.pool, "UPDATE _recall_meta SET val = \$1 WHERE key = 'commit_ver'", (string(next_ver),))
        Postgres.DBInterface.execute(b.pool, "COMMIT;")
        _notify_broker_async(b, next_ver)
        return (next_ver, changes)
    catch e
        try Postgres.DBInterface.execute(b.pool, "ROLLBACK;") catch end
        if _is_pg_serialization_error(e)
            throw(Recall.OccConflictError(snapshot_ver, snapshot_ver + Int64(1)))
        end
        rethrow(e)
    end
end

function _notify_broker_async(b::PostgresBackend, seq::Int64)
    b.notify_url === nothing && return nothing
    payload = JSON.json(Dict("seq" => seq))
    sig = b.notify_secret === nothing ? "" : bytes2hex(SHA.hmac_sha256(Vector{UInt8}(codeunits(b.notify_secret)), Vector{UInt8}(codeunits(payload))))
    @async try
        Downloads.request(
            b.notify_url;
            method = "POST",
            headers = ["Content-Type" => "application/json", "X-Recall-Notify-Sig" => sig],
            input = IOBuffer(payload),
            output = devnull,
            throw = false,
        )
    catch
    end
    return nothing
end

function Recall.backend_changes_since(b::PostgresBackend, since_ver::Int64)::Vector{Recall.ChangeRecord}
    out = Recall.ChangeRecord[]
    for ch_row in Postgres.DBInterface.execute(b.pool, "SELECT seq, table_name, row_id, pre_json::text AS pre_json, post_json::text AS post_json FROM _recall_changelog WHERE seq > \$1 ORDER BY id ASC", (since_ver,))
        pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
        post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
        push!(out, Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post))
    end
    return out
end

end # module RecallPostgresExt
