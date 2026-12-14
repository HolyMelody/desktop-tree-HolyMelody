// Isolated local-page CDP check. Never connects to a user's existing browser.
import { spawn } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { join, resolve, dirname } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { performance } from 'node:perf_hooks';

const [browserPath, outputPath] = process.argv.slice(2);
if (!browserPath || !outputPath) throw new Error('Usage: node cdp_headless_smoke.mjs <browser.exe> <new-output-directory>');
const base = resolve(outputPath);
await mkdir(base);
const profile = join(base, 'profile');
await mkdir(profile);
const page = join(base, 'target.html');
const switchPage = join(base, 'switch-target.html');
const label = '测试 "按钮"';
const switchLabel = '切页 "按钮"';
await writeFile(page, '<!doctype html><meta charset="utf-8"><title>CDP_COUNT_0</title><button id="target">测试 &quot;按钮&quot;</button><output id="state">0</output><script>let count=0;document.querySelector("#target").onclick=()=>{count++;document.querySelector("#state").textContent=String(count);document.title="CDP_COUNT_"+count}</script>', 'utf8');
await writeFile(switchPage, '<!doctype html><meta charset="utf-8"><title>CDP_SWITCH_0</title><button id="switch-target">切页 &quot;按钮&quot;</button><output id="switch-state">0</output><script>let count=0;document.querySelector("#switch-target").onclick=()=>{count++;document.querySelector("#switch-state").textContent=String(count);document.title="CDP_SWITCH_"+count}</script>', 'utf8');
const engine = resolve(dirname(fileURLToPath(import.meta.url)), '../scripts/cdp-tree.mjs');
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const report = { schemaVersion: 2, browserPath, profile, node: process.version, samples: [], limitations: ['Synthetic local pages in headless mode. No visible desktop UIA or real-app coverage.'] };
let browser, browserClose, socket, controlSocket, switchSocket, failure;
let browserClosed = false;
let browserLog = '';
const started = performance.now();

async function waitForBrowserExit(ms) {
  if (browserClosed) return;
  let timer;
  try {
    await Promise.race([browserClose, new Promise((done) => { timer = setTimeout(done, ms); })]);
  } finally {
    clearTimeout(timer);
  }
}

async function connection(url) {
  const ws = new WebSocket(url);
  await new Promise((done, reject) => {
    const timer = setTimeout(() => reject(new Error('WebSocket open deadline')), 5000);
    ws.onopen = () => { clearTimeout(timer); done(); };
    ws.onerror = () => { clearTimeout(timer); reject(new Error('WebSocket open failed')); };
  });
  let seq = 0;
  const pending = new Map();
  ws.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    const request = pending.get(message.id);
    if (!request) return;
    pending.delete(message.id);
    clearTimeout(request.timer);
    if (message.error) request.reject(new Error(message.error.message));
    else request.done(message.result);
  };
  ws.onclose = () => {
    for (const request of pending.values()) { clearTimeout(request.timer); request.reject(new Error('WebSocket closed')); }
    pending.clear();
  };
  return {
    send(method, params = {}) {
      return new Promise((done, reject) => {
        const id = ++seq;
        const timer = setTimeout(() => { pending.delete(id); reject(new Error(method + ' deadline')); }, 5000);
        pending.set(id, { done, reject, timer });
        ws.send(JSON.stringify({ id, method, params }));
      });
    },
    close() { ws.close(); },
  };
}

