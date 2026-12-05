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

@noinline _rc_arg_reset()::Nothing = ccall((:arg_reset, "recall"), Cvoid, ())
@noinline _rc_arg_str(s::Therapy.WasmTarget.WasmExternRef)::Nothing = ccall((:arg_str, "recall"), Cvoid, (Therapy.WasmTarget.WasmExternRef,), s)
@noinline _rc_arg_i64(v::Int64)::Nothing = ccall((:arg_i64, "recall"), Cvoid, (Int64,), v)
@noinline _rc_arg_i32(v::Int32)::Nothing = ccall((:arg_i32, "recall"), Cvoid, (Int32,), v)
@noinline _rc_arg_f64(v::Float64)::Nothing = ccall((:arg_f64, "recall"), Cvoid, (Float64,), v)
@noinline _rc_arg_bool(v::Int32)::Nothing = ccall((:arg_bool, "recall"), Cvoid, (Int32,), v)
@noinline _rc_arg_null()::Nothing = ccall((:arg_null, "recall"), Cvoid, ())
@noinline _rc_mut_invoke(p::Therapy.WasmTarget.WasmExternRef)::Nothing = ccall((:mut_invoke, "recall"), Cvoid, (Therapy.WasmTarget.WasmExternRef,), p)

@inline _push_mut_arg(v::String) = _rc_arg_str(Therapy.WasmTarget.to_js_string(v))
@inline _push_mut_arg(v::Recall.Id) = _rc_arg_str(Therapy.WasmTarget.to_js_string(v.val))
@inline _push_mut_arg(v::Recall.EpochMs) = _rc_arg_i64(v.ms)
@inline _push_mut_arg(v::Bool) = _rc_arg_bool(v ? Int32(1) : Int32(0))
@inline _push_mut_arg(v::Int64) = _rc_arg_i64(v)
@inline _push_mut_arg(v::Int32) = _rc_arg_i32(v)
@inline _push_mut_arg(v::Float64) = _rc_arg_f64(v)
@inline _push_mut_arg(::Nothing) = _rc_arg_null()

# Fixed-arity callable methods avoid Core._apply_iterate vararg splatting so
# WasmTarget compiles every mutation call site to zero-allocation WasmGC.
function (h::MutationHandle)()::Nothing
    _rc_arg_reset()
    _rc_mut_invoke(Therapy.WasmTarget.to_js_string(h.udf_path))
    return nothing
end
function (h::MutationHandle)(a)::Nothing
    _rc_arg_reset()
    _push_mut_arg(a)
    _rc_mut_invoke(Therapy.WasmTarget.to_js_string(h.udf_path))
    return nothing
end
function (h::MutationHandle)(a, b)::Nothing
    _rc_arg_reset()
    _push_mut_arg(a)
    _push_mut_arg(b)
    _rc_mut_invoke(Therapy.WasmTarget.to_js_string(h.udf_path))
    return nothing
end
function (h::MutationHandle)(a, b, c)::Nothing
    _rc_arg_reset()
    _push_mut_arg(a)
    _push_mut_arg(b)
    _push_mut_arg(c)
    _rc_mut_invoke(Therapy.WasmTarget.to_js_string(h.udf_path))
    return nothing
end
function (h::MutationHandle)(a, b, c, d)::Nothing
    _rc_arg_reset()
    _push_mut_arg(a)
    _push_mut_arg(b)
    _push_mut_arg(c)
    _push_mut_arg(d)
    _rc_mut_invoke(Therapy.WasmTarget.to_js_string(h.udf_path))
    return nothing
end
function (h::MutationHandle)(a, b, c, d, e)::Nothing
    _rc_arg_reset()
    _push_mut_arg(a)
    _push_mut_arg(b)
    _push_mut_arg(c)
    _push_mut_arg(d)
    _push_mut_arg(e)
    _rc_mut_invoke(Therapy.WasmTarget.to_js_string(h.udf_path))
    return nothing
end

struct _QueryBinding
    data_sig_id::UInt64
    loading_sig_id::UInt64
    err_sig_id::UInt64
    row_type::DataType
    udf_path::String
    kwargs::Dict{String, Any}
end

