module RecallSQLiteExt

using Recall
using SQLite
using JSON

mutable struct SQLiteBackend <: Recall.AbstractRecallBackend
    db::SQLite.DB
    lock::ReentrantLock
end

function Recall.sqlite_backend(path::AbstractString, schema::Recall.Schema)::SQLiteBackend
    db = SQLite.DB(String(path))
    SQLite.DBInterface.execute(db, "PRAGMA foreign_keys = ON;")
    SQLite.DBInterface.execute(db, "PRAGMA journal_mode = WAL;")
    SQLite.DBInterface.execute(db, "PRAGMA busy_timeout = 5000;")
    SQLite.DBInterface.execute(db, """
        CREATE TABLE IF NOT EXISTS _recall_meta (
            key TEXT PRIMARY KEY,
            val TEXT NOT NULL
        ) STRICT;
    """)
    SQLite.DBInterface.execute(db, "INSERT OR IGNORE INTO _recall_meta (key, val) VALUES ('commit_ver', '0');")
    SQLite.DBInterface.execute(db, """
        CREATE TABLE IF NOT EXISTS _recall_changelog (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            seq INTEGER NOT NULL,
            table_name TEXT NOT NULL,
            row_id TEXT NOT NULL,
            pre_json TEXT,
            post_json TEXT
        ) STRICT;
    """)
    SQLite.DBInterface.execute(db, "CREATE INDEX IF NOT EXISTS idx_recall_changelog_seq ON _recall_changelog (seq);")
    mp = Recall.plan(schema)
    for stmt in Recall.compile_migration_sql(mp, :sqlite)
        SQLite.DBInterface.execute(db, stmt)
    end
    return SQLiteBackend(db, ReentrantLock())
end

function Recall.backend_version(b::SQLiteBackend)::Int64
    return lock(b.lock) do
        for row in SQLite.DBInterface.execute(b.db, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'")
            return parse(Int64, String(row.val))
        end
        return Int64(0)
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
        for row in SQLite.DBInterface.execute(b.db, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = ? LIMIT 1", (id,))
            return _sqlite_row_to_dict(td, row)
        end
        return nothing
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
            push!(where_clauses, "\"$cname\" IS NOT DISTINCT FROM ?")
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
        for row in SQLite.DBInterface.execute(b.db, sql, Tuple(params))
            push!(out, _sqlite_row_to_dict(td, row))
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
        SQLite.DBInterface.execute(b.db, "BEGIN IMMEDIATE;")
        try
            cur_ver = Int64(0)
            for r in SQLite.DBInterface.execute(b.db, "SELECT val FROM _recall_meta WHERE key = 'commit_ver'")
                cur_ver = parse(Int64, String(r.val))
            end
            if cur_ver > snapshot_ver && !isempty(read_set.entries)
                for ch_row in SQLite.DBInterface.execute(b.db, "SELECT seq, table_name, row_id, pre_json, post_json FROM _recall_changelog WHERE seq > ?", (snapshot_ver,))
                    pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
                    post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
                    ch = Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post)
                    if Recall.change_overlaps_read_set(ch, schema, read_set)
                        SQLite.DBInterface.execute(b.db, "ROLLBACK;")
                        throw(Recall.OccConflictError(snapshot_ver, cur_ver))
                    end
                end
            end
            if isempty(write_set.ops)
                SQLite.DBInterface.execute(b.db, "COMMIT;")
                return (cur_ver, Recall.ChangeRecord[])
            end
            next_ver = cur_ver + Int64(1)
            changes = Recall.ChangeRecord[]
            for op in write_set.ops
                td = schema[op.table]
                pre = nothing
                for r in SQLite.DBInterface.execute(b.db, "SELECT * FROM \"$(td.name)\" WHERE \"id\" = ? LIMIT 1", (op.id,))
                    pre = _sqlite_row_to_dict(td, r)
                end
                if op.kind === :insert || op.kind === :replace
                    cols = [String(c.name) for c in td.columns]
                    placeholders = join(fill("?", length(cols)), ", ")
                    col_list = join(["\"$c\"" for c in cols], ", ")
                    verb = op.kind === :insert ? "INSERT" : "INSERT OR REPLACE"
                    vals = Tuple(Base.get(op.data, c, nothing) === nothing ? missing : op.data[c] for c in cols)
                    SQLite.DBInterface.execute(b.db, "$verb INTO \"$(td.name)\" ($col_list) VALUES ($placeholders)", vals)
                    post = copy(op.data)
                    push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
                elseif op.kind === :patch
                    pre === nothing && throw(Recall.RecallError(:not_found, "Row $(op.id) not found in $(td.name)"; status = 404))
                    ks = sort(collect(keys(op.data)))
                    sets = join(["\"$k\" = ?" for k in ks], ", ")
                    vals = Tuple(Any[op.data[k] === nothing ? missing : op.data[k] for k in ks]..., op.id)
                    SQLite.DBInterface.execute(b.db, "UPDATE \"$(td.name)\" SET $sets WHERE \"id\" = ?", vals)
                    post = copy(pre)
                    for (k, v) in op.data; post[k] = v; end
                    push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, post))
                elseif op.kind === :delete
                    SQLite.DBInterface.execute(b.db, "DELETE FROM \"$(td.name)\" WHERE \"id\" = ?", (op.id,))
                    pre !== nothing && push!(changes, Recall.ChangeRecord(next_ver, td.name, op.id, pre, nothing))
                end
            end
            for ch in changes
                SQLite.DBInterface.execute(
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
            SQLite.DBInterface.execute(b.db, "UPDATE _recall_meta SET val = ? WHERE key = 'commit_ver'", (string(next_ver),))
            SQLite.DBInterface.execute(b.db, "COMMIT;")
            return (next_ver, changes)
        catch e
            try SQLite.DBInterface.execute(b.db, "ROLLBACK;") catch end
            rethrow(e)
        end
    end
end

function Recall.backend_changes_since(b::SQLiteBackend, since_ver::Int64)::Vector{Recall.ChangeRecord}
    return lock(b.lock) do
        out = Recall.ChangeRecord[]
        for ch_row in SQLite.DBInterface.execute(b.db, "SELECT seq, table_name, row_id, pre_json, post_json FROM _recall_changelog WHERE seq > ? ORDER BY id ASC", (since_ver,))
            pre = ch_row.pre_json === missing ? nothing : JSON.parse(String(ch_row.pre_json))
            post = ch_row.post_json === missing ? nothing : JSON.parse(String(ch_row.post_json))
            push!(out, Recall.ChangeRecord(Int64(ch_row.seq), String(ch_row.table_name), String(ch_row.row_id), pre, post))
        end
        out
    end
end

end # module RecallSQLiteExt
