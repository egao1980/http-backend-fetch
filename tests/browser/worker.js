// worker.js -- The image with the cases, in a web worker. The page posts { op, args } and
// gets { value } or { failed }.
importScripts('miser-worker.js', 'js-bridge.js', 'http-fetch.js');

jsBridge.register('cases.sleep', (ms) => new Promise((resolve) => setTimeout(resolve, ms)));

async function start() {
  const miser = jsBridge.attach(await createMiser({
    hostFunctions: jsBridge.hostFunctions,
    print: (line) => console.log(line),
    printErr: (line) => console.error(line),
  }));
  miser.boot(new Uint8Array(await (await fetch('cases.mir')).arrayBuffer()));
  miser.call('http-fetch-cases:start', '');
  jsBridge.connect((text) => miser.call('http-fetch-cases:entry', text));
  return miser;
}

const started = start();
onmessage = async ({ data: { op, args } }) => {
  try {
    const miser = await started;
    const answer = JSON.parse(miser.call('http-fetch-cases:entry', JSON.stringify({ kind: 'call', op, args })));
    postMessage(answer.ok ? { value: answer.value } : { failed: `${answer.error.name}: ${answer.error.message}` });
  } catch (error) {
    postMessage({ failed: String(error) });
  }
};
