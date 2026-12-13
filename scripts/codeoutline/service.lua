-- Requests within one Lua state are serialized by the owning transport.
local index = require('codeoutline.indexing.index')
local explore = require('codeoutline.query.explore')
local paths = require('codeoutline.shared.path')
local control = require('codeoutline.shared.control')
local M = {}
-- Loading uses tighter GC thresholds; queries retain the caller's settings.
local startup_gc = os.getenv('CODEOUTLINE_MEMORY_POLICY') ~= 'default'
local projects = {}
local sequence = 0
local limits = { max_projects = 8, idle_seconds = 900 }
-- Long-lived hosts watch resident projects so a query refreshes only what
-- changed; one-shot commands would pay for a watcher they never read.
local watch = false
-- LuaJIT starts a collection cycle only once the heap has doubled since the
-- last one. A resident index makes the heap large, so the garbage of polls
-- and requests (and a dropped project's whole index) would build up toward
-- the index's own size; hosts collect it on idle ticks with M.collect.
local gc = { live = collectgarbage('count'), running = false, again = false }
-- Limit incremental work per idle tick. The collector's atomic phase can take
-- longer than an ordinary step, so this is not a hard wall-time bound.
M.GC_MIN_KB, M.GC_STEP_KB = 16384, 512

local function reclaim_later()
    -- A cycle already in progress may have marked the index we just dropped.
    -- Finish it, then run a complete new cycle after the owner's stack unwinds.
    gc.running, gc.again = true, true
end

local function drop(key)
    local p = projects[key]
    projects[key] = nil
    if p then p.idx:close(); reclaim_later() end
end

function M.configure(opts)
    if opts.watch ~= nil then
        assert(type(opts.watch) == 'boolean', 'watch must be a boolean')
        watch = opts.watch
    end
    for _, name in ipairs({ 'max_projects', 'idle_seconds' }) do
        local v = opts[name]
        if v ~= nil then
            assert(type(v) == 'number' and v >= 1 and v < math.huge and v % 1 == 0, name .. ' must be a positive integer')
        end
    end
    for name in pairs(limits) do if opts[name] ~= nil then limits[name] = opts[name] end end
    M.sweep()
end

-- Hosts sweep on every tick: allocate only when something is dropped.
function M.sweep(now)
    now = now or os.time()
    local count, idle = 0, nil
    for key, p in pairs(projects) do
        if now - p.used >= limits.idle_seconds then
            idle = idle or {}
            idle[#idle + 1] = key
        else count = count + 1 end
    end
    if idle then for _, key in ipairs(idle) do drop(key) end end
    while count > limits.max_projects do
        local oldest
        for key, p in pairs(projects) do
            if not oldest or p.order < projects[oldest].order then oldest = key end
        end
        drop(oldest)
        count = count - 1
    end
    return count
end

-- Run one bounded incremental GC step on an idle tick; returns whether a cycle
-- is still in progress. A cycle starts once the garbage since the last one
-- reaches a sixteenth of the live heap (at least GC_MIN_KB), or a project is
-- dropped/replaced, and then advances one step per call until it completes.
-- Dropped indexes also need a follow-up cycle to reclaim already-marked objects.
-- Request a cycle without doing marking work on the foreground request.
function M.request_collection()
    gc.running = true
end

function M.collect(step_kb)
    if not gc.running then
        if collectgarbage('count') - gc.live < math.max(M.GC_MIN_KB, gc.live / 16) then return false end
        gc.running = true
    end
    if collectgarbage('step', step_kb or M.GC_STEP_KB) then
        if gc.again then gc.again = false
        else gc.running, gc.live = false, collectgarbage('count') end
    end
    return gc.running
end

local function key_for(root)
    local canonical, err = index.check_root(root)
    assert(canonical, err)
    return paths.key(canonical), canonical
end

-- Files commit one at a time, so an interrupted refresh needs no rollback:
-- the index stays consistent and the next refresh resumes with a full pass.
local function refresh_project(root, opts, with_symbols)
    opts = opts or {}
    local key, canonical = key_for(root)
    local p = projects[key]
    if p then
        for _, name in ipairs({ 'cache_path', 'max_file_bytes', 'lister' }) do
            if opts[name] ~= nil and opts[name] ~= p.opts[name] then
                error('project option changed; forget the project before changing ' .. name, 2)
            end
        end
    else
        p = { idx = index.open(canonical, opts), opts = {
            cache_path = opts.cache_path, max_file_bytes = opts.max_file_bytes, lister = opts.lister,
        } }
        if watch then p.idx:watch() end
    end
    local t0 = os.clock()
    local ok, stats, symbols = pcall(function()
        local refresh_opts = opts
        if not projects[key] and opts.paths then refresh_opts = { full_interval = opts.full_interval } end
        local result = p.idx:refresh(refresh_opts)
        if not with_symbols then return result end
        if p.prepared and refresh_opts.background_poll and result.mode == 'idle' and p.idx.watch_ready
            and p.idx.symbol_tables then return result, p.idx.symbol_tables end
        return result, p.idx:symbols()
    end)
    if not ok then
        if p.idx.watcher then p.idx.watch_ready = false end
        if not projects[key] then p.idx:close() end
        error(stats, 0)
    end
    sequence = sequence + 1
    p.prepared = with_symbols
    p.used, p.stats, p.order = os.time(), stats, sequence
    projects[key] = p
    M.sweep()
    -- A failed save leaves the index behind its cache, so the next call retries.
    if p.idx:needs_save() then
        local saved, err = p.idx:save()
        stats.cache_saved, stats.cache_error = saved, err
    end
    stats.seconds = os.clock() - t0
    return p.idx, symbols, stats
end

-- Keep transient cache decoding/building allocations below the resident heap's
-- normal GC threshold. Restore the caller's settings before serving queries,
-- including when opening, indexing, saving or cancellation raises an error.
local function refresh(root, opts, with_symbols)
    local key = key_for(root)
    M.sweep()
    if not startup_gc or projects[key] then
        return refresh_project(root, opts, with_symbols)
    end
    local pause = collectgarbage('setpause', 100)
    local stepmul = collectgarbage('setstepmul', 500)
    local ok, idx, symbols, stats = pcall(refresh_project, root, opts, with_symbols)
    collectgarbage('setpause', pause)
    collectgarbage('setstepmul', stepmul)
    if not ok then error(idx, 0) end
    return idx, symbols, stats
end

-- LSP refreshes records; symbol tables are kept current only once built.
function M.refresh(root, opts)
    local idx, _, stats = refresh(root, opts, false)
    return idx, stats
end

-- Refresh, and return the symbol tables relationships resolve against.
function M.get(root, opts)
    return refresh(root, opts, true)
end

-- Worker-owned resident state; callers must serialize access with get/explore.
-- This does not refresh the filesystem or build symbol tables.
function M.resident(root)
    local key = key_for(root)
    local p = assert(projects[key], 'Project is indexing; retry when indexing completes')
    p.used = os.time()
    return p.idx, p.idx.symbol_tables
end

local function execute_query(engine, root, query, opts)
    engine.validate(query, opts)
    local idx, _, stats = refresh(root, opts, true)
    if engine == explore and opts and opts.search_bm25 then
        local query_opts = {}
        for key, value in pairs(opts) do query_opts[key] = value end
        local search_bm25 = opts.search_bm25
        query_opts.bm25_fallback = function(text, accept, match)
            local now = xtimer.now_ms()
            -- Leave time for Explore to finalize its ordinary no-match result.
            local deadline = math.min(now + 2000, (opts.request_deadline or math.huge) - 100)
            if now >= deadline then return end
            local previous = control.callback
            control.callback = function()
                if previous then previous() end
                if xtimer.now_ms() >= deadline then error(control.deadline(), 0) end
            end
            local ok, hits, state = pcall(search_bm25, idx, text, accept, match)
            control.callback = previous
            if ok then
                if xtimer.now_ms() < deadline then return hits, state end
            elseif control.is_interrupted(hits) and hits.code ~= 'deadline' then
                error(hits, 0)
            end
        end
        opts = query_opts
    end
    idx.query_sources = {}
    local ok, result = pcall(function()
        while true do
            -- A GBK repair commits the decoded file, which renumbers its nodes.
            local symbols, source_index, dynamic = idx:symbols(), idx, nil
            if engine == explore then symbols, source_index, dynamic = require('codeoutline.query.on_demand').open(symbols, idx, query) end
            local output, details = engine.run(symbols, source_index, query, opts)
            if dynamic then
                details.on_demand_files, details.on_demand_rejected, details.on_demand_truncated = dynamic.files, dynamic.rejected, dynamic.truncated
                if output and #dynamic.files > 0 then
                    local notices = {}
                    for _, file in ipairs(dynamic.files) do
                        notices[#notices + 1] = string.format('On-demand source: %s (%s, %s); not stored in the index.', file.path, file.language, file.basis)
                    end
                    output, details.truncated = require('codeoutline.shared.text').limit(table.concat(notices, '\n') .. '\n' .. output,
                        opts and opts.budget or explore.DEFAULT_BUDGET, details.truncated or dynamic.truncated)
                end
            end
            control.check()
            if not details.encoding_retry then return { text = output, info = details } end
        end
    end)
    idx.query_sources = nil
    if not ok then error(result, 0) end
    if idx:needs_save() then
        local saved, err = idx:save()
        stats.cache_saved, stats.cache_error = saved, err
    end
    result.info.refresh = stats
    result.info.coverage = require('codeoutline.query.coverage').summarize(result.info)
    result.info.resolution = result.info.query_stats and result.info.query_stats.resolution
    result.info.generation = idx.generation
    result.info.projectPath = idx.root
    return result.text, result.info
end

-- Agent work can spend longer reclaiming its temporary analysis. Keep this
-- outside execute_query's stack and leave LSP navigation on its idle GC path.
local function run_query(engine, root, query, opts)
    local ok, text, info = pcall(execute_query, engine, root, query, opts)
    if os.getenv('CODEOUTLINE_AGENT_GC') ~= '0' then collectgarbage('collect') end
    if not ok then error(text, 0) end
    return text, info
end

function M.explore(root, query, opts)
    return run_query(explore, root, query, opts)
end

function M.callers(root, query, opts)
    return run_query(require('codeoutline.query.callers'), root, query, opts)
end

function M.affected(root, files, opts)
    return run_query(require('codeoutline.query.affected'), root, files, opts)
end

function M.type_hierarchy(root, query, opts)
    return run_query(require('codeoutline.query.type_hierarchy'), root, query, opts)
end

function M.type_references(root, query, opts)
    return run_query(require('codeoutline.query.type_references'), root, query, opts)
end

function M.status(root, opts)
    local idx, G, stats = M.get(root, opts)
    local languages = {}
    for _, rec in pairs(idx.files) do languages[rec.language] = (languages[rec.language] or 0) + 1 end
    return { projectPath = idx.root, files = G.file_count, symbols = G.node_count,
        generation = idx.generation, languages = languages, refresh = stats,
        cachePath = idx.cache_path, cacheLoaded = idx.cache_loaded, cacheWarning = idx.cache_error,
        enumerator = idx.enumerator, scanner = xscan and os.getenv('XSCAN_PURE_LUA') ~= '1' and 'native' or 'lua',
        residentProjects = M.sweep(), maxProjects = limits.max_projects, idleSeconds = limits.idle_seconds }
end

-- Forget drops memory only. Rebuild bypasses cache and publishes after success.
function M.forget(root)
    -- A resident canonical root can disappear after a checkout or deletion.
    local key = type(root) == 'string' and paths.key(root)
    if not key or not projects[key] then key = key_for(root) end
    local existed = projects[key] ~= nil
    drop(key)
    return existed
end

function M.rebuild(root, opts)
    local key = key_for(root)
    local previous = projects[key]
    local config = {}
    for k, v in pairs(opts or (previous and previous.opts) or {}) do config[k] = v end
    config.rebuild = true
    projects[key] = nil
    local ok, result = pcall(M.status, root, config)
    if not ok then
        drop(key)
        projects[key] = previous
        error(result, 2)
    end
    if previous then previous.idx:close(); reclaim_later() end
    return result
end

return M
