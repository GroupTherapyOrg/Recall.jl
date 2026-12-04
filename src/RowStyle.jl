# RowStyle.jl — Unified StructUtils.jl row-lifting style across SQLite.jl & Postgres.jl
#
# Normalizes SQLite (`missing`, `Int64` booleans/enums/timestamps, JSON `String`)
# and PostgreSQL (`missing`, native `Bool`, `DateTime`, `JSONB`) into identical
# concrete Julia `@table` structs.

struct RecallRowStyle <: StructUtils.StructStyle end

"""Trait returning `true` only for types declared with `@table struct ...`."""
_is_recall_table(::Type) = false

# Convert raw driver cell values into target Julia field type `T`.
function lift_value(::Type{T}, val) where {T}
    if val === nothing || val === missing
        if Nothing <: T
            return nothing
        end
        throw(RecallError(:null_violation, "Unexpected NULL/missing for non-nullable type $T"; status = 400))
    end
    if Nothing <: T
        inner = Base.nonnothingtype(T)
        return lift_value(inner, val)
    end
    if T === Bool
        val isa Bool && return val
        if val isa Integer
            val == 0 && return false
            val == 1 && return true
            throw(RecallError(:type_mismatch, "Cannot lift integer $val to Bool (expected 0 or 1)"; status = 400))
        end
        if val isa AbstractString
            lv = lowercase(strip(val))
            lv in ("true", "1", "t") && return true
            lv in ("false", "0", "f") && return false
            throw(RecallError(:type_mismatch, "Cannot lift string \"$val\" to Bool"; status = 400))
        end
        throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to Bool"; status = 400))
    elseif T === Int32
        try
            return Int32(val isa AbstractString ? parse(Int32, strip(val)) : val)
        catch
            throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to Int32"; status = 400))
        end
    elseif T === Int64
        try
            return Int64(val isa AbstractString ? parse(Int64, strip(val)) : val)
        catch
            throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to Int64"; status = 400))
        end
    elseif T === Float64
        f = try
            Float64(val isa AbstractString ? parse(Float64, strip(val)) : val)
        catch
            throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to Float64"; status = 400))
        end
        return check_finite(f)
    elseif T === String
        val isa AbstractString || throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to String"; status = 400))
        return String(val)
    elseif T === EpochMs
        val isa EpochMs && return val
        val isa Integer && return EpochMs(Int64(val))
        val isa Dates.DateTime && return EpochMs(val)
        if val isa AbstractString
            try
                return EpochMs(parse(Int64, strip(val)))
            catch
                throw(RecallError(:type_mismatch, "Cannot lift string \"$val\" to EpochMs"; status = 400))
            end
        end
        throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to EpochMs"; status = 400))
    elseif T <: Id
        val isa T && return val
        val isa AbstractString || throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to $T"; status = 400))
        try
            return T(String(val))
        catch e
            throw(RecallError(:type_mismatch, sprint(showerror, e); status = 400))
        end
    elseif T <: Enum
        val isa T && return val
        try
            return T(Int32(val isa AbstractString ? parse(Int32, strip(val)) : val))
        catch
            throw(RecallError(:type_mismatch, "Cannot lift $(repr(val)) to enum $T"; status = 400))
        end
    elseif T <: JSONValue
        val isa T && return val
        inner = T.parameters[1]
        try
            parsed = val isa AbstractString ? JSON.parse(val) : val
            return T(StructUtils.make(inner, parsed, RecallRowStyle()))
        catch e
            throw(RecallError(:type_mismatch, "Cannot lift value to $T: $(sprint(showerror, e))"; status = 400))
        end
    elseif T === Vector{UInt8}
        val isa Vector{UInt8} && return val
        val isa AbstractVector{UInt8} && return Vector{UInt8}(val)
        if val isa AbstractString
            try
                return Base64.base64decode(val)
            catch
                throw(RecallError(:type_mismatch, "Invalid Base64 for Vector{UInt8}"; status = 400))
            end
        end
        throw(RecallError(:type_mismatch, "Cannot lift $(typeof(val)) to Vector{UInt8}"; status = 400))
    else
        return StructUtils.make(T, val, RecallRowStyle())
    end
end

"""
    lift_row(::Type{T}, row) -> T

Materialize a DB row (`NamedTuple`, `AbstractDict`, or `Tables.AbstractRow`)
into concrete `@table struct T` using `RecallRowStyle`.
"""
function lift_row(::Type{T}, row)::T where {T}
    fnames = fieldnames(T)
    ftypes = fieldtypes(T)
    args = Vector{Any}(undef, length(fnames))
    if row isa AbstractDict
        for i in eachindex(fnames)
            fn = fnames[i]
            raw = if haskey(row, fn)
                row[fn]
            elseif haskey(row, String(fn))
                row[String(fn)]
            else
                missing
            end
            args[i] = lift_value(ftypes[i], raw)
        end
    else
        for i in eachindex(fnames)
            fn = fnames[i]
            args[i] = lift_value(ftypes[i], getproperty(row, fn))
        end
    end
    return T(args...)
end

"""
    lower_value(val, dialect::Symbol)

Lower a typed Julia value into a dialect-safe bind parameter (`:sqlite`, `:postgres`, `:wire`).
"""
function lower_value(val, dialect::Symbol = :sqlite)
    val === nothing && return nothing
    if val isa Id
        return val.val
    elseif val isa EpochMs
        return dialect === :postgres ? Dates.DateTime(val) : val.ms
    elseif val isa Bool
        return dialect === :sqlite ? (val ? Int64(1) : Int64(0)) : val
    elseif val isa Enum
        return Int32(val)
    elseif val isa Int32
        return dialect === :sqlite ? Int64(val) : val
    elseif val isa Int64
        return dialect === :wire ? string(val) : val
    elseif val isa AbstractFloat
        return check_finite(val)
    elseif val isa JSONValue
        return JSON.json(val.value)
    elseif val isa String
        return val
    elseif val isa Vector{UInt8}
        return dialect === :wire ? Base64.base64encode(val) : val
    else
        return val
    end
end

"""
    row_to_wire(row::T) -> Dict{String, Any}

Serialize a `@table` struct to canonical Recall wire JSON (with lossless string
encoding for `Int64`, integer encoding for `EpochMs`/`Enum`, and `Id` string).
"""
function row_to_wire(row::T)::Dict{String, Any} where {T}
    d = Dict{String, Any}()
    for fn in fieldnames(T)
        v = getfield(row, fn)
        d[String(fn)] = if v === nothing
            nothing
        elseif v isa Id
            v.val
        elseif v isa EpochMs
            v.ms
        elseif v isa Enum
            Int32(v)
        elseif v isa Int64
            string(v)
        elseif v isa JSONValue
            v.value
        elseif v isa Vector{UInt8}
            Base64.base64encode(v)
        else
            v
        end
    end
    return d
end
