// Inspect only the game process's forwarded WebView. Export no URL, text, image or form value.
import { readFile, writeFile } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';

function snapshot() {
    const body = document.body?.innerText || '';
    const images = [...document.images].filter(i => i.complete && i.naturalWidth >= 100 && i.naturalHeight >= 100);
    const shown = e => {
        const style = getComputedStyle(e);
        const rect = e.getBoundingClientRect();
        return style.visibility === 'visible' && style.display !== 'none' && Number(style.opacity) > 0 &&
            rect.width > 0 && rect.height > 0 && rect.bottom > 0 && rect.top < innerHeight &&
            rect.right > 0 && rect.left < innerWidth;
    };
    const slider = [...document.querySelectorAll('[id],[class],[role]')].some(e => {
        const name = [e.id, e.className, e.getAttribute('role')].filter(x => typeof x === 'string').join(' ');
        if (!/slider|slide-btn|drag-btn|drag-handle/i.test(name) || !shown(e)) return false;
        const r = e.getBoundingClientRect();
        const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
        return hit === e || (hit !== null && e.contains(hit));
    });
    return {
        documentStarted: performance.timeOrigin, documentAgeMs: Math.round(performance.now()),
        ready: document.readyState, viewport: [innerWidth, innerHeight], pageVisible: !document.hidden,
        recentInput: navigator.userActivation?.isActive === true,
        errorPage: /无法显示|无法访问|加载失败|Web page not available/.test(body),
        retryVisible: /刷新|重试|Reload|Try again/.test(body),
        sliderPresented: slider || /滑块|拖动|拖拽|滑动|slide (?:the |to )|drag (?:the |to )/i.test(body),
        decodedImages: images.length, largeDecodedImages: images.filter(shown).length,
        cssHiddenImages: images.filter(e => getComputedStyle(e).visibility === 'hidden').length
    };
}

export function stale(page) {
    return page?.pageVisible && page.ready === 'complete' && page.documentAgeMs >= 120000 &&
        page.viewport?.[0] === 300 && page.viewport?.[1] === 199 && page.sliderPresented &&
        !page.errorPage && !page.retryVisible && !page.recentInput && page.decodedImages === 2 &&
        page.cssHiddenImages === 2 && page.largeDecodedImages === 0;
}

async function connect(port, tab) {
    const path = new URL(tab.webSocketDebuggerUrl).pathname;
    const ws = new WebSocket('ws://127.0.0.1:' + port + path);
    await new Promise((resolve, reject) => {
        const timer = setTimeout(() => { ws.close(); reject(Error('connect timeout')); }, 5000);
        ws.onopen = () => { clearTimeout(timer); resolve(); };
        ws.onerror = () => { clearTimeout(timer); reject(Error('connect failed')); };
    });
    let id = 0;
    function evaluate(expression) {
        return new Promise((resolve, reject) => {
            const request = ++id;
            const timer = setTimeout(() => reject(Error('inspection timeout')), 5500);
            ws.onmessage = event => {
                const msg = JSON.parse(event.data);
                if (msg.id !== request) return;
                clearTimeout(timer);
                if (msg.error || msg.result?.exceptionDetails) reject(Error('view changed'));
                else resolve(msg.result.result.value);
            };
            ws.send(JSON.stringify({ id: request, method: 'Runtime.evaluate', params: { expression, returnByValue: true } }));
        });
    }
    return { evaluate, close: () => ws.close() };
}

async function inspect(port, recover, state) {
    if (!/^\d{1,5}$/.test(port) || Number(port) > 65535) throw Error('invalid forward');
    const response = await fetch('http://127.0.0.1:' + port + '/json/list', { signal: AbortSignal.timeout(5000) });
    const tabs = (await response.json()).filter(tab => tab.type === 'page');
    if (recover && tabs.length !== 1) return;
    const expression = '(' + snapshot.toString() + ')()';
    for (const tab of tabs) {
        const session = await connect(port, tab);
        try {
            const page = await session.evaluate(expression);
            if (!recover) {
                const { documentAgeMs, recentInput, ...status } = page;
                console.log(JSON.stringify(status));
                continue;
            }
            if (!stale(page)) return;
            let last = 0;
            try { last = Number(await readFile(state, 'utf8')); }
            catch (error) { if (error.code !== 'ENOENT') throw error; }
            if (!Number.isFinite(last) || Date.now() - last < 300000) return;
            await delay(4000);
            // Recheck and do a normal top-level reload in the same page task. Never submit the form or challenge.
            const expected = Number(page.documentStarted);
            if (!Number.isFinite(expected)) return;
            await writeFile(state, String(Date.now()), { mode: 0o600 });
            const reloaded = await session.evaluate(`(() => {
                const current = ${expression};
                if (current.documentStarted !== ${expected} || !(${stale.toString()})(current)) return false;
                location.reload();
                return true;
            })()`);
            if (reloaded) console.log('已重新加载验证码弹窗');
        } finally { session.close(); }
    }
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
    const [port, mode, state] = process.argv.slice(2);
    if (!['--inspect', '--recover-stale'].includes(mode) || (mode === '--recover-stale' && !state)) process.exit(2);
    inspect(port, mode === '--recover-stale', state).catch(() => {
        console.error('登录弹窗当前无法检查');
        process.exitCode = 1;
    });
}
