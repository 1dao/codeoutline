-- explore.lua — answer "show me the code for X" in one call: find the
-- symbols a query names, connect them through the call graph, and return
-- their verbatim, line-numbered source within a byte budget.
--
--   local text, info = explore.run(G, idx, 'xtimer_poll xtimer_add', { budget = 16000 })
--
-- Output layout (the budget is spent top-down):
--   1. summary line, the file/symbol set (every symbol this query found,
--      grouped by file with declaration lines and the reason it is here, plus
--      the limits that bound it), then the call paths between the named symbols
--   2. source of the named symbols, then of the symbols on those paths,
--      grouped by file, as `line<TAB>code` like the Read tool
--   3. callers / callees of the named symbols (locations only)
--   4. other matches that did not fit, as pointers
-- Big bodies keep their head/tail and relevant call windows; classes over the limit collapse to a
-- member outline; anything past the budget becomes a pointer line.

local graph = require('codeoutline.analysis.graph')
local text = require('codeoutline.shared.text')
local control = require('codeoutline.shared.control')

local M = {}

M.DEFAULT_BUDGET = 16000
M.MIN_BUDGET = 256
M.MAX_BUDGET = 262144

function M.validate(query, opts)
    assert(type(query) == 'string' and query:find('%S') and #query <= 4096 and not query:find('%z'),
        'query must contain 1-4096 bytes of non-empty text without NUL')
    assert(text.valid(query) == query, 'query must be valid UTF-8')
    require('codeoutline.query.query_filters').parse(query)
    assert(opts == nil or type(opts) == 'table', 'options must be a table')
    local match = opts and opts.bm25_match
    assert(match == nil or match == 'any' or match == 'all', 'bm25Match must be any or all')
    local budget = M.DEFAULT_BUDGET
    if opts and opts.budget ~= nil then budget = opts.budget end
    assert(type(budget) == 'number' and budget >= M.MIN_BUDGET and budget <= M.MAX_BUDGET and budget % 1 == 0,
        'budget must be an integer between 256 and 262144 bytes')
    return budget
end
M.MAX_SEEDS = 8
M.PATH_DEPTH = 4
M.SEED_FULL_LINES = 160       -- seeds up to this many lines are shown whole
M.SPINE_FULL_LINES = 60
M.CUT_HEAD, M.CUT_TAIL = 80, 15
M.LIST_CAP = 10
M.CONTEXT_SEED_LINES = 25     -- seeds shorter than this bring their same-file callees
M.CONTEXT_PER_SEED = 3
M.SET_MAX_BYTES = 3072        -- the file/symbol set never takes more than this or budget/5
M.SET_OTHER_CAP = 15          -- extra query matches listed, same window as the pointers

local KIND_WEIGHT = {
    ['function'] = 10, method = 10, constructor = 8, class = 9, interface = 9, record = 9,
    struct = 7, union = 6, enum = 6, typedef = 5, macro = 5, prototype = 3,
    variable = 3, field = 2, enum_member = 2,
}

-- Words that show up in questions but never name the code being asked about.
local STOP = {}
for w in ([[the a an and or of to in on for with from by is are was be how what where
    why when which who does do did can could should would this that these those it its
    show find explain code function method class file files call calls called caller
    callers flow work works use used using get set make new add list all into about
    return returns value values type types between through does]]):gmatch('%a+') do
    STOP[w] = true
end

