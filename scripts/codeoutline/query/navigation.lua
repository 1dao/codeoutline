-- navigation.lua — LSP navigation inside the INDEX worker.
--
-- Resolution reuses the graph resolver over the resident symbol tables of one
-- workspace root, overlaid with the session's open documents (and the queried
-- file itself), so drafts hide the disk records of their files. Nothing here
-- is persisted: exact positions come from reparsing only the files a result
-- names, and callers are found by one scan of reference names per request.
local graph = require('codeoutline.analysis.graph')
local service = require('codeoutline.service')
local documents = require('codeoutline.query.documents')
local paths = require('codeoutline.shared.path')
local control = require('codeoutline.shared.control')
local text = require('codeoutline.shared.text')
local lsp = require('codeoutline.protocol.lsp')
local parse = require('codeoutline.parsing.parse')
-- Reference scans stop at a result count or time budget and report truncation.
local M = { MAX_RESULTS = 1000, MAX_HOVER = 3, SCAN_SECONDS = 3, POSITION_SECONDS = 2,
    MAX_FILE_BYTES = 1048576, CACHE_FILES = 64 }

local sessions = {}
-- Pure per-file binding evidence, shared across navigation requests. Its
-- existing 16-file/about-8-MiB FIFO is keyed by source-node identity; each
-- query still validates source before reusing a shared entry.
-- A C++ lookup may visit many small alias-only headers. Keep the same
-- byte ceiling across navigation and type queries sharing this cache.
local binding_cache = { entries = {}, order = {}, bytes = 0, max_files = 256 }
local ANY = setmetatable({}, { __index = function() return true end })
-- Bare identifiers bind only nearby, except type names used across files.
local TYPES = { class = true, struct = true, union = true, interface = true, enum = true, record = true,
    typedef = true, namespace = true, annotation_type = true, trait = true }
-- Call hierarchy covers callables; type references use explicit type-site evidence.
local REFERENCE = { ['function'] = true, method = true, macro = true, constructor = true,
    prototype = true, destructor = true }
local CALLS = { ['function'] = true, method = true, macro = true, constructor = true,
    prototype = true, destructor = true, class = true, record = true }
local MEMBER = { ['.'] = true, ['->'] = true, ['::'] = true, ['?.'] = true }
local LUA_MEMBER = { ['.'] = true, [':'] = true }
local PROTOTYPE = { prototype = true }
local C_FAMILY = { c = true, cpp = true }

-- Session drafts arrive with each navigation request: the open set always,
-- text only for versions this worker has not seen.
function M.sync(req)
    local store = sessions[req.session] or {}
    sessions[req.session] = store
    for uri in pairs(store) do
        if not req.open[uri] then store[uri] = nil end
    end
    for uri, draft in pairs(req.changed or {}) do
        store[uri] = documents.new(uri, draft.source, draft.version, draft.language)
    end
end

function M.close(session) sessions[session] = nil end

