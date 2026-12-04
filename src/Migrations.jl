# Migrations.jl — Drizzle-Kit snapshot-diff + Convex Expand/Backfill/Contract IR
#
# Never uploads raw SQL from untrusted CI: emits Declarative Migration IR
# (`NNNN_<name>.ir.json`) compiled server-side to dialect-specific SQLite/Postgres DDL.

struct MigrationOp
    kind::Symbol              # :create_table | :drop_table | :add_column | :drop_column | :create_index | :drop_index
    safety::Symbol            # :safe_expand | :staged_backfill | :destructive
    table::String
    payload::Dict{String, Any}
    reason::String
end

struct MigrationPlan
    from_sha256::String
    to_sha256::String
    ops::Vector{MigrationOp}
    safety::Symbol            # highest severity: :none | :safe_expand | :staged_backfill | :destructive
    warnings::Vector{String}
end

"""
    plan(schema::Schema; prev_snapshot = nothing) -> MigrationPlan

Diff `schema` against `prev_snapshot` (`Dict` from `NNNN_snapshot.json`, or `nothing`
for initial baseline) and classify every operation as `:safe_expand`, `:staged_backfill`,
or `:destructive`.
"""
function _toposort_tables(table_names::Vector{String}, tables_map::Dict{String, Any})::Vector{String}
    name_set = Set{String}(table_names)
    deps = Dict{String, Set{String}}()
    for tname in table_names
        d = Set{String}()
        t = tables_map[tname]
        for col in Base.get(t, "columns", Any[])
            fk = Base.get(col, "fk_table", nothing)
            if fk isa AbstractString && fk != tname && (String(fk) in name_set)
                push!(d, String(fk))
            end
        end
        deps[tname] = d
    end
    ordered = String[]
    remaining = Set{String}(table_names)
    while !isempty(remaining)
        ready = sort!([t for t in remaining if all(dep -> !(dep in remaining), deps[t])])
        if isempty(ready)
            # Break FK cycle deterministically by alphabetical order
            ready = String[minimum(remaining)]
        end
        for t in ready
            push!(ordered, t)
            delete!(remaining, t)
        end
    end
    return ordered
end

function _validate_default_sql(def::AbstractString, type_tag::AbstractString)::String
    s = strip(String(def))
    isempty(s) && throw(RecallError(:invalid_default_sql, "Empty default_sql for column type `$type_tag`"))
    if uppercase(s) == "NULL"
        return "NULL"
    end
    if type_tag == "bool"
        s in ("0", "1", "TRUE", "FALSE", "true", "false") && return (s in ("1", "TRUE", "true") ? "1" : "0")
        throw(RecallError(:invalid_default_sql, "Invalid boolean default_sql: `$s`"))
    elseif type_tag in ("i32", "i64", "epoch_ms", "enum")
        occursin(r"^-?[0-9]{1,19}$", s) && return s
        throw(RecallError(:invalid_default_sql, "Invalid integer default_sql: `$s`"))
    elseif type_tag == "f64"
        occursin(r"^-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$", s) && return s
        throw(RecallError(:invalid_default_sql, "Invalid float default_sql: `$s`"))
    elseif type_tag in ("str", "id", "json")
        occursin(r"^'(?:''|[^'])*'$", s) && return s
        throw(RecallError(:invalid_default_sql, "Invalid string literal default_sql: `$s`"))
    end
    throw(RecallError(:invalid_default_sql, "Unsupported default_sql for column type `$type_tag`"))
end

