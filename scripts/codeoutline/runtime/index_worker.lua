local source = assert(xutils.realpath(debug.getinfo(1, 'S').source:sub(2))):gsub('\\', '/')
local scripts = assert(source:match('^(.*)/codeoutline/runtime/[^/]+$'))
package.path = scripts .. '/?.lua;' .. package.path
local service = require('codeoutline.service')
local memory = require('codeoutline.runtime.memory_trace')
local paths = require('codeoutline.shared.path')
local control = require('codeoutline.shared.control')
local documents = require('codeoutline.query.documents')
local lsp = require('codeoutline.protocol.lsp')
local navigation = require('codeoutline.query.navigation')
local pool = require('codeoutline.indexing.parse_pool')
require('codeoutline.query.completion') -- registers lsp_completion
service.configure({ watch = true })
local shared = assert(xshared.dict('codeoutline_control'))
local bm25 = shared:get('bm25_worker') and require('codeoutline.bm25.automatic')

local function execute(req)
    if navigation.handles(req.method) then
        if bm25 and req.method == 'lsp_definition' then req.bm25_definition = bm25.definition end
        return navigation.execute(req)
    end
    if req.method == 'lsp_close' then navigation.close(req.session); return true end
    if req.method == 'lsp_symbols' then
        local result = {}
        if req.limit <= 0 then return result end
        local needle = req.query:lower()
        for _, root in ipairs(req.roots) do
            local idx = service.resident(root)
            local files = {}
            for path in pairs(idx.files) do files[#files + 1] = path end
            table.sort(files)
            for _, rel in ipairs(files) do
                control.check()
                local rec, matched = idx.files[rel], false
                local path = idx:abs(rel)
                if not req.exclude[paths.key(path)] then
                    for i, node in ipairs(rec.nodes) do
                        if i % 128 == 0 then control.check() end
                        if node.qualified:lower():find(needle, 1, true) then matched = true; break end
                    end
                end
                if matched then
                    local canonical = xutils.realpath(path)
                    local doc = canonical and paths.contains(root, paths.normalize(canonical)) and documents.read(path)
                    if doc then
                        for _, symbol in ipairs(lsp.document_symbols(doc, false)) do
                            local name = symbol.containerName and (symbol.containerName .. '.' .. symbol.name) or symbol.name
                            if name:lower():find(needle, 1, true) then
                                if #result >= req.limit then return result end
                                result[#result + 1] = symbol
                            end
                        end
                    end
                end
            end
        end
        return result
    end
    local root = assert(paths.canonical(req.projectPath))
    assert(paths.allowed(req.allowedRoots, root), 'project path is outside allowed roots')
    if req.method == 'lsp_refresh' then
        service.configure({ max_projects = lsp.MAX_ROOTS })
        -- Navigation startup includes symbol preparation in the same scoped GC
        -- policy as cache loading. Symbol-only clients retain lazy preparation.
        local refresh = req.prepare_navigation and service.get or service.refresh
        local idx, second, stats = refresh(root, { full_interval = 45, paths = req.paths })
        if memory.enabled then
            stats = stats or second
            memory.record('refresh', { loaded = idx.cache_loaded, parsed = stats.parsed,
                unchanged = stats.unchanged, mode = stats.mode, saved = stats.cache_saved, generation = idx.generation })
        end
        return true
    elseif req.method == 'explore' or req.method == 'callers' or req.method == 'type_hierarchy' or req.method == 'type_references' or req.method == 'affected' then
        local text, info = service[req.method](root, req.method == 'affected' and req.files or req.query, { budget = req.budget, depth = req.depth,
            max_nodes = req.max_nodes, direction = req.direction, bm25_match = req.bm25_match, request_deadline = req.deadline,
            search_bm25 = req.method == 'explore' and bm25 and bm25.explore or nil })
        return { text = text, truncated = info.truncated or false, coverage = info.coverage,
            resolution = info.resolution, generation = info.generation, refresh = info.refresh, bm25 = info.bm25 }
    elseif req.method == 'status' then return service.status(root)
    elseif req.method == 'rebuild' then return service.rebuild(root)
    else error('unknown operation') end
end

-- Execute serially until per-file commits allow safe short-job interleaving.
-- Each job runs in a coroutine so a full refresh can wait for the parse
-- threads; jobs arriving meanwhile queue behind it.
local queue, active = {}, nil
-- Every external reply can release temporary analysis, including errors and
-- cancellation. Retain one pending timer and yield between collection steps.
local function gc_option(name, default, minimum)
    local value = tonumber(os.getenv(name) or '')
    if not value or value ~= value or math.abs(value) == math.huge then return default end
    return math.max(minimum, math.floor(value))
end
local gc_every = gc_option('CODEOUTLINE_LSP_GC_EVERY', 1, 0)
local requests = 0
local gc_delay_ms = gc_option('CODEOUTLINE_LSP_GC_DELAY_MS', 1, 0)
local gc_step_kb = gc_option('CODEOUTLINE_LSP_GC_STEP_KB', 8192, 1)
local pressure_kb = gc_option('CODEOUTLINE_LSP_GC_PRESSURE_KB', 65536, 0)
local live_kb, navigation_job
local function collect_step(busy)
    local pending = service.collect(gc_step_kb)
    if not pending then live_kb = collectgarbage('count') end
    if busy then memory.record('pressure_gc')
    elseif not pending then memory.record('idle_gc_done') end
    return pending
end
local timer_gc = require('codeoutline.runtime.idle_gc').new({
    delay_ms = gc_delay_ms,
    busy = function() return active ~= nil or #queue > 0 end,
    request = service.request_collection,
    step = collect_step,
})

local function run(id, req, reply)
    navigation_job = navigation.handles(req.method)
    if navigation_job and not live_kb then live_kb = collectgarbage('count') end
    if memory.enabled then memory.begin(id, req, #queue) end
    if req.queue_until then assert(xthread.post(1, 'worker_started', id)) end
    -- Draft text applies even to a cancelled request: the session counts it as sent.
    if req.session and req.open then
        local synced, err = pcall(navigation.sync, req)
        if not synced then io.stderr:write('[codeoutline lsp] ', tostring(err), '\n') end
    end
    if req.method == 'lsp_warm' then req.deadline = math.min(req.deadline, xtimer.now_ms() + 5000) end
    control.callback = function()
        if shared:get('shutdown') or shared:get('cancel:' .. id) then error(control.cancelled(), 0) end
        if xtimer.now_ms() > req.deadline then error(control.deadline(), 0) end
    end
    local ok, result = pcall(function() control.check(); return execute(req) end)
    control.callback = nil
    if memory.enabled then memory.finish(ok) end
    if not ok then result = tostring(result) end
    shared:delete('cancel:' .. id)
    if reply then
        assert(_thread_replys[reply.router](reply.co, reply.sk, 'run_rpc', ok, result))
    else
        assert(xthread.post(1, 'worker_result', id, ok, result))
    end
    requests = requests + 1
    if gc_every > 0 and requests % gc_every == 0 then
        timer_gc.schedule()
    elseif timer_gc.pending() then
        timer_gc.schedule()
    end
end

local function resume(...)
    local ok, err = coroutine.resume(active, ...)
    if not ok then io.stderr:write('[codeoutline] index job failed: ', tostring(err), '\n') end
    if coroutine.status(active) == 'dead' then
        active = nil
        pool.bind(nil)
        -- Sustained navigation may repeatedly cancel the idle timer. Advance
        -- at most one step after the reply and after releasing the job stack.
        if navigation_job and gc_every > 0 and requests % gc_every == 0 and pressure_kb > 0
            and collectgarbage('count') >= live_kb + pressure_kb then
            service.request_collection()
            collect_step(true)
        end
    end
end

local function pump()
    while not active and #queue > 0 do
        local item = table.remove(queue, 1)
        active = coroutine.create(run)
        pool.bind(active)
        resume(item[1], item[2], item[3])
    end
end

return {
    __init = function()
        assert(xnet.init())
        xtimer.init()
        pool.configure(scripts .. '/codeoutline/runtime/parse_worker.lua', pool.configured_threads())
        if bm25 then bm25.configure(scripts .. '/codeoutline/runtime/bm25_worker.lua') end
        assert(xthread.post(1, 'worker_ready'))
    end,
    -- A suspended job still holds its project: sweeping waits for it. Idle
    -- ticks also collect garbage, a step at a time (see service.collect).
    __update = function()
        if bm25 and bm25.expire_lookup() and active then resume(false); pump() end
        pool.sweep()
        if not active and #queue == 0 then
            if bm25 then bm25.pump() end
            service.sweep()
            -- Timer callbacks own pending cycles. Retain idle collection for
            -- allocations/dropped projects that happen after a timer finishes.
            if not timer_gc.pending() then
                service.collect()
            end
        end
    end,
    __thread_handle = function(router, op, id, req, failure, rpc_request)
        if type(router) == 'string' and req == 'run_rpc' then
            -- RPC wire: router, coroutine id, session key, method, job id, request.
            timer_gc.suspend()
            queue[#queue + 1] = { failure, rpc_request, { router = router, co = op, sk = id } }
            pump()
        elseif op == 'run' then
            timer_gc.suspend()
            queue[#queue + 1] = { id, req }
            pump()
        elseif op == 'parsed' then
            -- (token, results, failure); stale tokens are dropped by the pool.
            if pool.receive(id) and active and pool.waiting() then resume(id, req, failure); pump() end
        elseif op == 'bm25_done' and bm25 then
            bm25.finish(id, req, failure)
        elseif op == 'bm25_lookup_done' and bm25 then
            if bm25.receive_lookup(id) and active then resume(req, failure); pump() end
        end
        -- Dispatch after foreground processing, even when a project is queried
        -- by name and will never consult the lexical index in this request.
        if bm25 and not active and #queue == 0 then bm25.pump() end
    end,
    __uninit = function()
        timer_gc.close()
        if bm25 then bm25.close() end
        pool.stop()
        xnet.uninit()
    end,
}
