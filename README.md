<div align="center">

<h1 align="center">
<img src="docs/assets/recall.svg" width="32" alt="">
&nbsp;Recall.jl
</h1>

A strongly typed, reactive database framework for Julia. Write your tables, queries, mutations, and live browser subscriptions in one language, backed locally by SQLite or PostgreSQL and deployable alongside [Therapy.jl](https://github.com/GroupTherapyOrg/Therapy.jl) and [snapshot.show](https://snapshot.show).

[![CI](https://github.com/GroupTherapyOrg/Recall.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/GroupTherapyOrg/Recall.jl/actions/workflows/CI.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE.md)

</div>

## Why Recall Exists

Building a database-backed web app in Julia usually splinters the codebase across four separate worlds. Tables live in raw SQL files, queries live inside string literals, live UI updates require custom WebSocket glue, and migrations live in separate scripts that drift away from the structs your application uses. Both human developers and coding agents spend more time reconciling those four layers than building features.

[Therapy.jl](https://github.com/GroupTherapyOrg/Therapy.jl) solved the frontend half of this problem by stacking proven web technologies (SolidJS fine-grained signals, Astro islands, and WebAssembly) into one pure-Julia workflow rather than inventing unfamiliar abstractions. **Recall.jl** applies the same rule to the database layer: port battle-tested database patterns instead of inventing new ones, and mesh them so your schema, server logic, migrations, and browser state all share the same Julia types.

## How the Pieces Fit Together

**One typed schema generates every table and index.** You define each table as a normal Julia struct annotated with `@table`. Columns use standard Julia types, typed identifiers (`Id{Task}`), timestamps (`EpochMs`), optional fields (`Union{String, Nothing}`), and declared indexes (`@index` and `@unique`). Every range query must name either `:pk` or a declared index, which prevents unindexed full-table scans from slipping into production.

**Three execution tiers separate reads, writes, and external side effects.** Following Convex's execution model, every database function belongs to one of three explicit tiers. A `@query` function is read-only and reactive. A `@mutation` function updates the database inside a serializable transaction using optimistic concurrency control (the database tracks every row and index range the function read, rejects the commit if another writer modified overlapping data, and retries automatically). An `@action` function runs outside a transaction so you can call external HTTP APIs, scientific models, or language models and then invoke a `@mutation` to store the result. Every tier requires authentication by default (`auth = :required`), so public endpoints must opt in explicitly with `auth = :public`.

**Browser views stay synchronized automatically.** When a browser subscribes to a `@query` over `/_recall/ws`, Recall records the exact index ranges that query touched. Whenever a `@mutation` commits, Recall checks both the row before the change and the row after the change (pre-image and post-image invalidation). If a task switches from `done = false` to `done = true`, a tab watching `only_open = true` receives a fresh update immediately and removes the task without polling or manual cache invalidation. Identical subscriptions across multiple viewers execute once per change and fan out to every subscribed socket.

**Migrations are declarative and legible to coding agents.** Following Drizzle's snapshot-diff design, Recall compares your current `@table` structs against the previous schema snapshot and produces a structured migration plan. Safe additive changes compile directly to `STRICT` SQLite and zero-downtime PostgreSQL statements, while destructive changes are flagged before they run. During development, Recall exposes machine-readable JSON at `/_recall/status`, `/_recall/schema`, and `/_recall/plan` so both developers and coding agents can inspect the exact database state without guessing.

**Zero lock-in and a minimal core.** Core `Recall.jl` depends only on Julia standard libraries, `JSON.jl`, and `StructUtils.jl`. It pulls in no HTTP server and no compiled binary artifacts (`_jll` packages), so it loads quickly and never conflicts with Pluto or `Snapshot.jl`. Storage engines and framework bridges load as optional Julia package extensions for `SQLite.jl`, `Postgres.jl`, `Therapy.jl`, `WasmTarget.jl`, and `OAuth.jl`.

## Live Browser Example

A working full-stack task tracker lives in [examples/task_tracker](examples/task_tracker). It combines `Recall.jl` and `Therapy.jl` in under 150 lines of Julia, serves live reactive subscriptions over `/_recall/ws`, and includes a live inspector showing the real WebSocket wire frames (`ModifyQuerySet`, `Transition`, `Mutation`, and `MutationResponse`), the compiled SQLite and PostgreSQL table definitions, and the live `/_recall/status` payload.

![Live Recall.jl and Therapy.jl Task Tracker running in Chromium with real WebSocket wire frames](docs/assets/demo-task-tracker.png)

Here is the entire schema and backend logic from [examples/task_tracker/src/schema.jl](examples/task_tracker/src/schema.jl):

```julia
using Recall

@table struct Task
    id::Id{Task}
    title::String
    done::Bool = false
    notes::Union{String, Nothing} = nothing
    created_at::EpochMs = now_utc_ms()

    @index by_created (created_at)
    @index by_done (done, created_at)
end

const SCHEMA = Recall.Schema(Task)

@query auth = :public function list_tasks(ctx::QueryCtx; only_open::Bool = false)::Vector{Task}
    if only_open
        return query(ctx, Task, :by_done; eq = (false,), order = :desc, limit = 100)
    end
    return query(ctx, Task, :by_created; order = :desc, limit = 100)
end

@mutation auth = :public function add_task(
    ctx::MutationCtx,
    title::String;
    notes::Union{String, Nothing} = nothing,
)::Task
    clean_title = strip(title)
    require(!isempty(clean_title), :invalid_title, "Task title cannot be empty")
    return insert!(ctx, Task; title = String(clean_title), done = false, notes = notes)
end

@mutation auth = :public function toggle_task(ctx::MutationCtx, id::Id{Task})::Task
    task = get!(ctx, Task, id)
    return patch!(ctx, task; done = !task.done)
end
```

To run the example locally and test live multi-tab synchronization:

```bash
julia --project=examples/task_tracker -e 'using Pkg; Pkg.instantiate()'
julia --project=examples/task_tracker examples/task_tracker/app.jl
```

Open `http://127.0.0.1:8090` in two browser tabs side by side. Switch the second tab to **Open only**, then add or check off a task in the first tab. Both tabs update immediately over `/_recall/ws`, and the wire inspector prints each frame as it arrives.

## Production Backends and Hosting

**Local and self-hosted storage.** Add `SQLite.jl` to persist data to a single local file in WAL mode with `STRICT` tables and foreign-key enforcement. Add `Postgres.jl` from `JuliaDatabases` to connect to any PostgreSQL instance with `LISTEN` and `NOTIFY` fan-out across application processes.

**Edge deployment with snapshot.show.** When `WasmTarget.jl` is loaded, `Recall.build_bundle` compiles your `@table` schema, migration plan, and WebAssembly-compatible database functions into a portable `recall.bundle.json` and `.wasm` artifact. On [snapshot.show](https://snapshot.show), each repository runs on its own isolated origin backed by a per-project SQLite Durable Object and sandboxed WebAssembly execution, delivering fast, isolated full-stack Julia apps with no servers to configure.

## Related Packages

- [WasmTarget.jl](https://github.com/GroupTherapyOrg/WasmTarget.jl): Julia-to-WebAssembly (WasmGC) compiler
- [Therapy.jl](https://github.com/GroupTherapyOrg/Therapy.jl): Full-stack server-rendered HTML and WebAssembly island web framework
- [WasmMakie.jl](https://github.com/GroupTherapyOrg/WasmMakie.jl): Interactive 2D and 3D Makie plotting in WebAssembly
- [Snapshot.jl](https://github.com/GroupTherapyOrg/Snapshot.jl): Standalone reactive Pluto.jl notebooks compiled to WebAssembly
