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

    async function hit(name, fn, file, expressions, inspect) {
        await waitFor(() => stops.length || ended.size, fn);
        const [session, threadId] = stops.shift() || [];
        assert.equal(session?.name, name);
        const {stackFrames: [frame, caller]} = await session.customRequest('stackTrace', {threadId, levels: 2});
        log(name + ' ' + frame.name + ' line ' + frame.line);
        assert(frame.name.includes(fn));
        if (file) assert.equal(frame.source.path, file.fsPath);
        const evaluate = async expression => {
            const {result} = await session.customRequest('evaluate', {expression, frameId: frame.id, context: 'watch'});
            return result;
        };
        for (const [expression, expected] of Object.entries(expressions)) {
            const result = await evaluate(expression);
            log(expression + ' = ' + result);
            assert.equal(result, expected);
        }
        if (inspect) await inspect(evaluate, caller);
        return () => session.customRequest('continue', {threadId});
    }

    async function disk() {
        const read = block => cli('exec', 'dd', 'if=/dev/vda', 'iflag=direct', 'of=/dev/null',
                                  'bs=4096', 'skip=' + block, 'count=1');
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
    }

    async function network() {
        const driver = vscode.Uri.joinPath(folder('guest-linux').uri, 'drivers/net/virtio_net.c');
        const virtio = vscode.Uri.joinPath(folder('firecracker-source').uri, 'src/vmm/src/devices/virtio');
        const net = vscode.Uri.joinPath(virtio, 'net/device.rs');
        const iovec = vscode.Uri.joinPath(virtio, 'iovec.rs');
        const route = (await cli('exec', 'ip', '-4', 'route', 'show', 'default')).stdout;
        const gateway = route.match(/^default via ([0-9.]+)/m)?.[1];
        assert(gateway, 'Guest needs a default route to the Host TAP');
        const pathToHost = (await cli('exec', 'ip', '-4', 'route', 'get', gateway)).stdout;
        const guestIP = pathToHost.match(/\bsrc ([0-9.]+)/)?.[1];
        assert(guestIP, 'No Guest source address for the TAP gateway');
        // Populate the neighbour cache without matching the test frame length.
        await cli('exec', 'ping', '-4', '-n', '-c', '1', '-W', '3', gateway);
        await breakpoint(net, 'match frame_iovec.writev_to(tap) {', 'frame_iovec.len == 147');
        await breakpoint(iovec, 'let read = usize::try_from(ret).unwrap();', 'ret == 147');
        await breakpoint(driver, 'err = xmit_skb(sq, skb, !use_napi);', 'skb->len == 135');
        await breakpoint(driver, 'skb->protocol = eth_type_trans(skb, dev);', 'skb->len == 135');

        // Offsets are relative to Ethernet. The TAP read still includes 12 VNET bytes.
        const skb = n => '(int)skb->data[' + n + ']';
        const headers = n => 'headers[' + n + '] as u32';
        const tap = n => '(iovs[0].iov_base as *const u8)[' + (12 + n) + '] as u32';
        let id;
        const packet = (byte, type) => async (evaluate, caller) => {
            if (byte === tap) {
                assert(caller?.name.includes('read_from_mmds_or_tap'), 'Expected the VirtIO net RX path');
                assert(Number(await evaluate('iovs[0].iov_len')) >= 147);
            }
            const get = async n => Number(await evaluate(byte(n)));
            const word = async n => (await get(n)) * 256 + (await get(n + 1));
            const address = async n => [await get(n), await get(n + 1), await get(n + 2), await get(n + 3)].join('.');
            assert.equal(await word(12), 0x0800);
            assert.equal(await get(14), 0x45); // IPv4, no options
            assert.equal(await word(16), 121);
            assert.equal(await get(23), 1);    // ICMP
            assert.equal(await get(34), type);
            const src = await address(26), dst = await address(30);
            const identifier = await word(38), sequence = await word(40);
            log(src + ' -> ' + dst + ' ICMP type=' + type + ' id=' + identifier + ' seq=' + sequence);
            if (id === undefined) id = identifier;
            assert.equal(src, type === 8 ? guestIP : gateway);
            assert.equal(dst, type === 8 ? gateway : guestIP);
            assert.equal(identifier, id);
            assert.equal(sequence, 1);
            // TX headers end right after the ICMP header. Elsewhere check padding past the timestamp.
            if (byte !== headers) {
                assert.equal(await word(58), 0x4643);
                assert.equal(await word(60), 0x4e54);
            }
        };
        const ping = cli('net-ping').catch(error => ({error}));
        const send = await hit(guest, 'start_xmit', driver, {'skb->len': '135'}, packet(skb, 8));
        await send();
        const write = await hit(vmm, 'write_to_mmds_or_tap', net, {'frame_iovec.len': '147'}, packet(headers, 8));
        await write();
        const read = await hit(vmm, 'readv_from', iovec, {ret: '147'}, packet(tap, 0));
        await read();
        const receive = await hit(guest, 'virtnet_receive_done', driver, {'skb->len': '135'}, packet(skb, 0));
        await receive();
        const result = await ping;
        if (result.error) throw result.error;
        log(result.stdout.trim());
        assert.match(result.stdout, /1 packets transmitted, 1 received, 0% packet loss/);
    }

    async function vsock() {
        const driver = vscode.Uri.joinPath(folder('guest-linux').uri, 'net/vmw_vsock/virtio_transport.c');
        const device = vscode.Uri.joinPath(folder('firecracker-source').uri, 'src/vmm/src/devices/virtio/vsock/device.rs');
        const marker = 'FC-VSOCK-TRACE-2026';
        const request = JSON.stringify({version: 1, op: 'exec', exec: {cmd: 'printf', args: [marker]}});
        // The stream may combine the 5-byte Agent frame header with the JSON or deliver it separately.
        await breakpoint(device, 'queue.add_used(index, used_len).unwrap_or_else(|err| {', 'self.rx_packet.hdr.len > 64');
        await breakpoint(device, 'self.backend.send_pkt(&self.tx_packet);', 'self.tx_packet.hdr.len == 19');
        await breakpoint(driver, 'virtio_transport_recv_pkt(&virtio_transport, skb);', 'skb->len > 64');
        await breakpoint(driver, 'if (le64_to_cpu(hdr->dst_cid) == vsock->guest_cid) {', 'skb->len == 19');

        const agentPort = Number(process.env.FC_JOINT_AGENT_PORT);
        let hostPort, rxLength;
        const packet = (side, rx) => async evaluate => {
            const isGuest = side === guest;
            const pkt = rx ? 'self.rx_packet' : 'self.tx_packet';
            const hdr = isGuest ? '((struct virtio_vsock_hdr *)skb->head)->' : pkt + '.hdr.';
            const number = async expr => Number(await evaluate(expr));
            const len = await number(hdr + 'len');
            const src = await number(hdr + 'src_port'), dst = await number(hdr + 'dst_port');
            if (hostPort === undefined) {
                hostPort = src;
                rxLength = len;
                assert(hostPort >= 2 ** 30 && hostPort < 2 ** 31);
                assert(len === request.length || len === request.length + 5);
            }
            assert.equal(await number(hdr + 'op'), 5); // VIRTIO_VSOCK_OP_RW
            assert.equal(await number(hdr + (isGuest ? 'type' : 'type_')), 1);
            assert.equal(await number(hdr + 'src_cid'), rx ? 2 : 3);
            assert.equal(await number(hdr + 'dst_cid'), rx ? 3 : 2);
            assert.equal(src, rx ? hostPort : agentPort);
            assert.equal(dst, rx ? agentPort : hostPort);
            assert.equal(len, rx ? rxLength : marker.length);

            let byte;
            if (isGuest) {
                assert.equal(await number('skb->len'), len);
                assert.equal(await number('skb->data_len'), 0);
                byte = i => '(int)skb->data[' + i + ']';
            } else if (rx) {
                const vecs = pkt + '.buffer.vecs';
                const first = vecs + '.iov[' + vecs + '.start]';
                assert.equal(await number('used_len'), 44 + len);
                assert(await number(first + '.iov_len') >= 44 + len);
                byte = i => '(' + first + '.iov_base as *const u8)[' + (44 + i) + '] as u32';
            } else {
                // ARM64 libc::iovec is a pair of pointer-sized words. TX has separate header and data.
                const vecs = pkt + '.buffer.vecs';
                const words = '(' + vecs + '.buf.inner.ptr.pointer.pointer as *const usize)';
                assert.equal(await number(vecs + '.len'), 2);
                assert.equal(await number(words + '[1]'), 44);
                assert.equal(await number(words + '[3]'), len);
                byte = i => '(' + words + '[2] as *const u8)[' + i + '] as u32';
            }
            const expected = rx ? request : marker;
            const offset = len - expected.length;
            const data = Buffer.alloc(len);
            for (let i = 0; i < len; i++) data[i] = await number(byte(i));
            if (offset) {
                assert.equal(data[0], 1);
                assert.equal(data.readUInt32BE(1), request.length);
            }
            assert.equal(data.toString('utf8', offset), expected);
            log((rx ? '2:' : '3:') + src + (rx ? ' -> 3:' : ' -> 2:') + dst +
                ' op=5 len=' + len + ' verified ' + marker);
        };
        const echo = cli('exec', 'printf', marker).catch(error => ({error}));
        for (const [side, fn, file, rx] of [
            [vmm, 'process_rx', device, true], [guest, 'virtio_transport_rx_work', driver, true],
            [guest, 'virtio_transport_send_pkt', driver, false], [vmm, 'process_tx', device, false]
        ]) {
            const resume = await hit(side, fn, file, {}, packet(side, rx));
            await resume();
        }
        const result = await echo;
        if (result.error) throw result.error;
        assert.equal(result.stdout, marker);
        log('Host received ' + result.stdout);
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

        await delay(12000);
        if (process.env.FC_JOINT_TEST === 'net') await network();
        else if (process.env.FC_JOINT_TEST === 'vsock') await vsock();
        else await disk();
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
