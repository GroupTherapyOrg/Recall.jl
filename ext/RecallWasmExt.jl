module RecallWasmExt

using Recall
using WasmTarget
using JSON
using SHA

# Edge WasmGC compiler extension (powered by WasmTarget.jl):
# Compiles pure-Julia Recall functions with caller-declared `"recall_db"` host
# imports and ZERO `wasm:js-string` imports so Cloudflare `env.LOADER` (`workerd`)
# instantiates the WasmGC binary natively in V8.

"""
    Recall.compile_edge_bundle(schema, entries, out_dir; opt_level = :Os) -> Dict{String, Any}

Compile one or more `(name::Symbol, fn::Function, arg_types::Tuple)` entries
into edge WasmGC modules alongside the declarative `recall.bundle.json` schema
and migration manifest for OIDC upload to `snapshot.show`.
"""
function Recall.compile_edge_bundle(
    schema::Recall.Schema,
    entries::AbstractVector,
    out_dir::AbstractString;
    opt_level::Symbol = :Os,
    prev_snapshot::Union{Nothing, AbstractDict} = nothing,
)::Dict{String, Any}
    v = Recall.verify(schema; target = :edge)
    v["ok"] || throw(Recall.RecallError(:schema_verify_failed, "Schema verification failed: $(JSON.json(v["diagnostics"]))"))

    mkpath(out_dir)
    mp = Recall.plan(schema; prev_snapshot = prev_snapshot)
    fn_manifests = Dict{String, Any}[]

    for entry in entries
        ename = String(entry[1])
        efn = entry[2]
        eargs = entry[3]
        fkind = length(entry) >= 4 ? String(entry[4]) : "mutation"
        fauth = length(entry) >= 5 ? String(entry[5]) : "required"
        wasm = WasmTarget.compile(efn, eargs; host_modules = ["recall_db"], opt_level = opt_level)
        wfile = "$(ename).wasm"
        write(joinpath(out_dir, wfile), wasm)
        push!(fn_manifests, Dict{String, Any}(
            "name" => ename,
            "kind" => fkind,
            "auth" => fauth,
            "wasm_file" => wfile,
            "bytes" => length(wasm),
            "sha256" => bytes2hex(SHA.sha256(wasm)),
        ))
    end

    bundle = Dict{String, Any}(
        "format_version" => 1,
        "schema" => Recall.schema_to_dict(schema),
        "schema_sha256" => Recall.schema_sha256(schema),
        "migration" => Dict{String, Any}(
            "from_sha256" => mp.from_sha256,
            "to_sha256" => mp.to_sha256,
            "safety" => String(mp.safety),
            "ops" => [
                Dict{String, Any}(
                    "kind" => String(o.kind),
                    "safety" => String(o.safety),
                    "table" => o.table,
                    "payload" => o.payload,
                )
                for o in mp.ops
            ],
        ),
        "functions" => fn_manifests,
    )
    bundle_str = JSON.json(bundle)
    write(joinpath(out_dir, "recall.bundle.json"), bundle_str)
    return bundle
end

end # module RecallWasmExt
