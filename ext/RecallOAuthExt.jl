module RecallOAuthExt

using Recall
using OAuth

"""
    auth_from_oauth_claims(claims::AbstractDict; owner_uids = Set{String}()) -> Recall.AuthContext

Convert verified `JuliaServices/OAuth.jl` token claims into a `Recall.AuthContext`.
Never trusts arbitrary external `role` claims unless explicitly mapped by the app.
"""
function auth_from_oauth_claims(
    claims::AbstractDict;
    owner_uids::AbstractSet{<:AbstractString} = Set{String}(),
)::Recall.AuthContext
    sub = String(Base.get(claims, "sub", ""))
    isempty(sub) && throw(Recall.RecallError(:unauthenticated, "OAuth token missing `sub` claim"; status = 401))
    email = String(Base.get(claims, "email", ""))
    name = String(Base.get(claims, "name", ""))
    return Recall.AuthContext(
        uid = sub,
        email = email,
        name = name,
        is_owner = sub in owner_uids,
        role = :member,
    )
end

end # module RecallOAuthExt
