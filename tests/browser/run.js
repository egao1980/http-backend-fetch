// run.js -- Run the cases of cases.lisp on Miser's VM for a web worker.
//
//   node run.js SITE                                     under Node.js: what needs no browser
//   node --experimental-websocket run.js SITE BROWSER    in BROWSER (Edge, Chrome), headless
//
// SITE is what build.sh made.
'use strict';
const { spawn, execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { start } = require('./server.js');

const site = path.resolve(process.argv[2]);
const browser = process.argv[3];
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// The image in this process.
async function inNode() {
  const createMiser = require(path.join(site, 'miser-worker.js'));
  require(path.join(site, 'js-bridge.js'));
  require(path.join(site, 'http-fetch.js'));
  jsBridge.register('cases.sleep', sleep);
  const miser = await createMiser({ hostFunctions: jsBridge.hostFunctions });
  miser.boot(fs.readFileSync(path.join(site, 'cases.mir')));
  miser.call('http-fetch-cases:start', '');
  const entry = (text) => miser.call('http-fetch-cases:entry', text);
  jsBridge.connect(entry);
  return {
    host: `Node.js ${process.version}`,
    op: async (op, args = null) => {
      const answer = JSON.parse(entry(JSON.stringify({ kind: 'call', op, args })));
      if (!answer.ok) throw new Error(`${answer.error.name}: ${answer.error.message}`);
      return answer.value;
    },
    close: () => {},
  };
}

// The image in a web worker of a page, driven over the browser's debugging port.
async function inBrowser(base) {
  const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'http-fetch-cases-'));
  const port = 9800 + Math.floor(Math.random() * 150);
  const child = spawn(browser, ['--headless=new', `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', 'about:blank'], { stdio: 'ignore' });
  const close = async () => {
    // Stop the process tree this script started: the children outlive the launcher.
    if (process.platform === 'win32') {
      try {
        execFileSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { stdio: 'ignore' });
      } catch { child.kill(); }
    } else child.kill();
    await sleep(500);
    try { fs.rmSync(profile, { recursive: true, force: true }); } catch { /* the browser is still exiting */ }
  };
  try {
    let target;
    for (let i = 0; i < 300 && !target; i++) {
      await sleep(50);
      try {
        target = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find((t) => t.type === 'page');
      } catch { /* not up yet */ }
    }
    const socket = new WebSocket(target.webSocketDebuggerUrl);
    await new Promise((resolve, reject) => { socket.onopen = resolve; socket.onerror = reject; });
    const waiting = new Map();
    let next = 1;
    socket.onmessage = ({ data }) => {
      const { id, result, error } = JSON.parse(data);
      if (id) { waiting.get(id)(error ? { error } : result); waiting.delete(id); }
    };
    const send = (method, params = {}) => new Promise((resolve) => {
      waiting.set(next, resolve);
      socket.send(JSON.stringify({ id: next++, method, params }));
    });
    const evaluate = async (expression) => {
      const { result, exceptionDetails } = await send('Runtime.evaluate',
        { expression, awaitPromise: true, returnByValue: true });
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
      return result.value;
    };
    const { product } = await send('Browser.getVersion');
    await send('Page.navigate', { url: `${base}/index.html` });
    while (!await evaluate('document.readyState === "complete" && typeof op === "function"')) await sleep(50);
    return {
      host: product,
      op: async (op, args = null) => {
        const { value, failed } = await evaluate(`op(${JSON.stringify(op)}, ${JSON.stringify(args)})`);
        if (failed) throw new Error(failed);
        return value;
      },
      close: async () => { socket.close(); await close(); },
    };
  } catch (error) {
    await close();
    throw error;
  }
}

(async () => {
  const server = await start(site);
  let failed = 0;
  let passed = 0;
  let left = 0;
  let image;
  try {
    image = await (browser ? inBrowser(server.base) : inNode());
    console.log(image.host);
    for (const { name, needsBrowser } of await image.op('cases')) {
      if (needsBrowser && !browser) { left++; continue; }
      await image.op('run', { name, base: server.base, other: server.other });
      let report;
      for (let i = 0; i < 400; i++) {
        report = await image.op('report');
        if (report.done) break;
        await sleep(25);
      }
      const problems = [...report.failures, ...(report.done ? [] : ['it did not finish'])];
      if (problems.length === 0) passed++; else failed++;
      console.log(`  ${problems.length ? 'FAIL' : 'ok  '} ${name}${report.notes.map((note) => `\n         ${note}`).join('')}`);
      for (const problem of problems) console.log(`         FAILED: ${problem}`);
    }
  } finally {
    if (image) await image.close();
    server.close();
  }
  console.log(`${passed} passed, ${failed} failed${left ? `, ${left} need a browser` : ''}`);
  process.exit(failed ? 1 : 0);
})().catch((error) => { console.error('FAILED', error); process.exit(1); });
