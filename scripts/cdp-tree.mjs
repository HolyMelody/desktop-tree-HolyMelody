// cdp-tree.mjs — 通过 Chrome DevTools Protocol 读 Chromium/Electron 的语义树，并可无焦点点击。
// 只有带 --remote-debugging-port 启动的 Chromium 系应用才连得上（agent-desktop launch --cdp 9222）。
//
//   node cdp-tree.mjs --port 9222                     列出所有节点（role + name）
//   node cdp-tree.mjs --port 9222 --match 文件         过滤，并给出每个命中节点的屏幕坐标
//   node cdp-tree.mjs --port 9222 --match 文件 --click 直接点第一个命中（Input.dispatchMouseEvent，不抢焦点）
//
// 输出：{"ok":true,"target":{...},"count":N,"items":[{"role","name","value","x","y","w","h","backend"}]}
const argv = process.argv.slice(2);
const arg = (k, d = null) => {
  const i = argv.indexOf('--' + k);
  return i >= 0 ? argv[i + 1] : d;
};
const flag = (k) => argv.includes('--' + k);

const port = parseInt(arg('port', '9222'), 10);
const match = arg('match', null);
const doClick = flag('click');
const maxOut = parseInt(arg('max', '200'), 10);

function fail(code, msg) {
  console.log(JSON.stringify({ ok: false, error: { code, message: msg } }));
  process.exit(1);
}

async function main() {
  let list;
  try {
    const r = await fetch(`http://127.0.0.1:${port}/json/list`);
    list = await r.json();
  } catch (e) {
    fail('CDP_UNREACHABLE', `127.0.0.1:${port} 连不上：${e.message}。应用可能没带 --remote-debugging-port 启动。`);
  }
  const pages = (list || []).filter((t) => t.type === 'page' && t.webSocketDebuggerUrl);
  if (!pages.length) fail('CDP_NO_PAGE', '没有 page 目标（可能只有 devtools/worker）');
  const target = pages[0];

  const ws = new WebSocket(target.webSocketDebuggerUrl);
  const pending = new Map();
  let seq = 0;
  const send = (method, params = {}) =>
    new Promise((resolve, reject) => {
      const id = ++seq;
      pending.set(id, { resolve, reject });
      ws.send(JSON.stringify({ id, method, params }));
    });

  await new Promise((res, rej) => {
    ws.onopen = res;
    ws.onerror = (e) => rej(new Error('ws error'));
    setTimeout(() => rej(new Error('ws timeout')), 8000);
  });

  ws.onmessage = (ev) => {
    let msg;
    try {
      msg = JSON.parse(ev.data);
    } catch {
      return;
    }
    if (msg.id && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id);
      pending.delete(msg.id);
      msg.error ? reject(new Error(msg.error.message)) : resolve(msg.result);
    }
  };

  let ax;
  try {
    await send('Accessibility.enable');
    ax = await send('Accessibility.getFullAXTree');
  } catch (e) {
    ws.close();
    fail('CDP_AXTREE_FAIL', e.message);
  }

  const nodes = (ax.nodes || []).filter((n) => {
    if (n.ignored) return false;
    const role = n.role?.value || '';
    if (role === 'generic' || role === 'none' || role === 'StaticText' || role === 'InlineTextBox') return false;
    return true;
  });

  const items = nodes.map((n) => ({
    role: n.role?.value || '',
    name: (n.name?.value || '').replace(/\s+/g, ' ').trim(),
    value: n.value?.value || '',
    backend: n.backendDOMNodeId || null,
  }));

  const kw = match ? match.replace(/\s+/g, '').toLowerCase() : null;
  let hits = kw
    ? items.filter((it) => (it.name + it.value).replace(/\s+/g, '').toLowerCase().includes(kw))
    : items;

  // 取坐标：只对要输出的节点做，避免几十次 roundtrip
  const wantBox = hits.slice(0, Math.min(hits.length, doClick ? 1 : maxOut));
  for (const it of wantBox) {
    if (!it.backend) continue;
    try {
      const box = await send('DOM.getBoxModel', { backendNodeId: it.backend });
      const q = box.model.content;
      const xs = [q[0], q[2], q[4], q[6]];
      const ys = [q[1], q[3], q[5], q[7]];
      const x = Math.min(...xs), y = Math.min(...ys);
      it.x = Math.round(x);
      it.y = Math.round(y);
      it.w = Math.round(Math.max(...xs) - x);
      it.h = Math.round(Math.max(...ys) - y);
    } catch {
      /* 元素不可见或已移除 */
    }
  }

  let clicked = null;
  if (doClick && wantBox.length) {
    const t = wantBox[0];
    if (t.x != null) {
      const cx = t.x + Math.round(t.w / 2);
      const cy = t.y + Math.round(t.h / 2);
      const base = { x: cx, y: cy, button: 'left', clickCount: 1 };
      await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: cx, y: cy });
      await send('Input.dispatchMouseEvent', { type: 'mousePressed', ...base });
      await send('Input.dispatchMouseEvent', { type: 'mouseReleased', ...base });
      clicked = { role: t.role, name: t.name, x: cx, y: cy };
    }
  }

  hits = hits.slice(0, maxOut);
  ws.close();
  console.log(
    JSON.stringify({
      ok: true,
      target: { title: target.title, url: target.url },
      count: nodes.length,
      matched: hits.length,
      clicked,
      items: hits,
    })
  );
}

main().catch((e) => fail('CDP_ERROR', e.message));