# Types.jl — Canonical portable data types for Recall.jl
#
# Single type contract shared across SQLite.jl, Cloudflare DO SQLite,
# JuliaDatabases/Postgres.jl, and WasmTarget.jl WasmGC islands/edge workers.

const _CROCKFORD_B32 = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
const _ULID_LOCK = ReentrantLock()
const _ULID_LAST_MS = Ref{Int64}(0)
const _ULID_LAST_RAND = fill(UInt8(0), 10)

"""
    Id{T}

Strongly typed document/row identifier backed by a 26-character Crockford Base32
ULIDv7 (48-bit UTC millisecond timestamp + 80-bit monotonic randomness).
Lexicographically time-sortable and globally unique without coordination.
"""
struct Id{T}
    val::String
    function Id{T}(s::AbstractString) where {T}
        str = String(s)
        isempty(str) && throw(ArgumentError("Id{$T} cannot be empty"))
        return new{T}(str)
    end
end

Base.String(id::Id)::String = id.val
Base.show(io::IO, id::Id{T}) where {T} = print(io, "Id{", nameof(T), "}(\"", id.val, "\")")
Base.:(==)(a::Id{T}, b::Id{T}) where {T} = a.val == b.val
Base.:(==)(::Id{T}, ::Id{S}) where {T, S} = false
Base.isless(a::Id{T}, b::Id{T}) where {T} = isless(a.val, b.val)
Base.hash(id::Id{T}, h::UInt) where {T} = hash(id.val, hash(T, h))

"""
    new_id(::Type{T}; ms = now_utc_ms().ms) -> Id{T}

Generate a monotonic ULIDv7 identifier for table type `T`.
"""
function new_id(::Type{T}; ms::Int64 = now_utc_ms().ms)::Id{T} where {T}
    bytes = Vector{UInt8}(undef, 16)
    lock(_ULID_LOCK) do
        ts = ms
        if ts <= _ULID_LAST_MS[]
            ts = _ULID_LAST_MS[]
            # Increment 80-bit random component monotonically within the same millisecond
            carry = true
            for i in 10:-1:1
                if carry
                    v = UInt16(_ULID_LAST_RAND[i]) + UInt16(1)
                    _ULID_LAST_RAND[i] = UInt8(v & 0xff)
                    carry = v > 0xff
                end
            end
        else
            _ULID_LAST_MS[] = ts
            Random.rand!(Random.default_rng(), _ULID_LAST_RAND)
        end
        # 48-bit big-endian timestamp
        bytes[1] = UInt8((ts >> 40) & 0xff)
        bytes[2] = UInt8((ts >> 32) & 0xff)
        bytes[3] = UInt8((ts >> 24) & 0xff)
        bytes[4] = UInt8((ts >> 16) & 0xff)
        bytes[5] = UInt8((ts >> 8) & 0xff)
        bytes[6] = UInt8(ts & 0xff)
        @inbounds for i in 1:10
            bytes[6 + i] = _ULID_LAST_RAND[i]
        end
    end
    # Encode 128 bits as 26 Crockford Base32 chars (top 2 bits zero-padded to 130 bits)
    buf = Vector{UInt8}(undef, 26)
    # 10 timestamp chars from 48 bits
    ts48 = (UInt64(bytes[1]) << 40) | (UInt64(bytes[2]) << 32) | (UInt64(bytes[3]) << 24) |
           (UInt64(bytes[4]) << 16) | (UInt64(bytes[5]) << 8) | UInt64(bytes[6])
    for i in 10:-1:1
        buf[i] = codeunit(_CROCKFORD_B32, Int((ts48 & 0x1f) + 1))
        ts48 >>= 5
    end
    # 16 random chars from 80 bits (10 bytes)
    bitbuf = UInt32(0)
    bits = 0
    out_i = 11
    for j in 7:16
        bitbuf = (bitbuf << 8) | UInt32(bytes[j])
        bits += 8
        while bits >= 5
            bits -= 5
            buf[out_i] = codeunit(_CROCKFORD_B32, Int(((bitbuf >> bits) & 0x1f) + 1))
            out_i += 1
        end
    end
    return Id{T}(String(buf))
end

"""
    EpochMs

UTC epoch milliseconds (`Int64`). Stored as `INTEGER` in SQLite and `TIMESTAMPTZ`
in PostgreSQL, eliminating SQLite ISO-8601 string sort bugs and keeping `Dates`
formatting out of WasmGC bundles.
"""
struct EpochMs
    ms::Int64
