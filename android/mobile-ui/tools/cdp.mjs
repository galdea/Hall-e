// Minimal headless-Chrome driver over the DevTools Protocol (Node 22 has WebSocket built in), plus a
// static server for the packaged bundle. Used by ui-evidence.mjs and test/ui-dom.test.mjs; no npm deps.
// Runtime.evaluate only runs our own test scripts against our own local bundle.
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdtemp, rm, readFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { extname, join, normalize } from 'node:path';

export const CHROME = process.env.CHROME || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
export const chromeAvailable = () => existsSync(CHROME);
export const sleep = ms => new Promise(r => setTimeout(r, ms));

/** Serves `dir` on 127.0.0.1 with a free port. */
export async function serve(dir) {
  const types = { '.html': 'text/html', '.js': 'application/javascript', '.css': 'text/css', '.json': 'application/json' };
  const server = createServer(async (req, res) => {
    const path = normalize(decodeURIComponent(new URL(req.url, 'http://x').pathname)).replace(/^(\.\.[/\\])+/, '');
    try { const body = await readFile(join(dir, path === '/' ? 'index.html' : path)); res.writeHead(200, { 'content-type': types[extname(path)] || 'application/octet-stream' }); res.end(body); }
    catch { res.writeHead(404); res.end(); }
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  return { url: `http://127.0.0.1:${server.address().port}/index.html`, close: () => new Promise(r => server.close(r)) };
}

export async function launch() {
  const profile = await mkdtemp(join(tmpdir(), 'imba-ui-'));
  const port = 9300 + Math.floor(Math.random() * 600);
  const proc = spawn(CHROME, ['--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--hide-scrollbars', 'about:blank'], { stdio: 'ignore' });
  let target;
  for (let i = 0; i < 60 && !target; i++) {
    await sleep(200);
    try { target = (await (await fetch(`http://127.0.0.1:${port}/json/list`)).json()).find(t => t.type === 'page'); } catch {}
  }
  if (!target) { proc.kill(); throw new Error('Chrome did not start'); }
  const ws = new WebSocket(target.webSocketDebuggerUrl);
  await new Promise(r => ws.addEventListener('open', r, { once: true }));
  let seq = 0; const pending = new Map();
  ws.addEventListener('message', e => { const m = JSON.parse(e.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } });
  const cdp = (method, params = {}) => new Promise((res, rej) => { const id = ++seq; pending.set(id, m => m.error ? rej(new Error(method + ': ' + m.error.message)) : res(m.result)); ws.send(JSON.stringify({ id, method, params })); });
  await cdp('Page.enable'); await cdp('Runtime.enable');
  const page = {
    cdp,
    // `motion: true` drops the reduced-motion override, which is the only way to see the wordmark's
    // draw/undraw loop in a screenshot or to assert that it actually moves.
    // `scheme` pins prefers-color-scheme (headless Chrome defaults to light); Android sets it from the theme.
    async open(url, { width = 390, height = 844, fontScale = 0, motion = false, scheme = 'dark' } = {}) {
      await cdp('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 2, mobile: true });
      await cdp('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }, ...(motion ? [] : [{ name: 'prefers-reduced-motion', value: 'reduce' }])] });
      await cdp('Page.navigate', { url }); await sleep(900);
      // Android's text size reaches the WebView as textZoom; a larger root size is the closest browser analogue.
      if (fontScale) await this.eval(`document.documentElement.style.fontSize='${16 * fontScale}px'`);
    },
    async eval(js) { const r = await cdp('Runtime.evaluate', { expression: js, awaitPromise: true, returnByValue: true }); if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text); return r.result.value; },
    async click(selector) { const ok = await this.eval(`(()=>{const e=document.querySelector(${JSON.stringify(selector)});if(!e)return false;e.click();return true;})()`); if (!ok) throw new Error('no element ' + selector); await sleep(150); },
    async clickText(text, selector = 'button') { const ok = await this.eval(`(()=>{const e=[...document.querySelectorAll(${JSON.stringify(selector)})].find(b=>b.textContent.trim().includes(${JSON.stringify(text)}));if(!e)return false;e.click();return true;})()`); if (!ok) throw new Error('no button with ' + text); await sleep(150); },
    async key(key, code = key) { for (const type of ['keyDown', 'keyUp']) await cdp('Input.dispatchKeyEvent', { type, key, code, windowsVirtualKeyCode: { Escape: 27, Enter: 13, Tab: 9 }[key] || 0 }); await sleep(150); },
    async type(text) { await cdp('Input.insertText', { text }); await sleep(150); },
    async screenshot() { return Buffer.from((await cdp('Page.captureScreenshot', { format: 'png' })).data, 'base64'); },
    wait: sleep,
  };
  return { page, async close() { ws.close(); proc.kill(); await sleep(300); await rm(profile, { recursive: true, force: true }); } };
}