async function runEngine(port, match, click) {
  const begin = performance.now();
  const args = [engine, '--port', String(port), '--match', match];
  if (click) args.push('--click');
  const child = spawn(process.execPath, args, { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
  let stdout = '', stderr = '';
  child.stdout.on('data', (data) => { stdout += data; });
  child.stderr.on('data', (data) => { stderr += data; });
  const code = await new Promise((done, reject) => {
    const timer = setTimeout(() => { child.kill(); reject(new Error('Engine process deadline')); }, 20000);
    child.once('error', (error) => { clearTimeout(timer); reject(error); });
    child.once('close', (exitCode) => { clearTimeout(timer); done(exitCode); });
  });
  let response;
  try { response = JSON.parse(stdout.trim()); } catch { throw new Error('Bad engine JSON: ' + stdout + ' ' + stderr); }
  return { code, response, wallMs: Math.round(performance.now() - begin), stderr };
}

try {
  browser = spawn(browserPath, ['--user-data-dir=' + profile, '--headless', '--remote-debugging-port=0', '--remote-debugging-address=127.0.0.1', '--no-first-run', '--no-default-browser-check', '--disable-background-networking', '--window-size=900,650', 'about:blank'], { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] });
  browserClose = new Promise((done) => { browser.once('close', () => { browserClosed = true; done(); }); });
  let launchError;
  browser.once('error', (error) => { launchError = error; });
  browser.stderr.on('data', (data) => { browserLog += data; });
  const deadline = performance.now() + 20000;
  let port;
  while (performance.now() < deadline && !port) {
    if (launchError) throw launchError;
    if (browserClosed) throw new Error('Headless browser exited early: ' + browserLog);
    try { port = Number((await readFile(join(profile, 'DevToolsActivePort'), 'utf8')).split(/\r?\n/)[0]); } catch {}
    if (!port) await pause(100);
  }
  if (!port) throw new Error('DevToolsActivePort deadline');
  const fetchJson = async (path) => {
    const response = await fetch('http://127.0.0.1:' + port + path, { signal: AbortSignal.timeout(5000) });
    if (!response.ok) throw new Error('HTTP ' + response.status + ' at ' + path);
    return response.json();
  };
  report.version = await fetchJson('/json/version');
  const targets = await fetchJson('/json/list');
  const target = targets.find((candidate) => candidate.type === 'page' && candidate.url === 'about:blank');
  if (!target) throw new Error('No isolated blank page');
  socket = await connection(target.webSocketDebuggerUrl);
  await socket.send('Page.navigate', { url: pathToFileURL(page).href });
  const readState = async () => {
    const value = await socket.send('Runtime.evaluate', { expression: 'JSON.stringify({title:document.title,count:document.querySelector("#state")?.textContent,button:document.querySelector("#target")?.textContent})', returnByValue: true });
    if (value.exceptionDetails) throw new Error('State evaluation failed');
    return JSON.parse(value.result.value);
  };
  const expectState = async (count) => {
    const until = performance.now() + 5000;
    let observed;
    while (performance.now() < until) {
      observed = await readState();
      if (observed.count === String(count) && observed.title === 'CDP_COUNT_' + count && observed.button === label) {
        const list = await fetchJson('/json/list');
        const title = list.find((candidate) => candidate.id === target.id)?.title;
        if (title === observed.title) return { ...observed, independentTargetTitle: title };
      }
      await pause(50);
    }
    throw new Error('State mismatch ' + count + ': ' + JSON.stringify(observed));
  };
  report.initial = await expectState(0);
  const negative = await runEngine(port, 'DefinitelyMissingTarget_圣音', true);
  report.negative = { ...negative, readback: await expectState(0) };
  if (negative.code !== 0 || !negative.response.ok || negative.response.matched !== 0 || negative.response.clicked !== null) throw new Error('Missing-target negative control failed');
  for (let count = 1; count <= 3; count++) {
    const action = await runEngine(port, label, true);
    const readback = await expectState(count);
    report.samples.push({ ...action, readback });
    if (action.code !== 0 || !action.response.ok || action.response.matched !== 1 || action.response.clicked?.name !== label) throw new Error('Click response did not match intended target');
  }
  const previousBackend = report.samples.at(-1)?.response.items[0]?.backend;
  const rebuilt = await socket.send('Runtime.evaluate', { expression: '(()=>{const old=document.querySelector("#target");const next=old.cloneNode(true);old.replaceWith(next);next.onclick=()=>{count++;document.querySelector("#state").textContent=String(count);document.title="CDP_COUNT_"+count};return document.querySelectorAll("#target").length})()', returnByValue: true });
  if (rebuilt.result.value !== 1) throw new Error('DOM rebuild did not leave exactly one target');
  const rebuildAction = await runEngine(port, label, true);
  const rebuildReadback = await expectState(4);
  const rebuiltBackend = rebuildAction.response.items[0]?.backend;
  if (rebuildAction.code !== 0 || !rebuildAction.response.ok || rebuildAction.response.matched !== 1 || rebuildReadback.count !== '4' || previousBackend == null || rebuiltBackend == null || previousBackend === rebuiltBackend) throw new Error('Rebuilt-node recovery failed');
  report.nodeRebuild = { ...rebuildAction, previousBackend, rebuiltBackend, readback: rebuildReadback };

  await socket.send('Runtime.evaluate', { expression: 'document.querySelector("#target").remove();document.querySelector("#state").textContent', returnByValue: true });
  controlSocket = await connection(report.version.webSocketDebuggerUrl);
  await controlSocket.send('Target.closeTarget', { targetId: target.id });
  const closeDeadline = performance.now() + 5000;
  let priorTargetClosed = false;
  while (performance.now() < closeDeadline) {
    priorTargetClosed = !(await fetchJson('/json/list')).some((candidate) => candidate.id === target.id);
    if (priorTargetClosed) break;
    await pause(50);
  }
  if (!priorTargetClosed) throw new Error('Prior page remained in target list after close');
  const created = await controlSocket.send('Target.createTarget', { url: 'about:blank' });
  let switchTarget;
  const targetDeadline = performance.now() + 5000;
  while (performance.now() < targetDeadline && !switchTarget) {
    switchTarget = (await fetchJson('/json/list')).find((candidate) => candidate.id === created.targetId && candidate.type === 'page');
    if (!switchTarget) await pause(50);
  }
  if (!switchTarget) throw new Error('New page target did not appear');
  switchSocket = await connection(switchTarget.webSocketDebuggerUrl);
  await switchSocket.send('Page.navigate', { url: pathToFileURL(switchPage).href });
  const switchReadback = async () => {
    const value = await switchSocket.send('Runtime.evaluate', { expression: 'JSON.stringify({title:document.title,count:document.querySelector("#switch-state")?.textContent,button:document.querySelector("#switch-target")?.textContent})', returnByValue: true });
    return JSON.parse(value.result.value);
  };
  let switchInitial;
  const switchDeadline = performance.now() + 5000;
  while (performance.now() < switchDeadline) {
    switchInitial = await switchReadback();
    if (switchInitial.count === '0' && switchInitial.title === 'CDP_SWITCH_0') break;
    await pause(50);
  }
  if (switchInitial?.count !== '0' || switchInitial.title !== 'CDP_SWITCH_0' || switchInitial.button !== switchLabel) throw new Error('Switched page did not load');
  const pageSwitchAction = await runEngine(port, switchLabel, true);
  const pageSwitchFinal = await switchReadback();
  const switchTargets = await fetchJson('/json/list');
  const independentTitle = switchTargets.find((candidate) => candidate.id === created.targetId)?.title;
  if (pageSwitchAction.code !== 0 || !pageSwitchAction.response.ok || pageSwitchAction.response.matched !== 1 || pageSwitchFinal.count !== '1' || pageSwitchFinal.title !== 'CDP_SWITCH_1' || pageSwitchFinal.button !== switchLabel || independentTitle !== 'CDP_SWITCH_1') throw new Error('Page target replacement recovery failed');
  report.pageSwitch = { ...pageSwitchAction, readback: { ...pageSwitchFinal, independentTargetTitle: independentTitle }, priorTargetClosed };
  report.passed = report.samples.length + 2;
  report.steps = 5;
  report.allCriteriaPassed = true;
} catch (error) {
  failure = error;
  report.allCriteriaPassed = false;
  report.failure = error.message;
} finally {
  if (socket) {
    try { await (controlSocket || socket).send('Browser.close'); } catch {}
    socket.close();
  }
  if (controlSocket) controlSocket.close();
  if (switchSocket) switchSocket.close();
  if (browser && !browserClosed) {
    await waitForBrowserExit(5000);
    if (!browserClosed) { browser.kill(); await waitForBrowserExit(5000); }
  }
  report.cleanup = { browserPid: browser?.pid ?? null, browserClosed };
  report.wallMs = Math.round(performance.now() - started);
  if (!browserClosed) { report.allCriteriaPassed = false; report.failure ??= 'Browser cleanup not verified'; }
  await writeFile(join(base, 'browser-stderr.txt'), browserLog);
  await writeFile(join(base, 'report.json'), JSON.stringify(report, null, 2));
}
console.log(JSON.stringify({ allCriteriaPassed: report.allCriteriaPassed, passed: report.passed, steps: report.steps, wallMs: report.wallMs, outputDirectory: base, failure: report.failure }));
if (failure || !report.allCriteriaPassed) process.exitCode = 1;
