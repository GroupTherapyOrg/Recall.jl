module RecallSQLiteExt

using Recall
using SQLite
using JSON

mutable struct SQLiteBackend <: Recall.AbstractRecallBackend
    db::SQLite.DB
    lock::ReentrantLock
end

function _exec_close!(db::SQLite.DB, sql::AbstractString, params = ())
    stmt = SQLite.Stmt(db, sql)
    try
        if isempty(params)
            SQLite.execute(stmt)
        else
            SQLite.execute(stmt, params)
        end
    finally
        SQLite.DBInterface.close!(stmt)
    end
    return nothing
end

function _query_rows(f::Function, db::SQLite.DB, sql::AbstractString, params = ())
    stmt = SQLite.Stmt(db, sql)
    try
        q = isempty(params) ? SQLite.DBInterface.execute(stmt) : SQLite.DBInterface.execute(stmt, params)
        return f(q)
    finally
        SQLite.DBInterface.close!(stmt)
    end
end

function _query_one_val(db::SQLite.DB, sql::AbstractString, col::Symbol, fallback)
    return _query_rows(db, sql) do q
        for row in q
            return getproperty(row, col)
        end
        return fallback
    end
end

function Recall.sqlite_backend(path::AbstractString, schema::Recall.Schema)::SQLiteBackend
    db = SQLite.DB(String(path))
    _exec_close!(db, "PRAGMA foreign_keys = ON;")
    _exec_close!(db, "PRAGMA journal_mode = WAL;")
    _exec_close!(db, "PRAGMA busy_timeout = 5000;")
    _exec_close!(db, """
        CREATE TABLE IF NOT EXISTS _recall_meta (
            key TEXT PRIMARY KEY,
            val TEXT NOT NULL
        ) STRICT;
    """)
    _exec_close!(db, "INSERT OR IGNORE INTO _recall_meta (key, val) VALUES ('commit_ver', '0');")
    _exec_close!(db, """
        CREATE TABLE IF NOT EXISTS _recall_changelog (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            seq INTEGER NOT NULL,
            table_name TEXT NOT NULL,
            row_id TEXT NOT NULL,
            pre_json TEXT,
            post_json TEXT
        ) STRICT;
    """)
    _exec_close!(db, "CREATE INDEX IF NOT EXISTS idx_recall_changelog_seq ON _recall_changelog (seq);")
    mp = Recall.plan(schema)
    for stmt in Recall.compile_migration_sql(mp, :sqlite)
        _exec_close!(db, stmt)
    end
    return SQLiteBackend(db, ReentrantLock())
end