local function relative(root, path)
    local real = xutils.realpath(path)
    local full = real and paths.normalize(real) or path
    if not paths.contains(root, full) or paths.key(full) == paths.key(root) then return nil end
    return full:sub(#root + 2)
end

-- The request's document: the session draft, else the file on disk.
local function request_doc(req)
    local doc = (sessions[req.session] or {})[req.uri]
    if doc then return doc end
    local path = documents.path(req.uri)
    local real = path and xutils.realpath(path)
    if not real or not paths.contains(req.root, paths.normalize(real)) then return nil end
    doc = documents.read(paths.normalize(real))
    if doc then doc.uri = req.uri end
    return doc
end

-- The index's maintained symbol tables with documents layered over their
-- files. Overlay files and nodes take ids after every resident one; masked
-- resident nodes drop out of name lists, which keep path and node order.
-- Nothing is written to the resident tables.
local function view(session, root, include_paths, only)
    local idx = service.resident(root)
    local G = idx:symbols()
    local V = setmetatable({ root = root, idx = idx, drafts = {}, disk = {}, dep_cache = {}, new_files = {},
        next_file = G.next_file, next_node = G.next_node, next_dir = G.next_dir }, { __index = G })
    V.js_context = require('codeoutline.analysis.js.js_resolution').context(V)
    V.js_context.include_paths = include_paths
    V.js_context.lua = require('codeoutline.analysis.lua.lua_bindings').context(V)
    V.js_context.ordinary = require('codeoutline.analysis.ordinary_bindings').context(V, V.js_context, function(f)
        return V.drafts[f] and V.drafts[f].source
    end, { cache = binding_cache, parsed = function(f) return M.full(V, f) end })
    V.js_context.lua.ordinary = V.js_context.ordinary
    for _, name in ipairs({ 'files', 'nodes', 'node_file', 'id_of', 'file_index', 'file_dir' }) do
        V[name] = setmetatable({}, { __index = G[name] })
    end
    local masked, added = {}, {}
    function V.add(doc)
        local rel = doc.path and relative(root, doc.path)
        local f = rel and V.file_index[rel]
        if not rel or (f and V.drafts[f]) then return f end
        local hint = f and V.files[f].cpp_fragment
            and not require('codeoutline.parsing.language_detect').resolve('', doc.language, false) and V.files[f].language or nil
        if doc.indexed_language ~= hint then
            doc.indexed_language, doc.parsed, doc.full, doc.branch_tokens = hint, nil, nil, nil
        end
        local rec = doc:parse()
        if not rec.language then return nil end
        if f then masked[f] = true
        else
            -- An unsaved file resolves against others; no resident file depends on it.
            V.next_file = V.next_file + 1
            f = V.next_file
            V.file_index[rel] = f
            V.new_files[#V.new_files + 1] = f
            local same = G.dir_ids[rel:match('^(.*)/[^/]*$') or '']
            if not same then V.next_dir = V.next_dir + 1; same = V.next_dir end
            V.file_dir[f] = same
        end
        local copy = {}
        for key, value in pairs(rec) do copy[key] = value end
        copy.path = rel
        V.files[f], V.drafts[f] = copy, doc
        local ids = {}
        V.id_of[f] = ids
        for n, node in ipairs(rec.nodes) do
            V.next_node = V.next_node + 1
            local id = V.next_node
            V.nodes[id], V.node_file[id], ids[n] = node, f, id
            local list = added[node.name]
            if not list then list = {}; added[node.name] = list end
            list[#list + 1] = id
            for _, alias in ipairs(require('codeoutline.analysis.lua.lua_bindings').aliases(node, V.lua_global_export_tables)) do
                added[alias] = added[alias] or {}
                added[alias][#added[alias] + 1] = id
            end
            for _, alias in ipairs(require('codeoutline.analysis.lua.lua_bindings').member_aliases(node)) do
                added[alias] = added[alias] or {}
                added[alias][#added[alias] + 1] = id
            end
        end
        return f
    end
    V.by_name = setmetatable({}, { __index = function(cache, name)
        local list, extra = G.by_name[name] or {}, added[name]
        if next(masked) then
            local kept = {}
            for _, id in ipairs(list) do
                if not masked[G.node_file[id]] then kept[#kept + 1] = id end
            end
            list = kept
        end
        if extra then
            local merged = {}
            for _, id in ipairs(list) do merged[#merged + 1] = id end
            for _, id in ipairs(extra) do merged[#merged + 1] = id end
            table.sort(merged, function(a, b) return graph.before(V, a, b) end)
            list = merged
        end
        rawset(cache, name, list)
        return list
    end })
    local drafts = {}
    for _, doc in pairs(sessions[session] or {}) do drafts[#drafts + 1] = doc end
    table.sort(drafts, function(a, b) return a.uri < b.uri end)
    for _, doc in ipairs(drafts) do if not only or doc.uri == only then V.add(doc) end end
    return V
end

-- Dependencies of file f. C and C++ see everything their includes include,
-- so headers are followed transitively (bounded), with the sources paired to
-- any of them.
local function deps(V, f)
    local entry = V.dep_cache[f]
    if not entry then
        local direct, paired = graph.visible_dependencies(V, f, V.js_context)
        entry = { direct, paired }
        V.dep_cache[f] = entry
    end
    return entry[1], entry[2]
end

local function index_of(V, id)
    local f = V.node_file[id]
    return id - V.id_of[f][1] + 1, f
end

-- self.f() inside f, or M.f() inside M.f / Box::f() inside Box::f.
local function recursive(node, recv)
    if not recv then return false end
    local q = node.qualified
    for _, sep in ipairs({ '.', ':', '::' }) do
        local tail = recv .. sep .. node.name
        if q == tail or q:sub(-(#tail + 1)) == '.' .. tail then return true end
    end
    return false
end

-- Targets of one occurrence of name in file f, enclosed by node index from.
local memory = require('codeoutline.runtime.memory_trace')
local function resolve_site(V, f, from, name, kind, recv, evidence, offset, index, cursor_line, definition)
    if kind == 'type' then
        local site = type(evidence) == 'table' and evidence
        if not site then return {}, 'unsupported type position' end
        return require('codeoutline.query.type_references').resolve(V, f, from > 0 and V.id_of[f][from] or nil,
            site, V.js_context, nil, definition)
    end
    if index then evidence = V.js_context.ordinary.evidence(f, index) end
    if V.files[f].language == 'go' and offset and evidence ~= 'go:?' and not (evidence and evidence:match('^go:expr:')) then
        if recv then evidence = 'go:recv:' .. offset
        elseif kind == 'member_call' or kind == 'member_symbol' then evidence = 'go:expr:' .. offset end
    end
    local src = from > 0 and V.id_of[f][from] or nil
    local direct, paired = deps(V, f)
    local rkind, accept = kind, nil
    if kind == 'symbol' then rkind, accept = 'call', ANY
    elseif kind == 'member_symbol' then rkind, accept = 'member_call', ANY
    elseif definition and kind == 'member_call' and V.files[f].language == 'cpp' then accept = ANY end
    local site_line = index and V.files[f].refs.line[index] or cursor_line
    if definition and memory.enabled then
        memory.record('dependencies', { kind = kind })
        V.js_context.trace_resolution = memory.record
    end
    local targets, reason, macro_state = graph.resolve(V, f, src, name, rkind, recv or nil, direct, paired, accept, evidence, V.js_context, site_line, offset)
    if definition and memory.enabled then
        V.js_context.trace_resolution = nil
        memory.record('graph', { parses = V.js_context.ordinary.stats.parses,
            files = #binding_cache.order, bytes = binding_cache.bytes })
    end
    targets = targets or {}
    if kind == 'symbol' then
        local kept = {}
        for _, id in ipairs(targets) do
            local node = V.nodes[id]
            if TYPES[node.kind] or (graph.placement(V, f, V.node_file[id], node, direct, paired) or 0) > 0 then
                kept[#kept + 1] = id
            end
        end
        targets = kept
    end
    -- The resolver never binds a ref to its enclosing node, which hides recursion.
    local receiver_bound = recv and evidence and evidence ~= '' or reason and reason:match('^receiver:')
    if #targets == 0 and not receiver_bound and reason ~= 'unknown or unsupported macro visibility'
        and reason ~= 'receiver binding unresolved' and src and V.nodes[src].name == name
        and (kind == 'call' or recursive(V.nodes[src], recv)) then
        targets = { src }
    end
    -- Definitions too far apart to choose between: a visible prototype still
    -- names the function, and going to its definition lists them all.
    if #targets == 0 and (kind == 'call' or kind == 'ref') then
        targets = graph.resolve(V, f, src, name, kind, recv or nil, direct, paired, PROTOTYPE, evidence, V.js_context, site_line) or {}
    end
    -- Resolve methods on objects produced by the local's initializer.
    local receiver_origin
    if #targets == 0 and recv and (kind == 'member_call' or kind == 'member_symbol')
        and V.files[f].language == 'lua' then
        local bindings = require('codeoutline.analysis.lua.lua_bindings')
        local ctx = V.js_context.lua
        local rec, T
        if offset then rec, T = M.full(V, f) end
        if T then
            receiver_origin = bindings.receiver(V, rec, T, recv, offset, ctx)
            for _, entry in ipairs(bindings.member(V, receiver_origin, name)) do
                local id = V.id_of[entry.file] and V.id_of[entry.file][entry.index]
                if id then targets[#targets + 1] = id end
            end
        end
    end
    if C_FAMILY[V.files[f].language] then
        -- C binds only what its includes make visible; a lone far definition
        -- (another library's macro) is not the one a system header declares.
        local kept = {}
        for _, id in ipairs(targets) do
            if id == src or (graph.placement(V, f, V.node_file[id], V.nodes[id], direct, paired) or 0) > 0 then
                kept[#kept + 1] = id
            end
        end
        targets = kept
    end
    return targets, reason, evidence, macro_state, receiver_origin
end

-- What the cursor names: a declaration, an indexed reference, or another identifier.
local function find_cursor(doc, offset, strict, parsed)
    local rec = parsed or doc:parse()
    local function inside(a, b) return a <= offset and (offset < b or (not strict and offset == b)) end
    for n, node in ipairs(rec.nodes) do
        if node.name_start and inside(node.name_start, node.name_end) then
            return { decl = n, name = node.name, first = node.name_start, last = node.name_end }
        end
    end
    for _, site in ipairs(rec.type_sites or {}) do
        if inside(site.first, site.last) then
            return { from = site.from, name = site.name, kind = 'type', recv = site.recv, evidence = site,
                first = site.first, last = site.last }
        end
    end
    local refs = rec.refs
    if refs and refs.start then
        for i = 1, #refs.name do
            local a = refs.start[i]
            if a and inside(a, refs.stop[i]) then
                return { from = refs.from[i], name = refs.name[i], kind = refs.kind[i], recv = refs.recv[i],
                    evidence = refs.binding and refs.binding[i] or refs.lua_binding and refs.lua_binding[i] or refs.js_receiver and refs.js_receiver[i],
                    first = a, last = refs.stop[i], index = i }
            end
        end
    end
end

local macro_body_scanners = {}
local function macro_body_cursor(doc, offset, rec)
    if not C_FAMILY[rec.language] then return nil end
    local line = doc:position(offset).line + 1
    while line > 1 do
        local previous = doc.source:sub(doc.lines[line - 1] + 1, doc.lines[line]):gsub('[\r\n]+$', '')
        if not previous:match('\\$') then break end
        line = line - 1
    end
    if not doc.source:sub(doc.lines[line] + 1, (doc.lines[line + 1] or #doc.source)):match('^%s*#%s*define%s') then return nil end
    local T = doc:tokens(true)
    for i = 1, T.n do
        if T.s[i] - 1 > offset then break end
        if T.k[i] == 'dir' and T.s[i] - 1 <= offset and offset < T.e[i] then
            local text = T:text(i)
            local name_start, name = text:match('^#%s*define%s+()([%a_][%w_]*)')
            if not name then return nil end
            local start = T.s[i] - 1
            if offset < start + name_start - 1 + #name then return nil end
            local scanner = macro_body_scanners[rec.language]
            if not scanner then
                local config = {}
                for k, v in pairs(require('codeoutline.lang.' .. rec.language).config) do config[k] = v end
                config.directive, config.pp_first_branch = nil, nil
                scanner = require('codeoutline.parsing.xscan').lang(config)
                macro_body_scanners[rec.language] = scanner
            end
            local body = scanner:tokenize(text)
            local macro, parameters = nil, {}
            for n = 1, body.n do if body.s[n] == name_start then macro = n; break end end
            if not macro then return false end
            local first = macro + 1
            if body:text(first) == '(' and body.s[first] == body.e[macro] + 1 and body.m[first] then
                local close = body.m[first]
                for n = first + 1, close - 1 do if body.k[n] == 'id' then parameters[body:text(n)] = true end end
                first = close + 1
            end
            for n = first, body.n do
                local a, b = start + body.s[n] - 1, start + body.e[n]
                if a <= offset and offset < b and body.k[n] == 'id' then
                    local word = body:text(n)
                    if parameters[word] then return false end
                    local op = body:text(n - 1)
                    local member = op == '.' or op == '->' or op == '::'
                    return { from = 0, name = word, kind = member and (body:text(n + 1) == '(' and 'member_call' or 'member_symbol')
                        or (body:text(n + 1) == '(' and 'call' or 'symbol'),
                        recv = member and body.k[n - 2] == 'id' and body:text(n - 2) or nil, first = a, last = b }
                end
            end
            return false
        end
    end
end

local function cursor(doc, offset, V, f, include_inactive)
    if include_inactive then
        local macro = macro_body_cursor(doc, offset, doc:parse())
        if macro ~= nil then return macro or nil end
    end
    local found = find_cursor(doc, offset, true) or find_cursor(doc, offset, false)
    if found and found.decl then return found end
    local rec, T
    if V then rec, T = M.full(V, f) end
    local typed = rec and (find_cursor(doc, offset, true, rec) or find_cursor(doc, offset, false, rec))
    if typed then return typed end
    if found then return found end
    rec = rec or doc:parse()
    T = T or doc:tokens()
    if not T then return nil end
    local function token_at(tokens)
        local hit
        for i = 1, tokens.n do
            local a = tokens.s[i] - 1
            if a > offset then break end
            if tokens.k[i] == 'id' and offset <= tokens.e[i] then hit = i end
        end
        return hit
    end
    local t = token_at(T)
    if not t and include_inactive and C_FAMILY[rec.language] then
        T = doc:tokens(true); t = token_at(T)
    end
    if not t then return nil end
    local kind, recv = 'symbol', nil
    local member = rec.language == 'lua' and LUA_MEMBER or MEMBER
    if T.k[t + 1] == 'op' and T:text(t + 1) == '(' then kind = 'call' end
    local p = t - 1
    if p >= 1 and T.k[p] == 'op' and member[T:text(p)] then
        kind = kind == 'call' and 'member_call' or 'member_symbol'
        if T.k[p - 1] == 'id' or T.k[p - 1] == 'kw' then recv = T:text(p - 1) end
    elseif p >= 1 and T.k[p] == 'kw' and T:text(p) == 'new' then
        kind = 'new'
    end
    local from, span = 0, math.huge
    for n, node in ipairs(rec.nodes) do
        if node.start_byte and node.start_byte <= offset and offset < node.end_byte
            and node.end_byte - node.start_byte < span then
            from, span = n, node.end_byte - node.start_byte
        end
    end
    local evidence
    if rec.language == 'csharp' then
        local first = t
        while (T:text(first - 1) == '.' or T:text(first - 1) == '::') and T.k[first - 2] == 'id' do first = first - 2 end
        local name = require('codeoutline.analysis.csharp.csharp_bindings').name(T.src:sub(T.s[first], T.e[t]))
        evidence = name and 'cs:name:' .. name .. '\0' .. (T.s[first] - 1)
    elseif C_FAMILY[rec.language] then
        evidence = require('codeoutline.analysis.cpp.cpp_receivers').evidence(T, t)
        if not evidence and rec.language == 'cpp' and (not recv or T:text(t - 1) == '::') then
            evidence = require('codeoutline.analysis.cpp.cpp_types').evidence(T, t)
        end
    end
    return { from = from, name = T:text(t), kind = kind, recv = recv, first = T.s[t] - 1, last = T.e[t], evidence = evidence }
end

-- Source document for file f: its overlay, else the disk file read once per request.
local function source_doc(V, f)
    if V.drafts and V.drafts[f] then return V.drafts[f] end
    local rec = V.files[f]
    local indexed = rec.crc ~= nil and rec or nil
    if not V.disk then return V.root and documents.read(V.root .. '/' .. rec.path, indexed) end
    local doc = V.disk[f]
    if doc == nil then
        doc = documents.read(V.idx:abs(rec.path), indexed) or false
        V.disk[f] = doc
    end
    return doc or nil
end

-- Full parse (record plus tokens) of one file, cached per record. Shared with
-- completion, which needs tokens for types this index does not store.
local full_cache, full_order = setmetatable({}, { __mode = 'k' }), {}
local function cache_full(key, entry)
    if not full_cache[key] then full_order[#full_order + 1] = key end
    full_cache[key] = entry
    while #full_order > M.CACHE_FILES do full_cache[table.remove(full_order, 1)] = nil end
end

function M.full(V, f, native)
    local draft = V.drafts and V.drafts[f]
    if draft then
        draft.full = draft.full or {}
        local entry = draft.full
        if not entry.rec or native and not entry.foreign then
            entry.rec, entry.tokens = parse.parse_tokens(draft.path or V.files[f].path, draft.source,
                { foreign = native, language = draft:parse().language, ordinary_bindings = true })
            entry.foreign = native
        end
        return entry.rec, entry.tokens, draft
    end
    local key = V.files[f]
    local entry = full_cache[key]
    if entry == nil or not entry.tokens or native and not entry.foreign then
        if (key.size or 0) > M.MAX_FILE_BYTES then return nil end
        local doc = source_doc(V, f)
        -- Read/parse failures are transient, unlike a successful empty result.
        if not doc then return nil end
        local rec, tokens = parse.parse_tokens(key.path, doc.source,
            { foreign = native, language = key.language, ordinary_bindings = true })
        if not rec then return nil end
        entry = { rec = rec, tokens = tokens, foreign = native }
        cache_full(key, entry)
    end
    if not entry then return nil end
    return entry.rec, entry.tokens
end

-- A target's exact positions need a full parse too. Reuse the same bounded
-- cache as completion/details instead of reparsing large headers on every
-- definition/hover/reference request. Callers must obtain doc from source_doc
-- first: it validates the on-disk size/checksum even on a cache hit. Drafts
-- keep their own versioned parse and never enter this shared cache.
local function position_record(V, f, doc)
    if V.drafts[f] or (V.files[f].size or #doc.source) > M.MAX_FILE_BYTES then return doc:parse() end
    local key = V.files[f]
    local entry = full_cache[key]
    if not entry then
        entry = { rec = doc:parse() }
        cache_full(key, entry)
    end
    return entry.rec
end

-- Restore display/type details without attaching them to resident index nodes.
function M.detail(V, f, node)
    if node.sig then return node end
    local rec = M.full(V, f)
    if not rec then return node end
    if not rec.detail_nodes then
        local map = {}
        for n, original in ipairs(V.files[f].nodes) do
            local current = rec.nodes[n]
            if current and current.name == original.name and current.qualified == original.qualified
                and current.line == original.line and current.kind == original.kind then map[original] = current end
        end
        rec.detail_nodes = map
    end
    return rec.detail_nodes[node] or node
end

local function uri_of(V, f)
    local doc = source_doc(V, f)
    return doc and doc.uri or documents.uri(V.idx:abs(V.files[f].path))
end

local function line_range(line)
    local at = { line = math.max(line - 1, 0), character = 0 }
    return { start = at, ['end'] = at }
end

-- Reparsed node for id, matched by index and verified by name, else by qualified name.
local function locate(V, id)
    local n, f = index_of(V, id)
    local node, doc = V.nodes[id], source_doc(V, f)
    if not doc then return nil end
    local nodes = position_record(V, f, doc).nodes
    local hit = nodes[n]
    if hit and hit.name == node.name and hit.qualified == node.qualified and hit.name_start then return doc, hit end
    hit = nil
    for _, c in ipairs(nodes) do
        if c.qualified == node.qualified and c.name_start
            and (not hit or math.abs(c.line - node.line) < math.abs(hit.line - node.line)) then hit = c end
    end
    return doc, hit
end

local function location(V, id)
    local doc, hit = locate(V, id)
    local f = V.node_file[id]
    if hit then return { uri = doc.uri, range = doc:range(hit.name_start, hit.name_end) }, doc, hit end
    return { uri = uri_of(V, f), range = line_range(V.nodes[id].line) }
end

local function item(V, id)
    local loc, doc, hit = location(V, id)
    local node = V.nodes[id]
    local n, f = index_of(V, id)
    return { name = node.name, kind = lsp.symbol_kind(node), detail = (hit and hit.sig) or node.sig or node.qualified, uri = loc.uri,
        range = hit and doc:range(hit.start_byte, hit.end_byte) or loc.range, selectionRange = loc.range,
        data = { root = V.root, path = V.files[f].path, index = n, name = node.name, qualified = node.qualified } }
end

-- File-scope code (Lua chunks, Python modules, JS top level) calls from the file itself.
local function file_item(V, f)
    local rel = V.files[f].path
    local start = line_range(1)
    return { name = rel:match('[^/]*$'), kind = 1, detail = rel, uri = uri_of(V, f), range = start,
        selectionRange = start, data = { root = V.root, path = rel, index = 0 } }
end

-- Item data to a node id (nil for a file item) and file index.
local function relocate(V, data)
    local f = type(data) == 'table' and type(data.path) == 'string' and V.file_index[data.path]
    if not f then return nil end
    if data.index == 0 then return nil, f end
    local ids = V.id_of[f]
    local id = type(data.index) == 'number' and ids[data.index]
    if id and V.nodes[id].name == data.name and V.nodes[id].qualified == data.qualified then return id, f end
    for _, cid in ipairs(ids) do
        if V.nodes[cid].qualified == data.qualified and V.nodes[cid].name == data.name then return cid, f end
    end
end

-- Exact range of reference i of file f, from the overlay or a reparse of the
-- disk file. A file edited since indexing is matched by name and line.
local function site_range(V, f, i)
    local doc = source_doc(V, f)
    if not doc then return nil end
    local refs, indexed = position_record(V, f, doc).refs, V.files[f].refs
    if not refs or not refs.start then return nil end
    local j = i
    if refs.name[i] ~= indexed.name[i] or refs.line[i] ~= indexed.line[i] then
        j = nil
        for k = 1, #refs.name do
            if refs.name[k] == indexed.name[i] and refs.line[k] == indexed.line[i] then j = k; break end
        end
        if not j then return nil end
    end
    local a, b = refs.start[j], refs.stop[j]
    if not a then
        -- Macro bodies record the directive token; find the name on its line.
        local line = refs.line[j]
        local first = doc.lines[line]
        if not first then return nil end
        local last = doc.lines[line + 1] or #doc.source
        local s = doc.source:find(refs.name[j], first + 1, true)
        if not s or s > last then return nil end
        a, b = s - 1, s - 1 + #refs.name[j]
    end
    return doc:range(a, b)
end

local function is_decl(node) return not not graph.is_decl(node) end

-- A declaration and its definitions (prototypes, in-class declarations) as one target.
local function expand(V, set)
    local out = {}
    local function same_declaration(id, candidate)
        local a, b = V.nodes[id], V.nodes[candidate]
        local f, g = V.node_file[id], V.node_file[candidate]
        local language = V.files[f].language
        if not C_FAMILY[language] then return true end
        local owner_a = language == 'cpp' and require('codeoutline.analysis.cpp.cpp_types').owner(V, f, a, V.js_context)
        local owner_b = V.files[g].language == 'cpp' and require('codeoutline.analysis.cpp.cpp_types').owner(V, g, b, V.js_context)
        if owner_a and owner_b then return owner_a == owner_b end
        if not require('codeoutline.analysis.cpp.cpp_includes').policy(V, f, V.js_context).configured then return true end
        if owner_a or owner_b then return false end
        local source, header = is_decl(a) and g or f, is_decl(a) and f or g
        return graph.directly_includes(V, source, header, V.js_context)
    end
    for id in pairs(set) do
        out[id] = true
        local node = V.nodes[id]
        local family = graph.family(V.files[V.node_file[id]].language)
        for _, cid in ipairs(V.by_name[node.name]) do
            local c = V.nodes[cid]
            if c.qualified == node.qualified and is_decl(c) ~= is_decl(node)
                and graph.family(V.files[V.node_file[cid]].language) == family and same_declaration(id, cid) then out[cid] = true end
        end
    end
    return out
end

local function sorted(set)
    local list = {}
    for id in pairs(set) do list[#list + 1] = id end
    table.sort(list)
    return list
end

-- References to name that resolve into targets, as { f, i } in file order.
-- Hot names can match thousands of files; past the budget the scan stops.
local function scan(V, targets, name)
    local hits, deadline = {}, os.clock() + M.SCAN_SECONDS
    local wanted = { [name] = true }
    for id in pairs(targets) do
        for _, alias in ipairs(require('codeoutline.analysis.lua.lua_bindings').aliases(V.nodes[id], V.lua_global_export_tables)) do wanted[alias] = true end
        local f = V.node_file[id]
        if V.files[f].language == 'lua' then
            local n = id - V.id_of[f][1] + 1
            for alias, index in pairs(V.files[f].lua_exports or {}) do if index == n then wanted[alias] = true end end
        end
    end
    local files = {}
    for i, f in ipairs(V.file_order) do files[i] = f end
    for _, f in ipairs(V.new_files) do files[#files + 1] = f end
    local candidates = V.js_context.ordinary.candidates(targets)
    for _, f in ipairs(files) do
        control.check()
        local alias_refs = V.js_context.ordinary.aliases(f, targets, candidates)
        if V.files[f].language == 'rust' then
            for i in pairs(require('codeoutline.analysis.rust.rust_resolution').alias_refs(V, f, targets, V.js_context)) do alias_refs[i] = true end
        end
        local refs = V.files[f].refs
        local lua_evidence = refs.lua_binding
        if V.files[f].language == 'lua' and not lua_evidence then
            for _, imp in ipairs(V.files[f].lua_imports or {}) do
                if imp.member and wanted[imp.member] then lua_evidence = V.js_context.ordinary.data(f).refs.lua_binding; break end
            end
        end
        local names = refs.name
        local aliases = {}
        if V.files[f].language == 'kotlin' then
            for _, imp in ipairs(V.files[f].imports) do
                if imp.alias and imp.path:match('([^.]+)$') == name then aliases[imp.alias] = true end
            end
        end
        for i = 1, #names do
            if i % 4096 == 0 then control.check() end
            if wanted[names[i]] or aliases[names[i]] or aliases[refs.recv[i]]
                or alias_refs[i]
                or (lua_evidence and lua_evidence[i] ~= '') then
                if os.clock() > deadline then return hits, true end
                for _, dst in ipairs(resolve_site(V, f, refs.from[i], names[i], refs.kind[i], refs.recv[i], nil, refs.start and refs.start[i] or nil, i)) do
                    if targets[dst] then hits[#hits + 1] = { f, i }; break end
                end
                if #hits >= M.MAX_RESULTS then return hits, true end
            end
        end
    end
    return hits, V.js_context.include_incomplete or V.js_context.workspace_incomplete or V.js_context.go_incomplete or V.js_context.go_methods_incomplete
        or V.js_context.rust_incomplete or V.js_context.receiver_incomplete or false
end

-- Files one import record resolves to, through the graph's dependency
-- rules: a temporary record holding only that import.
function M.import_files(V, f, imp)
    local rec = V.files[f]
    if C_FAMILY[rec.language] then return (require('codeoutline.analysis.cpp.cpp_includes').resolve(V, f, imp, V.js_context)) end
    if rec.language == 'rust' then
        local files = require('codeoutline.analysis.rust.rust_resolution').imports(V, f, imp, V.js_context)
        if files then return files end
    end
    local fake = { path = rec.path, language = rec.language,
        nodes = {}, imports = { imp } }
    rawset(V.files, -1, fake)
    local ok, direct = pcall(graph.dependencies, V, -1, V.js_context, true)
    rawset(V.files, -1, nil)
    if not ok and control.is_interrupted(direct) then error(direct, 0) end
    local files = {}
    if ok then for g in pairs(direct) do files[#files + 1] = g end end
    table.sort(files, function(x, y) return V.files[x].path < V.files[y].path end)
    return files
end

-- System include directories: client includePaths, INCLUDE/CPATH-style
-- variables, then the compiler's own list (cc -E -v) or, on Windows, the
-- newest Windows Kits and the MSVC found by vswhere. Probed once.
local probed_includes
local function existing(dir)
    local st = dir and xutils.stat(dir)
    return st and st.type == 'directory'
end
local function newest(dir)
    local entries = existing(dir) and xutils.list_dir(dir, nil, true) or {}
    local best
    for _, e in ipairs(entries) do
        local name = e.name or e
        if name:match('^%d') and (not best or name > best) then best = name end
    end
    return best and (dir .. '/' .. best)
end
local function probe_includes()
    if probed_includes then return probed_includes end
    local dirs = {}
    local function add(dir)
        dir = dir and paths.normalize(dir)
        if existing(dir) then dirs[#dirs + 1] = dir end
    end
    local windows = paths.windows
    for _, name in ipairs({ 'INCLUDE', 'CPATH', 'C_INCLUDE_PATH', 'CPLUS_INCLUDE_PATH' }) do
        for dir in (os.getenv(name) or ''):gmatch(windows and '[^;]+' or '[^:]+') do add(dir) end
    end
    if windows then
        local kits = newest('C:/Program Files (x86)/Windows Kits/10/Include')
        if kits then
            for _, sub in ipairs({ 'ucrt', 'um', 'shared', 'winrt' }) do add(kits .. '/' .. sub) end
        end
        local vswhere = 'C:/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe'
        if xutils.stat(vswhere) and io.popen then
            -- cmd strips one pair of quotes around a command with `(x86)` in it.
            local command = '""' .. vswhere:gsub('/', '\\') .. '" -latest -products * -property installationPath 2>nul"'
            local ok, pipe = pcall(io.popen, command)
            local install = ok and pipe and pipe:read('*l')
            if ok and pipe then pipe:close() end
            local msvc = install and newest(paths.normalize(install) .. '/VC/Tools/MSVC')
            if msvc then add(msvc .. '/include') end
        end
    elseif io.popen then
        local ok, pipe = pcall(io.popen, 'cc -xc++ -E -v - </dev/null 2>&1')
        local output = ok and pipe and pipe:read('*a') or ''
        if ok and pipe then pipe:close() end
        local list = output:match('#include <%.%.%.> search starts here:(.-)End of search list') or ''
        for line in list:gmatch('[^\n]+') do add((line:gsub('^%s+', ''):gsub('%s+%(framework directory%)$', ''))) end
        add('/usr/local/include'); add('/usr/include')
    end
    local seen, unique = {}, {}
    for _, dir in ipairs(dirs) do
        local key = paths.key(dir)
        if not seen[key] then seen[key] = true; unique[#unique + 1] = dir end
    end
    probed_includes = unique
    return unique
end

function M.external_completions(V, f, prefix, line, expired, limit)
    return require('codeoutline.query.external_headers').find(V, f,
        { name = prefix, kind = 'call', reason = 'no indexed target', line = line },
        V.js_context, probe_includes, { expired = expired, limit = limit })
end

-- Locations of the files an import on this line names: project files by the
-- dependency rules, and C/C++ headers found in the include directories.
local function import_targets(V, f, line, offset)
    local rec, result, seen = V.files[f], {}, {}
    local imports, matched = rec.imports, false
    if rec.language == 'lua' then
        local full = M.full(V, f)
        imports = full and full.imports
    end
    local function add(uri)
        if not seen[uri] then seen[uri] = true; result[#result + 1] = { uri = uri, range = line_range(1) } end
    end
    for _, imp in ipairs(imports or {}) do
        if (rec.language ~= 'lua' and imp.line == line)
            or (rec.language == 'lua' and (imp.callee_first <= offset and offset < imp.callee_last
                or imp.path_first <= offset and offset < imp.path_last)) then
            matched = true
            if rec.language == 'lua' and imp.kind == 'require' then
                for _, id in ipairs(require('codeoutline.analysis.foreign').lua_entrypoints(V, imp.path)) do
                    local loc = location(V, id)
                    if loc and not seen[loc.uri] then seen[loc.uri] = true; result[#result + 1] = loc end
                end
            end
            local files, selected, header
            if C_FAMILY[rec.language] then
                files, selected, header = require('codeoutline.analysis.cpp.cpp_includes').resolve(V, f, imp, V.js_context)
                if imp.system and not selected then files = {} end
            else files = M.import_files(V, f, imp) end
            for _, g in ipairs(files) do add(uri_of(V, g)) end
            if #files == 0 and header then add(documents.uri(header)) end
            if #files == 0 and not header and C_FAMILY[rec.language] then
                local dirs = {}
                for _, dir in ipairs(probe_includes()) do dirs[#dirs + 1] = dir end
                for _, dir in ipairs(dirs) do
                    local file = dir .. '/' .. imp.path:gsub('\\', '/')
                    local st = xutils.stat(file)
                    if st and st.type == 'file' then add(documents.uri(file)); break end
                end
            end
        end
    end
    return result, matched
end

-- Project-local declarative rules; read per request so configuration edits are live.
local function definition_rules(root)
    return require('codeoutline.shared.rules').load(root).definitions
end

-- Decode literals without running source code. Lua long strings and quoted escapes.
local string_value = require('codeoutline.analysis.lua.lua_literal').decode

local function call_name(T, i, qualified_separators)
    if T.k[i] ~= 'id' or T:text(i + 1) ~= '(' then return nil end
    local separators = qualified_separators or LUA_MEMBER
    local name, first = T:text(i), i
    while T.k[first - 2] == 'id' and separators[T:text(first - 1)] do
        name = T:text(first - 2) .. T:text(first - 1) .. name
        first = first - 2
    end
    local previous = T:text(first - 1)
    if previous == 'function' or qualified_separators and qualified_separators[previous] then return nil end
    return name, first
end

-- Find a single literal argument, skipping nested brackets and anonymous functions.
local function literal_argument(T, call, argument, selected)
    local open, number, first = call + 1, 1, call + 2
    local close = T.m[open]
    if not close then return nil end
    local i = first
    while i <= close do
        if selected and i > selected + 1 then return nil end
        local token = T:text(i)
        if i == close or token == ',' then
            if number == argument or first == selected then
                if i == first + 1 and T.k[first] == 'str' then
                    return string_value(T:text(first)), T.s[first] - 1, T.e[first]
                end
                return nil
            end
            number, first = number + 1, i + 1
        elseif token == '(' or token == '[' or token == '{' then
            if not T.m[i] then return nil end
            i = T.m[i]
        elseif T.k[i] == 'kw' and token == 'function' then
            local depth = 1
            while depth > 0 and i < close do
                i = i + 1
                local kw = T.k[i] == 'kw' and T:text(i)
                if kw == 'function' or kw == 'if' or kw == 'do' or kw == 'repeat' then depth = depth + 1
                elseif kw == 'end' or kw == 'until' then depth = depth - 1 end
            end
            if depth > 0 then return nil end
        end
        i = i + 1
    end
end

local DECLARABLE = { ['function'] = true, method = true }

-- A string literal being written as a table key: t["name"] = ... or { ["name"] = ... }.
-- Returns the decoded value and the owner identifier for assignments (nil in constructors).
local function key_literal(T, i)
    if i < 3 or i + 2 > T.n or T.k[i] ~= 'str' then return nil end
    if T:text(i - 1) ~= '[' or T:text(i + 1) ~= ']' or T:text(i + 2) ~= '=' then return nil end
    local value = string_value(T:text(i))
    if not value then return nil end
    local owner
    if T.k[i - 2] == 'id' and T:text(i - 3) ~= '.' and T:text(i - 3) ~= ':' then
        owner = T:text(i - 2)
    end
    return value, owner
end

local function qualifier_matches(rule, owner)
    return not rule.qualifiers or (owner ~= nil and rule.qualifiers[owner])
end

-- A rule name also binds colon calls by their method segment: self:callCluster matches callCluster.
local function call_matches(name, rule_name)
    if not name then return false end
    if name == rule_name then return true end
    return name:find(':') ~= nil and name:match('([%w_]+)$') == rule_name
end

local function service_argument(rule)
    if rule.serviceArgument then return rule.serviceArgument end
    if rule.call == 'skynet.call' or rule.call == 'skynet.send' then return 1 end
    return rule.argument - 1
end

-- Service filenames are candidate locations, not proof of a runtime RPC edge.
-- Keep every exact suffix match if several indexed service roots use the name.
local function service_files(V, site, rule)
    local arg = site.args[service_argument(rule)]
    if not arg then return nil end
    local name = arg.service
    if not name and (rule.serviceArgument or rule.call:match('^dservice%.')
        or rule.call == 'skynet.call' or rule.call == 'skynet.send'
        or rule.call == 'cluster.call' or rule.call == 'cluster.send') then name = arg.literal end
    if not name then return nil end
    if not name:match('^[%w_][%w_/-]*$') then return {} end
    local suffix, result = name .. '.lua', {}
    local function add(file)
        local rec = V.files[file]
        if rec.language == 'lua' and (rec.path == suffix or rec.path:sub(-#suffix - 1) == '/' .. suffix) then result[file] = true end
    end
    for _, file in ipairs(V.file_order) do control.check(); add(file) end
    for _, file in ipairs(V.new_files) do control.check(); add(file) end
    return result
end

-- Shared rules reuse graph sites and aliases. String targets navigate to project
-- declarations: remote services need not be lexical dependencies of the caller.
local function shared_definition(V, doc, offset, rules)
    local record = doc:parse()
    local language = record.language
    local indirect = require('codeoutline.analysis.indirect')
    local names, applicable, literals, method_calls = {}, {}, {}, {}
    local function literal_position(name, argument)
        literals[name] = literals[name] or {}
        literals[name][argument] = true
    end
    for _, rule in ipairs(rules) do
        local method_call
        if rule.targetPrefix then
            local name, count = rule.call:gsub('%.([%a_][%w_]*)$', ':%1')
            if count > 0 then method_call = name end
        end
        if rule.shared and (not rule.language or rule.language == language)
            and (indirect.candidate(record, rule.call) or method_call and indirect.candidate(record, method_call)) then
            applicable[#applicable + 1] = rule
            method_calls[rule] = method_call
            for _, call in ipairs({ rule.call, method_call }) do
                names[call] = true
                if rule.kind == 'target' or rule.kind == 'event' then literal_position(call, rule.argument) end
                if rule.kind == 'target' and service_argument(rule) > 0 then literal_position(call, service_argument(rule)) end
            end
            if rule.register then names[rule.register] = true end
            if rule.kind == 'event' then literal_position(rule.register, rule.keyArgument) end
        end
    end
    if #applicable == 0 then return nil end
    local parsed = {}
    local function sites(source)
        if not parsed[source] then
            local record = source:dispatch(names)
            parsed[source] = record and record.dispatch_sites or {}
            -- Preserve the explicit Lua literal contract even when conservative
            -- alias analysis cannot prove a receiver's identity. These sites
            -- belong only to navigation, never to the relationship resolver.
            if language == 'lua' then
                local T = source:tokens()
                local known = {}
                for _, site in ipairs(parsed[source]) do
                    for argument in pairs(literals[site.call] or {}) do
                        local arg, range = site.args[argument], site.ranges[argument]
                        if arg and arg.literal and range then
                            known[site.call .. ':' .. argument .. ':' .. range[1]] = true
                        end
                    end
                end
                for i = 1, T.n do
                    if i % 128 == 0 then control.check() end
                    local name, head = call_name(T, i)
                    if literals[name] then
                        local site = { call = name, args = {}, ranges = {}, callee_first = T.s[head] - 1 }
                        for argument in pairs(literals[name]) do
                            local value, first, last = literal_argument(T, i, argument)
                            if value and not known[name .. ':' .. argument .. ':' .. first] then
                                site.args[argument] = { literal = value }
                                site.ranges[argument] = { first, last }
                            end
                        end
                        if next(site.args) then parsed[source][#parsed[source] + 1] = site end
                    end
                end
            end
        end
        return parsed[source]
    end
    local matched = {}
    for _, site in ipairs(sites(doc)) do
        for _, rule in ipairs(applicable) do
            local range, arg = site.ranges[rule.argument], site.args[rule.argument]
            local method_call = method_calls[rule]
            if (site.call == rule.call or site.api == rule.call
                or method_call and (site.call == method_call or site.api == method_call)) and arg and range
                and range[1] <= offset and offset < range[2]
                and (rule.kind == 'callback' and arg.symbol or rule.kind ~= 'callback' and arg.literal) then
                matched[#matched + 1] = { rule = rule, site = site, arg = arg }
            end
        end
    end
    if #matched == 0 then return nil end
    -- A local table or parameter can shadow the API spelling in a target rule.
    if language == 'lua' then
        local _, T = M.full(V, V.add(doc))
        if T then
            local bindings = require('codeoutline.analysis.lua.lua_bindings')
            local keep = 0
            for _, match in ipairs(matched) do
                local site = match.site
                local head = match.rule.kind == 'target' and site.call:match('^([%w_]+)[.:]')
                local binding = head and bindings.local_declaration(T, head, site.callee_first)
                local prefixed = match.rule.targetPrefix ~= nil
                local canonical = site.api and (site.api == match.rule.call or site.api == method_calls[match.rule])
                local shadowed = prefixed and (site.local_callee or site.api and site.api ~= site.call and not canonical)
                    or binding and (binding.hint:match('^lua%-local:') or binding.parameter and not prefixed)
                if not shadowed then
                    match.uncertain = prefixed and binding and (binding.parameter or binding.hint == '?')
                        and (not site.api or site.api == site.call)
                    keep = keep + 1
                    matched[keep] = match
                end
            end
            for i = #matched, keep + 1, -1 do matched[i] = nil end
        end
    end
    local result, seen, events, event_keys = {}, {}, {}, {}
    local has_direct_match = false
    local deadline = os.clock() + M.SCAN_SECONDS
    local function add(loc, uncertain)
        if not uncertain then has_direct_match = true end
        local key = loc.uri .. ':' .. loc.range.start.line .. ':' .. loc.range.start.character
        if not seen[key] then result[#result + 1] = loc; seen[key] = true end
        return #result >= M.MAX_RESULTS
    end
    local function finish(incomplete)
        -- Editors can open a single Location immediately without asking the user.
        if #result == 1 and not has_direct_match then return {}, incomplete end
        return result, incomplete
    end
    local f = V.add(doc)
    local resolver
    for _, match in ipairs(matched) do
        local rule = match.rule
        if rule.kind == 'event' then
            events[#events + 1] = match
            event_keys[match.arg.literal] = true
        elseif rule.kind == 'target' then
            local name = match.arg.literal
            local services = language == 'lua' and service_files(V, match.site, rule)
            local short = name:match('([%w_]+)$')
            if short and name:match('^[%a_][%w_%.:>%-]*$') then
                if rule.targetPrefix then
                    name = name:sub(1, #name - #short) .. rule.targetPrefix .. short
                    short = rule.targetPrefix .. short
                end
                for _, id in ipairs(V.by_name[short]) do
                    control.check()
                    if os.clock() > deadline then return finish(true) end
                    local node = V.nodes[id]
                    if DECLARABLE[node.kind] and V.files[V.node_file[id]].language == language
                        and (name == short or node.qualified == name)
                        and (not services or services[V.node_file[id]])
                        and qualifier_matches(rule, graph.owner(node.qualified or node.name)) then
                        if add((location(V, id)), match.uncertain) then return finish(true) end
                    end
                end
            end
        else
            resolver = resolver or indirect.query(V, { rule }).resolve_targets
            for _, id in ipairs(resolver(f, match.site, match.arg, rule.kind == 'target')) do
                control.check()
                if os.clock() > deadline then return finish(true) end
                if add((location(V, id))) then return finish(true) end
            end
        end
    end
    if #events == 0 then return finish(false) end
    local files = {}
    for _, file in ipairs(V.file_order) do files[#files + 1] = file end
    for _, file in ipairs(V.new_files) do files[#files + 1] = file end
    table.sort(files, function(a, b) return V.files[a].path < V.files[b].path end)
    for _, file in ipairs(files) do
        control.check()
        if os.clock() > deadline then return finish(true) end
        local candidate = false
        if V.files[file].language == language then
            for _, match in ipairs(events) do
                if indirect.candidate(V.files[file], match.rule.register) then candidate = true; break end
            end
        end
        if candidate then
            local source = source_doc(V, file)
            if source and (language ~= 'lua' or indirect.has_lua_literal(source.source, event_keys)) then
                for _, site in ipairs(sites(source)) do
                    for _, match in ipairs(events) do
                        local rule = match.rule
                        local arg, range = site.args[rule.keyArgument], site.ranges[rule.keyArgument]
                        if (site.call == rule.register or site.api == rule.register) and arg and range
                            and arg.literal == match.arg.literal then
                            if add({ uri = source.uri, range = source:range(range[1], range[2]) }) then return finish(true) end
                        end
                    end
                end
            end
        end
    end
    return finish(false)
end

local function legacy_definition(V, doc, offset, rules)
    if doc:parse().language ~= 'lua' then return nil end
    local legacy = {}
    for _, rule in ipairs(rules) do
        if (not rule.shared or rule.legacy)
            and (not rule.language or rule.language == 'lua') then legacy[#legacy + 1] = rule end
    end
    rules = legacy
    if #rules == 0 then return nil end
    local tokens = doc:tokens()
    local matched = {}
    for i = 1, tokens.n do
        if i % 128 == 0 then control.check() end
        local name = call_name(tokens, i)
        for _, rule in ipairs(rules) do
            if call_matches(name, rule.call) then
                local value, first, last = literal_argument(tokens, i, rule.argument)
                if value and first <= offset and offset < last then matched[#matched + 1] = { rule, value } end
            end
        end
    end
    if #matched == 0 then return nil end
    local result, seen, files = {}, {}, {}
    local function add(loc)
        local start = loc.range.start
        local key = loc.uri .. ':' .. start.line .. ':' .. start.character
        if not seen[key] then
            seen[key] = true
            result[#result + 1] = loc
        end
        return #result >= M.MAX_RESULTS
    end
    local calls, keys = {}, {}
    local deadline = os.clock() + M.SCAN_SECONDS
    for _, match in ipairs(matched) do
        if match[1].targetKind == 'declaration' then
            for _, id in ipairs(V.by_name[match[2]]) do
                control.check()
                if os.clock() > deadline then return result, true end
                local node = V.nodes[id]
                if DECLARABLE[node.kind] and V.files[V.node_file[id]].language == 'lua' then
                    local owner = graph.owner(node.qualified or node.name)
                    if qualifier_matches(match[1], owner) and add(location(V, id)) then
                        return result, true
                    end
                end
            end
        elseif match[1].targetKind == 'key' then
            keys[#keys + 1] = match
        else
            calls[#calls + 1] = match
        end
    end
    if #calls == 0 and #keys == 0 then return result, false end
    local scoped = #calls == 0
    local seen_files = {}
    for _, match in ipairs(keys) do
        local path = match[1].targetPath
        if not path then scoped = false; break end
        local f = V.file_index[path]
        if f and not seen_files[f] then files[#files + 1] = f; seen_files[f] = true end
    end
    if not scoped then
        files = {}
        for _, f in ipairs(V.file_order) do files[#files + 1] = f end
        for _, f in ipairs(V.new_files) do files[#files + 1] = f end
    end
    table.sort(files, function(a, b) return V.files[a].path < V.files[b].path end)
    for _, f in ipairs(files) do
        control.check()
        if os.clock() > deadline then return result, true end
        if V.files[f].language == 'lua' then
            local file_keys = {}
            for _, match in ipairs(keys) do
                if not match[1].targetPath or match[1].targetPath == V.files[f].path then file_keys[#file_keys + 1] = match end
            end
            local target = source_doc(V, f)
            if target then
                local candidate = #file_keys > 0
                for _, match in ipairs(calls) do
                    local tail = match[1].target:match('([%w_]+)$')
                    if target.source:find(tail, 1, true) then candidate = true; break end
                end
                if candidate then
                    local T = target:tokens()
                    for i = 1, T.n do
                        if i % 128 == 0 then
                            control.check()
                            if os.clock() > deadline then return result, true end
                        end
                        local name = #calls > 0 and call_name(T, i)
                        for _, match in ipairs(calls) do
                            if call_matches(name, match[1].target) then
                                local value, first, last = literal_argument(T, i, match[1].targetArgument)
                                if value == match[2] then
                                    if add({ uri = target.uri, range = target:range(first, last) }) then
                                        return result, true
                                    end
                                end
                            end
                        end
                        if #file_keys > 0 then
                            local value, owner = key_literal(T, i)
                            if value then
                                for _, match in ipairs(file_keys) do
                                    if value == match[2] and qualifier_matches(match[1], owner)
                                        and add({ uri = target.uri, range = target:range(T.s[i] - 1, T.e[i]) }) then
                                        return result, true
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return result, false
end

local function configured_definition(V, doc, offset)
    local rules = definition_rules(V.root)
    if #rules == 0 then return nil end
    local shared, incomplete = shared_definition(V, doc, offset, rules)
    local legacy, legacy_incomplete = legacy_definition(V, doc, offset, rules)
    if shared == nil then return legacy, legacy_incomplete end
    local seen = {}
    local function key(loc)
        return loc.uri .. ':' .. loc.range.start.line .. ':' .. loc.range.start.character
    end
    for _, loc in ipairs(shared) do seen[key(loc)] = true end
    for _, loc in ipairs(legacy or {}) do
        if not seen[key(loc)] then
            if #shared >= M.MAX_RESULTS then return shared, true end
            seen[key(loc)] = true
            shared[#shared + 1] = loc
        end
    end
    return shared, incomplete or legacy_incomplete or false
end

local function at(req)
    local doc = request_doc(req)
    if not doc then return nil end
    local V = view(req.session, req.root, req.includePaths)
    local f = V.add(doc)
    if not f then return nil end
    memory.record('view')
    local offset = doc:offset(req.position)
    local c = cursor(doc, offset, V, f, req.method == 'lsp_definition')
    memory.record('cursor')
    local targets, reason, evidence, macro_state = {}
    if c and c.decl then targets = { V.id_of[f][c.decl] }
    elseif c then
        if req.method == 'lsp_definition' and V.files[f].language == 'lua' and not c.recv
            and (c.kind == 'call' or c.kind == 'ref' or c.kind == 'symbol') then
            local _, T = M.full(V, f)
            local binding = T and require('codeoutline.analysis.lua.lua_bindings').local_declaration(T, c.name, c.first)
            if binding and binding.parameter then
                c.parameter = doc:range(T.s[binding.token] - 1, T.e[binding.token])
                return V, doc, c, targets, f, offset
            elseif binding and not binding.imported and c.kind == 'call' then
                c.local_call = binding.token
            end
        end
        c.line = doc:position(c.first).line + 1
        targets, reason, evidence, macro_state, c.receiver_origin = resolve_site(
            V, f, c.from, c.name, c.kind, c.recv, c.evidence, c.first, c.index, c.line, req.method == 'lsp_definition')
        c.reason, c.evidence, c.macro_state = reason, c.kind == 'type' and c.evidence or evidence, macro_state
    end
    return V, doc, c, targets, f, offset
end

local handlers = {}

local function lua_self_member(V, f, c)
    return c and c.recv == 'self' and V.files[f].language == 'lua'
        and (c.kind == 'member_call' or c.kind == 'member_symbol')
end

local function definition_tags(V, f, c, candidates, rank, definition)
    local self_fallback = lua_self_member(V, f, c) and c.evidence and c.evidence:match('^lua%-self:%d+$')
    local ids, info = require('codeoutline.query.definition_candidates').find(
        V, f, c, V.js_context, self_fallback, true, candidates, rank, definition)
    local result, seen, bytes, started, count = {}, {}, 0, os.clock(), 0
    for _, id in ipairs(ids) do
        local g = V.node_file[id]
        local size = V.files[g].size or 0
        if not seen[g] then
            if count >= 4 or size > M.MAX_FILE_BYTES or bytes + size > 2 * M.MAX_FILE_BYTES
                or os.clock() - started >= 0.5 then info.truncated = true; break end
            seen[g], bytes, count = true, bytes + size, count + 1
        end
        local _, hit = locate(V, id)
        if hit and hit.parent and V.files[g].language == 'lua' then
            local _, tokens = M.full(V, g)
            if not tokens or require('codeoutline.analysis.lua.lua_bindings').has_local_receiver(tokens, c.recv, hit.start_byte) then hit = nil end
        end
        if hit then result[#result + 1] = id end
    end
    return result, info.truncated
end

-- Follow a documented parameter field into a local alias. Only inspect the
-- current document and a bounded chain of sibling class modules.
local function documented_field_methods(V, f, doc, T, binding, site)
    local i = binding.token
    if binding.hint ~= '?' or T:text(i - 1) ~= 'local' or T:text(i + 1) ~= '='
        or T.k[i + 2] ~= 'id' or T:text(i + 3) ~= '.' or T.k[i + 4] ~= 'id' then return end
    if not T.s[i + 5] then return end
    if T:line(i + 5) == T:line(i + 4) and T:text(i + 5) ~= ';' then return end
    local bindings = require('codeoutline.analysis.lua.lua_bindings')
    local name, field = T:text(i + 2), T:text(i + 4)
    local param = bindings.local_declaration(T, name, T.s[i] - 1)
    if not param or not param.parameter then return end
    for _, key in ipairs({ name, site.recv }) do
        local start = key == name and param.token or i
        for _, write in ipairs(T.lua_bindings[key]) do
            if write.assignment and write.token > start and T.s[write.token] - 1 < site.first then return end
        end
    end
    local source = doc.source
    local before = source:sub(math.max(1, T.s[param.a] - 4096), T.s[param.a] - 1)
    local class
    for line in before:gmatch('[^\r\n]+') do
        if not line:match('^%s*%-%-%-') then
            if line:find('%S') then class = nil end
        else
            class = line:match('@param%s+' .. name .. '%s+([%w_]+)%f[%s%z]') or class
        end
    end
    if not class then return end
    local first = source:find('%-%-%-@class%s+' .. class .. '%f[^%w_]')
    if not first then return end
    local owner
    for line in source:sub(first, first + 16383):gmatch('[^\r\n]+') do
        if not line:match('^%s*%-%-%-') then break end
        if line:find('@class', 1, true) and line:match('@class%s+([%w_]+)') ~= class then break end
        owner = line:match('@field%s+' .. field .. '%s+([%w_]+)%f[%s%z]')
        if owner then break end
    end
    local dir = V.files[f].path:match('^(.*/)') or ''
    for depth = 1, 4 do
        if not owner then return end
        control.check()
        local ids = {}
        for index, id in ipairs(V.by_name[site.name]) do
            if index % 128 == 0 then control.check() end
            local node = V.nodes[id]
            if V.files[V.node_file[id]].language == 'lua' and node.kind == 'method'
                and node.qualified == owner .. ':' .. site.name then
                ids[#ids + 1] = id
                if #ids >= M.MAX_RESULTS then return ids, true end
            end
        end
        if #ids > 0 then return ids end
        local file = V.file_index[dir .. owner .. '.lua']
        if not file or (V.files[file].size or 0) > M.MAX_FILE_BYTES then return end
        local base = source_doc(V, file)
        owner = base and base.source:sub(1, 4096):match('%-%-%-@class%s+' .. owner .. '%s*:%s*([%w_]+)')
    end
end

local function supported_member_tag(V, f, c, id)
    if not c.recv then return false end
    local language = V.files[f].language
    if language == 'javascript' or language == 'typescript' then
        local member = V.nodes[id]
        if V.node_file[id] ~= f or not member.parent then return false end
        local owner = V.files[f].nodes[member.parent]
        if owner.kind ~= 'class' or owner.name ~= c.recv then return false end
        local doc, hit = locate(V, id)
        return hit and doc.source:sub(hit.start_byte + 1, hit.name_start):find('%f[%w_$]static%f[^%w_$]') ~= nil
    end
    if language ~= 'lua' then return false end
    if c.receiver_origin then return true end
    local bindings = require('codeoutline.analysis.lua.lua_bindings')
    local _, source_tokens = M.full(V, f)
    if not source_tokens or bindings.has_local_receiver(source_tokens, c.recv, c.first) then return false end
    local node = V.nodes[id]
    if graph.owner(node.qualified) ~= c.recv and bindings.member_alias(node, c.recv .. '.' .. c.name) then return true end
    local _, hit = locate(V, id)
    local _, tokens = M.full(V, V.node_file[id])
    return hit and tokens and not bindings.has_local_receiver(tokens, c.recv, hit.start_byte)
        and bindings.has_global_table_initializer(tokens, c.recv, hit.start_byte)
end

-- Best-effort idle work: share the exact caches used by navigation, rather
-- than retaining answers that could outlive a document/configuration change.
function handlers.lsp_warm(req)
    local doc = request_doc(req)
    if not doc or #doc.source > M.MAX_FILE_BYTES then return { files = 0 } end
    local V = view(req.session, req.root, req.includePaths, req.uri)
    local f = V.add(doc)
    if not f then return { files = 0 } end
    local started, files, bytes = xtimer.now_ms(), 0, 0
    local function warm(target)
        control.check()
        local draft = V.drafts[target]
        if not draft then
            local path = paths.key(V.idx:abs(V.files[target].path))
            for _, candidate in pairs(sessions[req.session] or {}) do
                if candidate.path and paths.key(candidate.path) == path then draft = candidate; break end
            end
        end
        local size = draft and #draft.source or V.files[target].size or 0
        if files >= 4 or size > M.MAX_FILE_BYTES or bytes + size > 2 * M.MAX_FILE_BYTES
            or xtimer.now_ms() - started >= 500 then return false end
        if draft then V.add(draft) end
        local rec = M.full(V, target)
        if not rec then return false end
        files, bytes = files + 1, bytes + size
        local lang = rec.language
        if require('codeoutline.analysis.type_uses').languages[lang] or lang == 'python' or lang == 'javascript'
            or lang == 'lua' then V.js_context.ordinary.data(target) end
        return true
    end
    warm(f)
    local direct = graph.dependencies(V, f, V.js_context, true)
    local candidates = {}
    for target in pairs(direct) do if target ~= f then candidates[#candidates + 1] = target end end
    table.sort(candidates, function(a, b) return V.files[a].path < V.files[b].path end)
    for _, target in ipairs(candidates) do
        if files >= 4 or xtimer.now_ms() - started >= 500 then break end
        warm(target)
    end
    return { files = files }
end

function handlers.lsp_implementation(req)
    local V, _, _, targets = at(req)
    if not V then return {} end
    local relationships = require('codeoutline.analysis.implementations').context(V, V.js_context)
    local result, seen = {}, {}
    for _, target in ipairs(targets) do
        for _, id in ipairs(relationships.outgoing(target)) do
            if not seen[id] then seen[id] = true; result[#result + 1] = (location(V, id)) end
        end
    end
    return result, relationships.incomplete
end

local function token_after(T, offset)
    local low, high = 1, T.n + 1
    while low < high do
        local middle = math.floor((low + high) / 2)
        if T.e[middle] <= offset then low = middle + 1 else high = middle end
    end
    return low
end

local function resolved_definition(V, doc, c, targets, f, offset, rank)
    if c and c.parameter then return { { uri = doc.uri, range = c.parameter } } end
    if not c and (V.files[f].language == 'javascript' or V.files[f].language == 'typescript') then
        local events = require('codeoutline.analysis.shared_events').context(V, V.js_context)
        local found, recognized = events.definition(f, offset, doc:position(offset).line + 1)
        if recognized then
            local result = {}; for _, id in ipairs(found) do result[#result + 1] = (location(V, id)) end
            return result, events.incomplete or V.js_context.workspace_incomplete
        end
    end
    local configured, incomplete
    -- Rule arguments are strings or referenced values, never the name of a
    -- call/declaration itself. Avoid collecting dispatch sites for ordinary F12.
    if not c or not c.decl and c.kind ~= 'call' and c.kind ~= 'member_call' and c.kind ~= 'new' then
        configured, incomplete = configured_definition(V, doc, offset)
        memory.record('configured')
    end
    if configured then return configured, incomplete end
    local line = doc:position(offset).line + 1
    if #targets == 0 and c and c.kind == 'call' and C_FAMILY[V.files[f].language] then
        -- Unknown build flags block execution binding, but F12 can still show
        -- the macro declaration sites that may be active at this call.
        local _, definitions = require('codeoutline.analysis.cpp.cpp_macros').resolve(V, f, c.name, line, V.js_context, true)
        memory.record('macros')
        if definitions and #definitions > 0 then targets = definitions end
    end
    -- Selecting a loader's member asks for that value, not the imported file.
    if #targets == 0 and c and type(c.evidence) == 'string' and c.evidence:match('^lua%-value:') then return {} end
    local lua_self = lua_self_member(V, f, c)
    local importer = false
    local is_lua = V.files[f].language == 'lua'
    if c and not c.decl and not lua_self and not is_lua then
        -- `require`/`dofile` themselves name the file they load, not a same-named project function.
        for _, imp in ipairs(V.files[f].imports or {}) do
            if imp.line == line and imp.kind == c.name then importer = true end
        end
    end
    if (is_lua and (not c or not c.decl) and not lua_self)
        or (not is_lua and (#targets == 0 or importer)) then
        -- An import line: `require "a.b"`, `dofile("x.lua")`, `#include <x.h>`, `from . import m`.
        local files, matched = import_targets(V, f, line, offset)
        if #files > 0 or importer or is_lua and matched then
            return files, V.js_context.include_incomplete or V.js_context.workspace_incomplete or V.js_context.go_incomplete or V.js_context.go_methods_incomplete or V.js_context.rust_incomplete or V.js_context.receiver_incomplete
        end
    end
    local native, native_incomplete = require('codeoutline.analysis.foreign_definition').resolve(
        V, doc, c, targets, f, offset, deps, source_doc, location, M.MAX_FILE_BYTES)
    if native then return native, native_incomplete end
    memory.record('foreign')
    if #targets == 0 then
        if C_FAMILY[V.files[f].language] then
            local entries, info = require('codeoutline.query.external_headers').find(V, f, c, V.js_context, probe_includes)
            if memory.enabled then memory.record('headers', { files = info.files, hits = info.hits,
                bytes = info.bytes, truncated = info.truncated }) end
            if #entries > 0 then
                local result = {}
                for _, entry in ipairs(entries) do
                    local header = documents.new(documents.uri(entry.file), entry.source)
                    result[#result + 1] = { uri = header.uri, range = header:range(entry.node.name_start, entry.node.name_end) }
                end
                return result, info.truncated
            end
        end
        -- A resolved implementation takes precedence over the local alias.
        if c and not c.decl and not c.recv and c.kind == 'call' then
            local rec, T = M.full(V, f)
            local token = c.local_call
            if T and rec.language ~= 'lua' then
                token = require('codeoutline.query.completion').local_call(rec, T, c, token_after(T, c.first))
            end
            if token then return { { uri = doc.uri, range = doc:range(T.s[token] - 1, T.e[token]) } } end
        end
        if c and c.recv and V.files[f].language == 'lua' then
            local _, T = M.full(V, f)
            local binding = T and require('codeoutline.analysis.lua.lua_bindings').local_declaration(T, c.recv, c.first)
            if binding and binding.parameter then return {} end
            if binding and (c.kind == 'member_call' or c.kind == 'member_symbol') then
                local methods, limited = documented_field_methods(V, f, doc, T, binding, c)
                if methods then
                    local result = {}
                    for _, id in ipairs(methods) do result[#result + 1] = (location(V, id)) end
                    return result, limited
                end
            end
        end
        local ids, truncated = definition_tags(V, f, c, nil, rank, true)
        local result = {}
        for _, id in ipairs(ids) do result[#result + 1] = (location(V, id)) end
        local member = c and (c.kind == 'member_call' or c.kind == 'member_symbol')
        local weak = member and (#ids ~= 1 or not supported_member_tag(V, f, c, ids[1]))
        return result, truncated or V.js_context.include_incomplete or V.js_context.workspace_incomplete
            or V.js_context.go_incomplete or V.js_context.go_methods_incomplete or V.js_context.cpp_receivers_incomplete or V.js_context.rust_incomplete or V.js_context.receiver_incomplete, weak
    end
    if c.decl and is_decl(V.nodes[targets[1]]) then
        -- From a declaration, go to its definitions.
        local defs = {}
        for _, id in ipairs(sorted(expand(V, { [targets[1]] = true }))) do
            if not is_decl(V.nodes[id]) then defs[#defs + 1] = id end
        end
        if #defs > 0 then targets = defs end
    end
    local result = {}
    for _, id in ipairs(targets) do result[#result + 1] = (location(V, id)) end
    return result, V.js_context.include_incomplete or V.js_context.workspace_incomplete or V.js_context.go_incomplete or V.js_context.go_methods_incomplete or V.js_context.cpp_receivers_incomplete or V.js_context.rust_incomplete or V.js_context.receiver_incomplete
end

local function lexical_literal(T, token, language)
    if T.k[token] ~= 'str' or T.e[token] - T.s[token] > 1024 then return nil end
    local value = T:text(token)
    if language == 'lua' then return string_value(value) end
    local quote = value:sub(1, 1)
    if #value >= 2 and (quote == '"' or quote == "'" or quote == '`') and value:sub(-1) == quote then
        return value:sub(2, -2)
    end
    return value
end

-- A direct string argument belongs to its innermost call. Skip balanced
-- expressions in earlier arguments when looking for the opening parenthesis.
local function literal_call(T, token, language)
    local i, after = token - 1, token + 1
    while T.k[i] == 'nl' do i = i - 1 end
    while T.k[after] == 'nl' do after = after + 1 end
    local first, last = T:text(i), T:text(after)
    if (first ~= '(' and first ~= ',') or (last ~= ')' and last ~= ',') then return nil end
    local scanned = 0
    while i > 0 do
        scanned = scanned + 1
        if scanned % 128 == 0 then control.check() end
        local word, pair = T:text(i), T.m[i]
        if pair and pair < i then
            i = pair
        elseif word == '(' then
            if not pair or pair <= token then return nil end
            local lua = language == 'lua'
            local name = call_name(T, i - 1, lua and LUA_MEMBER or MEMBER)
            if name and (not lua or literal_argument(T, i - 1, nil, token)) then return name end
            local subscript = T:text(i - 1) == ']' and T.m[i - 1]
            if subscript and T.k[subscript - 1] == 'id' then return T:text(subscript - 1) .. '[]' end
            return nil
        elseif word == '[' or word == '{' then
            return nil
        end
        i = i - 1
    end
end

local dispatch_literal_names = {
    call = true, dispatch = true, emit = true, notify = true, on = true, once = true,
    post = true, publish = true, register = true, reply = true, replies = true,
    replys = true, request = true, rpc = true, send = true, subscribe = true,
}
local dispatch_literal_apis = {
    ['xthread.post'] = true, ['xthread.register'] = true,
    ['skynet.call'] = true, ['skynet.send'] = true,
    ['cluster.call'] = true, ['cluster.send'] = true,
    ['dservice.call'] = true, ['dservice.send'] = true,
}
local function dispatch_literal_call(name, language)
    if not name then return false end
    local leaf, indexed = name:gsub('%[%]$', '')
    if not leaf:match('^[%w_$]+$') then
        if language ~= 'lua' and (leaf:match('%.publish$') or leaf:match('%.subscribe$')) then return true end
        return dispatch_literal_apis[(name:gsub(':', '.'))] == true
    end
    leaf = leaf:gsub('(%l)(%u)', '%1_%2'):lower()
    if indexed > 0 then
        local suffix = leaf:match('[^_]*$')
        return suffix == 'reply' or suffix == 'replies' or suffix == 'replys'
    end
    return dispatch_literal_names[leaf]
end

local function lexical_ids(V, hits)
    local ids, seen = {}, {}
    for _, hit in ipairs(hits) do
        control.check()
        local file = V.file_index[hit.path]
        for i, id in ipairs(V.id_of[file] or {}) do
            if i % 128 == 0 then control.check() end
            local node = V.nodes[id]
            if not seen[id] and node.kind == hit.kind and node.qualified == hit.symbol
                and (V.drafts[file] or node.line == hit.start_line) then
                ids[#ids + 1], seen[id] = id, true
            end
        end
    end
    return ids
end

local function lexical_locations(V, ids, query, origin, offset, origin_call)
    local comparisons, dispatches, seen = {}, {}, {}
    local literals = { [query] = true }
    local has_lua_literal = require('codeoutline.analysis.indirect').has_lua_literal
    local truncated = false
    for _, id in ipairs(ids) do
        control.check()
        local file = V.node_file[id]
        local record, draft = V.files[file], V.drafts[file]
        if (draft and #draft.source or record.size or 0) > M.MAX_FILE_BYTES then
            truncated = true
        else
            local offsets = seen[file]
            if offsets == nil then
                local doc = source_doc(V, file)
                local relevant = doc and (record.language == 'lua' and has_lua_literal(doc.source, literals)
                    or doc.source:find(query, 1, true))
                offsets = relevant and {} or false
                seen[file] = offsets
            end
            if offsets then
                -- Populate the shared position cache before locating the node.
                local _, T = M.full(V, file)
                local doc, node = locate(V, id)
                if T and node and node.start_byte and node.end_byte then
                    local start, stop = token_after(T, node.start_byte), token_after(T, node.end_byte) - 1
                    for i = start, stop do
                        if i % 128 == 0 then control.check() end
                        local first, last = T.s[i] - 1, T.e[i]
                        if not offsets[first] and (file ~= origin or offset < first or offset >= last)
                            and lexical_literal(T, i, record.language) == query then
                            local comparison = T:text(i - 1) == '==' or T:text(i + 1) == '=='
                            if record.language == 'javascript' or record.language == 'typescript' then
                                comparison = comparison or T:text(i - 1) == '===' or T:text(i + 1) == '==='
                                    or T:text(i - 1) == '=' and T:text(i - 2) == '=='
                            end
                            local call = not comparison and literal_call(T, i, record.language)
                            if comparison or call ~= origin_call and dispatch_literal_call(call, record.language) then
                                offsets[first] = true
                                local matches = comparison and comparisons or dispatches
                                if #matches < 20 then
                                    matches[#matches + 1] = {uri = doc.uri, range = doc:range(first, last)}
                                else truncated = true end
                            end
                        end
                    end
                end
            end
        end
    end
    for _, result in ipairs(dispatches) do
        if #comparisons >= 20 then truncated = true; break end
        comparisons[#comparisons + 1] = result
    end
    return comparisons, truncated
end

local function argument_token(T, i, step)
    i = i + step
    while T.k[i] == 'nl' or T:text(i) == '\\' and T.s[i + 1] and T:line(i + 1) > T:line(i) do
        i = i + step
    end
    return i
end

-- Only a complete, adjacent argument of the innermost call can supply a hint.
local function argument_prefix(T, token, language)
    local comma = argument_token(T, token, -1)
    if T:text(comma) ~= ',' then return end
    local after = T:text(argument_token(T, token, 1))
    if after ~= ',' and after ~= ')' then return end
    local previous = argument_token(T, comma, -1)
    local prefix = T.k[previous] == 'id' and T:text(previous) or lexical_literal(T, previous, language)
    if not prefix then return end
    local i = argument_token(T, previous, -1)
    if T:text(i) ~= ',' and T:text(i) ~= '(' then return end
    while i > 0 do
        local word, pair = T:text(i), T.m[i]
        if pair and pair < i then
            i = pair
        elseif word == '(' then
            if pair and pair > token and T.k[i - 1] == 'id' and T:text(i - 2) ~= 'function' then
                return prefix
            end
            return
        elseif word == ';' or word == '[' or word == '{' then
            return
        end
        if i % 128 == 0 then control.check() end
        i = i - 1
    end
end

local function literal_candidate(V, id, query)
    if V.nodes[id].name:sub(-#query - 1) == '_' .. query then return true end
    local file = V.node_file[id]
    local draft = V.drafts[file]
    if (draft and #draft.source or V.files[file].size or 0) > M.MAX_FILE_BYTES then return false end
    local doc, node = locate(V, id)
    if not node or not node.start_byte or not node.end_byte then return false end
    local T = doc:tokens()
    for i = token_after(T, node.start_byte), token_after(T, node.end_byte) - 1 do
        if i % 128 == 0 then control.check() end
        if lexical_literal(T, i, V.files[file].language) == query then return true end
    end
    return false
end

local function lexical_definition(req, V, c, f, offset, deadline)
    local query = c and c.name
    local prefix = c and c.recv
    local origin_call, literal
    if not query or not prefix then
        local _, T = M.full(V, f)
        if T then
            local token = token_after(T, offset)
            if token <= T.n and T.s[token] - 1 <= offset then
                local language = V.files[f].language
                if not query then
                    query = lexical_literal(T, token, language)
                    if query then
                        literal = true
                        origin_call = literal_call(T, token, language)
                    elseif T.k[token] == 'id' then query = T:text(token) end
                end
                prefix = prefix or argument_prefix(T, token, language)
            end
        end
    end
    if not query or query == '' then return end
    local ok, hits = pcall(req.bm25_definition, V.idx, query, deadline, prefix)
    if not ok then
        if control.is_interrupted(hits) then error(hits, 0) end
        control.check()
        return
    end
    if not hits or #hits == 0 then return end
    local ids = lexical_ids(V, hits)
    local found, truncated = {}, false
    if c then found, truncated = definition_tags(V, f, c, ids, nil, true) end
    local locations = {}
    if #found > 0 then
        for _, id in ipairs(found) do locations[#locations + 1] = (location(V, id)) end
        return locations, truncated
    end

    -- Empty semantic results never veto BM25. Keep definitions ahead of callers.
    local others = {}
    for _, id in ipairs(ids) do
        local node = V.nodes[id]
        -- A forwarded command may repeat the enclosing wrapper's own name.
        -- Keep other definitions in this file and actual recursive calls.
        if not c and node.name == query and V.node_file[id] == f then
            local _, hit = locate(V, id)
            if hit and hit.start_byte and hit.end_byte and hit.start_byte <= offset and offset < hit.end_byte then
                goto next_hit
            end
        end
        local definition = node.name == query and not is_decl(node)
            and (not c or c.kind ~= 'member_call' or DECLARABLE[node.kind] or node.kind == 'constructor')
        if definition then locations[#locations + 1] = (location(V, id))
        else others[#others + 1] = id end
        ::next_hit::
    end
    if not c and #locations == 0 then
        local literals, limited = lexical_locations(V, ids, query, f, offset, origin_call)
        if #literals > 0 then return literals, limited end
        truncated = limited
    end
    for _, id in ipairs(others) do
        -- Keep prefixed handlers and callers containing the exact command,
        -- but never promote a partial BM25 term to a string destination.
        if not literal or literal_candidate(V, id, query) then
            locations[#locations + 1] = (location(V, id))
        end
    end
    return locations, truncated
end

local function rank_definition_tags(lookup, V, c, hits, deadline)
    if xtimer.now_ms() >= deadline then return end
    local candidates, count = {}, 0
    for _, hit in ipairs(hits) do
        local id = hit.id
        local f, node = V.node_file[id], V.nodes[id]
        if not V.drafts[f] and (node.kind == 'function' or node.kind == 'method') then
            local path, first = V.files[f].path, node.line
            local lines = candidates[path]
            if not lines then lines = {}; candidates[path] = lines end
            local entries = lines[first]
            if not entries then entries = {}; lines[first] = entries end
            entries[#entries + 1] = {text.valid(node.qualified), node.kind, math.max(first, node.end_line or first), id}
            count = count + 1
        end
    end
    if count == 0 then return end
    local previous, expired = control.callback, {}
    control.callback = function()
        if previous then previous() end
        if xtimer.now_ms() >= deadline then error(expired, 0) end
    end
    local ok, ranks = pcall(lookup, V.idx, c.name, deadline, c.recv, candidates, count)
    control.callback = previous
    if ok and xtimer.now_ms() < deadline then return ranks end
    if not ok and control.is_interrupted(ranks) then error(ranks, 0) end
    control.check()
end

function handlers.lsp_definition(req)
    local started = xtimer.now_ms()
    local V, doc, c, targets, f, offset = at(req)
    if not V then return false end
    local rank
    memory.record('resolved_site')
    if c and req.bm25_definition then
        rank = function(hits)
            return rank_definition_tags(req.bm25_definition, V, c, hits, math.min(started + 800, xtimer.now_ms() + 180))
        end
    end
    local primary, incomplete, weak_members = resolved_definition(V, doc, c, targets, f, offset, rank)
    memory.record('primary')
    if weak_members and #primary == 1 then primary = {} end
    if #primary > 0 or not req.bm25_definition then return primary, incomplete end
    local deadline = math.min(started + 900, xtimer.now_ms() + 250)
    if xtimer.now_ms() >= deadline then return primary, incomplete end
    local previous, expired = control.callback, {}
    control.callback = function()
        if previous then previous() end
        if xtimer.now_ms() >= deadline then error(expired, 0) end
    end
    local ok, result, limited = pcall(lexical_definition, req, V, c, f, offset, deadline)
    memory.record('lexical')
    control.callback = previous
    if not ok then
        if result == expired or tostring(result):find('source changed during query', 1, true) then return primary, incomplete end
        error(result, 0)
    end
    return result or primary, incomplete or not not limited
end

-- Display tags may be truncated before a heavily annotated SDK declaration's
-- argument list. Recover only the selected function's bounded source span.
local function external_signature(entry)
    local label, node = entry.node.sig, entry.node
    if label and not label:match('%.%.%.$') then return label end
    if not node.name_start then return label end
    local source = entry.source:sub(node.name_start + 1, node.name_start + 4096)
    local doc = documents.new(documents.uri(entry.file), source, 0)
    local T = doc:tokens()
    if T and T:text(1) == node.name and T:text(2) == '(' and T.m[2] then
        return source:sub(1, T.e[T.m[2]]):gsub('%s+', ' ')
    end
    return label
end

-- Read adjacent comments from the validated definition source or its draft.
local function leading_comments(doc, hit, language)
    local line = doc:position(hit.start_byte).line + 1
    local prefix = doc.source:sub(doc.lines[line] + 1, hit.start_byte)
    local c_style = language ~= 'lua' and language ~= 'python'
    local marker = c_style and '//[/!]?' or language == 'lua' and '%-%-%-?' or '#'
    local comments = {}
    local in_block = false
    if prefix:find('%S') then
        local inline = c_style and prefix:match('^%s*/%*%*?(.-)%*/%s*$')
        if not inline or inline:find('*/', 1, true) or (language == 'rust' and prefix:match('^%s*/%*!')) then return comments end
        comments[1] = inline:match('^%s*(.-)%s*$')
    end
    for i = line - 1, math.max(1, line - 40), -1 do
        if doc.lines[line] - doc.lines[i] > 8192 then break end
        local text = doc.source:sub(doc.lines[i] + 1, doc.lines[i + 1]):match('^%s*(.-)%s*$')
        if (language == 'rust' and (text:match('^//!') or text:match('^/%*!')))
            or (language == 'python' and text:match('^#!')) then break end
        local comment = not in_block and text:match('^' .. marker .. '[ \t]*(.*)$')
        if comment then
            if language == 'lua' and (comment:match('^%[=*%[') or comment:match('^%]=*%]')) then break end
            comments[#comments + 1] = comment
        elseif c_style and (in_block or text:sub(-2) == '*/') then
            if not in_block then
                text = text:sub(1, -3)
                in_block = #comments + 1
            end
            if text:find('*/', 1, true) then break end
            local opening = text:match('^/%*[%*!]?(.*)$')
            comment = (opening or text:gsub('^%*', '')):match('^%s*(.-)%s*$')
            if comment ~= '' or not opening then comments[#comments + 1] = comment end
            if opening then in_block = false end
        else
            break
        end
    end
    if in_block then for i = #comments, in_block, -1 do comments[i] = nil end end
    return comments
end

local function python_docstring(V, f, hit)
    local _, T = M.full(V, f)
    if not T then return nil end
    local lo, hi = 1, T.n
    while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if T.s[mid] <= hit.name_start then lo = mid + 1 else hi = mid end
    end
    if T.s[lo] ~= hit.name_start + 1 then return nil end
    local i = lo + 1
    while T.s[i] and T.s[i] - 1 < math.min(hit.end_byte, hit.name_start + 8192) and T.k[i] ~= 'nl' do
        if T:text(i) == ':' then break end
        i = (T.m[i] and T.m[i] > i) and T.m[i] + 1 or i + 1
    end
    if T:text(i) ~= ':' then return nil end
    i = i + 1
    while T.k[i] == 'nl' or T.k[i] == 'indent' do i = i + 1 end
    if T.k[i] ~= 'str' or T.e[i] > hit.end_byte or T.e[i] - T.s[i] > 8192
        or (T.k[i + 1] and T.k[i + 1] ~= 'nl' and T.k[i + 1] ~= 'dedent' and T:text(i + 1) ~= ';') then return nil end
    local literal = T:text(i):gsub('^[rRuU]', '')
    local quote = literal:match('^"""') or literal:match("^'''") or literal:match('^["\']')
    if not quote or #literal < 2 * #quote or literal:sub(-#quote) ~= quote then return nil end
    local value = literal:sub(#quote + 1, -#quote - 1):gsub('\r\n?', '\n')
    local margin
    for indent in value:gmatch('\n([ \t]*)%S') do margin = math.min(margin or #indent, #indent) end
    if margin and margin > 0 then value = value:gsub('\n[ \t]+', function(indent) return '\n' .. indent:sub(margin + 2) end) end
    return value:match('^%s*(.-)%s*$')
end

local function definition_documentation(V, id)
    local node, f = V.nodes[id], V.node_file[id]
    local record = V.files[f]
    if not REFERENCE[node.kind] or (not V.drafts[f] and (record.size or 0) > M.MAX_FILE_BYTES) then return nil end
    local doc, hit = locate(V, id)
    if not hit then return nil end
    local language = record.language
    if language == 'python' then
        local value = python_docstring(V, f, hit)
        if value and value ~= '' then return { kind = 'markdown', value = value } end
    end
    local comments = leading_comments(doc, hit, language)
    local prose, annotations = {}, {}
    for i = #comments, 1, -1 do
        local comment = comments[i]
        if comment:match('^[@\\]%a+[%s:]') then
            annotations[#annotations + 1] = language == 'lua' and '---' .. comment or comment
        else
            prose[#prose + 1] = comment
        end
    end
    local value = table.concat(prose, '  \n'):match('^%s*(.-)%s*$')
    if language == 'csharp' then
        value = value:gsub('<param%s+name="([%w_]+)">', '**Parameter `%1`** ')
            :gsub('<typeparam%s+name="([%w_]+)">', '**Type parameter `%1`** ')
            :gsub('<paramref%s+name="([%w_]+)"%s*/>', '`%1`')
            :gsub('<see%s+cref="([^"\r\n]+)"%s*/>', '`%1`')
            :gsub('<returns>', '**Returns** '):gsub('<value>', '**Value** ')
        for _, tag in ipairs({ 'summary', 'remarks', 'param', 'typeparam', 'returns', 'value' }) do
            value = value:gsub('</?' .. tag .. '>', '')
        end
        value = value:match('^%s*(.-)%s*$')
    end
    if #annotations > 0 then
        local fence = language == 'lua' and '```lua\n' or '```text\n'
        value = value .. (value ~= '' and '\n\n' or '') .. fence .. table.concat(annotations, '\n') .. '\n```'
    end
    if value ~= '' then return { kind = 'markdown', value = value } end
end

-- Follow unmatched delimiters up to the cursor. Commas in nested calls,
-- literals and indexing expressions do not advance the enclosing argument.
function handlers.lsp_signature(req)
    local doc = request_doc(req)
    if not doc then return false end
    local T, offset = doc:tokens(), doc:offset(req.position)
    if not T then return false end
    local language = doc:parse().language
    local stack = {}
    local close = { [')'] = '(', [']'] = '[', ['}'] = '{' }
    local lua_blocks = { ['function'] = true, ['if'] = true, ['do'] = true, ['repeat'] = true }
    for i = 1, T.n do
        if T.s[i] - 1 >= offset then break end
        if i % 128 == 0 then control.check() end
        if language == 'lua' and T.k[i] == 'kw' then
            local s = T:text(i)
            if lua_blocks[s] and (s ~= 'function' or T:text(i - 1) ~= ':') then
                stack[#stack + 1] = { token = i, delimiter = s, block = true, argument = 0 }
            elseif s == 'end' or s == 'until' then
                while #stack > 0 do if table.remove(stack).block then break end end
            end
        elseif T.k[i] == 'op' then
            local s = T:text(i)
            if s == '(' or s == '[' or s == '{' then
                stack[#stack + 1] = { token = i, delimiter = s, argument = 0 }
            elseif close[s] then
                if stack[#stack] and stack[#stack].delimiter == close[s] then table.remove(stack) end
            elseif s == ',' and stack[#stack] then
                stack[#stack].argument = stack[#stack].argument + 1
            end
        end
    end
    local call
    local kotlin = language == 'kotlin'
    for i = #stack, 1, -1 do
        local entry = stack[i]
        -- A callback body is not an argument-editing context for its caller.
        -- Inner calls can still supply help; after `end` the outer call resumes.
        if entry.delimiter == 'function' then break end
        local name_token = entry.token - 1
        if kotlin and entry.delimiter == '(' and T:text(name_token) == '>' then
            local depth, k = 1, name_token - 1
            while k > 1 and depth > 0 do
                local s = T:text(k)
                if s == '>' then depth = depth + 1 elseif s == '<' then depth = depth - 1 end
                k = k - 1
            end
            if depth == 0 then name_token = k end
        end
        if entry.delimiter == '(' and T.k[name_token] == 'id' then
            call = entry; call.name_token = name_token; break
        end
    end
    if not call then return false end
    local name_token = call.name_token
    local query = {}
    for key, value in pairs(req) do query[key] = value end
    query.position = doc:position(T.s[name_token] - 1)
    local V, _, c, targets, f = at(query)
    if not V or not c or c.decl then return false end
    if #targets == 0 and language == 'lua' then targets = definition_tags(V, f, c) end
    local signatures, seen = {}, {}
    local function add_signature(node, label, uri, foreign, id)
        if foreign and not seen[foreign.label] then
            foreign.activeParameter = #foreign.parameters > 0 and math.min(call.argument, #foreign.parameters - 1) or nil
            foreign.documentation = id and definition_documentation(V, id) or foreign.documentation
            signatures[#signatures + 1] = foreign
            seen[foreign.label] = true
        elseif not foreign and REFERENCE[node.kind] and label and not seen[label] then
            local sig_doc = documents.new(uri, label, 0)
            local S = sig_doc:tokens()
            local opening
            for i = 1, S and S.n - 1 or 0 do
                if S:text(i) == node.name and S:text(i + 1) == '(' then opening = i + 1; break end
            end
            local ending = opening and S.m[opening]
            if ending then
                local parameters, start, i, angle_depth = {}, S.e[opening] + 1, opening + 1, 0
                while i <= ending do
                    local s = S:text(i)
                    if kotlin and S.k[i] == 'op' then
                        if s == '<' then angle_depth = angle_depth + 1
                        elseif s == '>' then angle_depth = math.max(0, angle_depth - 1) end
                    end
                    if i == ending or (s == ',' and angle_depth == 0) then
                        local parameter = label:sub(start, S.s[i] - 1):match('^%s*(.-)%s*$')
                        if parameter ~= '' and parameter ~= 'void' then parameters[#parameters + 1] = { label = parameter } end
                        start = S.e[i] + 1
                    elseif S.m[i] and S.m[i] > i then i = S.m[i] end
                    i = i + 1
                end
                signatures[#signatures + 1] = { label = label, parameters = parameters,
                    documentation = id and definition_documentation(V, id),
                    activeParameter = #parameters > 0 and math.min(call.argument, #parameters - 1) or nil }
                seen[label] = true
            end
        end
    end
    for _, id in ipairs(targets) do
        local node = V.nodes[id]
        add_signature(node, M.detail(V, V.node_file[id], node).sig, uri_of(V, V.node_file[id]),
            require('codeoutline.analysis.foreign').signature(node, language, T:text(name_token)), id)
    end
    if #targets == 0 and C_FAMILY[doc:parse().language] then
        -- Share definition lookup's bounded, source-validated external-header
        -- cache. SDK declarations stay query-local and never enter the index.
        local entries = require('codeoutline.query.external_headers').find(V, f,
            c, V.js_context, probe_includes)
        for _, entry in ipairs(entries) do
            add_signature(entry.node, external_signature(entry), documents.uri(entry.file))
        end
    end
    if #signatures == 0 then return false end
    return { signatures = signatures, activeSignature = 0, activeParameter = signatures[1].activeParameter }
end

function handlers.lsp_hover(req)
    local V, doc, c, targets, f = at(req)
    if not V then return false end
    local fallback = #targets == 0 and V.files[f].language == 'lua'
    if fallback then targets = definition_tags(V, f, c) end
    if #targets == 0 then return false end
    local parts = {}
    for k, id in ipairs(targets) do
        if k > M.MAX_HOVER then break end
        local node, rec = V.nodes[id], V.files[V.node_file[id]]
        local foreign = require('codeoutline.analysis.foreign').signature(node, doc:parse().language, doc.source:sub(c.first + 1, c.last))
        parts[#parts + 1] = '```' .. (foreign and doc:parse().language or rec.language or '') .. '\n'
            .. (foreign and foreign.label or M.detail(V, V.node_file[id], node).sig or node.qualified) .. '\n```'
        local documentation = definition_documentation(V, id)
        if documentation then parts[#parts + 1] = documentation.value end
        parts[#parts + 1] = (fallback and 'Definition candidate · ' or '')
            .. node.kind .. ' `' .. node.qualified .. '` — ' .. rec.path .. ':' .. node.line
    end
    return { contents = { kind = 'markdown', value = table.concat(parts, '\n\n') }, range = doc:range(c.first, c.last) }
end

function handlers.lsp_prepare_calls(req)
    local V, _, _, targets = at(req)
    if not V then return false end
    local result = {}
    for _, id in ipairs(targets) do
        if CALLS[V.nodes[id].kind] then result[#result + 1] = item(V, id) end
    end
    return #result > 0 and result or false
end

local function positions_left(t0, incomplete)
    return not incomplete and os.clock() - t0 <= M.POSITION_SECONDS
end

function handlers.lsp_incoming(req)
    local V = view(req.session, req.root, req.includePaths)
    local id = relocate(V, req.data)
    if not id then return {} end
    local name = V.nodes[id].name
    local hits, incomplete = scan(V, expand(V, { [id] = true }), name)
    local result, groups, t0 = {}, {}, os.clock()
    for _, hit in ipairs(hits) do
        if not positions_left(t0, false) then incomplete = true; break end
        local f, i = hit[1], hit[2]
        local from = V.files[f].refs.from[i]
        local key = f .. ':' .. from
        local group = groups[key]
        if not group then
            group = { from = from > 0 and item(V, V.id_of[f][from]) or file_item(V, f), fromRanges = {} }
            groups[key] = group
            result[#result + 1] = group
        end
        local range = site_range(V, f, i)
        if range then group.fromRanges[#group.fromRanges + 1] = range end
    end
    return result, incomplete
end

function handlers.lsp_outgoing(req)
    local V = view(req.session, req.root, req.includePaths)
    local f = type(req.data) == 'table' and type(req.data.path) == 'string' and V.file_index[req.data.path]
    if not f then return {} end
    if not V.drafts[f] then
        -- Reference positions of the calling file come from one exact reparse.
        local doc = source_doc(V, f)
        if doc then V.add(doc) end
    end
    local id
    id, f = relocate(V, req.data)
    if not f or (req.data.index ~= 0 and not id) then return {} end
    local from = id and index_of(V, id) or 0
    local refs = V.files[f].refs
    local result, groups = {}, {}
    for i = 1, #refs.name do
        if i % 128 == 0 then control.check() end
        if refs.from[i] == from then
            for _, dst in ipairs(resolve_site(V, f, from, refs.name[i], refs.kind[i], refs.recv[i], nil, refs.start and refs.start[i] or nil, i)) do
                local group = groups[dst]
                if not group then
                    group = { to = item(V, dst), fromRanges = {} }
                    groups[dst] = group
                    result[#result + 1] = group
                end
                local range = site_range(V, f, i)
                if range then group.fromRanges[#group.fromRanges + 1] = range end
            end
        end
    end
    return result, V.js_context.include_incomplete or V.js_context.workspace_incomplete or V.js_context.go_incomplete or V.js_context.go_methods_incomplete or V.js_context.cpp_receivers_incomplete or V.js_context.rust_incomplete or V.js_context.receiver_incomplete
end

function handlers.lsp_references(req)
    local V, _, c, targets = at(req)
    if not V then return {} end
    if #targets == 0 then return {}, V.js_context.workspace_incomplete or V.js_context.go_incomplete or V.js_context.go_methods_incomplete or V.js_context.cpp_receivers_incomplete or V.js_context.rust_incomplete or V.js_context.receiver_incomplete end
    local set = {}
    local type_ids = {}
    for _, id in ipairs(targets) do if TYPES[V.nodes[id].kind] then type_ids[#type_ids + 1] = id end end
    if #type_ids > 0 then
        local engine = require('codeoutline.query.type_references')
        for _, id in ipairs(type_ids) do
            if not engine.kinds[V.nodes[id].kind] or not require('codeoutline.analysis.type_uses').languages[V.files[V.node_file[id]].language] then
                return { error = 'Type references currently support explicit C/C++, C#, Java, Kotlin, TypeScript, Go and Rust positions' }
            end
        end
        local details = engine.query(V, { query_source = function(_, path)
            local source = source_doc(V, V.file_index[path]); return source and source.source, false
        end }, type_ids, { cache = binding_cache, max_nodes = M.MAX_RESULTS, include_paths = req.includePaths,
            time_limit_ms = 600, max_files = 16 })
        local result = {}
        if req.includeDeclaration then for _, target in ipairs(details.targets) do result[#result + 1] = location(V, target.id) end end
        for _, ref in ipairs(details.references) do
            if #result >= M.MAX_RESULTS then details.incomplete = true; break end
            local source = source_doc(V, V.file_index[ref.file])
            if source then result[#result + 1] = { uri = uri_of(V, V.file_index[ref.file]), range = source:range(ref.first, ref.last) } end
        end
        return result, details.incomplete
    end
    for _, id in ipairs(targets) do
        if not REFERENCE[V.nodes[id].kind] then
            return { error = 'References currently support functions, methods, constructors and macros only' }
        end
        set[id] = true
    end
    set = expand(V, set)
    local language = V.files[V.node_file[targets[1]]].language
    local name = (language == 'kotlin' or language == 'csharp') and V.nodes[targets[1]].name or c.name
    local hits, incomplete = scan(V, set, name)
    local result, t0 = {}, os.clock()
    if req.includeDeclaration then
        for _, id in ipairs(sorted(set)) do result[#result + 1] = (location(V, id)) end
    end
    for _, hit in ipairs(hits) do
        if not positions_left(t0, false) then incomplete = true; break end
        local range = site_range(V, hit[1], hit[2])
        if range then result[#result + 1] = { uri = uri_of(V, hit[1]), range = range } end
    end
    return result, incomplete
end

-- Shared with completion.lua, which registers its own handler.
M.view, M.request_doc, M.deps, M.source_doc = view, request_doc, deps, source_doc
function M.register(method, handler) handlers[method] = handler end

function M.handles(method) return handlers[method] ~= nil end

-- Returns { result = value (false for null), incomplete = bool } or { error = message }.
function M.execute(req)
    local result, incomplete = handlers[req.method](req)
    if type(result) == 'table' and result.error then return result end
    return { result = result, incomplete = incomplete or false }
end

return M