struct _MutationBinding
    pending_sig_id::UInt64
    err_sig_id::UInt64
    udf_path::String
end

const _QUERY_BINDINGS = Dict{UInt64, _QueryBinding}()
const _MUTATION_BINDINGS = Dict{UInt64, _MutationBinding}()

function _pull_field_expr(FT, col_expr, row_sym)
    if FT isa Union && Nothing <: FT
        inner = FT.a === Nothing ? FT.b : FT.a
        inner_expr = _pull_field_expr(inner, col_expr, row_sym)
        return :(_rc_is_null($col_expr, $row_sym) != Int32(0) ? nothing : $inner_expr)
    elseif FT === String
        return :(_WT.from_js_string(_rc_str($col_expr, $row_sym)))
    elseif FT <: Recall.Id
        return :($FT(_WT.from_js_string(_rc_str($col_expr, $row_sym))))
    elseif FT === Recall.EpochMs
        return :($(Recall.EpochMs)(_rc_i64($col_expr, $row_sym)))
    elseif FT === Bool
        return :(_rc_i32($col_expr, $row_sym) != Int32(0))
    elseif FT === Int64
        return :(_rc_i64($col_expr, $row_sym))
    elseif FT === Int32
        return :(_rc_i32($col_expr, $row_sym))
    elseif FT === Float64
        return :(_rc_f64($col_expr, $row_sym))
    else
        error("RecallTherapyExt: unsupported @table field type $(FT) in pull-cursor decoder")
    end
end

function _recall_phase2_exprs(analysis, sig_idx, _island_mod)
    extra_p2 = Expr[]
    extra_keep = Expr[]
    matched = Tuple{Int, _QueryBinding}[]
    matched_muts = Tuple{Int, Int, _MutationBinding}[]
    for sig in analysis.signals
        qb = get(_QUERY_BINDINGS, sig.id, nothing)
        if qb !== nothing
            didx = get(sig_idx, qb.data_sig_id, nothing)
            didx !== nothing && push!(matched, (didx, qb))
        end
        mb = get(_MUTATION_BINDINGS, sig.id, nothing)
        if mb !== nothing
            pidx = get(sig_idx, mb.pending_sig_id, nothing)
            eidx = get(sig_idx, mb.err_sig_id, nothing)
            if pidx !== nothing && eidx !== nothing
                push!(matched_muts, (pidx, eidx, mb))
            end
        end
    end
    isempty(matched) && isempty(matched_muts) && return (extra_p2, extra_keep)

    if !isempty(matched)
        push!(extra_p2, quote
            @noinline _rc_bind_rows(qid_idx::Int32)::Int32 = ccall((:bind_rows, "recall"), Int32, (Int32,), qid_idx)
            @noinline _rc_i32(col::Int32, row::Int32)::Int32 = ccall((:i32, "recall"), Int32, (Int32, Int32), col, row)
            @noinline _rc_i64(col::Int32, row::Int32)::Int64 = ccall((:i64, "recall"), Int64, (Int32, Int32), col, row)
            @noinline _rc_f64(col::Int32, row::Int32)::Float64 = ccall((:f64, "recall"), Float64, (Int32, Int32), col, row)
            @noinline _rc_str(col::Int32, row::Int32)::_WT.WasmExternRef = ccall((:str, "recall"), _WT.WasmExternRef, (Int32, Int32), col, row)
            @noinline _rc_is_null(col::Int32, row::Int32)::Int32 = ccall((:is_null, "recall"), Int32, (Int32, Int32), col, row)
        end)
    end

    for (didx, qb) in matched
        T = qb.row_type
        fnames = fieldnames(T)
        ftypes = fieldtypes(T)
        lidx = get(sig_idx, qb.loading_sig_id, nothing)
        eidx = get(sig_idx, qb.err_sig_id, nothing)

        field_exprs = Expr[_pull_field_expr(ftypes[k], Int32(k - 1), :_r) for k in eachindex(fnames)]
        push_sym = Symbol("_recall_push_s$(didx)")
        push_name = "_recall_push_s$(didx)"
        err_sym = Symbol("_recall_err_s$(didx)")
        err_name = "_recall_err_s$(didx)"
        data_setter = Symbol("_S$(didx)")

        set_loading_false = lidx === nothing ? :(nothing) : :($(Symbol("_S$(lidx)"))()(false))
        set_err_empty = eidx === nothing ? :(nothing) : :($(Symbol("_S$(eidx)"))()(""))
        set_err_msg = eidx === nothing ? :(nothing) : :($(Symbol("_S$(eidx)"))()(_WT.from_js_string(_Therapy._wasm_dom_take_str())))

        push!(extra_p2, quote
            Base.@ccallable $push_name function $push_sym(qid_idx::Int32)::Nothing
                @noinline
                n = _rc_bind_rows(qid_idx)
                rows = Vector{$T}(undef, Int(n))
                _r = Int32(0)
                while _r < n
                    @inbounds rows[Int(_r) + 1] = $T($(field_exprs...))
                    _r += Int32(1)
                end
                _batch_start()
                $data_setter()(rows)
                $set_loading_false
                $set_err_empty
                _batch_end()
                return nothing
            end

            Base.@ccallable $err_name function $err_sym()::Nothing
                @noinline
                _batch_start()
                $set_loading_false
                $set_err_msg
                _batch_end()
                return nothing
            end
        end)
        push!(extra_keep, :($push_sym(Int32(0))))
        push!(extra_keep, :($err_sym()))
    end

    for (pidx, eidx, _mb) in matched_muts
        mp_sym = Symbol("_recall_mut_state_s$(pidx)")
        mp_name = "_recall_mut_state_s$(pidx)"
        p_setter = Symbol("_S$(pidx)")
        e_setter = Symbol("_S$(eidx)")
        push!(extra_p2, quote
            Base.@ccallable $mp_name function $mp_sym(pending_flag::Int32)::Nothing
                @noinline
                _batch_start()
                $p_setter()(pending_flag != Int32(0))
                $e_setter()(_WT.from_js_string(_Therapy._wasm_dom_take_str()))
                _batch_end()
                return nothing
            end
        end)
        push!(extra_keep, :($mp_sym(Int32(0))))
    end
    return (extra_p2, extra_keep)
