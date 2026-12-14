// Isolated CDP transport failure checks using a local fake endpoint.
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { spawn } from 'node:child_process';
import { mkdir, writeFile } from 'node:fs/promises';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { performance } from 'node:perf_hooks';

const outputPath = process.argv[2];
if (!outputPath) throw new Error('Usage: node cdp_failure_smoke.mjs <new-output-directory>');
const output = resolve(outputPath);
await mkdir(output);
const engine = resolve(dirname(fileURLToPath(import.meta.url)), '../scripts/cdp-tree.mjs');
const cases = [];

async function runCase(mode) {
  const sockets = new Set();
  let upgradeObserved = false;
  let requestFrameObserved = false;
  const server = createServer((request, response) => {
    const address = server.address();
    const wsUrl = `ws://127.0.0.1:${address.port}/devtools/page/failure`;
    response.writeHead(200, { 'content-type': 'application/json' });
    response.end(JSON.stringify([{
      id: 'failure-target', type: 'page', title: 'Failure fixture', url: 'http://127.0.0.1/failure', webSocketDebuggerUrl: wsUrl,
    }]));
  });
  server.on('connection', (socket) => {
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => {});
  });
  server.on('upgrade', (request, socket) => {
    upgradeObserved = true;
    if (mode === 'handshake-timeout') return;
    const accept = createHash('sha1')
      .update(request.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')
      .digest('base64');
    socket.write([
      'HTTP/1.1 101 Switching Protocols',
      'Upgrade: websocket',
      'Connection: Upgrade',
      `Sec-WebSocket-Accept: ${accept}`,
      '', '',
    ].join('\r\n'));
    socket.once('data', (data) => {
      requestFrameObserved = data.length >= 6 && (data[0] & 0x0f) === 1 && (data[1] & 0x80) !== 0;
      if (mode === 'close') {
        socket.destroy();
        return;
      }
      const payload = Buffer.from(mode === 'null' ? 'null' : '{malformed-json');
      socket.write(Buffer.concat([Buffer.from([0x81, payload.length]), payload]));
    });
  });
  await new Promise((done) => server.listen(0, '127.0.0.1', done));
  const port = server.address().port;
  const started = performance.now();
  const child = spawn(process.execPath, [engine, '--port', String(port)], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
  let stdout = '';
  let stderr = '';
  child.stdout.on('data', (data) => { stdout += data; });
  child.stderr.on('data', (data) => { stderr += data; });
  const result = await new Promise((done, reject) => {
    const timer = setTimeout(() => {
      child.kill();
      reject(new Error(`${mode} case exceeded fixture deadline`));
    }, mode === 'handshake-timeout' ? 12000 : 5000);
    child.once('error', (error) => { clearTimeout(timer); reject(error); });
    child.once('close', (code) => { clearTimeout(timer); done(code); });
  }).finally(async () => {
    const closed = new Promise((done) => server.close(done));
    const remaining = [...sockets];
    await Promise.all(remaining.map((socket) => new Promise((done) => {
      socket.once('close', done);
      socket.destroy();
    })));
    await closed;
  });
  let response;
  try { response = JSON.parse(stdout.trim()); } catch { throw new Error(`${mode} emitted invalid CLI JSON: ${stdout} ${stderr}`); }
  const elapsedMs = Math.round(performance.now() - started);
  const expected = mode === 'close' ? /closed/i : mode === 'handshake-timeout' ? /ws timeout/i : /invalid CDP response JSON/i;
  const deadline = mode === 'handshake-timeout' ? 11000 : 3000;
  const cleanup = { childExited: child.exitCode === result, serverListening: server.listening, socketCount: sockets.size };
  const requestObserved = upgradeObserved && (mode === 'handshake-timeout' || requestFrameObserved);
  if (!requestObserved || result !== 1 || response.ok !== false || response.error?.code !== 'CDP_AXTREE_FAIL' || !expected.test(response.error?.message || '') || elapsedMs >= deadline || !cleanup.childExited || cleanup.serverListening || cleanup.socketCount !== 0) {
    throw new Error(`${mode} criteria failed: ${JSON.stringify({ result, response, elapsedMs, stderr })}`);
  }
  return { mode, exitCode: result, errorCode: response.error.code, message: response.error.message, elapsedMs, upgradeObserved, requestFrameObserved, cleanup };
}

const report = { schemaVersion: 1, node: process.version, cases, steps: 4, allCriteriaPassed: false };
try {
  for (const mode of ['close', 'malformed', 'null', 'handshake-timeout']) cases.push(await runCase(mode));
  report.allCriteriaPassed = true;
} catch (error) {
  report.failure = error.message;
  process.exitCode = 1;
}
report.passed = cases.length;
await writeFile(join(output, 'report.json'), JSON.stringify(report, null, 2));
console.log(JSON.stringify({ ...report, outputDirectory: output }));
