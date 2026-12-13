-- Version 4 stores only page descriptors in the authenticated trailer.
local control = require('codeoutline.shared.control')
local M = {}
local PAGE_SIZE, BUCKETS = 128, 2048
local MAX_PAGES, MAX_BYTES = 512, 4 * 1024 * 1024

local function bucket(key)
    return xcompress.crc32(key) % BUCKETS + 1
end

function M.write(header, write_block, gc_step)
    local function emit(page)
        control.check()
        local entry = write_block(page)
        gc_step(entry[2])
        return entry
    end
    local function partition(values)
        local pages, n = {}, 0
        for key, value in pairs(values) do
            n = n + 1
            if n % 1024 == 0 then control.check() end
            local slot = bucket(key)
            local page = pages[slot]
            if not page then page = {}; pages[slot] = page end
            page[key] = value
            values[key] = nil
        end
        for slot, page in pairs(pages) do pages[slot] = emit(page) end
        return pages
    end
    local function sequence(values)
        local pages = {}
        for start = 1, #values, PAGE_SIZE do
            local page = {}
            for i = start, math.min(start + PAGE_SIZE - 1, #values) do
                page[#page + 1] = values[i]
            end
            pages[#pages + 1] = emit(page)
        end
        return pages
    end
    header.words = partition(header.words)
    header.exact = partition(header.exact)
    header.files = sequence(header.files)
    header.locations = sequence(header.locations)
    header.passages = sequence(header.passages)
end

-- The reader owns one cache per header digest. Charge serialized bytes and
-- page count independently, since decoded Lua table sizes vary by runtime.
function M.cache()
    local entries, head, tail, bytes, count = {}, nil, nil, 0, 0
    local function unlink(node)
        if node.prev then node.prev.next = node.next else head = node.next end
        if node.next then node.next.prev = node.prev else tail = node.prev end
    end
    return function(entry, read)
        if not entry then return end
        local node = entries[entry]
        if node then
            if node == head then return node.data end
            unlink(node)
        else
            control.check()
            local data = read(entry)
            if entry[2] > MAX_BYTES then return data end
            while count >= MAX_PAGES or bytes + entry[2] > MAX_BYTES do
                entries[tail.entry] = nil
                bytes, count = bytes - tail.entry[2], count - 1
                unlink(tail)
            end
            node = { entry = entry, data = data }
            entries[entry] = node
            bytes, count = bytes + entry[2], count + 1
        end
        node.prev, node.next = nil, head
        if head then head.prev = node else tail = node end
        head = node
        return node.data
    end
end

-- File handles belong to the current search only, never to cached pages.
function M.view(header, cache, read)
    local function lookup(pages, hashed)
        return setmetatable({}, { __index = function(_, key)
            local slot = hashed and bucket(key) or math.floor((key - 1) / PAGE_SIZE) + 1
            local page = cache(pages[slot], read)
            if page then return page[hashed and key or (key - 1) % PAGE_SIZE + 1] end
        end })
    end
    return { words = lookup(header.words, true), exact = lookup(header.exact, true),
        files = lookup(header.files), locations = lookup(header.locations), passages = lookup(header.passages) }
end

return M