end

function _safe_script_json(val)::String
    s = JSON.json(val)
    s = replace(s, "<" => "\\u003c")
    s = replace(s, ">" => "\\u003e")
    s = replace(s, "&" => "\\u0026")
    s = replace(s, "\u2028" => "\\u2028")
    s = replace(s, "\u2029" => "\\u2029")
    return s
end

function _recall_hydrate_js(analysis, sig_idx, _component_name)
    lines = String[]
    for sig in analysis.signals
        qb = get(_QUERY_BINDINGS, sig.id, nothing)
        if qb !== nothing
            didx = get(sig_idx, qb.data_sig_id, nothing)
            if didx !== nothing
                cols_json = _safe_script_json([String(fn) for fn in fieldnames(qb.row_type)])
                kw_json = _safe_script_json(qb.kwargs)
                udf_json = _safe_script_json(qb.udf_path)
                push!(lines, "(function(){if(!window.__recall)return;var sub=window.__recall.subscribe($(udf_json),[],$(kw_json),function(){ex._recall_push_s$(didx)(Number(sub.qid.slice(1))|0);_io.present();},function(code,msg){_io._st.s=String((code||'error')+': '+(msg||''));ex._recall_err_s$(didx)();_io.present();});window.__recall.setColumns(sub.qid,$(cols_json));island._therapyUnsubs.push(sub.unsub);})();")
            end
        end
        mb = get(_MUTATION_BINDINGS, sig.id, nothing)
        if mb !== nothing
            pidx = get(sig_idx, mb.pending_sig_id, nothing)
            if pidx !== nothing
                udf_json = _safe_script_json(mb.udf_path)
                push!(lines, "(function(){if(!_io._rcMutHooks)return;var _u=$(udf_json);var _fn=function(pend,errMsg){_io._st.s=errMsg?String(errMsg):'';ex._recall_mut_state_s$(pidx)(pend?1:0);_io.present();};_io._rcMutHooks.set(_u,_fn);island._therapyUnsubs.push(function(){_io._rcMutHooks.delete(_u);});})();")
            end
        end
    end
    return lines
