# Schema.jl — Declarative pure-Julia table & index schema definitions
#
# Ported from Convex (`defineSchema` / `defineTable`) + Drizzle (SQL-honest columns/indexes).
# Pluto-safe: schemas are composed explicitly via `Recall.Schema(User, Task)` rather
# than relying on a fragile process-global mutable table registry.

const _IDENT_RE = r"^[a-z][a-z0-9_]{0,62}$"
const _RESERVED_PREFIXES = ("_recall_", "sqlite_", "_cf_")

function _validate_ident(name::AbstractString, kind::AbstractString)::String
    s = String(name)
    occursin(_IDENT_RE, s) || throw(ArgumentError("Invalid $kind identifier `$s`: must match `^[a-z][a-z0-9_]{0,62}\$`"))
    for p in _RESERVED_PREFIXES
        startswith(s, p) && throw(ArgumentError("Reserved $kind identifier `$s`: prefix `$p` is reserved by Recall"))
    end
    return s
end

struct ColumnDef
    name::Symbol
    julia_type::Type
    type_tag::String        # "id" | "epoch_ms" | "i32" | "i64" | "f64" | "bool" | "str" | "enum" | "json" | "bytes"
    nullable::Bool
    has_default::Bool
    default_expr::Union{Nothing, String}
    default_fn::Union{Nothing, Function}
    fk_table::Union{Nothing, String}
end

struct IndexDef
    name::Symbol
    columns::Vector{Symbol}
    unique::Bool
end

struct TableDef
    type::DataType
    name::String            # snake_case SQL table name
    columns::Vector{ColumnDef}
    indexes::Vector{IndexDef}
end

struct Schema
    tables::Vector{TableDef}
    by_name::Dict{String, TableDef}
    by_type::Dict{DataType, TableDef}
end

function Schema(types::DataType...)
    tdefs = TableDef[]
    by_name = Dict{String, TableDef}()
    by_type = Dict{DataType, TableDef}()
    for T in types
        td = table_def(T)
        haskey(by_name, td.name) && throw(ArgumentError("Duplicate table name `$(td.name)` in Schema"))
        push!(tdefs, td)
        by_name[td.name] = td
        by_type[T] = td
    end
    return Schema(tdefs, by_name, by_type)
end

Base.haskey(s::Schema, T::DataType) = haskey(s.by_type, T)
Base.haskey(s::Schema, name::AbstractString) = haskey(s.by_name, String(name))
Base.getindex(s::Schema, T::DataType) = s.by_type[T]
Base.getindex(s::Schema, name::AbstractString) = s.by_name[String(name)]

"""Overloaded per `@table struct T` to return its `TableDef` (zero global mutable state!)."""
function table_def(::Type{T}) where {T}
    error("Type $T is not a Recall `@table` struct")
end

function _camel_to_snake(s::AbstractString)::String
    out = IOBuffer()
    for (i, c) in enumerate(s)
        if isuppercase(c)
            i > 1 && write(out, '_')
            write(out, lowercase(c))
        else
            write(out, c)
        end
    end
    return String(take!(out))
end

function _classify_column_type(::Type{T}) where {T}
    nullable = Nothing <: T
    inner = nullable ? Base.nonnothingtype(T) : T
    if inner <: Id
        target = inner.parameters[1]
        fk = target isa DataType ? _camel_to_snake(String(nameof(target))) : nothing
        return ("id", nullable, fk)
    elseif inner === EpochMs
        return ("epoch_ms", nullable, nothing)
    elseif inner === Int32
        return ("i32", nullable, nothing)
    elseif inner === Int64
        return ("i64", nullable, nothing)
    elseif inner === Float64
        return ("f64", nullable, nothing)
    elseif inner === Bool
        return ("bool", nullable, nothing)
    elseif inner === String
        return ("str", nullable, nothing)
    elseif inner <: Enum
        return ("enum", nullable, nothing)
    elseif inner <: JSONValue
        return ("json", nullable, nothing)
    elseif inner === Vector{UInt8}
        return ("bytes", nullable, nothing)
    else
        throw(ArgumentError("Unsupported Recall column type `$T`. Supported: Id{T}, EpochMs, Int32, Int64, Float64, Bool, String, @enum, JSONValue{T}, Vector{UInt8}, or Union{..., Nothing}."))
    end
