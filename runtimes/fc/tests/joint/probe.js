// VS Code Extension Development Host test. The real C/C++ extension runs both GDBs.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const exec = require('node:util').promisify(require('node:child_process').execFile);
const vscode = require('vscode');
const {debug, workspace} = vscode;
const log = text => fs.appendFileSync(process.env.FC_JOINT_LOG, text + '\n');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
async function waitFor(predicate, label) {
    for (let i = 0; i < 250; i++) {
        if (predicate()) return;
        await delay(200);
    }
    throw new Error('Timeout waiting for ' + label);
}

exports.run = async () => {
    const folder = name => workspace.workspaceFolders.find(w => w.name === name);
    const root = folder('fc-debug');
    const cli = (...args) => exec(path.join(root.uri.fsPath, 'dev.sh'), args, {timeout: 65000});
    const read = block => cli('exec', 'dd', 'if=/dev/vda', 'iflag=direct', 'of=/dev/null',
                              'bs=4096', 'skip=' + block, 'count=1');
    const guest = 'FC Joint: Guest Linux', vmm = 'FC Joint: Firecracker';
    const sessions = new Map(), ended = new Set(), stops = [];
    const tracker = debug.registerDebugAdapterTrackerFactory('cppdbg', {
        createDebugAdapterTracker(session) {
            sessions.set(session.name, session);
            return {onDidSendMessage(message) {
                if (message.event === 'stopped') stops.push([session, message.body.threadId]);
            }};
        }
    });
    const listener = debug.onDidTerminateDebugSession(s => {
        ended.add(s.name);
        log('Stopped ' + s.name);
    });

    async function breakpoint(file, text, condition) {
        const lines = fs.readFileSync(file.fsPath, 'utf8').split('\n');
        const line = lines.findIndex(l => l.trim() === text);
        assert(line >= 0, 'Missing source line ' + text);
        const bp = new vscode.SourceBreakpoint(new vscode.Location(file, new vscode.Position(line, 0)), true, condition);
        debug.addBreakpoints([bp]);
        await delay(750);
        return bp;
    }

    async function hit(name, fn, file, expressions) {
        await waitFor(() => stops.length || ended.size, fn);
        const [session, threadId] = stops.shift() || [];
        assert.equal(session?.name, name);
        const {stackFrames: [frame]} = await session.customRequest('stackTrace', {threadId, levels: 1});
        log(name + ' ' + frame.name + ' line ' + frame.line);
        assert(frame.name.includes(fn));
        if (file) assert.equal(frame.source.path, file.fsPath);
        for (const [expression, expected] of Object.entries(expressions)) {
            const {result} = await session.customRequest('evaluate', {expression, frameId: frame.id, context: 'watch'});
            log(expression + ' = ' + result);
            assert.equal(result, expected);
        }
        return () => session.customRequest('continue', {threadId});
    }

    try {
        assert(await debug.startDebugging(root, 'FC: Joint Firecracker + Guest Linux'));
        const boot = await hit(guest, 'start_kernel', null, {});
        await boot();
        let version;
        for (let i = 0; i < 35 && !ended.size; i++) {
            await delay(800);
            const result = await cli('exec', 'uname', '-r').catch(() => null);
            if (result) { version = result.stdout.trim(); break; }
        }
        assert.equal(version, '6.18.68');
        const config = JSON.parse((await cli('api', 'GET', '/machine-config')).stdout);
        log('Linux ' + version + ' ' + JSON.stringify(config));
        assert.equal(config.vcpu_count, 1);
        assert.equal(config.gdb_socket_path, '/var/tmp/fc-debug-config/joint-gdb.socket');

        // Let boot I/O settle and fault in dd before instrumenting the hot path.
        await delay(12000);
        await read(123455);
        const worker = vscode.Uri.joinPath(folder('firecracker-source').uri, 'src/vmm/src/devices/virtio/block/virtio/worker.rs');
        const driver = vscode.Uri.joinPath(folder('guest-linux').uri, 'drivers/block/virtio_blk.c');
        await breakpoint(worker, 'request.rate_limit(&mut rate_limiter)', 'request.sector == 987648');
        const bp = await breakpoint(driver, 'if (vbr->sg_table.nents) {', 'vbr->out_hdr.sector == 987648');
        const io = read(123456).catch(error => ({error}));
        const submit = await hit(guest, 'virtblk_add_req', driver, {
            'vbr->out_hdr.sector': '987648', 'vbr->out_hdr.type': '0', 'vbr->sg_table.sgl->length': '4096'
        });
        debug.removeBreakpoints([bp]);
        await delay(700);
        await submit();
        const processQueue = await hit(vmm, 'process_queue', worker, {
            'request.sector': '987648', 'request.type as u32': '0', 'request.data_len': '4096'
        });
        await processQueue();
        const result = await io;
        if (result.error) throw result.error;
        log(result.stderr.trim());
        assert.match(result.stderr, /4096 bytes/);
        await debug.stopDebugging(sessions.get(guest));
        await waitFor(() => ended.has(guest) && ended.has(vmm), 'both debug sessions to stop');
        log('PASS');
    } catch (error) {
        log(error.stack);
        throw error;
    } finally {
        for (const [name, session] of sessions) {
            if (!ended.has(name)) await debug.stopDebugging(session);
        }
        listener.dispose();
        tracker.dispose();
    }
};
