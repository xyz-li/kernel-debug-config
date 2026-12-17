#!/usr/bin/env python3
"""Check Kata runtime source breakpoints and VM exit through VS Code cpptools."""
import glob
import json
from pathlib import Path
import queue
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / 'output'
workspace = json.loads((OUTPUT / 'debug.local.code-workspace').read_text())
source = next(Path(folder['path']) for folder in workspace['folders'] if folder['name'] == 'kata-source')
config_name = 'Kata: Firecracker VM lifecycle'
config = next(item for item in json.loads((ROOT / '.vscode/launch.json').read_text())['configurations']
              if item['name'] == config_name)
for key in ('type', 'preLaunchTask', 'postDebugTask'):
    config.pop(key, None)


def expand(value):
    if isinstance(value, str):
        return value.replace('${workspaceFolder:kata-source}', str(source)).replace('${workspaceFolder}', str(ROOT))
    if isinstance(value, list):
        return [expand(item) for item in value]
    if isinstance(value, dict):
        return {key: expand(item) for key, item in value.items()}
    return value


config = expand(config)
config['logging'] = {'engineLogging': True}
adapters = glob.glob(str(Path.home() / '.vscode/extensions/ms-vscode.cpptools-*/debugAdapters/bin/OpenDebugAD7'))
if not adapters:
    raise SystemExit('Install the VSCode C/C++ extension first')
process = subprocess.Popen([adapters[0]], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                           stderr=open(OUTPUT / 'runtime-dap.stderr', 'wb'))
messages = queue.Queue()
trace = []
sequence = 0


def reader():
    try:
        while True:
            headers = {}
            while True:
                line = process.stdout.readline()
                if not line:
                    raise EOFError('Adapter exited')
                if line == b'\r\n':
                    break
                key, value = line.decode().split(':', 1)
                headers[key.lower()] = value.strip()
            messages.put(json.loads(process.stdout.read(int(headers['content-length']))))
    except Exception as error:
        messages.put({'reader_error': str(error)})


threading.Thread(target=reader, daemon=True).start()


def send(command, arguments):
    global sequence
    sequence += 1
    data = json.dumps(dict(seq=sequence, type='request', command=command, arguments=arguments)).encode()
    process.stdin.write(f'Content-Length: {len(data)}\r\n\r\n'.encode() + data)
    process.stdin.flush()
    return sequence


def until(predicate, seconds=60):
    deadline = time.monotonic() + seconds
    while True:
        message = messages.get(timeout=max(.1, deadline - time.monotonic()))
        trace.append(message)
        if 'reader_error' in message or (message.get('type') == 'response' and not message.get('success', True)):
            raise RuntimeError(message)
        if predicate(message):
            return message
        if time.monotonic() > deadline:
            raise TimeoutError('DAP operation timed out')


def request(command, arguments):
    number = send(command, arguments)
    return until(lambda message: message.get('request_seq') == number)


try:
    request('initialize', dict(adapterID='cppdbg', clientID='kata-runtime-smoke', linesStartAt1=True,
                               columnsStartAt1=True, pathFormat='path', supportsRunInTerminalRequest=False))
    send('launch', config)
    until(lambda message: message.get('event') == 'initialized')

    path = source / 'src/runtime-rs/crates/hypervisor/src/firecracker/inner_hypervisor.rs'
    line = next(i for i, l in enumerate(path.read_text().splitlines(), 1) if 'Starting sandbox' in l)
    result = request('setBreakpoints', dict(source=dict(path=str(path)), breakpoints=[dict(line=line)]))
    assert result['body']['breakpoints'][0]['verified'], result
    send('configurationDone', {})

    def stop():
        event = until(lambda m: m.get('event') == 'stopped')
        tid = event['body']['threadId']
        frames = request('stackTrace', dict(threadId=tid, levels=4))['body']['stackFrames']
        frame = frames[0]
        print(event['body']['reason'], frame['name'], frame['line'], flush=True)
        return tid, frame

    tid, frame = stop()
    assert 'kata_vm::main' in frame['name'], frame
    first_line = frame['line']
    request('next', dict(threadId=tid))
    tid, frame = stop()
    assert frame['line'] != first_line and 'kata_vm::main' in frame['name'], frame
    request('continue', dict(threadId=tid))
    tid, frame = stop()
    assert frame['source']['path'] == str(path) and 'start_vm' in frame['name'], frame
    request('continue', dict(threadId=tid))
    event = until(lambda m: m.get('event') in ('exited', 'terminated', 'stopped'), 90)
    assert event['event'] == 'exited' and event['body']['exitCode'] == 0, event
    output = ''.join(m['body']['output'] for m in trace if m.get('event') == 'output')
    assert 'exited with code 01' not in output, 'GDB reported a failed inferior'
    for marker in ('Linux debug-sandbox', 'Kata VM shutdown complete'):
        assert marker in output, marker
    print('Kata Guest command and VM shutdown passed')
finally:
    if process.poll() is None:
        try:
            request('disconnect', dict(terminateDebuggee=True))
            process.wait(timeout=20)
        except Exception:
            process.terminate()
            process.wait(timeout=10)
    (OUTPUT / 'runtime-dap-smoke.json').write_text(json.dumps(trace, indent=2) + '\n')
