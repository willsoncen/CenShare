/**
 * Smoke test for the CenShare relay (no deployment, local only).
 *
 * Expects the server running locally, e.g.:
 *   PORT=3100 npm run dev        # terminal 1
 *   npm run smoke                # terminal 2
 *
 * Env:
 *   CEN_RELAY_WS   default ws://127.0.0.1:3100/ws
 *   CEN_RELAY_HTTP default http://127.0.0.1:3100
 *
 * Flow exercised:
 *   1. Two devices register, both see each other in device_list.
 *   2. Pairing: A requests pairing with B by name, B confirms with the
 *      6-digit code, both get pair_result ok=true.
 *   3. Unpaired device C is rejected with not_paired.
 *   4. Transfer: A requests, B accepts, A gets a one-time token +
 *      directAddresses (lan before tailscale) + relayUrl.
 *   5. Relay fallback: B opens GET /relay/:id/stream, A POSTs one chunk,
 *      B reads the framed chunk and verifies the bytes.
 *   6. A reports transfer_done; the token is consumed (re-using it fails).
 */
import WebSocket from 'ws';

const WS_URL = process.env.CEN_RELAY_WS ?? 'ws://127.0.0.1:3100/ws';
const HTTP_URL = (process.env.CEN_RELAY_HTTP ?? 'http://127.0.0.1:3100').replace(/\/$/, '');

let failures = 0;
function check(name, cond, extra = '') {
  console.log(`${cond ? 'PASS' : 'FAIL'}  ${name}${extra ? ` — ${extra}` : ''}`);
  if (!cond) failures += 1;
}

function connect(device) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(WS_URL);
    const inbox = [];
    const waiters = [];
    ws.on('message', (raw) => {
      const msg = JSON.parse(raw.toString('utf8'));
      inbox.push(msg);
      for (let i = waiters.length - 1; i >= 0; i -= 1) {
        if (waiters[i].pred(msg)) {
          waiters.splice(i, 1)[0].resolve(msg);
        }
      }
    });
    ws.on('open', () => {
      ws.send(JSON.stringify({ type: 'register', device, timestampMs: Date.now() }));
    });
    ws.on('error', reject);
    const waitFor = (pred, timeoutMs = 5000) =>
      new Promise((resolveWait, rejectWait) => {
        const found = inbox.find(pred);
        if (found) return resolveWait(found);
        const timer = setTimeout(() => rejectWait(new Error('timeout waiting for message')), timeoutMs);
        waiters.push({
          pred,
          resolve: (m) => {
            clearTimeout(timer);
            resolveWait(m);
          },
        });
      });
    waitFor((m) => m.type === 'registered', 5000)
      .then(() => resolve({ ws, waitFor, inbox }))
      .catch(reject);
  });
}

const deviceA = {
  deviceId: '11111111-1111-4111-8111-111111111111',
  deviceName: 'Pixel9Pro',
  platform: 'android',
  model: 'Pixel 9 Pro',
  appVersion: '1.0.0',
  addresses: [
    { kind: 'lan', ip: '192.168.1.42', port: 53317 },
    { kind: 'tailscale', ip: '100.64.0.11', port: 53317 },
  ],
};
const deviceB = {
  deviceId: '22222222-2222-4222-8222-222222222222',
  deviceName: 'nova14pro',
  platform: 'harmonyos',
  model: 'nova 14 Pro',
  appVersion: '1.0.0',
  addresses: [
    { kind: 'lan', ip: '192.168.1.23', port: 53317 },
    { kind: 'tailscale', ip: '100.64.0.10', port: 53317 },
  ],
};
const deviceC = {
  deviceId: '33333333-3333-4333-8333-333333333333',
  deviceName: 'Windows',
  platform: 'windows',
  model: 'Windows Laptop',
  appVersion: '1.0.0',
  addresses: [{ kind: 'lan', ip: '192.168.1.50', port: 53317 }],
};

const send = (ws, obj) => ws.send(JSON.stringify(obj));