function plan(schema::Schema; prev_snapshot::Union{Nothing, AbstractDict} = nothing)::MigrationPlan
    curr = schema_to_dict(schema)
    to_sha = bytes2hex(SHA.sha256(_canonical_json(curr)))
    prev = prev_snapshot === nothing ? Dict{String, Any}("version" => 1, "tables" => Any[]) : prev_snapshot
    from_sha = bytes2hex(SHA.sha256(_canonical_json(prev)))

    prev_tables = Dict{String, Any}(t["name"] => t for t in Base.get(prev, "tables", Any[]))
    curr_tables = Dict{String, Any}(t["name"] => t for t in Base.get(curr, "tables", Any[]))

    ops = MigrationOp[]
    warnings = String[]

    # 1. Created tables (topologically sorted so FK parents exist before children)
    new_table_names = [t for t in keys(curr_tables) if !haskey(prev_tables, t)]
    for tname in _toposort_tables(new_table_names, curr_tables)
        ct = curr_tables[tname]
        push!(ops, MigrationOp(:create_table, :safe_expand, tname, Dict{String, Any}("table" => ct), "Create table `$tname`"))
        for ix in ct["indexes"]
            push!(ops, MigrationOp(:create_index, :safe_expand, tname, Dict{String, Any}("index" => ix), "Create index `$(ix["name"])` on `$tname`"))
        end
    end

    # 2. Altered existing tables
    for tname in sort(collect(keys(curr_tables)))
        haskey(prev_tables, tname) || continue
        ct = curr_tables[tname]
        pt = prev_tables[tname]
        pcols = Dict{String, Any}(c["name"] => c for c in pt["columns"])
        ccols = Dict{String, Any}(c["name"] => c for c in ct["columns"])

        # Added / modified columns
        for col in ct["columns"]
            cname = col["name"]
            if !haskey(pcols, cname)
                if col["nullable"] || (col["has_default"] && col["default_sql"] !== nothing)
                    push!(ops, MigrationOp(:add_column, :safe_expand, tname, Dict{String, Any}("column" => col), "Add column `$tname.$cname` (O(1) instant expand)"))
                else
                    push!(ops, MigrationOp(:add_column, :staged_backfill, tname, Dict{String, Any}("column" => col), "Add non-null column `$tname.$cname` without constant default (requires staged Expand→Backfill→Contract)"))
                end
            else
                pcol = pcols[cname]
                if pcol["type"] != col["type"]
                    push!(ops, MigrationOp(:alter_column_type, :staged_backfill, tname, Dict{String, Any}("from" => pcol, "to" => col), "Change type of `$tname.$cname` ($(pcol["type"]) → $(col["type"]))"))
                elseif pcol["nullable"] && !col["nullable"]
                    push!(ops, MigrationOp(:tighten_not_null, :staged_backfill, tname, Dict{String, Any}("column" => col), "Tighten `$tname.$cname` to NOT NULL (requires null-check/backfill before contract)"))
                end
            end
        end

        # Dropped columns
        for col in pt["columns"]
            cname = col["name"]
            if !haskey(ccols, cname)
                push!(ops, MigrationOp(:drop_column, :destructive, tname, Dict{String, Any}("column" => cname), "Drop column `$tname.$cname` (destructive)"))
            end
        end

        # Indexes
        pidxs = Dict{String, Any}(ix["name"] => ix for ix in pt["indexes"])
        cidxs = Dict{String, Any}(ix["name"] => ix for ix in ct["indexes"])
        for ix in ct["indexes"]
            ixn = ix["name"]
            if !haskey(pidxs, ixn) || pidxs[ixn] != ix
                haskey(pidxs, ixn) && push!(ops, MigrationOp(:drop_index, :safe_expand, tname, Dict{String, Any}("index" => ixn), "Replace index `$ixn` on `$tname`"))
                push!(ops, MigrationOp(:create_index, :safe_expand, tname, Dict{String, Any}("index" => ix), "Create index `$ixn` on `$tname`"))
            end
        end
        for ix in pt["indexes"]
            ixn = ix["name"]
            if !haskey(cidxs, ixn)
                push!(ops, MigrationOp(:drop_index, :safe_expand, tname, Dict{String, Any}("index" => ixn), "Drop index `$ixn` on `$tname`"))
            end
        end
    end

    # 2. Dropped tables
    for tname in sort(collect(keys(prev_tables)))
        if !haskey(curr_tables, tname)
            push!(ops, MigrationOp(:drop_table, :destructive, tname, Dict{String, Any}("table" => tname), "Drop table `$tname` (destructive)"))
        end
    end

    # 3. Free-tier structural quota warnings
    if length(schema.tables) > 10
        push!(warnings, "Schema has $(length(schema.tables)) tables (Free tier cap is 10; Pro tier supports unlimited tables).")
    end
    for td in schema.tables
        if length(td.indexes) > 3
            push!(warnings, "Table `$(td.name)` has $(length(td.indexes)) secondary indexes (Free tier cap is 3).")
        end
    end

    sev = :none
    for op in ops
        if op.safety === :destructive
            sev = :destructive
        elseif op.safety === :staged_backfill && sev !== :destructive
            sev = :staged_backfill
        elseif op.safety === :safe_expand && sev === :none
            sev = :safe_expand
        end
    end

    return MigrationPlan(from_sha, to_sha, ops, sev, warnings)
