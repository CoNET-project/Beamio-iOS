/** @jest-environment node */
// Copied into a disposable archive of READY-r9. The Node bridge exchanges
// commands/events with the real Swift host ledger over loopback HTTP.
import { webcrypto } from 'crypto'
import { ReadableStream, WritableStream, TransformStream } from 'stream/web'
import { runInThisContext } from 'vm'
import { Wallet } from 'ethers'
import { decrypt, readKey, readMessage, readPrivateKey } from 'openpgp'
import { VoiceV4Session } from '../../vendor/conet-chat-sdk/dist/worker/voice-v4-session.js'
import { aesEncryptV1, aesDecryptV1 } from '../../vendor/conet-chat-sdk/dist/voice-channel-v2.js'
import type { VoiceCallV4Config, VoiceV4RuntimeChannel } from '../../vendor/conet-chat-sdk/dist/voice-v4-runtime.js'
import type { V4Channel, V4Pay } from '../../vendor/conet-chat-sdk/dist/voice-v4.js'
import type { NodeInfo, VoiceFrame } from '../../vendor/conet-chat-sdk/dist/types.js'
import { createBrowserVoiceEphemeralV4 } from './voiceEphemeralV4'
import { createOfferV4, createAcceptV4, decryptForOwnTemporary, encryptForPeerTemporary } from './voiceV4Flow'
import { verifyOfferV4, verifyAcceptV4 } from './voiceV4Verification'
import { buildVoiceV4Listen } from './voiceV4Relay'
import { encryptVoiceOfferEnvelope, postVoiceV4Offer } from './voiceV4OfferDelivery'
import { nativeVoiceV4Bridge as bridge } from './nativeVoiceV4Bridge'
import {
  handleShellNativeCallHangup, installNativeCallHangupWatcher, sendNativeV4HangupIntent,
} from '@/utils/nativeCallHangup'
import type { V4Accept, V4Offer } from './voiceV4Schema'

if (!globalThis.crypto) Object.assign(globalThis, { crypto: webcrypto })
Object.assign(globalThis, { ReadableStream, WritableStream, TransformStream })
const fixtures = require('../../spec/voice-v4/fixtures/test-only-pgp.json') as {
  keys: { publicKey: string; privateKey: string }[]
}
const endpoint = 'http://127.0.0.1:18766'
const request = runInThisContext('globalThis.fetch') as typeof fetch
const originalFetch = globalThis.fetch
type Fields = Record<string, unknown>

async function exchange<T>(key: string, value?: unknown): Promise<T | null> {
  const response = await request(endpoint + '/v4-test', {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ key, value }),
  })
  const reply = await response.json()
  if (!response.ok || reply.ok !== true) throw new Error('local exchange refused')
  return reply.value
}

async function until<T>(read: () => Promise<T | null>): Promise<T> {
  const stop = Date.now() + 60_000
  while (Date.now() < stop) {
    const value = await read()
    if (value !== null) return value
    await new Promise(resolve => setTimeout(resolve, 60))
  }
  throw new Error('local interop deadline')
}