function Recall.backend_with_snapshot(f::Function, b::SQLiteBackend)
    return lock(b.lock) do
        ver = parse(Int64, String(_query_one_val(b.db, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'", :val, "0")))
        return f(ver)
    end
end

function _map_sqlite_error(e)
    msg = sprint(showerror, e)
    if occursin("UNIQUE constraint failed", msg) || occursin("PRIMARY KEY constraint failed", msg)
        throw(Recall.RecallError(:unique_violation, msg; status = 409))
    elseif occursin("FOREIGN KEY constraint failed", msg)
        throw(Recall.RecallError(:foreign_key_violation, msg; status = 409))
    elseif occursin("NOT NULL constraint failed", msg) || occursin("CHECK constraint failed", msg)
        throw(Recall.RecallError(:constraint_violation, msg; status = 400))
    end
    rethrow(e)
end

function Recall.backend_version(b::SQLiteBackend)::Int64
    return lock(b.lock) do
        v = _query_one_val(b.db, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'", :val, "0")
        return parse(Int64, String(v))
    end
end

function _sqlite_row_to_dict(td::Recall.TableDef, row)::Dict{String, Any}
    d = Dict{String, Any}()
    for col in td.columns
        v = getproperty(row, col.name)
        d[String(col.name)] = v === missing ? nothing : v
    end
    return d
end

function Recall.backend_get(b::SQLiteBackend, td::Recall.TableDef, id::String)::Union{Nothing, Dict{String, Any}}
    return lock(b.lock) do
        return _query_rows(b.db, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = ? LIMIT 1", (id,)) do q
            for row in q
                return _sqlite_row_to_dict(td, row)
            end
            return nothing
        end
    end
end

function Recall.backend_query(
    b::SQLiteBackend,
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
    for (i, v) in enumerate(eq_vals)
        cname = String(ix.columns[i])
        if v === nothing
            push!(where_clauses, "\"$cname\" IS NULL")
        else
            push!(where_clauses, "\"$cname\" = ?")
            push!(params, v)
        end
    end
    if rlo !== nothing || rhi !== nothing
        rcol = String(ix.columns[length(eq_vals) + 1])
        if rlo !== nothing
            push!(where_clauses, "\"$rcol\" >= ?")
            push!(params, rlo)
        end
        if rhi !== nothing
            push!(where_clauses, "\"$rcol\" < ?")
            push!(params, rhi)
        end
    end
    wsql = isempty(where_clauses) ? "" : " WHERE " * join(where_clauses, " AND ")
    dir = order === :desc ? "DESC" : "ASC"
    osql = " ORDER BY " * join(["\"$(String(c))\" $dir" for c in ix.columns], ", ") * ", \"id\" $dir"
    sql = "SELECT * FROM \"$(td.name)\"$wsql$osql LIMIT ?"
    push!(params, limit)
    return lock(b.lock) do
        out = Dict{String, Any}[]
        _query_rows(b.db, sql, Tuple(params)) do q
            for row in q
                push!(out, _sqlite_row_to_dict(td, row))
            end
        end
        out
    end
end

function Recall.backend_commit_occ(
    b::SQLiteBackend,
    schema::Recall.Schema,
    snapshot_ver::Int64,
    read_set::Recall.ReadSet,
    write_set::Recall.WriteSet,
)::Tuple{Int64, Vector{Recall.ChangeRecord}}
    return lock(b.lock) do
        _exec_close!(b.db, "BEGIN IMMEDIATE;")
        try
            cur_ver = parse(Int64, String(_query_one_val(b.db, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'", :val, "0")))
            if cur_ver > snapshot_ver && !isempty(read_set.entries)
                conflict = _query_rows(b.db, "SELECT seq, table_name, row_id, pre_json, post_json FROM _recall_changelog WHERE seq > ?", (snapshot_ver,)) do q_cl
                    for ch_row in q_cl
                        pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
                        post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
                        ch = Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post)
                        if Recall.change_overlaps_read_set(ch, schema, read_set)
                            return true
                        end
                    end
                    return false
                end
                if conflict
                    _exec_close!(b.db, "ROLLBACK;")
                    throw(Recall.OccConflictError(snapshot_ver, cur_ver))
                end
            end
            if isempty(write_set.ops)
                _exec_close!(b.db, "COMMIT;")
                return (cur_ver, Recall.ChangeRecord[])
            end
            next_ver = cur_ver + Int64(1)
            changes = Recall.ChangeRecord[]
            for op in write_set.ops
                td = schema[op.table]
                pre = _query_rows(b.db, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = ? LIMIT 1", (op.id,)) do q_pre
                    for r in q_pre
                        return _sqlite_row_to_dict(td, r)
                    end
                    return nothing
                end
                if op.kind === :insert || op.kind === :replace
                    cols = [String(c.name) for c in td.columns]
                    placeholders = join(fill("?", length(cols)), ", ")
                    col_list = join(["\"$c\"" for c in cols], ", ")
                    vals = Tuple(Base.get(op.data, c, nothing) === nothing ? missing : op.data[c] for c in cols)
                    sql_ins = if op.kind === :insert
                        "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($placeholders)"
                    else
                        non_id = [c for c in cols if c != "id"]
                        if isempty(non_id)
                            "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($placeholders) ON CONFLICT(\"id\") DO NOTHING"
                        else
                            up_sets = join(["\"$c\" = excluded.\"$c\"" for c in non_id], ", ")
                            "INSERT INTO \"$(td.name)\" ($col_list) VALUES ($placeholders) ON CONFLICT(\"id\") DO UPDATE SET $up_sets"
                        end
                    end
                    _exec_close!(b.db, sql_ins, vals)
                    post = copy(op.data)
                    push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
                elseif op.kind === :patch
                    pre === nothing && throw(Recall.RecallError(:not_found, "Row $(op.id) not found in $(td.name)"; status = 404))
                    ks = sort(collect(keys(op.data)))
                    sets = join(["\"$k\" = ?" for k in ks], ", ")
                    vals = Tuple(Any[op.data[k] === nothing ? missing : op.data[k] for k in ks]..., op.id)
                    _exec_close!(b.db, "UPDATE \"$(td.name)\" SET $sets WHERE \"id\" = ?", vals)
                    post = copy(pre)
                    for (k, v) in op.data; post[k] = v; end
                    push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
                elseif op.kind === :delete
                    _exec_close!(b.db, "DELETE FROM \"$(td.name)\" WHERE \"id\" = ?", (op.id,))
                    pre !== nothing && push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, nothing))
                end
            end
            for ch in changes
                _exec_close!(
                    b.db,
                    "INSERT INTO _recall_changelog (seq, table_name, row_id, pre_json, post_json) VALUES (?, ?, ?, ?, ?)",
                    (
                        ch.seq,
                        ch.table,
                        ch.id,
                        ch.pre_row === nothing ? missing : JSON.json(ch.pre_row),
                        ch.post_row === nothing ? missing : JSON.json(ch.post_row),
                    ),
                )
            end
            _exec_close!(b.db, "UPDATE _recall_meta SET val = ? WHERE key = 'commit_ver'", (string(next_ver),))
            _exec_close!(b.db, "COMMIT;")
            return (next_ver, changes)
        catch e
            try _exec_close!(b.db, "ROLLBACK;") catch end
            e isa Recall.RecallError && rethrow(e)
            e isa Recall.OccConflictError && rethrow(e)
            _map_sqlite_error(e)
        end
    end
end

function Recall.backend_changes_since(b::SQLiteBackend, since_ver::Int64)::Vector{Recall.ChangeRecord}
    return lock(b.lock) do
        out = Recall.ChangeRecord[]
        _query_rows(b.db, "SELECT seq, table_name, row_id, pre_json, post_json FROM _recall_changelog WHERE seq > ? ORDER BY id ASC", (since_ver,)) do q
            for ch_row in q
                pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
                post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
                push!(out, Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post))
            end
        end
        out
    end
end

end # module RecallSQLiteExt
