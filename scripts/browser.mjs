// Drives a headless Chromium browser with no dependencies.
//   node scripts/browser.mjs shot <url> <file.png> <width> <height>
//   node scripts/browser.mjs audit <base url> <folder>
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { testHome } from '../site-src/test-home.mjs';

const BROWSER = process.env.BROWSER_APP ?? '/Applications/Brave Browser.app/Contents/MacOS/Brave Browser';
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

export async function withBrowser(work) {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'audiorouter-web-'));
  const child = spawn(BROWSER, ['--headless=new', '--remote-debugging-port=0', `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--allow-file-access-from-files', '--hide-scrollbars',
    ...(process.env.CI ? ['--no-sandbox'] : []), 'about:blank'], { stdio: 'ignore' });
  try {
    const portFile = path.join(profile, 'DevToolsActivePort');
    // Eight seconds were not enough once in CI.
    for (let i = 0; i < 450 && !fs.existsSync(portFile); i++) {
      if (child.exitCode !== null || child.signalCode) throw new Error(`The browser closed on opening (${child.exitCode ?? child.signalCode})`);
      await wait(100);
    }
    if (!fs.existsSync(portFile)) throw new Error('The browser did not open in 45 seconds');
    const [port, endpoint] = fs.readFileSync(portFile, 'utf8').split('\n');
    const socket = new WebSocket(`ws://127.0.0.1:${port}${endpoint}`);
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    let id = 0;
    const pending = new Map(), events = [];
    socket.onmessage = ({ data }) => {
      const message = JSON.parse(data);
      if (!message.id) return void events.push(message);
      const [resolve, reject] = pending.get(message.id);
      pending.delete(message.id);
      message.error ? reject(new Error(message.error.message)) : resolve(message.result);
    };
    const send = (method, params = {}, sessionId) => new Promise((resolve, reject) => {
      pending.set(++id, [resolve, reject]);
      socket.send(JSON.stringify({ id, method, params, sessionId }));
    });
    const open = async (url, { width, height, mobile = false, scale = 1, media = [], slow = false }) => {
      const context = await send('Target.createBrowserContext');
      const { targetId } = await send('Target.createTarget', { url: 'about:blank', ...context });
      const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
      const page = (method, params) => send(method, params, sessionId);
      for (const domain of ['Page', 'Network', 'Runtime', 'Log']) await page(`${domain}.enable`);
      await page('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile });
      await page('Emulation.setEmulatedMedia', { features: media });
      if (slow) {
        await page('Network.emulateNetworkConditions', { offline: false, latency: 150, downloadThroughput: 200_000, uploadThroughput: 90_000 });
        await page('Emulation.setCPUThrottlingRate', { rate: 4 });
      }
      await page('Page.addScriptToEvaluateOnNewDocument', { source: `
        new PerformanceObserver((l) => { for (const e of l.getEntries()) window.__lcp = Math.round(e.startTime) }).observe({ type: 'largest-contentful-paint', buffered: true });
        new PerformanceObserver((l) => { for (const e of l.getEntries()) window.__cls = (window.__cls || 0) + e.value }).observe({ type: 'layout-shift', buffered: true });` });
      const first = events.length;
      await page('Page.navigate', { url });
      const mine = () => events.slice(first).filter((event) => event.sessionId === sessionId);
      for (let i = 0; i < 300 && !mine().some((event) => event.method === 'Page.loadEventFired'); i++) await wait(100);
      await wait(slow ? 1500 : 700);
      const seen = mine();
      const evaluate = async (expression) => {
        const { result, exceptionDetails } = await page('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
        if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
        return result.value;
      };
      const shot = async (file, full = false) => {
        const { cssContentSize } = await page('Page.getLayoutMetrics');
        const { data } = await page('Page.captureScreenshot', full
          ? { captureBeyondViewport: true, clip: { x: 0, y: 0, width, height: cssContentSize.height, scale: 1 } } : {});
        fs.writeFileSync(file, Buffer.from(data, 'base64'));
      };
      return { page, evaluate, shot, seen, close: () => send('Target.closeTarget', { targetId }) };
    };
    return await work(open);
  } finally {
    child.kill();
    await wait(300);
    fs.rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
  }
}

const inspect = `(() => {
  const luminance = (c) => { const [r, g, b] = c.map((v) => (v /= 255) <= .03928 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4); return .2126 * r + .7152 * g + .0722 * b };
  const parse = (s) => (s.match(/[\\d.]+/g) || []).map(Number);
  // Worst case under the text: every gradient stop counts as a possible background.
  const backgrounds = (element) => {
    const layers = [];
    for (let e = element; e; e = e.parentElement) {
      const s = getComputedStyle(e), c = parse(s.backgroundColor);
      const stops = e === document.body ? null : s.backgroundImage.match(/rgba?\\([^)]+\\)/g);
      if (stops) { layers.push(stops.map(parse)); if (stops.every((x) => (parse(x)[3] ?? 1) === 1)) break; }
      if (c.length && (c[3] ?? 1) > 0) { layers.push([c]); if ((c[3] ?? 1) === 1) break; }
    }
    return layers.reverse().reduce((under, layer) => under.flatMap((b) => layer.map((c) => { const a = c[3] ?? 1; return b.map((v, i) => v * (1 - a) + c[i] * a) })), [[8, 8, 11]]);
  };
  const contrast = [], small = [], walker = document.createTreeWalker(document.body, 4);
  for (let node; node = walker.nextNode();) {
    const e = node.parentElement, s = getComputedStyle(e);
    if (!node.textContent.trim() || !e.getClientRects().length || s.color === 'rgba(0, 0, 0, 0)' || e.closest('script,style,.skip-link')) continue;
    const text = luminance(parse(s.color).slice(0, 3)), size = parseFloat(s.fontSize);
    const ratio = Math.min(...backgrounds(e).map((b) => { const l = luminance(b); return (Math.max(text, l) + .05) / (Math.min(text, l) + .05) }));
    if (ratio < (size >= 24 || (size >= 18.66 && s.fontWeight >= 700) ? 3 : 4.5)) contrast.push([node.textContent.trim().slice(0, 40), +ratio.toFixed(2)]);
  }
  for (const e of document.querySelectorAll('a,button,summary')) {
    const r = e.getBoundingClientRect();
    if (r.height && r.height < 24 && !e.closest('p') && !e.closest('.skip-link')) small.push([e.textContent.trim().slice(0, 30), Math.round(r.height)]);
  }
  // Whatever sticks out of the page is cut, not scrolled to, so the page's width says nothing.
  const cut = new Map();
  const measure = (e, rects, name) => {
    let left = 0, right = innerWidth;
    for (let box = e; box; box = box.parentElement) {
      const { overflowX } = getComputedStyle(box);
      if (overflowX === 'auto' || overflowX === 'scroll') return;
      if (box !== e && box !== document.body && (overflowX === 'hidden' || overflowX === 'clip')) {
        const r = box.getBoundingClientRect();
        left = Math.max(left, r.left); right = Math.min(right, r.right);
      }
    }
    for (const r of rects) {
      const by = Math.max(r.right - right, left - r.left);
      if (r.width && by > 0.5) cut.set(name.trim().slice(0, 40), Math.max(Math.round(by) || 1, cut.get(name.trim().slice(0, 40)) || 0));
    }
  };
  const texts = document.createTreeWalker(document.body, 4);
  for (let node; node = texts.nextNode();) {
    const e = node.parentElement;
    if (!node.textContent.trim() || !e.getClientRects().length || e.closest('script,style,.skip-link')) continue;
    const range = document.createRange();
    range.selectNodeContents(node);
    measure(e, range.getClientRects(), node.textContent);
  }
  for (const e of document.querySelectorAll('a,button,summary')) if (!e.closest('.skip-link')) measure(e, e.getClientRects(), e.textContent);
  const levels = [...document.querySelectorAll('h1,h2,h3,h4')].map((h) => +h.tagName[1]);
  return {
    lcp: window.__lcp, cls: +(window.__cls || 0).toFixed(4), overflow: document.documentElement.scrollWidth - innerWidth, contrast, small, cut: [...cut],
    h1: levels.filter((l) => l === 1).length, skippedHeading: levels.some((l, i) => i && l > levels[i - 1] + 1),
    imagesWithoutAlt: [...document.images].filter((i) => !i.hasAttribute('alt')).length, brokenImages: [...document.images].filter((i) => i.loading !== 'lazy' && !i.naturalWidth).length,
    main: !!document.querySelector('main'), animations: document.getAnimations().length, fonts: [...document.fonts].filter((f) => f.status === 'loaded').length,
    links: [...document.querySelectorAll('a')].map((a) => a.href),
  };
})()`;

async function audit(base, folder) {
  fs.mkdirSync(folder, { recursive: true });
  const pages = { home: '/', inicio: '/es/', help: '/help/', ayuda: '/es/ayuda/', privacy: '/privacy/', privacidad: '/es/privacidad/' };
  const modes = {
    desktop: { width: 1440, height: 900 },
    mobile: { width: 390, height: 844, mobile: true, scale: 2 },
    narrow: { width: 320, height: 640, mobile: true, scale: 2 },
  };
  const links = new Set();
  let problems = 0;
  await withBrowser(async (open) => {
    const check = async (name, url, mode, screenshot) => {
      const tab = await open(url, mode);
      const { links: found, lcp, cls, animations, fonts, ...rest } = await tab.evaluate(inspect);
      found.forEach((link) => links.add(link));
      const responses = tab.seen.filter((e) => e.method === 'Network.responseReceived').map((e) => e.params.response);
      const bytes = tab.seen.filter((e) => e.method === 'Network.loadingFinished').reduce((sum, e) => sum + e.params.encodedDataLength, 0);
      const issues = [];
      if (cls > 0.1) issues.push(`CLS ${cls}`);
      if (lcp > 2500) issues.push(`LCP ${lcp}`);
      if (rest.overflow > 0) issues.push(`overflows by ${rest.overflow}px`);
      if (rest.cut.length) issues.push(`cut off, in px ${JSON.stringify(rest.cut)}`);
      if (rest.contrast.length) issues.push(`contrast ${JSON.stringify(rest.contrast)}`);
      if (rest.small.length) issues.push(`small targets ${JSON.stringify(rest.small)}`);
      if (rest.h1 !== 1 || rest.skippedHeading || !rest.main || rest.imagesWithoutAlt || rest.brokenImages) issues.push(`structure ${JSON.stringify(rest)}`);
      if (mode.media?.length && animations) issues.push(`${animations} animations with reduced motion`);
      const foreign = responses.filter((r) => new URL(r.url).host !== new URL(base).host && !r.url.startsWith('data:')).map((r) => r.url);
      if (foreign.length) issues.push(`third parties ${foreign}`);
      const errors = tab.seen.filter((e) => e.method === 'Runtime.exceptionThrown' || (e.method === 'Log.entryAdded' && e.params.entry.level === 'error'));
      if (errors.length) issues.push(`console ${JSON.stringify(errors.map((e) => e.params.entry?.text))}`);
      problems += issues.length;
      console.log(`${issues.length ? 'FAIL' : 'ok  '} ${name.padEnd(24)} LCP ${lcp} ms, CLS ${cls}, ${responses.length} requests, ${Math.round(bytes / 1000)} KB, ${fonts} fonts ${issues.join('; ')}`);
      if (screenshot) await tab.shot(path.join(folder, `${name}.png`), true);
      await tab.close();
    };
    const jobs = Object.entries(pages).flatMap(([page, url]) => Object.entries(modes).map(([mode, options]) => [`${page}-${mode}`, base + url, options, mode !== 'narrow']));
    while (jobs.length) await Promise.all(jobs.splice(0, 6).map((job) => check(...job)));
    // Timings are only meaningful one at a time.
    for (let i = 0; i < 3; i++) await check(`home-slow-mobile-${i + 1}`, base + '/', { ...modes.mobile, slow: true });
    await check('home-reduced-motion', base + '/', { ...modes.desktop, media: [{ name: 'prefers-reduced-motion', value: 'reduce' }] });
    try {
      await testHome(open, base);
    } catch (error) {
      problems++;
      console.error('FAIL homepage interaction', error);
    }
  });
  for (const link of links) {
    // Files on the main branch may not be merged yet, so look for them here.
    const file = link.split('/blob/main/')[1];
    if (file) {
      if (!fs.existsSync(file)) { problems++; console.log(`FAIL link ${link}`); }
      continue;
    }
    const [url, hash] = (link.endsWith('.dmg') ? link : link.replace('https://audiorouter-app.vercel.app', base)).split('#');
    const response = await fetch(url, { method: hash ? 'GET' : 'HEAD' });
    const found = !hash || (await response.text()).includes(`id="${hash}"`);
    if (response.ok && found) continue;
    problems++;
    console.log(`FAIL link ${link} (${response.status}${found ? '' : ', missing anchor'})`);
  }
  console.log(`${links.size} links checked, ${problems} problems`);
  process.exitCode = problems ? 1 : 0;
}

const [command, ...args] = process.argv.slice(2);
if (command === 'shot') {
  await withBrowser(async (open) => { const tab = await open(args[0], { width: +args[2], height: +args[3] }); await tab.shot(args[1]); });
} else if (command === 'audit') {
  await audit(args[0].replace(/\/$/, ''), args[1]);
}
