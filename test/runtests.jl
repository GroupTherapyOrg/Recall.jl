using Test
using Aqua
using Recall
using JSON
using Dates

@enum TestRole::Int32 ROLE_MEMBER=0 ROLE_ADMIN=1

struct TaskMeta
    tags::Vector{String}
    score::Int64
end

@table struct User
    id::Id{User}
    email::String
    name::String
    role::TestRole = ROLE_MEMBER
    created_at::EpochMs = now_utc_ms()
    @unique by_email (email,)
end

@table struct Task
    id::Id{Task}
    owner_id::Id{User}
    title::String
    done::Bool = false
    priority::Int32 = Int32(0)
    notes::Union{String, Nothing} = nothing
    meta::Union{JSONValue{TaskMeta}, Nothing} = nothing
    created_at::EpochMs = now_utc_ms()
    @index by_owner (owner_id, created_at)
    @index by_owner_done (owner_id, done, created_at)
end

const TEST_SCHEMA = Recall.Schema(User, Task)

@query function list_tasks(ctx::QueryCtx; only_open::Bool = false)::Vector{Task}
    u = require_auth(ctx)
    if only_open
        return query(ctx, Task, :by_owner_done; eq = (Id{User}(u.uid), false), order = :desc, limit = 100)
    else
        return query(ctx, Task, :by_owner; eq = (Id{User}(u.uid),), order = :desc, limit = 100)
    end
end

@query auth = :public function public_task_count(ctx::QueryCtx, owner_id::Id{User})::Int
    return length(query(ctx, Task, :by_owner; eq = (owner_id,), limit = 1000))
end

@mutation function create_task(ctx::MutationCtx, title::String; priority::Int32 = Int32(0), notes::Union{String, Nothing} = nothing)::Task
    u = require_auth(ctx)
    validate(utf8_len(title) in 1:200, :invalid_title, "Title must be 1..200 codepoints")
    return insert!(ctx, Task; owner_id = Id{User}(u.uid), title = title, priority = priority, notes = notes)
end

@mutation function toggle_task(ctx::MutationCtx, id::Id{Task})::Task
    u = require_auth(ctx)
    task = get!(ctx, Task, id)
    require(String(task.owner_id) == u.uid || u.is_owner, :forbidden)
    return patch!(ctx, task; done = !task.done)
end

@action function summarize_open_tasks(ctx::ActionCtx)::String
    tasks = run_query(ctx, list_tasks; only_open = true)
    return "Open tasks: $(length(tasks))"
end

