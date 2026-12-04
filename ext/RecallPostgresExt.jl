module RecallPostgresExt

using Recall
using Postgres
using Postgres: DBInterface
using JSON

mutable struct PostgresBackend <: Recall.AbstractRecallBackend
    pool::Postgres.ConnectionPool
    dsn::String
end

Recall.backend_dialect(::PostgresBackend)::Symbol = :postgres

const _PG_SNAPSHOT_CONN_KEY = :_recall_pg_snapshot_conn

function _pg_with_conn(f::Function, b::PostgresBackend)
    pinned = get(task_local_storage(), _PG_SNAPSHOT_CONN_KEY, nothing)
    if pinned !== nothing && pinned[1] === b
        return f(pinned[2])
    end
    return Postgres.with_connection(f, b.pool)
end

function _map_pg_error(e, snapshot_ver::Int64 = Int64(0), cur_ver::Int64 = Int64(0))
    code = if hasproperty(e, :code)
        String(getproperty(e, :code))
    elseif hasproperty(e, :sqlstate)
        String(getproperty(e, :sqlstate))
    else
        ""
    end
    msg = sprint(showerror, e)
    if code == "40001" || occursin("40001", msg) || occursin("could not serialize access", msg)
        throw(Recall.OccConflictError(snapshot_ver, cur_ver))
    elseif code == "23505" || occursin("23505", msg) || occursin("duplicate key value violates unique constraint", msg)
        throw(Recall.RecallError(:unique_violation, msg; status = 409))
    elseif code == "23503" || occursin("23503", msg) || occursin("violates foreign key constraint", msg)
        throw(Recall.RecallError(:foreign_key_violation, msg; status = 409))
    elseif code == "23502" || code == "23514" || occursin("violates not-null constraint", msg) || occursin("violates check constraint", msg)
        throw(Recall.RecallError(:constraint_violation, msg; status = 400))
    end
    rethrow(e)
end

function _pg_row_to_dict(td::Recall.TableDef, row)::Dict{String, Any}
    d = Dict{String, Any}()
    for col in td.columns
        v = getproperty(row, col.name)
        d[String(col.name)] = v === missing ? nothing : v
    end
    return d
end

function _pg_bind_val(v)
    return v === nothing ? missing : v
end

function _pg_placeholder(col::Recall.ColumnDef, idx::Int)::String
    return col.type_tag == "json" ? "\$$idx::jsonb" : "\$$idx"
end

function Recall.postgres_backend(
    dsn::AbstractString,
    schema::Recall.Schema;
    pool_size::Int = 8,
)::PostgresBackend
    pool = Postgres.ConnectionPool(String(dsn); limit = pool_size)
    Postgres.with_connection(pool) do conn
        DBInterface.execute(conn, """
            CREATE TABLE IF NOT EXISTS _recall_meta (
                key TEXT PRIMARY KEY,
                val TEXT NOT NULL
            );
        """)
        DBInterface.execute(conn, "INSERT INTO _recall_meta (key, val) VALUES ('commit_ver', '0') ON CONFLICT (key) DO NOTHING;")
        DBInterface.execute(conn, "INSERT INTO _recall_meta (key, val) VALUES ('min_retained_seq', '0') ON CONFLICT (key) DO NOTHING;")
        DBInterface.execute(conn, """
            CREATE TABLE IF NOT EXISTS _recall_changelog (
                id BIGSERIAL PRIMARY KEY,
                seq BIGINT NOT NULL,
                table_name TEXT NOT NULL,
                row_id TEXT NOT NULL,
                pre_json JSONB,
                post_json JSONB
            );
        """)
        DBInterface.execute(conn, "CREATE INDEX IF NOT EXISTS idx_recall_changelog_seq ON _recall_changelog (seq);")
        mp = Recall.plan(schema)
        for stmt in Recall.compile_migration_sql(mp, :postgres)
            DBInterface.execute(conn, stmt)
        end
    end
    return PostgresBackend(pool, String(dsn))
end

