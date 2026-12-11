// Test-only HTTP/SSE shell around the unmodified CoNET-SI voiceForward.ts handlers.
// --wrapped also exercises real entry/relay OpenPGP envelopes on localhost.
const net = require('net');
const path = require('path');
const fs = require('fs');
const vm = require('vm');
const { createRequire } = require('module');
const siRoot = path.resolve(__dirname, '../../../../CoNET-SI');
const ts = require(path.join(siRoot, 'node_modules/typescript'));
const sourcePath = siRoot + '/src/util/voiceForward.ts';
const siRequire = createRequire(siRoot + '/package.json');
const source = ts.transpileModule(fs.readFileSync(sourcePath, 'utf8'), {
  compilerOptions: {module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, esModuleInterop: true}
}).outputText;
const response200Html = (socket, body) => {
  const bytes = Buffer.from(body);
  socket.write('HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ' + bytes.length + '\r\nConnection: close\r\n\r\n');
  socket.end(bytes);
};
const requireForSource = name => {
  if (name === './logger') return {logger: () => {}};
  if (name === './htmlResponse') return {distorySocket: socket => socket.destroy(), response200Html};
  if (name === './util') return {isLivenessListenSocketStale: () => false};
  return siRequire(name);
};
function relayHandlers() {
  const handler = {};
  vm.runInNewContext(source, {exports: handler, require: requireForSource, Buffer,
    Uint8Array, Date, setTimeout, clearTimeout, console}, {filename: sourcePath});
  return handler;
}
const exportsObject = relayHandlers();
const wallet = new (siRequire('ethers').Wallet)('0x' + '77'.repeat(32));
const wrapped = process.argv.includes('--wrapped');
const port = wrapped ? 18766 : 18765;
const pgp = wrapped ? siRequire('openpgp') : null;
const routes = new Map();
const exchanges = new Map();
const offerRecords = new Map();
const mailboxArmors = new Map();
const wakeEvents = new Map();
const mediaRoutes = [];
const parkedChunks = new Map();
let offerStores = 0;
let offerFetches = 0;
let redirectResponses = 0;
let redirectTargets = 0;
const offerHandlers = {};
if (wrapped) {
  const commandFile = path.join(siRoot, 'src/util/localNodeCommand.ts');
  const commandSource = fs.readFileSync(commandFile, 'utf8');
  const start = commandSource.indexOf('const VOICE_OFFER_ARMOR_MAX');
  const end = commandSource.indexOf('const socketForward =', start);
  if (start < 0 || end <= start) throw new Error('original SI offer handlers not found');
  const handlers = ts.transpileModule(commandSource.slice(start, end), {
    compilerOptions: {target: ts.ScriptTarget.ES2022}
  }).outputText;
  vm.runInNewContext(handlers + '\nObject.assign(offerHandlers,{handleVoiceOfferStore,handleVoiceOfferFetch})', {
    offerHandlers, Date, response200Html, readMessage: pgp.readMessage,
    logger: () => {}, Colors: {cyan: String, yellow: String},
    storeVoiceOffer(callId, sessionId, offerArmor, expiresAt) {
      const k = callId + ':' + sessionId;
      if (offerRecords.has(k)) throw new Error('offer was posted twice');
      offerStores += 1;
      offerRecords.set(k, {callId, sessionId, offerArmor, expiresAt});
      return true;
    },
    fetchVoiceOffer(callId, sessionId) {
      offerFetches += 1;
      return offerRecords.get(callId + ':' + sessionId);
    },
    getSingleEncryptionKeyId: ids => ids.length === 1 ? ids[0].toHex() : '',
    getRoute: async () => ['fixture-mailbox'],
    nodeIpAddr: 'fixture-mailbox',
    saveLocal: (armor, keyId) => mailboxArmors.set(keyId, armor),
    findMailboxClientsByPgpKeyId: () => [],
    isLivenessListenSocketStale: () => false,
    forWardPGPMessageToClient: () => {},
    getClientWalletAddress: async () => 'fixture-callee',
    notifyVoiceCallPush: wake => wakeEvents.set(wake.callId + ':' + wake.sessionId, wake),
  }, {filename: commandFile});
}
async function installRoutes() {
  if (!pgp) return;
  const fixture = require('../CashTrees_iOSTests/Fixtures/voice-v4/fixtures/test-only-pgp.json');
  const register = async key => {
    const privateKey = await pgp.readPrivateKey({armoredKey: key.privateKey});
    const [domain] = privateKey.getKeyIDs().map(id => id.toHex().toUpperCase());
    const route = {domain, privateKey, handler: relayHandlers()};
    for (const id of privateKey.getKeyIDs()) {
      routes.set(id.toHex().toUpperCase(), route);
    }
    return {domain, armor:key.publicKey};
  };
  for (const key of fixture.keys) await register(key);
  for (let i = 0; i < 2; ++i) {
    const key = await pgp.generateKey({
      type:'ecc', curve:'curve25519Legacy', userIDs:[{name:'isolated Voice V4 media route'}],
    });
    mediaRoutes.push(await register(key));
  }
}
async function peel(armor) {
  const message = await pgp.readMessage({armoredMessage: armor});
  const ids = message.getEncryptionKeyIDs();
  if (ids.length !== 1) throw new Error('route recipient');
  const route = routes.get(ids[0].toHex().toUpperCase());
  if (!route) throw new Error('unknown route');
  const opened = await pgp.decrypt({message, decryptionKeys: route.privateKey, format: 'binary'});
  return {route, bytes: Buffer.from(opened.data)};
}
async function routeWrapped(socket, armor) {
  const entry = await peel(armor);
  const relay = await peel(entry.bytes.toString('utf8'));
  if (entry.route.domain === relay.route.domain) throw new Error('same entry and relay');
  const {handler, domain} = relay.route;
  if (handler.isVoiceChunk(relay.bytes)) {
    const parked = parkedChunks.get(relay.bytes.subarray(4, 20).toString('hex'));
    if (parked) {
      parked.posts += 1;
      if (!parked.released) await new Promise(resolve => parked.waiters.push(resolve));
    }
    handler.handleVoiceChunk(socket, relay.bytes);
    return;
  }
  const command = JSON.parse(Buffer.from(relay.bytes.toString('utf8'), 'base64').toString('utf8'));
  if (command.command === 'voice_listen') {
    await handler.handleVoiceListen(socket, command, wallet, domain);
  } else if (command.command === 'voice_unlisten') {
    handler.handleVoiceUnlisten(socket, command);
  } else if (command.command === 'voice_offer_store') {
    await offerHandlers.handleVoiceOfferStore(socket, command);
  } else if (command.command === 'voice_offer_fetch') {
    await offerHandlers.handleVoiceOfferFetch(socket, command);
  } else {
    throw new Error('unknown wrapped command');
  }
}
const server = net.createServer(socket => {
  let incoming = Buffer.alloc(0);
  const onData = chunk => {
    incoming = Buffer.concat([incoming, chunk]);
    const split = incoming.indexOf('\r\n\r\n');
    if (split < 0) return;
    const head = incoming.subarray(0, split).toString('utf8');
    if (wrapped && /^(?:POST|GET) \/redirect-sink HTTP\/1\./.test(head)) {
      redirectTargets += 1;
      socket.off('data', onData);
      return response200Html(socket, JSON.stringify({ok:true}));
    }
    const size = Number(head.match(/(?:^|\r\n)content-length:\s*(\d+)/i)?.[1] || 0);
    if (!Number.isSafeInteger(size) || size < 1 || size > 64 * 1024) return response200Html(socket, JSON.stringify({ok:false,error:'bad_size'}));
    if (incoming.length < split + 4 + size) return;
    socket.off('data', onData);
    try {
      if (wrapped && head.startsWith('POST /post HTTP/1.1') &&
          /^Host: redirect-probe\.conet\.network$/im.test(head)) {
        redirectResponses += 1;
        return socket.end('HTTP/1.1 307 Temporary Redirect\r\n' +
          'Location: http://127.0.0.1:18766/redirect-sink\r\nContent-Length: 0\r\nConnection: close\r\n\r\n');
      }
      const body = JSON.parse(incoming.subarray(split + 4, split + 4 + size).toString('utf8'));
      if (wrapped && head.startsWith('POST /v4-test HTTP/1.1')) {
        const {key, value} = body;
        if (['si-park-chunk', 'si-park-state', 'si-release-chunk'].includes(key)) {
          if (typeof value !== 'string' || !/^[0-9a-f]{32}$/.test(value)) throw new Error('bad sid');
          if (key === 'si-park-chunk') parkedChunks.set(value, {posts:0, released:false, waiters:[]});
          const parked = parkedChunks.get(value);
          if (!parked) throw new Error('sid not parked');
          if (key === 'si-release-chunk') {
            parked.released = true;
            for (const release of parked.waiters.splice(0)) release();
          }
          return response200Html(socket, JSON.stringify({ok:true,value:{posts:parked.posts,released:parked.released}}));
        }
        if (key === 'si-counters') {
          return response200Html(socket, JSON.stringify({ok:true,value:{offerStores,offerFetches}}));
        }
        if (key === 'si-origin-counters') {
          return response200Html(socket, JSON.stringify({ok:true,value:{redirectResponses,redirectTargets}}));
        }
        if (key === 'si-media-routes') {
          return response200Html(socket, JSON.stringify({ok:true,value:mediaRoutes}));
        }
        if (key === 'si-wake') {
          const {callId, sessionId} = value;
          const wake = wakeEvents.get(callId + ':' + sessionId);
          return response200Html(socket, JSON.stringify({ok:true,value:wake ?
            {callId:wake.callId,sessionId:wake.sessionId,expiresAt:wake.expiresAt} : null}));
        }
        if (key === 'si-mailbox') {
          const armor = mailboxArmors.get(value);
          return response200Html(socket, JSON.stringify({ok:true,value:armor ?? null}));
        }
        if (typeof key !== 'string' || !/^[a-z-]{1,40}$/.test(key)) {
          return response200Html(socket, JSON.stringify({ok:false,error:'bad_exchange_key'}));
        }
        if (value !== undefined) exchanges.set(key, value);
        response200Html(socket, JSON.stringify({ok:true,value:exchanges.get(key) ?? null}));
      } else if (wrapped) {
        routeWrapped(socket, body.data).catch(() =>
          response200Html(socket, JSON.stringify({ok:false,error:'route_decode'})));
      } else if (body.command === 'voice_listen') {
        exportsObject.handleVoiceListen(socket, body, wallet, 'TEST').catch(() => socket.destroy());
      } else if (typeof body.literal === 'string') {
        exportsObject.handleVoiceChunk(socket, Buffer.from(body.literal, 'base64'));
      } else response200Html(socket, JSON.stringify({ok:false,error:'unknown_test_command'}));
    } catch { response200Html(socket, JSON.stringify({ok:false,error:'bad_json'})); }
  };
  socket.on('data', onData);
});
installRoutes().then(() =>
  server.listen(port, '127.0.0.1', () => process.stdout.write(JSON.stringify({ready:true,port,source:sourcePath,wrapped})+'\n'))
).catch(error => {
  process.stderr.write(String(error) + '\n');
  process.exitCode = 1;
});
for (const signal of ['SIGINT','SIGTERM']) process.on(signal, () => server.close(() => process.exit(0)));
