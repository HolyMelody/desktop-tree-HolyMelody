// cdp-tree.mjs — 通过 Chrome DevTools Protocol 读 Chromium/Electron 的语义树，并可无焦点点击。
// 只有带 --remote-debugging-port 启动的 Chromium 系应用才连得上（agent-desktop launch --cdp 9222）。
//
//   node cdp-tree.mjs --port 9222                     列出所有节点（role + name）
//   node cdp-tree.mjs --port 9222 --match 文件         过滤，并给出每个命中节点的坐标
//   node cdp-tree.mjs --port 9222 --match 文件 --click 直接点第一个命中（Input.dispatchMouseEvent，不抢焦点）
//
// 多标签时会逐页扫，优先返回真正命中 --match 的那一页（不切用户当前标签）。
// 输出：{"ok":true,"target":{...},"count":N,"matched":M,"clicked":null|{...},"items":[...]}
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
const maxPages = parseInt(arg('pages', '6'), 10);

function fail(code, msg) {
  console.log(JSON.stringify({ ok: false, error: { code, message: msg } }));
  process.exit(1);
}

class Conn {
  constructor(ws) {
    this.ws = ws;
    this.pending = new Map();
    this.seq = 0;
    const rejectPending = (error) => {
      for (const request of this.pending.values()) {
        clearTimeout(request.timer);
        request.reject(error);
      }
      this.pending.clear();
    };
    ws.onmessage = (ev) => {
      let msg;
      try {
        msg = JSON.parse(ev.data);
      } catch {
        rejectPending(new Error('invalid CDP response JSON'));
        return;
      }
      if (!msg || typeof msg !== 'object' || Array.isArray(msg)) {
        rejectPending(new Error('invalid CDP response JSON object'));
        return;
      }
      if (msg.id != null && this.pending.has(msg.id)) {
        const { resolve, reject, timer } = this.pending.get(msg.id);
        clearTimeout(timer);
        this.pending.delete(msg.id);
        msg.error ? reject(new Error(msg.error.message)) : resolve(msg.result);
      }
    };
    ws.onclose = () => rejectPending(new Error('CDP WebSocket closed'));
    ws.onerror = () => rejectPending(new Error('CDP WebSocket error'));
  }
  send(method, params = {}) {
    return new Promise((resolve, reject) => {
      if (this.ws.readyState !== WebSocket.OPEN) {
        reject(new Error('CDP WebSocket closed'));
        return;
      }
      const id = ++this.seq;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(method + ' timeout'));
      }, 8000);
      this.pending.set(id, { resolve, reject, timer });
      try {
        this.ws.send(JSON.stringify({ id, method, params }));
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error);
      }
    });
  }
}

async function scan(target) {
  const ws = new WebSocket(target.webSocketDebuggerUrl);
  try {
    await new Promise((res, rej) => {
      let settled = false;
      const finish = (callback, value) => {
        if (settled) return;
        settled = true;
        clearTimeout(t);
        callback(value);
      };
      const t = setTimeout(() => {
        finish(rej, new Error('ws timeout'));
        try { ws.close(); } catch {}
      }, 8000);
      ws.onopen = () => finish(res);
      ws.onerror = () => finish(rej, new Error('ws error'));
      ws.onclose = () => finish(rej, new Error('ws closed before open'));
    });
    const c = new Conn(ws);
    await c.send('Accessibility.enable');
    const ax = await c.send('Accessibility.getFullAXTree');
    const nodes = (ax.nodes || []).filter((n) => {
      if (n.ignored) return false;
      const role = n.role?.value || '';
      return !['generic', 'none', 'StaticText', 'InlineTextBox'].includes(role);
    });
    const items = nodes.map((n) => ({
      role: n.role?.value || '',
      name: (n.name?.value || '').replace(/\s+/g, ' ').trim(),
      value: n.value?.value || '',
      backend: n.backendDOMNodeId || null,
    }));
    const kw = match ? match.replace(/\s+/g, '').toLowerCase() : null;
    const hits = kw
      ? items.filter((it) => (it.name + it.value).replace(/\s+/g, '').toLowerCase().includes(kw))
      : items;

    const wantBox = hits.slice(0, Math.min(hits.length, doClick ? 1 : maxOut));
    for (const it of wantBox) {
      if (!it.backend) continue;
      try {
        const box = await c.send('DOM.getBoxModel', { backendNodeId: it.backend });
        const q = box.model.content;
        const xs = [q[0], q[2], q[4], q[6]];
        const ys = [q[1], q[3], q[5], q[7]];
        const x = Math.min(...xs);
        const y = Math.min(...ys);
        it.x = Math.round(x);
        it.y = Math.round(y);
        it.w = Math.round(Math.max(...xs) - x);
        it.h = Math.round(Math.max(...ys) - y);
      } catch {
        /* 不可见或已移除 */
      }
    }

    if (doClick && wantBox.length && wantBox[0].x != null) {
      const t = wantBox[0];
      const cx = t.x + Math.round(t.w / 2);
      const cy = t.y + Math.round(t.h / 2);
      const base = { x: cx, y: cy, button: 'left', clickCount: 1 };
      await c.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: cx, y: cy });
      await c.send('Input.dispatchMouseEvent', { type: 'mousePressed', ...base });
      await c.send('Input.dispatchMouseEvent', { type: 'mouseReleased', ...base });
      return {
        target: { title: target.title, url: target.url },
        count: nodes.length,
        matched: hits.length,
        clicked: { role: t.role, name: t.name, x: cx, y: cy },
        items: hits.slice(0, maxOut),
      };
    }
    return {
      target: { title: target.title, url: target.url },
      count: nodes.length,
      matched: hits.length,
      clicked: null,
      items: hits.slice(0, maxOut),
    };
  } finally {
    try {
      ws.close();
    } catch {}
  }
}

async function main() {
  let list;
  try {
    const r = await fetch(`http://127.0.0.1:${port}/json/list`);
    list = await r.json();
  } catch (e) {
    fail('CDP_UNREACHABLE', `127.0.0.1:${port} 连不上：${e.message}。应用可能没带 --remote-debugging-port 启动。`);
  }
  const pages = (list || [])
    .filter((t) => t.type === 'page' && t.webSocketDebuggerUrl && !/^(devtools|edge|chrome):/.test(t.url || ''))
    .slice(0, maxPages);
  if (!pages.length) fail('CDP_NO_PAGE', '没有可用的 page 目标（可能只有 devtools/worker）');

  const errors = [];
  let firstOk = null;
  for (const page of pages) {
    try {
      const res = await scan(page);
      if (res.matched > 0) {
        console.log(JSON.stringify({ ok: true, ...res }));
        return;
      }
      if (!firstOk) firstOk = res;
    } catch (e) {
      errors.push(`${page.title || page.url}: ${e.message}`);
    }
  }
  if (firstOk) {
    console.log(JSON.stringify({ ok: true, ...firstOk, pages_scanned: pages.length }));
    return;
  }
  fail('CDP_AXTREE_FAIL', errors.join(' | ') || '所有页面都读不到无障碍树');
}

main().catch((e) => fail('CDP_ERROR', e.message));