end

function _col_sql_type(type_tag::AbstractString, dialect::Symbol)::String
    if dialect === :sqlite
        type_tag in ("id", "str", "json") && return "TEXT"
        type_tag in ("epoch_ms", "i32", "i64", "bool", "enum") && return "INTEGER"
        type_tag == "f64" && return "REAL"
        type_tag == "bytes" && return "BLOB"
    elseif dialect === :postgres
        type_tag in ("id", "str") && return "TEXT"
        type_tag == "epoch_ms" && return "TIMESTAMPTZ"
        type_tag in ("i32", "enum") && return "INTEGER"
        type_tag == "i64" && return "BIGINT"
        type_tag == "f64" && return "DOUBLE PRECISION"
        type_tag == "bool" && return "BOOLEAN"
        type_tag == "json" && return "JSONB"
        type_tag == "bytes" && return "BYTEA"
    end
    throw(ArgumentError("Unsupported column type `$type_tag` for dialect `$dialect`"))
end

function _col_ddl(col::AbstractDict, dialect::Symbol)::String
    cname = _validate_ident(col["name"], "column")
    sql_t = _col_sql_type(col["type"], dialect)
    parts = String["\"$cname\" $sql_t"]
    if cname == "id"
        push!(parts, "PRIMARY KEY")
    elseif !col["nullable"]
        push!(parts, "NOT NULL")
    end
    if col["type"] == "bool" && dialect === :sqlite
        push!(parts, "CHECK (\"$cname\" IN (0, 1))")
    end
    if Base.get(col, "default_sql", nothing) !== nothing
        raw_def = col["default_sql"]
        raw_def isa AbstractString || throw(RecallError(:invalid_default_sql, "default_sql must be a String"))
        def = _validate_default_sql(raw_def, String(col["type"]))
        if col["type"] == "bool" && dialect === :postgres && def != "NULL"
            def = def == "1" ? "TRUE" : "FALSE"
        end
        push!(parts, "DEFAULT $def")
    end
    fk = Base.get(col, "fk_table", nothing)
    if fk !== nothing && cname != "id"
        fk_safe = _validate_ident(fk, "table")
        push!(parts, "REFERENCES \"$fk_safe\"(\"id\")")
    end
    return join(parts, " ")
end

