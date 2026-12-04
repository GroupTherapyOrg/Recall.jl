# Client.jl — Standalone HTTP RPC client using Julia stdlib Downloads.jl
#
# Zero HTTP.jl dependency: works cleanly inside Pluto notebooks (HTTP 1.x),
# Snapshot.jl, Therapy.jl (HTTP 2.x), and standalone Julia scripts.

struct RecallClient
    base_url::String
    token::Union{Nothing, String}
end

function RecallClient(base_url::AbstractString; token::Union{Nothing, AbstractString} = nothing)
    u = rstrip(String(base_url), '/')
    return RecallClient(u, token === nothing ? nothing : String(token))
end

function _rpc_post(client::RecallClient, body_dict::Dict{String, Any})
    url = "$(client.base_url)/_recall/rpc"
    headers = Pair{String, String}["Content-Type" => "application/json", "Accept" => "application/json"]
    if client.token !== nothing
        push!(headers, "Authorization" => "Bearer $(client.token)")
    end
    in_buf = IOBuffer(JSON.json(body_dict))
    out_buf = IOBuffer()
    resp = Downloads.request(
        url;
        method = "POST",
        headers = headers,
        input = in_buf,
        output = out_buf,
        timeout = 30.0,
        throw = false,
    )
    resp isa Downloads.RequestError && throw(RecallError(:network_error, resp.message; status = 503))
    raw = String(take!(out_buf))
    parsed = if isempty(raw)
        Dict{String, Any}()
    else
        try
            p = JSON.parse(raw)
            p isa AbstractDict ? p : Dict{String, Any}("errorMessage" => raw)
        catch
            Dict{String, Any}("errorMessage" => raw)
        end
    end
    if resp.status >= 400
        code = Symbol(String(Base.get(parsed, "errorCode", "rpc_error")))
        msg = String(Base.get(parsed, "errorMessage", raw))
        throw(RecallError(code, msg; status = resp.status))
    end
    return parsed
end

"""Call a remote `@query` over HTTPS POST `/_recall/rpc`."""
function call_query(client::RecallClient, name::Symbol, args...; return_type::Type = Any, kwargs...)
    res = _rpc_post(client, Dict{String, Any}(
        "kind" => "query",
        "udfPath" => String(name),
        "args" => Any[lower_value(a, :wire) for a in args],
        "kwargs" => Dict{String, Any}(String(k) => lower_value(v, :wire) for (k, v) in kwargs),
    ))
    val = Base.get(res, "result", nothing)
    return _lift_rpc_result(return_type, val)
end

"""Call a remote `@mutation` over HTTPS POST `/_recall/rpc`."""
function call_mutation(client::RecallClient, name::Symbol, args...; return_type::Type = Any, kwargs...)
    res = _rpc_post(client, Dict{String, Any}(
        "kind" => "mutation",
        "udfPath" => String(name),
        "args" => Any[lower_value(a, :wire) for a in args],
        "kwargs" => Dict{String, Any}(String(k) => lower_value(v, :wire) for (k, v) in kwargs),
    ))
    val = Base.get(res, "result", nothing)
    return _lift_rpc_result(return_type, val)
end

"""Call a remote `@action` over HTTPS POST `/_recall/rpc`."""
function call_action(client::RecallClient, name::Symbol, args...; return_type::Type = Any, kwargs...)
    res = _rpc_post(client, Dict{String, Any}(
        "kind" => "action",
        "udfPath" => String(name),
        "args" => Any[lower_value(a, :wire) for a in args],
        "kwargs" => Dict{String, Any}(String(k) => lower_value(v, :wire) for (k, v) in kwargs),
    ))
    val = Base.get(res, "result", nothing)
    return _lift_rpc_result(return_type, val)
end

function _lift_rpc_result(::Type{T}, val) where {T}
    T === Any && return val
    if T <: AbstractVector && val isa AbstractVector
        E = eltype(T)
        return E[_is_recall_table(E) ? lift_row(E, x) : lift_value(E, x) for x in val]
    elseif _is_recall_table(T) && val isa AbstractDict
        return lift_row(T, val)
    else
        return lift_value(T, val)
    end
end