end

function _extract_index_cols(expr)::Vector{Symbol}
    if expr isa Symbol
        return Symbol[expr]
    elseif expr isa Expr && expr.head === :tuple
        return Symbol[a for a in expr.args if a isa Symbol]
    else
        throw(ArgumentError("Index columns must be a Symbol or tuple of Symbols, got: $expr"))
    end
end

function _format_const_default(val)::Union{Nothing, String}
    val === nothing && return "NULL"
    val isa Bool && return val ? "1" : "0"
    val isa Integer && return string(Int64(val))
    val isa AbstractFloat && return string(check_finite(val))
    val isa AbstractString && return "'" * replace(String(val), "'" => "''") * "'"
    val isa Enum && return string(Int32(val))
    return nothing
end

"""
    @table struct MyTable ... end

Declare a strongly-typed Recall database table with optional default field values,
`@index name (col1, col2)` declarations, and `@unique name (col1,)` constraints.
The first field must be `id::Id{MyTable}`.
"""
macro table(ex)
    ex isa Expr && ex.head === :struct || throw(ArgumentError("@table expects a `struct` definition"))
    is_mut = ex.args[1]
    name_ex = ex.args[2]
    body = ex.args[3]
    tname_sym = name_ex isa Symbol ? name_ex : (name_ex isa Expr && name_ex.head === :<: ? name_ex.args[1] : throw(ArgumentError("Invalid @table struct name")))
    sql_table = _validate_ident(_camel_to_snake(String(tname_sym)), "table")

    struct_fields = Any[]
    col_specs = Any[]
    idx_specs = Any[]

    for stmt in body.args
        stmt isa LineNumberNode && continue
        if stmt isa Expr && stmt.head === :macrocall
            mname = stmt.args[1]
            if mname === Symbol("@index") || mname === Symbol("@unique")
                is_unique = (mname === Symbol("@unique"))
                idx_name = stmt.args[3]
                cols = _extract_index_cols(stmt.args[4])
                _validate_ident(String(idx_name), "index")
                push!(idx_specs, :(Recall.IndexDef($(QuoteNode(idx_name)), $cols, $is_unique)))
                continue
            end
        end
        # Field with default: `x::T = expr`
        if stmt isa Expr && stmt.head === :(=) && stmt.args[1] isa Expr && stmt.args[1].head === :(::)
            decl = stmt.args[1]
            fname = decl.args[1]
            ftype = decl.args[2]
            def_ex = stmt.args[2]
            _validate_ident(String(fname), "column")
            push!(struct_fields, decl)
            push!(col_specs, (fname, ftype, true, def_ex))
        elseif stmt isa Expr && stmt.head === :(::)
            fname = stmt.args[1]
            ftype = stmt.args[2]
            _validate_ident(String(fname), "column")
            push!(struct_fields, stmt)
            push!(col_specs, (fname, ftype, false, nothing))
        else
            throw(ArgumentError("Unsupported expression in @table struct $tname_sym: $stmt"))
        end
    end

    isempty(col_specs) && throw(ArgumentError("@table $tname_sym must have at least an `id::Id{$tname_sym}` column"))
    col_specs[1][1] === :id || throw(ArgumentError("@table $tname_sym first field must be `id::Id{$tname_sym}`"))

    clean_struct = Expr(:struct, is_mut, name_ex, Expr(:block, struct_fields...))

    # Build TableDef constructor expression evaluated in caller's module
    col_def_exprs = Expr[]
    for (fname, ftype, has_def, def_ex) in col_specs
        def_fn_ex = has_def ? :( () -> $(esc(def_ex)) ) : :(nothing)
        def_const_ex = if has_def
            # Evaluate constant default at definition time only for literals/enums; dynamic calls like now_utc_ms() stay runtime-only
            if def_ex isa Expr && def_ex.head === :call
                :(nothing)
            else
                :(Recall._format_const_default($(esc(def_ex))))
            end
        else
            :(nothing)
        end
        push!(col_def_exprs, quote
            let (_tag, _null, _fk) = Recall._classify_column_type($(esc(ftype)))
                _real_fk = $(QuoteNode(fname)) === :id ? nothing : _fk
                Recall.ColumnDef($(QuoteNode(fname)), $(esc(ftype)), _tag, _null, $has_def, $def_const_ex, $def_fn_ex, _real_fk)
            end
        end)
    end

    # Keyword constructor for convenient typed record creation (auto-generates ULID id & defaults!)
    kw_args = Expr[]
    pos_args = Symbol[]
    for (fname, ftype, has_def, def_ex) in col_specs
        push!(pos_args, fname)
        if fname === :id
            push!(kw_args, Expr(:kw, :($(fname)::$(esc(ftype))), :(Recall.new_id($(esc(tname_sym))))))
        elseif has_def
            push!(kw_args, Expr(:kw, :($(fname)::$(esc(ftype))), esc(def_ex)))
        else
            push!(kw_args, :($(fname)::$(esc(ftype))))
        end
    end

    kw_ctor = :(function $(esc(tname_sym))(; $(kw_args...))
        return $(esc(tname_sym))($(pos_args...))
    end)

    return quote
        $(esc(clean_struct))
        $kw_ctor
        const $(esc(Symbol("_RECALL_TABLE_DEF_", tname_sym))) = Recall.TableDef(
            $(esc(tname_sym)),
            $sql_table,
            Recall.ColumnDef[$(col_def_exprs...)],
            Recall.IndexDef[$(idx_specs...)],
        )
        Recall.table_def(::Type{$(esc(tname_sym))}) = $(esc(Symbol("_RECALL_TABLE_DEF_", tname_sym)))
        Recall._is_recall_table(::Type{$(esc(tname_sym))}) = true
        $(esc(tname_sym))
    end