function Recall.backend_version(b::PostgresBackend)::Int64
    return _pg_with_conn(b) do conn
        q = DBInterface.execute(conn, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'")
        for row in q
            return parse(Int64, String(row.val))
        end
        return Int64(0)
    end
end

function Recall.backend_with_snapshot(f::Function, b::PostgresBackend)
    return Postgres.with_connection(b.pool) do conn
        DBInterface.execute(conn, "BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;")
        prev = get(task_local_storage(), _PG_SNAPSHOT_CONN_KEY, nothing)
        task_local_storage(_PG_SNAPSHOT_CONN_KEY, (b, conn))
        try
            ver = Int64(0)
            for row in DBInterface.execute(conn, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'")
                ver = parse(Int64, String(row.val))
                break
            end
            res = f(ver)
            DBInterface.execute(conn, "COMMIT;")
            return res
        catch e
            try DBInterface.execute(conn, "ROLLBACK;") catch end
            rethrow(e)
        finally
            if prev === nothing
                delete!(task_local_storage(), _PG_SNAPSHOT_CONN_KEY)
            else
                task_local_storage(_PG_SNAPSHOT_CONN_KEY, prev)
            end
        end
    end
end

function Recall.backend_get(b::PostgresBackend, td::Recall.TableDef, id::String)::Union{Nothing, Dict{String, Any}}
    return _pg_with_conn(b) do conn
        q = DBInterface.execute(conn, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = \$1 LIMIT 1", (id,))
        for row in q
            return _pg_row_to_dict(td, row)
        end
        return nothing
    end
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
            push!(where_clauses, "\"$cname\" = \$$pidx")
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
    return _pg_with_conn(b) do conn
        out = Dict{String, Any}[]
        for row in DBInterface.execute(conn, sql, Tuple(params))
            push!(out, _pg_row_to_dict(td, row))
        end
        out
    end
end

function Recall.backend_commit_occ(
    b::PostgresBackend,
    schema::Recall.Schema,
    snapshot_ver::Int64,
    read_set::Recall.ReadSet,
    write_set::Recall.WriteSet,
)::Tuple{Int64, Vector{Recall.ChangeRecord}}
    return Postgres.with_connection(b.pool) do conn
        cur_ver = Int64(0)
        DBInterface.execute(conn, "BEGIN ISOLATION LEVEL SERIALIZABLE;")
        try
            for row in DBInterface.execute(conn, "SELECT val FROM _recall_meta WHERE key = 'commit_ver' FOR UPDATE")
                cur_ver = parse(Int64, String(row.val))
                break
            end
            min_retained = Int64(0)
            for row in DBInterface.execute(conn, "SELECT val FROM _recall_meta WHERE key = 'min_retained_seq'")
                min_retained = parse(Int64, String(row.val))
                break
            end
            if cur_ver > snapshot_ver && !isempty(read_set.entries)
                if snapshot_ver < min_retained
                    DBInterface.execute(conn, "ROLLBACK;")
                    throw(Recall.OccConflictError(snapshot_ver, cur_ver))
                end
                q_cl = DBInterface.execute(
                    conn,
                    "SELECT seq, table_name, row_id, pre_json::text AS pre_json, post_json::text AS post_json FROM _recall_changelog WHERE seq > \$1",
                    (snapshot_ver,),
                )
                for ch_row in q_cl
                    pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
                    post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
                    ch = Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post)
                    if Recall.change_overlaps_read_set(ch, schema, read_set)
                        DBInterface.execute(conn, "ROLLBACK;")
                        throw(Recall.OccConflictError(snapshot_ver, cur_ver))
                    end
                end
            end
            if isempty(write_set.ops)
                DBInterface.execute(conn, "COMMIT;")
                return (cur_ver, Recall.ChangeRecord[])
            end
            next_ver = cur_ver + Int64(1)
            changes = Recall.ChangeRecord[]
            for op in write_set.ops
                td = schema[op.table]
                col_by_name = Dict{String, Recall.ColumnDef}(String(c.name) => c for c in td.columns)
                pre = nothing
                for r in DBInterface.execute(conn, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = \$1 LIMIT 1", (op.id,))
                    pre = _pg_row_to_dict(td, r)
                    break
                end
                if op.kind === :insert || op.kind === :replace
                    cols = td.columns
                    col_list = join(["\"$(String(c.name))\"" for c in cols], ", ")
                    ph = join([_pg_placeholder(c, i) for (i, c) in enumerate(cols)], ", ")
                    vals = Tuple(_pg_bind_val(Base.get(op.data, String(c.name), nothing)) for c in cols)
                    sql_ins = if op.kind === :insert
                        "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($ph)"
                    else
                        non_id = [String(c.name) for c in cols if c.name !== :id]
                        if isempty(non_id)
                            "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($ph) ON CONFLICT (\"id\") DO NOTHING"
                        else
                            up_sets = join(["\"$c\" = EXCLUDED.\"$c\"" for c in non_id], ", ")
                            "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($ph) ON CONFLICT (\"id\") DO UPDATE SET $up_sets"
                        end
                    end
                    DBInterface.execute(conn, sql_ins, vals)
                    post = copy(op.data)
                    push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
                elseif op.kind === :patch
                    pre === nothing && throw(Recall.RecallError(:not_found, "Row $(op.id) not found in $(td.name)"; status = 404))
                    ks = sort(collect(keys(op.data)))
                    isempty(ks) && continue
                    sets = join(["\"$k\" = $(_pg_placeholder(col_by_name[k], i))" for (i, k) in enumerate(ks)], ", ")
                    vals = Tuple(Any[_pg_bind_val(op.data[k]) for k in ks]..., op.id)
                    DBInterface.execute(conn, "UPDATE \"$(td.name)\" SET $sets WHERE \"id\" = \$$(length(ks) + 1)", vals)
                    post = copy(pre)
                    for (k, v) in op.data; post[k] = v; end
                    push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
                elseif op.kind === :delete
                    DBInterface.execute(conn, "DELETE FROM \"$(td.name)\" WHERE \"id\" = \$1", (op.id,))
                    pre !== nothing && push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, nothing))
                end
            end
            for ch in changes
                DBInterface.execute(
                    conn,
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
            DBInterface.execute(conn, "UPDATE _recall_meta SET val = \$1 WHERE key = 'commit_ver'", (string(next_ver),))
            DBInterface.execute(conn, "COMMIT;")
            return (next_ver, changes)
        catch e
            try DBInterface.execute(conn, "ROLLBACK;") catch end
            e isa Recall.RecallError && rethrow(e)
            e isa Recall.OccConflictError && rethrow(e)
            _map_pg_error(e, snapshot_ver, cur_ver)
        end
    end
end

function Recall.backend_changes_since(b::PostgresBackend, since_ver::Int64)::Vector{Recall.ChangeRecord}
    return _pg_with_conn(b) do conn
        out = Recall.ChangeRecord[]
        q = DBInterface.execute(
            conn,
            "SELECT seq, table_name, row_id, pre_json::text AS pre_json, post_json::text AS post_json FROM _recall_changelog WHERE seq > \$1 ORDER BY id ASC",
            (since_ver,),
        )
        for ch_row in q
            pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
            post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
            push!(out, Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post))
        end
        out
    end
end

end # module RecallPostgresExt
