-- Separate streams per worker. No source text or symbol names.
local path = os.getenv('CODEOUTLINE_LSP_MEMORY_TRACE')
local worker = path and path ~= '' and xthread and xthread.current_id()
if worker == 6 or worker == 9 then path = path .. '.' .. worker elseif worker ~= 2 then path = nil end
local file = path and path ~= '' and io.open(path, 'ab')
local M = { enabled = not not file }
local current

function M.record(event, fields)
    if not file then return end
    local row = fields or {}
    row.event, row.ms, row.id = event, xtimer.now_ms(), current
    row.kb = math.floor(collectgarbage('count'))
    local ok, written = pcall(function()
        return file:write(xutils.json_pack(row), '\n') and file:flush()
    end)
    if not ok or not written then file = nil; M.enabled = false end
end

function M.begin(id, req, queued)
    current = id
    M.record('begin', { method = req.method, queued = queued, position = req.position,
        file = req.uri and req.uri:match('[^/]+$') })
end

function M.finish(ok)
    M.record('end', { ok = ok })
    current = nil
end

return M
