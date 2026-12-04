module Recall

using Base64
using Dates
using Downloads
using JSON
using Random
using SHA
using StructUtils
using UUIDs

include("Types.jl")
include("RowStyle.jl")
include("Schema.jl")
include("Database.jl")
include("Functions.jl")
include("MemoryBackend.jl")
include("Sync.jl")
include("Migrations.jl")
include("Client.jl")
include("DevServer.jl")

# Extension entry points (overloaded by weakdep extensions)
"""Open a `SQLite.jl`-backed Recall database (implemented by `RecallSQLiteExt`)."""
function sqlite_backend end

"""Open a `Postgres.jl`-backed Recall database (implemented by `RecallPostgresExt`)."""
function postgres_backend end

"""Mount Recall HTTP + WebSocket middleware into a `Therapy.App` (implemented by `RecallTherapyExt`)."""
function mount! end

"""Compile Recall `@query` / `@mutation` functions to an edge WasmGC bundle via `WasmTarget.jl` (implemented by `RecallWasmExt`)."""
function compile_edge_bundle end

"""Subscribe to a reactive Recall `@query` inside a `Therapy.@island` (implemented by `RecallTherapyExt`)."""
function use_query end

"""Create a SolidJS/Leptos-style mutation action handle inside a `Therapy.@island` (implemented by `RecallTherapyExt`)."""
function use_mutation end

# Exports — Types & RowStyle
export Id, new_id, EpochMs, now_utc_ms, JSONValue, AuthContext, RecallError
export check_finite, utf8_len, starts_with_bounds
export RecallRowStyle, lift_value, lift_row, lower_value, row_to_wire

# Exports — Schema
export @table, TableDef, ColumnDef, IndexDef, Schema, table_def
export schema_to_dict, schema_json, schema_sha256

# Exports — Database & OCC
export AbstractRecallBackend, MemoryBackend
export ReadEntry, ReadSet, WriteOp, WriteSet, ChangeRecord, OccConflictError
export QueryCtx, MutationCtx, ActionCtx, PageResult
export require, validate, require_auth
export query, paginate, patch!
export change_overlaps_read_set

# Exports — Functions
export @query, @mutation, @action
export FunctionDef, FunctionRegistry, default_registry, register_function!, get_function_def
export run_query, run_mutation, run_action

# Exports — Sync & DevServer
export SyncBroker, QuerySubscription, register_client!, unregister_client!
export handle_sync_message!, broadcast_changes!
export RecallApp, status_payload, handle_rpc_request

# Exports — Migrations
export MigrationOp, MigrationPlan, plan, compile_migration_sql, write_migration!, verify

# Exports — Standalone Client
export RecallClient, call_query, call_mutation, call_action

# Exports — Extension Entry Points
export sqlite_backend, postgres_backend, mount!, compile_edge_bundle, use_query, use_mutation

end # module Recall
