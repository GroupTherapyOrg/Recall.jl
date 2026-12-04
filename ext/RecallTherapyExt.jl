module RecallTherapyExt

using Recall
using Therapy
using JSON
using UUIDs

# Zero-state value handle returned by `use_mutation(fn)` so Therapy's closure
# rebinding (`_KFH_CAP_*`) compiles cleanly through WasmTarget's TrimVerifier.
struct MutationHandle{F}
    udf_path::String
end

(h::MutationHandle)(args...; kwargs...) = (h.udf_path, args, kwargs)

"""
    recall_client_js() -> String

Compact (~3.5 KB) multiplexed WebSocket + Columnar Pull-Cursor browser runtime
persisted on `window.__recall` across Astro View Transitions:
- Speaks Convex sync grammar (ModifyQuerySet / Transition / Mutation / MutationResponse)
- Micro-batches mount subscriptions over 16ms (20 widgets = 1 frame / 1 DO row)
- Closes idle sockets after 5 min `hidden` or 30 min inactivity & catches up on focus
- Surfaces `ReloadRequired` (4409) & `ReauthRequired` cleanly
"""
function recall_client_js()::String
    return raw"""
(function(){
  if (window.__recall) return;
  var bp = (document.documentElement.getAttribute('data-base-path') || '').replace(/\/+$/, '');
  var ws = null, nextSubId = 1, nextReqId = 1, lastSeq = 0, hiddenTimer = null, idleTimer = null;
  var subs = new Map(), pendingMods = [], batchTimer = null, pendingMuts = new Map();
  var colBuf = new Map(), colSchemas = new Map(), frameListeners = [], statusListeners = [];
  function emitFrame(dir, msg) {
    for (var i = 0; i < frameListeners.length; i++) { try { frameListeners[i](dir, msg); } catch {} }
  }
  function emitStatus(state) {
    for (var i = 0; i < statusListeners.length; i++) { try { statusListeners[i](state, lastSeq); } catch {} }
  }
  function sendFrame(obj) {
    emitFrame('out', obj);
    ws.send(JSON.stringify(obj));
  }

  function wsUrl() {
    var proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    return proto + '//' + location.host + bp + '/_recall/ws';
  }
  function rpcUrl() { return bp + '/_recall/rpc'; }

  function resetIdle() {
    if (idleTimer) clearTimeout(idleTimer);
    idleTimer = setTimeout(function(){ if (ws && ws.readyState === 1) ws.close(1000, 'idle'); }, 30 * 60 * 1000);
  }
  document.addEventListener('visibilitychange', function(){
    if (document.visibilityState === 'hidden') {
      hiddenTimer = setTimeout(function(){ if (ws && ws.readyState === 1) ws.close(1000, 'hidden'); }, 5 * 60 * 1000);
    } else {
      if (hiddenTimer) { clearTimeout(hiddenTimer); hiddenTimer = null; }
      if (subs.size > 0) ensureWs();
    }
  });

  function flushMods() {
    batchTimer = null;
    if (!pendingMods.length || !ws || ws.readyState !== 1) return;
    var mods = pendingMods.splice(0, pendingMods.length);
    sendFrame({ type: 'ModifyQuerySet', modifications: mods });
  }
  function queueMod(mod) {
    pendingMods.push(mod);
    if (!batchTimer) batchTimer = setTimeout(flushMods, 16);
  }

  function ensureWs() {
    if (ws && (ws.readyState === 0 || ws.readyState === 1)) return;
    emitStatus('connecting');
    ws = new WebSocket(wsUrl());
    ws.onopen = function() {
      resetIdle();
      emitStatus('connected');
      var mods = [];
      subs.forEach(function(s, qid){ mods.push({ type: 'Add', queryId: qid, udfPath: s.udfPath, args: s.args, kwargs: s.kwargs }); });
      if (mods.length) sendFrame({ type: 'ModifyQuerySet', lastSeq: lastSeq, modifications: mods });
      flushMods();
    };
    ws.onmessage = function(ev) {
      resetIdle();
      var msg; try { msg = JSON.parse(ev.data); } catch { return; }
      emitFrame('in', msg);
      if (msg.type === 'Transition') {
        if (typeof msg.endVersion === 'number') { lastSeq = msg.endVersion; emitStatus('connected'); }
        (msg.modifications || []).forEach(function(m) {
          var s = subs.get(String(m.queryId));
          if (!s) return;
          if (m.type === 'QueryUpdated') {
            colBuf.set(String(m.queryId), Array.isArray(m.value) ? m.value : (m.value == null ? [] : [m.value]));
            s.onData(m.value);
          } else if (m.type === 'QueryFailed') {
            s.onError(m.errorCode || 'query_failed', m.errorMessage || '');
          }
        });
      } else if (msg.type === 'MutationResponse') {
        if (typeof msg.ts === 'number') { lastSeq = Math.max(lastSeq, msg.ts); emitStatus('connected'); }
        var p = pendingMuts.get(msg.requestId);
        if (p) {
          pendingMuts.delete(msg.requestId);
          if (msg.success) p.resolve(msg.result);
          else p.reject(new Error((msg.errorCode || 'error') + ': ' + (msg.errorMessage || '')));
        }
      } else if (msg.type === 'ReloadRequired') {
        window.dispatchEvent(new CustomEvent('recall:reload_required', { detail: msg }));
      } else if (msg.type === 'ReauthRequired') {
        window.dispatchEvent(new CustomEvent('recall:reauth_required', { detail: msg }));
      }
    };
    ws.onclose = function(e) {
      emitStatus('disconnected');
      if (e.code === 4409) window.dispatchEvent(new CustomEvent('recall:reload_required'));
      if (e.code !== 1000 && e.code !== 4001 && e.code !== 4409 && e.code !== 4410 && subs.size > 0 && document.visibilityState !== 'hidden') {
        setTimeout(ensureWs, 1000);
      }
    };
  }

  function subscribe(udfPath, args, kwargs, onData, onError) {
    var qid = 'q' + (nextSubId++);
    subs.set(qid, { udfPath: udfPath, args: args || [], kwargs: kwargs || {}, onData: onData, onError: onError || function(){} });
    ensureWs();
    if (ws && ws.readyState === 1) queueMod({ type: 'Add', queryId: qid, udfPath: udfPath, args: args || [], kwargs: kwargs || {} });
    return {
      qid: qid,
      unsub: function() {
        subs.delete(qid);
        colBuf.delete(qid);
        if (ws && ws.readyState === 1) queueMod({ type: 'Remove', queryId: qid });
      }
    };
  }

  function mutate(udfPath, args, kwargs) {
    if (ws && ws.readyState === 1) {
      var rid = nextReqId++;
      return new Promise(function(resolve, reject){
        pendingMuts.set(rid, { resolve: resolve, reject: reject });
        sendFrame({ type: 'Mutation', requestId: rid, udfPath: udfPath, args: args || [], kwargs: kwargs || {} });
      });
    }
    return fetch(rpcUrl(), {
      method: 'POST',
      credentials: 'same-origin',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ kind: 'mutation', udfPath: udfPath, args: args || [], kwargs: kwargs || {} })
    }).then(function(r){ return r.json(); }).then(function(j){
      if (!j.ok) throw new Error((j.errorCode || 'error') + ': ' + (j.errorMessage || ''));
      return j.result;
    });
  }

  window.__recall = {
    subscribe: subscribe,
    mutate: mutate,
    setColumns: function(qid, cols) { colSchemas.set(String(qid), Array.isArray(cols) ? cols : []); },
    onFrame: function(cb) { frameListeners.push(cb); },
    onStatus: function(cb) { statusListeners.push(cb); },
    _buf: colBuf
  };
  window.__tw_ext = window.__tw_ext || {};
  window.__tw_ext.Recall = function(_el, _io) {
    var curRows = [];
    var curCols = null;
    var argBuf = [];
    function colVal(col, row) {
      var r = curRows[row];
      if (!r) return undefined;
      var k = (curCols && curCols[col] != null) ? curCols[col] : Object.keys(r)[col];
      return r[k];
    }
    return {
      recall: {
        bind_rows: function(qidIdx) { var k = 'q' + qidIdx; curRows = colBuf.get(k) || []; curCols = colSchemas.get(k) || null; return curRows.length | 0; },
        i32: function(col, row) { var v = colVal(col, row); return (typeof v === 'boolean' ? (v ? 1 : 0) : Number(v || 0)) | 0; },
        i64: function(col, row) { var v = colVal(col, row); return BigInt(v == null ? 0 : v); },
        f64: function(col, row) { var v = colVal(col, row); return Number(v || 0); },
        str: function(col, row) { var v = colVal(col, row); return v == null ? '' : String(v); },
        is_null: function(col, row) { var v = colVal(col, row); return (v === null || v === undefined) ? 1 : 0; },
        arg_reset: function() { argBuf = []; },
        arg_str: function(s) { argBuf.push(String(s)); },
        arg_i64: function(n) { argBuf.push(String(n)); },
        arg_i32: function(n) { argBuf.push(n | 0); },
        mut_invoke: function(udfPath) { mutate(String(udfPath), argBuf.slice(), {}); argBuf = []; }
      }
    };
  };
})();
"""
end

