import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, mkdir, writeFile, readFile, realpath, symlink, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { defaultRuntime, root } from './helpers.js';

const frame = (message) => {
    const body = Buffer.from(JSON.stringify({ jsonrpc: '2.0', ...message }));
    return Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`), body]);
};

async function start(t, { isolatedCache = false, traceGC = false } = {}) {
    // Exercise the tilde found in Windows CI's RUNNER~1 temporary directory.
    const temp = await mkdtemp(join(tmpdir(), 'codeoutline-lsp~-'));
    const project = join(temp, 'workspace');
    const cache = join(temp, 'index');
    await mkdir(project);
    await writeFile(join(project, 'sample.lua'), 'function saved() end\n');
    const child = spawn(defaultRuntime, [join(root, 'scripts/codeoutline/command.lua'),
        'LOG_STDERR=1', 'LOG_FILE=0', 'lsp', '--stdio'], { cwd: tmpdir(), windowsHide: true,
        stdio: ['pipe', 'pipe', 'pipe'], env: { ...process.env, CODEOUTLINE_AUTO_UPDATE: '1',
            ...(isolatedCache && { CODEOUTLINE_MEMORY_CACHE: cache }),
            ...(traceGC && { CODEOUTLINE_LSP_MEMORY_TRACE: cache + '.trace',
                CODEOUTLINE_LSP_GC_EVERY: '1', CODEOUTLINE_LSP_GC_DELAY_MS: '1' }) } });
    const pending = new Map(), notifications = [];
    let buffer = Buffer.alloc(0), nextId = 0, logs = '', failure;
    child.stderr.on('data', (chunk) => { logs += chunk; });
    const fail = (error) => {
        failure = error;
        for (const job of pending.values()) { clearTimeout(job.timer); job.reject(error); }
        pending.clear();
    };
    child.on('error', fail);
    child.on('exit', (code) => {
        if (pending.size) fail(new Error(`LSP exited ${code}: ${logs}`));
    });
    child.stdout.on('data', (chunk) => {
        buffer = Buffer.concat([buffer, chunk]);
        try {
            while (buffer.length) {
                const stop = buffer.indexOf('\r\n\r\n');
                if (stop < 0) return;
                const header = buffer.subarray(0, stop).toString('ascii');
                const match = /^Content-Length: (\d+)$/i.exec(header);
                assert.ok(match, `stdout contains a non-LSP header: ${header}`);
                const length = Number(match[1]);
                if (buffer.length < stop + 4 + length) return;
                const msg = JSON.parse(buffer.subarray(stop + 4, stop + 4 + length).toString('utf8'));
                buffer = buffer.subarray(stop + 4 + length);
                const job = pending.get(msg.id);
                if (msg.method === 'window/workDoneProgress/create') {
                    child.stdin.write(frame({ id: msg.id, result: null }));
                } else if (msg.method) notifications.push(msg);
                if (job && !msg.method) {
                    clearTimeout(job.timer); pending.delete(msg.id);
                    job.resolve(msg);
                }
            }
        } catch (error) { fail(error); }
    });
    const response = (id) => new Promise((resolve, reject) => {
        if (failure) { reject(failure); return; }
        const timer = setTimeout(() => { pending.delete(id); reject(new Error(`LSP request ${id} timed out: ${logs}`)); }, 10000);
        pending.set(id, { resolve, reject, timer });
    });
    const notify = (method, params = {}) => child.stdin.write(frame({ method, params }));
    const rawRequest = (method, params = {}) => {
        const id = ++nextId, promise = response(id);
        child.stdin.write(frame({ id, method, params }));
        return promise;
    };
    const request = async (method, params = {}) => {
        const msg = await rawRequest(method, params);
        assert.equal(msg.error, undefined, JSON.stringify(msg.error));
        return msg.result;
    };
    t.after(async () => {
        if (child.exitCode === null) {
            const exit = once(child, 'exit');
            const timer = setTimeout(() => child.kill(), 2000);
            try {
                await request('shutdown'); notify('exit'); await exit;
            } catch { child.kill(); await exit; }
            clearTimeout(timer);
        }
        await rm(temp, { recursive: true, force: true });
    });
    return { child, project, cache, request, rawRequest, notify, response,
        notifications, id: () => ++nextId, logs: () => logs };
}

const initialize = async (client, folders) => {
    const result = await client.request('initialize', { processId: process.pid,
        workspaceFolders: folders.map((path) => ({ uri: pathToFileURL(path).href, name: 'workspace' })),
        capabilities: { window: { workDoneProgress: true },
            textDocument: { documentSymbol: { hierarchicalDocumentSymbolSupport: true } } } });
    assert.equal(result.serverInfo.name, 'codeoutline');
    assert.equal(result.capabilities.positionEncoding, 'utf-16');
    assert.equal(result.capabilities.textDocumentSync.change, 1);
    for (const name of ['definitionProvider', 'hoverProvider', 'referencesProvider', 'callHierarchyProvider']) {
        assert.equal(result.capabilities[name], true, name);
    }
    assert.deepEqual(result.capabilities.completionProvider.triggerCharacters, ['.', ':', '>']);
    assert.deepEqual(result.capabilities.signatureHelpProvider.triggerCharacters, ['(', ',']);
    client.notify('initialized');
};

const indexed = async (client) => {
    const deadline = Date.now() + 10000;
    while (!client.notifications.some((msg) => msg.params?.value?.kind === 'end') && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.ok(client.notifications.some((msg) => msg.params?.value?.kind === 'end'), client.logs());
};

test('LSP follows an annotated Lua parameter field through a local alias and base class', async (t) => {
    const client = await start(t);
    const caller = join(client.project, 'caller.lua');
    const base = join(client.project, 'Remote.lua');
    const target = join(client.project, 'extension.lua');
    const source = [
        '---@class Request', '---@field client Remote', '---@param req Request',
        'function handle(req)', '    local client = req.client', '    client:refresh()', 'end',
    ];
    await writeFile(caller, source.join('\n'));
    await writeFile(base, '---@class Remote:Client\nlocal Remote = {}\nreturn Remote\n');
    await writeFile(target, 'local Client = require "Client"\nfunction Client:refresh() end\n');
    await writeFile(join(client.project, 'other.lua'), 'function Other:refresh() end\n');
    await initialize(client, [client.project]);
    await indexed(client);
    const lookup = () => client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(caller).href }, position: { line: 5, character: 12 },
    });
    const hits = await lookup();
    assert.deepEqual(hits.map((hit) => [fileURLToPath(hit.uri), hit.range.start.line]), [[target, 1]]);
    client.notify('textDocument/didOpen', { textDocument: {
        uri: pathToFileURL(base).href, languageId: 'lua', version: 1, text: '---@class Remote\nlocal Remote = {}\n',
    } });
    assert.deepEqual(await lookup(), []);
});

test('LSP recognizes local static methods and qualified publish calls across languages', async (t) => {
    const client = await start(t, { isolatedCache: true });
    const files = {
        'caller.ts': ['class Controller { static execute() {} }', 'Controller.execute();', "bus.publish('ts_topic');"],
        'receiver.ts': ['function handle(topic: string) {', "    if (topic === 'ts_topic') return;", "    bus.subscribe('ts_topic');", '}'],
        'caller.py': ["bus.publish('py_topic')", "log.send('py_topic')"],
        'receiver.py': ['def handle(topic):', "    if topic == 'py_topic': return", "    subscribe('py_topic')"],
    };
    for (const [name, lines] of Object.entries(files)) await writeFile(join(client.project, name), lines.join('\n'));
    await initialize(client, [client.project]);
    await indexed(client);
    const lookup = async (name, line, token) => {
        const hits = await client.request('textDocument/definition', {
            textDocument: { uri: pathToFileURL(join(client.project, name)).href },
            position: { line, character: files[name][line].indexOf(token) },
        });
        return hits.map((hit) => [fileURLToPath(hit.uri), hit.range.start.line]);
    };
    assert.deepEqual(await lookup('caller.ts', 1, 'execute'), [[join(client.project, 'caller.ts'), 0]]);
    for (const [ext, line] of [['ts', 2], ['py', 0]]) {
        const receiver = join(client.project, 'receiver.' + ext);
        const deadline = Date.now() + 7500;
        let hits = [];
        while (!hits.length && Date.now() < deadline) {
            hits = await lookup('caller.' + ext, line, ext + '_topic');
            if (!hits.length) await new Promise((resolve) => setTimeout(resolve, 30));
        }
        assert.deepEqual(hits, [[receiver, 1], [receiver, 2]], client.logs());
    }
    assert.deepEqual(await lookup('caller.py', 1, 'py_topic'), await lookup('caller.py', 0, 'py_topic'));
});

test('LSP Lua calls respect parameter shadowing and genuine recursion', async (t) => {
    const client = await start(t);
    const source = [
        'function result() end',
        'local function run(result) result() end',
        'local function again(again) again() end',
        'local function recurse() recurse() end',
    ];
    const path = join(client.project, 'shadow.lua');
    await writeFile(path, source.join('\n'));
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(path).href;
    for (const [line, name] of [[1, 'result'], [2, 'again'], [3, 'recurse']]) {
        const definition = await client.request('textDocument/definition', {
            textDocument: { uri }, position: { line, character: source[line].lastIndexOf(`${name}()`) + 1 },
        });
        const character = line === 3 ? source[line].indexOf(name) : source[line].indexOf(`(${name})`) + 1;
        assert.equal(definition.length, 1);
        assert.equal(fileURLToPath(definition[0].uri), path);
        assert.deepEqual(definition[0].range, {
            start: { line, character }, end: { line, character: character + name.length },
        });
    }
});

test('LSP Lua imports resolve only the loader or path under the cursor', async (t) => {
    const client = await start(t);
    const lines = ["local a = require('alpha'); local b = require('beta'); unknown_call()",
        'local c = require(', "    'alpha')"];
    for (const name of ['alpha', 'beta']) await writeFile(join(client.project, `${name}.lua`), 'return {}\n');
    const path = join(client.project, 'imports.lua');
    await writeFile(path, lines.join('\n'));
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(path).href;
    for (const [line, needle, target] of [[0, 'alpha', 'alpha'], [0, "require('alpha'", 'alpha'],
        [0, "require('beta'", 'beta'], [0, 'beta', 'beta'], [0, 'unknown_call', null], [2, 'alpha', 'alpha']]) {
        const index = lines[line].indexOf(needle);
        const result = await client.request('textDocument/definition', {
            textDocument: { uri }, position: { line, character: index + 1 },
        });
        assert.deepEqual(result.map((loc) => fileURLToPath(loc.uri)), target ? [join(client.project, `${target}.lua`)] : []);
    }
});

test('LSP Lua target rules respect local receiver shadowing', async (t) => {
    const client = await start(t);
    const lines = ['macMgr:ntfFunc("Login")', 'local macMgr = {}', 'function macMgr:ntfFunc(name) return name end',
        'macMgr:ntfFunc("Login")', 'function run(macMgr) macMgr:ntfFunc("Login") end'];
    const path = join(client.project, 'notification.lua');
    const target = join(client.project, 'handler.lua');
    await writeFile(path, lines.join('\n'));
    await writeFile(target, 'function CMD.Login() end\n');
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({ rules: [
        { kind: 'target', language: 'lua', call: 'macMgr:ntfFunc', argument: 1, qualifiers: ['CMD'] },
    ] }));
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(path).href;
    for (const line of [0, 3, 4]) {
        const result = await client.request('textDocument/definition', {
            textDocument: { uri }, position: { line, character: lines[line].indexOf('Login') + 1 },
        });
        assert.deepEqual(result.map((loc) => fileURLToPath(loc.uri)), line === 0 ? [target] : []);
    }
});

test('LSP Lua prefixed targets return alternatives for an uncertain receiver', async (t) => {
    const client = await start(t);
    const lines = [
        'function run(macMgr) macMgr:ntfFunc("Login") end',
        'do local macMgr = get_manager(); macMgr:ntfFunc("Login") end',
        'do local macMgr = {}; function macMgr:ntfFunc(name) return name end; macMgr:ntfFunc("Login") end',
        'macMgr:ntfFunc("Login")',
        'do local other = {}; function other:ntfFunc(name) return name end; local macMgr = other; macMgr:ntfFunc("Login") end',
        'do local macMgr = require("different"); macMgr:ntfFunc("Login") end',
        'do local api = require("macMgr"); api:ntfFunc("Login") end',
    ];
    const caller = join(client.project, 'notification.lua');
    const first = join(client.project, 'first.lua');
    const second = join(client.project, 'second.lua');
    await writeFile(caller, lines.join('\n'));
    for (const target of [first, second]) await writeFile(target, 'function macMgr:NTF_Login() end\n');
    await writeFile(join(client.project, 'decoy.lua'), 'function other:NTF_Login() end\n');
    await writeFile(join(client.project, 'different.lua'), 'return {}\n');
    await writeFile(join(client.project, 'macMgr.lua'), 'return {}\n');
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({ rules: [
        { kind: 'target', language: 'lua', call: 'macMgr.ntfFunc', argument: 1, targetPrefix: 'NTF_', qualifiers: ['macMgr'] },
    ] }));
    await initialize(client, [client.project]);
    await indexed(client);
    const lookup = async (line) => (await client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(caller).href }, position: { line, character: lines[line].indexOf('Login') + 1 },
    })).map((loc) => fileURLToPath(loc.uri));
    assert.deepEqual(await lookup(0), [first, second]);
    assert.deepEqual(await lookup(1), [first, second]);
    const fallback = async (line) => {
        const deadline = Date.now() + 7500;
        let hits = await lookup(line);
        while (!hits.length && Date.now() < deadline) {
            await new Promise((resolve) => setTimeout(resolve, 30));
            hits = await lookup(line);
        }
        assert.ok(hits.includes(caller) && hits.includes(first));
        return hits;
    };
    for (const line of [2, 4, 5]) assert.ok((await fallback(line)).includes(second));
    assert.deepEqual(await lookup(6), [first, second]);
    client.notify('textDocument/didOpen', { textDocument: {
        uri: pathToFileURL(second).href, languageId: 'lua', version: 1, text: 'function macMgr:NTF_Logout() end\n',
    } });
    for (const line of [0, 1]) assert.ok(!(await fallback(line)).includes(second));
    assert.deepEqual(await lookup(3), [first]);
    assert.deepEqual(await lookup(6), [first]);
});

test('LSP falls back from an unresolved RPC service to a method in another module', async (t) => {
    const client = await start(t, { isolatedCache: true });
    const caller = join(client.project, 'caller.lua');
    const target = join(client.project, 'manager.lua');
    const source = 'function run() dservice.sendCluster(node, "Alias", "refreshState", data) end';
    await writeFile(caller, source);
    await writeFile(target, 'function Manager:refreshState(data) end\n');
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({
        rules: [{ language: 'lua', kind: 'target', call: 'dservice.sendCluster', argument: 3 }],
    }));
    await initialize(client, [client.project]);
    await indexed(client);
    const lookup = () => client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(caller).href },
        position: { line: 0, character: source.indexOf('refreshState') + 1 },
    });
    assert.deepEqual(await lookup(), []);
    const deadline = Date.now() + 7500;
    let hits = [];
    while (!hits.length && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 30));
        hits = await lookup();
    }
    const paths = hits.map((hit) => fileURLToPath(hit.uri));
    assert.equal(paths[0], target, client.logs());
    assert.ok(paths.includes(caller));
});

test('LSP definition checks string candidates against source and drafts after BM25 builds', { timeout: 30000 }, async (t) => {
    const client = await start(t, { isolatedCache: true });
    const send = "publish('update_result')";
    const branch = "        elseif op == 'update_result' then return 42 end";
    const receiver = [
        'return {', '    dispatch = function(_, op)',
        "        if op == 'update' then return 'result'", branch, '    end,', '}', '',
    ].join('\n');
    const senderPath = join(client.project, 'sender.lua');
    const receiverPath = join(client.project, 'receiver.lua');
    const senderUri = pathToFileURL(senderPath).href;
    const receiverUri = pathToFileURL(receiverPath).href;
    const log = "log.send('update_result')";
    await writeFile(senderPath, `${send}\nprint('update_result')\nsaved()\nlocal value = 'update_result'\n${log}\n`);
    await writeFile(receiverPath, receiver);
    await writeFile(join(client.project, 'unrelated.lua'), receiver.replace("op == 'update_result'", "op == 'result_update'"));
    const registration = join(client.project, 'registration.lua');
    const register = "function subscribe() xthread.register('update_result', receive) end";
    await writeFile(registration, register);
    // Cross the parallel collection threshold on both builds.
    await Promise.all(Array.from({ length: 32 }, (_, i) =>
        writeFile(join(client.project, `extra${i}.lua`), `function extra${i}() end\n`)));
    await initialize(client, [client.project]); await indexed(client);
    const definition = (line, character) => client.request('textDocument/definition', {
        textDocument: { uri: senderUri }, position: { line, character },
    });
    const lookup = () => definition(0, send.indexOf('update_result') + 2);
    assert.deepEqual(await lookup(), []);
    assert.ok(!client.notifications.some((msg) => /BM25/i.test(msg.params?.message ?? '')));
    const primary = await definition(2, 2);
    assert.equal(fileURLToPath(primary[0].uri), join(client.project, 'sample.lua'));
    const awaitTargets = async () => {
        let targets = [];
        const deadline = Date.now() + 7500;
        while (!targets.length && Date.now() < deadline) {
            await new Promise((resolve) => setTimeout(resolve, 30));
            targets = await lookup();
        }
        return targets;
    };
    const event = "'update_result'";
    const first = branch.indexOf(event);
    const expected = (line) => ({ start: { line, character: first }, end: { line, character: first + event.length } });
    const targets = await awaitTargets();
    assert.equal(targets.length, 2, client.logs());
    assert.equal(fileURLToPath(targets[0].uri), receiverPath);
    assert.deepEqual(targets[0].range, expected(3));
    assert.equal(fileURLToPath(targets[1].uri), registration);
    const builderExits = () => client.logs().match(/BM25_BUILD\] lua_thread_on_cleanup: thread \d+ cleaned up/g)?.length ?? 0;
    assert.equal(builderExits(), 1, client.logs());
    const broken = await readFile(client.cache + '.bm25');
    broken.fill(0x21, broken.length - 16);
    await writeFile(client.cache + '.bm25', broken);
    assert.deepEqual(await lookup(), []);
    assert.deepEqual(await awaitTargets(), targets);
    assert.ok(!client.notifications.some((msg) => /BM25/i.test(msg.params?.message ?? '')));
    assert.equal(builderExits(), 2, client.logs());
    assert.equal(client.logs().match(/BM25_BUILD\] \[codeoutline parse\] pass completed:/g)?.length, 2, client.logs());
    assert.deepEqual(await definition(1, 9), targets);
    assert.deepEqual(await definition(3, 18), targets);
    assert.deepEqual(await definition(4, log.indexOf('update_result') + 2), targets);
    client.notify('textDocument/didOpen', { textDocument: {
        uri: receiverUri, languageId: 'lua', version: 1, text: `\n\n${receiver}`,
    } });
    assert.deepEqual((await lookup())[0]?.range, expected(5));
    client.notify('textDocument/didOpen', { textDocument: {
        uri: pathToFileURL(registration).href, languageId: 'lua', version: 1,
        text: register.replace('update_result', 'different_event'),
    } });
    assert.deepEqual((await lookup()).map((hit) => hit.range), [expected(5)]);
    client.notify('textDocument/didClose', { textDocument: { uri: pathToFileURL(registration).href } });
    client.notify('textDocument/didChange', { textDocument: { uri: receiverUri, version: 2 },
        contentChanges: [{ text: receiver.replace('update_result', 'different_event') }] });
    assert.deepEqual(await lookup(), [targets[1]]);
});

test('LSP BM25 searches the project for an unresolved RPC reply literal', { timeout: 30000 }, async (t) => {
    const client = await start(t, { isolatedCache: true, traceGC: true });
    const reply = "    assert(_thread_replys[reply.router](reply.co, reply.sk, 'run_rpc', ok, result))";
    const branch = "    if type(router) == 'string' and req == 'run_rpc' then return true end";
    const worker = join(client.project, 'worker.lua');
    const request = join(client.project, 'request.js');
    const requestLine = 'export function send(rpc) { return rpc("run_rpc"); }';
    const missing = 'local value = unresolved_identifier';
    await writeFile(worker, [
        'local function run(reply, ok, result)', reply, 'end',
        'function dispatch(router, req)', branch, 'end',
        "function unrelated(req) if req == 'rpc_run' then return true end end", missing, '',
    ].join('\n'));
    await writeFile(request, requestLine + '\n');
    await initialize(client, [client.project]); await indexed(client);
    const textDocument = { uri: pathToFileURL(worker).href };
    assert.deepEqual(await client.request('textDocument/definition', {
        textDocument, position: { line: 7, character: missing.indexOf('unresolved_identifier') + 2 },
    }), []);
    assert.ok(!client.notifications.some((msg) => /BM25/i.test(msg.params?.message ?? '')));
    const lookup = () => client.request('textDocument/definition', {
        textDocument,
        position: { line: 1, character: reply.indexOf('run_rpc') + 2 },
    });
    let targets = await lookup();
    const deadline = Date.now() + 7500;
    while (!targets.length && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 30));
        targets = await lookup();
    }
    assert.deepEqual(targets.map((target) => ({
        file: fileURLToPath(target.uri),
        start: target.range.start,
    })), [
        { file: worker, start: { line: 4, character: branch.indexOf("'run_rpc'") } },
        { file: request, start: { line: 0, character: requestLine.indexOf('"run_rpc"') } },
    ], client.logs());
    const until = Date.now() + 3000;
    let trace;
    do {
        await new Promise((resolve) => setTimeout(resolve, 20));
        trace = await readFile(client.cache + '.trace.6', 'utf8');
    } while (!trace.includes('idle_gc_done') && Date.now() < until);
    assert.match(trace, /lookup_end[\s\S]*idle_gc_done/);
    assert.deepEqual(await lookup(), targets);
});

test('LSP skips repeated send calls and ranks exact comparisons first', { timeout: 30000 }, async (t) => {
    const client = await start(t, { isolatedCache: true });
    const sender = join(client.project, 'sender.lua');
    const receiver = join(client.project, 'receiver.lua');
    const mock = join(client.project, 'mock.lua');
    const repeat = join(client.project, 'repeat.js');
    const post = "    assert(xthread.post(1, 'worker_result', id, ok, result))";
    const branch = "        elseif op == 'worker_result' then return id end";
    const assertion = "    spec.equal(thread, 1); spec.equal(op, 'worker_result')";
    const registration = "function subscribe() xthread.register('worker_result', listener) end";
    const body = [
        'return {', '    accept_worker_result = function(_, op, id)',
        "        if op == 'worker_ready' then",
        ...Array(42).fill('            id = id + 1'),
        branch, '    end,', '}', '',
    ];
    await writeFile(sender, [
        'function run(id, ok, result)', post,
        "    xthread.post(route(id, ok), 'worker_result', result)", 'end', '',
    ].join('\n'));
    await writeFile(receiver, body.join('\n'));
    await writeFile(mock, ['function xthread.post(thread, op)', assertion, 'end', registration, ''].join('\n'));
    await writeFile(repeat, "export function resend() { xthread.post(3, 'worker_result'); }\n");
    await initialize(client, [client.project]); await indexed(client);
    const lookup = () => client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(sender).href },
        position: { line: 1, character: post.indexOf('worker_result') + 2 },
    });
    let targets = await lookup();
    const deadline = Date.now() + 7500;
    while (!targets.length && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 30));
        targets = await lookup();
    }
    const matches = targets.map((target) => ({
        file: fileURLToPath(target.uri), ...target.range.start,
    }));
    assert.deepEqual(matches[0], {
        file: receiver, line: body.indexOf(branch), character: branch.indexOf("'worker_result'"),
    }, client.logs());
    assert.deepEqual(matches.slice(1), [
        { file: mock, line: 3, character: registration.indexOf("'worker_result'") },
    ], client.logs());
});

test('LSP type references use exact UTF-16 ranges and invalidate draft uses', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'model.hpp'), 'struct User {};\n');
    const body = 'User make(User arg) { /*😀*/ User local; return arg; }';
    const source = '#include "model.hpp"\n' + body + '\n';
    await writeFile(join(client.project, 'use.cpp'), source);
    await initialize(client, [client.project]); await indexed(client);
    const model = pathToFileURL(join(client.project, 'model.hpp')).href;
    const use = pathToFileURL(join(client.project, 'use.cpp')).href;
    const query = () => client.request('textDocument/references', { textDocument: { uri: model },
        position: { line: 0, character: 8 }, context: { includeDeclaration: true } });
    let refs = await query(); assert.equal(refs.length, 4);
    const local = refs.find((ref) => fileURLToPath(ref.uri) === fileURLToPath(use) && ref.range.start.character === body.indexOf('User local'));
    assert.ok(local, JSON.stringify(refs)); assert.equal(local.range.end.character, body.indexOf('User local') + 4);
    const definition = await client.request('textDocument/definition', { textDocument: { uri: use }, position: { line: 1, character: 11 } });
    assert.equal(definition.length, 1); assert.equal(fileURLToPath(definition[0].uri), fileURLToPath(model));
    client.notify('textDocument/didOpen', { textDocument: { uri: use, languageId: 'cpp', version: 1, text: source } });
    client.notify('textDocument/didChange', { textDocument: { uri: use, version: 2 },
        contentChanges: [{ text: '#include "model.hpp"\nvoid make() {}\n' }] });
    refs = await query(); assert.equal(refs.length, 1);
    client.notify('textDocument/didClose', { textDocument: { uri: use } });
    refs = await query(); assert.equal(refs.length, 4);
});

test('LSP type references follow imported aliases across provider drafts', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'model.ts'), 'export class User {}\n');
    await writeFile(join(client.project, 'use.ts'), "import {User as Account} from './model';\nexport function run(arg: Account): Account { return arg; }\n");
    await initialize(client, [client.project]); await indexed(client);
    const model = pathToFileURL(join(client.project, 'model.ts')).href;
    const query = () => client.request('textDocument/references', { textDocument: { uri: model },
        position: { line: 0, character: 14 }, context: { includeDeclaration: false } });
    let refs = await query(); assert.equal(refs.length, 2);
    client.notify('textDocument/didOpen', { textDocument: { uri: model, languageId: 'typescript', version: 1, text: 'export class User {}\n' } });
    client.notify('textDocument/didChange', { textDocument: { uri: model, version: 2 }, contentChanges: [{ text: 'export class Other {}\n' }] });
    const empty = await client.request('textDocument/references', { textDocument: { uri: pathToFileURL(join(client.project, 'use.ts')).href },
        position: { line: 1, character: 28 }, context: { includeDeclaration: false } });
    assert.equal(empty.length, 0);
    client.notify('textDocument/didClose', { textDocument: { uri: model } });
    refs = await query(); assert.equal(refs.length, 2);
});

test('LSP references recognize Rust trait declarations as type targets', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const path = join(client.project, 'use.rs');
    await writeFile(path, 'trait User {}\nfn run(arg: &dyn User) {}\n');
    await initialize(client, [client.project]); await indexed(client);
    const result = await client.request('textDocument/references', { textDocument: { uri: pathToFileURL(path).href },
        position: { line: 0, character: 7 }, context: { includeDeclaration: false } });
    assert.equal(result.length, 1); assert.equal(result[0].range.start.line, 1);
    assert.equal(result[0].range.start.character, 17);
});

test('LSP follows external forwarding headers without indexing the SDK and refreshes edited declarations', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const sdk = join(client.project, '..', 'fake-sdk'); await mkdir(sdk);
    const sdkAlias = join(client.project, '..', 'sdk-alias'); await symlink(sdk, sdkAlias, 'junction');
    await writeFile(join(sdk, 'string.h'), '#include "memory.h"\n');
    await writeFile(join(sdk, 'stdlib.h'), '#include "alloc.h"\n');
    await writeFile(join(sdk, 'memory.h'), 'void* memchr(const void* p, int c, unsigned n);\n'
        + '_Post_equal_to_(_Dst)\n_At_buffer_((unsigned char*)_Dst, _Iter_, _Size, _Post_satisfies_(((unsigned char*)_Dst)[_Iter_] == _Val))\n'
        + 'void* __cdecl memset(_Out_writes_bytes_all_(_Size) void* _Dst, int _Val, unsigned _Size);\n'
        + '_CRT_INSECURE_DEPRECATE_MEMORY(copy_s)\nvoid* memcpy(void* dst, const void* src, unsigned n);\n');
    await writeFile(join(sdk, 'alloc.h'), '/*😀*/ void free(void* p);\n');
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({ includePaths: [sdkAlias] }));
    const source = '#include <string.h>\n#include <stdlib.h>\nvoid run(void* p) { memchr(p, 0, 1); memset(p, 0, 1); memcpy(p, p, 1); free(p); }\n';
    await mkdir(join(client.project, 'freestanding'));
    await writeFile(join(client.project, 'freestanding', 'compat.c'), 'void* memset(void* p, int c, unsigned n) { return p; }\n');
    const file = join(client.project, 'use.c'); await writeFile(file, source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(file).href;
    const definition = (name) => client.request('textDocument/definition', { textDocument: { uri },
        position: { line: 2, character: source.split('\n')[2].indexOf(name) + 1 } });
    for (let round = 0; round < 3; round++) {
        for (const [name, header] of [['memchr', 'memory.h'], ['memset', 'memory.h'], ['memcpy', 'memory.h'], ['free', 'alloc.h']]) {
            const start = performance.now(), result = await definition(name);
            assert.ok(performance.now() - start < 1000);
            assert.equal(result.length, 1); assert.equal(await realpath(fileURLToPath(result[0].uri)), await realpath(join(sdk, header)));
            if (name === 'free') assert.equal(result[0].range.start.character, '/*😀*/ void '.length);
        }
    }
    assert.deepEqual(await client.request('workspace/symbol', { query: 'memchr' }), []);
    await writeFile(join(sdk, 'alloc.h'), 'void fr_e(void* p);\n');
    assert.deepEqual(await definition('free'), []);
    await writeFile(join(sdk, 'alloc.h'), '\nvoid free(void* p);\n');
    assert.equal((await definition('free'))[0].range.start.line, 1);
});

test('LSP follows literal events on a shared imported emitter and invalidates provider drafts', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const bus = "import { EventEmitter } from 'node:events';\nexport const bus = new EventEmitter();\nexport const other = new EventEmitter();\n";
    await writeFile(join(client.project, 'bus.ts'), bus);
    await writeFile(join(client.project, 'handlers.ts'), 'export function handled() {}\nexport function wrong() {}\n');
    await writeFile(join(client.project, 'subscribe.ts'), "import { bus, other } from './bus';\n"
        + "import { handled, wrong } from './handlers';\nbus.on('saved', handled);\nother.on('saved', wrong);\n");
    const text = "import { bus as sender } from './bus';\nexport function publish() { sender.emit('saved'); }\n";
    const path = join(client.project, 'publish.ts'), uri = pathToFileURL(path).href;
    await writeFile(path, text);
    await initialize(client, [client.project]); await indexed(client);
    const character = text.split('\n')[1].indexOf('saved');
    const definition = () => client.request('textDocument/definition', { textDocument: { uri }, position: { line: 1, character } });
    for (let i = 0; i < 7; i++) {
        const started = performance.now(), targets = await definition();
        assert.ok(performance.now() - started < 1000);
        assert.equal(targets.length, 1); assert.equal(fileURLToPath(targets[0].uri), join(client.project, 'handlers.ts'));
        assert.equal(targets[0].range.start.line, 0);
    }
    const provider = pathToFileURL(join(client.project, 'bus.ts')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri: provider, languageId: 'typescript', version: 1,
        text: 'export const bus = custom();\nexport const other = custom();\n' } });
    assert.deepEqual(await definition(), []);
    client.notify('textDocument/didClose', { textDocument: { uri: provider } });
    assert.equal((await definition()).length, 1);
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'typescript', version: 1,
        text: text.replace("emit('saved')", "emit('other')") } });
    assert.deepEqual(await definition(), []);
});

test('LSP resolves cached Lua modules and extracted loader members without unrelated fallbacks', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'router.lua'), "local M = rawget(_G, 'router')\n"
        + "if type(M) ~= 'table' then M = {} end\nfunction M.set_log_prefix(prefix) end\nreturn M\n");
    await writeFile(join(client.project, 'misc.lua'), 'local M = {}\nfunction M.to_bool(value) return value end\nreturn M\n');
    await writeFile(join(client.project, 'wrong.lua'), 'function set_log_prefix() end\nfunction to_bool() end\n');
    const text = "local router = dofile('router.lua')\nlocal to_bool = dofile('misc.lua').to_bool\n"
        + "router.set_log_prefix('MAIN')\nlocal enabled = to_bool(true)\n";
    await writeFile(join(client.project, 'app.lua'), text);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(join(client.project, 'app.lua')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'lua', version: 1, text } });
    const definition = (line, character) => client.request('textDocument/definition', { textDocument: { uri }, position: { line, character } });
    for (const [line, character, target, targetLine] of [[2, 9, 'router.lua', 2], [1, 42, 'misc.lua', 1], [3, 19, 'misc.lua', 1]]) {
        const result = await definition(line, character);
        assert.equal(result.length, 1);
        assert.equal(fileURLToPath(result[0].uri), join(client.project, target));
        assert.equal(result[0].range.start.line, targetLine);
    }
    client.notify('textDocument/didChange', { textDocument: { uri, version: 2 }, contentChanges: [{ text: text.replace('.to_bool', '.to_boo') }] });
    assert.deepEqual(await definition(3, 19), []);
    assert.deepEqual(await definition(1, 42), []);
});

test('LSP shares same-name navigation across every configured export table', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await mkdir(join(client.project, 'public')); await mkdir(join(client.project, 'private'));
    const owners = ['g_exports', '__global_exports', 'custom_exports'];
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({ luaGlobalExportTables: owners.filter(owner => owner !== 'g_exports') }));
    const cases = [];
    for (const [index, owner] of owners.entries()) {
        const name = `configured_export_${index}`;
        const exported = `local ${name} = function() end; ${owner}.${name} = ${name}\n`;
        const target = join(client.project, 'public', `api_${index}.lua`);
        const call = `function run_${index}() ${name}() end`;
        await writeFile(target, exported);
        await writeFile(join(client.project, 'private', `helper_${index}.lua`), `local ${name} = function() end\n`);
        cases.push({ exported, target, call, position: { line: index, character: call.indexOf(name) + 1 } });
    }
    await writeFile(join(client.project, 'sample.lua'), cases.map(item => item.call).join('\n') + '\n');
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(join(client.project, 'sample.lua')).href;
    for (const { exported, target, position } of cases) {
        const at = { textDocument: { uri }, position };
        let result = await client.request('textDocument/definition', at);
        assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), target);
        assert.equal(result[0].range.start.character, 6);
        client.notify('textDocument/didOpen', { textDocument: { uri: pathToFileURL(target).href,
            languageId: 'lua', version: 1, text: '\n' + exported } });
        result = await client.request('textDocument/definition', at);
        assert.equal(result.length, 1); assert.equal(result[0].range.start.line, 1);
    }
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({ luaGlobalExportTables: [] }));
    for (const [index, { position, target }] of cases.entries()) {
        const result = await client.request('textDocument/definition', { textDocument: { uri }, position });
        if (index === 0) {
            assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), target);
        } else assert.deepEqual(result, []);
    }
});

test('LSP idle warming preserves navigation across visibility, edits and closed documents', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const target = join(client.project, 'warm_target.lua');
    const first = join(client.project, 'warm_first.lua'), second = join(client.project, 'warm_second.lua');
    const text = "local api = dofile('warm_target.lua')\napi.save()\n";
    await writeFile(target, 'local M = {}\nfunction M.save() end\nreturn M\n');
    await writeFile(first, text); await writeFile(second, text);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(first).href, other = pathToFileURL(second).href;
    for (const opened of [uri, other]) client.notify('textDocument/didOpen', {
        textDocument: { uri: opened, languageId: 'lua', version: 1, text }
    });
    client.notify('codeoutline/visibleDocument', { textDocument: { uri, version: 1 } });
    client.notify('codeoutline/visibleDocument', { textDocument: { uri: other, version: 1 } });
    await new Promise(resolve => setTimeout(resolve, 500));
    const definition = () => client.request('textDocument/definition', { textDocument: { uri: other }, position: { line: 1, character: 6 } });
    let result = await definition();
    assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), target);
    assert.equal(result[0].range.start.line, 1);
    client.notify('textDocument/didChange', { textDocument: { uri: other, version: 2 }, contentChanges: [{ text }] });
    client.notify('codeoutline/visibleDocument', { textDocument: { uri: other, version: 2 } });
    client.notify('textDocument/didOpen', { textDocument: { uri: pathToFileURL(target).href,
        languageId: 'lua', version: 1, text: '\n\nlocal M = {}\nfunction M.save() end\nreturn M\n' } });
    result = await definition(); assert.equal(result.length, 1); assert.equal(result[0].range.start.line, 3);
    client.notify('textDocument/didClose', { textDocument: { uri } });
    client.notify('codeoutline/visibleDocument', { textDocument: { uri, version: 1 } });
    result = await definition(); assert.equal(result.length, 1); assert.equal(result[0].range.start.line, 3);
});

test('LSP coroutine queries retain ordered draft snapshots while RPCs are pending', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await initialize(client, [client.project]);
    await indexed(client);
    const at = (uri, line, character) => ({ textDocument: { uri }, position: { line, character } });
    const uri = pathToFileURL(join(client.project, 'sample.lua')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'lua', version: 1,
        text: 'local function target(initial) end\ntarget()\n' } });
    const replies = [];
    for (let version = 2; version <= 21; version++) {
        client.notify('textDocument/didChange', { textDocument: { uri, version },
            contentChanges: [{ text: `local function target(arg${version}) end\ntarget()\n` }] });
        replies.push(client.request('textDocument/hover', at(uri, 1, 2)));
    }
    const results = await Promise.all(replies);
    for (let i = 0; i < results.length; i++) {
        assert.ok(results[i], `missing hover ${i}`);
        assert.match(results[i].contents.value, new RegExp(`target\\(arg${i + 2}\\)`));
    }
    const final = await client.request('textDocument/definition', at(uri, 1, 2));
    assert.equal(final[0].range.start.line, 0);
});

test('LSP stdio navigates definitions, hover, references and calls over drafts', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'util.h'), 'int helper(int x);\n');
    await writeFile(join(client.project, 'util.c'), '#include "util.h"\nint helper(int x) { return x + 1; }\n');
    await writeFile(join(client.project, 'main.c'), '#include "util.h"\nstatic int twice(int v) { return helper(helper(v)); }\n');
    await initialize(client, [client.project]);
    await indexed(client);
    const main = pathToFileURL(join(client.project, 'main.c')).href;
    const util = pathToFileURL(join(client.project, 'util.c')).href;
    const at = (uri, line, character) => ({ textDocument: { uri }, position: { line, character } });
    const definition = await client.request('textDocument/definition', at(main, 1, 35));
    assert.equal(definition.length, 1);
    assert.equal(fileURLToPath(definition[0].uri), fileURLToPath(util));
    assert.deepEqual(definition[0].range, { start: { line: 1, character: 4 }, end: { line: 1, character: 10 } });
    const hover = await client.request('textDocument/hover', at(main, 1, 35));
    assert.match(hover.contents.value, /int helper\(int x\)/);
    const references = await client.request('textDocument/references', { ...at(util, 1, 5), context: { includeDeclaration: false } });
    assert.deepEqual(references.map((loc) => loc.range.start.character), [33, 40]);
    const [item] = await client.request('textDocument/prepareCallHierarchy', at(util, 1, 5));
    const incoming = await client.request('callHierarchy/incomingCalls', { item });
    assert.equal(incoming[0].from.name, 'twice');
    assert.equal(incoming[0].fromRanges.length, 2);
    const outgoing = await client.request('callHierarchy/outgoingCalls', { item: incoming[0].from });
    assert.equal(outgoing[0].to.name, 'helper');
    assert.deepEqual(await client.request('callHierarchy/outgoingCalls', { item }), []);
    // An unsaved edit moves the definition; closing restores the disk view.
    const draft = '#include "util.h"\n\nint helper(int x) { return x; }\n';
    client.notify('textDocument/didOpen', { textDocument: { uri: util, languageId: 'c', version: 1, text: draft } });
    assert.equal((await client.request('textDocument/definition', at(main, 1, 35)))[0].range.start.line, 2);
    client.notify('textDocument/didChange', { textDocument: { uri: util, version: 2 }, contentChanges: [{ text: '\n\n\n' + draft }] });
    assert.equal((await client.request('textDocument/definition', at(main, 1, 35)))[0].range.start.line, 5);
    client.notify('textDocument/didClose', { textDocument: { uri: util } });
    assert.equal((await client.request('textDocument/definition', at(main, 1, 35)))[0].range.start.line, 1);
    assert.equal(await readFile(join(client.project, 'util.c'), 'utf8'), '#include "util.h"\nint helper(int x) { return x + 1; }\n');
});

test('LSP stdio follows configurable literal arguments and reloads rules', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const config = join(client.project, '.codeoutline.json');
    await writeFile(config, JSON.stringify({ definitionRules: [{ language: 'lua',
        call: 'xthread.post', argument: 2, target: 'xthread.register', targetArgument: 1 }] }));
    const source = "xthread.post(MAIN_ID, 'xmysql_business_done', false)\n";
    await writeFile(join(client.project, 'send.lua'), source);
    await writeFile(join(client.project, 'receive.lua'), "xthread.register('xmysql_business_done', function() end)\n");
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(join(client.project, 'send.lua')).href;
    const target = pathToFileURL(join(client.project, 'receive.lua')).href;
    const params = { textDocument: { uri }, position: { line: 0, character: 25 } };
    const definition = await client.request('textDocument/definition', params);
    assert.equal(definition.length, 1);
    assert.equal(fileURLToPath(definition[0].uri), fileURLToPath(target));
    assert.deepEqual(definition[0].range, { start: { line: 0, character: 17 }, end: { line: 0, character: 39 } });
    client.notify('textDocument/didOpen', { textDocument: { uri: target, languageId: 'lua', version: 1,
        text: "\n\nxthread.register('xmysql_business_done', function() end)\n" } });
    assert.equal((await client.request('textDocument/definition', params))[0].range.start.line, 2);
    await writeFile(config, '{"definitionRules":[]}');
    assert.deepEqual(await client.request('textDocument/definition', params), []);
});

test('LSP stdio completes members, locals and draft edits', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'shape.h'), 'struct Shape { int width; struct Shape *next; };\n');
    await writeFile(join(client.project, 'use.c'), '#include "shape.h"\nint area(struct Shape *s, int scale) {\n  int local = 1;\n  return s->;\n}\n');
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(join(client.project, 'use.c')).href;
    const labels = (result) => result.items.map((item) => item.label).sort().join(',');
    const members = await client.request('textDocument/completion', { textDocument: { uri }, position: { line: 3, character: 12 },
        context: { triggerKind: 2, triggerCharacter: '>' } });
    assert.equal(labels(members), 'next,width');
    assert.equal(members.isIncomplete, false);
    const scope = await client.request('textDocument/completion', { textDocument: { uri }, position: { line: 3, character: 2 } });
    assert.equal(labels(scope), 'Shape,area,local,s,scale');
    const typed = await client.request('textDocument/completion', { textDocument: { uri }, position: { line: 3, character: 9 },
        context: { triggerKind: 2, triggerCharacter: '>' } });
    assert.deepEqual(typed.items, []);
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'c', version: 1,
        text: '#include "shape.h"\nint area(struct Shape *s, int scale) {\n  return s->next->;\n}\n' } });
    const chained = await client.request('textDocument/completion', { textDocument: { uri }, position: { line: 2, character: 18 } });
    assert.equal(labels(chained), 'next,width');
});

test('LSP completes xhash header functions at the end of xrecord_bind', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    for (const name of ['xrecord.c', 'xrecord.h', 'xhash.h', 'xmacro.h']) {
        await writeFile(join(client.project, name), await readFile(join(root, 'core', name)));
    }
    await initialize(client, [client.project]);
    await indexed(client);
    const source = await readFile(join(client.project, 'xrecord.c'), 'utf8');
    const functionStart = source.indexOf('xrecord_status xrecord_bind(');
    const insert = source.indexOf('    return XRECORD_OK;', functionStart);
    assert.ok(functionStart >= 0 && insert > functionStart);
    const prefix = source.slice(0, insert) + '    xhash';
    const uri = pathToFileURL(join(client.project, 'xrecord.c')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'c', version: 1,
        text: prefix + '\n' + source.slice(insert) } });
    const lines = prefix.split('\n');
    const result = await client.request('textDocument/completion', { textDocument: { uri },
        position: { line: lines.length - 1, character: lines.at(-1).length } });
    const labels = result.items.map(item => item.label);
    for (const name of ['xhash_create', 'xhash_get_int', 'xhash_set_int', 'xhash_destroy']) {
        assert.ok(labels.includes(name), `Missing header completion: ${name}`);
    }
    const call = prefix + '_get_int(';
    client.notify('textDocument/didChange', { textDocument: { uri, version: 2 },
        contentChanges: [{ text: call + '\n' + source.slice(insert) }] });
    const signature = await client.request('textDocument/signatureHelp', { textDocument: { uri },
        position: { line: lines.length - 1, character: lines.at(-1).length + '_get_int('.length } });
    assert.match(signature.signatures[0].label, /xhash_get_int/);
    assert.equal(signature.signatures[0].parameters.length, 2);
});

test('LSP C completion includes transitive headers without leaking unrelated files or members', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const unrelated = Array.from({ length: 550 }, (_, i) => `int noise_${i}(void);`).join('\n');
    await writeFile(join(client.project, 'a.h'), unrelated + '\n#include "z.h"\n');
    await writeFile(join(client.project, 'z.h'), 'int xhash_visible(int value);\nstruct Detail { int xhash_field; };\n');
    await writeFile(join(client.project, 'z.c'), 'static int xhash_private(void) { return 0; }\n');
    await writeFile(join(client.project, 'other.h'), 'int xhash_unrelated(void);\n');
    await writeFile(join(client.project, 'main.c'), '#include "a.h"\nvoid run(void) { xhash\n}\n');
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(join(client.project, 'main.c')).href;
    const short = await client.request('textDocument/completion', { textDocument: { uri },
        position: { line: 1, character: 'void run(void) { x'.length } });
    assert.deepEqual(short.items, []);
    assert.equal(short.isIncomplete, true, 'typing more characters must refresh dependency candidates');
    const result = await client.request('textDocument/completion', { textDocument: { uri },
        position: { line: 1, character: 'void run(void) { xhash'.length } });
    const names = result.items.map(item => item.label);
    assert.ok(names.includes('xhash_visible'));
    for (const name of ['xhash_field', 'xhash_private', 'xhash_unrelated']) assert.ok(!names.includes(name), name);
    assert.equal(result.isIncomplete, false, 'unrelated names no longer consume the response limit');
    const header = pathToFileURL(join(client.project, 'z.h')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri: header, languageId: 'c', version: 1,
        text: 'int xhash_updated(int value);\n' } });
    const draft = await client.request('textDocument/completion', { textDocument: { uri },
        position: { line: 1, character: 'void run(void) { xhash'.length } });
    assert.ok(draft.items.some(item => item.label === 'xhash_updated'));
    assert.ok(!draft.items.some(item => item.label === 'xhash_visible'));
});

test('LSP signature help reads C declarations through headers', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'rpc.h'), 'int test_rpc_target(const char *name, void (*callback)(int, int));\n');
    await writeFile(join(client.project, 'rpc.c'), '#include "rpc.h"\nvoid run(void) { test_rpc_target(');
    await initialize(client, [client.project]);
    await indexed(client);
    const result = await client.request('textDocument/signatureHelp', {
        textDocument: { uri: pathToFileURL(join(client.project, 'rpc.c')).href },
        position: { line: 1, character: 33 } });
    assert.equal(result.signatures[0].parameters.length, 2);
    assert.match(result.signatures[0].parameters[1].label, /callback/);
});

test('LSP signature help follows incomplete calls and draft signatures', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const declaration = 'local function test_rpc_target(name, payload, callback) end\n';
    await writeFile(join(client.project, 'rpc.lua'), declaration);
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(join(client.project, 'rpc.lua')).href;
    let version = 0;
    async function signature(call, header = declaration) {
        const text = header + call;
        if (++version === 1) client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'lua', version, text } });
        else client.notify('textDocument/didChange', { textDocument: { uri, version }, contentChanges: [{ text }] });
        return client.request('textDocument/signatureHelp', { textDocument: { uri },
            position: { line: 1, character: call.length }, context: { triggerKind: 2, triggerCharacter: '(' } });
    }
    const first = await signature('test_rpc_target(');
    assert.match(first.signatures[0].label, /test_rpc_target\(name, payload, callback\)/);
    assert.deepEqual(first.signatures[0].parameters.map(p => p.label), ['name', 'payload', 'callback']);
    assert.equal(first.activeParameter, 0);
    assert.equal((await signature('test_rpc_target("a,b", {1, 2}, ')).activeParameter, 2);
    assert.equal((await signature('test_rpc_target(inner(1, 2), ')).activeParameter, 1);
    assert.equal(await signature('test_rpc_target()'), null);
    assert.equal(await signature('unknown('), null);
    assert.equal(await signature('test_rpc_target(function() local a, b = 1, 2; '), null);
    assert.equal(await signature('test_rpc_target(function() if true then unknown() end; '), null);
    assert.equal((await signature('test_rpc_target(function() test_rpc_target(')).activeParameter, 0);
    assert.equal(await signature('test_rpc_target(function() test_rpc_target() '), null);
    assert.equal((await signature('test_rpc_target(function() local a, b = 1, 2; end, ')).activeParameter, 1);
    const changed = await signature('test_rpc_target(', 'local function test_rpc_target(updated) end\n');
    assert.deepEqual(changed.signatures[0].parameters, [{ label: 'updated' }]);
    const empty = await signature('test_rpc_target(', 'local function test_rpc_target() end\n');
    assert.deepEqual(empty.signatures[0].parameters, []);
});

test('LSP stdio handles drafts, UTF-16 ranges, cancellation and close restoration', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const before = await client.rawRequest('workspace/symbol', { query: '' });
    assert.equal(before.error.code, -32002);
    await initialize(client, [client.project]);
    const uri = pathToFileURL(join(client.project, 'sample.lua')).href;
    const source = 'local marker = "中😀"; function draft() end\r\n';
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'lua', version: 1, text: source } });
    const symbols = await client.request('textDocument/documentSymbol', { textDocument: { uri } });
    const draft = symbols.find((symbol) => symbol.name === 'draft');
    assert.equal(draft.selectionRange.start.character, source.indexOf('draft'));
    assert.equal(draft.selectionRange.end.character, source.indexOf('draft') + 'draft'.length);
    assert.deepEqual((await client.request('workspace/symbol', { query: 'saved' })), []);
    assert.equal((await client.request('workspace/symbol', { query: 'draft' }))[0].name, 'draft');
    assert.equal(await readFile(join(client.project, 'sample.lua'), 'utf8'), 'function saved() end\n');
    client.notify('textDocument/didChange', { textDocument: { uri, version: 2 }, contentChanges: [{ text: 'function renamed() end' }] });
    assert.equal((await client.request('textDocument/documentSymbol', { textDocument: { uri } }))[0].name, 'renamed');
    client.notify('textDocument/didChange', { textDocument: { uri, version: 1 }, contentChanges: [{ text: 'function stale() end' }] });
    assert.equal((await client.request('textDocument/documentSymbol', { textDocument: { uri } }))[0].name, 'renamed');
    const readyDeadline = Date.now() + 10000;
    while (!client.notifications.some((msg) => msg.params?.value?.kind === 'end') && Date.now() < readyDeadline) {
        await new Promise((resolve) => setTimeout(resolve, 10));
    }
    assert.ok(client.notifications.some((msg) => msg.params?.value?.kind === 'end'));
    const id = client.id(), cancelled = client.response(id);
    client.child.stdin.write(Buffer.concat([frame({ id, method: 'workspace/symbol', params: { query: 'renamed' } }),
        frame({ method: '$/cancelRequest', params: { id } })]));
    assert.equal((await cancelled).error.code, -32800);
    assert.equal((await client.request('workspace/symbol', { query: 'renamed' })).length, 1);
    client.notify('textDocument/didClose', { textDocument: { uri } });
    assert.equal((await client.request('textDocument/documentSymbol', { textDocument: { uri } }))[0].name, 'saved');
    const newUri = pathToFileURL(join(client.project, 'missing.lua')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri: newUri, languageId: 'lua', version: 1, text: 'function unsaved() end' } });
    assert.equal((await client.request('workspace/symbol', { query: 'unsaved' }))[0].name, 'unsaved');
});

test('LSP parses unknown suffixes through every navigation phase without learning the suffix', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await writeFile(join(client.project, 'api.h'), 'int unknown_api(int);\n');
    await writeFile(join(client.project, 'api.c'), '#include "api.h"\nint unknown_api(int n) { return n; }\n');
    const source = '#include "api.h"\nint unknown_caller() { return unknown_api(1); }\n';
    await writeFile(join(client.project, 'use.fragment'), source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(join(client.project, 'use.fragment')).href;
    const params = { textDocument: { uri }, position: { line: 1, character: 32 } };
    for (const languageId of ['cpp', 'c', 'plaintext']) {
        client.notify('textDocument/didOpen', { textDocument: { uri, languageId, version: 1, text: source } });
        for (let i = 0; i < 2; i++) {
            const result = await client.request('textDocument/definition', params);
            assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), join(client.project, 'api.c'));
        }
        client.notify('textDocument/didClose', { textDocument: { uri } });
    }
    const luaUri = pathToFileURL(join(client.project, 'other.fragment')).href;
    const lua = 'local function unknown_lua() end\nunknown_lua()\n';
    client.notify('textDocument/didOpen', { textDocument: { uri: luaUri, languageId: 'plaintext', version: 1, text: lua } });
    const result = await client.request('textDocument/definition', { textDocument: { uri: luaUri }, position: { line: 1, character: 3 } });
    assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), fileURLToPath(luaUri)); assert.equal(result[0].range.start.line, 0);
});

test('LSP returns only macro definitions for fragments with no include context', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    for (let i = 1; i <= 4; i++) {
        await mkdir(join(client.project, 'version' + i));
        await writeFile(join(client.project, 'version' + i, 'api.h'), '#define api_replace(L,n) copy_stack(L,n)\n');
    }
    const calls = Array.from({ length: 100 }, (_, i) => `void use_${i}() { api_replace(0,1); }`).join('\n');
    await writeFile(join(client.project, 'calls.cpp'), calls);
    const text = 'void FragmentUse() { api_replace(0,1); }\n';
    await writeFile(join(client.project, 'base.fragment'), text);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(join(client.project, 'base.fragment')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'cpp', version: 1, text } });
    const position = { textDocument: { uri }, position: { line: 0, character: text.indexOf('api_replace') + 2 } };
    for (let i = 0; i < 3; i++) {
        const result = await client.request('textDocument/definition', position);
        assert.equal(result.length, 4);
        for (const target of result) {
            assert.match(fileURLToPath(target.uri), /version[1-4][\\/]api\.h$/);
            assert.equal(target.range.start.line, 0);
        }
    }
    const warnings = client.notifications.filter(msg => msg.method === 'window/showMessage');
    assert.deepEqual(warnings, []);
    assert.deepEqual(await client.request('textDocument/references', { ...position, context: { includeDeclaration: false } }), []);
});

test('LSP suggests distant definitions only after strict lookup fails', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    for (const dir of ['one', 'two', 'use']) await mkdir(join(client.project, dir));
    for (const dir of ['one', 'two']) await writeFile(join(client.project, dir, 'api.c'), 'int DistantCandidate() { return 1; }\n');
    await writeFile(join(client.project, 'two', 'private.c'), 'static int DistantCandidate() { return 0; }\n');
    const source = 'void run() { DistantCandidate(); }\n';
    await writeFile(join(client.project, 'use', 'main.cpp'), source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(join(client.project, 'use', 'main.cpp')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'cpp', version: 1, text: source } });
    const params = { textDocument: { uri }, position: { line: 0, character: 15 } };
    let targets = await client.request('textDocument/definition', params);
    assert.deepEqual(targets.map(target => fileURLToPath(target.uri)),
        ['one', 'two'].map(dir => join(client.project, dir, 'api.c')));
    assert.deepEqual(await client.request('textDocument/references', { ...params, context: { includeDeclaration: true } }), []);
    const targetUri = targets[0].uri;
    client.notify('textDocument/didOpen', { textDocument: { uri: targetUri, languageId: 'c', version: 1,
        text: '\n\nint DistantCandidate() { return 2; }\n' } });
    targets = await client.request('textDocument/definition', params);
    assert.equal(targets[0].range.start.line, 2);
    client.notify('textDocument/didClose', { textDocument: { uri: targetUri } });
    targets = await client.request('textDocument/definition', params);
    assert.equal(targets[0].range.start.line, 0);
    await writeFile(join(client.project, '.codeoutline.json'), JSON.stringify({ includePaths: [] }));
    assert.deepEqual(await client.request('textDocument/definition', params), []);
});

test('LSP prefers resolved imports and keeps all BM25 hits for unresolved members', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const files = [
        'a/other.lua', 'a/queue.lua', 'queue/other.lua', 'z/pkg/queue/automatic.lua',
    ];
    for (const file of files) {
        await mkdir(join(client.project, file.slice(0, file.lastIndexOf('/'))), { recursive: true });
        await writeFile(join(client.project, file), 'local M = {}\nfunction M.finish() end\nreturn M\n');
    }
    const call = 'function run() queue.finish() end';
    const guard = "local queue = ready() and require('pkg.queue.automatic')";
    const source = `${guard} or pick_queue()\n${call}\n`;
    const entry = join(client.project, 'worker.lua');
    await writeFile(entry, source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(entry).href;
    const definition = async () => (await client.request('textDocument/definition', {
        textDocument: { uri }, position: { line: 1, character: call.indexOf('finish') + 2 },
    })).map((target) => fileURLToPath(target.uri));
    const imported = join(client.project, files[3]);
    assert.deepEqual(await definition(), []);
    const deadline = Date.now() + 7500;
    let ranked = [];
    while (!ranked.length && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 30));
        ranked = await definition();
    }
    assert.deepEqual(new Set(ranked), new Set([...files.map((file) => join(client.project, file)), entry]));
    client.notify('textDocument/didOpen', { textDocument: {
        uri, languageId: 'lua', version: 1, text: `${guard}\n${call}\n`,
    } });
    assert.deepEqual(await definition(), [imported]);
    client.notify('textDocument/didChange', { textDocument: { uri, version: 2 },
        contentChanges: [{ text: `local require = custom_loader; ${guard}\n${call}\n` }] });
    assert.deepEqual(await definition(), ranked);
    client.notify('textDocument/didChange', { textDocument: { uri, version: 3 },
        contentChanges: [{ text: `${guard}; queue = pick_queue()\n${call}\n` }] });
    assert.deepEqual(await definition(), ranked);
});

test('LSP offers qualified member alternatives without jumping to a lone weak match', async (t) => {
    const client = await start(t);
    const caller = join(client.project, 'caller.lua');
    const owner = join(client.project, 'owner.lua');
    const lines = ['local obj = make()', 'obj:uniqueStamp()', 'obj:qualifiedStamp()', 'obj:sharedStamp()'];
    await writeFile(caller, lines.join('\n'));
    await writeFile(owner, [
        'function OnlyOwner:uniqueStamp() end',
        'function obj:qualifiedStamp() end',
        'function obj:sharedStamp() end',
        'function obj:sharedStamp() end',
        'function OnlyOwner:sharedStamp() end',
    ].join('\n'));
    await initialize(client, [client.project]);
    await indexed(client);
    const request = (method, line) => client.request(`textDocument/${method}`, {
        textDocument: { uri: pathToFileURL(caller).href }, position: { line, character: 5 },
    });
    assert.deepEqual(await request('definition', 1), []);
    assert.deepEqual(await request('definition', 2), []);
    assert.match((await request('hover', 1)).contents.value, /Definition candidate/);
    assert.match((await request('hover', 2)).contents.value, /Definition candidate/);
    assert.deepEqual((await request('definition', 3)).map((hit) => [fileURLToPath(hit.uri), hit.range.start.line]),
        [[owner, 2], [owner, 3]]);
});

test('LSP carries the Lua receiver prefix into BM25 before the shortlist is cut', { timeout: 30000 }, async (t) => {
    const client = await start(t, { isolatedCache: true });
    const decoys = Array.from({ length: 260 }, (_, i) => `class Decoy${i} { finish() {} }`).join('\n');
    await writeFile(join(client.project, 'finish.js'), decoys);
    const directory = join(client.project, 'z', 'cache');
    await mkdir(directory, { recursive: true });
    const target = join(directory, 'automatic.lua');
    await writeFile(target, 'function cache.finish() end\nfunction cache.finish() end\n');
    const source = 'function run() cache.finish() end';
    const origin = join(client.project, 'worker.lua');
    await writeFile(origin, source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(origin).href;
    const lookup = () => client.request('textDocument/definition', {
        textDocument: { uri }, position: { line: 0, character: source.indexOf('finish') + 2 },
    });
    assert.deepEqual(await lookup(), []);
    assert.ok(!client.notifications.some((msg) => /BM25/i.test(msg.params?.message ?? '')));
    let hits = [];
    const deadline = Date.now() + 7500;
    while (!hits.length && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 30));
        hits = await lookup();
    }
    assert.deepEqual(hits.map((hit) => fileURLToPath(hit.uri)), [target, target], client.logs());
    client.notify('textDocument/didOpen', { textDocument: {
        uri, languageId: 'lua', version: 1, text: source.replace('cache.finish', 'other.finish'),
    } });
    const fallback = await lookup();
    assert.ok(fallback.some((hit) => fileURLToPath(hit.uri) === join(client.project, 'finish.js')));
});

test('LSP Lua member jumps stay within a known receiver origin', { timeout: 30000 }, async (t) => {
    const client = await start(t, { isolatedCache: true });
    const decoys = Array.from({ length: 260 }, (_, i) => `function Decoy${i}.load() end`).join('\n');
    await writeFile(join(client.project, 'a.lua'), `function a.load() end\n${decoys}\n`);
    const dir = join(client.project, 'z', 'storage');
    await mkdir(dir, { recursive: true });
    const target = join(dir, 'cache.lua');
    await writeFile(target, 'function a.load() end\nreturn {}\n');
    const call = 'function run() a.load() end';
    const source = `local cache = require('storage.cache')\nlocal a = cache\n${call}\n`;
    const entry = join(client.project, 'worker.lua');
    await writeFile(entry, source);
    await initialize(client, [client.project]); await indexed(client);
    const lookup = () => client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(entry).href },
        position: { line: 2, character: call.indexOf('load') + 2 },
    });
    const hits = await lookup();
    assert.deepEqual(hits.map((hit) => fileURLToPath(hit.uri)), [target], client.logs());
    client.notify('textDocument/didOpen', { textDocument: {
        uri: pathToFileURL(target).href, languageId: 'lua', version: 1,
        text: 'local function load() end\n'.repeat(260) + 'return {}\n',
    } });
    const fallback = await lookup();
    assert.deepEqual(fallback, [], client.logs());
});

test('LSP uses a ready BM25 snapshot only to rank overflow before truncation', { timeout: 30000 }, async (t) => {
    const client = await start(t, { isolatedCache: true });
    const candidates = join(client.project, 'candidates.lua');
    const definitions = [
        ...Array(9).fill('function missing_receiver.load() return 0 end'),
        'function missing_receiver.load() return load(), load(), load() end',
        ...Array(7).fill('function missing_receiver.finish() return 0 end'),
        'function missing_receiver.finish() return finish(), finish(), finish() end',
    ];
    await writeFile(candidates, definitions.join('\n') + '\n');
    const calls = ['function run() missing_receiver.load() end',
        'function stop() missing_receiver.finish() end', 'local value = trigger_snapshot'];
    const entry = join(client.project, 'worker.lua');
    await writeFile(entry, calls.join('\n') + '\n');
    const native = [];
    for (let i = 0; i < 10; i++) {
        const dir = join(client.project, `native${i}`);
        await mkdir(dir);
        const file = join(dir, 'api.c');
        native.push(file);
        const value = i === 9 ? 'DistantLoad() + DistantLoad() + DistantLoad()' : '0';
        await writeFile(file, `int DistantLoad() { return ${value}; }\n`);
    }
    const nativeDir = join(client.project, 'use');
    await mkdir(nativeDir);
    const nativeSource = 'void run() { DistantLoad(); }';
    const nativeEntry = join(nativeDir, 'main.cpp');
    await writeFile(nativeEntry, nativeSource + '\n');
    await initialize(client, [client.project]); await indexed(client);
    const lookup = (line, name) => client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(entry).href },
        position: { line, character: calls[line].indexOf(name) + 2 },
    });
    const original = await lookup(0, 'load');
    assert.equal(original.length, 8);
    assert.ok(original.every((hit) => hit.range.start.line < 9));
    await assert.rejects(readFile(client.cache + '.bm25'), { code: 'ENOENT' });
    assert.deepEqual(await lookup(2, 'trigger_snapshot'), []);
    const deadline = Date.now() + 7500;
    let ranked = original;
    while (ranked[0].range.start.line !== 9 && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 30));
        ranked = await lookup(0, 'load');
    }
    assert.equal(ranked.length, 8);
    assert.equal(ranked[0].range.start.line, 9, client.logs());
    assert.deepEqual((await lookup(1, 'finish')).map((hit) => hit.range.start.line),
        [10, 11, 12, 13, 14, 15, 16, 17]);
    const nativeHits = await client.request('textDocument/definition', {
        textDocument: { uri: pathToFileURL(nativeEntry).href },
        position: { line: 0, character: nativeSource.indexOf('DistantLoad') + 2 },
    });
    assert.equal(nativeHits.length, 4, JSON.stringify(nativeHits));
    assert.equal(fileURLToPath(nativeHits[0].uri), native[9], client.logs());
    const broken = await readFile(client.cache + '.bm25');
    broken.fill(0x21, broken.length - 16);
    await writeFile(client.cache + '.bm25', broken);
    assert.deepEqual(await lookup(0, 'load'), original);
});

test('LSP navigates ambiguous proxy macros and respects include path changes and drafts', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const header = '#ifndef PROXY_H\n#define PROXY_H\n#define api_rawgeti proxy->api_rawgeti\n#endif\n';
    for (const dir of ['one', 'two']) {
        await mkdir(join(client.project, dir));
        await writeFile(join(client.project, dir, 'proxy.h'), header);
    }
    const source = '#include <proxy.h>\nvoid run() { api_rawgeti(1); }\n';
    await writeFile(join(client.project, 'use.cpp'), source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(join(client.project, 'use.cpp')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'cpp', version: 1, text: source } });
    const definition = () => client.request('textDocument/definition', { textDocument: { uri },
        position: { line: 1, character: 15 } });
    for (let i = 0; i < 3; i++) {
        const targets = await definition();
        assert.deepEqual(targets.map(target => fileURLToPath(target.uri)),
            ['one', 'two'].map(dir => join(client.project, dir, 'proxy.h')));
        for (const target of targets) assert.equal(target.range.start.line, 2);
    }
    const config = join(client.project, '.codeoutline.json');
    await writeFile(config, JSON.stringify({ includePaths: ['two', 'one'] }));
    let targets = await definition();
    assert.equal(targets.length, 1); assert.equal(fileURLToPath(targets[0].uri), join(client.project, 'two', 'proxy.h'));
    const targetUri = targets[0].uri;
    client.notify('textDocument/didOpen', { textDocument: { uri: targetUri, languageId: 'c', version: 1, text: '\n' + header } });
    targets = await definition(); assert.equal(targets.length, 1); assert.equal(targets[0].range.start.line, 3);
    client.notify('textDocument/didClose', { textDocument: { uri: targetUri } });
    targets = await definition(); assert.equal(targets[0].range.start.line, 2);
    await writeFile(config, JSON.stringify({ includePaths: [] }));
    targets = await definition();
    assert.deepEqual(targets.map(target => fileURLToPath(target.uri)),
        ['one', 'two'].map(dir => join(client.project, dir, 'proxy.h')),
        'an explicit include path miss offers unconfirmed macro candidates');
    for (const target of targets) assert.equal(target.range.start.line, 2);
});

test('LSP macro navigation bursts preserve following ordinary definitions', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const source = '#include "api.h"\nvoid run(void) { api_push(); api_pcall(); api_push(); }\n';
    await writeFile(join(client.project, 'api.h'), 'void api_push(void);\n#if UNKNOWN_BUILD\n#define api_pcall() api_push()\n#endif\n');
    await writeFile(join(client.project, 'api.c'), '#include "api.h"\nvoid api_push(void) {}\n');
    await writeFile(join(client.project, 'use.c'), source);
    await initialize(client, [client.project]);
    await indexed(client);
    const uri = pathToFileURL(join(client.project, 'use.c')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'c', version: 1, text: source } });
    const params = name => ({ textDocument: { uri }, position: { line: 1,
        character: source.split('\n')[1].indexOf(name) } });
    const push = params('api_push'), pcall = params('api_pcall');
    const before = await client.request('textDocument/definition', push);
    assert.equal(before.length, 1); assert.equal(fileURLToPath(before[0].uri), join(client.project, 'api.c'));
    const requests = Array.from({ length: 40 }, (_, i) => client.request('textDocument/definition', {
        ...pcall, position: { ...pcall.position, character: pcall.position.character + i % 'api_pcall'.length },
    }));
    const following = client.request('textDocument/definition', push);
    for (const targets of await Promise.all(requests)) {
        assert.equal(targets.length, 1); assert.equal(fileURLToPath(targets[0].uri), join(client.project, 'api.h'));
        assert.equal(targets[0].range.start.line, 2);
    }
    assert.deepEqual(await following, before);
});

test('LSP indexing accepts split frames and deduplicates nested workspace roots', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const sub = join(client.project, 'sub');
    await mkdir(sub);
    await writeFile(join(sub, 'nested.lua'), 'function nested_symbol() end\n');
    const id = client.id(), result = client.response(id);
    const message = frame({ id, method: 'initialize', params: { capabilities: {},
        workspaceFolders: [client.project, sub].map((path) => ({ uri: pathToFileURL(path).href, name: 'root' })) } });
    client.child.stdin.write(message.subarray(0, 7));
    await new Promise((resolve) => setTimeout(resolve, 20));
    client.child.stdin.write(message.subarray(7));
    assert.equal((await result).result.serverInfo.name, 'codeoutline');
    client.notify('initialized');
    let symbols = [];
    const deadline = Date.now() + 10000;
    while (!symbols.length && Date.now() < deadline) {
        symbols = await client.request('workspace/symbol', { query: 'nested_symbol' });
        if (!symbols.length) await new Promise((resolve) => setTimeout(resolve, 20));
    }
    assert.equal(symbols.length, 1, client.logs());
    assert.equal(fileURLToPath(symbols[0].location.uri), join(sub, 'nested.lua'));
    assert.equal(symbols[0].location.range.start.character, 9);
    client.notify('workspace/didChangeWorkspaceFolders', { event: { removed: [
        { uri: pathToFileURL(client.project).href }], added: [] } });
    assert.equal((await client.request('workspace/symbol', { query: 'saved' })).length, 0);
});

test('LSP returns JSON null for shutdown and ignores late initialized notifications', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await initialize(client, [client.project]);
    assert.equal(await client.request('shutdown'), null);
    client.notify('initialized');
    const after = await client.rawRequest('workspace/symbol', { query: '' });
    assert.equal(after.error.code, -32600);
    const exit = once(client.child, 'exit');
    client.notify('exit');
    assert.equal((await exit)[0], 0);
});

test('LSP accepts null params and answers invalid requests by id', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await initialize(client, [client.project]);
    // Array params are invalid; the error must carry the id, or the client waits forever.
    const invalid = await client.rawRequest('workspace/symbol', [{ query: '' }]);
    assert.equal(invalid.error.code, -32600);
    const shutdown = await client.rawRequest('shutdown', null);
    assert.equal(shutdown.error, undefined, JSON.stringify(shutdown.error));
    assert.equal(shutdown.result, null);
    const exit = once(client.child, 'exit');
    client.child.stdin.write(frame({ method: 'exit', params: null }));
    assert.equal((await exit)[0], 0);
});

test('LSP reports indexing progress and refreshes saved files without a query-triggered scan', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    await initialize(client, [client.project]);
    const deadline = Date.now() + 10000;
    while (!client.notifications.some((msg) => msg.method === '$/progress' && msg.params.value.kind === 'end')
        && Date.now() < deadline) await new Promise((resolve) => setTimeout(resolve, 20));
    const progress = client.notifications.filter((msg) => msg.method === '$/progress');
    assert.deepEqual(progress.map((msg) => msg.params.value.kind), ['begin', 'end'], client.logs());
    assert.equal(progress[0].params.token, progress[1].params.token);
    assert.equal((await client.request('workspace/symbol', { query: 'saved' })).length, 1);
    await writeFile(join(client.project, 'sample.lua'), 'function external_change() end\n');
    client.notify('textDocument/didSave', { textDocument: { uri: pathToFileURL(join(client.project, 'sample.lua')).href } });
    let symbols = [];
    while (!symbols.length && Date.now() < deadline) {
        symbols = await client.request('workspace/symbol', { query: 'external_change' });
        if (!symbols.length) await new Promise((resolve) => setTimeout(resolve, 20));
    }
    assert.equal(symbols.length, 1, client.logs());
    assert.equal((await client.request('workspace/symbol', { query: 'saved' })).length, 0);
    await writeFile(join(client.project, 'new.lua'), 'function watcher_created() end\n');
    const refreshDeadline = Date.now() + 10000;
    symbols = [];
    while (!symbols.length && Date.now() < refreshDeadline) {
        symbols = await client.request('workspace/symbol', { query: 'watcher_created' });
        if (!symbols.length) await new Promise((resolve) => setTimeout(resolve, 100));
    }
    assert.equal(symbols.length, 1, 'external creation refreshes without a client notification');
});

test('LSP answers local queries while a real background index is still running', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const source = Array.from({ length: 6000 }, (_, i) => `function background_${i}() return ${i} end\n`).join('');
    for (let i = 0; i < 24; i++) await writeFile(join(client.project, `large_${i}.lua`), source);
    await initialize(client, [client.project]);
    const draftUri = pathToFileURL(join(client.project, 'draft.lua')).href;
    client.notify('textDocument/didOpen', { textDocument: { uri: draftUri, languageId: 'lua', version: 1,
        text: 'function immediate_draft() end' } });
    const workspaceStart = Date.now();
    const early = await client.request('workspace/symbol', { query: 'immediate_draft' });
    assert.equal(early[0].name, 'immediate_draft');
    assert.ok(!client.notifications.some((msg) => msg.params?.value?.kind === 'end'),
        'workspace symbols must return drafts before the background index finishes');
    t.diagnostic(`workspace/symbol during indexing: ${Date.now() - workspaceStart}ms`);
    const uri = 'untitled:local-draft';
    client.notify('textDocument/didOpen', { textDocument: { uri, languageId: 'lua', version: 1, text: 'function interactive() end' } });
    const timings = [];
    let duringIndex = 0;
    for (let i = 0; i < 20; i++) {
        const before = Date.now();
        const result = await client.request('textDocument/documentSymbol', { textDocument: { uri } });
        timings.push(Date.now() - before);
        assert.equal(result[0].name, 'interactive');
        if (client.notifications.some((msg) => msg.params?.value?.kind === 'begin')
            && !client.notifications.some((msg) => msg.params?.value?.kind === 'end')) duringIndex++;
    }
    assert.ok(duringIndex > 0, 'document query completes before project indexing');
    assert.ok(Math.max(...timings) < 2000, 'local queries do not wait for the complete index');
    const deadline = Date.now() + 10000;
    while (!client.notifications.some((msg) => msg.params?.value?.kind === 'end') && Date.now() < deadline) {
        await new Promise((resolve) => setTimeout(resolve, 20));
    }
    const indexed = await client.request('workspace/symbol', { query: 'background_5999' });
    assert.equal(indexed.length, 24, 'the background job completes and publishes all files');
    assert.ok(client.notifications.some((msg) => msg.params?.value?.kind === 'end'));
    timings.sort((a, b) => a - b);
    t.diagnostic(`24 files / 144000 functions: documentSymbol p95=${timings[18]}ms, max=${timings[19]}ms`);
});


test('LSP shares Go implicit implementations and promoted methods across draft edits', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const types = join(client.project, 'types.go'), methods = join(client.project, 'methods.go'), use = join(client.project, 'use.go');
    await writeFile(types, 'package demo\ntype Reader interface { Read([]byte) (int, error) }\ntype Base struct {}\ntype Wrapper struct { *Base }\n');
    const implementation = 'package demo\nfunc (b *Base) Read(p []byte) (int, error) { return 0, nil }\n';
    await writeFile(methods, implementation);
    const source = 'package demo\nfunc use(r Reader, w Wrapper) { r.Read(nil); w.Read(nil) }\n';
    await writeFile(use, source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(use).href, target = pathToFileURL(methods).href;
    const position = symbol => ({ line: 1, character: source.split('\n')[1].indexOf(symbol) + 2 });
    const definition = await client.request('textDocument/definition', { textDocument: { uri }, position: position('w.Read') });
    assert.equal(definition.length, 1); assert.equal(fileURLToPath(definition[0].uri), methods);
    const implementations = await client.request('textDocument/implementation', { textDocument: { uri }, position: position('r.Read') });
    assert.equal(implementations.length, 1); assert.equal(fileURLToPath(implementations[0].uri), methods);
    client.notify('textDocument/didOpen', { textDocument: { uri: target, languageId: 'go', version: 1, text: implementation } });
    client.notify('textDocument/didChange', { textDocument: { uri: target, version: 2 }, contentChanges: [
        { text: 'package demo\nfunc (b *Base) Read(p []byte) string { return "" }\n' },
    ] });
    const changed = await client.request('textDocument/implementation', { textDocument: { uri }, position: position('r.Read') });
    assert.deepEqual(changed, []);
    client.notify('textDocument/didClose', { textDocument: { uri: target } });
    const restored = await client.request('textDocument/implementation', { textDocument: { uri }, position: position('r.Read') });
    assert.equal(restored.length, 1); assert.equal(fileURLToPath(restored[0].uri), methods);
});

test('LSP resolves channel range elements from multiple return values within one second', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const target = join(client.project, 'api.go'), use = join(client.project, 'server.go');
    await writeFile(target, 'package demo\ntype NewChannel interface { Accept() (int, <-chan *Request, error) }\ntype Request struct {}\nfunc (*Request) Reply(ok bool, payload []byte) error { return nil }\n');
    const source = 'package demo\nfunc Handle(c NewChannel) {\n _, reqs, err := c.Accept()\n for req := range reqs { _ = req.Reply(false, nil) }\n}\n';
    await writeFile(use, source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(use).href, timings = [];
    for (let i = 0; i < 7; i++) {
        const before = Date.now();
        const result = await client.request('textDocument/definition', { textDocument: { uri },
            position: { line: 3, character: source.split('\n')[3].indexOf('Reply') + 1 } });
        timings.push(Date.now() - before);
        assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), target);
        assert.equal(result[0].range.start.line, 3);
    }
    assert.ok(Math.max(...timings) < 1000, `range definition timings: ${timings}`);
    t.diagnostic(`range definition round trips: ${timings.join(',')}ms`);
});

test('LSP navigates methods on Go call results within one second', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const target = join(client.project, 'manager.go'), use = join(client.project, 'server.go');
    await writeFile(target, 'package demo\ntype Manager struct {}\nfunc GetManager() *Manager { return nil }\nfunc (*Manager) IsChild() bool { return false }\n');
    const source = 'package demo\nfunc NewServer() { if GetManager().IsChild() {} }\n';
    await writeFile(use, source);
    await initialize(client, [client.project]); await indexed(client);
    const uri = pathToFileURL(use).href, timings = [];
    for (let i = 0; i < 7; i++) {
        const before = Date.now();
        const result = await client.request('textDocument/definition', { textDocument: { uri },
            position: { line: 1, character: source.split('\n')[1].indexOf('IsChild') + 1 } });
        timings.push(Date.now() - before);
        assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), target);
        assert.equal(result[0].range.start.line, 3);
    }
    assert.ok(Math.max(...timings) < 1000, `call-result timings: ${timings}`);
    t.diagnostic(`call-result definition round trips: ${timings.join(',')}ms`);
});

test('LSP narrows C and C++ call-result members within one second', { timeout: 30000 }, async (t) => {
    const client = await start(t);
    const header = join(client.project, 'api.hpp'), use = join(client.project, 'use.cpp');
    await writeFile(header, 'struct Manager { void Run() {} };\nstruct Other { void Run() {} };\nManager* Factory();\n');
    const source = '#include "api.hpp"\nvoid Use() { Factory()->Run(); }\n';
    await writeFile(use, source);
    const cHeader = join(client.project, 'c_api.h'), cUse = join(client.project, 'use.c');
    await writeFile(cHeader, 'struct Record { int value; };\nstruct COther { int value; };\nstruct Record* CFactory(void);\n');
    const cSource = '#include "c_api.h"\nvoid CUse(void) { int n = CFactory()->value; }\n';
    await writeFile(cUse, cSource);
    await initialize(client, [client.project]); await indexed(client);
    const timings = [];
    for (const [path, target, text, symbol] of [[use, header, source, 'Run'], [cUse, cHeader, cSource, 'value']]) {
        for (let i = 0; i < 7; i++) {
            const before = Date.now();
            const result = await client.request('textDocument/definition', { textDocument: { uri: pathToFileURL(path).href },
                position: { line: 1, character: text.split('\n')[1].indexOf(symbol) + 1 } });
            timings.push(Date.now() - before);
            assert.equal(result.length, 1); assert.equal(fileURLToPath(result[0].uri), target);
            assert.equal(result[0].range.start.line, 0);
        }
    }
    assert.ok(Math.max(...timings) < 1000, `C/C++ call-result timings: ${timings}`);
    t.diagnostic(`C/C++ call-result definition round trips: ${timings.join(',')}ms`);
});

test('LSP exit without shutdown fails and truncated frames fail on EOF', { timeout: 30000 }, async (t) => {
    for (const mode of ['exit', 'partial']) {
        const client = await start(t);
        const exit = once(client.child, 'exit');
        if (mode === 'exit') client.notify('exit');
        else client.child.stdin.end('Content-Length: 100\r\n\r\n{');
        assert.equal((await exit)[0], 1);
    }
});

test('LSP project switches exit with paused log readers during indexing and warming', { timeout: 40000 }, async (t) => {
    const timings = [];
    for (let cycle = 0; cycle < 5; cycle++) {
        const client = await start(t);
        // Force real parse workers as well as the index and update threads.
        const source = Array.from({ length: 100 }, (_, i) => `function f${i}() return f${i + 1}() end`).join('\n');
        await Promise.all(Array.from({ length: 64 }, (_, i) =>
            writeFile(join(client.project, `worker${i}.lua`), source)));
        await initialize(client, [client.project]);
        const limit = Date.now() + 10000;
        while (!client.logs().includes('pass started:') && Date.now() < limit) {
            await new Promise((resolve) => setTimeout(resolve, 5));
        }
        assert.match(client.logs(), /pass started:/);
        if (cycle >= 2) {
            await indexed(client);
            client.notify('textDocument/didOpen', { textDocument: {
                uri: pathToFileURL(join(client.project, 'worker0.lua')).href,
                languageId: 'lua', version: 1, text: source } });
        }
        client.child.stderr.pause();
        const exit = once(client.child, 'exit'), began = Date.now();
        let timer;
        try {
            if (cycle % 2) client.child.stdin.end();
            else { assert.equal(await client.request('shutdown'), null); client.notify('exit'); }
            const result = await Promise.race([exit, new Promise((_, reject) => {
                timer = setTimeout(() => reject(new Error(`project switch ${cycle} left LSP ${client.child.pid} alive`)), 5000);
            })]);
            assert.equal(result[0], 0);
            timings.push(Date.now() - began);
        } finally { clearTimeout(timer); client.child.stderr.resume(); }
        assert.doesNotMatch(client.logs(), /\[xpoll\] poll error/);
    }
    t.diagnostic(`Five project shutdowns released all child processes: ${timings.join(',')}ms`);
});
