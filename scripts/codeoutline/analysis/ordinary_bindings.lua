-- Ordinary binding evidence belongs to one query, never to the resident index.
local M = {}
local control = require('codeoutline.shared.control')
local function js(rec) return rec.language == 'javascript' or rec.language == 'typescript' or rec.language == 'arkts' end
local function evidence(rec, i)
    local refs = rec.refs
    if refs.receiver and refs.receiver[i] ~= '' then return refs.receiver[i] end
    return refs.binding and refs.binding[i] or refs.lua_binding and refs.lua_binding[i]
        or refs.js_receiver and refs.js_receiver[i]
end

function M.context(G, ctx, source, options)
    options = options or {}
    local storage = options.cache or { entries = {}, order = {}, bytes = 0 }
    local cache, order = storage.entries, storage.order
    local validated = {}
    local max_files, max_bytes = options.max_files or storage.max_files or 16, options.max_bytes or 8 * 1024 * 1024
    while #order > 0 and (#order > max_files or storage.bytes > max_bytes) do
        local old = table.remove(order, 1); storage.bytes = storage.bytes - cache[old].weight; cache[old] = nil
    end
    local C = { stats = { parses = 0, files = 0, bytes = 0, alias_files = 0, alias_bytes = 0 } }
    -- A query may visit more headers than the shared full-evidence FIFO holds.
    -- Retain only their small, validated alias lists for this query, so looking
    -- up another name does not repeatedly parse the same evicted headers.
    local query_aliases = {}
    local max_alias_files, max_alias_bytes = options.max_alias_files or 1024, options.max_alias_bytes or 1048576
    local function alias_list(rec, list)
        list = list or {}
        if not query_aliases[rec.nodes] then
            local weight = 64 + #list * 128
            for _, alias in ipairs(list) do
                weight = weight + #(alias.name or '') + #(alias.target or '') + #(alias.scope or '')
            end
            if C.stats.alias_files < max_alias_files and C.stats.alias_bytes + weight <= max_alias_bytes then
                query_aliases[rec.nodes] = list
                C.stats.alias_files, C.stats.alias_bytes = C.stats.alias_files + 1, C.stats.alias_bytes + weight
            end
        end
        return list
    end
    function C.available(f)
        local rec = G.files[f]
        return rec.ordinary_bindings or rec.size ~= nil or source ~= nil
    end
    function C.source_size(f)
        local draft = source and source(f)
        return draft and #draft or G.files[f].size
    end
    local hints = {}
    local function alias_hints(f)
        if hints[f] and hints[f].record == G.files[f] then return hints[f].roots end
        local result = {}
        for _, name in ipairs(G.files[f].dispatch_calls or {}) do
            if name:sub(1, 1) == '@' then result[name:sub(2):match('^([%w_$]+)')] = true end
        end
        hints[f] = { record = G.files[f], roots = result }
        return result
    end
    local function read_source(f)
        local rec = G.files[f]
        control.check()
        local raw = source and source(f)
        if not raw then
            local file = assert(io.open(G.root .. '/' .. rec.path, 'rb'), 'cannot read binding source: ' .. rec.path)
            raw = file:read('a'); file:close()
            local crc = xcompress and xcompress.crc32 and xcompress.crc32(raw) or xutils.sha256_hex(raw)
            assert(#raw == rec.size and crc == rec.crc, 'source changed during query; retry: ' .. rec.path)
            if rec.encoding ~= 'utf-8' and rec.encoding ~= 'utf-8-bom' then
                raw = assert(xutils.to_utf8(raw, rec.encoding == 'gbk' and 'gbk' or 'auto'))
            end
        end
        return raw
    end
    local function cached_data(rec, raw)
        local key, entry = rec.nodes, cache[rec.nodes]
        if not entry then return nil end
        if not validated[key] then
            if not raw then return nil end
            local checksum = xcompress and xcompress.crc32 and xcompress.crc32(raw) or xutils.sha256_hex(raw)
            if entry.checksum ~= checksum or entry.size ~= #raw or entry.language ~= rec.language then return nil end
            validated[key] = true
        end
        C.stats.files, C.stats.bytes = #order, storage.bytes
        return entry.data
    end
    local function remember(rec, raw, data, weight)
        local key = rec.nodes
        if cache[key] then
            storage.bytes = storage.bytes - cache[key].weight; cache[key] = nil
            for i, old in ipairs(order) do if old == key then table.remove(order, i); break end end
        end
        while #order > 0 and (#order >= max_files or storage.bytes + weight > max_bytes) do
            local old = table.remove(order, 1); storage.bytes = storage.bytes - cache[old].weight; cache[old] = nil
        end
        if weight <= max_bytes then
            local checksum = xcompress and xcompress.crc32 and xcompress.crc32(raw) or xutils.sha256_hex(raw)
            cache[key] = { data = data, weight = weight, checksum = checksum, size = #raw, language = rec.language }
            order[#order + 1] = key; storage.bytes = storage.bytes + weight; validated[key] = true
        end
        C.stats.parses, C.stats.files, C.stats.bytes = C.stats.parses + 1, #order, storage.bytes
        return data
    end
    function C.cpp_aliases(f)
        local rec = G.files[f]
        if rec.ordinary_bindings or not G.root and not source then return rec.cpp_aliases or {} end
        local cached = cached_data(rec)
        if cached then return alias_list(rec, cached.cpp_aliases) end
        if query_aliases[rec.nodes] then return query_aliases[rec.nodes] end
        local raw = read_source(f)
        cached = cached_data(rec, raw)
        if cached then return alias_list(rec, cached.cpp_aliases) end
        local parsed = assert(require('codeoutline.parsing.parse').parse(rec.path, raw,
            { ranges = false, omit_signatures = true, cpp_aliases_only = true, language = rec.language }))
        assert(#parsed.nodes == #rec.nodes, 'source changed; refresh index before alias query: ' .. rec.path)
        for i, n in ipairs(parsed.nodes) do
            assert(n.qualified == rec.nodes[i].qualified and n.line == rec.nodes[i].line,
                'source changed; refresh index before alias query: ' .. rec.path)
        end
        local data = remember(rec, raw, { cpp_aliases = parsed.cpp_aliases, cpp_aliases_only = true },
            #raw + #(parsed.cpp_aliases or {}) * 256)
        return alias_list(rec, data.cpp_aliases)
    end
    function C.macros(f)
        local rec = G.files[f]
        if rec.cpp_macros then return rec.cpp_macros end
        local cached = cached_data(rec)
        if cached and not cached.cpp_aliases_only then return cached.cpp_macros end
        if not G.root and not source then return nil end
        local raw = read_source(f)
        cached = cached_data(rec, raw)
        if cached and not cached.cpp_aliases_only then return cached.cpp_macros end
        -- Macro visibility needs directive events, not a second syntax tree,
        -- receiver bindings or implementation evidence for the whole header.
        local macros = require('codeoutline.analysis.cpp.cpp_macros')
        if not options.cache then return macros.summary(rec, raw) end
        -- Reuse only source directives. Visibility, include choices and the
        -- active preprocessor environment still belong to this query.
        local pages = storage.directives
        if not pages then
            pages = { entries = {}, order = {}, bytes = 0, owners = setmetatable({}, { __mode = 'v' }) }
            storage.directives = pages
        end
        local key = rec.path
        local entry = pages.entries[key]
        local checksum = xcompress and xcompress.crc32 and xcompress.crc32(raw) or xutils.sha256_hex(raw)
        if entry and pages.owners[key] == rec.nodes and entry.language == rec.language
            and entry.size == #raw and entry.checksum == checksum then return entry.events end
        local events = macros.summary(rec, raw)
        local weight = 256 + #key + #events * 512
        for _, e in ipairs(events) do
            weight = weight + #(e.name or '') + #(e.expression or '') + #(e.path or '')
        end
        if entry then
            pages.bytes = pages.bytes - entry.weight
            pages.entries[key], pages.owners[key] = nil, nil
            for i, old in ipairs(pages.order) do if old == key then table.remove(pages.order, i); break end end
        end
        if weight <= 4 * 1024 * 1024 then
            while #pages.order >= 256 or pages.bytes + weight > 4 * 1024 * 1024 do
                local old = table.remove(pages.order, 1)
                pages.bytes = pages.bytes - pages.entries[old].weight
                pages.entries[old], pages.owners[old] = nil, nil
            end
            pages.order[#pages.order + 1], pages.owners[key] = key, rec.nodes
            pages.entries[key] = { events = events, weight = weight, language = rec.language,
                checksum = checksum, size = #raw }
            pages.bytes = pages.bytes + weight
        end
        return events
    end
    -- Inheritance queries need class headers and aliases, not every call,
    -- receiver, type-use site and method signature in the file.
    function C.hierarchy(f)
        local rec = G.files[f]
        if rec.language ~= 'cpp' or rec.ordinary_bindings or not G.root and not source then return C.data(f) end
        local cached = cached_data(rec)
        if cached and (not cached.cpp_aliases_only or cached.implementation_evidence) then return cached end
        local raw = read_source(f)
        cached = cached_data(rec, raw)
        if cached and (not cached.cpp_aliases_only or cached.implementation_evidence) then return cached end
        local parsed, T = require('codeoutline.parsing.parse').parse_tokens(rec.path, raw,
            { ranges = false, cpp_aliases_only = true, language = rec.language })
        local function check(ok) assert(ok, 'source changed; refresh index before hierarchy query: ' .. rec.path) end
        check(parsed and #parsed.nodes == #rec.nodes)
        local evidence, count = {}, 0
        for i, n in ipairs(parsed.nodes) do
            if i % 128 == 0 then control.check() end
            check(n.qualified == rec.nodes[i].qualified and n.line == rec.nodes[i].line)
            if n.kind == 'class' or n.kind == 'struct' then
                evidence[i] = { at = T.s[n.ti] - 1,
                    hierarchy_bases = require('codeoutline.analysis.type_bases').collect(T, n, rec.language) }
                count = count + 1
            end
        end
        return remember(rec, raw, { cpp_aliases = parsed.cpp_aliases, cpp_aliases_only = true,
            implementation_evidence = evidence }, #raw + count * 256 + #(parsed.cpp_aliases or {}) * 256)
    end
    function C.data(f, raw)
        local rec = G.files[f]
        if rec.ordinary_bindings then return rec end -- explicit in-memory parse
        local cached = cached_data(rec)
        if cached and not cached.cpp_aliases_only then return cached end
        if not G.root and not source then return rec end
        raw = raw or read_source(f)
        cached = cached_data(rec, raw)
        if cached and not cached.cpp_aliases_only then return cached end
        local parsed = options.parsed and options.parsed(f)
        parsed = parsed or assert(require('codeoutline.parsing.parse').parse(rec.path, raw,
            { ranges = false, ordinary_bindings = true, language = rec.language }))
        local function check(ok) assert(ok, 'source changed; refresh index before binding query: ' .. rec.path) end
        check(#parsed.nodes == #rec.nodes and #parsed.refs.name == #rec.refs.name)
        for i, n in ipairs(parsed.nodes) do
            check(n.qualified == rec.nodes[i].qualified and n.line == rec.nodes[i].line)
        end
        for i, name in ipairs(parsed.refs.name) do
            check(name == rec.refs.name[i] and parsed.refs.from[i] == rec.refs.from[i]
                and parsed.refs.line[i] == rec.refs.line[i] and parsed.refs.kind[i] == rec.refs.kind[i])
        end
        -- Keep only compact query evidence; source, tokens, and duplicate symbols die here.
        local data = { refs = { binding = parsed.refs.binding, js_receiver = parsed.refs.js_receiver, lua_binding = parsed.refs.lua_binding,
            receiver = parsed.refs.receiver },
            js_exports = parsed.js_exports, python_imports = parsed.python_imports, cpp_aliases = parsed.cpp_aliases,
            csharp_usings = parsed.csharp_usings, csharp_statics = parsed.csharp_statics,
            csharp_scopes = parsed.csharp_scopes, csharp_parameters = parsed.csharp_parameters, csharp_access = parsed.csharp_access }
        data.implementation_evidence = parsed.implementation_evidence
        data.lua_locals = parsed.lua_locals
        data.computed_calls = parsed.computed_calls
        data.lua_factory_members = parsed.lua_factory_members
        data.lua_self = parsed.lua_self
        data.static_dispatch = parsed.static_dispatch
        data.type_sites, data.type_parameters = parsed.type_sites, parsed.type_parameters
        data.type_exclusions = parsed.type_exclusions
        data.go_methods = parsed.go_methods
        data.go_frameworks = parsed.go_frameworks
        data.cpp_receivers = parsed.cpp_receivers
        data.cpp_macros = parsed.cpp_macros
        data.automatic_events = parsed.automatic_events
        data.shared_events = parsed.shared_events
        data.lua_callback_loops = parsed.lua_callback_loops
        data.rust_imports, data.rust_public = parsed.rust_imports, parsed.rust_public
        data.rust_impls = parsed.rust_impls
        data.rust_instance = parsed.rust_instance
        data.receivers = parsed.receivers
        local type_count = 0; for _ in pairs(parsed.type_sites or {}) do type_count = type_count + 1 end
        local static_count = 0
        for _, site in ipairs(parsed.static_dispatch and parsed.static_dispatch.sites or {}) do
            static_count = static_count + 1 + #site.registrations
        end
        local self_weight, self_seen = 0, {}
        for _, sites in pairs(data.computed_calls or {}) do
            self_weight = self_weight + 64 + #sites * 320
        end
        for _ in pairs(parsed.rust_instance or {}) do self_weight = self_weight + 32 end
        for _, header in pairs(parsed.rust_impls or {}) do
            self_weight = self_weight + 128 + #(header.path or '') + #(header.args or '') + #(header.trait or '')
            for name in pairs(header.generics or {}) do self_weight = self_weight + #name + 32 end
        end
        for _, info in pairs(parsed.lua_self or {}) do
            if not self_seen[info] then
                self_seen[info] = true; self_weight = self_weight + 128
                for name in pairs(info.members) do self_weight = self_weight + #name + 64 end
                for name in pairs(info.fields) do self_weight = self_weight + #name + 64 end
            end
            self_weight = self_weight + 32
        end
        for _, members in pairs(parsed.lua_factory_members or {}) do
            self_weight = self_weight + 128
            for name in pairs(members) do self_weight = self_weight + #name + 64 end
        end
        local weight = #raw + #parsed.refs.name * 128 + #(parsed.js_exports or {}) * 256 + self_weight
            + (parsed.receivers and parsed.receivers.weight or 0)
            + type_count * 256 + #(parsed.type_parameters or {}) * 96
            + static_count * 256
            + #(parsed.lua_locals or {}) * 256
            + #(parsed.python_imports or {}) * 256 + #(parsed.cpp_aliases or {}) * 256
            + #(parsed.csharp_usings or {}) * 256 + #(parsed.csharp_scopes or {}) * 256
            + #(parsed.csharp_parameters or {}) * 128 + #parsed.nodes * (parsed.implementation_evidence and 256 or 0)
            + #(parsed.rust_imports or {}) * 256 + #(parsed.rust_public or {}) * 32
            + #(parsed.cpp_macros or {}) * 256
            + (parsed.go_methods and (#parsed.nodes * 384 + #parsed.go_methods.bindings * 256
                + (parsed.go_methods.receiver_weight or 0)) or 0)
            + (parsed.cpp_receivers and parsed.cpp_receivers.weight or 0)
            + (parsed.go_frameworks and parsed.go_frameworks.weight or 0)
            + #(parsed.automatic_events or {}) * 512
            + (parsed.shared_events and parsed.shared_events.weight or 0)
            + (parsed.lua_callback_loops and parsed.lua_callback_loops.weight or 0)
        return remember(rec, raw, data, weight)
    end
    function C.evidence(f, i)
        local rec = G.files[f]
        local value = evidence(rec, i)
        if rec.language == 'go' and not C.available(f) then return value end
        if rec.language == 'go' then
            local data = require('codeoutline.analysis.go.go_methods').context(G, ctx).data(f)
            if not data then return 'go:?' end
            return data.evidence[i] or value
        end
        local kind = rec.refs.kind[i]
        if kind ~= 'call' and kind ~= 'member_call' and not (rec.language == 'csharp' and kind == 'new')
            and kind ~= 'ref' then return value end
        if rec.language == 'lua' then
            if rec.refs.lua_binding then return value end
            local wanted = rec.refs.recv[i] or rec.refs.name[i]
            if wanted == 'self' and C.available(f) then return evidence(C.data(f), i) or value end
            for _, imp in ipairs(rec.lua_imports or {}) do
                if imp.member == rec.refs.name[i] then return evidence(C.data(f), i) or value end
            end
            for _, name in ipairs(rec.lua_binding_names or {}) do
                if name == wanted then return evidence(C.data(f), i) or value end
            end
            return value
        end
        -- Explicit in-memory parses may already carry receiver evidence. Base
        -- index records keep only imports/exports; their barriers are lazy.
        if js(rec) and rec.refs.js_receiver then
            if kind ~= 'ref' and (kind ~= 'call' or value ~= '?') then return value end
            if kind ~= 'ref' and not next(alias_hints(f)) then return value end
        end
        local recv = rec.refs.recv[i]
        if (rec.language == 'c' or rec.language == 'cpp') and kind == 'member_call' and not recv then
            local data = require('codeoutline.analysis.cpp.cpp_receivers').context(G, ctx).data(f)
            if not data then return value end
            return data.evidence[i] or value
        end
        if rec.language == 'c' and kind == 'member_call' then return evidence(C.data(f), i) or value end
        if rec.language == 'python' and recv then return evidence(C.data(f), i) or value end
        if rec.language == 'cpp' and recv == 'this' then return value end
        if rec.language == 'rust' and require('codeoutline.analysis.rust.rust_packages').owner(G, f, ctx) then
            return require('codeoutline.analysis.rust.rust_packages').guard(ctx, function() return evidence(C.data(f), i) or value end) or value
        end
        if js(rec) or rec.language == 'python' or rec.language == 'csharp' or rec.language == 'cpp'
            or (rec.language == 'java' or rec.language == 'kotlin') and (kind == 'member_call' or kind == 'ref') then
            return evidence(C.data(f), i) or value
        end
        return value
    end

    -- Renamed calls can only originate in the target file or an import chain
    -- leading to it. Build this cheap reverse map from existing import records.
    -- No indexed source is opened; workspace lookup may read package manifests.
    local reverse
    function C.candidates(wanted)
        local found, queue = {}, {}
        for id in pairs(wanted) do
            local f = G.node_file[id]
            if (js(G.files[f]) or G.files[f].language == 'python') and not found[f] then
                found[f] = true; queue[#queue + 1] = f
            end
        end
        if #queue == 0 then return found end
        if not reverse then
            reverse = {}
            local function add(f, target)
                if target then reverse[target] = reverse[target] or {}; reverse[target][f] = true end
            end
            local files = {}
            for _, f in ipairs(G.file_order) do files[#files + 1] = f end
            for _, f in ipairs(G.new_files or {}) do files[#files + 1] = f end
            for _, f in ipairs(files) do
                local rec = G.files[f]
                control.check()
                if js(rec) then
                    for _, imp in ipairs(rec.imports) do add(f, require('codeoutline.analysis.js.js_resolution').module(G, f, imp.path, ctx, imp.kind)) end
                elseif rec.language == 'python' then
                    local module = require('codeoutline.analysis.python.python_bindings').module
                    for _, imp in ipairs(rec.imports) do
                        add(f, module(G, f, imp.path))
                        for _, name in ipairs(imp.names or {}) do
                            local path = imp.path
                            if path:sub(-1) ~= '.' then path = path .. '.' end
                            add(f, module(G, f, path .. name))
                        end
                    end
                end
            end
        end
        local at = 1
        while at <= #queue do
            control.check()
            for f in pairs(reverse[queue[at]] or {}) do
                if not found[f] then found[f] = true; queue[#queue + 1] = f end
            end
            at = at + 1
        end
        return found
    end
    function C.aliases(f, wanted, candidates)
        if G.files[f].language == 'csharp' then
            return require('codeoutline.analysis.csharp.csharp_bindings').incoming_aliases(G, f, wanted, ctx)
        end
        if not candidates[f] then return {} end
        local rec, hits, resolved = G.files[f], {}, {}
        local imports = {}
        local relevant = false
        for id in pairs(wanted) do if G.node_file[id] == f then relevant = true; break end end
        local function matches(ids)
            for _, id in ipairs(ids) do if wanted[id] then return true end end
            return false
        end
        if js(rec) then
            local resolver = require('codeoutline.analysis.js.js_resolution')
            for _, imp in ipairs(rec.js_imports or {}) do
                local target = resolver.module(G, f, imp.path, ctx)
                if target and candidates[target] and (imp.imported == '*'
                    or matches(resolver.imported(G, f, imp.path, imp.imported, ctx))) then
                    relevant = true; imports[imp.local_name] = true
                end
            end
        elseif not relevant and rec.language == 'python' then
            local resolver = require('codeoutline.analysis.python.python_bindings')
            for _, imp in ipairs(rec.imports) do
                local target = resolver.module(G, f, imp.path)
                if target and candidates[target] then
                    if not imp.names then relevant = true; break end
                    for _, name in ipairs(imp.names) do
                        if matches(resolver.imported(G, f, imp.path, name, ctx)) then relevant = true; break end
                        local path = imp.path .. (imp.path:sub(-1) == '.' and '' or '.') .. name
                        local sub = resolver.module(G, f, path)
                        if sub and candidates[sub] then relevant = true; break end
                    end
                end
                if relevant then break end
            end
        end
        if not relevant then return hits end
        local analyze = not js(rec)
        if js(rec) then
            local roots = alias_hints(f)
            for id in pairs(wanted) do
                if G.node_file[id] == f and roots[G.nodes[id].name] then analyze = true; break end
            end
            for name in pairs(imports) do if roots[name] then analyze = true; break end end
        end
        for i, kind in ipairs(rec.refs.kind) do
            if kind == 'call' or kind == 'member_call' or kind == 'ref' or imports[rec.refs.name[i]] or imports[rec.refs.recv[i]] then
                local value = (analyze or kind == 'ref') and C.evidence(f, i) or evidence(rec, i)
                local path = value and (value:match('^import:(.-)%z') or value:match('^py:import:(.-)%z'))
                if path then
                    local resolver = js(rec) and require('codeoutline.analysis.js.js_resolution') or require('codeoutline.analysis.python.python_bindings')
                    local target = resolver.module(G, f, path, ctx)
                    if not target or not candidates[target] then goto next_ref end
                end
                if value and (value:match('^node:') or value:match('^import:') or value:match('^py:'))
                    or imports[rec.refs.name[i]] or imports[rec.refs.recv[i]] then
                    if value == '' then value = nil end
                    local key = value or rec.refs.name[i] .. '\0' .. (rec.refs.recv[i] or '')
                    local targets = resolved[key]
                    if not targets then
                        if js(rec) then targets = require('codeoutline.analysis.js.js_resolution').resolve(G, f,
                            rec.refs.name[i], kind, rec.refs.recv[i], value, ctx)
                        else targets = require('codeoutline.analysis.python.python_bindings').resolve(G, f, value, ctx) end
                        targets = targets or {}; resolved[key] = targets
                    end
                    for _, id in ipairs(targets) do if wanted[id] then hits[i] = true; break end end
                end
            end
            ::next_ref::
        end
        return hits
    end
    return C
end

return M