"""
    Recall.mount!(app::Therapy.App, recall_app::Recall.RecallApp; auth_resolver = req -> nothing, dev_mode = true)

Mount Recall into a `Therapy.App`:
1. Registers the `"recall"` `Therapy.HostExtension` (Columnar Pull-Cursor bridge)
2. Injects `recall-client.js` into `app.head_extra` (works in `dev`, `serve`, AND static `build`!)
3. Adds Recall HTTP middleware (`/_recall/rpc`, and in `dev_mode`: `/_recall/status`, `/_recall/schema`, `/_recall/plan`)
4. Registers `Therapy.websocket("/_recall/ws", ...; middleware = [ws_auth_mw])` so WebSocket
   upgrades enforce auth even though `handle_ws_upgrade` runs before `app.middleware`.
"""
function Recall.mount!(
    app::Therapy.App,
    recall_app::Recall.RecallApp;
    auth_resolver::Function = (_req) -> nothing,
    dev_mode::Bool = true,
)
    Therapy.register_host_extension!(Therapy.HostExtension(
        name = "Recall",
        host_modules = ["recall"],
        runtime_js = recall_client_js,
    ))

    script_tag = "<script>$(recall_client_js())</script>"
    if !occursin("window.__recall", app.head_extra)
        app.head_extra = isempty(app.head_extra) ? script_tag : (app.head_extra * "\n" * script_tag)
    end

    # HTTP middleware for /_recall/*
    recall_mw = function (handler)
        return function (req)
            target = String(req.target)
            path = split(target, "?")[1]
            if path == "/_recall/rpc" && uppercase(String(req.method)) == "POST"
                auth = auth_resolver(req)
                body = Therapy.json_body(req)
                body === nothing && return Therapy.json_response(Dict("ok" => false, "errorCode" => "empty_body"); status = 400)
                st, payload = Recall.handle_rpc_request(recall_app, body; auth = auth)
                return Therapy.json_response(payload; status = st, headers = ["Cache-Control" => "private, no-store"])
            elseif dev_mode && path == "/_recall/status" && uppercase(String(req.method)) == "GET"
                return Therapy.json_response(Recall.status_payload(recall_app); headers = ["Cache-Control" => "no-store"])
            elseif dev_mode && path == "/_recall/schema" && uppercase(String(req.method)) == "GET"
                sd = Recall.schema_to_dict(recall_app.schema)
                mp = Recall.plan(recall_app.schema)
                sd["sqlite_ddl"] = Recall.compile_migration_sql(mp, :sqlite)
                sd["postgres_ddl"] = Recall.compile_migration_sql(mp, :postgres)
                return Therapy.json_response(sd; headers = ["Cache-Control" => "no-store"])
            elseif dev_mode && path == "/_recall/plan" && uppercase(String(req.method)) == "GET"
                mp = Recall.plan(recall_app.schema)
                return Therapy.json_response(Dict(
                    "safety" => String(mp.safety),
                    "from_sha256" => mp.from_sha256,
                    "to_sha256" => mp.to_sha256,
                    "ops" => [Dict("kind" => String(o.kind), "safety" => String(o.safety), "table" => o.table, "reason" => o.reason) for o in mp.ops],
                    "warnings" => mp.warnings,
                ); headers = ["Cache-Control" => "no-store"])
            end
            return handler(req)
        end
    end
    pushfirst!(app.middleware, recall_mw)

    # WebSocket upgrade route with explicit auth context capture
    ws_auth_slot = Ref{Any}(nothing)
    ws_auth_mw = function (next)
        return function (req)
            ws_auth_slot[] = auth_resolver(req)
            return next(req)
        end
    end
    Therapy.websocket("/_recall/ws"; middleware = Function[ws_auth_mw]) do ws
        ws_auth = ws_auth_slot[]
        ws_auth_slot[] = nothing
        cid = string(UUIDs.uuid4())
        Recall.register_client!(recall_app.broker, cid, frame -> begin
            try Therapy.HTTP.WebSockets.send(ws, frame) catch end
            nothing
        end)
        try
            for raw in ws
                msg = JSON.parse(String(raw))
                resp = Recall.handle_sync_message!(recall_app.broker, cid, msg; auth = ws_auth)
                Therapy.HTTP.WebSockets.send(ws, JSON.json(resp))
            end
        finally
            Recall.unregister_client!(recall_app.broker, cid)
        end
    end
    return recall_app
