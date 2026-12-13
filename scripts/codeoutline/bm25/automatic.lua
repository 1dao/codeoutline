-- Foreground coordinator. Each build owns a temporary Lua state so it can
-- release the base snapshot and its allocator when the build finishes.
local snapshot = require('codeoutline.bm25.snapshot')
local control = require('codeoutline.shared.control')
local M = {lookup_id = 6}
local builder_id = 9
local queue, active, failure = {}, nil, nil
local lookup, next_lookup = nil, 0
local builder_script
local memory = require('codeoutline.runtime.memory_trace')

function M.configure(script)
    builder_script = script
end

function M.close()
    if active then
        xthread.shutdown_thread(builder_id)
        memory.record('builder_closed')
        active = nil
    end
end

local function enqueue(index, file, stamp, repair)
    if index:needs_save() then return end
    if active and active.file == file and active.stamp == stamp then return end
    if failure and failure.file == file and failure.stamp == stamp and xtimer.now_ms() < failure.retry then
        return
    end
    local item = {root = index.root, cache = index.cache_path, file = file, stamp = stamp, repair = repair}
    for i, pending in ipairs(queue) do
        if pending.file == file then
            if pending.stamp ~= stamp or repair then queue[i] = item end
            return
        end
    end
    -- A wide burst of projects should not reserve a full build for each one.
    if #queue >= 8 then return end
    queue[#queue + 1] = item
end

function M.explore(index, query, accept, match)
    local file = index.cache_path .. '.bm25'
    local stamp = snapshot.stamp(index)
    if not snapshot.current(file, stamp) then
        enqueue(index, file, stamp)
        return
    end
    local ok, result = pcall(require('codeoutline.bm25.index').search, index, file, query,
        {limit = 20, accept = accept, match = match})
    if ok then return result, 'searched' end
    if control.is_interrupted(result) then error(result, 0) end
    -- The header may have changed after the quick check, or a block may
    -- be corrupt. Regenerate and preserve the original zero-match result.
    enqueue(index, file, stamp, true)
end

function M.definition(index, query, deadline, prefix, candidates, limit)
    local now = xtimer.now_ms()
    if now >= deadline then return end
    local file = index.cache_path .. '.bm25'
    local stamp = snapshot.stamp(index)
    if not snapshot.current(file, stamp) then
        if not candidates then enqueue(index, file, stamp) end
        return
    end
    now = xtimer.now_ms()
    if active or lookup or now >= deadline then return end
    next_lookup = next_lookup + 1
    -- Let a cold header warm in the background after F12 returns.
    local work_until = candidates and deadline or now + 2000
    local posted = xthread.post(M.lookup_id, 'bm25_lookup', xthread.current_id(), next_lookup,
        {root = index.root, stamp = stamp, file = file, query = query, deadline = work_until,
            prefix = prefix or nil, candidates = candidates, limit = limit})
    if not posted then return end
    lookup = {token = next_lookup, wait_until = math.min(now + 180, deadline), work_until = work_until}
    local ok, result = coroutine.yield()
    control.check()
    if ok then return result end
    if type(result) == 'string' and (result:find('corrupt BM25', 1, true)
        or result:find('invalid BM25', 1, true)) then
        enqueue(index, file, stamp, true)
    end
end

function M.receive_lookup(token)
    if not lookup or lookup.token ~= token then return false end
    local waiting = lookup.wait_until ~= nil
    lookup = nil
    return waiting
end

function M.expire_lookup()
    if not lookup then return false end
    local now = xtimer.now_ms()
    local expired = lookup.wait_until and now >= lookup.wait_until
    if expired then lookup.wait_until = nil end
    if now >= lookup.work_until then lookup = nil end
    return expired
end

function M.pump()
    if active or lookup or #queue == 0 then return end
    local item = table.remove(queue, 1)
    if xthread.create_thread(builder_id, 'BM25_BUILD', builder_script) then
        memory.record('builder_started')
        active = item
        if xthread.post(builder_id, 'bm25_build', xthread.current_id(), item) then return end
        M.close()
    end
    failure = {file = item.file, stamp = item.stamp, retry = xtimer.now_ms() + 1000}
end

function M.finish(file, stamp, ok)
    if not active or active.file ~= file or active.stamp ~= stamp then return end
    if not ok then failure = {file = file, stamp = stamp, retry = xtimer.now_ms() + 1000} end
    M.close()
end

return M
