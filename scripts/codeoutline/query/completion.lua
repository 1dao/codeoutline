-- completion.lua — LSP completion inside the INDEX worker.
--
-- Without a member operator the items are the current file's locals,
-- parameters, definitions and imports, C/C++ included declarations, plus members of the
-- enclosing class. After `.`, `->`, `::`, `?.` or Lua `:` the receiver chain
-- is typed from `self`/`this`, declared types of locals, parameters, fields
-- and return types (read from signatures), initializers (`new T`, `T(`,
-- `T{`, `T::new(`), imports and static names, then its members are listed:
-- children, out-of-line definitions, assigned attributes and base classes.
-- Short bare prefixes stay local. Longer prefixes are filtered before details
-- are generated; the editor retains responsibility for ranking. Type
-- files are reparsed on demand within a time budget; running out of it, or
-- of items, marks the list incomplete.
local graph = require('codeoutline.analysis.graph')
local navigation = require('codeoutline.query.navigation')
local control = require('codeoutline.shared.control')
local M = { MAX_ITEMS = 500, AUTO_MAX_ITEMS = 100, MIN_GLOBAL_PREFIX = 2,
    BUDGET_SECONDS = 0.3, MAX_DEPTH = 6 }

local ITEM = { ['function'] = 3, method = 2, constructor = 4, destructor = 4, field = 5, variable = 6,
    property = 10, class = 7, struct = 22, union = 22, record = 22, interface = 8, enum = 13, enum_member = 20,
    constant = 21, namespace = 9, impl = 9, macro = 3, prototype = 3, typedef = 7, annotation_type = 8 }
local TYPES = { class = true, struct = true, union = true, interface = true, enum = true, record = true,
    typedef = true, namespace = true, impl = true, annotation_type = true }
local LUA_TYPES = setmetatable({ variable = true }, { __index = TYPES })
local CALLABLE = { ['function'] = true, method = true, constructor = true, prototype = true, macro = true, destructor = true }
local MEMBER = { ['.'] = true, ['->'] = true, ['::'] = true, ['?.'] = true }
local LUA_MEMBER = { ['.'] = true, [':'] = true }
local SELF = { self = true, this = true, cls = true }
-- Methods conventionally returning their receiver's type when no type is declared.
local FACTORY = { new = true, create = true, make = true, of = true, instance = true, getInstance = true,
    get_instance = true, New = true, Create = true, Instance = true }
local MODIFIERS = {}
for word in ([[static const constexpr volatile virtual inline extern explicit friend public private protected
    internal final abstract override sealed readonly async unsafe new partial synchronized native transient
    struct class enum union typename mut dyn impl ref out in params let var auto def function func pub]]):gmatch('%S+') do
    MODIFIERS[word] = true
end
local WRAPPERS = {}
for word in ([[Option Box Rc Arc RefCell Cell Mutex RwLock Weak unique_ptr shared_ptr weak_ptr Ptr Ref
    Optional Nullable Promise Future Lazy]]):gmatch('%S+') do WRAPPERS[word] = true end
local TYPE_AFTER = { go = true, rust = true, typescript = true, arkts = true, javascript = true, python = true, kotlin = true }
local DYNAMIC = { lua = true, python = true, javascript = true, typescript = true, arkts = true }