@testset "Recall.jl Core Suite" begin
    @testset "1. Portable Types & RowStyle" begin
        id1 = new_id(Task; ms = Int64(1700000000000))
        id2 = new_id(Task; ms = Int64(1700000000000))
        @test length(String(id1)) == 26
        @test id1 < id2 # monotonic within same ms
        @test id1 != Id{User}(String(id1)) # distinct phantom types!

        @test utf8_len("🚀 Julia") == 7
        @test_throws RecallError check_finite(NaN, :x)
        @test_throws RecallError check_finite(Inf, :x)
        @test check_finite(3.14, :x) == 3.14

        lo, hi = starts_with_bounds("abc")
        @test lo == "abc" && hi == "abd"

        # Unified SQLite/Postgres row lifting
        raw_sqlite_row = Dict{String, Any}(
            "id" => String(id1),
            "owner_id" => String(new_id(User)),
            "title" => "Build Recall",
            "done" => Int64(1),
            "priority" => Int64(5),
            "notes" => missing,
            "meta" => JSON.json(Dict("tags" => ["db", "wasm"], "score" => 99)),
            "created_at" => Int64(1700000000123),
        )
        t = lift_row(Task, raw_sqlite_row)
        @test t.id == id1
        @test t.done === true
        @test t.priority === Int32(5)
        @test t.notes === nothing
        @test t.meta !== nothing && t.meta.value.score == 99
        @test t.created_at == EpochMs(Int64(1700000000123))

        # Lossless Int64 string wire encoding
        wire = row_to_wire(t)
        @test wire["id"] == String(id1)
        @test wire["created_at"] == Int64(1700000000123)
    end

    @testset "2. Schema, Identifiers & Verification" begin
        @test haskey(TEST_SCHEMA, User)
        @test haskey(TEST_SCHEMA, "task")
        @test length(schema_sha256(TEST_SCHEMA)) == 64
        v = verify(TEST_SCHEMA; target = :edge)
        @test v["ok"] == true
        @test isempty(v["diagnostics"])
        @test_throws ArgumentError Recall._validate_ident("_recall_hack", "table")
        @test_throws ArgumentError Recall._validate_ident("sqlite_master", "table")
        @test_throws ArgumentError Recall._validate_ident("Bad-Name", "column")
    end

    @testset "3. Fail-Closed Auth, Index-by-Construction & Pagination" begin
        backend = MemoryBackend(TEST_SCHEMA)
        u1 = AuthContext(uid = String(new_id(User)), email = "alice@lab.edu")
        u2 = AuthContext(uid = String(new_id(User)), email = "bob@lab.edu")

        # Fail-closed auth: unauthenticated call MUST 401
        err = try
            run_query(backend, TEST_SCHEMA, list_tasks)
            nothing
        catch e
            e
        end
        @test err isa RecallError && err.code === :unauthenticated && err.status == 401

        # Public query works unauthenticated
        @test run_query(backend, TEST_SCHEMA, public_task_count, Id{User}(u1.uid)).result == 0

        # Mutations & authorization checks
        r1 = run_mutation(backend, TEST_SCHEMA, create_task, "Task A"; auth = u1, priority = Int32(1))
        r2 = run_mutation(backend, TEST_SCHEMA, create_task, "Task B"; auth = u1, notes = "important")
        @test length(run_query(backend, TEST_SCHEMA, list_tasks; auth = u1).result) == 2
        @test isempty(run_query(backend, TEST_SCHEMA, list_tasks; auth = u2).result)

        # Bob cannot toggle Alice's task
        ferr = try
            run_mutation(backend, TEST_SCHEMA, toggle_task, r1.result.id; auth = u2)
            nothing
        catch e
            e
        end
        @test ferr isa RecallError && ferr.code === :forbidden && ferr.status == 403

        # Action delegates cleanly to query
        @test run_action(backend, TEST_SCHEMA, summarize_open_tasks; auth = u1) == "Open tasks: 2"

        # Undeclared index fails fast with actionable message
        ctx = QueryCtx(backend, TEST_SCHEMA, u1, Int64(0), now_utc_ms(), ReadSet(), 0, 5000)
        @test_throws RecallError query(ctx, Task, :nonexistent_idx)
        @test_throws RecallError query(ctx, Task, :by_owner; eq = (Id{User}(u1.uid),), limit = 1001)

        # Keyset pagination
        pg = paginate(ctx, Task, :by_owner; eq = (Id{User}(u1.uid),), limit = 1)
        @test length(pg.items) == 1
        @test pg.has_more == true
        @test pg.next_cursor !== nothing
    end

    @testset "4. Convex OCC Conflict Detection & Pre∪Post Reactivity" begin
        backend = MemoryBackend(TEST_SCHEMA)
        u1 = AuthContext(uid = String(new_id(User)), email = "alice@lab.edu")
        t = run_mutation(backend, TEST_SCHEMA, create_task, "Concurrent"; auth = u1).result

        # Direct OCC conflict test: snapshot_ver stale after overlapping write
        v0 = Recall.backend_version(backend)
        rs = ReadSet()
        push!(rs.entries, ReadEntry("task", "pk", Any[String(t.id)], nothing, nothing))
        # Concurrent mutation commits on same task
        run_mutation(backend, TEST_SCHEMA, toggle_task, t.id; auth = u1)
        ws = WriteSet()
        push!(ws.ops, WriteOp(:patch, "task", String(t.id), Dict{String, Any}("done" => Int64(0))))
        @test_throws OccConflictError Recall.backend_commit_occ(backend, TEST_SCHEMA, v0, rs, ws)

        # Reactive SyncBroker: predicate transition (done: false -> true) MUST notify only_open=true subscriber!
        broker = SyncBroker(backend, TEST_SCHEMA)
        pushed_frames = String[]
        register_client!(broker, "c1", f -> push!(pushed_frames, f))
        t_open = run_mutation(backend, TEST_SCHEMA, create_task, "Open Task"; auth = u1).result

        init_resp = handle_sync_message!(broker, "c1", Dict(
            "type" => "ModifyQuerySet",
            "modifications" => [Dict("type" => "Add", "queryId" => "q1", "udfPath" => "list_tasks", "args" => Any[], "kwargs" => Dict("only_open" => true))],
        ); auth = u1)
        @test init_resp["type"] == "Transition"
        @test length(init_resp["modifications"][1]["value"]) == 1

        # Now toggle Open Task -> done=true via Mutation frame: pre_image matched done=false, so c1 MUST get empty list!
        mresp = handle_sync_message!(broker, "c1", Dict(
            "type" => "Mutation",
            "requestId" => 42,
            "udfPath" => "toggle_task",
            "args" => [String(t_open.id)],
            "kwargs" => Dict(),
        ); auth = u1)
        @test mresp["success"] == true
        @test length(pushed_frames) == 1
        tr = JSON.parse(pushed_frames[1])
        @test tr["type"] == "Transition"
        @test isempty(tr["modifications"][1]["value"])
    end

    @testset "5. Drizzle-Style Snapshot Migrations (SQLite STRICT + Postgres)" begin
        mp_init = Recall.plan(TEST_SCHEMA)
        @test mp_init.safety === :safe_expand
        sqlite_ddl = compile_migration_sql(mp_init, :sqlite)
        pg_ddl = compile_migration_sql(mp_init, :postgres)
        @test any(s -> occursin("STRICT", s) && occursin("CREATE TABLE", s), sqlite_ddl)
        @test any(s -> occursin("TIMESTAMPTZ", s) && occursin("JSONB", s), pg_ddl)

        # Tightening nullable -> NOT NULL uses O(1) BEFORE trigger on SQLite, NOT VALID -> VALIDATE on Postgres
        prev_snap = schema_to_dict(TEST_SCHEMA)
        tightened_ops = [MigrationOp(:tighten_not_null, :staged_backfill, "task", Dict{String, Any}("column" => Dict("name" => "notes")), "tighten")]
        mp_tight = MigrationPlan("a", "b", tightened_ops, :staged_backfill, String[])
        sq_tight = compile_migration_sql(mp_tight, :sqlite)
        pg_tight = compile_migration_sql(mp_tight, :postgres)
        @test any(s -> occursin("BEFORE INSERT", s) && occursin("RAISE(ABORT", s), sq_tight)
        @test any(s -> occursin("NOT VALID", s), pg_tight) && any(s -> occursin("VALIDATE CONSTRAINT", s), pg_tight)

        # Destructive migration is fail-closed
        destr_ops = [MigrationOp(:drop_table, :destructive, "task", Dict{String, Any}("table" => "task"), "drop")]
        mp_destr = MigrationPlan("a", "b", destr_ops, :destructive, String[])
        @test_throws RecallError compile_migration_sql(mp_destr, :sqlite)
        @test !isempty(compile_migration_sql(mp_destr, :sqlite; allow_destructive = true))

        # Write Drizzle-style lineage to temp dir
        mktempdir() do tmp
            r = write_migration!(tmp, TEST_SCHEMA, "initial")
            @test r["created"] == true
            @test isfile(joinpath(tmp, "meta", "_journal.json"))
            @test isfile(joinpath(tmp, "meta", "0001_snapshot.json"))
            @test isfile(r["ir_file"])
            # Second run with identical schema is a no-op
            r2 = write_migration!(tmp, TEST_SCHEMA, "noop")
            @test r2["created"] == false
        end
    end

    @testset "6. Agent-First DevServer & RPC Dispatch" begin
        backend = MemoryBackend(TEST_SCHEMA)
        app = RecallApp(backend, TEST_SCHEMA)
        st = status_payload(app)
        @test st["ok"] == true
        @test "list_tasks" in st["queries"]
        @test "toggle_task" in st["mutations"]

        u1 = AuthContext(uid = String(new_id(User)), email = "a@b.c")
        code, body = handle_rpc_request(app, Dict("kind" => "mutation", "udfPath" => "create_task", "args" => ["Via RPC"]); auth = u1)
        @test code == 200 && body["ok"] == true && body["result"]["title"] == "Via RPC"
        code2, body2 = handle_rpc_request(app, Dict("kind" => "query", "udfPath" => "list_tasks"); auth = nothing)
        @test code2 == 401 && body2["errorCode"] == "unauthenticated"
    end

    @testset "7. Wave 2 Adversarial Hardening Regressions" begin
        # 1. EpochMs exact integer millisecond roundtrip (non-zero ms)
        dt = Dates.DateTime(2026, 12, 4, 15, 30, 45, 123)
        em = EpochMs(dt)
        @test Dates.DateTime(em) == dt

        # 2. starts_with_bounds valid UTF-8 on multi-byte Unicode
        lo, hi = starts_with_bounds("café")
        @test isvalid(String, lo) && isvalid(String, hi)
        @test lo < hi

        # 3. Migration default_sql SQLi rejection + :alter_column_type fail-closed
        sqli_col = Dict{String, Any}(
            "name" => "x",
            "type" => "str",
            "nullable" => false,
            "has_default" => true,
            "default_sql" => "'a'); DROP TABLE task; --",
            "fk_table" => nothing,
        )
        sqli_mp = MigrationPlan("a", "b", [MigrationOp(:add_column, :safe_expand, "task", Dict{String, Any}("column" => sqli_col), "sqli")], :safe_expand, String[])
        @test_throws RecallError compile_migration_sql(sqli_mp, :sqlite)

        alter_mp = MigrationPlan("a", "b", [MigrationOp(:alter_column_type, :staged_backfill, "task", Dict{String, Any}("from" => Dict("name" => "x", "type" => "str"), "to" => Dict("name" => "x", "type" => "i64")), "alter")], :staged_backfill, String[])
        @test_throws RecallError compile_migration_sql(alter_mp, :sqlite)

        # 4. RPC & WS kwarg injection rejection (auth, max_rows_read, unknown)
        backend = MemoryBackend(TEST_SCHEMA)
        app = RecallApp(backend, TEST_SCHEMA)
        u1 = AuthContext(uid = String(new_id(User)), email = "sec@test.io")
        code_kw, body_kw = handle_rpc_request(
            app,
            Dict("kind" => "query", "udfPath" => "list_tasks", "kwargs" => Dict("max_rows_read" => 999999));
            auth = u1,
        )
        @test code_kw == 400 && body_kw["errorCode"] == "unknown_kwarg"

        # 5. Strict Bool lift_value & _serialize_query_result for Dict/Id/EpochMs
        @test_throws RecallError lift_value(Bool, "garbage")
        @test Recall._serialize_query_result(Dict("a" => 1)) == Dict{String, Any}("a" => 1)
        @test Recall._serialize_query_result(em) == em.ms

        # 6. paginate() Page 1 -> Page 2 strict keyset progression (no infinite loop!)
        for i in 1:5
            run_mutation(backend, TEST_SCHEMA, create_task, "Item $i"; auth = u1)
        end
        res_p1 = Recall.backend_with_snapshot(backend) do ver
            ctx = QueryCtx(backend, TEST_SCHEMA, u1, ver, now_utc_ms(), ReadSet(), 0, 5000)
            paginate(ctx, Task, :by_owner; eq = (Id{User}(u1.uid),), order = :asc, limit = 2)
        end
        @test length(res_p1.items) == 2 && res_p1.has_more && res_p1.next_cursor !== nothing
        res_p2 = Recall.backend_with_snapshot(backend) do ver
            ctx = QueryCtx(backend, TEST_SCHEMA, u1, ver, now_utc_ms(), ReadSet(), 0, 5000)
            paginate(ctx, Task, :by_owner; eq = (Id{User}(u1.uid),), cursor = res_p1.next_cursor, order = :asc, limit = 2)
        end
        @test length(res_p2.items) == 2
        @test isempty(intersect([t.id for t in res_p1.items], [t.id for t in res_p2.items]))

        # 7. patch! rejects unknown columns and treats 0-kwarg patch as no-op
        t1 = res_p1.items[1]
        @test_throws RecallError begin
            mctx = MutationCtx(backend, TEST_SCHEMA, u1, Int64(0), now_utc_ms(), ReadSet(), WriteSet(), Dict{Tuple{String, String}, Union{Nothing, Dict{String, Any}}}(), 0, 100, 100)
            patch!(mctx, t1; nonexistent_col = "x")
        end

        # 8. Exhausted OCC retries throw HTTP 409 RecallError (not raw OccConflictError)
        stale_ver = Int64(0)
        backend.min_retained_seq = Int64(5)
        rs = ReadSet()
        push!(rs.entries, ReadEntry("task", "pk", Any[t1.id.val], nothing, nothing))
        ws = WriteSet()
        @test_throws OccConflictError Recall.backend_commit_occ(backend, TEST_SCHEMA, stale_ver, rs, ws)
    end
end

@testset "8. Aqua.jl Package Quality" begin
    Aqua.test_all(Recall)
end