"""
    compile_migration_sql(mp::MigrationPlan, dialect::Symbol; allow_destructive = false) -> Vector{String}

Compile a verified `MigrationPlan` into dialect-safe DDL statements (`:sqlite` with `STRICT`
tables & O(1) `BEFORE` validation triggers, or `:postgres` with zero-downtime constraints).
"""
function compile_migration_sql(mp::MigrationPlan, dialect::Symbol; allow_destructive::Bool = false)::Vector{String}
    if mp.safety === :destructive && !allow_destructive
        throw(RecallError(:destructive_migration_blocked, "Migration contains destructive operations; pass `allow_destructive = true` after verifying zero query references"))
    end
    stmts = String[]
    for op in mp.ops
        tname = _validate_ident(op.table, "table")
        if op.kind === :create_table
            t = op.payload["table"]
            cols = join([_col_ddl(c, dialect) for c in t["columns"]], ", ")
            suffix = dialect === :sqlite ? " STRICT" : ""
            push!(stmts, "CREATE TABLE IF NOT EXISTS \"$tname\" ($cols)$suffix;")
        elseif op.kind === :add_column
            col = op.payload["column"]
            push!(stmts, "ALTER TABLE \"$tname\" ADD COLUMN $(_col_ddl(col, dialect));")
        elseif op.kind === :tighten_not_null
            col = op.payload["column"]
            cname = _validate_ident(col["name"], "column")
            if dialect === :sqlite
                # O(1) BEFORE INSERT/UPDATE validation trigger — zero 12-step table rebuild write bombs!
                push!(stmts, "CREATE TRIGGER IF NOT EXISTS \"_recall_nn_$(tname)_$(cname)_ins\" BEFORE INSERT ON \"$tname\" FOR EACH ROW WHEN NEW.\"$cname\" IS NULL BEGIN SELECT RAISE(ABORT, 'NOT NULL constraint failed: $(tname).$(cname)'); END;")
                push!(stmts, "CREATE TRIGGER IF NOT EXISTS \"_recall_nn_$(tname)_$(cname)_upd\" BEFORE UPDATE ON \"$tname\" FOR EACH ROW WHEN NEW.\"$cname\" IS NULL BEGIN SELECT RAISE(ABORT, 'NOT NULL constraint failed: $(tname).$(cname)'); END;")
            else
                push!(stmts, "ALTER TABLE \"$tname\" ADD CONSTRAINT \"$(tname)_$(cname)_nn\" CHECK (\"$cname\" IS NOT NULL) NOT VALID;")
                push!(stmts, "ALTER TABLE \"$tname\" VALIDATE CONSTRAINT \"$(tname)_$(cname)_nn\";")
                push!(stmts, "ALTER TABLE \"$tname\" ALTER COLUMN \"$cname\" SET NOT NULL;")
                push!(stmts, "ALTER TABLE \"$tname\" DROP CONSTRAINT \"$(tname)_$(cname)_nn\";")
            end
        elseif op.kind === :create_index
            ix = op.payload["index"]
            ixn = _validate_ident(ix["name"], "index")
            uniq = ix["unique"] ? "UNIQUE " : ""
            cols = join(["\"$(_validate_ident(c, "column"))\"" for c in ix["columns"]], ", ")
            push!(stmts, "CREATE $(uniq)INDEX IF NOT EXISTS \"idx_$(tname)_$(ixn)\" ON \"$tname\" ($cols);")
        elseif op.kind === :drop_index
            ixn = _validate_ident(op.payload["index"], "index")
            push!(stmts, "DROP INDEX IF EXISTS \"idx_$(tname)_$(ixn)\";")
        elseif op.kind === :alter_column_type
            from_col = Base.get(op.payload, "from", Dict{String, Any}())
            to_col = Base.get(op.payload, "to", Dict{String, Any}())
            cname = Base.get(to_col, "name", Base.get(from_col, "name", "unknown"))
            throw(RecallError(
                :unsupported_migration_op,
                "Column type change on `$tname.$cname` ($(Base.get(from_col, "type", "?")) -> $(Base.get(to_col, "type", "?"))) requires an explicit Expand -> Backfill -> Contract migration",
            ))
        elseif op.kind === :drop_column
            cname = _validate_ident(op.payload["column"], "column")
            push!(stmts, "ALTER TABLE \"$tname\" DROP COLUMN \"$cname\";")
        elseif op.kind === :drop_table
            push!(stmts, "DROP TABLE IF EXISTS \"$tname\";")
        end
    end
    return stmts
end