end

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
  var ws = null, wsBase = '', nextSubId = 1, nextReqId = 1, lastSeq = 0, lastState = 'disconnected', reconnectDelay = 1000;
  var hiddenTimer = null, idleTimer = null, reconnectTimer = null;
  var subs = new Map(), pendingMods = [], batchTimer = null, pendingMuts = new Map();
  var colBuf = new Map(), colSchemas = new Map(), frameListeners = [], statusListeners = [];
  function emitFrame(dir, msg) {
    for (var i = 0; i < frameListeners.length; i++) { try { frameListeners[i](dir, msg); } catch {} }
  }
  function emitStatus(state) {
    lastState = state;
    for (var i = 0; i < statusListeners.length; i++) { try { statusListeners[i](state, lastSeq); } catch {} }
  }
  function sendFrame(obj) {
    emitFrame('out', obj);
    ws.send(JSON.stringify(obj));
  }

  function recallBase() {
    var attr = document.documentElement.getAttribute('data-recall-base');
    if (attr) {
      var clean = String(attr).replace(/\/+$/, '');
      if (clean.charAt(0) === '/' && clean.charAt(1) !== '/' && clean.indexOf('@') === -1 && clean.indexOf('\\') === -1) {
        return clean;
      }
    }
    return bp + '/_recall';
  }
  function wsUrl() {
    var proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    return proto + '//' + location.host + recallBase() + '/ws';
  }
  function rpcUrl() { return recallBase() + '/rpc'; }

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
    var curBase = recallBase();
    if (ws && wsBase !== curBase) {
      try { ws.close(1000, 'base_changed'); } catch {}
      ws = null;
    }
    if (ws && (ws.readyState === 0 || ws.readyState === 1)) return;
    if (reconnectTimer) { clearTimeout(reconnectTimer); reconnectTimer = null; }
    wsBase = curBase;
    emitStatus('connecting');
    var sock = new WebSocket(wsUrl());
    ws = sock;
    sock.onopen = function() {
      if (ws !== sock) return;
      reconnectDelay = 1000;
      resetIdle();
      emitStatus('connected');
      // Full active subscription snapshot replaces any pre-open queued adds
      pendingMods.length = 0;
      if (batchTimer) { clearTimeout(batchTimer); batchTimer = null; }
      var mods = [];
      subs.forEach(function(s, qid){ mods.push({ type: 'Add', queryId: qid, udfPath: s.udfPath, args: s.args, kwargs: s.kwargs }); });
      if (mods.length) sendFrame({ type: 'ModifyQuerySet', lastSeq: lastSeq, modifications: mods });
    };
    sock.onmessage = function(ev) {
      if (ws !== sock) return;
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
    sock.onclose = function(e) {
      if (ws !== sock) return;
      ws = null;
      // Reject all in-flight WS mutations so callers never hang forever
      pendingMuts.forEach(function(p) { try { p.reject(new Error('connection_closed: WebSocket closed (' + e.code + ')')); } catch {} });
      pendingMuts.clear();
      emitStatus('disconnected');
      if (e.code === 4409) window.dispatchEvent(new CustomEvent('recall:reload_required'));
      if (e.code !== 1000 && e.code !== 4001 && e.code !== 4409 && e.code !== 4410 && subs.size > 0 && document.visibilityState !== 'hidden') {
        var wait = reconnectDelay;
        reconnectDelay = Math.min(30000, reconnectDelay * 2);
        reconnectTimer = setTimeout(ensureWs, wait);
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
        colSchemas.delete(qid);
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
    onFrame: function(cb) {
      frameListeners.push(cb);
      return function() { var i = frameListeners.indexOf(cb); if (i >= 0) frameListeners.splice(i, 1); };
    },
    onStatus: function(cb) {
      statusListeners.push(cb);
      try { cb(lastState, lastSeq); } catch {}
      return function() { var i = statusListeners.indexOf(cb); if (i >= 0) statusListeners.splice(i, 1); };
    },
    recallBase: recallBase,
    _buf: colBuf
  };
  window.__tw_ext = window.__tw_ext || {};
  window.__tw_ext.Recall = function(_el, _io) {
    var curRows = [];
    var curCols = null;
    var argBuf = [];
    var mutHooks = new Map();
    _io._rcMutHooks = mutHooks;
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
        arg_f64: function(n) { argBuf.push(Number(n)); },
        arg_bool: function(n) { argBuf.push(!!n); },
        arg_null: function() { argBuf.push(null); },
        mut_invoke: function(udfPath) {
          var u = String(udfPath);
          var args = argBuf.slice();
          argBuf = [];
          var hook = mutHooks.get(u);
          if (hook) { try { hook(true, ''); } catch {} }
          mutate(u, args, {}).then(function() {
            var h = mutHooks.get(u);
            if (h) { try { h(false, ''); } catch {} }
          }, function(err) {
            var h = mutHooks.get(u);
            if (h) { try { h(false, (err && err.message) ? err.message : String(err)); } catch {} }
          });
        }
      }
    };
  };
})();
"""
end

function _header_val(req, name::AbstractString)::String
    lname = lowercase(String(name))
    for (k, v) in req.headers
        lowercase(String(k)) == lname && return String(v)
    end
    return ""
end

function _is_same_origin(req)::Bool
    origin = _header_val(req, "origin")
    isempty(origin) && return true
    host = lowercase(_header_val(req, "host"))
    isempty(host) && return false
    m = match(r"^https?://([^/]+)$"i, strip(origin))
    m === nothing && return false
    return lowercase(m.captures[1]) == host
end

"""
    Recall.mount!(app::Therapy.App, recall_app::Recall.RecallApp; auth_resolver = req -> nothing, dev_mode = false)

