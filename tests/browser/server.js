// server.js -- What the cases of cases.lisp talk to: an httpbin-shaped origin that also
// serves the test page, and a second origin (another port) for CORS. On 127.0.0.1 only.
'use strict';
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const zlib = require('node:zlib');

const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.wasm': 'application/wasm' };
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function read(request) {
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  return Buffer.concat(chunks);
}

function start(site) {
  const aborted = new Set(); // ids of the streams whose client left before the end
  const attempts = new Map();
  const payloads = new Map();

  async function answer(request, response, cors) {
    const url = new URL(request.url, 'http://x');
    const [, route, ...rest] = url.pathname.split('/');
    const send = (status, body = '', headers = {}) => response.writeHead(status, headers).end(body);
    const json = (value, headers = {}) =>
      send(200, JSON.stringify(value), { 'Content-Type': 'application/json', ...headers });
    const body = await read(request);
    if (cors && url.searchParams.has('allow')) {
      response.setHeader('Access-Control-Allow-Origin', request.headers.origin ?? '*');
      response.setHeader('Access-Control-Allow-Headers', url.searchParams.get('allow'));
      if (request.method === 'OPTIONS') return send(204);
    }
    switch (route) {
      case 'get': case 'post': case 'put': case 'patch': case 'delete': {
        const args = {};
        for (const key of url.searchParams.keys()) {
          const values = url.searchParams.getAll(key);
          args[key] = values.length > 1 ? values : values[0];
        }
        return json({ method: request.method, url: request.url, args, headers: request.headers, data: body.toString('utf8') },
          { 'X-Hidden': 'from the server' });
      }
      case 'echo': return send(200, body, { 'Content-Type': request.headers['content-type'] ?? 'application/octet-stream' });
      case 'json': return json({ slideshow: { title: 'parity' } });
      case 'bytes': return send(200, Buffer.from(Array.from({ length: Number(rest[0]) }, (_, i) => i % 256)));
      case 'payload': { // payload/KIND/N: N octets, UTF-8 or not, made before they are measured
        const key = url.pathname;
        if (!payloads.has(key)) {
          payloads.set(key, Buffer.alloc(Number(rest[1]), rest[0] === 'text' ? 'A line of text, \u00e9.\n' : Buffer.from([0xff, 0, 0x80, 7])));
        }
        return send(200, payloads.get(key));
      }
      case 'length': return send(200, String(body.length));
      case 'gzip': return send(200, zlib.gzipSync('{"gzipped": true}'), { 'Content-Encoding': 'gzip', 'Content-Type': 'application/json' });
      case 'deflate': return send(200, zlib.deflateSync('{"deflated": true}'), { 'Content-Encoding': 'deflate', 'Content-Type': 'application/json' });
      case 'brotli': return send(200, zlib.brotliCompressSync('{"brotli": true}'), { 'Content-Encoding': 'br', 'Content-Type': 'application/json' });
      case 'redirect': { // redirect/N: N hops, then /get
        const left = Number(rest[0]);
        return send(302, '', { Location: left > 1 ? `/redirect/${left - 1}` : '/get' });
      }
      case 'status': return send(Number(rest[0]), Number(rest[0]) === 204 ? '' : `status ${rest[0]}`);
      case 'delay': await sleep(1000 * Number(rest[0])); return send(200, 'late');
      case 'basic-auth': {
        const want = `Basic ${Buffer.from(rest.join(':')).toString('base64')}`;
        return request.headers.authorization === want ? json({ authenticated: true }) : send(401, 'unauthorized');
      }
      case 'bearer':
        return /^Bearer /.test(request.headers.authorization ?? '')
          ? json({ token: request.headers.authorization.slice(7) }) : send(401, 'unauthorized');
      case 'cookies':
        if (rest[0] === 'set') return send(200, 'set', { 'Set-Cookie': `${url.search.slice(1)}; Path=/` });
        return json({ cookies: request.headers.cookie ?? '' });
      case 'flaky': { // flaky/ID: 503 the first time
        const n = (attempts.get(rest[0]) ?? 0) + 1;
        attempts.set(rest[0], n);
        return send(n === 1 ? 503 : 200, `attempt ${n}`);
      }
      case 'cached': { // cached/ID/AGE/LIMIT: how often it was asked for, good for AGE s; no answer after LIMIT times
        const n = (attempts.get(url.pathname) ?? 0) + 1;
        attempts.set(url.pathname, n);
        if (rest[2] && n > Number(rest[2])) return response.destroy();
        return send(200, String(n), { 'Cache-Control': `max-age=${rest[1]}` });
      }
      case 'break': // a body that ends before its Content-Length
        response.writeHead(200, { 'Content-Length': 1000 }).write('the beginning');
        await sleep(100);
        return response.destroy();
      case 'stream': { // stream/N/MS/ID: N chunks, MS apart; with ?stall, a long pause after the second
        const [count, ms, id] = [Number(rest[0]), Number(rest[1]), rest[2]];
        response.on('close', () => { if (!response.writableEnded) aborted.add(id); });
        response.writeHead(200, { 'Content-Type': 'text/plain' });
        for (let i = 1; i <= count && !response.destroyed; i++) {
          response.write(`chunk ${i} \u00e9\n`);
          await sleep(url.searchParams.has('stall') && i === 2 ? 5000 : ms);
        }
        return response.end();
      }
      case 'aborted': return json(aborted.has(rest[0]));
      default: {
        const file = path.join(site, path.basename(url.pathname) || 'index.html');
        if (cors || !fs.existsSync(file)) return send(404, 'not found');
        return send(200, fs.readFileSync(file), { 'Content-Type': TYPES[path.extname(file)] ?? 'application/octet-stream' });
      }
    }
  }

  const listen = (cors) => new Promise((resolve) => {
    const server = http.createServer((request, response) => {
      answer(request, response, cors).catch(() => response.destroy());
    });
    server.listen(0, '127.0.0.1', () => resolve({ server, origin: `http://127.0.0.1:${server.address().port}` }));
  });
  return Promise.all([listen(false), listen(true)]).then(([home, other]) => ({
    base: home.origin,
    other: other.origin,
    close: () => { for (const { server } of [home, other]) { server.closeAllConnections(); server.close(); } },
  }));
}

module.exports = { start };
