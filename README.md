<div align="center">

<h1 align="center">
<img src="docs/assets/recall.svg" width="32" alt="">
&nbsp;Recall.jl
</h1>

Strongly-typed, reactive database framework for Julia: Convex-style `@query` / `@mutation` / `@action` with Optimistic Concurrency Control, Drizzle-style snapshot-diff migrations, native `SQLite.jl` and `Postgres.jl` backends, and seamless `Therapy.jl` + `WasmTarget.jl` + `snapshot.show` integration.

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE.md)

</div>

## Philosophy: Port, Never Invent

Like [Therapy.jl](https://github.com/GroupTherapyOrg/Therapy.jl) and [WasmTarget.jl](https://github.com/GroupTherapyOrg/WasmTarget.jl), **Recall.jl** stacks proven database patterns into one cohesive, pure-Julia developer and AI-agent experience:

- **Typed Schema & Index-by-Construction (Convex + Drizzle):** Define tables as pure-Julia `@table struct`s with `Id{T}` (monotonic ULIDv7), `EpochMs`, `@enum`, `JSONValue{T}`, `Union{T, Nothing}`, `@index`, and `@unique`. Every range query names `:pk` or a declared index.
- **Strict 3-Tier Execution (Convex + PocketBase):** `@query` (read-only, reactive), `@mutation` (serializable OCC, pure of external I/O), and `@action` (unconstrained HTTP/LLM/SciML side-effects). Auth is **fail-closed by default (`auth = :required`)**.
- **Pre-Image ∪ Post-Image Reactive Sync:** Ported Convex WebSocket protocol (`ModifyQuerySet` / `Transition` / `Mutation` / `MutationResponse`) with deduplicated fan-out and native `Therapy.jl` `@island` Columnar Pull-Cursor integration.
- **Agent-Safe Snapshot Migrations:** Drizzle-style `meta/_journal.json` + `NNNN_snapshot.json` + declarative `NNNN_<name>.ir.json` compiling to `STRICT` SQLite and zero-downtime PostgreSQL DDL, paired with machine-readable `GET /_recall/status`, `/_recall/schema`, and `/_recall/plan` endpoints.
- **Zero Lock-In & Zero `HTTP.jl` Conflicts:** Core `Recall.jl` has zero `HTTP.jl` and zero `_jll` dependencies (works identically in Pluto/`Snapshot.jl` and `Therapy.jl`), with optional `[weakdeps]` extensions for `SQLite.jl`, `Postgres.jl`, `Therapy.jl`, `WasmTarget.jl`, and `OAuth.jl`.

## Quick Start

```julia
using Recall

@table struct Task
    id::Id{Task}
    owner_id::Id{User}
    title::String
    done::Bool = false
    notes::Union{String, Nothing} = nothing
    created_at::EpochMs = now_utc_ms()

    @index by_owner (owner_id, created_at)
    @index by_owner_done (owner_id, done, created_at)
end

const SCHEMA = Recall.Schema(User, Task)

@query function list_tasks(ctx::QueryCtx; only_open::Bool = false)::Vector{Task}
    u = require_auth(ctx)
    if only_open
        return query(ctx, Task, :by_owner_done; eq = (Id{User}(u.uid), false), order = :desc, limit = 100)
    end
    return query(ctx, Task, :by_owner; eq = (Id{User}(u.uid),), order = :desc, limit = 100)
end

@mutation function toggle_task(ctx::MutationCtx, id::Id{Task})::Task
    u = require_auth(ctx)
    task = get!(ctx, Task, id)
    require(String(task.owner_id) == u.uid || u.is_owner, :forbidden)
    return patch!(ctx, task; done = !task.done)
end
```

## Related Packages

- **[WasmTarget.jl](https://github.com/GroupTherapyOrg/WasmTarget.jl)** — Julia-to-WebAssembly (WasmGC) compiler
- **[Therapy.jl](https://github.com/GroupTherapyOrg/Therapy.jl)** — Full-stack SSR + WasmGC `@island` web framework
- **[WasmMakie.jl](https://github.com/GroupTherapyOrg/WasmMakie.jl)** — Interactive 2D & 3D Makie plotting in WasmGC
- **[Snapshot.jl](https://github.com/GroupTherapyOrg/Snapshot.jl)** — Standalone reactive Pluto.jl notebooks compiled to WebAssembly