async function main() {
  const a = await connect(deviceA);
  const b = await connect(deviceB);
  check('A registered', true);
  check('B registered', true);

  const listA = await a.waitFor(
    (m) => m.type === 'device_list' && m.devices.some((d) => d.deviceName === 'nova14pro'),
  );
  check('device_list shows B to A', true, `${listA.devices.map((d) => d.deviceName).join(',')}`);

  // --- Pairing ---
  send(a.ws, { type: 'pair_request', fromDeviceId: deviceA.deviceId, toDeviceName: 'nova14pro' });
  const offer = await b.waitFor((m) => m.type === 'pair_offer');
  check('pair_offer delivered to B', true, `code length ${offer.code.length}`);
  check('pairing code is 6 digits', /^\d{6}$/.test(offer.code));
  const codeMsg = await a.waitFor((m) => m.type === 'pair_code');
  check('pair_code delivered to A for display', codeMsg.code === offer.code);
  send(b.ws, {
    type: 'pair_confirm',
    fromDeviceId: deviceA.deviceId,
    toDeviceId: deviceB.deviceId,
    code: offer.code,
  });
  const resultB = await b.waitFor((m) => m.type === 'pair_result');
  const resultA = await a.waitFor((m) => m.type === 'pair_result');
  check('pair_result ok on both sides', resultA.ok === true && resultB.ok === true);

  // --- Unpaired device C must be rejected ---
  const c = await connect(deviceC);
  send(c.ws, {
    type: 'request_transfer',
    transferId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
    fromDeviceId: deviceC.deviceId,
    toDeviceId: deviceB.deviceId,
    file: { fileName: 'x.bin', fileSize: 5, mimeType: 'application/octet-stream', sha256: '00', chunkSize: 1048576, chunkCount: 1 },
    timestampMs: Date.now(),
  });
  const errC = await c.waitFor((m) => m.type === 'error');
  check('unpaired transfer rejected (not_paired)', errC.code === 'not_paired', errC.code);

  // --- Transfer offer / accept ---
  const transferId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const payload = Buffer.from('hello censhare relay', 'utf8');
  send(a.ws, {
    type: 'request_transfer',
    transferId,
    fromDeviceId: deviceA.deviceId,
    toDeviceId: deviceB.deviceId,
    file: {
      fileName: 'hello.txt',
      fileSize: payload.length,
      mimeType: 'text/plain',
      sha256: 'deadbeef',
      chunkSize: 1048576,
      chunkCount: 1,
    },
    timestampMs: Date.now(),
  });
  const transferOffer = await b.waitFor((m) => m.type === 'transfer_offer');
  check('transfer_offer delivered to B', transferOffer.transferId === transferId);
  send(b.ws, { type: 'transfer_accept', transferId, accepted: true });
  const accept = await a.waitFor((m) => m.type === 'transfer_accept' && m.accepted === true);
  check('transfer_accept carries one-time token', typeof accept.oneTimeToken === 'string');
  check(
    'directAddresses ordered lan before tailscale',
    accept.directAddresses[0].kind === 'lan' && accept.directAddresses[1].kind === 'tailscale',
    JSON.stringify(accept.directAddresses.map((d) => d.kind)),
  );
  check(
    'relayUrl present',
    accept.relayUrl.endsWith(`/relay/${transferId}`),
    accept.relayUrl,
  );

  // --- Relay fallback: B streams, A uploads one chunk ---
  // NOTE: the receiver stream is opened with node:http, not fetch:
  // undici's shared fetch agent holds the streaming GET connection open
  // and can stall a second fetch from the same process. Real clients are
  // separate devices/processes, so this is a test-harness artifact only.
  const { get: httpGet } = await import('node:http');
  const streamUrl = new URL(`${HTTP_URL}/relay/${transferId}/stream?token=${accept.oneTimeToken}`);
  const framedPromise = new Promise((resolveFrame, rejectFrame) => {
    const req = httpGet(streamUrl, (res) => {
      if (res.statusCode !== 200) {
        rejectFrame(new Error(`stream HTTP ${res.statusCode}`));
        return;
      }
      const chunks = [];
      let got = 0;
      res.on('data', (c) => {
        chunks.push(Buffer.from(c));
        got += c.length;
        if (got >= 8 + payload.length) {
          req.destroy();
          resolveFrame(Buffer.concat(chunks));
        }
      });
      res.on('error', rejectFrame);
    });
    req.on('error', rejectFrame);
    setTimeout(() => rejectFrame(new Error('stream read timeout')), 10000);
  });
  const up = await fetch(
    `${HTTP_URL}/relay/${transferId}?token=${accept.oneTimeToken}&chunkIndex=0`,
    {
      method: 'POST',
      headers: { 'Content-Type': 'application/octet-stream' },
      body: payload,
      signal: AbortSignal.timeout(10000),
    },
  );
  const upJson = await up.json();
  check('chunk upload ok', up.status === 200 && upJson.ok === true, `HTTP ${up.status}`);
  check('chunk was forwarded live to receiver stream', upJson.forwarded === true);
  const framed = await framedPromise;
  const chunkIndex = framed.readUInt32BE(0);
  const length = framed.readUInt32BE(4);
  const body = framed.subarray(8, 8 + length);
  check('framed chunk index/length correct', chunkIndex === 0 && length === payload.length);
  check('relayed bytes match original', body.equals(payload));

  // --- Finish: token is consumed ---
  send(a.ws, { type: 'transfer_done', transferId, sha256: 'deadbeef', ok: true });
  const doneB = await b.waitFor((m) => m.type === 'transfer_done');
  check('transfer_done forwarded to B', doneB.transferId === transferId);
  const reuse = await fetch(
    `${HTTP_URL}/relay/${transferId}?token=${accept.oneTimeToken}&chunkIndex=0`,
    {
      method: 'POST',
      headers: { 'Content-Type': 'application/octet-stream' },
      body: payload,
      signal: AbortSignal.timeout(10000),
    },
  );
  check(
    'token reuse rejected after done',
    reuse.status === 401 || reuse.status === 404,
    `HTTP ${reuse.status} (session deleted on done, so 404 transfer_not_found)`,
  );

  // --- Heartbeat ---
  send(a.ws, { type: 'ping', timestampMs: Date.now() });
  const pong = await a.waitFor((m) => m.type === 'pong');
  check('ping/pong heartbeat', pong.type === 'pong');

  for (const client of [a, b, c]) client.ws.close();
  console.log(failures === 0 ? '\nSMOKE OK' : `\nSMOKE FAILED (${failures} failures)`);
  process.exit(failures === 0 ? 0 : 1);
}

main().catch((err) => {
  console.error('SMOKE ERROR', err);
  process.exit(1);
});