"""
    write_migration!(dir, schema, name; allow_destructive = false) -> Dict{String, Any}

Write Drizzle-Kit-style snapshot lineage (`meta/_journal.json`, `NNNN_snapshot.json`,
and declarative `NNNN_<name>.ir.json`) to `dir`.
"""
function write_migration!(
    dir::AbstractString,
    schema::Schema,
    name::AbstractString;
    allow_destructive::Bool = false,
)::Dict{String, Any}
    meta_dir = joinpath(dir, "meta")
    mkpath(meta_dir)
    journal_path = joinpath(meta_dir, "_journal.json")
    journal = isfile(journal_path) ? JSON.parsefile(journal_path) : Dict{String, Any}("version" => 1, "entries" => Any[])
    entries = journal["entries"]

    prev_snap = if !isempty(entries)
        last_snap = joinpath(meta_dir, entries[end]["snapshot"])
        isfile(last_snap) ? JSON.parsefile(last_snap) : nothing
    else
        nothing
    end

    mp = plan(schema; prev_snapshot = prev_snap)
    isempty(mp.ops) && return Dict{String, Any}("created" => false, "reason" => "no_changes", "schema_sha256" => mp.to_sha256)
    if mp.safety === :destructive && !allow_destructive
        throw(RecallError(:destructive_migration_blocked, "Refusing to generate destructive migration without `allow_destructive = true`"))
    end

    idx = length(entries) + 1
    tag = lpad(string(idx), 4, '0')
    safe_name = replace(lowercase(String(name)), r"[^a-z0-9_]+" => "_")
    snap_file = "$(tag)_snapshot.json"
    ir_file = "$(tag)_$(safe_name).ir.json"

    curr_snap = schema_to_dict(schema)
    ir_doc = Dict{String, Any}(
        "version" => idx,
        "tag" => "$(tag)_$(safe_name)",
        "from_sha256" => mp.from_sha256,
        "to_sha256" => mp.to_sha256,
        "safety" => String(mp.safety),
        "ops" => [
            Dict{String, Any}(
                "kind" => String(op.kind),
                "safety" => String(op.safety),
                "table" => op.table,
                "payload" => op.payload,
                "reason" => op.reason,
            )
            for op in mp.ops
        ],
    )
    ir_str = JSON.json(ir_doc)
    checksum = bytes2hex(SHA.sha256(ir_str))

    write(joinpath(meta_dir, snap_file), JSON.json(curr_snap))
    write(joinpath(dir, ir_file), ir_str)
    push!(entries, Dict{String, Any}(
        "idx" => idx,
        "tag" => "$(tag)_$(safe_name)",
        "snapshot" => snap_file,
        "ir" => ir_file,
        "checksum" => checksum,
        "safety" => String(mp.safety),
        "created_at_ms" => now_utc_ms().ms,
    ))
    write(journal_path, JSON.json(journal))
    return Dict{String, Any}(
        "created" => true,
        "idx" => idx,
        "tag" => "$(tag)_$(safe_name)",
        "ir_file" => joinpath(dir, ir_file),
        "checksum" => checksum,
        "safety" => String(mp.safety),
        "warnings" => mp.warnings,
    )
end

"""
    verify(schema::Schema; target = :edge) -> Dict{String, Any}

Validate schema invariants & edge/pro limits before deploy. Returns machine-readable
diagnostics for humans and coding agents.
"""
function verify(schema::Schema; target::Symbol = :edge)::Dict{String, Any}
    diags = Dict{String, Any}[]
    for td in schema.tables
        for ix in td.indexes
            for c in ix.columns
                any(col -> col.name === c, td.columns) || push!(diags, Dict{String, Any}(
                    "severity" => "error",
                    "code" => "unknown_index_column",
                    "message" => "Index `$(ix.name)` on table `$(td.name)` references unknown column `$c`",
                ))
            end
        end
        for col in td.columns
            if col.fk_table !== nothing && !haskey(schema.by_name, col.fk_table)
                push!(diags, Dict{String, Any}(
                    "severity" => "error",
                    "code" => "dangling_foreign_key",
                    "message" => "Column `$(td.name).$(col.name)` references unknown table `$(col.fk_table)`",
                ))
            end
        end
        if target === :edge && length(td.indexes) > 3
            push!(diags, Dict{String, Any}(
                "severity" => "error",
                "code" => "edge_index_limit",
                "message" => "Table `$(td.name)` has $(length(td.indexes)) indexes (Free Edge cap is 3)",
            ))
        end
    end
    if target === :edge && length(schema.tables) > 10
        push!(diags, Dict{String, Any}(
            "severity" => "error",
            "code" => "edge_table_limit",
            "message" => "Schema has $(length(schema.tables)) tables (Free Edge cap is 10)",
        ))
    end
    ok = !any(d -> d["severity"] == "error", diags)
    return Dict{String, Any}(
        "ok" => ok,
        "target" => String(target),
        "schema_sha256" => schema_sha256(schema),
        "diagnostics" => diags,
    )
end