end

"""
    schema_to_dict(schema::Schema) -> Dict{String, Any}

Deterministic JSON-serializable schema representation (Drizzle-style snapshot format).
"""
function schema_to_dict(schema::Schema)::Dict{String, Any}
    tables_out = Dict{String, Any}[]
    for td in sort(schema.tables; by = t -> t.name)
        cols_out = Dict{String, Any}[]
        for c in td.columns
            push!(cols_out, Dict{String, Any}(
                "name" => String(c.name),
                "type" => c.type_tag,
                "nullable" => c.nullable,
                "has_default" => c.has_default,
                "default_sql" => c.default_expr,
                "fk_table" => c.fk_table,
            ))
        end
        idxs_out = Dict{String, Any}[]
        for ix in sort(td.indexes; by = i -> String(i.name))
            push!(idxs_out, Dict{String, Any}(
                "name" => String(ix.name),
                "columns" => [String(c) for c in ix.columns],
                "unique" => ix.unique,
            ))
        end
        push!(tables_out, Dict{String, Any}(
            "name" => td.name,
            "columns" => cols_out,
            "indexes" => idxs_out,
        ))
    end
    return Dict{String, Any}(
        "version" => 1,
        "tables" => tables_out,
    )
end

"""Deterministic canonical JSON (sorted object keys) for stable cross-process hashing."""
function _canonical_json(io::IO, val)
    if val isa AbstractDict
        print(io, '{')
        ks = sort!(collect(keys(val)); by = string)
        for (i, k) in enumerate(ks)
            i > 1 && print(io, ',')
            print(io, JSON.json(String(k)), ':')
            _canonical_json(io, val[k])
        end
        print(io, '}')
    elseif val isa AbstractVector
        print(io, '[')
        for (i, x) in enumerate(val)
            i > 1 && print(io, ',')
            _canonical_json(io, x)
        end
        print(io, ']')
    else
        print(io, JSON.json(val))
    end
    return nothing
end

function _canonical_json(val)::String
    io = IOBuffer()
    _canonical_json(io, val)
    return String(take!(io))
end

schema_json(schema::Schema)::String = _canonical_json(schema_to_dict(schema))
schema_sha256(schema::Schema)::String = bytes2hex(SHA.sha256(schema_json(schema)))