-- Split camelCase / snake_case into lowercase segments.
local function segments(name)
    local out = {}
    for part in name:gsub('(%l)(%u)', '%1_%2'):gmatch('[%w]+') do
        out[#out + 1] = part:lower()
    end
    return out
end

local SOURCE_EXT = {}
for e in ('c h py pyi java kt kts lua cpp cc cxx hpp hh hxx'):gmatch('%a+') do SOURCE_EXT[e] = true end

-- Query -> candidate terms: qualified chains, identifiers, file names.
local function terms(query)
    local out, seen = {}, {}
    local function add(kind, text)
        local key = kind .. ':' .. text
        if not seen[key] then seen[key] = true; out[#out + 1] = { kind = kind, text = text } end
    end
    -- A path is one term, not a bag of directory names such as src/login.
    query = query:gsub('\\', '/'):gsub('[%w_%-%./]+%.[%a][%w_]*', function(path)
        local ext = path:match('%.(%a+)$')
        if path:find('/') or ext and require('codeoutline.parsing.parse').EXTENSIONS[ext:lower()] then
            add('file', path); return string.rep(' ', #path)
        end
        return path
    end)
    for chain in query:gmatch('[%a_][%w_]*[%.:%->]+[%a_][%w_%.:%->]*') do
        if chain:match('%.%a+$') and chain:match('^[%w_/%-]+%.%a+$') and not chain:find('::') then
            add('file', chain)
        end
        local parts = {}
        for p in chain:gmatch('[%a_][%w_]*') do parts[#parts + 1] = p end
        if #parts >= 2 then
            add('qualified', table.concat(parts, '.'))
            -- the chain speaks for its parts; `subprocess.run` must not also
            -- pull in every `run` in the project as a loose word
            for _, p in ipairs(parts) do seen['name:' .. p] = true; seen['word:' .. p] = true end
        end
    end
    for path in query:gmatch('[%w_%-%./]+%.[%a][%w_]*') do
        local ext = path:match('%.(%a+)$')
        if path:find('/') or (ext and SOURCE_EXT[ext:lower()]) then add('file', path) end
    end
    for word in query:gmatch('[%a_][%w_]*') do
        if #word >= 3 and not STOP[word:lower()] then
            -- "code-like" words (snake_case, camelCase, digits) name symbols;
            -- plain lowercase words are usually English from the question.
            local code = word:find('_') or word:find('%d') or word:find('%l%u') or word:find('^%u')
            add(code and 'name' or 'word', word)
        end
    end
    return out
end

local function find_seeds(G, query, filters, ranking)
    local predicate = require('codeoutline.query.query_filters')
    local function seed_score(id, exact, explicit)
        local s = (KIND_WEIGHT[G.nodes[id].kind] or 1) + (exact and 20 or 0)
        return s - ranking.penalty(G.files[G.node_file[id]].path, explicit, G.nodes[id])
    end
    local cands = {}          -- id -> score
    local files = {}          -- file indices named in the query
    local considered = 0
    local function consider(id, s)
        considered = considered + 1
        if considered % 128 == 0 then control.check() end
        if not predicate.id(filters, G, id) then return end
        if not cands[id] or cands[id] < s then cands[id] = s end
        return true
    end
    local list_terms = terms(query)
    local has_code = false
    for _, t in ipairs(list_terms) do
        if t.kind ~= 'word' then has_code = true end
    end
    for _, t in ipairs(list_terms) do
        control.check()
        if t.kind == 'word' then
            -- Plain words count only as exact names (no case folding or fuzzy
            -- matching, which is where English words pick up noise), and rank
            -- below code-like terms when the query has any.
            for _, id in ipairs(G.by_name[t.text] or {}) do
                consider(id, seed_score(id, true) - (has_code and 12 or 8))
            end
        elseif t.kind == 'file' then
            local want = t.text:gsub('\\', '/')
            for i, f in ipairs(G.file_order) do
                if i % 128 == 0 then control.check() end
                local rec = G.files[f]
                if (rec.path == want or rec.path:sub(-(#want + 1)) == '/' .. want) and predicate.file(filters, rec) then
                    for _, node in ipairs(rec.nodes) do
                        if predicate.node(filters, rec, node) then files[#files + 1] = f; break end
                    end
                end
            end
        elseif t.kind == 'qualified' then
            local last = t.text:match('([%w_]+)$')
            local first = t.text:match('^([%w_]+)')
            for i, id in ipairs(G.by_name[last] or {}) do
                if i % 128 == 0 then control.check() end
                local q = G.nodes[id].qualified:gsub('[:]+', '.')
                if q == t.text or q:sub(-(#t.text + 1)) == '.' .. t.text then
                    consider(id, seed_score(id, true, true) + 10)
                elseif select(2, t.text:gsub('%.', '')) == 1
                    and G.files[G.node_file[id]].path:match('([^/]+)%.[^./]+$') == first then
                    -- module.func where the module is the file: Lua's `local M`
                    -- tables and Python modules are named by their file
                    consider(id, seed_score(id, true, true) + 8)
                end
            end
        else
            local exact = G.by_name[t.text]
            if exact then
                -- a name defined in many places is generic; keep its best few
                for _, id in ipairs(exact) do consider(id, seed_score(id, true) - math.min(#exact, 20) * 0.2) end
            else
                local ci = G.by_lname[t.text:lower()]
                if ci then
                    for _, id in ipairs(ci) do consider(id, seed_score(id, true) - 2) end
                elseif #t.text >= 4 then
                    -- fuzzy: every query segment appears in the name's segments
                    local want = segments(t.text)
                    local hits, visited = 0, 0
                    for _, names in ipairs(G.query_base_names and { G.by_name, G.query_base_names } or { G.by_name }) do
                        for name, ids in pairs(names) do
                            if names ~= G.query_base_names or rawget(G.by_name, name) == nil then
                                visited = visited + 1
                                if visited % 128 == 0 then control.check() end
                                local lname = name:lower()
                                local ok = true
                                for _, w in ipairs(want) do
                                    if not lname:find(w, 1, true) then ok = false; break end
                                end
                                if ok then
                                    local accepted = false
                                    for _, id in ipairs(ids) do
                                        if consider(id, seed_score(id, false) - #name * 0.05) then accepted = true end
                                    end
                                    if accepted then hits = hits + 1 end
                                    if hits > 200 then break end
                                end
                            end
                        end
                        if hits > 200 then break end
                    end
                end
            end
        end
    end
    if query == '' then
        local count = 0
        -- With either policy, select the candidate window from preferred
        -- files first so an early generated directory cannot fill all 512 slots.
        for pass = 1, 2 do
            for _, f in ipairs(G.file_order) do
                control.check()
                local rec = G.files[f]
                if predicate.file(filters, rec) and (ranking.penalty(rec.path) > 0) == (pass == 2) then
                    for i, id in ipairs(G.id_of[f]) do
                        if i % 256 == 0 then control.check() end
                        if predicate.id(filters, G, id) then
                            if count >= 512 then filters.seed_limit_reached = true; break end
                            consider(id, seed_score(id, false)); count = count + 1
                        end
                    end
                end
                if filters.seed_limit_reached then break end
            end
            if filters.seed_limit_reached then break end
        end
    end
    local list = {}
    for id, s in pairs(cands) do
        if #list % 128 == 0 then control.check() end
        list[#list + 1] = { id = id, s = s }
    end
    table.sort(list, function(a, b)
        if a.s ~= b.s then return a.s > b.s end
        return graph.before(G, a.id, b.id)
    end)
    return list, files
end

-- Shortest dependency path a -> b, retaining edge kinds for presentation.
local function path_between(G, a, b, depth, prefixes)
    local prev, frontier, via = { [a] = a }, { a }, {}
    local expansion_limited = false
    for _ = 1, depth do
        local next_frontier = {}
        for _, x in ipairs(frontier) do
            control.check()
            local out = G.out[x]
            if prefixes and x ~= a and G.files[G.node_file[x]].language == 'lua' then
                if #prefixes < 32 then prefixes[#prefixes + 1] = x
                else prefixes.limited = true end
            end
            if out == nil and G.incomplete then expansion_limited = true end
            out = out or {}
            for i = 1, #out, graph.EDGE do
                if i % 128 == 1 then control.check() end
                local dst = out[i]
                if not prev[dst] then
                    prev[dst] = x
                    via[dst] = { source = x, target = dst, kind = out[i + 2], line = out[i + 1] }
                    if dst == b then
                        local path, y = { b }, b
                        while y ~= a do y = prev[y]; table.insert(path, 1, y) end
                        local hops = {}; for n = 2, #path do hops[#hops + 1] = via[path[n]] end
                        return path, false, prev, expansion_limited, hops
                    end
                    next_frontier[#next_frontier + 1] = dst
                end
            end
        end
        frontier = next_frontier
        if #frontier == 0 then return nil, false, prev, expansion_limited, nil, via end
        if #frontier > 20000 then return nil, true, prev, expansion_limited, nil, via end
    end
    return nil, #frontier > 0, prev, expansion_limited, nil, via
end

local file_cache, source_cache = {}, {}
local encoding_retry = {}
local function checked_source(idx, rel)
    local key = idx.root .. '/' .. rel
    if source_cache[key] then return source_cache[key] end
    local source, repaired = idx:query_source(rel)
    assert(source, 'cannot read source: ' .. rel)
    if repaired then error(encoding_retry, 0) end
    source_cache[key] = source; return source
end
local function file_lines(idx, rel)
    local key = idx.root .. '/' .. rel
    local lines = file_cache[key]
    if lines then return lines end
    lines = {}
    local src = checked_source(idx, rel)
    if src then
        for line in (src .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = (line:gsub('\r$', '')) end
    end
    file_cache[key] = lines
    return lines
end

local function render_range(lines, a, b, out)
    for i = a, math.min(b, #lines) do
        out[#out + 1] = string.format('%d\t%s', i, lines[i])
    end
end

-- Source block for one node, capped at `full` source lines, preserving call sites.
-- Classes/structs over the limit collapse to their member outline.
local function node_block(G, idx, id, full, focus)
    local node = G.nodes[id]
    local lines = file_lines(idx, G.files[G.node_file[id]].path)
    local a, b = node.line, math.max(node.end_line, node.line)
    local out = {}
    local span = b - a + 1
    if span <= full then
        render_range(lines, a, b, out)
    else
        local kids = G.children[id]
        local container = node.kind == 'class' or node.kind == 'interface' or node.kind == 'record'
            or node.kind == 'struct' or node.kind == 'enum' or node.kind == 'union'
        if container and kids and #kids > 0 then
            render_range(lines, a, a, out)
            -- one outline row per line: `int a, b;` declares two fields on
            -- one line and the later signature covers both
            local rows, row_lines = {}, {}
            for _, k in ipairs(kids) do
                local kn = G.nodes[k]
                if not rows[kn.line] then row_lines[#row_lines + 1] = kn.line end
                rows[kn.line] = require('codeoutline.query.navigation').detail(G, G.node_file[k], kn).sig or kn.name
            end
            for _, ln in ipairs(row_lines) do
                out[#out + 1] = string.format('%d\t    %s', ln, rows[ln])
            end
            out[#out + 1] = string.format('\t... (%s body of %d lines outlined; explore a member for its source)', node.kind, span)
        else
            local selected, count = {}, 0
            local function keep(first, last)
                for line = math.max(a, first), math.min(b, last) do
                    if not selected[line] and count < full then selected[line], count = true, count + 1 end
                end
            end
            local head, tail = math.min(32, math.floor(full / 3)), math.min(8, math.floor(full / 8))
            keep(a, a + head - 1); keep(b - tail + 1, b)
            local points, seen = {}, {}
            for _, line in ipairs(focus or {}) do
                if line >= a and line <= b and not selected[line] and not seen[line] and #points < 4 then
                    points[#points + 1], seen[line] = line, true
                end
            end
            -- When no named path spans the body, sample actual call sites
            -- across it rather than spending every line on the function head.
            if #points == 0 then
                local refs, calls = G.files[G.node_file[id]].refs, {}
                local from = id - G.id_of[G.node_file[id]][1] + 1
                for i, line in ipairs(refs.line) do
                    if i % 128 == 0 then control.check() end
                    if refs.from[i] == from and line > a + head and line < b - tail
                        and (refs.kind[i] == 'call' or refs.kind[i] == 'member_call') then
                        calls[#calls + 1] = line
                        if (refs.name[i] == 'pcall' or refs.name[i] == 'xpcall') and not seen[line] and #points < 2 then
                            points[#points + 1], seen[line] = line, true
                        end
                    end
                end
                table.sort(calls)
                for i = 1, math.min(3, #calls) do
                    local line = calls[math.ceil(#calls * i / (math.min(3, #calls) + 1))]
                    if not seen[line] and #points < 4 then points[#points + 1], seen[line] = line, true end
                end
            end
            local radius = math.max(0, math.min(12, math.floor((full - count) / math.max(1, #points) / 2) - 1))
            for _, line in ipairs(points) do keep(line - radius, line + radius) end
            if #points == 0 then
                keep(a, a + math.min(M.CUT_HEAD, full - tail) - 1)
                keep(b - M.CUT_TAIL + 1, b)
            end
            local ordered = {}; for line in pairs(selected) do ordered[#ordered + 1] = line end
            table.sort(ordered)
            local previous = a - 1
            for _, line in ipairs(ordered) do
                if line > previous + 1 then out[#out + 1] = string.format('\t... (%d lines omitted) ...', line - previous - 1) end
                render_range(lines, line, line, out); previous = line
            end
            if previous < b then out[#out + 1] = string.format('\t... (%d lines omitted) ...', b - previous) end
        end
    end
    return table.concat(out, '\n'), span > full
end

local function label(G, id)
    local node = G.nodes[id]
    return string.format('%s %s (%s)', node.kind, node.qualified, graph.where(G, id))
end

local edge_label = require('codeoutline.query.query_report').edge_label

local function candidate_text(G, idx, report, in_order)
    if #report.entries == 0 then return nil end
    local lines, references, used = {}, {}, 0
    local function append(line, files)
        line = text.valid(line)
        if files then references[#references + 1] = { at = used, files = files } end
        lines[#lines + 1] = line; used = used + #line + 1
    end
    append('\n## Unconfirmed definition candidates')
    append('Suggestions for unresolved calls only, not call edges or verified bindings. Inspect the source before using them.')
    local shown = {}
    for _, group in ipairs(report.entries) do
        append(string.format('- Unresolved %s at %s:%d: %s', group.call, group.path, group.line, group.resolution_reason),
            { G.node_file[group.source] })
        for _, candidate in ipairs(group.candidates) do
            local id = candidate.id
            append('  Unconfirmed candidate: ' .. label(G, id) .. '; ' .. candidate.reason, { G.node_file[id] })
            if not in_order[id] and not shown[id] then
                local node = G.nodes[id]
                local source = file_lines(idx, candidate.path)
                for line = node.line, math.min(#source, node.end_line, node.line + 7) do
                    append(string.format('%d\t%s', line, source[line]), { G.node_file[id] })
                end
                if node.end_line > node.line + 7 then append('\t... (candidate snippet only; explore its file and name for more)') end
                shown[id] = true
            end
        end
    end
    if report.truncated then append('Candidate lookup reached a site, source, evidence or result limit; more candidates may exist.') end
    return table.concat(lines, '\n'), references
end

-- Run a query over symbol tables (graph.build). Returns the text and a table
-- with what was selected; relationships resolve per query.
local function bm25_seeds(G, idx, filters, lookup, match)
    local predicate = require('codeoutline.query.query_filters')
    local accept
    if filters.count > 0 then
        accept = function(path, name, kind)
            local record = idx.files[path]
            return record and predicate.node_fields(filters, record, kind, name)
        end
    end
    local hits, state = lookup(filters.text, accept, match)
    if not hits then return {} end
    local ranked, seen = {}, {}
    for _, hit in ipairs(hits) do
        local file = G.file_index[hit.path]
        for i, id in ipairs(file and G.id_of[file] or {}) do
            if i % 128 == 0 then control.check() end
            local node = G.nodes[id]
            if not seen[id] and node.line == hit.start_line and node.kind == hit.kind
                and (node.end_line or node.line) == hit.end_line and text.valid(node.qualified) == hit.symbol
                and predicate.id(filters, G, id) then
                ranked[#ranked + 1] = {id = id, s = hit.score}
                seen[id] = true
                break
            end
        end
    end
    return ranked, {state = state, matches = #ranked, match = match}
end

-- Count direct calls across the loaded edges, independently of the display cap.
-- A function value or possible dispatch must never inflate direct call counts.
local function counted(n, noun)
    return n .. ' ' .. noun .. (n == 1 and '' or 's')
end

local function neighbor_list(G, edges, incoming)
    local rows, files, seen, direct, file_seen = {}, {}, {}, {}, {}
    local unique, sites, file_count, other, shown = 0, 0, 0, 0, 0
    local capped = false
    for i = 1, #edges, graph.EDGE do
        if (i - 1) % (128 * graph.EDGE) == 0 then control.check() end
        local id, tag = edges[i], edge_label(edges[i + 2])
        local f = G.node_file[id]
        local key = tag and (id .. ':' .. tag) or id
        if tag then
            other = other + 1
        else
            sites = sites + 1
            if not file_seen[f] then
                file_seen[f] = true
                file_count = file_count + 1
            end
            if not direct[id] then unique = unique + 1 end
            direct[id] = (direct[id] or 0) + 1
        end
        if not seen[key] then
            if #rows < M.LIST_CAP then
                seen[key] = true
                files[#files + 1] = f
                rows[#rows + 1] = { id = id, tag = tag, line = edges[i + 1] }
                if not tag then shown = shown + 1 end
            else
                capped = true
            end
        end
    end
    local labels = {}
    for _, row in ipairs(rows) do
        local id = row.id
        local location = incoming and (G.files[G.node_file[id]].path .. ':' .. row.line) or graph.where(G, id)
        local label = G.nodes[id].name .. ' (' .. location .. ')'
        if row.tag then label = label .. ' [' .. row.tag .. ']'
        elseif direct[id] > 1 then label = label .. ' [' .. direct[id] .. ' sites]' end
        labels[#labels + 1] = label
    end
    local title = incoming and 'called by' or 'calls'
    if other > 0 then title = incoming and 'incoming relationships' or 'outgoing relationships' end
    local ambiguous = G.ambiguous_sites and G.ambiguous_sites[edges]
    local role = incoming and 'caller' or 'callee'
    if ambiguous then sites = sites - ambiguous.excess end
    local summary = table.concat({
        counted(unique, (ambiguous and 'possible ' or 'unique ') .. role),
        counted(sites, 'call site'), counted(file_count, 'file'),
    }, ', ')
    if ambiguous then summary = summary .. ', ' .. counted(ambiguous.sites, 'ambiguous site') end
    if other > 0 then summary = summary .. ', ' .. counted(other, 'other edge') end
    if G.incomplete then summary = summary .. ', partial scan' end
    local display = shown .. ' shown'
    if shown < unique then display = display .. ', ' .. (unique - shown) .. ' omitted' end
    rows.summary = '  ' .. summary
    rows.line = '  ' .. title .. ': ' .. (#labels > 0 and table.concat(labels, ', ') or '-') .. ' (' .. display .. ')'
    rows.files, rows.capped = files, capped
    return rows
end

-- The file/symbol set: everything this query already found, grouped by file,
-- with declaration lines and the reason each symbol is here. Source blocks are
-- cut by the byte budget; this list survives so the next query can be aimed.
-- Reuses the query's own results only; it never expands the graph or reads
-- source. Rows share the byte budget one at a time, so a large first file
-- cannot hide the others.
local function file_symbol_set(G, found, budget)
    local entries, groups, order, total = {}, {}, {}, 0
    local function group(f)
        local g = groups[f]
        if not g then
            g = { ids = {},
                header = text.valid(G.files[f].path) .. (found.named[f] and ' - named file (top-level outline)' or '') }
            groups[f] = g; order[#order + 1] = f
        end
        return g
    end
    local function note(id, reason)
        local entry = entries[id]
        if not entry then
            entry = { reasons = {} }; entries[id] = entry; total = total + 1
            local ids = group(G.node_file[id]).ids
            ids[#ids + 1] = id
        end
        for _, known in ipairs(entry.reasons) do if known == reason then return end end
        if #entry.reasons < 3 then entry.reasons[#entry.reasons + 1] = reason end
    end
    local function qualified(id) return G.nodes[id].qualified end

    for _, id in ipairs(found.seeds) do note(id, 'starting symbol') end
    for _, path in ipairs(found.paths) do
        local ids = path.ids
        local reason = (path.special and 'on a relationship path' or 'on a call path')
            .. ' from ' .. G.nodes[ids[1]].name .. ' to ' .. G.nodes[ids[#ids]].name
        for n = 1, #ids do
            if not found.is_seed[ids[n]] then note(ids[n], reason) end
        end
    end
    for _, id in ipairs(found.seeds) do
        local n = found.neighbors[id]
        -- Seed-to-seed relations are already stated by the path section.
        for _, edge in ipairs(n.incoming) do
            if not found.is_seed[edge.id] then
                note(edge.id, edge.tag and ('incoming [' .. edge.tag .. '] of ' .. qualified(id)) or ('caller of ' .. qualified(id)))
            end
        end
        for _, edge in ipairs(n.outgoing) do
            if not found.is_seed[edge.id] then
                note(edge.id, edge.tag and ('outgoing [' .. edge.tag .. '] of ' .. qualified(id)) or ('callee of ' .. qualified(id)))
            end
        end
    end
    for _, hop in ipairs(found.context) do
        -- Same-file callees are already named by the neighbor scan; keep the
        -- context reason only for one that the capped neighbor list missed.
        if not entries[hop.dst] then
            local role = hop.tag and ('outgoing [' .. hop.tag .. '] of ') or 'same-file callee of '
            note(hop.dst, role .. qualified(hop.seed))
        end
    end
    for _, entry in ipairs(found.breakpoints) do
        if entry.status == 'unresolved' then
            local site = string.format('%s:%d', G.files[G.node_file[entry.source]].path, entry.line or 0)
            for _, id in ipairs(entry.path) do
                if not entries[id] then note(id, 'on a path that stops at an unresolved call at ' .. site) end
            end
        end
    end
    for _, candidate_group in ipairs(found.candidates) do
        local reason = string.format('unconfirmed candidate for %s (unresolved at %s:%d)',
            candidate_group.call, candidate_group.path, candidate_group.line)
        for _, candidate in ipairs(candidate_group.candidates) do note(candidate.id, reason) end
    end
    local limits, others, others_extra = {}, 0, 0
    for i, c in ipairs(found.ranked) do
        if i % 128 == 0 then control.check() end
        if not found.is_seed[c.id] and not entries[c.id] then
            if others < M.SET_OTHER_CAP then
                others = others + 1
                note(c.id, 'other query match (not a starting symbol)')
            else others_extra = others_extra + 1 end
        end
    end
    if others_extra > 0 then
        limits[#limits + 1] = string.format('other query matches capped at %d (%d more)', M.SET_OTHER_CAP, others_extra)
    end
    for _, limit in ipairs(found.limits) do limits[#limits + 1] = limit end
    for _, f in ipairs(found.named_files) do group(f) end

    local header = '\n## Files and symbols (declaration line, symbol, why each is here)'
    local limit_line = #limits > 0 and ('Limits: ' .. table.concat(limits, '; ') .. '.') or ''
    -- Reserve both omission counts before allocating any file headers.
    local reserve = string.format('Limits: %d of %d files listed; %d of %d symbols listed.',
        #order, #order, total, total)
    local allowance = budget - #header - #limit_line - #reserve - 2
    local rendered, listed = {}, 0
    for _, f in ipairs(order) do rendered[f] = {} end
    local function include_named_files()
        for _, f in ipairs(found.named_files) do
            local g = groups[f]
            if not g.included and #g.header + 1 <= allowance then
                allowance = allowance - #g.header - 1
                g.included = true
            end
        end
    end
    -- Select in discovery order so earlier declarations cannot displace seeds.
    local progress, seeds_only = true, true
    while progress or seeds_only do
        if not progress then
            include_named_files()
            seeds_only = false
        end
        progress = false
        for _, f in ipairs(order) do
            local g, rows = groups[f], rendered[f]
            local id = g.ids[g.next or 1]
            if id and (not seeds_only or found.is_seed[id]) then
                control.check()
                g.next = (g.next or 1) + 1
                progress = true
                local node = G.nodes[id]
                local row = text.valid(string.format('  %d %s %s - %s', node.line, node.kind, node.qualified,
                    table.concat(entries[id].reasons, '; ')))
                local cost = #row + 1 + (g.included and 0 or #g.header + 1)
                if cost <= allowance then
                    allowance = allowance - cost
                    g.included = true
                    rows[#rows + 1] = { id = id, text = row }
                    listed = listed + 1
                end
            end
        end
    end
    local lines, refs, size = { header }, {}, #header + 1
    for _, f in ipairs(order) do
        local g, rows = groups[f], rendered[f]
        if g.included then
            refs[#refs + 1] = { at = size, files = { f } }
            lines[#lines + 1] = g.header; size = size + #g.header + 1
            table.sort(rows, function(a, b)
                local left, right = G.nodes[a.id].line, G.nodes[b.id].line
                if left ~= right then return left < right end
                return graph.before(G, a.id, b.id)
            end)
            for _, row in ipairs(rows) do
                lines[#lines + 1] = row.text
                size = size + #row.text + 1
            end
        end
    end
    if #refs < #order then limits[#limits + 1] = string.format('%d of %d files listed', #refs, #order) end
    if listed < total then limits[#limits + 1] = string.format('%d of %d symbols listed', listed, total) end
    if #limits > 0 then lines[#lines + 1] = 'Limits: ' .. table.concat(limits, '; ') .. '.' end
    return { lines = lines, refs = refs, listed = listed, total = total, limits = limits, files = #order,
        limited = #refs < #order or listed < total or others_extra > 0 }
end

local function run(G, idx, query, opts)
    control.check()
    opts = opts or {}
    local budget = M.validate(query, opts)
    local query_opts = {}
    for key, value in pairs(opts) do query_opts[key] = value end
    query_opts.explain = true
    local ranking = require('codeoutline.query.search_ranking').policy(G.root or idx.root)
    G = graph.query(G, query_opts)
    G.stats.ranking = ranking.stats
    file_cache, source_cache = {}, {}
    local filters = require('codeoutline.query.query_filters').parse(query)
    local ranked, named_files = find_seeds(G, filters.text, filters, ranking)
    local bm25
    if #ranked == 0 and #named_files == 0 and filters.text ~= '' and opts.bm25_fallback then
        ranked, bm25 = bm25_seeds(G, idx, filters, opts.bm25_fallback, opts.bm25_match)
    end

    -- Seeds: top-ranked, but at most 3 definitions per name so one generic
    -- name can't crowd out the others the query mentions.
    -- A prototype only earns a seed slot when its name has no definition
    -- among the matches (the definition's source is what the caller wants).
    local defined = {}
    for _, c in ipairs(ranked) do
        local node = G.nodes[c.id]
        if node.kind ~= 'prototype' and not node.decl then defined[node.name] = true end
    end
    local seeds, per_name, seed_selection_limited = {}, {}, false
    for _, c in ipairs(ranked) do
        local node = G.nodes[c.id]
        local name = node.name
        if not ((node.kind == 'prototype' or node.decl) and defined[name]) then
            per_name[name] = (per_name[name] or 0) + 1
            if per_name[name] <= 3 and #seeds < M.MAX_SEEDS then seeds[#seeds + 1] = c.id
            else seed_selection_limited = true end
        end
    end
    local is_seed = {}
    for _, id in ipairs(seeds) do is_seed[id] = true end

    -- Spine: nodes on call paths between seeds.
    local flows, spine, on_spine, flow_edges, flow_files, non_call_paths = {}, {}, {}, {}, {}, false
    local paths = {}
    local reports = require('codeoutline.query.query_report')
    local searches, missed, connected = {}, {}, {}
    local path_limited = false
    for _, a in ipairs(seeds) do
        for _, b in ipairs(seeds) do
            if a ~= b then
                local prefixes = not missed[a] and {} or nil
                local p, limited, prev, expansion_limited, hops, via = path_between(G, a, b, M.PATH_DEPTH, prefixes)
                path_limited = path_limited or limited or false
                if p then
                    connected[a] = connected[a] or {}
                    connected[a][b] = true
                    local names, files, special = {}, {}, false
                    for n, id in ipairs(p) do
                        if n > 1 then
                            local kind = edge_label(hops[n - 1].kind)
                            names[#names + 1] = kind and (' -[' .. kind .. ']-> ') or ' -> '
                            non_call_paths = non_call_paths or kind ~= nil
                            special = special or kind ~= nil
                        end
                        names[#names + 1] = G.nodes[id].name; files[#files + 1] = G.node_file[id]
                        if not is_seed[id] and not on_spine[id] then
                            on_spine[id] = true
                            spine[#spine + 1] = id
                        end
                    end
                    flows[#flows + 1] = table.concat(names)
                    flow_edges[#flows], flow_files[#flows] = hops, files
                    paths[#paths + 1] = { ids = p, special = special }
                else
                    if not missed[a] then
                        for i, id in ipairs(prefixes) do
                            prefixes[i] = reports.prefix(prev, a, via, id)
                        end
                        missed[a] = { root = a, targets = {}, limited = limited, incomplete = expansion_limited,
                            prefixes = prefixes,
                            sites = reports.capture_paths(G.report, prev, a, via) }
                        searches[#searches + 1] = missed[a]
                    end
                    missed[a].targets[#missed[a].targets + 1] = b
                end
            end
        end
    end

    local parts, dependencies, used, omitted = {}, {}, 0, false
    local function emit(s, refs)
        s = text.valid(s)
        parts[#parts + 1] = s
        dependencies[#parts] = refs or {}
        used = used + #s + 1
    end
    local function prepend(s)
        table.insert(parts, 1, s); table.insert(dependencies, 1, {})
    end
    local function location_refs(files) return { { at = 0, files = files } } end
    local function emit_limited(s, limit, cut, refs)
        local block, _, kept = text.limit(s, limit, cut)
        local visible = {}
        for _, ref in ipairs(refs or {}) do if ref.at < kept then visible[#visible + 1] = ref end end
        emit(block, visible)
    end
    local shown, files_shown, file_order = {}, {}, {}

    if #seeds == 0 and #named_files == 0 then
        local message, truncated = text.limit(
            'No symbols matched. Name functions, classes, or files (e.g. "xtimer_poll", "Session.save", "xpoll.c").', budget)
        return message, {seeds = {}, bm25 = bm25, truncated = truncated}
    end

    -- Section 1: summary + flows.
    local nfiles = {}
    for _, id in ipairs(seeds) do nfiles[G.node_file[id]] = true end
    for _, id in ipairs(spine) do nfiles[G.node_file[id]] = true end
    for _, f in ipairs(named_files) do nfiles[f] = true end
    local nf = 0
    for _ in pairs(nfiles) do nf = nf + 1 end
    emit(string.format('Matched %d symbols in %d files, %d more on %s between them; short ones bring %s. Source blocks are verbatim with line numbers; treat them as already Read. Outlines are generated declaration summaries, not source bodies.',
        #seeds, nf, #spine, non_call_paths and 'relationship paths' or 'call paths', non_call_paths and 'related functions' or 'their callees'))
    if bm25 then emit('No symbols matched the original lookup. BM25 fallback matched functions by keywords.') end
    if #named_files > 0 then emit(string.format('Explicitly named files: %d (top-level outlines).', #named_files)) end
    -- The file/symbol set is assembled once every query result exists and then
    -- inserted here, ahead of the paths.
    local set_slot = #parts + 1
    if #flows > 0 then
        emit(non_call_paths and '\n## Relationship paths' or '\n## Call paths')
        if non_call_paths then emit('ref retains a function value; implementation, event and callback hops are static possibilities, not proof of execution.') end
        for i = 1, math.min(#flows, M.LIST_CAP) do emit('  ' .. flows[i], location_refs(flow_files[i])) end
    end

    -- Section 2: source, grouped by file in first-appearance order.
    local order = {}
    for _, id in ipairs(seeds) do order[#order + 1] = { id = id, full = M.SEED_FULL_LINES } end
    for _, id in ipairs(spine) do order[#order + 1] = { id = id, full = M.SPINE_FULL_LINES } end
    -- One hop of context: a short named function is usually a wrapper, and
    -- the code the caller actually wants is what it calls. Same-file callees
    -- of short seeds ride along (budget permitting) so no follow-up is needed.
    local in_order = {}
    for _, item in ipairs(order) do in_order[item.id] = true end
    local context = {}
    for _, id in ipairs(seeds) do
        local node = G.nodes[id]
        if node.end_line - node.line < M.CONTEXT_SEED_LINES then
            local added = 0
            local out = G.out[id] or {}
            for i = 1, #out, graph.EDGE do
                if added >= M.CONTEXT_PER_SEED then break end
                local dst = out[i]
                local k = G.nodes[dst].kind
                if not in_order[dst] and G.node_file[dst] == G.node_file[id] and (k == 'function' or k == 'method') then
                    in_order[dst] = true
                    order[#order + 1] = { id = dst, full = M.SPINE_FULL_LINES }
                    context[#context + 1] = { dst = dst, seed = id, tag = edge_label(out[i + 2]) }
                    added = added + 1
                end
            end
        end
    end
    local by_file, pointers = {}, {}
    for _, item in ipairs(order) do
        local f = G.node_file[item.id]
        if not by_file[f] then by_file[f] = {}; file_order[#file_order + 1] = f end
        table.insert(by_file[f], item)
    end
    -- Files named directly: an outline of their top-level symbols.
    for _, f in ipairs(named_files) do
        if not by_file[f] then by_file[f] = {}; file_order[#file_order + 1] = f end
        by_file[f].outline = true
    end

    if G.load_incoming then G:load_incoming(seeds) end
    -- Neighbors below already require these scans. Run them before diagnostics,
    -- including for long seeds that did not take the short-wrapper context path.
    for _, id in ipairs(seeds) do local _ = G.out[id] end
    if #seeds == 1 then
        searches[1] = { root = seeds[1], targets = {}, single = true,
            sites = reports.capture_paths(G.report, { [seeds[1]] = seeds[1] }, seeds[1]) }
    end
    local dynamic, possible = {}, {}
    local function computed_calls(id)
        local f = G.node_file[id]
        local rec = G.files[f]
        if rec.language ~= 'lua' then return end
        if possible[f] == nil then
            local source = checked_source(idx, rec.path)
            -- A computed call needs an argument list after the closing bracket.
            -- Leave intervening Lua comments to the tokenizer.
            local close = source:find(']', 1, true)
            local candidate = close and (source:find(']%s*%(', close) or source:find(']%s*%-%-', close))
            possible[f] = candidate and source or false
        end
        if possible[f] then return G:computed_calls(id, possible[f]) end
    end
    local computed_limited, display_limited = false, false
    for _, ids in ipairs({ seeds, spine }) do
        for _, id in ipairs(ids) do
            local sites = computed_calls(id) or {}
            if sites.truncated then computed_limited = true end
            for _, site in ipairs(sites) do
                if not site.registry then
                    if #dynamic >= reports.MAX_PATH_BREAKPOINTS then
                        display_limited = true
                        break
                    end
                    dynamic[#dynamic + 1] = { status = 'unresolved', from = id, source = id, path = { id },
                        line = site.line, call = site.expression, reason = 'dynamic member call' }
                end
            end
        end
    end
    -- Inspect only expanded Lua prefixes of disconnected pairs. Share reads
    -- across roots and bound extra work independently of the BFS frontier.
    local prefix_files, prefix_bytes, inspected = 0, 0, {}
    local function inspect_prefixes(search)
        if search.prefixes.limited then computed_limited = true end
        for _, prefix in ipairs(search.prefixes) do
            control.check()
            local id = prefix.path[#prefix.path]
            if not is_seed[id] and not on_spine[id] and not inspected[id] then
                local f = G.node_file[id]
                local size = G.files[f].size or 0
                if possible[f] == nil then
                    if prefix_files >= 8 or prefix_bytes + size > 524288 then
                        computed_limited = true
                        goto next_prefix
                    end
                    prefix_files = prefix_files + 1
                    prefix_bytes = prefix_bytes + size
                end
                inspected[id] = computed_calls(id) or {}
                if inspected[id].truncated then computed_limited = true end
            end
            for _, site in ipairs(inspected[id] or {}) do
                if not site.registry then
                    search.sites[#search.sites + 1] = { path = prefix.path, hops = prefix.hops,
                        evidence = { source = id, line = site.line, call = site.expression, reason = 'dynamic member call' } }
                end
            end
            ::next_prefix::
        end
    end
    local breakpoints = reports.path_breakpoints(G.report, G, searches, connected, inspect_prefixes)
    if display_limited then breakpoints.truncated = true end
    if computed_limited then
        G.stats.resolution.counts_limited = true
        breakpoints.truncated = true
    end
    if #dynamic > 0 then
        for _, entry in ipairs(breakpoints.entries) do
            if #dynamic >= reports.MAX_PATH_BREAKPOINTS then breakpoints.truncated = true; break end
            dynamic[#dynamic + 1] = entry
        end
        breakpoints.entries = dynamic
    end
    local candidates = G:definition_candidates()
    G.stats.definition_candidates = candidates.stats

    -- One scan per seed feeds both the neighbor section and the file/symbol set.
    local neighbors, neighbor_capped, named = {}, false, {}
    for _, id in ipairs(seeds) do
        local incoming = neighbor_list(G, G.inn[id] or {}, true)
        local outgoing = neighbor_list(G, G.out[id] or {}, false)
        neighbors[id] = { incoming = incoming, outgoing = outgoing }
        neighbor_capped = neighbor_capped or incoming.capped or outgoing.capped
    end
    for _, f in ipairs(named_files) do named[f] = true end

    -- The file/symbol set: which files and symbols this query found, why each
    -- is here, and which limits bound the set. It takes a bounded share of the
    -- budget before source blocks, and never reads or expands anything itself.
    local set_limits, set_capped = {}, false
    local function cap(note)
        set_limits[#set_limits + 1] = note; set_capped = true
    end
    if filters.seed_limit_reached then cap('seed candidates stopped at 512') end
    if seed_selection_limited then cap('starting symbols capped at 8 and 3 per name') end
    if path_limited then cap('path search stopped at its depth/frontier limit') end
    if neighbor_capped then cap('callers/callees capped at 10 per starting symbol') end
    if candidates.truncated then cap('unconfirmed candidates limited') end
    -- Not a cap: incomplete analysis can hide symbols the set cannot name.
    if G.incomplete then set_limits[#set_limits + 1] = 'some relationships are incomplete' end
    local set = file_symbol_set(G, { seeds = seeds, is_seed = is_seed, paths = paths, context = context,
        neighbors = neighbors, breakpoints = breakpoints.entries, candidates = candidates.entries,
        ranked = ranked, named_files = named_files, named = named, limits = set_limits },
        math.min(M.SET_MAX_BYTES, math.floor(budget / 5)))
    local set_note
    if #set.refs > 0 then
        local block = table.concat(set.lines, '\n')
        table.insert(parts, set_slot, block); table.insert(dependencies, set_slot, set.refs)
        used = used + #block + 1
        if set.listed < set.total then
            set_note = string.format('File/symbol set limited by the output budget: %d of %d listed.', set.listed, set.total)
        end
    else
        set_note = 'File/symbol set omitted by the output budget; raise the budget to list it.'
    end

    -- Build output as a transaction. Check rendered locations before returning;
    -- an encoding repair aborts immediately and retries with fresh node IDs.
    local evidence_text, evidence_refs = reports.render(G.report, G)
    local evidence_budget = math.min(4096, math.floor(budget / 4))
    local breakpoint_text, breakpoint_refs = reports.render_breakpoints(breakpoints, G)
    local breakpoint_budget = breakpoint_text and math.floor(evidence_budget / 2) or 0
    evidence_budget = evidence_budget - breakpoint_budget
    local breakpoint_cut = breakpoints.truncated or (breakpoint_text and #breakpoint_text > breakpoint_budget) or false
    if breakpoint_budget >= 256 then emit_limited(breakpoint_text, breakpoint_budget, breakpoints.truncated, breakpoint_refs)
    elseif breakpoint_text then breakpoint_cut = true end
    omitted = omitted or breakpoint_cut
    local evidence_cut = #evidence_text > evidence_budget
    if evidence_budget >= 256 then
        emit_limited(evidence_text, evidence_budget, G.report.truncated, evidence_refs)
    else evidence_cut = #G.report.entries > 0 end
    omitted = omitted or evidence_cut or G.report.truncated or #flows > M.LIST_CAP

    local candidate_budget = math.min(3072, math.floor(budget / 5))
    local candidate_block, candidate_refs
    if candidate_budget >= 256 then candidate_block, candidate_refs = candidate_text(G, idx, candidates, in_order) end
    local candidate_cut = candidate_block and (#candidate_block > candidate_budget or candidates.truncated) or candidates.truncated
    if candidate_block then emit_limited(candidate_block, candidate_budget, candidates.truncated, candidate_refs)
    elseif #candidates.entries > 0 then candidate_cut = true end
    omitted = omitted or candidate_cut

    local focus = {}
    for _, entry in ipairs(breakpoints.entries) do
        if entry.reason == 'dynamic member call' or entry.reason == 'dynamic registry key' then
            focus[entry.source] = focus[entry.source] or {}
            table.insert(focus[entry.source], entry.line)
        end
    end
    for _, hops in ipairs(flow_edges) do
        for _, hop in ipairs(hops) do
            focus[hop.source] = focus[hop.source] or {}
            focus[hop.source][#focus[hop.source] + 1] = hop.line
        end
    end
    local reserve = #order > 0 and math.floor(budget * 0.15) or 128
    -- Share outline space a row at a time, so a large first file cannot hide
    -- the others. Mixed queries also keep space for the requested source bodies.
    local outline_budget = math.max(0, budget - reserve - used)
    if #order > 0 then outline_budget = math.floor(outline_budget / 2) end
    local outlines, outline_order, outline_bytes = {}, {}, 0
    local outline_hint = 'Outline entries omitted; refine path:/name: filters to inspect specific declarations.'
    local function outline_status(count, total)
        return string.format('Shown %d/%d top-level declarations.', count, total)
    end
    for _, f in ipairs(file_order) do
        if by_file[f].outline then
            local rec, nodes = G.files[f], {}
            for _, node in ipairs(rec.nodes) do
                if not node.parent and node.kind ~= 'macro' and require('codeoutline.query.query_filters').node(filters, rec, node) then
                    nodes[#nodes + 1] = node
                end
            end
            local header = '\n## ' .. rec.path .. ' (outline)\n'
            local overhead = #header + #outline_status(#nodes, #nodes) + #outline_hint + 3
            if overhead <= outline_budget then
                checked_source(idx, rec.path)
                outlines[f] = { nodes = nodes, rows = {}, header = header }
                outline_order[#outline_order + 1] = f
                outline_budget = outline_budget - overhead
            else omitted = true end
        end
    end
    local progress = true
    while progress do
        progress = false
        for _, f in ipairs(outline_order) do
            local outline = outlines[f]
            local node = outline.nodes[#outline.rows + 1]
            if node and not outline.full then
                control.check()
                local row = text.valid(string.format('%d\t%s %s', node.line, node.kind,
                    require('codeoutline.query.navigation').detail(G, f, node).sig or node.name))
                if #outline.rows < 1024 and #row + 1 <= outline_budget then
                    outline.rows[#outline.rows + 1] = row
                    outline_budget = outline_budget - #row - 1
                    progress = true
                else outline.full = true end
            end
        end
    end
    for _, f in ipairs(outline_order) do
        local outline = outlines[f]
        local cut = #outline.rows < #outline.nodes
        outline.block = outline.header .. outline_status(#outline.rows, #outline.nodes)
            .. (#outline.rows > 0 and '\n' .. table.concat(outline.rows, '\n') or '')
            .. (cut and '\n' .. outline_hint or '')
        omitted = omitted or cut
        outline_bytes = outline_bytes + #outline.block + 1
    end
    for _, f in ipairs(file_order) do
        local rec = G.files[f]
        local header = '\n## ' .. rec.path
        local items = by_file[f]
        table.sort(items, function(a, b) return G.nodes[a.id].line < G.nodes[b.id].line end)
        local wrote_header = false
        if outlines[f] then
            local block = outlines[f].block
            outline_bytes = outline_bytes - #block - 1
            emit(block, location_refs({ f })); wrote_header = true
        end
        for _, item in ipairs(items) do
            if not shown[item.id] and used + #header + 16 < budget - reserve - outline_bytes then
                local block, source_cut = node_block(G, idx, item.id, item.full, focus[item.id])
                omitted = omitted or source_cut
                local need = #block + (wrote_header and 0 or #header + 1) + 1
                if used + need < budget - reserve - outline_bytes then
                    if not wrote_header then emit(header, location_refs({ f })); wrote_header = true end
                    emit(block, location_refs({ f }))
                    shown[item.id] = true
                    files_shown[f] = true
                else
                    pointers[#pointers + 1] = item.id
                end
            elseif not shown[item.id] then pointers[#pointers + 1] = item.id
            end
        end
    end

    -- Section 3: neighbors of the named symbols.
    omitted = omitted or neighbor_capped
    local started = false
    for _, id in ipairs(seeds) do
        local n = neighbors[id]
        if #n.incoming > 0 or #n.outgoing > 0 then
            if not started then emit('\n## Callers / callees'); started = true end
            emit(G.nodes[id].qualified .. ':', location_refs({ G.node_file[id] }))
            emit(n.incoming.summary)
            emit(n.outgoing.summary)
            emit(n.incoming.line, location_refs(n.incoming.files))
            emit(n.outgoing.line, location_refs(n.outgoing.files))
        end
    end

    -- Section 4: pointers for everything that matched but was not shown.
    local more = {}
    for _, id in ipairs(pointers) do if #more < 15 then more[#more + 1] = id end end
    local extra = 0
    for _, c in ipairs(ranked) do
        if not shown[c.id] and not is_seed[c.id] then
            extra = extra + 1
            if #more < 15 then more[#more + 1] = c.id end
        end
    end
    if #more > 0 then
        emit('\n## Not shown (explore these by name for their source)')
        for _, id in ipairs(more) do emit('  ' .. label(G, id), location_refs({ G.node_file[id] })) end
        if extra + #pointers > #more then emit(string.format('  ... %d more', extra + #pointers - #more)) end
    end

    if G.incomplete then
        local reasons = require('codeoutline.query.coverage').relations({ relationships_incomplete = true, query_stats = G.stats })
        prepend('Relationships incomplete: ' .. table.concat(reasons, ', ') .. '.')
    end
    if path_limited then
        prepend('Call-path search reached its depth/frontier limit; no path found is not proof of no runtime connection.')
    end
    if evidence_cut or G.report.truncated then
        prepend('Relationship explanations omitted due to evidence/output limits.')
    end
    if breakpoint_cut then
        prepend('Call-path breakpoint explanations omitted due to site/evidence/output limits.')
    end
    if filters.seed_limit_reached then prepend('Seed selection stopped after 512 matching candidates; narrow the query filters.') end
    if seed_selection_limited then prepend('Starting-symbol selection limited to eight symbols and three definitions per name; refine name/path filters for other matches.') end
    if candidate_cut then prepend('Unconfirmed definition candidates were limited or omitted; they are not call edges.') end
    if set_note then prepend(set_note) end
    local result, truncated, kept = text.limit(table.concat(parts, '\n'), budget, omitted or #pointers > 0)
    -- Validate locations retained by section budgets and the final byte cut.
    -- Encoding repair aborts this transaction before any text is returned.
    local selected, offset = {}, 0
    for i, part in ipairs(parts) do
        if offset >= kept then break end
        for _, ref in ipairs(dependencies[i]) do
            if offset + ref.at < kept then for _, f in ipairs(ref.files) do selected[f] = true end end
        end
        offset = offset + #part + 1
    end
    for f in pairs(selected) do checked_source(idx, G.files[f].path) end
    local source_files = 0; for _ in pairs(source_cache) do source_files = source_files + 1 end
    G.stats.sources = { files = source_files }
    return result, { seeds = seeds, spine = spine, shown = shown, flows = flows, flow_edges = flow_edges, truncated = truncated,
        relationships_incomplete = G.incomplete or false, query_stats = G.stats,
        seed_limit_reached = filters.seed_limit_reached or false,
        seed_selection_limited = seed_selection_limited,
        evidence = G.report.entries, evidence_truncated = evidence_cut or G.report.truncated,
        unresolved_candidates = candidates.entries, unresolved_candidates_truncated = candidate_cut or false,
        path_search_limited = path_limited, evidence_scope = G.report.scope,
        path_breakpoints = breakpoints.entries, path_breakpoints_truncated = breakpoint_cut, bm25 = bm25,
        symbol_set = { files = set.files, listed_files = #set.refs, symbols = set.total, listed = set.listed,
            limits = set.limits, omitted = #set.refs == 0 },
        symbol_set_limited = set.limited or set_capped }
end

function M.run(...)
    local ok, output, info = pcall(run, ...)
    if not ok and output == encoding_retry then return nil, { encoding_retry = true } end
    if not ok then error(output, 0) end
    return output, info
end

return M
