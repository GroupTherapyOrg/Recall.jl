# Typed schema and reactive database functions for the Recall Task Tracker example.
# Production apps keep the default `auth = :required`; this public demo opts into
# `auth = :public` so anyone can open two browser tabs and watch live sync immediately.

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
    clean_notes = notes === nothing ? nothing : (isempty(strip(notes)) ? nothing : String(strip(notes)))
    return insert!(ctx, Task; title = String(clean_title), done = false, notes = clean_notes)
end

@mutation auth = :public function toggle_task(ctx::MutationCtx, id::Id{Task})::Task
    task = get!(ctx, Task, id)
    return patch!(ctx, task; done = !task.done)
end

@mutation auth = :public function delete_task(ctx::MutationCtx, id::Id{Task})::Nothing
    return delete!(ctx, Task, id)
end

function seed_demo_tasks!(recall_app::RecallApp)
    qr = Recall.run_query(recall_app.backend, recall_app.schema, Recall.get_function_def(recall_app.registry, :query, :list_tasks))
    isempty(qr.result) || return nothing
    add_def = Recall.get_function_def(recall_app.registry, :mutation, :add_task)
    Recall.run_mutation(recall_app.backend, recall_app.schema, add_def, "Define typed tables with @table struct"; notes = "Compiles to STRICT SQLite and PostgreSQL DDL")
    Recall.run_mutation(recall_app.backend, recall_app.schema, add_def, "Open a second browser tab and toggle this item"; notes = "Pre-image + post-image invalidation pushes updates over /_recall/ws")
    Recall.run_mutation(recall_app.backend, recall_app.schema, add_def, "Inspect /_recall/status and live wire frames below"; notes = nothing)
    return nothing
end