test('READY-r9 cold answer, immediate hangup and V4 media on original SI', async () => {
  const wallet = new Wallet('0x' + '22'.repeat(32))
  const ios = '0x9858effd232b4033e47d90003d41ec34ecaeda94'
  const peer = wallet.address.toLowerCase()
  const me = fixtures.keys[3]
  const mePrivate = await readPrivateKey({ armoredKey: me.privateKey })
  const mailboxNodes: nodeInfo[] = await Promise.all(fixtures.keys.slice(0, 3).map(async (fixture, index) => {
    const key = await readKey({ armoredKey: fixture.publicKey })
    return {
      domain: key.getKeyIDs()[0].toHex().toUpperCase(), armoredPublicKey: fixture.publicKey,
      ip_addr: '127.0.0.' + (index + 2), region: 'test', nftNumber: 0,
    } as unknown as nodeInfo
  }))
  const media = await until(() => exchange<{domain:string;armor:string}[]>('si-media-routes'))
  const nodes: NodeInfo[] = media.map((node, index) => ({
    domain:node.domain, armoredPublicKey:node.armor, ip_addr:'127.0.0.' + (index + 11),
    region:'test', nftNumber:0,
  } as NodeInfo))
  const domains = new Set([...mailboxNodes, ...nodes].map(n => n.domain.toUpperCase()))
  globalThis.fetch = ((url, options) => {
    const domain = String(url).match(/^https:\/\/([A-F0-9]+)\.conet\.network\/post$/i)?.[1]
    if (!domain || !domains.has(domain.toUpperCase())) throw new Error('non-fixture destination refused')
    return request(endpoint + '/post', options)
  }) as typeof fetch

  async function deliver(offer: V4Offer, sign: (text: string) => Promise<string>, fromIos: boolean) {
    const armor = await encryptVoiceOfferEnvelope(offer, me.publicKey, sign)
    const own = mailboxNodes[fromIos ? 0 : 1]
    const target = mailboxNodes[fromIos ? 1 : 0]
    expect(await postVoiceV4Offer({ offer, offerArmor: armor, peerPgp: me.publicKey,
      ownRoute: own.armoredPublicKey, calleeRoute: target.armoredPublicKey,
      nodes: mailboxNodes, canSend: () => true })).toBe(true)
    const recipientId = (await readMessage({armoredMessage:armor})).getEncryptionKeyIDs()[0].toHex()
    expect(await exchange('si-mailbox', recipientId)).toBe(armor)
    const original = await decrypt({message:await readMessage({armoredMessage:armor}), decryptionKeys:mePrivate})
    const envelope = JSON.parse(Buffer.from(String(original.data), 'base64').toString())
    expect(JSON.parse(envelope.text)).toEqual(offer)
    return until(() => exchange<Fields>('si-wake', { callId:offer.callId, sessionId:offer.sessionId }))
  }

  try {
    for (const lane of ['ios-caller', 'ios-callee', 'ios-page-end', 'ios-caller-loss'] as const) {
      bridge.clearReady()
      const put = (key: string, value: unknown) => exchange(lane + '-' + key, value)
      const get = <T>(key: string) => until(() => exchange<T>(lane + '-' + key))
      const role = lane === 'ios-callee' ? 'caller' : 'callee'
      const store = createBrowserVoiceEphemeralV4()
      let offer: V4Offer
      let accept: V4Accept
      if (role === 'callee') {
        expect(bridge.noteReady(await get('ready'), ios)).toBe(true)
        const signed = await get<{ offer: V4Offer; generation: string }>('offer')
        offer = signed.offer
        expect(await verifyOfferV4(offer, peer)).toBe(true)
        expect(bridge.retainOutgoing(offer, ios)).toBe(true)
        expect(bridge.bindCaller({ callId:offer.callId, sessionId:offer.sessionId,
          eoa:ios, generation:signed.generation, offerSig:offer.sig }, ios)).toBe(true)
        await deliver(offer, async text => {
          await put('offer-envelope-text', text)
          return get<string>('offer-envelope-sig')
        }, true)
        await put('offer-stored', true)
        accept = await createAcceptV4(wallet, offer, store)
        await put('callback', await encryptForPeerTemporary(offer.cv, JSON.stringify(accept)))
        const decrypted = JSON.parse(await get<string>('ios-callback-plain')) as V4Accept
        expect(decrypted).toEqual(accept)
        expect(await bridge.acceptReceived(decrypted, async cmd => {
          await put('accept-command', cmd)
          return get('accept-ack')
        })).toBe(true)
      } else {
        await get('listen')
        offer = await createOfferV4(wallet, ios, store)
        const wake = await deliver(offer, text => wallet.signMessage(text), false)
        await put('wake', wake)
        expect(bridge.noteReady(await get('ready'), ios)).toBe(true)
        expect(bridge.noteUnlock(await get('unlock'))).toBe(true)
        const inbound = JSON.parse(await get<string>('sdk-mailbox-line'))
        expect(JSON.parse(inbound.text)).toEqual(offer)
        expect(bridge.bindPendingUnlock(JSON.parse(inbound.text), ios)).toBe(true)
        const shown = bridge.takeShown(ios, true)
        expect(shown).not.toBeNull()
        await put('shown', shown)
        expect(await bridge.requestAnswerUnlock(bridge.answerUnlockContext(ios)!,
          { type:'nativeIdentityCheck', reqId:7000000000001, eoa:ios }, async cmd => {
            await put('unlock-command', cmd)
            return get('unlock-ack')
          })).toBe('unlocked')
        bridge.noteUiReady(ios)
        expect(await bridge.resumeAnswer(ios, async id => {
          await put('resume-command', { reqId:821000002, ...id })
          return get('resume-ack')
        })).toBe(true)
        const ready = await get<Fields>('accept-ready')
        expect(await bridge.acceptReady(ready, async signed => {
          await put('callback', await encryptForPeerTemporary(offer.cv, JSON.stringify(signed)))
          return true
        })).toBe(true)
        const protectedArmor = await get<string>('callback')
        const plaintext = await decryptForOwnTemporary(store, [offer.cv, offer.cV], protectedArmor)
        expect(plaintext).not.toBeNull()
        accept = JSON.parse(plaintext!)
      }
      expect(await verifyAcceptV4(accept, offer)).toBe(true)
      const listens = async (ch: V4Channel, pay: V4Pay): Promise<VoiceV4RuntimeChannel> => {
        const commands: VoiceV4RuntimeChannel['listens'] = {}
        for (const node of nodes) commands[node.domain] = await buildVoiceV4Listen(ch, pay, accept.from, node.domain, store)
        return { ...ch, listens: commands }
      }
      const uiKey = webcrypto.getRandomValues(new Uint8Array(32))
      const cfg: VoiceCallV4Config = {
        v:4, callId:offer.callId, sessionId:offer.sessionId, setupDeadline:offer.createdAt + 60_000,
        role, self:peer, peer:ios, uiKey:Buffer.from(uiKey).toString('base64'),
        own: role === 'caller'
          ? { voice:await listens(offer.cv, accept.cv_pay), video:await listens(offer.cV, accept.cV_pay) }
          : { voice:await listens(accept.ev, accept.ev_pay), video:await listens(accept.eV, accept.eV_pay) },
        remote:role === 'caller' ? { voice:accept.ev, video:accept.eV } : { voice:offer.cv, video:offer.cV },
        avoidRoutes:mailboxNodes.slice(0,2).map(n => n.armoredPublicKey),
      }
      const received: VoiceFrame[] = []
      const session = new VoiceV4Session(cfg, nodes, peer, text => wallet.signMessage(text), frame => received.push(frame))
      try {
        expect(await session.start()).toBe(true)
        await put('pwa-active', true)
        expect(bridge.notePhase(await get('ios-active'))).toBe(true)
        const send = async (mediaKind?: 'video') => {
          const payload = new Uint8Array(mediaKind ? [40,0,41] : [30,0,31])
          return session.send({ callId:cfg.callId, payload:await aesEncryptV1(uiKey, payload),
            ...(mediaKind ? { mediaKind } : {}) })
        }
        expect(await send()).toBe(true)
        expect(await send('video')).toBe(true)
        await until(async () => received.length >= 2 ? true : null)
        const audio = received.find(frame => frame.mediaKind !== 'video')!
        const video = received.find(frame => frame.mediaKind === 'video')!
        expect(await aesDecryptV1(uiKey,audio.payload)).toEqual(new Uint8Array([10,0,11]))
        expect(await aesDecryptV1(uiKey,video.payload)).toEqual(new Uint8Array([20,0,21]))
        await put('pwa-media', true)
        await get('ios-media')
        if (lane === 'ios-caller-loss') {
          await put('loss-start', Date.now())
          await session.stop(false)
          expect(bridge.noteTerminal(await get('ios-terminal'))).toBe('connection_lost')
        } else if (lane === 'ios-caller') {
          await put('peer-end-start', Date.now())
          await session.stop(true)
          expect(bridge.noteTerminal(await get('ios-terminal'))).toBe('authenticated_peer_end')
        } else {
          const commands: Fields[] = []
          const page = new EventTarget() as EventTarget & Fields
          page.top = page.self = page
          page.CashTreesIOS = { voiceV4Hangup: (cmd: Fields) => commands.push(cmd) }
          Object.assign(globalThis, { window:page })
          const remove = installNativeCallHangupWatcher(payload => handleShellNativeCallHangup(payload,ios))
          try {
            if (lane === 'ios-callee') {
              const system = await get<Fields>('system-hangup')
              const detail = system.event as Fields
              const dispatch = (event: Fields) => {
                const e = new Event('cashtreesios')
                Object.assign(e, { detail:{ action:'chatModuleEvent',event } })
                page.dispatchEvent(e)
              }
              dispatch({ ...detail, generation:'f'.repeat(32) })
              expect(commands).toEqual([])
              dispatch(detail)
              dispatch(detail)
            } else {
              expect(sendNativeV4HangupIntent(offer.callId,offer.sessionId,ios)).toBe(true)
              expect(sendNativeV4HangupIntent(offer.callId,offer.sessionId,ios)).toBe(false)
            }
            expect(commands).toHaveLength(1)
            expect(commands[0]).toMatchObject({action:'voiceV4Hangup', callId:offer.callId,
              sessionId:offer.sessionId,eoa:ios,generation:expect.stringMatching(/^[a-f0-9]{32}$/)})
          } finally {
            remove?.()
            delete (globalThis as unknown as Fields).window
          }
          await put(lane === 'ios-callee' ? 'system-command' : 'page-command', commands[0])
          await until(async () => received.length >= 3 ? true : null)
          const terminal = await aesDecryptV1(uiKey,received[2].payload)
          expect(JSON.parse(new TextDecoder().decode(terminal))).toMatchObject({
            type:'voice_end_v1',callId:offer.callId,sessionId:offer.sessionId,from:ios,
          })
          expect(bridge.noteTerminal(await get('ios-terminal'))).toBe('local_hangup')
          await put('pwa-terminal', 'authenticated_peer_end')
        }
        console.log('PWA_R9_IOS_LOOPBACK_PASSED',lane)
      } finally {
        await session.stop(false)
        await Promise.all([cfg.own.voice.sid,cfg.own.video.sid].map(sid => store.forget({ sid })))
      }
    }
    expect(await exchange('si-counters')).toMatchObject({ offerStores:4,offerFetches:1 })
  } finally {
    bridge.clearReady()
    globalThis.fetch = originalFetch
  }
}, 160_000)
