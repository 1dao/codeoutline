-- One pending native timer per worker. Timer callbacks run on the same Lua
-- state: they advance one GC step only while foreground work is absent.
-- The owning worker initializes xtimer in __init before scheduling requests.
local M = {}

function M.new(opts)
    local timer = opts.timer or xtimer
    local handle, wanted, start_cycle, closed = nil, false, false, false
    local generation = 0
    local arm
    local function cancel()
        generation = generation + 1
        if handle then timer.del(handle); handle = nil end
    end
    arm = function()
        cancel()
        if closed or not wanted then return end
        local token = generation
        handle = timer.add(opts.delay_ms, function()
            if closed or token ~= generation then return end
            handle = nil
            -- A suspended foreground coroutine also owns its resident state.
            -- Its eventual reply will rearm us; do not poll while it waits.
            if opts.busy() then return end
            if start_cycle then opts.request(); start_cycle = false end
            wanted = opts.step()
            if wanted then arm() end
        end, 1)
    end
    local self = {}
    function self.schedule()
        if closed then return end
        wanted, start_cycle = true, true
        arm()
    end
    function self.suspend() cancel() end
    function self.pending() return wanted end
    function self.close()
        closed, wanted, start_cycle = true, false, false
        cancel()
    end
    return self
end

local function gc_option(name, default, minimum)
    local value = tonumber(os.getenv(name) or '')
    if not value or value ~= value or math.abs(value) == math.huge then return default end
    return math.max(minimum, math.floor(value))
end

-- Each worker owns its baseline and timer. The index service also tracks
-- collection cycles for dropped projects, so it supplies its own step.
function M.worker(opts)
    local every = gc_option('CODEOUTLINE_LSP_GC_EVERY', 1, 0)
    local step_kb = gc_option('CODEOUTLINE_LSP_GC_STEP_KB', 8192, 1)
    local pressure = gc_option('CODEOUTLINE_LSP_GC_PRESSURE_KB', 65536, 0)
    local request = opts.request or function() end
    local step = opts.step or function(kb) return not collectgarbage('step', kb) end
    local live, replies, due = nil, 0, false
    local function advance(busy)
        local pending = step(step_kb)
        if not pending then live = collectgarbage('count') end
        if busy then opts.record('pressure_gc')
        elseif not pending then opts.record('idle_gc_done') end
        return pending
    end
    local timer = M.new({
        delay_ms = gc_option('CODEOUTLINE_LSP_GC_DELAY_MS', 1, 0),
        timer = opts.timer, busy = opts.busy, request = request, step = advance,
    })
    function timer.begin()
        if not live then live = collectgarbage('count') end
    end
    function timer.replied()
        replies = replies + 1
        due = every > 0 and replies % every == 0
        if due or timer.pending() then timer.schedule() end
    end
    function timer.pressure()
        if due and pressure > 0 and collectgarbage('count') >= live + pressure then
            request()
            advance(true)
        end
    end
    return timer
end

return M