end

"""
    use_query(::Type{Vector{T}}, fn; kwargs...) -> (data_sig, loading_sig, err_sig)

Inside a `Therapy.@island`: always creates a concrete `Signal{Vector{T}}` (never
`Union{Vector{T}, Nothing}`!) plus separate `loading::Signal{Bool}` and
`err::Signal{String}` signals so `KeyedForRuntime` & `WasmTarget.TrimVerifier`
stay 100% concrete and static `Therapy.build` never touches the DB.
"""
function Recall.use_query(::Type{Vector{T}}, _fn; kwargs...) where {T}
    data, _set_data = Therapy.create_signal(T[])
    loading, _set_loading = Therapy.create_signal(true)
    err, _set_err = Therapy.create_signal("")
    return (data, loading, err)
end

"""
    use_mutation(fn) -> (handle::MutationHandle, pending_sig, err_sig)

Ported from SolidJS/Leptos `create_action`: returns a zero-state `MutationHandle`
safe under Therapy's `_KFH_CAP_*` closure rebinding plus reactive `pending` & `err` signals.
"""
function Recall.use_mutation(fn::Function)
    pending, _set_pending = Therapy.create_signal(false)
    err, _set_err = Therapy.create_signal("")
    return (MutationHandle{typeof(fn)}(String(nameof(fn))), pending, err)
end

end # module RecallTherapyExt