Mount Recall into a `Therapy.App`:
1. Registers the `"recall"` `Therapy.HostExtension` (Columnar Pull-Cursor bridge + single `recall_client_js()` runtime injection)
2. Adds Recall HTTP middleware (`/_recall/rpc` with CSRF Origin + JSON Content-Type guard, and in `dev_mode`: `/_recall/status`, `/_recall/schema`, `/_recall/plan`)
3. Registers `Therapy.websocket("/_recall/ws", ...)` with per-request `Sec-WebSocket-Key` auth resolution and CSWSH Origin enforcement.
"""
function Recall.mount!(
    app::Therapy.App,
    recall_app::Recall.RecallApp;
    auth_resolver::Function = (_req) -> nothing,
    dev_mode::Bool = false,
    base_path::AbstractString = "/_recall",
)
    bp = rstrip(String(base_path), '/')
    if isdefined(Therapy, :register_host_extension!) && isdefined(Therapy, :HostExtension)
        Therapy.register_host_extension!(Therapy.HostExtension(
            name = "Recall",
            host_modules = ["recall"],
            runtime_js = recall_client_js,
            phase2_exprs = _recall_phase2_exprs,
            hydrate_js = _recall_hydrate_js,
        ))
    end

    # HTTP middleware for $(bp)/*
    recall_mw = function (handler)
        return function (req)
            target = String(req.target)
            path = split(target, "?")[1]
            if path == "$(bp)/rpc" && uppercase(String(req.method)) == "POST"
                ct = lowercase(_header_val(req, "content-type"))
                if !occursin("application/json", ct)
                    return Therapy.json_response(Dict("ok" => false, "errorCode" => "invalid_content_type", "errorMessage" => "Content-Type must be application/json"); status = 415)
                end
                if !_is_same_origin(req)
                    return Therapy.json_response(Dict("ok" => false, "errorCode" => "forbidden_origin", "errorMessage" => "Cross-origin RPC rejected"); status = 403)
                end
                auth = auth_resolver(req)
                body = Therapy.json_body(req)
                body === nothing && return Therapy.json_response(Dict("ok" => false, "errorCode" => "empty_body"); status = 400)
                st, payload = Recall.handle_rpc_request(recall_app, body; auth = auth, dev_mode = dev_mode)
                return Therapy.json_response(payload; status = st, headers = ["Cache-Control" => "private, no-store"])
            elseif dev_mode && path == "$(bp)/status" && uppercase(String(req.method)) == "GET"
                return Therapy.json_response(Recall.status_payload(recall_app); headers = ["Cache-Control" => "no-store"])
            elseif dev_mode && path == "$(bp)/schema" && uppercase(String(req.method)) == "GET"
                sd = Recall.schema_to_dict(recall_app.schema)
                mp = Recall.plan(recall_app.schema)
                sd["sqlite_ddl"] = Recall.compile_migration_sql(mp, :sqlite)
                sd["postgres_ddl"] = Recall.compile_migration_sql(mp, :postgres)
                return Therapy.json_response(sd; headers = ["Cache-Control" => "no-store"])
            elseif dev_mode && path == "$(bp)/plan" && uppercase(String(req.method)) == "GET"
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

    # Per-request WebSocket auth keyed by Sec-WebSocket-Key (zero shared-slot race)
    # + CSWSH Origin enforcement before upgrade.
    ws_auth_lock = ReentrantLock()
    ws_auth_by_key = Dict{String, Any}()
    ws_auth_mw = function (next)
        return function (req)
            if !_is_same_origin(req)
                return Therapy.HTTP.Response(403, ["Content-Type" => "text/plain"], "Forbidden WebSocket origin")
            end
            ws_key = _header_val(req, "sec-websocket-key")
            auth_val = auth_resolver(req)
            if !isempty(ws_key)
                lock(ws_auth_lock) do
                    ws_auth_by_key[ws_key] = auth_val
                end
            end
            try
                return next(req)
            finally
                if !isempty(ws_key)
                    lock(ws_auth_lock) do
                        delete!(ws_auth_by_key, ws_key)
                    end
                end
            end
        end
    end
    Therapy.websocket("$(bp)/ws"; middleware = Function[ws_auth_mw]) do ws
        ws_auth = nothing
        if hasproperty(ws, :request) && ws.request !== nothing
            ws_key = _header_val(ws.request, "sec-websocket-key")
            if !isempty(ws_key)
                ws_auth = lock(ws_auth_lock) do
                    pop!(ws_auth_by_key, ws_key, nothing)
                end
            else
                ws_auth = auth_resolver(ws.request)
            end
        end
        cid = string(UUIDs.uuid4())
        Recall.register_client!(recall_app.broker, cid, frame -> begin
            try Therapy.HTTP.WebSockets.send(ws, frame) catch end
            nothing
        end)
        try
            for raw in ws
                s = String(raw)
                if ncodeunits(s) > 65536
                    Therapy.HTTP.WebSockets.send(ws, JSON.json(Dict("type" => "Error", "errorCode" => "frame_too_large", "errorMessage" => "WebSocket frame exceeds 64 KiB limit")))
                    continue
                end
                msg = try
                    JSON.parse(s)
                catch
                    Therapy.HTTP.WebSockets.send(ws, JSON.json(Dict("type" => "Error", "errorCode" => "invalid_json", "errorMessage" => "Malformed JSON frame")))
                    continue
                end
                if !(msg isa AbstractDict)
                    Therapy.HTTP.WebSockets.send(ws, JSON.json(Dict("type" => "Error", "errorCode" => "invalid_frame", "errorMessage" => "Frame must be a JSON object")))
                    continue
                end
                resp = Recall.handle_sync_message!(recall_app.broker, cid, msg; auth = ws_auth, dev_mode = dev_mode)
                Therapy.HTTP.WebSockets.send(ws, JSON.json(resp))
            end
        catch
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
function Recall.use_query(::Type{Vector{T}}, fn; kwargs...) where {T}
    data, _set_data = Therapy.create_signal(T[])
    loading, _set_loading = Therapy.create_signal(true)
    err, _set_err = Therapy.create_signal("")
    _QUERY_BINDINGS[data.signal.id] = _QueryBinding(
        data.signal.id,
        loading.signal.id,
        err.signal.id,
        T,
        String(nameof(fn)),
        Dict{String, Any}(String(k) => v for (k, v) in kwargs),
    )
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
    udf = String(nameof(fn))
    _MUTATION_BINDINGS[pending.signal.id] = _MutationBinding(
        pending.signal.id,
        err.signal.id,
        udf,
    )
    return (MutationHandle{typeof(fn)}(udf), pending, err)
end

end # module RecallTherapyExt
