// Observe the game's existing WebView. Only status labels and guest timestamps leave this process.
import { setTimeout as sleep } from 'node:timers/promises';
const port = Number(process.argv[2]);
const seconds = Number(process.argv[3] || 0);
if (!Number.isInteger(port) || port < 1 || port > 65535 ||
    !Number.isInteger(seconds) || seconds < 0 || seconds > 7200) process.exit(2);
const deadline = performance.now() + seconds * 1000;
const origin = 'http://127.0.0.1:' + port;
const expression = `(() => {
  const lines = (document.body?.innerText || '').split(/[\\r\\n]+/).map(s => s.replace(/\\s+/g, ''));
  const text = lines.join('');
  const success = lines.some(s => /^(?:已)?(?:验证成功|验证通过|校验成功)(?:[！!。.]|[，,]正在(?:跳转|登录)[.…]*)?$/.test(s));
  const failure = /验证失败|校验失败|请重试|网络异常|已过期|已失效|过于频繁|验证未通过|请再试一次/.test(text);
  const working = /正在验证|验证中|校验中|正在加载|加载中|安全检测中/.test(text);
  const completeRequests = performance.getEntriesByType('resource').filter(e =>
    e.initiatorType === 'fetch' || e.initiatorType === 'xmlhttprequest').length;
  const slider = /拖动|滑块|滑动/.test(text);
  const visible = innerWidth && innerHeight && document.visibilityState === 'visible';
  return {documentEpoch: performance.timeOrigin / 1000, observedEpoch: Date.now() / 1000,
    completeRequests, status: !visible ? 'offscreen_document' : success ? 'visible_success' :
      failure ? 'visible_error' : working ? 'visible_pending' : slider ? 'visible_slider' : 'other'};
})()`;
let lastKey;
function record(status, epoch, documentEpoch, completeRequests) {
  const key = [status, documentEpoch, completeRequests].join('/');
  if (key === lastKey) return;
  lastKey = key;
  console.log(JSON.stringify({stage: status, epoch, ...(documentEpoch ? {documentEpoch, completeRequests} : {})}));
}
async function endpoint() {
  const res = await fetch(origin + '/json/list', {signal: AbortSignal.timeout(4500)});
  if (!res.ok) throw Error();
  const targets = (await res.json()).filter(t => {
    if (t.type !== 'page') return false;
    const meta = JSON.parse(t.description || '{}');
    return meta.attached === true && meta.visible === true && meta.width > 0 && meta.height > 0;
  });
  if (targets.length !== 1) return undefined;
  const path = new URL(targets[0].webSocketDebuggerUrl).pathname;
  if (!/^\/devtools\/page\/[\w.-]+$/.test(path)) throw Error();
  return 'ws://127.0.0.1:' + port + path;
}
async function samplePage(url) {
  const ws = new WebSocket(url);
  let rejectCurrent;
  let sequence = 0;
  let checkTargetAt = performance.now() + 3000;
  try {
    await new Promise((resolve,reject) => {
      const timer = setTimeout(() => reject(Error()), 6500);
      ws.onopen = () => { clearTimeout(timer); resolve(); };
      ws.onerror = ws.onclose = () => { clearTimeout(timer); reject(Error()); };
    });
    ws.onerror = ws.onclose = () => rejectCurrent?.(Error());
    do {
      const id = ++sequence;
      const data = await new Promise((resolve,reject) => {
        const timer = setTimeout(() => reject(Error()), 6500);
        rejectCurrent = error => { clearTimeout(timer); reject(error); };
        ws.onmessage = event => {
          try {
            const m = JSON.parse(event.data);
            if (m.id !== id) return;
            clearTimeout(timer);
            resolve(m.result?.result?.value);
          } catch { rejectCurrent(Error()); }
        };
        ws.send(JSON.stringify({id, method: 'Runtime.evaluate', params: {
          expression, returnByValue: true, silent: true}}));
      });
      if (!data || !['offscreen_document','visible_success','visible_error','visible_pending','visible_slider','other'].includes(data.status)
          || !Number.isSafeInteger(data.completeRequests) || data.completeRequests < 0
          || !Number.isFinite(data.documentEpoch) || !Number.isFinite(data.observedEpoch)) throw Error();
      record(data.status, data.observedEpoch, data.documentEpoch, data.completeRequests);
      if (seconds && performance.now() >= checkTargetAt) {
        if (await endpoint() !== url) return;
        checkTargetAt = performance.now() + 3000;
      }
      if (seconds && performance.now() < deadline) await sleep(400);
    } while (seconds && performance.now() < deadline && ws.readyState === WebSocket.OPEN);
  } finally {ws.close();}
}
do {
  try {
    const url = await endpoint();
    if (url) await samplePage(url);
    else record('no_single_visible_web_document', Date.now()/1000);
  } catch {record('web_document_observation_gap', Date.now()/1000);}
  if (seconds && performance.now() < deadline) await sleep(700);
} while (seconds && performance.now() < deadline);