local function text_of(T, i) return T.s[i] and T:text(i) or '' end
local function is(T, i, s) return T.k[i] == 'op' and text_of(T, i) == s end
local function kw(T, i, s) return T.k[i] == 'kw' and text_of(T, i) == s end
-- Token texts of [a, b] joined by spaces (enough for declared types).
local function span(T, a, b)
    if a > b then return nil end
    local parts = {}
    for i = a, b do parts[#parts + 1] = text_of(T, i) end
    return table.concat(parts, ' ')
end

-- Type name for a declared type text: modifiers, pointers, references,
-- arrays, namespaces and well-known wrappers removed.
local function normalize(text, language)
    if type(text) ~= 'string' then return nil end
    if language == 'cpp' then
        local named = require('codeoutline.analysis.cpp.cpp_types').normalize(text)
        if named then return named end
    end
    text = text:gsub('^%s+', ''):gsub('%s+$', '')
    for _ = 1, 8 do
        local first, rest = text:match('^([%a_]+)%s+(.+)$')
        if first and MODIFIERS[first] then text = rest else break end
    end
    if language == 'csharp' then
        local named = require('codeoutline.analysis.csharp.csharp_bindings').name(text)
        if named then return named end
    end
    text = text:gsub('^[%*&%[%]]+', ''):gsub('[%*&%?!%s]+$', ''):gsub('%[%]$', '')
    text = text:gsub('^%[%d*%]', ''):gsub('^map%b[]', '')
    local outer, inner = text:match('^([%w_:%.]+)%s*<(.*)>$')
    if outer then
        local last = outer:match('([%w_]+)$')
        if WRAPPERS[last] then
            local depth, arg = 0, ''
            for c in inner:gmatch('.') do
                if c == '<' then depth = depth + 1 elseif c == '>' then depth = depth - 1 end
                if c == ',' and depth == 0 then break end
                arg = arg .. c
            end
            return normalize(arg)
        end
        return last
    end
    return text:match('([%a_][%w_]*)$')
end

local function strip_name(prefix, name)
    -- `Box::name` in an out-of-line definition, or a trailing `*`/`&`.
    prefix = prefix:gsub('[%w_]+%s*::%s*$', '')
    return prefix
end

-- Declared type of a node from its signature (or the full-parse `type`).
local function declared(node, language)
    if node.type then return normalize(node.type, language) end
    local sig, name = node.sig, node.name
    if not sig then return nil end
    if node.kind == 'constructor' then return nil end
    local callable = CALLABLE[node.kind]
    if callable then
        if language == 'rust' or language == 'python' then
            local after = sig:match('%->%s*([^:{]+)')
            return after and normalize(after)
        elseif language == 'go' then
            local at = sig:find(name .. '%s*%(')
            if not at then return nil end
            local rest = sig:sub(at + #name)
            local params = rest:match('^%s*%b()')
            if not params then return nil end
            rest = rest:sub(#params + 1):gsub('^%s+', '')
            if rest:sub(1, 1) == '(' then rest = rest:match('^%((.-)[,%)]') or '' end
            return normalize(rest)
        elseif language == 'typescript' or language == 'arkts' or language == 'javascript' or language == 'kotlin' then
            local after = sig:match('%)%s*:%s*([^{=]+)$')
            return after and normalize(after)
        elseif language == 'lua' then
            return nil
        end
        local at = sig:find('[%w_]*' .. name .. '%s*%(')
        if not at then return nil end
        return normalize(strip_name(sig:sub(1, at - 1), name), language)
    end
    if language == 'go' then
        return normalize(sig:match('^%s*' .. name .. '%s+(.+)$'))
    elseif TYPE_AFTER[language] then
        local after = sig:match(name .. '%s*%??%s*:%s*([^=]+)')
        return after and normalize(after)
    elseif language == 'lua' then
        return nil
    end
    local at
    for position in sig:gmatch('()' .. name .. '%f[^%w_]') do at = position end
    if not at or at == 1 then return nil end
    return normalize(sig:sub(1, at - 1), language)
end

-- Full record and tokens of file f: the overlay document, else a cached
-- reparse of the indexed file (nil when too large or unreadable).
local full = navigation.full

-- Parameters inside parentheses [a, b] of a function header.
local function parameters(T, a, b, language, out)
    local segments, start, depth = {}, a, 0
    for i = a, b + 1 do
        local closing = i == b + 1
        if not closing then
            local s = text_of(T, i)
            if T.k[i] == 'op' and (s == '(' or s == '[' or s == '{' or s == '<') then depth = depth + 1
            elseif T.k[i] == 'op' and (s == ')' or s == ']' or s == '}' or s == '>') then depth = depth - 1 end
        end
        if closing or (depth == 0 and is(T, i, ',')) then
            if start <= i - 1 then segments[#segments + 1] = { start, i - 1 } end
            start = i + 1
        end
    end
    local pending = {}
    for _, seg in ipairs(segments) do
        local x, y = seg[1], seg[2]
        local eq = x
        while eq <= y and not is(T, eq, '=') do eq = eq + 1 end
        y = eq - 1
        if language == 'go' then
            local names, k = {}, x
            if T.k[k] == 'id' then names[1] = text_of(T, k); k = k + 1 end
            local type = span(T, k, y)
            if type then
                for _, name in ipairs(pending) do out[#out + 1] = { name = name, type = normalize(type) } end
                pending = {}
                for _, name in ipairs(names) do out[#out + 1] = { name = name, type = normalize(type) } end
            else
                for _, name in ipairs(names) do pending[#pending + 1] = name end
            end
        elseif TYPE_AFTER[language] or language == 'lua' then
            local k = x
            while k <= y and T.k[k] ~= 'id' and not kw(T, k, 'self') and not kw(T, k, 'this') do k = k + 1 end
            if k <= y then
                local colon = k + 1
                while colon <= y and not is(T, colon, ':') do colon = colon + 1 end
                out[#out + 1] = { name = text_of(T, k), type = colon < y and normalize(span(T, colon + 1, y)) or nil }
            end
        else
            local name
            for k = y, x, -1 do if T.k[k] == 'id' then name = k; break end end
            if name and name > x then out[#out + 1] = { name = text_of(T, name), type = normalize(span(T, x, name - 1), language), at = name } end
        end
    end
    for _, name in ipairs(pending) do out[#out + 1] = { name = name } end
end

-- Initializer starting at token j: a type name, a module path, or a call chain.
local function initializer(T, j, stop, language)
    if not j or j > stop then return {} end
    if kw(T, j, 'new') or (T.k[j] == 'id' and text_of(T, j) == 'new') then
        local k, last = j + 1, nil
        while k <= stop and (T.k[k] == 'id' or is(T, k, '::') or is(T, k, '.')) do
            if T.k[k] == 'id' then last = text_of(T, k) end
            k = k + 1
        end
        return { type = last }
    end
    if is(T, j, '&') then j = j + 1 end
    if T.k[j] == 'id' and text_of(T, j) == 'require' then
        local k = is(T, j + 1, '(') and j + 2 or j + 1
        if T.k[k] == 'str' then return { module = text_of(T, k):gsub('^[%a]*["\'%[=]+', ''):gsub('["\'%]=]+$', '') } end
    end
    if language == 'lua' and T.k[j] == 'id' then
        -- Lua `*import` loaders: `ks.import('path.lua')`, `skynet_import 'path.lua'`.
        local k = j
        while is(T, k + 1, '.') and T.k[k + 2] == 'id' do k = k + 2 end
        local name = text_of(T, k)
        if name:sub(-6) == 'import' then
            local a = is(T, k + 1, '(') and k + 2 or k + 1
            if T.k[a] == 'str' and (not is(T, k + 1, '(') or is(T, a + 1, ')')) then
                local path = text_of(T, a):gsub('^[%a]*["\'%[=]+', ''):gsub('["\'%]=]+$', '')
                local parts = {}
                for x = j, k, 2 do parts[#parts + 1] = text_of(T, x) end
                return { module = path, module_kind = table.concat(parts, '.') }
            end
        end
    end
    local chain, k = {}, j
    while k <= stop and (T.k[k] == 'id' or (T.k[k] == 'kw' and SELF[text_of(T, k)])) do
        local item = { name = text_of(T, k) }
        chain[#chain + 1] = item
        k = k + 1
        if is(T, k, '<') and T.m[k] then k = T.m[k] + 1 end
        if is(T, k, '(') and T.m[k] then item.call = true; k = T.m[k] + 1
        elseif is(T, k, '{') and #chain == 1 then return { type = item.name } end
        if k <= stop and T.k[k] == 'op' and (MEMBER[text_of(T, k)] or text_of(T, k) == ':') then k = k + 1 else break end
    end
    if #chain == 1 and chain[1].call and chain[1].name:match('^%u') then return { type = chain[1].name } end
    if #chain > 0 then return { chain = chain } end
    return {}
end

-- Local declarations in tokens [a, b], skipping excluded ranges.
local function declarations(T, a, b, language, skip, out)
    local function skipped(i)
        for _, r in ipairs(skip) do if i >= r[1] and i <= r[2] then return r[2] end end
    end
    local function statement_end(j)
        local depth = 0
        for k = j, b do
            local s = text_of(T, k)
            if T.k[k] == 'op' and (s == '(' or s == '[' or s == '{') then depth = depth + 1
            elseif T.k[k] == 'op' and (s == ')' or s == ']' or s == '}') then
                if depth == 0 then return k - 1 end
                depth = depth - 1
            elseif depth == 0 and (s == ';' or T.k[k] == 'nl') then return k - 1 end
        end
        return b
    end
    local function add(name_tok, type, init)
        local entry = { name = text_of(T, name_tok), type = normalize(type, language), at = name_tok }
        if init then
            local stop = statement_end(init)
            local value = initializer(T, init, stop, language)
            entry.type = entry.type or normalize(value.type)
            entry.module, entry.chain = value.module, value.chain
            entry.module_kind = value.module_kind
        end
        out[#out + 1] = entry
    end
    local i = a
    while i <= b do
        local jump = skipped(i)
        if jump then i = jump + 1
        else
            local s = text_of(T, i)
            if language == 'lua' then
                if kw(T, i, 'local') then
                    if kw(T, i + 1, 'function') and T.k[i + 2] == 'id' then add(i + 2)
                    else
                        local names, k = {}, i + 1
                        while T.k[k] == 'id' do
                            names[#names + 1] = k
                            if is(T, k + 1, ',') then k = k + 2 else k = k + 1; break end
                        end
                        local init = is(T, k, '=') and k + 1 or nil
                        for n, tok in ipairs(names) do add(tok, nil, n == 1 and init or nil) end
                    end
                elseif kw(T, i, 'for') then
                    local k = i + 1
                    while T.k[k] == 'id' do add(k); if is(T, k + 1, ',') then k = k + 2 else break end end
                end
            elseif language == 'python' then
                local starts = i == a or T.k[i - 1] == 'nl' or T.k[i - 1] == 'indent' or T.k[i - 1] == 'dedent'
                if starts and T.k[i] == 'id' then
                    local k, names = i, {}
                    while T.k[k] == 'id' do
                        names[#names + 1] = k
                        if is(T, k + 1, ',') then k = k + 2 else k = k + 1; break end
                    end
                    local type
                    if is(T, k, ':') then
                        local e = k + 1
                        while e <= b and not is(T, e, '=') and T.k[e] ~= 'nl' do e = e + 1 end
                        type = span(T, k + 1, e - 1); k = e
                    end
                    if is(T, k, '=') then
                        for n, tok in ipairs(names) do add(tok, type, n == 1 and k + 1 or nil) end
                    end
                elseif kw(T, i, 'for') then
                    local k = i + 1
                    while T.k[k] == 'id' do add(k); if is(T, k + 1, ',') then k = k + 2 else break end end
                elseif kw(T, i, 'as') and T.k[i + 1] == 'id' then add(i + 1) end
            elseif language == 'javascript' or language == 'typescript' or language == 'arkts' or language == 'kotlin' then
                if (kw(T, i, 'let') or kw(T, i, 'const') or kw(T, i, 'var') or kw(T, i, 'val')) and T.k[i + 1] == 'id' then
                    local k, type = i + 2, nil
                    if is(T, k, ':') then
                        local e = k + 1
                        while e <= b and not is(T, e, '=') and not is(T, e, ';') and not is(T, e, ',')
                            and not (language == 'kotlin' and e > k + 1 and T:line(e) > T:eline(e - 1)) do e = e + 1 end
                        type = span(T, k + 1, e - 1); k = e
                    end
                    add(i + 1, type, is(T, k, '=') and k + 1 or nil)
                end
            elseif language == 'go' then
                if T.k[i] == 'id' and (i == a or not (T.k[i - 1] == 'op' and MEMBER[text_of(T, i - 1)])) then
                    local k, names = i, {}
                    while T.k[k] == 'id' do
                        names[#names + 1] = k
                        if is(T, k + 1, ',') then k = k + 2 else k = k + 1; break end
                    end
                    if is(T, k, ':=') then
                        for n, tok in ipairs(names) do add(tok, nil, n == 1 and k + 1 or nil) end
                        i = k
                    end
                elseif kw(T, i, 'var') and T.k[i + 1] == 'id' then
                    local e = i + 2
                    while e <= b and not is(T, e, '=') and T.k[e] ~= 'nl' and not is(T, e, ';') do e = e + 1 end
                    add(i + 1, span(T, i + 2, e - 1), is(T, e, '=') and e + 1 or nil)
                end
            elseif language == 'rust' then
                if kw(T, i, 'let') then
                    local k = kw(T, i + 1, 'mut') and i + 2 or i + 1
                    if T.k[k] == 'id' then
                        local type, e = nil, k + 1
                        if is(T, e, ':') then
                            local t = e + 1
                            while t <= b and not is(T, t, '=') and not is(T, t, ';') do t = t + 1 end
                            type = span(T, e + 1, t - 1); e = t
                        end
                        add(k, type, is(T, e, '=') and e + 1 or nil)
                    end
                elseif kw(T, i, 'for') and T.k[i + 1] == 'id' then add(i + 1) end
            else
                -- C family, Java, C#: `Type name =|;|,|:` after a statement boundary.
                local nx = text_of(T, i + 1)
                if T.k[i] == 'id' and T.k[i + 1] == 'op' and (nx == '=' or nx == ';' or nx == ',' or nx == ':' or nx == '[') then
                    local k = i - 1
                    while k >= a and (T.k[k] == 'id' or (T.k[k] == 'kw' and not ({ ['return'] = 1, ['case'] = 1,
                        ['goto'] = 1, ['else'] = 1, ['throw'] = 1, ['delete'] = 1, ['typedef'] = 1 })[text_of(T, k)])
                        or is(T, k, '*') or is(T, k, '&') or is(T, k, '::') or is(T, k, '<') or is(T, k, '>')
                        or is(T, k, '[') or is(T, k, ']')) do
                        k = k - 1
                    end
                    local boundary = k < a or is(T, k, ';') or is(T, k, '{') or is(T, k, '}') or is(T, k, '(')
                        or T.k[k] == 'dir'
                    local type = boundary and span(T, k + 1, i - 1)
                    if type and type:find('[%w_]') then
                        local init = nx == '=' and i + 2 or nil
                        if type == 'auto' or type == 'var' or type == 'const auto' then type = nil end
                        add(i, type, init)
                    end
                end
            end
            i = i + 1
        end
    end
end

-- Only inspect declarations on the path to the call. Completion may also
-- suggest names from a finished block, which are unsafe F12 destinations.
function M.local_call(rec, T, site, call)
    local fn = rec.nodes[site.from]
    local start = fn and fn.start_byte or 0
    -- JS closures also capture bindings in enclosing blocks and modules.
    if rec.language == 'javascript' or rec.language == 'typescript' or rec.language == 'arkts' then start = 0 end
    local i = call - 1
    while i > 0 and T.s[i] - 1 >= start do
        if i % 256 == 0 then control.check() end
        if T.m[i] and T.m[i] < i then
            i = T.m[i]
        elseif T.k[i] == 'id' and T:text(i) == site.name
            and (is(T, i + 1, '=') or is(T, i + 1, ':=') or is(T, i + 1, ':')) then
            local first, lower = i, math.max(1, i - 32)
            while first > lower and T.s[first - 1] - 1 >= start
                and T:line(first - 1) == T:line(i) and not is(T, first - 1, ';')
                and not is(T, first - 1, '{') and T.k[first - 1] ~= 'indent'
                and T.k[first - 1] ~= 'dedent' do first = first - 1 end
            local entries = {}
            declarations(T, first, i, rec.language, {}, entries)
            for _, entry in ipairs(entries) do
                if entry.at == i then return i end
            end
        end
        i = i - 1
    end
end

-- Imports usable as module receivers, from the current document's tokens.
local function module_aliases(T, language)
    local out = {}
    for i = 1, T.n do
        if language == 'lua' and kw(T, i, 'local') and T.k[i + 1] == 'id' and is(T, i + 2, '=') then
            local value = initializer(T, i + 3, math.min(T.n, i + 8), 'lua')
            if value.module then
                out[text_of(T, i + 1)] = { kind = value.module_kind or 'require', path = value.module }
            end
        elseif language == 'python' and kw(T, i, 'import') then
            local from, k = nil, i - 1
            while k >= 1 and T.k[k] ~= 'nl' and not kw(T, k, 'from') do k = k - 1 end
            if kw(T, k, 'from') then from = (span(T, k + 1, i - 1) or ''):gsub('%s+', '') end
            local j = i + 1
            while j <= T.n and T.k[j] ~= 'nl' do
                if T.k[j] == 'id' then
                    local first = j
                    while is(T, j + 1, '.') and T.k[j + 2] == 'id' do j = j + 2 end
                    local path = span(T, first, j):gsub('%s+', '')
                    local alias = path
                    if kw(T, j + 1, 'as') and T.k[j + 2] == 'id' then alias = text_of(T, j + 2); j = j + 2 end
                    if from then out[alias] = { kind = 'import', path = from, names = { path }, member = path }
                    elseif alias ~= path or not path:find('.', 1, true) then out[alias] = { kind = 'import', path = path } end
                end
                j = j + 1
            end
        elseif (language == 'javascript' or language == 'typescript' or language == 'arkts') then
            if kw(T, i, 'import') and is(T, i + 1, '*') and T.k[i + 3] == 'id' and T.k[i + 5] == 'str' then
                out[text_of(T, i + 3)] = { kind = 'import', path = text_of(T, i + 5):sub(2, -2) }
            elseif kw(T, i, 'import') and T.k[i + 1] == 'id' and T.k[i + 3] == 'str' then
                out[text_of(T, i + 1)] = { kind = 'import', path = text_of(T, i + 3):sub(2, -2) }
            elseif (kw(T, i, 'const') or kw(T, i, 'let') or kw(T, i, 'var')) and T.k[i + 1] == 'id' and is(T, i + 2, '=') then
                local value = initializer(T, i + 3, math.min(T.n, i + 6))
                if value.module then out[text_of(T, i + 1)] = { kind = 'require', path = value.module } end
            end
        elseif language == 'go' and kw(T, i, 'import') then
            local first, last = i + 1, i + 2
            if is(T, i + 1, '(') and T.m[i + 1] then first, last = i + 2, T.m[i + 1] - 1 end
            for j = first, last do
                if T.k[j] == 'str' then
                    local path = text_of(T, j):sub(2, -2)
                    local alias = (j > first and T.k[j - 1] == 'id') and text_of(T, j - 1) or path:match('([^/]+)$')
                    out[alias] = { kind = 'import', path = path }
                end
            end
        end
    end
    return out
end

-- Files an import resolves to, through the graph's dependency rules.
local import_files
function import_files(V, f, alias)
    if alias.member and alias.path:sub(1, 1) ~= '.' then
        -- `from pkg import mod`: try the submodule first.
        local files = import_files(V, f, { kind = alias.kind, path = alias.path .. '.' .. alias.member })
        if #files > 0 then return files end
    end
    local files = navigation.import_files(V, f, { path = alias.path, kind = alias.kind, names = alias.names })
    if alias.member then
        -- `from pkg import name`: a module file named like the import, else a symbol.
        local modules = {}
        for _, g in ipairs(files) do
            local stem = V.files[g].path:match('([^/]+)%.[^./]+$')
            if stem == alias.member or V.files[g].path:match('([^/]+)/__init__%.py$') == alias.member then modules[#modules + 1] = g end
        end
        return modules
    end
    return files
end

local Completion = {}
Completion.__index = Completion

-- Type nodes named name, as seen from file f.
function Completion:types(name, f, scope, at)
    if not name then return {} end
    f = f or self.f
    if self.V.files[f].language == 'go' then return require('codeoutline.analysis.go.go_methods').context(self.V, self.V.js_context).types(f, name) end
    local accept = self.language == 'lua' and LUA_TYPES or TYPES
    local direct, paired = navigation.deps(self.V, f)
    if self.V.files[f].language == 'csharp' then
        local ids = require('codeoutline.analysis.csharp.csharp_bindings').types(self.V, f, name,
            at or (f == self.f and self.offset) or 0, self.V.js_context, { scope = scope })
        return ids
    end
    if self.V.files[f].language == 'java' or self.V.files[f].language == 'kotlin' then
        local owner = self.fn and self.rec.nodes[self.fn] or self.owner and self.rec.nodes[self.owner]
        scope = scope or owner and owner.qualified
        return require('codeoutline.analysis.implementations').types(self.V, f, name, self.V.js_context, scope, at)
    end
    if self.V.files[f].language == 'cpp' then
        if not scope and f == self.f then
            local owner = self.fn and self.rec.nodes[self.fn] or self.owner and self.rec.nodes[self.owner]
            scope = owner and (CALLABLE[owner.kind] and owner.qualified:match('^(.*)::[^:]+$') or owner.qualified)
        end
        if at == nil and f == self.f then at = self.offset end
        local ids = require('codeoutline.analysis.cpp.cpp_types').resolve(self.V, f, name,
            { scope = scope, at = at or nil, context = self.V.js_context, accept = TYPES, forward = true })
        return ids
    end
    local found = graph.resolve(self.V, f, nil, name, 'call', nil, direct, paired, accept) or {}
    if #found == 0 then
        local family = graph.family(self.V.files[f].language)
        for _, id in ipairs(self.V.by_name[name] or {}) do
            local node = self.V.nodes[id]
            if accept[node.kind] and graph.family(self.V.files[self.V.node_file[id]].language) == family then
                found[#found + 1] = id
                if #found >= 3 then break end
            end
        end
    end
    -- Partial declarations: impl blocks, forward declarations, C# partial classes.
    local set, list = {}, {}
    for _, id in ipairs(found) do
        local q = self.V.nodes[id].qualified
        local family = graph.family(self.V.files[self.V.node_file[id]].language)
        for _, cid in ipairs(self.V.by_name[self.V.nodes[id].name] or {}) do
            local c = self.V.nodes[cid]
            if not set[cid] and accept[c.kind] and c.qualified == q
                and graph.family(self.V.files[self.V.node_file[cid]].language) == family then
                set[cid] = true; list[#list + 1] = cid
            end
        end
    end
    return list
end

function Completion:expired()
    if xtimer.now_ms() > self.deadline then self.incomplete = true; return true end
    return false
end

-- Member entries { name, kind, node, file } of the type ids, with bases.
function Completion:members(ids, depth, seen)
    depth, seen = depth or 0, seen or {}
    local V, out = self.V, {}
    if self.language == 'go' then
        local methods = require('codeoutline.analysis.go.go_methods').context(V, V.js_context)
        for _, id in ipairs(ids) do
            for _, entry in ipairs(methods.members({ id = id, pointer = false, addressable = true }, self.f)) do out[#out + 1] = entry end
        end
        return out
    end
    local function add(name, kind, node, f)
        out[#out + 1] = { name = name, kind = kind, node = node, file = f }
    end
    for _, id in ipairs(ids) do
        if seen[id] or self:expired() then break end
        seen[id] = true
        control.check()
        local f = V.node_file[id]
        local n = id - V.id_of[f][1] + 1
        local node = V.nodes[id]
        local rec, T = full(V, f)
        local nodes = rec and rec.nodes or V.files[f].nodes
        local target = nodes[n]
        if not (target and target.qualified == node.qualified) then nodes, target = V.files[f].nodes, node end
        local language = V.files[f].language
        for _, c in ipairs(nodes) do
            if c.parent == n then add(c.name, c.kind, c, f) end
        end
        -- Out-of-line members anywhere: `Box::area`, Go methods, Lua `M.f` / `M:f`.
        for _, entry in ipairs(self:owned(node.qualified, graph.family(language))) do
            if self:expired() then break end
            local owner = language == 'cpp' and require('codeoutline.analysis.cpp.cpp_types').owner(V, entry.file, entry.node, V.js_context)
            local parent = entry.node.parent and V.files[entry.file].nodes[entry.node.parent]
            local legacy = language == 'cpp' and not owner and (not parent or not TYPES[parent.kind])
                and not require('codeoutline.analysis.cpp.cpp_includes').policy(V, self.f, V.js_context).configured
            if language ~= 'cpp' or owner == id or legacy then
                out[#out + 1] = entry
            end
        end
        -- Attributes assigned in methods (Python, JS) or on Lua tables.
        if T and (language == 'python' or language == 'javascript' or language == 'typescript' or language == 'arkts' or language == 'lua') then
            local first, last = 1, T.n
            if target.start_byte and language ~= 'lua' then
                first, last = nil, nil
                for i = 1, T.n do
                    if T.s[i] - 1 >= target.start_byte and not first then first = i end
                    if T.e[i] <= target.end_byte then last = i end
                end
            end
            local receivers = language == 'lua' and { [node.name] = true, self = true } or { self = true, this = true }
            for i = first or 1, (last or 0) - 3 do
                if T.k[i] == 'id' or T.k[i] == 'kw' then
                    if receivers[text_of(T, i)] and T.k[i + 1] == 'op' and (text_of(T, i + 1) == '.')
                        and T.k[i + 2] == 'id' and is(T, i + 3, '=') then
                        add(text_of(T, i + 2), 'field', { name = text_of(T, i + 2), kind = 'field' }, f)
                    end
                end
            end
        end
        -- Base classes.
        if depth < 3 and node.bases then
            for _, base in ipairs(node.bases) do
                local base_ids = self:types(normalize(base, self.language), f, node.qualified:match('^(.*)::[^:]+$'), false)
                for _, entry in ipairs(self:members(base_ids, depth + 1, seen)) do out[#out + 1] = entry end
            end
        end
    end
    return out
end

-- Members recorded under qualifier q (by_owner), with open documents
-- replacing their files' resident nodes.
function Completion:owned(q, family)
    local V, out = self.V, {}
    for _, id in ipairs(V.by_owner[q] or {}) do
        local g = V.node_file[id]
        if not V.drafts[g] and graph.family(V.files[g].language) == family then
            local node = V.nodes[id]
            out[#out + 1] = { name = node.name, kind = node.kind, node = node, file = g }
        end
    end
    for g, _ in pairs(V.drafts) do
        if graph.family(V.files[g].language) == family then
            for _, node in ipairs(V.files[g].nodes) do
                if graph.owner(node.qualified) == q then
                    out[#out + 1] = { name = node.name, kind = node.kind, node = node, file = g }
                end
            end
        end
    end
    return out
end

-- Fields assigned to name in the current file (`name.x = ...`), and the keys
-- of a table/object literal it is initialized with.
function Completion:assigned(name)
    local T, out = self.T, {}
    for i = 1, T.n - 3 do
        if T.k[i] == 'id' and text_of(T, i) == name and is(T, i + 1, '.') and T.k[i + 2] == 'id' and is(T, i + 3, '=')
            and not (i > 1 and T.k[i - 1] == 'op' and MEMBER[text_of(T, i - 1)]) then
            out[#out + 1] = { name = text_of(T, i + 2), kind = 'field' }
        elseif T.k[i] == 'id' and text_of(T, i) == name and is(T, i + 1, '=') and is(T, i + 2, '{') and T.m[i + 2] then
            local depth = 0
            for k = i + 3, T.m[i + 2] - 1 do
                if T.k[k] == 'op' and (text_of(T, k) == '{' or text_of(T, k) == '(' or text_of(T, k) == '[') then
                    depth = depth + 1
                elseif T.k[k] == 'op' and (text_of(T, k) == '}' or text_of(T, k) == ')' or text_of(T, k) == ']') then
                    depth = depth - 1
                elseif depth == 0 and T.k[k] == 'id' and (is(T, k + 1, '=') or is(T, k + 1, ':'))
                    and (is(T, k - 1, '{') or is(T, k - 1, ',') or is(T, k - 1, ';')) then
                    out[#out + 1] = { name = text_of(T, k), kind = 'field' }
                end
            end
        end
    end
    return out
end

-- Top-level members of module files.
function Completion:module_members(files, module_name)
    local out = {}
    for _, g in ipairs(files) do
        if self:expired() then break end
        local rec = self.V.files[g]
        local language = rec.language
        local native = require('codeoutline.analysis.foreign').exports(rec, self.language, module_name)
        if native then
            for name, n in pairs(native) do
                local node = rec.nodes[n]
                out[#out + 1] = { name = name, kind = node.kind, node = node, file = g }
            end
        end
        local exported
        local lua_contract = language == 'lua' and rec.lua_exports and next(rec.lua_exports) ~= nil
        if language == 'lua' then
            -- The verified module contract names the returned table's members.
            exported = rec.lua_owner
            if not exported and not lua_contract then
                local _, T = full(self.V, g)
                if T then
                    for i = T.n - 1, 1, -1 do
                        if kw(T, i, 'return') and T.k[i + 1] == 'id' then exported = text_of(T, i + 1); break end
                    end
                end
            end
            if not exported and lua_contract then
                -- Return-less `__exports` contract: the recorded exports are the members.
                for name, n in pairs(rec.lua_exports) do
                    local node = rec.nodes[n]
                    if node then out[#out + 1] = { name = name, kind = node.kind, node = node, file = g } end
                end
            elseif not exported then
                for _, node in ipairs(rec.nodes) do
                    if not node.parent and not node.qualified:find('[%.:]') then
                        out[#out + 1] = { name = node.name, kind = node.kind, node = node, file = g }
                    end
                end
            end
        end
        for _, node in ipairs(rec.nodes) do
            if exported then
                local member = node.qualified:match('^' .. exported:gsub('%p', '%%%0') .. '[%.:]([%w_]+)$')
                if member then out[#out + 1] = { name = member, kind = node.kind, node = node, file = g } end
            elseif not native and language ~= 'lua' and not node.parent and not node.qualified:find('[%.:]')
                and (language ~= 'go' or node.name:match('^%u')) then
                out[#out + 1] = { name = node.name, kind = node.kind, node = node, file = g }
            end
        end
        if exported then
            local ids = self.V.id_of[g]
            for n, node in ipairs(rec.nodes) do
                if node.name == exported and not node.parent then
                    for _, entry in ipairs(self:members({ ids[n] })) do
                        if entry.file == g or not node['local'] then out[#out + 1] = entry end
                    end
                    break
                end
            end
        end
    end
    return out
end

-- Innermost function-like node and enclosing type of the cursor, in the full record.
function Completion:scope()
    local fn, owner
    local best
    for n, node in ipairs(self.rec.nodes) do
        if node.start_byte and node.start_byte <= self.offset and self.offset <= node.end_byte then
            if CALLABLE[node.kind] and (not best or node.end_byte - node.start_byte < best) then
                fn, best = n, node.end_byte - node.start_byte
            end
        end
    end
    local p = fn and self.rec.nodes[fn].parent
    while p do
        if TYPES[self.rec.nodes[p].kind] then owner = p; break end
        p = self.rec.nodes[p].parent
    end
    if not owner then
        local start = fn or 0
        local best_type
        for n, node in ipairs(self.rec.nodes) do
            if TYPES[node.kind] and node.start_byte and node.start_byte <= self.offset and self.offset <= node.end_byte
                and (not best_type or node.end_byte - node.start_byte < best_type) and n ~= start then
                owner, best_type = n, node.end_byte - node.start_byte
            end
        end
    end
    return fn, owner
end

-- Type ids of the enclosing class for self/this.
function Completion:self_types()
    local fn, owner = self.fn, self.owner
    if owner then return { self.V.id_of[self.f][owner] } end
    if not fn then return {} end
    local node = self.rec.nodes[fn]
    if self.language == 'kotlin' and node.receiver then return self:types(normalize(node.receiver)) end
    local prefix = node.qualified:match('^(.*)::[%w_]+$') or node.qualified:match('^(.*)[%.:][%w_]+$')
    if not prefix and self.language == 'go' then
        prefix = (node.sig or ''):match('^func%s*%(%s*[%w_]*%s*%*?%s*([%w_]+)')
    end
    return prefix and self:types(prefix:match('([%w_]+)$')) or {}
end

-- Locals and parameters visible at the cursor.
function Completion:locals()
    if self.locals_cache then return self.locals_cache end
    local T, rec, out = self.T, self.rec, {}
    local fn = self.fn and rec.nodes[self.fn]
    local a, b = 1, 0
    for i = 1, T.n do
        if T.s[i] - 1 < self.offset then b = i end
        if fn and T.s[i] - 1 < fn.start_byte then a = i + 1 end
    end
    -- Nested functions that end before the cursor keep their locals.
    local skip = {}
    for n, node in ipairs(rec.nodes) do
        if n ~= self.fn and CALLABLE[node.kind] and node.start_byte and node.end_byte <= self.offset
            and (not fn or node.start_byte >= fn.start_byte) then
            local first, last
            for i = a, b do
                if not first and T.s[i] - 1 >= node.start_byte then first = i end
                if T.e[i] <= node.end_byte then last = i end
            end
            if first and last then skip[#skip + 1] = { first, last } end
        end
    end
    if fn then
        local open
        for i = a, b do
            if is(T, i, '(') and T.m[i] and T.s[i] - 1 >= (fn.name_end or fn.start_byte) then open = i; break end
        end
        if self.language == 'go' and is(T, a + 1, '(') and T.m[a + 1] then
            parameters(T, a + 2, T.m[a + 1] - 1, 'go', out)
        end
        if open then
            parameters(T, open + 1, T.m[open] - 1, self.language, out)
            a = T.m[open] + 1
        end
        for _, param in ipairs(out) do param.kind = 'parameter' end
    end
    declarations(T, a, b, self.language, skip, out)
    self.locals_cache = out
    return out
end

local function find_local(locals, name)
    local hit
    for _, entry in ipairs(locals) do if entry.name == name then hit = entry end end
    return hit
end

-- A receiver: { types = ids } or { modules = files }.
function Completion:receiver(item, depth)
    local name = item.name
    local receiver = require('codeoutline.analysis.receivers').completion(self, item)
    if receiver then return receiver end
    local entry = find_local(self:locals(), name)
    if entry then
        if entry.module then
            return { modules = import_files(self.V, self.f, { kind = entry.module_kind or 'require', path = entry.module }), module_name = entry.module }
        elseif entry.type then
            local ids = self:types(entry.type, nil, nil, entry.at and self.T.s[entry.at] - 1)
            if #ids > 0 then return { types = ids } end
        elseif entry.chain and depth < M.MAX_DEPTH then
            return self:chain(entry.chain, depth + 1)
        end
        if not DYNAMIC[self.language] then return nil end
        -- An untyped local: only this file's assignments describe it.
        if not self.aliases[name] then return { owner = name, local_only = true } end
    end
    local alias = self.aliases[name]
    if alias then
        local files = import_files(self.V, self.f, alias)
        if #files > 0 then return { modules = files, module_name = alias.path } end
    end
    if self.language == 'lua' and not entry then
        local files = require('codeoutline.analysis.lua.lua_bindings').native_modules(self.V, name, self.V.js_context.lua)
        if #files > 0 then return { modules = files, module_name = name } end
    end
    if self.language == 'csharp' then
        if name == 'global' then return { csharp_namespace = '' } end
        local ids, namespace, known = require('codeoutline.analysis.csharp.csharp_bindings').types(self.V, self.f, name, self.offset, self.V.js_context)
        if namespace then return { csharp_namespace = namespace } end
        if known then return #ids > 0 and { types = ids, static = not item.call } or nil end
    end
    if self.language == 'cpp' then
        local ids = self:types(name)
        if #ids == 0 then return nil end
        if self.V.nodes[ids[1]].kind == 'namespace' then return { cpp_namespace = self.V.nodes[ids[1]].qualified } end
        return { types = ids, static = true }
    end
    local ids = self:types(name)
    if #ids > 0 then return { types = ids, static = true } end
    -- Dynamic languages: a global table with members defined elsewhere, or a
    -- local table whose fields this file assigns.
    if DYNAMIC[self.language] then return { owner = name } end
    return nil
end

function Completion:entries(target)
    if not target then return {} end
    if target.receiver then return require('codeoutline.analysis.receivers').entries(self, target.receiver) end
    if target.lua_factory_members then
        local out, f = {}, target.file
        for name, n in pairs(target.lua_factory_members) do
            local node = self.V.files[f].nodes[n]
            out[#out + 1] = { name = name, node = node, kind = node.kind, file = f }
        end
        return out
    end
    if target.go_blocked or target.cxx_blocked then return {} end
    if target.go_receiver then return require('codeoutline.analysis.go.go_methods').context(self.V, self.V.js_context).members(target.go_receiver, self.f) end
    if target.cxx_receiver then
        local receivers = require('codeoutline.analysis.cpp.cpp_receivers').context(self.V, self.V.js_context)
        local out, names = {}, {}
        for _, entry in ipairs(self:members({ target.cxx_receiver.id })) do
            if self:expired() then break end
            if not names[entry.name] then
                names[entry.name] = true
                for _, id in ipairs(receivers.members(target.cxx_receiver, entry.name, target.cxx_op)) do
                    out[#out + 1] = { name = self.V.nodes[id].name, kind = self.V.nodes[id].kind,
                        node = self.V.nodes[id], file = self.V.node_file[id] }
                end
            end
        end
        return out
    end
    if target.rust_module then return require('codeoutline.analysis.rust.rust_resolution').members(self.V, target.rust_module, self.V.js_context) end
    if target.cpp_namespace then
        local bindings, result = require('codeoutline.analysis.cpp.cpp_types'), {}
        local any = setmetatable({}, { __index = function() return true end })
        for _, entry in ipairs(bindings.namespace_members(self.V, self.f, target.cpp_namespace, self.V.js_context, self.offset,
            nil, nil, function() return self:expired() end)) do
            if self:expired() then break end
            local ids = bindings.resolve(self.V, self.f, '::' .. target.cpp_namespace .. '::' .. entry.name,
                { context = self.V.js_context, at = self.offset, accept = any })
            if #ids > 0 then result[#result + 1] = entry end
        end
        return result
    end
    if target.csharp_namespace ~= nil then
        return require('codeoutline.analysis.csharp.csharp_bindings').namespace_members(self.V, self.f, target.csharp_namespace, self.V.js_context)
    end
    if target.alternatives then
        local out = {}
        for _, alternative in ipairs(target.alternatives) do
            if self:expired() then break end
            for _, entry in ipairs(self:module_members(alternative.modules, alternative.module_name)) do out[#out + 1] = entry end
        end
        return out
    end
    if target.modules then return self:module_members(target.modules, target.module_name) end
    if target.owner then
        local out = target.local_only and {} or self:owned(target.owner, graph.family(self.language))
        for _, entry in ipairs(self:assigned(target.owner)) do out[#out + 1] = entry end
        return out
    end
    local entries = self:members(target.types)
    if self.language == 'csharp' then
        local kept = {}
        for _, entry in ipairs(entries) do
            local n = entry.node
            local bindings = require('codeoutline.analysis.csharp.csharp_bindings')
            if not n or TYPES[n.kind] or (bindings.static_node(self.V, entry.file, n, self.V.js_context) == (target.static or false)
                and bindings.visible_node(self.V, self.f, entry.file, n, self.offset, self.V.js_context)) then kept[#kept + 1] = entry end
        end
        return kept
    end
    return entries
end

-- Type of a receiver chain, element by element.
function Completion:chain(chain, depth)
    depth = depth or 0
    if self.rust_static and require('codeoutline.analysis.rust.rust_packages').owner(self.V, self.f, self.V.js_context) then
        local names, plain = {}, true
        for _, element in ipairs(chain) do names[#names + 1] = element.name; if element.call then plain = false end end
        if plain then
            local scope = require('codeoutline.analysis.rust.rust_resolution').scope(self.V, self.f, self.fn and self.V.id_of[self.f][self.fn])
            local found = require('codeoutline.analysis.rust.rust_resolution').path(self.V, self.f, table.concat(names, '::'), self.V.js_context, scope)
            if found and found.module then return { rust_module = found.module } end
        end
    end
    local target = self:receiver(chain[1], depth)
    for k = 2, #chain do
        if not target or self:expired() then return nil end
        local element, next_ids, next_files, next_module, next_namespace, next_static, next_cpp = chain[k], {}, nil, nil, nil, nil, nil
        for _, entry in ipairs(self:entries(target)) do
            if entry.name == element.name then
                local node = entry.node
                if self.language == 'cpp' and node.kind == 'namespace' then next_cpp = node.qualified
                elseif self.language == 'cpp' and TYPES[node.kind] then
                    for _, id in ipairs(self:types('::' .. node.qualified)) do next_ids[#next_ids + 1] = id end
                elseif self.language == 'csharp' and node.kind == 'namespace' then next_namespace = node.qualified
                elseif self.language == 'csharp' and TYPES[node.kind] then
                    next_static = not element.call
                    local ids = require('codeoutline.analysis.csharp.csharp_bindings').types(self.V, self.f, 'global::' .. node.qualified, self.offset, self.V.js_context)
                    for _, id in ipairs(ids) do next_ids[#next_ids + 1] = id end
                elseif TYPES[node.kind] then
                    for _, id in ipairs(self:types(node.name, entry.file)) do next_ids[#next_ids + 1] = id end
                else
                    local detail = navigation.detail(self.V, entry.file, node)
                    local type = declared(detail, self.V.files[entry.file].language)
                    if not type and element.call and FACTORY[element.name] and target.types then
                        for _, id in ipairs(target.types) do next_ids[#next_ids + 1] = id end
                    elseif type then
                        local scope = node.qualified:match('^(.*)::[^:]+$')
                            or self.language == 'csharp' and node.qualified:match('^(.*)%.[^.]+$')
                        for _, id in ipairs(self:types(type, entry.file, scope, self.language == 'csharp' and detail.name_start or false)) do next_ids[#next_ids + 1] = id end
                    end
                    if #next_ids == 0 and element.call and self.language == 'lua' then
                        -- A native object: the C implementation names the metatable
                        -- it returns, which is the type the guest sees.
                        local value = require('codeoutline.analysis.lua.lua_bindings').return_target(self.V, node, self.V.js_context.lua)
                        if value then next_files, next_module = value.modules, value.module_name end
                    end
                end
            end
        end
        target = next_cpp and { cpp_namespace = next_cpp } or next_namespace and { csharp_namespace = next_namespace } or #next_ids > 0 and { types = next_ids, static = next_static }
            or (next_module and { modules = next_files, module_name = next_module } or nil)
    end
    return target
end

-- Receiver chain ending at member operator token op.
local function receiver_chain(T, op, member)
    local chain, i = {}, op - 1
    while i >= 1 and #chain < M.MAX_DEPTH do
        local call = false
        if is(T, i, ')') and T.m[i] then call = true; i = T.m[i] - 1 end
        if is(T, i, '>') and T.m[i] then i = T.m[i] - 1 end
        if not (T.k[i] == 'id' or (T.k[i] == 'kw' and (SELF[text_of(T, i)] or text_of(T, i) == 'Self' or text_of(T, i) == 'crate' or text_of(T, i) == 'super'))) then
            if call or #chain == 0 then return nil end
            break
        end
        table.insert(chain, 1, { name = text_of(T, i), call = call })
        local p = i - 1
        if p >= 1 and T.k[p] == 'op' and member[text_of(T, p)] then i = p - 1 else break end
    end
    return #chain > 0 and chain or nil
end

local function item_for(entry, language, V, details)
    local node = entry.node
    local foreign = node and require('codeoutline.analysis.foreign').signature(node, language, entry.name)
    if details and node and entry.file and not foreign then node = navigation.detail(V, entry.file, node) end
    return { label = entry.name, kind = ITEM[entry.kind] or 6,
        detail = foreign and foreign.label or (node and (node.sig or (node.type and (node.type .. ' ' .. entry.name))) or entry.detail) }
end

-- Completion items at the cursor of req.uri.
function M.complete(req)
    local doc = navigation.request_doc(req)
    if not doc then return { items = {} } end
    local V = navigation.view(req.session, req.root, req.includePaths)
    local f = V.add(doc)
    if not f then return { items = {} } end
    local self = setmetatable({ V = V, f = f, doc = doc, deadline = xtimer.now_ms() + M.BUDGET_SECONDS * 1000,
        incomplete = false }, Completion)
    self.rec, self.T = full(V, f)
    if not self.rec or not self.T then return { items = {} } end
    self.language = self.rec.language
    self.offset = doc:offset(req.position)
    local T, offset = self.T, self.offset
    local t
    for i = 1, T.n do if T.s[i] - 1 < offset then t = i else break end end
    if t and T.k[t] == 'str' and offset < T.e[t] then return { items = {} } end
    local member = self.language == 'lua' and LUA_MEMBER or MEMBER
    local op = t
    if t and (T.k[t] == 'id' or T.k[t] == 'kw') and T.e[t] >= offset then op = t - 1 end
    local is_member = op and op >= 1 and T.k[op] == 'op' and member[text_of(T, op)] and T.e[op] <= offset
    self.rust_static = self.language == 'rust' and is_member and text_of(T, op) == '::'
    if req.trigger and not is_member then return { items = {} } end
    self.fn, self.owner = self:scope()
    local prefix = t and (T.k[t] == 'id' or T.k[t] == 'kw') and T.e[t] >= offset
        and doc.source:sub(T.s[t], offset):lower() or ''
    local narrow = not is_member and #prefix > 0 and #prefix < M.MIN_GLOBAL_PREFIX
    local limit = not is_member and prefix == '' and M.MAX_ITEMS or M.AUTO_MAX_ITEMS
    local function matches(name)
        if prefix == '' then return true end
        name = name:lower()
        if #prefix == 1 then return name:sub(1, 1) == prefix end
        -- Preserve subsequence matching (e.g. fop -> file_open).
        local at = 1
        for i = 1, #prefix do
            local found = name:find(prefix:sub(i, i), at, true)
            if not found then return false end
            at = found + 1
        end
        return true
    end
    self.aliases = module_aliases(T, self.language)
    if self.language == 'go' then self.aliases = require('codeoutline.analysis.go.go_modules').aliases(V, f, V.js_context) end
    local entries = {}
    local added = {}
    local function add(entry)
        if not matches(entry.name) or added[entry.name] then return end
        if #entries >= limit then
            self.incomplete = true
            if prefix ~= '' and entry.name:sub(1, #prefix):lower() == prefix then
                for i = #entries, 1, -1 do
                    if entries[i].name:sub(1, #prefix):lower() ~= prefix then
                        added[entries[i].name] = nil
                        entries[i], added[entry.name] = entry, true
                        break
                    end
                end
            end
            return
        end
        added[entry.name] = true
        entries[#entries + 1] = entry
    end
    if is_member then
        local chain = receiver_chain(T, op, member)
        local target
        if self.language == 'go' then
            local methods = require('codeoutline.analysis.go.go_methods')
            local expression = methods.expression(T, op - 1)
            if expression and expression.kind ~= 'binding_value' then
                local receiver = methods.context(V, V.js_context).expression_receiver(f, expression)
                target = receiver and { go_receiver = receiver } or { go_blocked = true }
            end
        elseif self.language == 'c' or self.language == 'cpp' then
            local receivers = require('codeoutline.analysis.cpp.cpp_receivers')
            local expression, _, _, call = receivers.expression(T, op - 1)
            if call then
                local source = self.fn and V.id_of[f][self.fn]
                local receiver = receivers.context(V, V.js_context).receiver(f, expression, source)
                local valid = receiver and (text_of(T, op) == '->' and receiver.pointer == 1
                    or text_of(T, op) == '.' and receiver.pointer == 0)
                target = valid and { cxx_receiver = receiver, cxx_op = text_of(T, op) } or { cxx_blocked = true }
            end
        end
        target = target or chain and self:chain(chain)
        entries = self:entries(target)
        if self.language == 'lua' and text_of(T, op) == ':' then
            local methods = {}
            for _, entry in ipairs(entries) do if CALLABLE[entry.kind] then methods[#methods + 1] = entry end end
            entries = methods
        end
    else
        for _, entry in ipairs(self:locals()) do
            add({ name = entry.name, kind = 'variable',
                detail = entry.type and (entry.type .. ' ' .. entry.name) or nil })
        end
        for alias in pairs(self.aliases) do add({ name = alias, kind = 'namespace', detail = 'module' }) end
        if not narrow and self.language == 'csharp' then
            local bindings = require('codeoutline.analysis.csharp.csharp_bindings')
            for _, entry in ipairs(bindings.usings(V, f, self.offset, V.js_context)) do
                local d = entry.directive
                if d.alias then add({ name = d.alias:gsub('^@', ''), kind = 'class', detail = d.path })
                elseif d.static then
                    local ids = bindings.types(V, entry.file, d.path, d.first, V.js_context,
                        { exclude = d.first, no_global = true, scope = d.scope })
                    for _, member in ipairs(self:members(ids)) do
                        if TYPES[member.kind] or bindings.static_node(V, member.file, member.node, V.js_context)
                            and bindings.visible_node(V, f, member.file, member.node, self.offset, V.js_context) then add(member) end
                    end
                end
            end
        end
        for _, node in ipairs(self.rec.nodes) do
            if not node.parent and (self.language == 'kotlin' or not node.qualified:find('[%.:]')) then
                add({ name = node.name, kind = node.kind, node = node, file = f })
            end
        end
        if not narrow and self.language == 'kotlin' then
            local direct = navigation.deps(V, f)
            for g in pairs(direct) do
                if self:expired() then break end
                local rec = V.files[g]
                if rec.language == 'kotlin' then
                    for _, node in ipairs(rec.nodes) do
                        local visible = not node.parent and rec.package == self.rec.package and node.name or nil
                        for _, imp in ipairs(self.rec.imports) do
                            if node.qualified == imp.path then visible = imp.alias or node.name
                            elseif imp.path:sub(-2) == '.*' and graph.owner(node.qualified) == imp.path:sub(1, -3) then
                                visible = node.name
                            end
                        end
                        if visible and not node.static then
                            add({ name = visible, kind = node.kind, node = node, file = g })
                        end
                    end
                end
            end
        end
        if not narrow and (self.language == 'c' or self.language == 'cpp') then
            -- Use actual includes (including transitive headers), not paired
            -- implementation files, whose private symbols are not visible here.
            local included = navigation.deps(V, f)
            local files = {}
            for g in pairs(included) do files[#files + 1] = g end
            table.sort(files, function(a, b) return V.files[a].path < V.files[b].path end)
            for _, g in ipairs(files) do
                if self:expired() then break end
                for _, node in ipairs(V.files[g].nodes) do
                    if not node.parent and not node.qualified:find('[%.:]') then
                        add({ name = node.name, kind = node.kind, node = node, file = g })
                    end
                end
            end
            if #prefix >= M.MIN_GLOBAL_PREFIX and not self:expired() then
                local external, info = navigation.external_completions(V, f, prefix,
                    doc:position(offset).line + 1, function() return self:expired() end, limit)
                for _, entry in ipairs(external) do
                    add({ name = entry.node.name, kind = entry.node.kind, detail = entry.node.sig })
                end
                self.incomplete = self.incomplete or info.truncated
            end
        end
        if not narrow and self.language == 'cpp' and not self:expired() then
            local owner = self.fn and self.rec.nodes[self.fn] or self.owner and self.rec.nodes[self.owner]
            local scope = owner and (CALLABLE[owner.kind] and owner.qualified:match('^(.*)::[^:]+$') or owner.qualified)
            for _, entry in ipairs(require('codeoutline.analysis.cpp.cpp_types').imported_members(V, f, scope, offset, V.js_context,
                function() return self:expired() end, prefix)) do add(entry) end
        end
        if self.owner or self.fn then
            local ids = self:self_types()
            for _, entry in ipairs(self:members(ids)) do add(entry) end
        end
        -- Clients must query again when another character opens dependency lookup.
        if narrow then self.incomplete = true end
    end
    -- Preserve editor-side fuzzy filtering, but keep prefix matches ahead of
    -- unrelated items when a large include tree exceeds the response limit.
    if prefix ~= '' and #entries > limit then
        local ordered = {}
        for _, entry in ipairs(entries) do
            if entry.name:sub(1, #prefix):lower() == prefix then ordered[#ordered + 1] = entry end
        end
        for _, entry in ipairs(entries) do
            if entry.name:sub(1, #prefix):lower() ~= prefix then ordered[#ordered + 1] = entry end
        end
        entries = ordered
    end
    local items, seen = {}, {}
    for _, entry in ipairs(entries) do
        if matches(entry.name) and not seen[entry.name] then
            seen[entry.name] = true
            if #items >= limit then self.incomplete = true; break end
            items[#items + 1] = item_for(entry, self.language, V, not self:expired())
        end
    end
    return { items = items, incomplete = self.incomplete or V.js_context.include_incomplete
        or V.js_context.workspace_incomplete or V.js_context.go_incomplete or V.js_context.go_methods_incomplete
        or V.js_context.cpp_receivers_incomplete or V.js_context.rust_incomplete or V.js_context.receiver_incomplete }
end

navigation.register('lsp_completion', function(req)
    local result = M.complete(req)
    return { isIncomplete = result.incomplete or false, items = result.items }, false
end)

M.normalize, M.declared = normalize, declared
return M
