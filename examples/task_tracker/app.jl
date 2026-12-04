using Therapy
using Recall

include(joinpath(@__DIR__, "src", "schema.jl"))

function create_task_tracker_app()
    backend = Recall.MemoryBackend(SCHEMA)
    recall_app = Recall.RecallApp(backend, SCHEMA; target = :edge)
    seed_demo_tasks!(recall_app)

    app = App(
        routes_dir = joinpath(@__DIR__, "src", "routes"),
        title = "Recall.jl Task Tracker",
        base_path = get(ENV, "SNAPSHOT_BASE_PATH", ""),
    )
    Recall.mount!(app, recall_app; dev_mode = true)
    return app, recall_app
end

if abspath(PROGRAM_FILE) == @__FILE__
    port = parse(Int, get(ENV, "PORT", "8090"))
    host = get(ENV, "HOST", "127.0.0.1")
    app, _ = create_task_tracker_app()
    if length(ARGS) >= 1 && ARGS[1] == "build"
        Therapy.build(app)
    else
        println("Recall.jl Task Tracker running at http://$(host):$(port)")
        Therapy.serve(app; host = host, port = port)
    end
end