end

EpochMs(dt::Dates.DateTime) = EpochMs(Int64(Dates.value(dt) - Dates.UNIXEPOCH))
Dates.DateTime(e::EpochMs) = Dates.DateTime(Dates.UTM(e.ms + Dates.UNIXEPOCH))
now_utc_ms()::EpochMs = EpochMs(Int64(floor(time() * 1000.0)))

Base.:(==)(a::EpochMs, b::EpochMs) = a.ms == b.ms
Base.isless(a::EpochMs, b::EpochMs) = isless(a.ms, b.ms)
Base.hash(a::EpochMs, h::UInt) = hash(a.ms, hash(:EpochMs, h))
Base.show(io::IO, e::EpochMs) = print(io, "EpochMs(", e.ms, ")")

"""
    JSONValue{T}

Typed JSON column wrapper. Stored as validated `TEXT` in SQLite and `JSONB` in
PostgreSQL, serialized/deserialized through `RecallRowStyle`.
"""
struct JSONValue{T}
    value::T
end

Base.:(==)(a::JSONValue{T}, b::JSONValue{T}) where {T} = a.value == b.value

"""
    AuthContext

Verified caller identity passed into `@query`, `@mutation`, and `@action`.
Always `nothing` for unauthenticated callers; fail-closed `auth = :required`
functions reject `nothing` with `RecallError(:unauthenticated, ..., 401)`.
"""
struct AuthContext
    uid::String
    email::String
    name::String
    is_owner::Bool
    role::Symbol
end

function AuthContext(;
    uid::AbstractString,
    email::AbstractString = "",
    name::AbstractString = "",
    is_owner::Bool = false,
    role::Symbol = :member,
)
    return AuthContext(String(uid), String(email), String(name), is_owner, role)
end

"""
    RecallError <: Exception

Structured, machine-readable application/platform error returned to clients and
coding agents with a stable error `code`, human message, and HTTP `status`.
"""
struct RecallError <: Exception
    code::Symbol
    message::String
    status::Int
end

RecallError(code::Symbol, message::AbstractString = string(code); status::Int = _default_error_status(code)) =
    RecallError(code, String(message), status)

function _default_error_status(code::Symbol)::Int
    code === :unauthenticated && return 401
    code === :forbidden && return 403
    code === :not_found && return 404
    code === :conflict && return 409
    code === :occ_conflict && return 409
    code === :migration_in_progress && return 409
    code === :rate_limited && return 429
    code === :quota_exceeded && return 402
    return 400
end

Base.showerror(io::IO, e::RecallError) = print(io, "RecallError(:", e.code, ", ", e.status, "): ", e.message)

"""
    check_finite!(x::AbstractFloat, field::Symbol) -> Float64

Reject IEEE-754 `NaN` and `±Inf` at the storage boundary so SQLite never silently
coerces `NaN` into `NULL`.
"""
@inline function check_finite(x::AbstractFloat, field::Symbol = :value)::Float64
    f = Float64(x)
    isfinite(f) || throw(RecallError(:non_finite_float, "Non-finite Float64 not allowed in field `$field`"))
    return f
end

"""
    utf8_len(s::AbstractString) -> Int

Unicode codepoint length — identical across Julia `length`, SQLite `length()`,
Postgres `char_length()`, and DO JS codepoint counting.
"""
@inline utf8_len(s::AbstractString)::Int = length(s)

"""
    starts_with_bounds(prefix::AbstractString) -> Tuple{String, Union{String, Nothing}}

Compute B-tree indexable `(lo, hi)` UTF-8 range bounds (`col >= lo AND col < hi`)
for `starts_with(col, prefix)`, avoiding SQLite's 50-byte `LIKE` ceiling and
case-sensitivity drift between SQLite and PostgreSQL.
"""
function starts_with_bounds(prefix::AbstractString)::Tuple{String, Union{String, Nothing}}
    p = String(prefix)
    isempty(p) && return ("", nothing)
    chars = collect(p)
    # Increment rightmost Unicode scalar value < U+10FFFF (skipping UTF-16 surrogate gap U+D800..U+DFFF)
    for i in length(chars):-1:1
        cp = UInt32(chars[i])
        if cp < UInt32(0x0010ffff)
            next_cp = cp == UInt32(0x0000d7ff) ? UInt32(0x0000e000) : cp + UInt32(1)
            hi = String(vcat(chars[1:(i - 1)], [Char(next_cp)]))
            return (p, hi)
        end
    end
    return (p, nothing)
end
