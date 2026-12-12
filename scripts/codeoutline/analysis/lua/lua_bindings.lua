-- Static Lua module return bindings. Never execute indexed source.
local M = {}
local control = require('codeoutline.shared.control')
local loaders = { require = true, dofile = true, loadfile = true }
local EXPORT_OWNER = '__exports'
local EMPTY = {}
-- Loader call at token j: a known loader name, or any dotted/plain name whose
-- last segment ends in `import` (`ks.import`, `skynet_import`). Returns the
-- kind recorded in lua_imports, the callee's last token, and the base name
-- used for shadow checks.
local function loader_call(T, j)
    if T.k[j] ~= 'id' then return nil end
    local k = j
    while T.k[k + 1] == 'op' and T:text(k + 1) == '.' and T.k[k + 2] == 'id' do k = k + 2 end
    local name = T:text(k)
    if k == j and loaders[name] then return name, k, name end
    if name:sub(-6) ~= 'import' then return nil end
    local parts = {}
    for x = j, k, 2 do parts[#parts + 1] = T:text(x) end
    return table.concat(parts, '.'), k, T:text(j)
end
local function literal(T, i)
    if T.k[i] ~= 'str' then return nil end
    local s = T:text(i)
    local long = s:match('^%[(=*)%[')
    if long then return s:sub(#long + 3, -#long - 3):gsub('^\r?\n', '', 1) end
    if s:find('\\', 1, true) then return nil end
    return s:sub(2, -2)
end

local function value_end(T, i)
    local tail = T:text(i)
    return (T.k[i] ~= 'op' or tail == ';' or tail == ',') and tail ~= 'and' and tail ~= 'or'
end

local function binding_at(bindings, name, token)
    local best
    for _, b in ipairs(bindings[name] or {}) do
        if b.token <= token and b.a <= token and b.b >= token
            and (not best or b.a > best.a or b.a == best.a and b.token > best.token) then best = b end
    end
    return best
end

-- If this receiver can be used as a table, a named guard followed by
-- "and require(...)" can only have produced the module on the right.
local function guarded_require(T, bindings, first)
    local last = first
    if T.k[first] == 'id' then
        while (T:text(last + 1) == '.' or T:text(last + 1) == ':') and T.k[last + 2] == 'id' do
            last = last + 2
        end
        if T:text(last + 1) == '(' then last = T.m[last + 1] end
    elseif T:text(first) == '(' then
        last = T.m[first]
    else return nil end
    if not last or T:text(last + 1) ~= 'and' then return nil end
    local loader = last + 2
    if T:text(loader) ~= 'require' or binding_at(bindings, 'require', loader - 1) then return nil end
    local open = loader + 1
    local parenthesized = T:text(open) == '('
    local arg = parenthesized and open + 1 or open
    local close = parenthesized and T.m[open] or arg
    if parenthesized and close ~= arg + 1 or not value_end(T, close + 1) then return nil end
    return literal(T, arg)
end

-- A nil-initialized local can receive a module in a sibling if block. Keep
-- possible imports at later uses, and stop on a write we cannot model. Only the
-- last write of each branch survives; sibling branches keep their source order.
local function conditional_hint(bindings, name, base, token, T, offset)
    if not base or not base.nil_local then return nil end
    local writes = bindings[name]
    if #writes > 32 then return nil end
    local branches, last, seen = {}, {}, {}
    for _, write in ipairs(writes) do
        local finished = token and write.b < token or offset and T.e[write.b] <= offset
        if base.token < write.token and finished then
            if write.assignment then
                if not write.branch or write.outer ~= base.a then return nil end
                local arm = write.arm or write.a
                if not seen[arm] then seen[arm], branches[#branches + 1] = true, arm end
                last[arm] = write
            elseif write.if_local and write.outer == base.a then
                -- Branch-local declarations can hide a different variable.
                return nil
            end
        end
    end
    local imports = {}
    for _, scope in ipairs(branches) do
        local import = last[scope].branch_import
        if import then imports[#imports + 1] = import end
    end
    if #imports == 1 then return 'lua:' .. imports[1] end
    if #imports > 1 then return 'lua-conditional:' .. table.concat(imports, ',') end
end

local function metatable_import(T, bindings, bound)
    if not bound then return nil end
    local call = bound.token + 2
    if T:text(bound.token + 1) ~= '=' or T:text(call) ~= 'setmetatable'
        or binding_at(bindings, 'setmetatable', call) or T:text(call + 1) ~= '('
        or T:text(call + 2) ~= '{' then return nil end
    local object_end = T.m[call + 2]
    if not object_end or T:text(object_end + 1) ~= ',' or T:text(object_end + 2) ~= '{' then return nil end
    local key = object_end + 3
    if T:text(key) ~= '__index' or T:text(key + 1) ~= '=' or T.k[key + 2] ~= 'id' then return nil end
    local close = key + 3
    if T:text(close) == ',' or T:text(close) == ';' then close = close + 1 end
    if T.m[object_end + 2] ~= close or T.m[call + 1] ~= close + 1
        or not value_end(T, close + 2) then return nil end
    local base = binding_at(bindings, T:text(key + 2), key + 2)
    return base and tonumber(base.hint:match('^lua:(%d+)$'))
end

local function declared_local(T, params, token)
    return T:text(token - 1) == 'local' or params[token] ~= nil
        or T:text(token - 1) == 'function' and T:text(token - 2) == 'local'
end

-- Shared lexical table-member lookup for normal references and query-only
-- configured callback aliases. Results are local parser node indices.
function M.local_members(nodes, scopes, name, token, scope, finish)
    local members = {}
    for index, n in ipairs(nodes) do
        if n.ti >= token and n.ti <= finish and scopes[n.ti] == scope
            and (n.qualified == name .. '.' .. n.name or n.qualified == name .. ':' .. n.name) then
            members[n.name] = index
        end
    end
    return members
end

function M.collect(r, T, bm)
    r.lua_imports, r.lua_exports, r.lua_locals = {}, {}, {}
    local details = not r.defer_analysis and (r.ranges or r.ordinary_bindings)
    local scopes, stack, params, bindings, function_scopes = {}, {}, {}, {}, {}
    -- Query-only: `then`/`else` do not open a block, so every arm of one `if`
    -- shares its scope. Arm openings tell sequential writes from alternatives.
    local arms = {}
    for i = 1, T.n do
        if stack[#stack] and bm[stack[#stack]] == i then stack[#stack] = nil end
        scopes[i] = stack[#stack] or 0
        if bm[i] and bm[i] > i then
            function_scopes[i] = T:text(i) == 'function' or function_scopes[scopes[i]]
            stack[#stack + 1] = i
        end
        if details and T.k[i] == 'kw' then
            local text = T:text(i)
            if text == 'then' or text == 'else' then
                local list = arms[scopes[i]]
                if not list then list = {}; arms[scopes[i]] = list end
                list[#list + 1] = i
            end
        end
        if T:text(i) == 'function' and T.k[i] == 'kw' then
            local p = i + 1
            while p < (bm[i] or i) and T:text(p) ~= '(' do p = p + 1 end
            for j = p + 1, (T.m[p] or p) - 1 do if T.k[j] == 'id' then params[j] = i end end
        end
    end
    local function add(name, token, scope, hint, imported, finish)
        bindings[name] = bindings[name] or {}
        -- Reassignment/parameter shadowing must not revive a global name
        -- after a loader value was bound under this lexical name.
        if hint == '?' and not imported and T:text(token + 2) ~= 'function' then
            for _, b in ipairs(bindings[name]) do
                if b.imported and b.token < token and b.a <= token and b.b >= token then imported = true end
            end
        end
        local binding = { token = token, a = scope, b = bm[scope] or T.n, hint = hint, imported = imported }
        bindings[name][#bindings[name] + 1] = binding
        if details then
            local local_decl = T:text(token - 1) == 'local'
            local next = T:text(token + 1)
            binding.local_declaration = declared_local(T, params, token)
            binding.parameter = params[token] ~= nil
            binding.nil_local = local_decl and (next == '=' and T:text(token + 2) == 'nil' and value_end(T, token + 3)
                or next ~= '=' and next ~= ',' and (T.k[token + 1] ~= 'op' or next == ';'))
            binding.assignment = not local_decl and not params[token] and next == '='
            if T:text(scope) == 'if' then
                binding.outer = scopes[scope]
                binding.if_local = local_decl or T:text(token - 2) == 'local' and T:text(token - 1) == 'function'
                local index = hint:match('^lua:(%d+)$')
                local last = index and finish or T:text(token + 2) == 'nil' and token + 2
                -- Any top-level write in the branch counts; the scope check
                -- already excludes writes nested in a deeper block.
                if binding.assignment and last and value_end(T, last + 1) then
                    binding.branch = true
                    binding.branch_import = index
                    for _, opening in ipairs(arms[scope] or EMPTY) do
                        if opening < token then binding.arm = opening else break end
                    end
                end
            end
        end
    end
    for i = 1, T.n do
        if i % 4096 == 0 then control.check() end
        if T.k[i] == 'id' then
            local prev, next = T:text(i - 1), T:text(i + 1)
            if params[i] then add(T:text(i), i, params[i], '?')
            elseif prev == 'function' and T:text(i - 2) == 'local' then add(T:text(i), i, scopes[i - 2], '')
            elseif prev == 'local' or (next == '=' and prev ~= '.' and prev ~= ':' and prev ~= '{' and prev ~= ',') then
                local hint = '?'
                if next == '=' and T:text(i + 2) == '{' then hint = 'lua-local:' .. T:text(i) end
                local kind, call, base, finish
                if next == '=' then kind, call, base = loader_call(T, i + 2) end
                local imported = kind ~= nil
                if kind then
                    local arg = T:text(call + 1) == '(' and call + 2 or call + 1
                    local path = literal(T, arg)
                    local close = T:text(call + 1) == '(' and T.m[call + 1] or arg
                    if close and ((close == arg) or (close == arg + 1)
                        or (close > arg and T:text(arg + 1) == ',')) and path then
                        local member = T:text(close + 1) == '.' and T.k[close + 2] == 'id' and close + 2
                        -- One selected member is a value alias. Calls, nested
                        -- selectors and operations produce a different value.
                        if value_end(T, (member or close) + 1) then
                            local shadowed = false
                            for _, b in ipairs(bindings[base] or {}) do
                                if b.token < call and b.a <= call and b.b >= call then shadowed = true end
                            end
                            if not shadowed then
                                r.lua_imports[#r.lua_imports + 1] = { path = path, kind = kind,
                                    member = member and T:text(member) or nil }
                                hint = (member and 'lua-value:' or 'lua:') .. #r.lua_imports
                                finish = close
                                if kind == 'loadfile' then hint = '?' end
                                if member and kind ~= 'loadfile' then
                                    r.refs[#r.refs + 1] = { tok = member, name = T:text(member), kind = 'ref',
                                        line = T:line(member), lua_binding = hint }
                                end
                            end
                        end
                    end
                elseif details and next == '=' then
                    local path = guarded_require(T, bindings, i + 2)
                    if path then hint, imported = 'lua-guard:' .. path, true end
                end
                -- Keep ordinary local function/table lookup; block unknown imported receivers.
                add(T:text(i), i, scopes[i], hint, imported, finish)
            end
        end
    end
    -- Query-only lexical bindings travel with the cached tokens, not the index.
    T.lua_bindings = bindings
    if details then
        for name, list in pairs(bindings) do
            for _, b in ipairs(list) do
                if b.hint:match('^lua%-local:') then
                    local members = M.local_members(r.nodes, scopes, name, b.token, b.a, b.b)
                    r.lua_locals[#r.lua_locals + 1] = members
                    b.hint = 'lua-local:' .. #r.lua_locals
                end
            end
        end
        -- Only a single direct return of a local table establishes a factory result.
        local returns = {}
        for i = 1, T.n do
            if T.k[i] == 'kw' and T:text(i) == 'return' then
                local scope = scopes[i]
                while scope ~= 0 and T:text(scope) ~= 'function' do scope = scopes[scope] end
                if scope ~= 0 then
                    returns[scope] = returns[scope] == nil and scope == scopes[i] and i or false
                end
            end
        end
        r.lua_factory_members = {}
        for n, node in ipairs(r.nodes) do
            local scope = T:text(node.ti) == 'local' and node.ti + 1 or node.ti
            local ret = returns[scope]
            if ret and T.k[ret + 1] == 'id'
                and (ret + 2 == node.tj or T:text(ret + 2) == ';' and ret + 3 == node.tj) then
                local name = T:text(ret + 1)
                local b = binding_at(bindings, name, ret)
                if b and b.a == scope and b.local_declaration and T:text(b.token + 2) == '{' then
                    local replaced = false
                    for _, write in ipairs(bindings[name]) do
                        if write.assignment and write.token > b.token and write.token < ret then replaced = true; break end
                    end
                    if not replaced then
                        local members = M.local_members(r.nodes, scopes, name, b.token, scope, ret - 1)
                        for i = b.token + 1, ret - 1 do
                            if T:text(i) == name and T:text(i + 1) == '.' and T:text(i + 3) == '='
                                and (scopes[i] ~= scope or T:text(i + 4) ~= 'function') then
                                members[T:text(i + 2)] = nil
                            end
                        end
                        if next(members) then r.lua_factory_members[n] = members end
                    end
                end
            end
        end
        -- Derive method receivers only in query parses. Closures capture this
        -- binding; a later local or parameter named self hides it normally.
        r.lua_self = {}
        local by_close, owners, receiver_tables = {}, {}, {}
        for n, node in ipairs(r.nodes) do by_close[node.tj] = n end
        for i = 1, T.n do
            if T:text(i) == 'function' and T.k[i] == 'kw' then
                local n = by_close[bm[i]]
                local node = n and r.nodes[n]
                local p = i + 1
                while p < (bm[i] or i) and T:text(p) ~= '(' do p = p + 1 end
                local implicit = T:text(p - 2) == ':'
                local explicit = not implicit and T:text(p + 1) == 'self'
                local owner = node and node.qualified:match('^(.*)[.:][%w_]+$')
                if node and node.parent and T:text(i + 2) == '(' then owner = nil end
                if implicit then
                    for j = p + 1, (T.m[p] or p) - 1 do
                        if T:text(j) == 'self' then implicit = false; break end
                    end
                end
                if owner and (implicit or explicit) then
                    local bound = binding_at(bindings, owner, i)
                    local scope = bound and bound.a or scopes[i]
                    local key = bound or owner .. '\0' .. scope
                    local info = owners[key]
                    if not info then
                        local first, finish = bound and bound.token or 0, bound and bound.b or bm[scope] or T.n
                        for _, later in ipairs(bindings[owner] or {}) do
                            if later.a == scope and later.token > first then finish = math.min(finish, later.token - 1) end
                        end
                        info = { members = M.local_members(r.nodes, scopes, owner, first, scope, finish), fields = {},
                            base_import = metatable_import(T, bindings, bound) }
                        owners[key] = info
                        if bound then receiver_tables[bound] = info end
                    end
                    r.lua_self[n] = info
                    local b
                    if implicit then
                        add('self', i, i, 'lua-self:' .. n)
                        b = bindings.self[#bindings.self]
                    else b = binding_at(bindings, 'self', p + 1) end
                    b.hint, b.imported, b.self_info = 'lua-self:' .. n, false, info
                    receiver_tables[b] = info
                end
            end
        end
        -- A shadowing self may itself be a literal table or an unknown
        -- parameter. Keep its assigned fields separate from method receivers.
        for _, b in ipairs(bindings.self or {}) do
            local index = tonumber(b.hint:match('^lua%-local:(%d+)$'))
            if not b.self_info and (index or b.hint == '?') and not b.imported then
                b.self_info = { members = index and r.lua_locals[index] or {}, fields = {} }
                receiver_tables[b] = b.self_info
            end
        end
        for i = 1, T.n - 3 do
            if i % 4096 == 0 then control.check() end
            if T.k[i] == 'id' then
                local info = receiver_tables[binding_at(bindings, T:text(i), i)]
                if info and T:text(i + 1) == '.' and T.k[i + 2] == 'id' and T:text(i + 3) == '=' then
                    info.fields[T:text(i + 2)] = true
                elseif info and T:text(i + 1) == '=' and T:text(i + 2) == '{' then
                    local j, close = i + 3, T.m[i + 2] or i + 2
                    while j < close do
                        if T.k[j] == 'id' and T:text(j + 1) == '=' then info.fields[T:text(j)] = true end
                        if T.m[j] and T.m[j] > j then j = T.m[j]
                        elseif bm[j] and bm[j] > j then j = bm[j] end
                        j = j + 1
                    end
                end
            end
        end
        for _, ref in ipairs(r.refs) do
            if not ref.lua_binding then
                local best = binding_at(bindings, ref.recv or ref.name, ref.tok)
                if best and (ref.recv or best.imported) then
                    local value = best.hint:match('^lua%-value:')
                    local hint = ref.recv and conditional_hint(bindings, ref.recv, best, ref.tok) or best.hint
                    ref.lua_binding = value and (not ref.recv and hint or '?') or (ref.recv and hint or '?')
                end
                if ref.recv == 'self' and not best then ref.lua_binding = '?' end
                if ref.recv and (T:text(ref.tok - 3) == '.' or T:text(ref.tok - 3) == ':') then ref.lua_binding = '?' end
            end
        end
    else
        r.lua_locals = nil
        local wanted = {}
        for _, ref in ipairs(r.refs) do
            local name = ref.recv or ref.name
            if bindings[name] then wanted[name] = true end
        end
        if next(wanted) then
            r.lua_binding_names = {}; for name in pairs(wanted) do r.lua_binding_names[#r.lua_binding_names + 1] = name end
            table.sort(r.lua_binding_names)
        end
    end

    local function alias(into, key, target, token)
        local bound
        if token then
            for _, b in ipairs(bindings[target] or {}) do
                if b.token <= token and b.a <= token and b.b >= token
                    and (not bound or b.a > bound.a or b.a == bound.a and b.token > bound.token) then bound = b end
            end
        end
        for index, n in ipairs(r.nodes) do
            local scope = scopes[n.ti]
            local visible = not token or n.ti < token and (bound
                and bound.token >= n.ti and bound.token <= n.tj and bound.a == scope
                or not bound and (scope == 0 or scope <= token and bm[scope] >= token))
            if visible and not n.parent and n.name == target and n.qualified == target and (n.kind == 'function' or n.kind == 'method') then
                into[key] = index
            end
        end
    end
    -- Only a local declaration or parameter hides a project-wide table name.
    -- `Logger = {}` is a global assignment, so its members stay global aliases.
    local function local_owner(name, token)
        local list = bindings[name]
        if not list then return false end
        for _, b in ipairs(list) do
            if b.token <= token and b.a <= token and b.b >= token
                and declared_local(T, params, b.token) then return true end
        end
        return false
    end
    -- A global alias is a statement of its own: the right-hand side is a bare
    -- identifier and nothing but a separator follows it on that line. The key
    -- is dotted (`g_exports.name`) or a literal (`g_exports['name']`).
    local globals, definitions = {}, {}
    for index, n in ipairs(r.nodes) do
        local owner, key = n.qualified:match('^([%a_][%w_]*)[.:]([%a_][%w_]*)$')
        if owner and not local_owner(owner, n.ti) and not n.parent and (n.kind == 'function' or n.kind == 'method') then
            definitions[n.ti] = { owner = owner, key = key, index = index }
        end
    end
    for i = 1, T.n - 4 do
        if i % 4096 == 0 then control.check() end
        local owner = T:text(i)
        if T.k[i] == 'id' and not local_owner(owner, i) and T:text(i - 1) ~= '.' and T:text(i - 1) ~= ':' then
            local key, eq
            if T:text(i + 1) == '.' and T.k[i + 2] == 'id' then key, eq = T:text(i + 2), i + 3
            elseif T:text(i + 1) == '[' and T.m[i + 1] == i + 3 and T.k[i + 2] == 'str' then key, eq = literal(T, i + 2), i + 4 end
            local target = key and T:text(eq) == '=' and T.k[eq + 1] == 'id' and T:text(eq + 1)
            if key and T:text(eq) == '=' then
                globals[owner] = globals[owner] or {}
                globals[owner][key] = nil
            end
            if target and value_end(T, eq + 2) and (T.l[eq + 2] ~= T.l[eq + 1] or T:text(eq + 2) == ';') then
                alias(globals[owner], key, target, eq + 1)
            end
        end
        -- Direct definitions participate in the same ordered overwrite rules
        -- as named aliases, without requiring another name-index entry.
        local definition = definitions[i]
        if definition then
            globals[definition.owner] = globals[definition.owner] or {}
            globals[definition.owner][definition.key] = definition.index
        end
    end
    -- Keep candidates independent of project configuration, including in caches.
    for owner, exports in pairs(globals) do
        for name, index in pairs(exports) do
            local node = r.nodes[index]
            node.lua_aliases = node.lua_aliases or {}
            node.lua_aliases[owner] = node.lua_aliases[owner] or {}
            node.lua_aliases[owner][#node.lua_aliases[owner] + 1] = name
        end
    end
    -- A single unconditional top-level return is the supported module contract.
    -- Files with no module-level return may use the `__exports` contract below;
    -- conditional or multiple returns invalidate both contracts. Function depth
    -- comes from token blocks, so returns inside anonymous callbacks (which are
    -- not nodes) do not pose as module-level returns.
    local fn_close, depth = {}, 0
    for i = 1, T.n do
        if T.k[i] == 'kw' and T:text(i) == 'function' and bm[i] then fn_close[bm[i]] = true end
    end
    local ret
    for i = 1, T.n do
        if T.k[i] == 'kw' and T:text(i) == 'function' then depth = depth + 1 end
        if T:text(i) == 'return' and T.k[i] == 'kw' and depth == 0 then
            if ret or scopes[i] ~= 0 then ret = false else ret = i end
        end
        if fn_close[i] then depth = depth - 1 end
        if ret == false then break end
    end
    if not ret then
        -- Return-less module (kslua-style): top-level `__exports` members are the
        -- contract, unless the file defines `__exports` itself.
        if ret == false or bindings[EXPORT_OWNER] and #bindings[EXPORT_OWNER] > 0 then return end
        local count = 0
        for _, n in ipairs(r.nodes) do
            if not n.parent and (n.kind == 'function' or n.kind == 'method')
                and (n.qualified == EXPORT_OWNER .. '.' .. n.name or n.qualified == EXPORT_OWNER .. ':' .. n.name) then
                count = count + 1
            end
        end
        if count == 0 then return end
        for index, n in ipairs(r.nodes) do
            if not n.parent and (n.kind == 'function' or n.kind == 'method')
                and (n.qualified == EXPORT_OWNER .. '.' .. n.name or n.qualified == EXPORT_OWNER .. ':' .. n.name) then
                r.lua_exports[n.name] = index
            end
        end
        for i = 1, T.n - 4 do
            if scopes[i] == 0 and T.k[i] == 'id' and T:text(i) == EXPORT_OWNER and T:text(i + 1) == '.' and T.k[i + 2] == 'id'
                and T:text(i + 3) == '=' and T:text(i + 4) ~= 'function' then
                r.lua_exports[T:text(i + 2)] = nil
                if T.k[i + 4] == 'id' and (T.l[i + 5] ~= T.l[i + 4] or T:text(i + 5) == ';') then alias(r.lua_exports, T:text(i + 2), T:text(i + 4)) end
            end
        end
        return
    end
    local owner, table_start, first = nil, nil, 1
    local function shadowed_owner(token)
        for _, b in ipairs(bindings[owner] or {}) do
            if b.a ~= 0 and b.token <= token and b.b >= token
                and (params[b.token] or T:text(b.token - 1) == 'local'
                    or T:text(b.token - 1) == 'function' and T:text(b.token - 2) == 'local') then return true end
        end
        return false
    end
    if T.k[ret + 1] == 'id' and (ret + 1 == T.n or T:text(ret + 2) == ';') then
        owner = T:text(ret + 1)
        -- A returned object need not originate in a literal table: cached or
        -- factory-provided objects can receive definite members afterwards.
        -- Any possible replacement outside a function invalidates older fields.
        for _, b in ipairs(bindings[owner] or {}) do
            if b.token < ret and not function_scopes[b.a] and not shadowed_owner(b.token) then
                first = b.token + 1
                table_start = b.a == 0 and T:text(b.token + 1) == '=' and T:text(b.token + 2) == '{'
                    and b.token + 2 or nil
            end
        end
    elseif T:text(ret + 1) == '{' and T.m[ret + 1] then
        table_start = ret + 1
        first = table_start
        owner = r.path:match('([^/\\]+)%.lua$') or r.path
    else return end
    local writes = {}
    local finish = table_start == ret + 1 and T.m[table_start] or ret
    if owner then
        if table_start and not T.m[table_start] then return end
        r.lua_owner = owner
        for index, n in ipairs(r.nodes) do
            if not n.parent and n.ti >= first and n.ti < finish and not function_scopes[scopes[n.ti]]
                and (n.qualified == owner .. '.' .. n.name or n.qualified == owner .. ':' .. n.name)
                and (n.kind == 'function' or n.kind == 'method') and not shadowed_owner(n.ti) then
                writes[n.name] = n.ti
                r.lua_exports[n.name] = scopes[n.ti] == 0 and index or nil
            end
        end
    end
    if table_start then
        local i, close = table_start + 1, T.m[table_start]
        while i < close do
            if T.k[i] == 'id' and T:text(i + 1) == '=' and T.k[i + 2] == 'id'
                and (T:text(i + 3) == ',' or T:text(i + 3) == ';' or i + 3 == close) then
                local key = T:text(i)
                if not writes[key] or writes[key] < i then
                    alias(r.lua_exports, key, T:text(i + 2)); writes[key] = i
                end
            end
            if T.m[i] and T.m[i] > i then i = T.m[i]
            elseif bm[i] and bm[i] > i then i = bm[i] end
            i = i + 1
        end
    end
    for i = first, ret - 1 do
        if not function_scopes[scopes[i]] and T:text(i) == owner and T:text(i + 1) == '.' and T.k[i + 2] == 'id'
            and T:text(i + 3) == '=' and not shadowed_owner(i) then
            local key = T:text(i + 2)
            if not writes[key] or writes[key] < i then
                r.lua_exports[key], writes[key] = nil, i
                if scopes[i] == 0 and T.k[i + 4] == 'id'
                    and (T.l[i + 5] ~= T.l[i + 4] or T:text(i + 5) == ';') then
                    alias(r.lua_exports, key, T:text(i + 4))
                end
            end
        end
    end
end

local function normalize(p)
    local parts = {}
    for s in p:gsub('\\', '/'):gmatch('[^/]+') do
        if s == '..' and #parts > 0 and parts[#parts] ~= '..' then parts[#parts] = nil
        elseif s ~= '.' then parts[#parts + 1] = s end
    end
    return table.concat(parts, '/')
end
function M.context(G)
    local ctx = { directory = '', modules = {}, global_export_tables = { 'g_exports' } }
    local f = G.root and io.open(G.root .. '/.codeoutline.json', 'rb')
    if f then
        local raw = f:read(65537); f:close()
        assert(#raw <= 65536, '.codeoutline.json exceeds 64 KiB')
        local ok, config = pcall(xutils.json_unpack, raw)
        assert(ok and type(config) == 'table', 'invalid .codeoutline.json')
        local owners = config.luaGlobalExportTables
        if owners ~= nil then
            assert(type(owners) == 'table', 'luaGlobalExportTables must be an array of Lua identifiers')
            local seen, names = { g_exports = true }, { 'g_exports' }
            for key, name in pairs(owners) do
                assert(type(key) == 'number' and key >= 1 and key <= #owners and key % 1 == 0
                    and type(name) == 'string' and name:match('^[%a_][%w_]*$'),
                    'luaGlobalExportTables must be an array of Lua identifiers')
                if not seen[name] then names[#names + 1], seen[name] = name, true end
            end
            table.sort(names)
            ctx.global_export_tables = names
        end
        local value = config.luaRuntimeDirectory
        if value ~= nil then
            assert(type(value) == 'string' and not value:match('^[/\\]') and not value:find(':', 1, true), 'luaRuntimeDirectory must be project-relative')
            ctx.directory = normalize(value)
            assert(not ctx.directory:match('^%.%.'), 'luaRuntimeDirectory must stay inside project')
        end
        local runtime = config.luaRuntime
        assert(runtime == nil or runtime == 'luajit' or runtime == 'embedded',
            'luaRuntime must be luajit or embedded')
        ctx.runtime = runtime
    end
    return ctx
end
-- Project-selected aliases share the normal name index and overlay path.
function M.aliases(node, owners)
    if not node.lua_aliases then return EMPTY end
    local names, seen = {}, {}
    for _, owner in ipairs(owners) do
        for _, name in ipairs((node.lua_aliases or {})[owner] or {}) do
            -- The ordinary name already has one entry. Retain same-name
            -- publication metadata without duplicating resident/draft IDs.
            if name ~= node.name and not seen[name] then names[#names + 1], seen[name] = name, true end
        end
    end
    return names
end
function M.exported(node, name, owners)
    if not node.lua_aliases then return false end
    for _, owner in ipairs(owners) do
        for _, alias in ipairs(node.lua_aliases[owner] or EMPTY) do if alias == name then return true end end
    end
    return false
end
-- A member alias is only nameable through its owner (`Logger.es`), so it never
-- publishes the bare key. Direct definitions already carry the dotted name.
function M.member_aliases(node)
    if not node.lua_aliases then return EMPTY end
    local names, seen = {}, {}
    for owner, keys in pairs(node.lua_aliases) do
        for _, name in ipairs(keys) do
            local qualified = owner .. '.' .. name
            if name ~= node.name and not seen[qualified] then
                names[#names + 1], seen[qualified] = qualified, true
            end
        end
    end
    table.sort(names)
    return names
end
function M.member_alias(node, qualified)
    if not node.lua_aliases or not qualified then return false end
    local owner, name = qualified:match('^([%a_][%w_]*)%.([%a_][%w_]*)$')
    if not owner then return false end
    for _, alias in ipairs(node.lua_aliases[owner] or EMPTY) do if alias == name then return true end end
    return false
end
function M.modules(G, imp, ctx)
    ctx = ctx or M.context(G)
    local key = imp.kind .. '\0' .. imp.path
    if ctx.modules[key] then return ctx.modules[key] end
    local result = {}
    if imp.kind == 'require' then
        for _, f in ipairs(M.native_modules(G, imp.path, ctx)) do result[#result + 1] = f end
        local sub = imp.path:gsub('%.', '/')
        for _, want in ipairs({ sub .. '.lua', sub .. '/init.lua' }) do
            local candidates = {}
            for _, f in ipairs(G.by_base[want:match('([^/]+)$')] or {}) do candidates[#candidates + 1] = f end
            for _, f in ipairs(G.new_files or {}) do candidates[#candidates + 1] = f end
            for _, f in ipairs(candidates) do
                local rec = G.files[f]
                if rec.language == 'lua' and (rec.path == want or rec.path:sub(-#want - 1) == '/' .. want) then result[#result + 1] = f end
            end
        end
    elseif not imp.path:match('^[/\\]') and not imp.path:find(':', 1, true) then
        local path = normalize(ctx.directory .. '/' .. imp.path)
        local f = G.file_index[path]
        if f and G.files[f].language == 'lua' then result[1] = f end
        if not result[1] then
            -- No file at that exact path: bind any indexed Lua file whose path
            -- ends with the quoted one, however deep the workspace root sits
            -- above the Lua tree (`dofile('scripts/x.lua')` opened from a parent).
            local want = normalize(imp.path)
            local base = want:match('([^/]+)$')
            if base then
                local candidates, seen = {}, {}
                for _, g in ipairs(G.by_base[base] or {}) do candidates[#candidates + 1] = g end
                for _, g in ipairs(G.new_files or {}) do candidates[#candidates + 1] = g end
                for _, g in ipairs(candidates) do
                    local rec = G.files[g]
                    if rec and rec.language == 'lua' and not seen[g]
                        and (rec.path == want or rec.path:sub(-#want - 1) == '/' .. want) then
                        seen[g] = true
                        result[#result + 1] = g
                    end
                end
            end
        end
    end
    ctx.modules[key] = result
    return result
end
function M.native_modules(G, name, ctx)
    return require('codeoutline.analysis.foreign').modules(G, 'lua', name, ctx)
end

function M.local_declaration(T, name, offset)
    local best
    for _, binding in ipairs((T.lua_bindings or EMPTY)[name] or EMPTY) do
        if binding.local_declaration and T.s[binding.token] - 1 <= offset
            and (binding.a == 0 or T.s[binding.a] - 1 <= offset and offset < T.e[binding.b])
            and (not best or binding.a > best.a or binding.a == best.a and binding.token > best.token) then
            best = binding
        end
    end
    return best
end

function M.has_local_receiver(T, name, offset)
    return M.local_declaration(T, name, offset) ~= nil
end

function M.has_global_table_initializer(T, name, offset)
    for _, binding in ipairs((T.lua_bindings or EMPTY)[name] or EMPTY) do
        local first = T.s[binding.token] - 1
        if first < offset and binding.assignment and T:text(binding.token + 2) == '{'
            and not M.has_local_receiver(T, name, first) then return true end
    end
    return false
end

-- Shared query-time receiver resolution for completion and navigation. Reuse
-- the parser's lexical bindings and loader contracts; never execute Lua.
local function module_target(G, imp, ctx)
    return { modules = M.modules(G, imp, ctx), module_name = imp.path }
end

local function imported_target(G, rec, hint, ctx)
    local guarded = hint:match('^lua%-guard:(.+)$')
    if guarded then return module_target(G, { kind = 'require', path = guarded }, ctx) end
    local index = tonumber(hint:match('^lua:(%d+)$'))
    if index then
        local imp = (rec.lua_imports or EMPTY)[index]
        return imp and module_target(G, imp, ctx)
    end
    local branches = hint:match('^lua%-conditional:([%d,]+)$')
    if not branches then return nil end
    local alternatives, seen = {}, {}
    for i in branches:gmatch('%d+') do
        local imp = rec.lua_imports[tonumber(i)]
        local key = imp.kind .. '\0' .. imp.path
        if not seen[key] then
            seen[key] = true
            alternatives[#alternatives + 1] = module_target(G, imp, ctx)
        end
    end
    return { alternatives = alternatives }
end

function M.member(G, target, name)
    if target and target.lua_factory_members then
        local f, n = target.file, target.lua_factory_members[name]
        return n and { { node = G.files[f].nodes[n], file = f, index = n } } or {}
    end
    if target and target.alternatives then
        local result, seen = {}, {}
        for _, alternative in ipairs(target.alternatives) do
            for _, entry in ipairs(M.member(G, alternative, name)) do
                if not seen[entry.node] then seen[entry.node] = true; result[#result + 1] = entry end
            end
        end
        return result
    end
    local result = {}
    for _, f in ipairs(target and target.modules or {}) do
        local rec = G.files[f]
        local exports = require('codeoutline.analysis.foreign').exports(rec, 'lua', target.module_name) or rec.lua_exports
        local n = exports and exports[name]
        if n then result[#result + 1] = { node = rec.nodes[n], file = f, index = n } end
    end
    return result
end

function M.return_target(G, node, ctx, file, index)
    if file and G.files[file].language == 'lua' and ctx and ctx.ordinary then
        local data = ctx.ordinary.data(file)
        local members = data.lua_factory_members and data.lua_factory_members[index]
        if members then return { file = file, lua_factory_members = members } end
    end
    local name = require('codeoutline.analysis.foreign').returns(node, 'lua')
    local files = name and M.native_modules(G, name, ctx)
    if files and #files > 0 then return { modules = files, module_name = name } end
end

function M.receiver(G, rec, T, name, offset, ctx, depth)
    depth = depth or 0
    if depth >= 6 then return nil, true end
    local best
    for _, b in ipairs((T.lua_bindings or {})[name] or {}) do
        if T.s[b.token] - 1 < offset and (b.a == 0 or T.s[b.a] - 1 <= offset)
            and (b.a == 0 or not T.e[b.b] or offset < T.e[b.b])
            and (not best or b.a > best.a or b.a == best.a and b.token > best.token) then best = b end
    end
    if not best then
        if name == 'self' then return nil, true end
        local files = M.native_modules(G, name, ctx)
        return #files > 0 and { modules = files, module_name = name } or nil, (T.lua_bindings or {})[name] ~= nil
    end
    if best.self_info then
        local imp = rec.lua_imports[best.self_info.base_import]
        local target = imp and module_target(G, imp, ctx) or {}
        target.lua_self = best.self_info
        return target, true
    end
    local hint = conditional_hint(T.lua_bindings, name, best, nil, T, offset) or best.hint
    local imported = imported_target(G, rec, hint, ctx)
    if imported then return imported, true end
    local i = best.token + 2
    if T:text(best.token + 1) ~= '=' or T.k[i] ~= 'id' then return nil, true end
    local target
    local path = T:text(i) == 'require' and T:text(i + 1) == '(' and T.m[i + 1] == i + 3 and literal(T, i + 2)
    if path and not binding_at(T.lua_bindings, 'require', best.token - 1) then
        target, i = module_target(G, { kind = 'require', path = path }, ctx), i + 4
    elseif not best.imported then
        target = M.receiver(G, rec, T, T:text(i), T.s[best.token] - 1, ctx, depth + 1)
        i = i + 1
    end
    while target and (T:text(i) == '.' or T:text(i) == ':') and T.k[i + 1] == 'id' do
        local close = T:text(i + 2) == '(' and T.m[i + 2]
        if not close then return nil, true end
        local next_target
        for _, entry in ipairs(M.member(G, target, T:text(i + 1))) do
            local value = M.return_target(G, entry.node, ctx, entry.file, entry.index)
            if not value or next_target and (not value.module_name or next_target.module_name ~= value.module_name) then
                return nil, true
            end
            next_target = value
        end
        target, i = next_target, close + 1
    end
    -- Reject expressions whose value is not the simple receiver/call chain.
    local tail = T:text(i)
    if T.k[i] == 'op' and tail ~= ';' and tail ~= ')' and tail ~= ','
        or tail == 'and' or tail == 'or' then return nil, true end
    return target, true
end

function M.resolve(G, f, name, hint, ctx, recv)
    if G.files[f].language ~= 'lua' then return nil end
    if not hint or hint == '' then
        local result = {}
        for _, target in ipairs(M.native_modules(G, recv, ctx)) do
            local n = require('codeoutline.analysis.foreign').exports(G.files[target], 'lua', recv)[name]
            if n then result[#result + 1] = G.id_of[target][n] end
        end
        return #result > 0 and result or nil
    end
    if hint == '?' then return {} end
    local self_index = tonumber(hint:match('^lua%-self:(%d+)$'))
    if self_index then
        local rec = G.files[f]
        local selves = rec.lua_self or ctx and ctx.ordinary and ctx.ordinary.data(f).lua_self or {}
        local info = selves[self_index]
        if not info then return {} end
        local n = info.members[name]
        if n then return { G.id_of[f][n] } end
        local imp = (rec.lua_imports or EMPTY)[info.base_import]
        local result = {}
        if imp and not info.fields[name] then
            for _, entry in ipairs(M.member(G, module_target(G, imp, ctx), name)) do
                result[#result + 1] = G.id_of[entry.file][entry.index]
            end
        end
        return result
    end
    local local_index = tonumber(hint:match('^lua%-local:(%d+)$'))
    if local_index then
        local rec = G.files[f]
        local locals = rec.lua_locals or ctx and ctx.ordinary and ctx.ordinary.data(f).lua_locals or {}
        local n = (locals[local_index] or {})[name]
        return n and { G.id_of[f][n] } or {}
    end
    local value = tonumber(hint:match('^lua%-value:(%d+)$'))
    local rec = G.files[f]
    if value then
        local imp = (rec.lua_imports or EMPTY)[value]
        if not imp then return nil end
        name, hint = imp.member, 'lua:' .. value
    end
    local target = imported_target(G, rec, hint, ctx)
    if not target then return nil end
    local result = {}
    for _, entry in ipairs(M.member(G, target, name)) do
        result[#result + 1] = G.id_of[entry.file][entry.index]
    end
    return result
end
return M
