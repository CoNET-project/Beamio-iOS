import Foundation
import Testing
@testable import ConetChatSDK
import JavaScriptCore

@testable import CashTrees_iOS
/// The isolated SI loopback run (r9). Unset: the test is reported as skipped, never as passed.
private let r9SiLoopbackEnabled = ProcessInfo.processInfo.environment["V4_SI_PWA_LOOPBACK"] == "1"

@Suite(.serialized)
struct VoiceV4ContractTests {
    private final class BundleToken {}

    private final class SiEventSink: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var events = [[String: Any]]()
        private let arrived = DispatchSemaphore(value: 0)
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            pending.append(data)
            let delimiter = Data("\r\n\r\n".utf8)
            while let range = pending.range(of: delimiter) {
                let frame = pending.subdata(in: 0..<range.lowerBound)
                pending.removeSubrange(0..<range.upperBound)
                let line = String(data: frame, encoding: .utf8)?.split(separator: "\n")
                    .first { $0.hasPrefix("data: ") }
                if let line,
                   let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8)) as? [String: Any] {
                    events.append(json)
                    arrived.signal()
                }
            }
            lock.unlock()
        }
        func next(seconds: TimeInterval = 5) -> [String: Any]? {
            guard arrived.wait(timeout: .now() + seconds) == .success else { return nil }
            lock.lock(); defer { lock.unlock() }
            return events.isEmpty ? nil : events.removeFirst()
        }
    }

    @Test func r4InjectedBridgePreservesNestedSignedOffer() throws {
        let context = try #require(JSContext())
        context.evaluateScript("var posted=[]; var window={webkit:{messageHandlers:{CashTreesIOS:{postMessage:function(v){posted.push(v);}}}}}; var sessionStorage={getItem:function(){return null;}};")
        context.evaluateScript(CashTreesWebCoordinator.bridgeInjectionScript(nfcStatus: "ok", embeddedVer: "0.53.76", pendingVer: ""))
        let offer: [String: Any] = [
            "type": "voice_call_offer_v1", "sig": "0x" + String(repeating: "a", count: 130),
            "cv": ["sid": String(repeating: "1", count: 32), "tempPgpArmor": "line one\nline two\n"],
            "cV": ["sid": String(repeating: "2", count: 32)]
        ]
        let json = try #require(String(data: JSONSerialization.data(withJSONObject: offer), encoding: .utf8))
        context.evaluateScript("var offer=\(json); window.CashTreesIOS.startSystemCall({prepareId:'prepare',dialId:'dial',callId:'call',sessionId:'session',dialerProto:4,offer:offer}); window.CashTreesIOS.reportIncomingSystemCall({callId:'call',sessionId:'session',proto:4,offer:offer});")
        let messages = try #require(context.objectForKeyedSubscript("posted")?.toArray() as? [[String: Any]])
        #expect(messages.count == 2)
        #expect(messages[0]["dialId"] as? String == "dial")
        for message in messages {
            let bridged = try #require(message["offer"] as? [String: Any])
            #expect((bridged["cv"] as? [String: Any])?["tempPgpArmor"] as? String == "line one\nline two\n")
            #expect(bridged["sig"] as? String == offer["sig"] as? String)
        }
        context.evaluateScript("window.CashTreesIOS.startSystemCall({callId:'old',dialerProto:3}); window.CashTreesIOS.reportIncomingSystemCall({callId:'old',proto:3});")
        let legacy = try #require(context.objectForKeyedSubscript("posted")?.toArray() as? [[String: Any]])
        #expect(legacy.count == 4)
        #expect(legacy[2]["offer"] == nil)
        #expect(legacy[3]["offer"] == nil)
        let generation = String(repeating: "d", count: 32)
        context.evaluateScript("window.CashTreesIOS.voiceV4AcceptReceived({reqId:22,generation:'\(generation)',offer:offer,accept:{sig:'signed'}}); window.CashTreesIOS.voiceV4ResumeAnswer({reqId:23,generation:'\(generation)'}); window.CashTreesIOS.voiceV4Hangup({reqId:24,generation:'\(generation)'});")
        let commands = try #require(context.objectForKeyedSubscript("posted")?.toArray() as? [[String: Any]])
        #expect(commands.count == 7)
        #expect(commands[4]["action"] as? String == "voiceV4AcceptReceived")
        #expect((commands[4]["offer"] as? [String: Any])?["sig"] as? String == offer["sig"] as? String)
        #expect(commands[4]["generation"] as? String == generation)
        #expect(commands[5]["action"] as? String == "voiceV4ResumeAnswer")
        #expect(commands[6]["action"] as? String == "voiceV4Hangup")
        context.evaluateScript("window.CashTreesIOS.voiceEphemeralPrepare({reqId:25,role:'caller',sid:'11111111111111111111111111111111',needPgp:true}); window.CashTreesIOS.voiceEphemeralForget({reqId:26,sid:'11111111111111111111111111111111'}); window.CashTreesIOS.voiceV4CreateOffer({reqId:27,eoa:'caller',to:'callee'}); window.CashTreesIOS.voiceV4DecryptInner({reqId:28,generation:'\(generation)',armor:'opaque'});")
        let r6 = try #require(context.objectForKeyedSubscript("posted")?.toArray() as? [[String: Any]])
        #expect(r6.count == 11)
        #expect(r6.suffix(4).compactMap { $0["action"] as? String } == [
            "voiceEphemeralPrepare", "voiceEphemeralForget", "voiceV4CreateOffer", "voiceV4DecryptInner"])
        #expect(r6[7]["needPgp"] as? Bool == true)
        #expect(r6[10]["generation"] as? String == generation)
    }

    @Test func r4UnlockAckRequiresCurrentGenerationEvenWhenReqIdRepeats() {
        let generated = VoiceV4UnlockWaits.freshGeneration()
        #expect(generated?.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil)
        #expect(VoiceV4UnlockWaits.freshGeneration() != generated)
        let waits = VoiceV4UnlockWaits()
        let callId = String(repeating: "a", count: 32)
        let sessionId = String(repeating: "b", count: 32)
        let eoa = "0x" + String(repeating: "1", count: 40)
        let oldGeneration = String(repeating: "c", count: 32)
        let newGeneration = String(repeating: "d", count: 32)
        let first = waits.beginAnswer(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: oldGeneration, reqId: 7, nowMs: 1_000, deadlineMs: 11_000) { true }
        #expect(first?["generation"] as? String == oldGeneration)
        #expect(first?["sessionId"] as? String == sessionId)
        waits.end(callId: callId)
        let second = waits.beginAnswer(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: newGeneration, reqId: 7, nowMs: 1_000, deadlineMs: 11_000) { true }
        #expect(second?["generation"] as? String == newGeneration)
        let result: [String: Any] = ["unlocked": true, "eoa": eoa]
        let oldAck: [String: Any] = ["type": "ack", "reqId": 7, "generation": oldGeneration,
            "ok": true, "result": result]
        #expect(!waits.acceptUnlockAck(oldAck, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: newGeneration, nowMs: 1_001))
        var missing = oldAck; missing["generation"] = nil
        #expect(!waits.acceptUnlockAck(missing, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: newGeneration, nowMs: 1_001))
        var current = oldAck; current["generation"] = newGeneration
        #expect(waits.acceptUnlockAck(current, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: newGeneration, nowMs: 1_001))
        #expect(waits.takeRestoredIntent(callId: callId, sessionId: sessionId,
            eoa: eoa, generation: newGeneration, nowMs: 1_002))
    }

    @Test func r7InjectedBridgePreservesUnlockTupleOnBothPaths() throws {
        let context = try #require(JSContext())
        context.evaluateScript("var posted=[]; var window={webkit:{messageHandlers:{CashTreesIOS:{postMessage:function(v){posted.push(v);}}}}}; var sessionStorage={getItem:function(){return null;}};")
        context.evaluateScript(CashTreesWebCoordinator.bridgeInjectionScript(nfcStatus: "ok", embeddedVer: "0.53.76", pendingVer: ""))
        context.evaluateScript("""
        const id={callId:'call',sessionId:'session',eoa:'eoa',generation:'generation',reqId:21};
        window.CashTreesIOS.chatModuleCommand(Object.assign({type:'nativeIdentityCheck'},id));
        window.CashTreesIOS.nativeIdentityCheck(id);
        window.CashTreesIOS.incomingCallUnlockShown(id);
        var retired=['passcodeProvision','passcodeUnlock','passcodeChange','passcodeDisable','nativeRepairProvide','passcodeStatus'].filter(function(n){return typeof window.CashTreesIOS[n]!=='undefined';});
        """)
        let posted = try #require(context.objectForKeyedSubscript("posted")?.toArray() as? [[String: Any]])
        try #require(posted.count == 3)
        for message in posted {
            let body = message["command"] as? [String: Any] ?? message
            #expect(body["callId"] as? String == "call")
            #expect(body["sessionId"] as? String == "session")
            #expect(body["generation"] as? String == "generation")
            #expect(body["reqId"] as? Int == 21)
            #expect(body["eoa"] as? String == "eoa")
        }
        #expect((posted.last?["action"] as? String) == "incomingCallUnlockShown")
        let identityCommands = posted.prefix(2).compactMap { $0["command"] as? [String: Any] }
        #expect(identityCommands.count == 2)
        for command in identityCommands {
            #expect(command["passcode"] == nil)
        }
        let retired = try #require(context.objectForKeyedSubscript("retired")?.toArray() as? [String])
        #expect(retired.isEmpty)
        #expect(context.exception == nil)
    }

    @Test func voiceReplyStaysWithItsDocumentWhenTheRequestIdRepeats() throws {
        let context = try #require(JSContext())
        context.evaluateScript("""
        var posted=[], delivered=[], documentByte=17;
        var sessionStorage={getItem:function(){return null;}};
        function CustomEvent(type,options){this.detail=options.detail;}
        function newDocument(){
          window={
            document:{},
            crypto:{getRandomValues:function(bytes){return bytes.fill(documentByte++);}},
            dispatchEvent:function(event){delivered.push(event.detail);},
            webkit:{messageHandlers:{CashTreesIOS:{postMessage:function(message){posted.push(message);}}}}
          };
        }
        """)
        let injection = CashTreesWebCoordinator.bridgeInjectionScript(nfcStatus: "ok", embeddedVer: "0.53.75", pendingVer: "")
        context.evaluateScript("newDocument();")
        context.evaluateScript(injection)
        context.evaluateScript("window.CashTreesIOS.voiceEphemeralPrepare({reqId:7});")
        context.evaluateScript("newDocument();")
        context.evaluateScript(injection)
        context.evaluateScript("window.CashTreesIOS.voiceV4DecryptInner({reqId:7});")
        let posted = try #require(context.objectForKeyedSubscript("posted")?.toArray() as? [[String: Any]])
        let oldDocument = try #require(posted.first?["voiceV4DocumentId"] as? String)
        let newDocument = try #require(posted.last?["voiceV4DocumentId"] as? String)
        #expect(oldDocument != newDocument)
        for payload in [#"{"type":"ack","reqId":7,"ok":true,"result":{"plaintext":"old"}}"#,
                        #"{"type":"ack","reqId":7,"ok":false,"error":"not_ready"}"#] {
            #expect(context.evaluateScript(CashTreesWebCoordinator.bridgeReplyScript(payload,
                voiceDocumentId: oldDocument))?.toBool() == false)
        }
        #expect(context.evaluateScript(CashTreesWebCoordinator.bridgeReplyScript(
            #"{"type":"ack","reqId":7,"ok":true,"result":{"plaintext":"current"}}"#,
            voiceDocumentId: newDocument))?.toBool() == true)
        let delivered = try #require(context.objectForKeyedSubscript("delivered")?.toArray() as? [[String: Any]])
        #expect(delivered.count == 1)
        #expect((delivered.first?["result"] as? [String: Any])?["plaintext"] as? String == "current")
    }

    @Test func r4SystemCallBridgeRequiresOriginalVerifiedOfferAndBoundHints() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            // Bridge envelope (prepareId / dialId / peer hints) comes from native-bridge-r4;
            // B6 offer bodies must come from offer-accept (relayArmor on every channel).
            let bridge = try vector("native-bridge-r4")
            let wire = try vector("offer-accept")
            let offer = try #require(wire["offer"] as? [String: Any])
            var outbound = try #require((bridge["outgoing"] as? [String: Any])?["payload"] as? [String: Any])
            var inbound = try #require((bridge["incoming"] as? [String: Any])?["payload"] as? [String: Any])
            outbound["offer"] = offer
            outbound["callId"] = offer["callId"]
            outbound["sessionId"] = offer["sessionId"]
            outbound["peerAddress"] = offer["to"]
            outbound["offerCreatedAt"] = offer["createdAt"]
            inbound["offer"] = offer
            inbound["callId"] = offer["callId"]
            inbound["sessionId"] = offer["sessionId"]
            inbound["peerAddress"] = offer["from"]
            inbound["to"] = offer["to"]
            let localCaller = try #require(offer["from"] as? String)
            let localCallee = try #require(offer["to"] as? String)
            let offerSig = try #require(BeamioVoiceV4.offerSignatureSHA256(offer))
            #expect(offerSig.count == 64)
            #expect(VoiceV4SystemCallOffer.verifyOutbound(outbound, localEoa: localCaller, nowMs: 1796256000000, verification: VoiceV4FixtureGuardian.verification) != nil)
            #expect(VoiceV4SystemCallOffer.verifyInbound(inbound, localEoa: localCallee, nowMs: 1796256000000, verification: VoiceV4FixtureGuardian.verification) != nil)
            var missing = outbound; missing["offer"] = nil
            #expect(VoiceV4SystemCallOffer.verifyOutbound(missing, localEoa: localCaller, nowMs: 1796256000000, verification: VoiceV4FixtureGuardian.verification) == nil)
            var changedPeer = outbound; changedPeer["peerAddress"] = localCaller
            #expect(VoiceV4SystemCallOffer.verifyOutbound(changedPeer, localEoa: localCaller, nowMs: 1796256000000, verification: VoiceV4FixtureGuardian.verification) == nil)
            var changedOffer = inbound
            var mutatedOffer = try #require(changedOffer["offer"] as? [String: Any])
            mutatedOffer["sessionId"] = String(repeating: "f", count: 32)
            changedOffer["offer"] = mutatedOffer
            #expect(VoiceV4SystemCallOffer.verifyInbound(changedOffer, localEoa: localCallee, nowMs: 1796256000000, verification: VoiceV4FixtureGuardian.verification) == nil)
            var oldProto = inbound; oldProto["proto"] = 3
            #expect(VoiceV4SystemCallOffer.verifyInbound(oldProto, localEoa: localCallee, nowMs: 1796256000000, verification: VoiceV4FixtureGuardian.verification) == nil)
        }
    }

    @Test func r4CallerRechecksTheOriginalOfferAndSignedAccept() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let bridge = try vector("native-bridge-r4")
            let wire = try vector("offer-accept")
            let offer = try #require(wire["offer"] as? [String: Any])
            let accept = try #require(wire["accept"] as? [String: Any])
            var outbound = try #require((bridge["outgoing"] as? [String: Any])?["payload"] as? [String: Any])
            var received = try #require((bridge["acceptReceived"] as? [String: Any])?["payload"] as? [String: Any])
            outbound["offer"] = offer
            outbound["callId"] = offer["callId"]
            outbound["sessionId"] = offer["sessionId"]
            outbound["peerAddress"] = offer["to"]
            outbound["offerCreatedAt"] = offer["createdAt"]
            received["offer"] = offer
            received["accept"] = accept
            received["callId"] = offer["callId"]
            received["sessionId"] = offer["sessionId"]
            received["eoa"] = offer["from"]
            let caller = try #require(received["eoa"] as? String)
            let generation = try #require(received["generation"] as? String)
            let ledger = VoiceV4OfferLedger(verification: VoiceV4FixtureGuardian.verification)
            #expect(ledger.beginOutbound(outbound, localEoa: caller, generation: generation, nowMs: 1796256000000))
            let retained = ledger.ownSids(for: received, currentEoa: caller)
            #expect(retained == [
                (offer["cv"] as? [String: Any])?["sid"] as? String,
                (offer["cV"] as? [String: Any])?["sid"] as? String
            ].compactMap { $0 })
            #expect(ledger.ownSids(for: received, currentEoa: "0x" + String(repeating: "f", count: 40)) == nil)
            var staleDecrypt = received; staleDecrypt["generation"] = String(repeating: "f", count: 32)
            #expect(ledger.ownSids(for: staleDecrypt, currentEoa: caller) == nil)
            #expect(ledger.verifyReceivedAccept(received, nowMs: 1796256001000))
            var command = received; command["reqId"] = 22
            let verifiedAck = ledger.acceptReceivedAck(command, nowMs: 1796256001000)
            #expect(verifiedAck?["generation"] as? String == generation)
            #expect((verifiedAck?["result"] as? [String: Any])?["phase"] as? String == "verified_accept")
            var changed = received
            var mutatedOffer = try #require(changed["offer"] as? [String: Any])
            mutatedOffer["sig"] = "0x" + String(repeating: "0", count: 130)
            changed["offer"] = mutatedOffer
            #expect(!ledger.verifyReceivedAccept(changed, nowMs: 1796256001000))
            changed = received; changed["generation"] = String(repeating: "f", count: 32)
            #expect(!ledger.verifyReceivedAccept(changed, nowMs: 1796256001000))
            changed = received
            var mutatedAccept = try #require(changed["accept"] as? [String: Any])
            // Closed set has no pay keys: any `*_pay` on the accept must make verification refuse.
            mutatedAccept["eV_pay"] = [
                "role": "eV", "temp": "0xdb2430b4e9ac14be6554d3942822be74811a1af9",
                "notAfter": 1796256900, "maxBytes": 0, "maxSeconds": 0,
                "sig": "0x0e499b5763db617a114988093159e22e398748319dea35fd9168b8cc3cb209fb0083fd3fbaaa55832672b8e0f2f0012d2ca8b0186e9c43d9848ad64d3c0a15821c",
                "payer": "0x1563915e194d8cfba1943570603f7606a3115508",
            ]
            changed["accept"] = mutatedAccept
            #expect(!ledger.verifyReceivedAccept(changed, nowMs: 1796256001000))
            changed["reqId"] = 23
            let refused = ledger.acceptReceivedAck(changed, nowMs: 1796256001000)
            #expect(refused?["ok"] as? Bool == false)
            #expect(refused?["error"] as? String == "invalid_accept")
            ledger.end()
            #expect(ledger.ownSids(for: received, currentEoa: caller) == nil)
            #expect(!ledger.verifyReceivedAccept(received, nowMs: 1796256001000))
        }
    }

    @Test @MainActor func injectedVerifierRejectsWellFormedBadSignaturesAtEveryEntry() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let wire = try vector("offer-accept")
            let offer = try #require(wire["offer"] as? [String: Any])
            let accept = try #require(wire["accept"] as? [String: Any])
            let caller = try #require(offer["from"] as? String)
            let callee = try #require(offer["to"] as? String)
            let createdAt = try #require((offer["createdAt"] as? NSNumber)?.int64Value)
            let nowMs = createdAt + 1_000
            let generation = String(repeating: "a", count: 32)

            let failureVector = try vector("offer-admission-shared")
            let failureCases = try #require(failureVector["cases"] as? [[String: Any]])
            let signatureCase = try #require(failureCases.first { ($0["id"] as? String) == "reject_sig_not_from" })
            let expectedFailureCode = try #require(signatureCase["failureCode"] as? String)

            var badOffer = offer
            badOffer["sig"] = "0x" + String(repeating: "0", count: 130)
            #expect(BeamioVoiceV4.validChatShape(badOffer))
            #expect(!VoiceV4FixtureGuardian.verification.verifyOffer(badOffer, callee, nowMs))
            #expect(VoiceV4FixtureGuardian.verification.verifyOfferFailureCode(badOffer, callee, nowMs) == expectedFailureCode)

            var badAccept = accept
            badAccept["sig"] = "0x" + String(repeating: "0", count: 130)
            #expect(BeamioVoiceV4.validChatShape(badAccept))
            #expect(!VoiceV4FixtureGuardian.verification.verifyAccept(badAccept, offer, caller, nowMs))
            #expect(!VoiceV4FixtureGuardian.verification.verifyReceivedAccept(
                offer, offer, badAccept, caller, generation, { generation }, nowMs))

            let callId = try #require(offer["callId"] as? String)
            let sessionId = try #require(offer["sessionId"] as? String)
            let (chainArmor, chainSubkeyFp) = try VoiceV4RelayAnnounceTests.syntheticCallerKey()
            let savedTransport = AddressPGPChain.transport
            AddressPGPChain.transport = VoiceV4RelayAnnounceTests.mockChainTransport(
                keyID: String(chainSubkeyFp.suffix(16)).uppercased(),
                armor: chainArmor,
                routeArmor: (offer["cv"] as? [String: Any])?["relayArmor"] as? String ?? ""
            )
            BeamioCallerKeyJudge.forgetVerdicts()
            defer {
                AddressPGPChain.transport = savedTransport
                BeamioCallerKeyJudge.forgetVerdicts()
            }
            var verdict: BeamioCallerKeyJudge.Verdict = .unconfirmed
            verdict = BeamioCallerKeyJudge.judge(callerEoa: caller, localEoa: callee, callId: callId, sessionId: sessionId, now: Date())
            #expect(verdict.passes)
            #expect(BeamioCallerKeyJudge.admitsAccept(localEoa: callee, offer: offer))

            let ev = try #require(accept["ev"] as? [String: Any])
            let eV = try #require(accept["eV"] as? [String: Any])
            var unsignedEv = ev
            var unsignedEV = eV
            unsignedEv.removeValue(forKey: "auth")
            unsignedEV.removeValue(forKey: "auth")

            let positive = VoiceV4FixtureGuardian.verification.buildVerifiedAccept(
                offer, unsignedEv, unsignedEV, callee, generation, { generation }, nowMs, nowMs)
            print("valid-offer builder result: \(String(describing: positive))")
            switch positive {
            case .success:
                break
            case .failure(.signingFailed):
                break
            default:
                Issue.record("unexpected valid-offer result: \(String(describing: positive))")
                return
            }

            let build = VoiceV4FixtureGuardian.verification.buildVerifiedAccept(
                badOffer, unsignedEv, unsignedEV, callee, generation, { generation }, nowMs, nowMs)
            guard case .failure(.invalidOffer) = build else {
                Issue.record("buildVerifiedAccept accepted an offer with an invalid signature: \(String(describing: build))")
                return
            }
        }
    }

    private func bytes(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    private func vector(_ name: String) throws -> [String: Any] {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: name, withExtension: "json"))
        return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func offerAndAcceptWireVectorsAreStrict() throws {
        let fixture = try vector("offer-accept")
        let offer = try #require(fixture["offer"] as? [String: Any])
        let accept = try #require(fixture["accept"] as? [String: Any])
        #expect(OfferV4Verifier.parseOffer(offer, localEoa: offer["to"] as! String, nowMs: 1796256000000) != nil)
        #expect(OfferV4Verifier.parseAccept(accept, offer: offer, localEoa: accept["to"] as! String, nowMs: 1796256001000) != nil)
        var bad = offer; bad["callerPgp"] = "old-key"
        #expect(OfferV4Verifier.parseOffer(bad, localEoa: offer["to"] as! String, nowMs: 1796256000000) == nil)
        bad = offer; bad["createdAt"] = "1796256000000"
        #expect(OfferV4Verifier.parseOffer(bad, localEoa: offer["to"] as! String, nowMs: 1796256000000) == nil)
        bad = accept
        bad["cv_pay"] = [
            "role": "cv", "temp": "0x5cbdd86a2fa8dc4bddd8a8f69dba48572eec07fb",
            "notAfter": 1796256900, "maxBytes": 0, "maxSeconds": 0,
            "sig": "0x0ee4b91cde5a3d6c7b572ddeeca738ef31da88e72b4d11bf9a691fbba70f9ec7292f98a53469f6985bc4e078c6dfb2401d237ce89da2c6a9509a12913973e00d1b",
            "payer": "0x19e7e376e7c213b7e7e7e46cc70a5dd086daff2a",
        ]
        #expect(OfferV4Verifier.parseAccept(bad, offer: offer, localEoa: accept["to"] as! String, nowMs: 1796256001000) == nil)
        bad = accept; bad["tk"] = "secret"
        #expect(OfferV4Verifier.parseAccept(bad, offer: offer, localEoa: accept["to"] as! String, nowMs: 1796256001000) == nil)
    }

    @Test func frozenWireMutationsRejectAtShapeBoundary() throws {
        let fixture = try vector("offer-accept")
        let offer = try #require(fixture["offer"] as? [String: Any])
        let accept = try #require(fixture["accept"] as? [String: Any])
        let negatives = try #require(fixture["negative"] as? [[String: Any]])
        let ids = Set(negatives.compactMap { $0["id"] as? String })
        #expect(ids.contains("offer-missing-proto"))
        for id in ["offer-missing-proto", "offer-proto-3", "offer-old-caller-field", "offer-tk",
                   "offer-wrong-type", "offer-bad-key-encoding", "offer-bad-key-type", "offer-bad-fpr",
                   "offer-auth-extra", "offer-stale", "offer-future", "oversize"] {
            var candidate = offer
            var now: Int64 = 1796256000000
            switch id {
            case "offer-missing-proto": candidate["proto"] = nil
            case "offer-proto-3": candidate["proto"] = 3
            case "offer-old-caller-field": candidate["callerPgp"] = "legacy"
            case "offer-tk": var cv = candidate["cv"] as! [String: Any]; cv["tk"] = "legacy"; candidate["cv"] = cv
            case "offer-wrong-type": candidate["type"] = "voice_call_offer_v4"
            case "offer-bad-key-encoding": var cv = candidate["cv"] as! [String: Any]; cv["key"] = String(repeating: "ab", count: 32); candidate["cv"] = cv
            case "offer-bad-key-type": var cv = candidate["cv"] as! [String: Any]; cv["key"] = 42; candidate["cv"] = cv
            case "offer-bad-fpr": var cv = candidate["cv"] as! [String: Any]; cv["tempPgpFpr"] = String(repeating: "0", count: 40); candidate["cv"] = cv
            case "offer-auth-extra": var cv = candidate["cv"] as! [String: Any]; var auth = cv["auth"] as! [String: Any]; auth["tempPgpFpr"] = cv["tempPgpFpr"]; cv["auth"] = auth; candidate["cv"] = cv
            case "offer-stale": now = 1796256900001
            case "offer-future": now = 1796255699999
            case "oversize": candidate["codec"] = String(repeating: "x", count: 16_385)
            default: break
            }
            #expect(OfferV4Verifier.parseOffer(candidate, localEoa: offer["to"] as! String, nowMs: now) == nil, "\(id)")
        }
        for id in ["accept-has-cv-pay", "accept-has-cV-pay", "accept-has-ev-pay", "accept-has-eV-pay"] {
            #expect(ids.contains(id), "\(id)")
            let entry = try #require(negatives.first { ($0["id"] as? String) == id })
            let pay = try #require(entry["pay"] as? [String: Any])
            let payKey = id.replacingOccurrences(of: "accept-has-", with: "").replacingOccurrences(of: "-", with: "_")
            var candidate = accept
            candidate[payKey] = pay
            #expect(OfferV4Verifier.parseAccept(candidate, offer: offer, localEoa: accept["to"] as! String, nowMs: 1796256001000) == nil, "\(id)")
        }
    }

    @Test func canonicalBytesMatchFrozenVectors() throws {
        let fixture = try vector("canonical")
        let wire = try vector("offer-accept")
        let offer = try #require(wire["offer"] as? [String: Any])
        let parsed = try #require(OfferV4Verifier.parseOffer(offer, localEoa: offer["to"] as! String, nowMs: 1796256000000))
        let expectedOffer = try #require((fixture["offer"] as? [String: Any])?["canonical"] as? String)
        #expect(parsed.canonical == expectedOffer)
        #expect(OfferV4Verifier.sha256Hex(parsed.canonical) == (fixture["offer"] as? [String: Any])?["canonicalSha256"] as? String)
    }

    @Test func cvc2HasEncryptedBigEndianSequenceAndAuthenticatesTampering() throws {
        let locator = Data(repeating: 1, count: 16)
        let key = Data(repeating: 2, count: 32)
        let wk = Data(repeating: 3, count: 32)
        let frame = BeamioVoiceV4Chunk.Opened(kind: 2, role: 1, flags: 0,
            seq: 0x01020304, captureMs: 1796256000000, frameId: 8,
            fragIdx: 0, fragCnt: 1, data: Data("voice_end_v1".utf8))
        let chunk = try BeamioVoiceV4Chunk.seal(locator: locator, key: key, wk: wk, frame: frame)
        #expect(chunk.prefix(4) == Data("CVC2".utf8))
        #expect(chunk.subdata(in: 4..<20) == locator)
        #expect(try BeamioVoiceV4Chunk.open(chunk, locator: locator, key: key, wk: wk).seq == 0x01020304)
        var altered = chunk
        altered[altered.count - 1] ^= 1
        #expect(throws: Error.self) { try BeamioVoiceV4Chunk.open(altered, locator: locator, key: key, wk: wk) }
    }

    @Test func cvc2FrozenHeaderCasesAreByteExact() throws {
        let fixture = try vector("cvc2-header")
        let cases = try #require(fixture["cases"] as? [[String: Any]])
        #expect(cases.count == 5)
        for item in cases {
            let seq = try #require((item["seq"] as? NSNumber)?.uint32Value)
            let expected = try #require(item["headerHex"] as? String)
            let frame = BeamioVoiceV4Chunk.Opened(kind: 0, role: 0, flags: 0, seq: seq,
                captureMs: 1796256000000, frameId: 7, fragIdx: 0, fragCnt: 1, data: Data())
            let actual = BeamioVoiceV4Chunk.header(frame).map { String(format: "%02x", $0) }.joined()
            #expect(actual == expected)
        }
        let window = VoiceV4Sequence()
        #expect(window.acceptReceived(0))
        #expect(window.acceptReceived(2))
        #expect(!window.acceptReceived(2))
        #expect(window.acceptReceived(1))
        #expect(window.takeSend() == 0)
        #expect(window.takeSend() == 1)
    }

    @Test func r2Cvc2OpensCompleteBytesAndRejectsMalformedMutations() throws {
        let wire = try vector("offer-accept")
        let fixture = try vector("cvc2-bytes")
        let offer = try #require(wire["offer"] as? [String: Any])
        let accept = try #require(wire["accept"] as? [String: Any])
        let cases = try #require(fixture["cases"] as? [[String: Any]])
        for item in cases {
            let name = try #require(item["channel"] as? String)
            let channel = try #require((name.hasPrefix("c") ? offer : accept)[name] as? [String: Any])
            let locator = bytes(try #require(item["locatorHex"] as? String))
            let keyText = try #require(channel["key"] as? String)
            let wkText = try #require(channel["wk"] as? String)
            let key = try #require(Data(base64Encoded: keyText))
            let wk = try #require(Data(base64Encoded: wkText))
            let literal = bytes(try #require(item["literalHex"] as? String))
            let opened = try BeamioVoiceV4Chunk.open(literal, locator: locator, key: key, wk: wk)
            #expect(opened.data == bytes(try #require(item["payloadHex"] as? String)), "\(item["id"] ?? "?")")
            #expect(opened.seq == (item["seq"] as? NSNumber)?.uint32Value)
            #expect(literal.count == (item["literalBytes"] as? NSNumber)?.intValue)
        }
        let ev = try #require(accept["ev"] as? [String: Any])
        let keyText = try #require(ev["key"] as? String)
        let wkText = try #require(ev["wk"] as? String)
        let key = try #require(Data(base64Encoded: keyText))
        let wk = try #require(Data(base64Encoded: wkText))
        let sid = try #require(ev["sid"] as? String)
        let locator = bytes(sid)
        for item in try #require(fixture["malformed"] as? [[String: Any]]) {
            let literal = bytes(try #require(item["literalHex"] as? String))
            #expect(throws: Error.self) { try BeamioVoiceV4Chunk.open(literal, locator: locator, key: key, wk: wk) }
        }
    }

    @Test func r5SseBlobIsBoundToFourVerifiedReceiveChannels() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let wire = try vector("offer-accept")
            let fixture = try vector("cvc2-bytes")
            let offer = try #require(wire["offer"] as? [String: Any])
            let accept = try #require(wire["accept"] as? [String: Any])
            let cases = try #require(fixture["cases"] as? [[String: Any]])
            for name in ["cv", "cV", "ev", "eV"] {
                let owner = name.hasPrefix("c") ? offer : accept
                let channel = try #require(owner[name] as? [String: Any])
                let localEoa = try #require((name.hasPrefix("c") ? offer : accept)["from"] as? String)
                let item = try #require(cases.first { $0["channel"] as? String == name })
                let literal = bytes(try #require(item["literalHex"] as? String))
                let blob = literal.subdata(in: 36..<literal.count)
                let receiver = try #require(VoiceV4RelayReceive(channel: name,
                    offer: offer, accept: accept, localEoa: localEoa, nowMs: 1_796_256_002_000,
                    verification: VoiceV4FixtureGuardian.verification))
                let event: [String: Any] = ["t": "c", "d": blob.base64EncodedString()]
                guard case .media(let kind, let sequence, _, let payload)? = receiver.receiveSSE(event, nowMs: 1_796_256_002_000) else {
                    Issue.record("valid relay frame rejected: \(name)"); continue
                }
                #expect(kind == (name.hasSuffix("V") ? 1 : 0), "\(name)")
                #expect(sequence == UInt32(try #require(item["seq"] as? Int)))
                #expect(payload == bytes(try #require(item["payloadHex"] as? String)), "\(name)")
                #expect(receiver.receiveSSE(event, nowMs: 1_796_256_002_000) == nil, "replay \(name)")
                var bad = blob
                bad[bad.count - 1] ^= 1
                #expect(receiver.receiveSSE(["t": "c", "d": bad.base64EncodedString()], nowMs: 1_796_256_002_000) == nil, "tag \(name)")
                var wrong = channel
                wrong["sid"] = String(repeating: "f", count: 32)
                var alteredOwner = owner
                alteredOwner[name] = wrong
                let wrongReceiver = VoiceV4RelayReceive(channel: name,
                    offer: name.hasPrefix("c") ? alteredOwner : offer,
                    accept: name.hasPrefix("c") ? accept : alteredOwner,
                    localEoa: localEoa, nowMs: 1_796_256_002_000,
                    verification: VoiceV4FixtureGuardian.verification)
                #expect(wrongReceiver == nil, "signed sid mutation \(name)")
                #expect(VoiceV4RelayReceive(channel: name, offer: offer, accept: accept,
                    localEoa: (name.hasPrefix("c") ? accept : offer)["from"] as! String,
                    nowMs: 1_796_256_002_000, verification: VoiceV4FixtureGuardian.verification) == nil, "wrong local account \(name)")
            }
        }
    }

    @Test func r5FourChannelReadyMediaAuthenticatedEndAndDualLoss() throws {
        try VoiceV4FixtureGuardian.withInstalled {
        let wire = try vector("offer-accept")
        let offer = try #require(wire["offer"] as? [String: Any])
        let accept = try #require(wire["accept"] as? [String: Any])
        let callerEoa = try #require(offer["from"] as? String)
        let calleeEoa = try #require(accept["from"] as? String)
        let generation = String(repeating: "a", count: 32)
        let now: Int64 = 1_796_256_002_000
        func session(_ role: VoiceV4RuntimeSession.Role) throws -> VoiceV4RuntimeSession {
            try #require(VoiceV4RuntimeSession(role: role, offer: offer, accept: accept,
                eoa: role == .caller ? callerEoa : calleeEoa,
                generation: generation, nowMs: now, verification: VoiceV4FixtureGuardian.verification))
        }
        func event(_ channel: String, kind: UInt8, headerSeq: UInt32,
                   controlSeq: Int64 = 0, type: String = "voice_channel_ready_v3",
                   payload: Data = Data()) throws -> [String: Any] {
            let receiver = channel.hasPrefix("c") ? offer : accept
            let material = try #require(receiver[channel] as? [String: Any])
            let sid = try #require(material["sid"] as? String)
            let keyText = try #require(material["key"] as? String)
            let wkText = try #require(material["wk"] as? String)
            let key = try #require(Data(base64Encoded: keyText))
            let wk = try #require(Data(base64Encoded: wkText))
            let body: Data
            if kind == 2 {
                let sender = channel.hasPrefix("c") ? calleeEoa : callerEoa
                var frame: [String: Any] = ["type": type, "callId": offer["callId"]!,
                    "sessionId": offer["sessionId"]!, "from": sender,
                    "at": now, "seq": controlSeq]
                // Per the B6 relay notice (Beamio Chat Voice V4 B6 中继告知) lines 20, 29 and 30: the ready frame carries the accept's ev/eV relays, and its signature covers them.
                if type == "voice_channel_ready_v3" {
                    let keys = try acceptRelayKeyIDs(accept)
                    frame["voiceRelay"] = keys.ev
                    frame["videoRelay"] = keys.eV
                }
                let canonical = try #require(BeamioVoiceV4.frameCanonical(frame))
                let secret = String(repeating: channel.hasPrefix("c") ? "22" : "11", count: 32)
                frame["sig"] = try #require(BeamioNativeEthSigner.signEip191(
                    privateKeyHex: secret, message: canonical))
                body = try JSONSerialization.data(withJSONObject: frame)
            } else { body = payload }
            let opened = BeamioVoiceV4Chunk.Opened(kind: kind,
                role: channel.hasPrefix("c") ? 1 : 0, flags: 0,
                seq: headerSeq, captureMs: UInt64(now), frameId: headerSeq,
                fragIdx: 0, fragCnt: 1, data: body)
            let literal = try BeamioVoiceV4Chunk.seal(locator: bytes(sid), key: key, wk: wk, frame: opened)
            return ["t": "c", "d": literal.dropFirst(36).base64EncodedString()]
        }
        func listen(_ session: VoiceV4RuntimeSession, _ channels: [String]) throws {
            for name in channels {
                let source = name.hasPrefix("c") ? offer : accept
                let sid = try #require((source[name] as? [String: Any])?["sid"] as? String)
                #expect(session.noteListen(["ok": true, "type": "voice_ready", "listen": 3,
                    "v": 2, "sessionId": sid], channel: name, nowMs: now))
            }
        }
        let caller = try session(.caller), callee = try session(.callee)
        try listen(caller, ["cv", "cV"])
        try listen(callee, ["ev", "eV"])
        #expect(!caller.active && !callee.active)
        // The admitted ready carries the frame's voiceRelay/videoRelay, which this helper sets to the accept's ev/eV relays.
        func readyValues(_ input: VoiceV4RuntimeSession.Input?) -> (String, String, String)? {
            guard case .ready(let channel, let relays, _)? = input else { return nil }
            return (channel, relays.voiceRelay, relays.videoRelay)
        }
        let keys = try acceptRelayKeyIDs(accept)
        for name in ["ev", "eV"] {
            let values = readyValues(callee.receiveSSE(try event(name, kind: 2, headerSeq: 0, controlSeq: 1),
                channel: name, nowMs: now))
            #expect(values?.0 == name)
            #expect(values?.1 == keys.ev && values?.2 == keys.eV)
        }
        for name in ["cv", "cV"] {
            let values = readyValues(caller.receiveSSE(try event(name, kind: 2, headerSeq: 0, controlSeq: 1),
                channel: name, nowMs: now))
            #expect(values?.0 == name)
            #expect(values?.1 == keys.ev && values?.2 == keys.eV)
        }
        #expect(caller.active && callee.active)
        let media = try event("ev", kind: 0, headerSeq: 1, payload: Data([0, 1, 0]))
        #expect(callee.receiveSSE(media, channel: "ev", nowMs: now + 1) ==
                .media(channel: "ev", kind: 0, sequence: 1, captureMs: UInt64(now), payload: Data([0, 1, 0])))
        #expect(callee.receiveSSE(media, channel: "ev", nowMs: now + 1) == nil)
        let end = try event("ev", kind: 2, headerSeq: 2, controlSeq: 2, type: "voice_end_v1")
        #expect(callee.receiveSSE(end, channel: "ev", nowMs: now + 2) == .ended(channel: "ev", sequence: 2))
        #expect(callee.terminalCause == .authenticatedPeerEnd)
        #expect(callee.receiveSSE(end, channel: "ev", nowMs: now + 3) == nil)

        let loss = try session(.callee)
        try listen(loss, ["ev", "eV"])
        for name in ["ev", "eV"] {
            _ = loss.receiveSSE(try event(name, kind: 2, headerSeq: 0, controlSeq: 1),
                channel: name, nowMs: now)
        }
        #expect(loss.active)
        loss.noteAcceptedUplink(["ok": true], nowMs: now + 20_000)
        #expect(!loss.checkLoss(nowMs: now + 25_000))
        #expect(loss.checkLoss(nowMs: now + 45_000))
        #expect(loss.terminalCause == .connectionLost)
        #expect(!loss.localEnd())
        } // withInstalled
    }

    @Test func r5OriginalSiHttpSseFourChannelLoopback() async throws {
        guard ProcessInfo.processInfo.environment["V4_SI_LOOPBACK"] == "1" else { return }
        let wire = try vector("offer-accept")
        let fixture = try vector("cvc2-bytes")
        let offer = try #require(wire["offer"] as? [String: Any])
        let accept = try #require(wire["accept"] as? [String: Any])
        let cases = try #require(fixture["cases"] as? [[String: Any]])
        let callee = try #require(accept["from"] as? String)
        let caller = try #require(offer["from"] as? String)
        let url = try #require(URL(string: "http://127.0.0.1:18765/post"))
        func post(_ object: [String: Any]) async throws -> [String: Any] {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: object)
            let (data, response) = try await URLSession.shared.data(for: request)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let roles = [("cv", "33"), ("cV", "44"), ("ev", "55"), ("eV", "66")]
        var listening = [(URLSession, URLSessionDataTask)]()
        defer { for (session, task) in listening { task.cancel(); session.invalidateAndCancel() } }
        for (name, secretByte) in roles {
            let owner = name.hasPrefix("c") ? offer : accept
            let ch = try #require(owner[name] as? [String: Any])
            let sid = try #require(ch["sid"] as? String)
            let wk = try #require(ch["wk"] as? String)
            let temp = try #require(ch["temp"] as? String)
            let timestamp = Int64(Date().timeIntervalSince1970)
            let expires = timestamp + 600
            let payText = BeamioVoiceV3.payText(temp: temp, notAfter: expires)
            let paySig = try #require(BeamioNativeEthSigner.signEip191(
                privateKeyHex: String(repeating: "22", count: 32), message: payText))
            let listenText = BeamioVoiceV3.listenText(sid: sid, wk: wk,
                relayKeyId: "TEST", timestamp: timestamp)
            let tempSig = try #require(BeamioNativeEthSigner.signEip191(
                privateKeyHex: String(repeating: secretByte, count: 32), message: listenText))
            let command: [String: Any] = ["command": "voice_listen", "v": 3,
                "sessionId": sid, "wk": wk, "temp": temp, "timestamp": timestamp,
                "tempSig": tempSig, "pay": ["payer": callee,
                    "notAfter": expires, "maxBytes": 0, "maxSeconds": 0, "sig": paySig]]
            let sink = SiEventSink()
            let session = URLSession(configuration: .ephemeral, delegate: sink, delegateQueue: nil)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: command)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let task = session.dataTask(with: request)
            listening.append((session, task))
            task.resume()
            let handshake = try #require(sink.next())
            let localEoa = name.hasPrefix("c") ? caller : callee
            let receiver = try #require(VoiceV4RelayReceive(channel: name,
                offer: offer, accept: accept, localEoa: localEoa, nowMs: 1_796_256_002_000,
                verification: VoiceV4FixtureGuardian.verification))
            #expect(handshake["sessionId"] as? String == sid)
            #expect(handshake["ok"] as? Bool == true)
            #expect(handshake["listen"] as? Int == 3)
            #expect(handshake["v"] as? Int == 2)
            let item = try #require(cases.first { $0["channel"] as? String == name })
            let literal = bytes(try #require(item["literalHex"] as? String))
            var bad = literal
            bad[20] ^= 1
            #expect((try await post(["literal": bad.base64EncodedString()]))["error"] as? String == "voice_chunk_auth")
            #expect(sink.next(seconds: 0.1) == nil)
            #expect((try await post(["literal": literal.base64EncodedString()]))["ok"] as? Bool == true)
            let relayEvent = try #require(sink.next())
            guard case .media(_, _, _, let payload)? = receiver.receiveSSE(relayEvent, nowMs: 1_796_256_002_000) else {
                Issue.record("original SI SSE rejected by host: \(name)"); continue
            }
            #expect(payload == bytes(try #require(item["payloadHex"] as? String)))
            #expect(receiver.receiveSSE(relayEvent, nowMs: 1_796_256_002_000) == nil)
        }
        print("SI_LOOPBACK_PASSED four original SI listen/chunk paths")
    }

    @Test @MainActor func r5NativeRoutePgpHttpSseAgainstOriginalSI() async throws {
        guard ProcessInfo.processInfo.environment["V4_SI_WRAPPED_LOOPBACK"] == "1" else { return }
        try #require(ProcessInfo.processInfo.environment["BEAMIO_ISOLATED_V4_TEST"] == "1")
        let rejectedRemote = BeamioSiCipherPost.httpRequest(ip: "192.0.2.1", method: "GET",
            path: "/", body: nil, timeout: 1, stopAfterStatusLine: false)
        #expect(rejectedRemote.error == "invalid_origin")
        let fixture = try vector("test-only-pgp")
        let keys = try #require(fixture["keys"] as? [[String: Any]])
        let entry = BeamioChatPgpKeychain.SiNode(ip: "127.0.0.1", domain: "3EBC8623B5FF7BE7",
            armoredPublicKey: try #require(keys[0]["publicKey"] as? String))
        let relay = BeamioVoiceV3.Relay(domain: "FD752FA828ED48A3", ip: "127.0.0.2",
            armor: try #require(keys[1]["publicKey"] as? String))
        let io = VoiceV4RelayTransport.httpIO { ([relay], [entry]) }
        let wire = try vector("offer-accept")
        let vectors = try vector("cvc2-bytes")
        let offer = try #require(wire["offer"] as? [String: Any])
        let accept = try #require(wire["accept"] as? [String: Any])
        let cases = try #require(vectors["cases"] as? [[String: Any]])
        let caller = try #require(offer["from"] as? String)
        let callee = try #require(accept["from"] as? String)
        let ready = await TestSupportSdkState.requireVerificationHost()
        try #require(ready)
        for (channel, tempByte) in [("cv", "33"), ("cV", "44"), ("ev", "55"), ("eV", "66")] {
            let owner = channel.hasPrefix("c") ? offer : accept
            let material = try #require(owner[channel] as? [String: Any])
            let sid = try #require(material["sid"] as? String)
            let wk = try #require(material["wk"] as? String)
            let temp = try #require(material["temp"] as? String)
            let time = Int64(Date().timeIntervalSince1970)
            let listenText = BeamioVoiceV3.listenText(sid: sid, wk: wk, relayKeyId: relay.domain, timestamp: time)
            let payText = BeamioVoiceV3.payText(temp: temp, notAfter: time + 600)
            let tempSig = try #require(BeamioNativeEthSigner.signEip191(
                privateKeyHex: String(repeating: tempByte, count: 32), message: listenText))
            let paySig = try #require(BeamioNativeEthSigner.signEip191(
                privateKeyHex: String(repeating: "22", count: 32), message: payText))
            let command: [String: Any] = ["command": "voice_listen", "v": 3, "sessionId": sid,
                "wk": wk, "temp": temp, "timestamp": time, "tempSig": tempSig,
                "pay": ["payer": callee, "notAfter": time + 600, "maxBytes": 0, "maxSeconds": 0, "sig": paySig]]
            var events = [[String: Any]]()
            let cancel = await withCheckedContinuation { continuation in
                io.listen(relay, command, { event in
                    DispatchQueue.main.async { events.append(event) }
                }, {}, { continuation.resume(returning: $0) })
            }
            let stop = try #require(cancel)
            defer { stop() }
            for _ in 0..<100 {
                if !events.isEmpty { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let handshake = try #require(events.first)
            #expect(handshake["type"] as? String == "voice_ready")
            #expect(handshake["sessionId"] as? String == sid)
            #expect(handshake["listen"] as? Int == 3)
            let item = try #require(cases.first { $0["channel"] as? String == channel })
            let literal = bytes(try #require(item["literalHex"] as? String))
            var bad = literal
            bad[20] ^= 1
            let rejected = await withCheckedContinuation { c in io.post(relay, bad) { c.resume(returning: !$0) } }
            #expect(rejected)
            let accepted = await withCheckedContinuation { c in io.post(relay, literal) { c.resume(returning: $0) } }
            #expect(accepted)
            for _ in 0..<100 {
                if events.count >= 2 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(events.count == 2)
            let event = try #require(events.dropFirst().first)
            let expected = bytes(try #require(item["payloadHex"] as? String))
            let receive = try #require(VoiceV4RelayReceive(channel: channel, offer: offer,
                accept: accept, localEoa: channel.hasPrefix("c") ? caller : callee, nowMs: 1_796_256_002_000,
                verification: VoiceV4FixtureGuardian.verification))
            #expect(receive.receiveSSE(event, nowMs: 1_796_256_002_000) ==
                    .media(kind: channel.hasSuffix("v") ? 0 : 1,
                           sequence: UInt32(try #require(item["seq"] as? Int)), captureMs: 1_796_256_000_000, payload: expected))
        }
        print("SI_WRAPPED_LOOPBACK_PASSED four native OpenPGP HTTP SSE paths")
    }

    @Test func r8FetchedOfferReceiptRequiresExactLiveTuple() throws {
        let callId = String(repeating: "a", count: 32)
        let sessionId = String(repeating: "b", count: 32)
        let armor = "-----BEGIN PGP MESSAGE-----\nfixture\n-----END PGP MESSAGE-----"
        func fetched(_ body: [String: Any]) throws -> String? {
            let data = try JSONSerialization.data(withJSONObject: body)
            return BeamioVoiceOfferIdentity.extractOfferArmor(String(decoding: data, as: UTF8.self),
                callId: callId, sessionId: sessionId, nowMs: 100)
        }
        let live: [String: Any] = ["ok": true, "callId": callId, "sessionId": sessionId, "expiresAt": 101,
                                   "offerArmor": armor]
        #expect(try fetched(live) == armor)
        for changes: [String: Any] in [["ok": 1], ["expiresAt": 100], ["callId": sessionId], ["sessionId": callId]] {
            #expect(try fetched(live.merging(changes) { _, next in next }) == nil)
        }
    }

    #if BEAMIO_TEST_HOOKS
    @Test func siOriginRefusesRedirectOnPOSTAndSSE() async throws {
        guard ProcessInfo.processInfo.environment["V4_SI_WRAPPED_LOOPBACK"] == "1" else { return }
        try #require(ProcessInfo.processInfo.environment["BEAMIO_ISOLATED_V4_TEST"] == "1")
        let armor = "-----BEGIN PGP MESSAGE-----"
        let route = "ReDiReCt-PrObE"
        let post = BeamioSiCipherPost.relayPost(routeID: route, armor: armor, timeout: 2)
        #expect(post.status == 307)
        #expect(post.error == "redirect_refused")
        #expect(post.body.isEmpty)
        let url = try #require(BeamioConetOrigin.relayURL(routeID: route))
        let (events, end) = AsyncStream<String>.makeStream()
        let handle = try #require(BeamioSiCipherPost.postSse(url: url, armor: armor, connectTimeout: 2, idleTimeout: 2,
            onOpen: { Issue.record("redirect must not open the stream") },
            onEvent: { _ in Issue.record("redirect must not yield an SSE event") },
            onClosed: { end.yield($0 ?? "closed"); end.finish() }))
        var iterator = events.makeAsyncIterator()
        let closed = await iterator.next()
        withExtendedLifetime(handle) {}
        #expect(closed == "redirect_refused")
        let countersURL = try #require(URL(string: "http://127.0.0.1:18766/v4-test"))
        var query = URLRequest(url: countersURL)
        query.httpMethod = "POST"
        query.httpBody = Data(#"{"key":"si-origin-counters"}"#.utf8)
        let (data, response) = try await URLSession.shared.data(for: query)
        try #require((response as? HTTPURLResponse)?.statusCode == 200)
        let counters = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["value"] as? [String: Int])
        #expect(counters["redirectResponses"] == 2)
        #expect(counters["redirectTargets"] == 0)
        print("IOS_SI_REDIRECT_REFUSED POST and SSE; no request to Location")
    }

    #endif

    @Test func r2Cvc2SealKeepsTrailingZeroAndStopsAtSequenceLimit() throws {
        let locator = Data(repeating: 1, count: 16)
        let key = Data(repeating: 2, count: 32)
        let wk = Data(repeating: 3, count: 32)
        let payload = Data([1, 0, 0])
        let frame = BeamioVoiceV4Chunk.Opened(kind: 0, role: 0, flags: 0,
            seq: 0, captureMs: 1796256000000, frameId: 1, fragIdx: 0, fragCnt: 1, data: payload)
        let literal = try BeamioVoiceV4Chunk.seal(locator: locator, key: key, wk: wk, frame: frame)
        #expect((literal.count - 36) % 256 == 0)
        #expect(try BeamioVoiceV4Chunk.open(literal, locator: locator, key: key, wk: wk).data == payload)
        let sequence = VoiceV4Sequence(nextSend: UInt64(UInt32.max) - 1)
        #expect(sequence.takeSend() == UInt32.max - 1)
        #expect(sequence.takeSend() == nil)
        #expect(!VoiceV4Sequence().acceptReceived(UInt32.max))
        let exhausted = BeamioVoiceV4Chunk.Opened(kind: 0, role: 0, flags: 0,
            seq: UInt32.max, captureMs: 1796256000000, frameId: 1,
            fragIdx: 0, fragCnt: 1, data: payload)
        #expect(throws: Error.self) {
            try BeamioVoiceV4Chunk.seal(locator: locator, key: key, wk: wk, frame: exhausted)
        }
    }

    @Test func r2RoutesHangupToPeerReceiveChannelAndRequiresBothLossSignals() {
        #expect(VoiceV4CallPolicy.listenChannels(role: .caller) == ["cv", "cV"])
        #expect(VoiceV4CallPolicy.sendChannels(role: .caller) == ["ev", "eV"])
        #expect(VoiceV4CallPolicy.hangupChannel(role: .caller) == "ev")
        #expect(VoiceV4CallPolicy.listenChannels(role: .callee) == ["ev", "eV"])
        #expect(VoiceV4CallPolicy.sendChannels(role: .callee) == ["cv", "cV"])
        #expect(VoiceV4CallPolicy.hangupChannel(role: .callee) == "cv")
        #expect(!VoiceV4CallPolicy.connectionLost(nowMs: 25_000, lastPeerMs: 0, lastAcceptedUplinkMs: 1))
        #expect(!VoiceV4CallPolicy.connectionLost(nowMs: 25_000, lastPeerMs: 1, lastAcceptedUplinkMs: 0))
        #expect(VoiceV4CallPolicy.connectionLost(nowMs: 25_000, lastPeerMs: 0, lastAcceptedUplinkMs: 0))
    }

    @Test func r2UnlockWaitIsBoundAfterAnswerAndAckCannotReviveEndedCall() {
        let gen = String(repeating: "4", count: 32)
        let oldGen = String(repeating: "3", count: 32)
        let nextGen = String(repeating: "5", count: 32)
        let waits = VoiceV4UnlockWaits()
        let callId = String(repeating: "a", count: 32)
        let sessionId = String(repeating: "b", count: 32)
        let eoa = "0x" + String(repeating: "1", count: 40)
        var binds = 0
        let event = waits.beginAnswer(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: gen, reqId: 7, nowMs: 1000, deadlineMs: 11_000) {
            binds += 1; return true
        }
        #expect(binds == 1)
        #expect(event?["phase"] as? String == "load")
        #expect(event?["remainingMs"] as? Int64 == 10_000)
        #expect(waits.unlockRequest(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: gen, nowMs: 1001)?["phase"] as? String == "load")
        #expect(!waits.markShown(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: oldGen, nowMs: 1001))
        #expect(waits.markShown(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: gen, nowMs: 1001))
        #expect(!waits.markShown(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: gen, nowMs: 1002))
        #expect(waits.unlockRequest(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: gen, nowMs: 1002)?["phase"] as? String == "input")
        #expect(waits.unlockRequest(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: gen, nowMs: 11_000) == nil)
        let ack: [String: Any] = ["type": "ack", "reqId": 7, "generation": gen, "ok": true,
            "result": ["unlocked": true, "eoa": eoa]]
        #expect(!waits.takeRestoredIntent(callId: callId, sessionId: sessionId,
            eoa: eoa, generation: gen, nowMs: 1001))
        #expect(!waits.acceptUnlockAck(ack, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: oldGen, nowMs: 1001))
        #expect(waits.acceptUnlockAck(ack, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: gen, nowMs: 1001))
        #expect(!waits.acceptUnlockAck(ack, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: gen, nowMs: 1002))
        #expect(!waits.takeRestoredIntent(callId: callId, sessionId: sessionId,
            eoa: eoa, generation: oldGen, nowMs: 1002))
        #expect(waits.takeRestoredIntent(callId: callId, sessionId: sessionId,
            eoa: eoa, generation: gen, nowMs: 1002))
        #expect(!waits.takeRestoredIntent(callId: callId, sessionId: sessionId,
            eoa: eoa, generation: gen, nowMs: 1003))
        waits.end(callId: callId)
        #expect(!waits.acceptUnlockAck(ack, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: gen, nowMs: 1003))

        let second = waits.beginAnswer(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: nextGen, reqId: 7, nowMs: 1000, deadlineMs: 11_000) { true }
        #expect(second != nil)
        var fractional = ack; fractional["reqId"] = 7.5
        #expect(!waits.acceptUnlockAck(fractional, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: nextGen, nowMs: 1001))
        #expect(!waits.acceptUnlockAck(ack, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: nextGen, nowMs: 11_000))
        #expect(!waits.acceptUnlockAck(ack, callId: callId, sessionId: sessionId,
            eoa: eoa, generation: nextGen, nowMs: 11_001))
    }

    @Test func r3ReceiveWindowHasExactly64PositionsAndNoWrap() {
        let window = VoiceV4Sequence()
        #expect(VoiceV4Sequence.receiveWindow == 64)
        #expect(window.acceptReceived(0))
        #expect(window.acceptReceived(163))
        #expect(window.acceptReceived(101))
        #expect(window.acceptReceived(100)) // H - 63, inclusive.
        #expect(!window.acceptReceived(99)) // H - 64.
        #expect(!window.acceptReceived(100))
        #expect(window.acceptReceived(164))
        #expect(!window.acceptReceived(100)) // Evicted at H - 64.
        let nearWrap = VoiceV4Sequence()
        #expect(nearWrap.acceptReceived(0))
        #expect(nearWrap.acceptReceived(UInt32.max - 2))
        #expect(nearWrap.acceptReceived(UInt32.max - 1))
        #expect(!nearWrap.acceptReceived(UInt32.max))
        #expect(!nearWrap.acceptReceived(0))
    }

    @Test func r3UnlockRequestRejectsUnsafeRemainingMilliseconds() {
        let waits = VoiceV4UnlockWaits()
        let callId = String(repeating: "a", count: 32)
        let sessionId = String(repeating: "b", count: 32)
        let eoa = "0x" + String(repeating: "1", count: 40)
        var binds = 0
        let event = waits.beginAnswer(callId: callId, sessionId: sessionId, eoa: eoa,
            generation: String(repeating: "1", count: 32), reqId: 7, nowMs: 0, deadlineMs: 9_007_199_254_740_992) {
            binds += 1; return true
        }
        #expect(event == nil)
        #expect(binds == 0)
    }

    @Test func r2BridgeAcksUseOneEnvelopeAndPreserveTheRequestId() {
        let channel: [String: Any] = ["sid": String(repeating: "a", count: 32)]
        let prepared = VoiceV4BridgeAck.prepare(reqId: 8, channel: channel)
        #expect(prepared["type"] as? String == "ack")
        #expect(prepared["reqId"] as? Int == 8)
        #expect(prepared["ok"] as? Bool == true)
        #expect((prepared["result"] as? [String: Any])?["channel"] as? [String: Any] != nil)
        let forgotten = VoiceV4BridgeAck.forget(reqId: 9)
        #expect((forgotten["result"] as? [String: Any])?.isEmpty == true)
        let failed = VoiceV4BridgeAck.failure(reqId: 10, code: "unknown_sid")
        #expect(failed["ok"] as? Bool == false)
        #expect(failed["error"] as? String == "unknown_sid")
        #expect(failed["result"] == nil)
    }

    @Test func r4AnswerAndAcceptAcksEchoGenerationAtTopLevel() {
        let generation = String(repeating: "d", count: 32)
        let answer = VoiceV4BridgeAck.generationPhase(reqId: 11, generation: generation, phase: "answer_authorized")
        #expect(answer?["generation"] as? String == generation)
        #expect((answer?["result"] as? [String: Any])?["phase"] as? String == "answer_authorized")
        let accept = VoiceV4BridgeAck.generationPhase(reqId: 12, generation: generation, phase: "verified_accept")
        #expect(accept?["generation"] as? String == generation)
        #expect((accept?["result"] as? [String: Any])?["phase"] as? String == "verified_accept")
        let refusal = VoiceV4BridgeAck.generationFailure(reqId: 12, generation: generation, code: "invalid_accept")
        #expect(refusal?["generation"] as? String == generation)
        #expect(refusal?["ok"] as? Bool == false)
        #expect(refusal?["result"] == nil)
        #expect(VoiceV4BridgeAck.generationPhase(reqId: 12, generation: "4", phase: "verified_accept") == nil)
    }

    @Test func invalidHangupNeverChangesCallState() async {
        let gate = VoiceV4ControlGate()
        let callId = String(repeating: "a", count: 32)
        let sessionId = String(repeating: "b", count: 32)
        let sid = String(repeating: "c", count: 32)
        let peer = "0x" + String(repeating: "1", count: 40)
        let frame: [String: Any] = ["type": "voice_end_v1", "callId": callId,
            "sessionId": sessionId, "from": peer, "at": 1796256000000,
            "seq": 1, "sig": "0x" + String(repeating: "0", count: 130)]
        let result = await withCheckedContinuation { continuation in
            gate.receiveEnd(frame, channelSid: sid, callId: callId, sessionId: sessionId,
                expectedReceiveSid: sid, peerEoa: peer, nowMs: 1796256060001) { continuation.resume(returning: $0) }
        }
        #expect(!result)
        #expect(VoiceV4ControlGate.canonical(type: "voice_end_v1", callId: callId,
            sessionId: sessionId, from: peer, at: 1796256000000, seq: 1).hasPrefix("CoNET voice_frame_v2\n"))
        #expect(VoiceV4ControlGate.isFresh(at: 1796256000000, nowMs: 1796256060000))
        #expect(!VoiceV4ControlGate.isFresh(at: 1796256000000, nowMs: 1796256060001))
        #expect(VoiceV4ControlGate.isFresh(at: 1796256005000, nowMs: 1796256000000))
        #expect(!VoiceV4ControlGate.isFresh(at: 1796256005001, nowMs: 1796256000000))
    }

    @Test func r2AuthenticatedEndRequiresThisCallReceiveSidAndActsOnce() async throws {
        guard await TestSupportSdkState.requireVerificationHost() else { return }
        let vectors = try vector("at-window")
        let item = try #require((vectors["cases"] as? [[String: Any]])?.first)
        let frame: [String: Any] = [
            "type": "voice_end_v1", "callId": String(repeating: "a1", count: 16),
            "sessionId": String(repeating: "b2", count: 16),
            "from": item["recovered"]!, "at": item["at"]!, "seq": 1,
            "sig": item["sig"]!
        ]
        let gate = VoiceV4ControlGate()
        let receiveSid = String(repeating: "1", count: 32)
        func receive(_ sid: String) async -> Bool {
            await withCheckedContinuation { continuation in
                gate.receiveEnd(frame, channelSid: sid,
                    callId: frame["callId"] as! String, sessionId: frame["sessionId"] as! String,
                    expectedReceiveSid: receiveSid, peerEoa: frame["from"] as! String,
                    nowMs: 1796256062000) { continuation.resume(returning: $0) }
            }
        }
        #expect((await receive(String(repeating: "2", count: 32))) == false)
        #expect(await receive(receiveSid))
        #expect((await receive(receiveSid)) == false)
    }

    @Test func sdkAdapterForgetsTemporarySigner() async {
        let sid = String(repeating: "d", count: 32)
        VoiceV4SdkAdapter.forget(sid: sid)
        let prepared = await withCheckedContinuation { continuation in
            VoiceV4SdkAdapter.prepare(role: "caller", sid: sid, needPgp: false) { continuation.resume(returning: $0) }
        }
        guard case .success(let channel) = prepared else { Issue.record("SDK prepare failed"); return }
        #expect(channel.sid == sid)
        #expect(channel.tempPgpFpr.isEmpty)
        let signed = await withCheckedContinuation { continuation in
            VoiceV4SdkAdapter.tempSig(sid: sid, text: "conet.voice.sse.listen.v3|test") { continuation.resume(returning: $0) }
        }
        if case .success(let signature) = signed { #expect(signature.hasPrefix("0x")) }
        else { Issue.record("SDK TempSig failed") }
        VoiceV4SdkAdapter.forget(sid: sid)
        let after = await withCheckedContinuation { continuation in
            VoiceV4SdkAdapter.tempSig(sid: sid, text: "test") { continuation.resume(returning: $0) }
        }
        if case .failure(let error) = after { #expect(error == .unknownSid) }
        else { Issue.record("forgotten sid signed") }
    }

    @Test func helloVersionGateUsesFrozenCases() throws {
        let fixture = try vector("capability")
        let cases = try #require(fixture["cases"] as? [[String: Any]])
        for item in cases {
            // r2 vectors distinguish a syntactically valid hello from proof of
            // the complete runtime. This gate checks only the hello boundary.
            let expected = item["expect"] as? String == "allow only with proven V4 runtime"
            let platform = item["hostPlatform"] as? String ?? item["platform"] as? String ?? "ios"
            #expect(VoiceV4HelloGate.allows(item, platform: platform) == expected, "\(item["id"] ?? "?")")
        }
        #expect(VoiceV4HelloGate.currentAllowsCall()) // The local r3 SDK advertises voiceCallV4.
    }

    @Test @MainActor func hostUnlockDirectCallRejectsRetiredPasscodeUnlock() async throws {
        let callId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let sessionId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let eoa = VoiceV4FixtureGuardian.calleeEoa
        let offer = freshCallerOffer(to: eoa, nowMs: Int64(Date().timeIntervalSince1970 * 1000),
                                     callId: callId, sessionId: sessionId)
        try await VoiceHostPointerGate.run {
            let savedAccount = BeamioNativeAccountPointer.get()
            let system = VoiceV4HostCall.SystemIO(
                hasCall: { false }, isRinging: { _, _ in false },
                report: { _, _, done in done(nil) }, start: { _, _, _ in },
                connected: { _, _, _ in }, closeSurface: { _ in }, deactivateAudio: {},
                end: { _, _ in }, legacyEnded: { _, _ in }, mediaReceived: { _, _ in })
            let audio = VoiceV4HostCall.AudioIO(start: { _ in }, stop: {}, setMuted: { _ in }, play: { _ in })
            let host = VoiceV4HostCall(verification: VoiceV4FixtureGuardian.verification, system: system, audio: audio)
            try await VoiceV4FixtureGuardian.withInstalledAsync {
                BeamioNativeAccountPointer.set(eoa)
                BeamioNativeAccountPointer.acceptRun(eoa)
                defer {
                    host.systemReset()
                    BeamioNativeAccountPointer.dropRun()
                    if savedAccount.isEmpty { BeamioNativeAccountPointer.clear() }
                    else { BeamioNativeAccountPointer.set(savedAccount) }
                }
                let request = offer
                #expect(VoiceV4FixtureGuardian.verification.verifyOffer(request, eoa,
                    Int64(Date().timeIntervalSince1970 * 1000)))
                var unlockRequest: [String: Any]?
                host.pageReady(eoa: eoa) { event, done in
                    if event["action"] as? String == "incomingCallUnlockRequest" { unlockRequest = event }
                    done?()
                }
                host.retainIncoming(request)
                for _ in 0..<100 where !host.owns(callId: callId, sessionId: sessionId) {
                    try await Task.sleep(for: .milliseconds(25))
                }
                #expect(host.owns(callId: callId, sessionId: sessionId))
                #expect(host.answered(callId: callId, sessionId: sessionId))
                let unlock = try #require(unlockRequest)
                let generation = try #require(unlock["generation"] as? String)
                let identity: [String: Any] = ["callId": callId, "sessionId": sessionId,
                    "eoa": eoa, "generation": generation]

                var retiredReply: [String: Any]?
                host.unlock(identity.merging(["type": "passcodeUnlock", "reqId": 7_000_000_000_123,
                                              "passcode": "test-only"]) { _, value in value }) {
                    retiredReply = $0
                }
                let retiredAck = try #require(retiredReply)
                #expect(retiredAck["ok"] as? Bool == false)
                #expect(retiredAck["error"] as? String == "invalid_call")

                // This matching nativeIdentityCheck would be rejected as invalid_call if the prior command unlocked the call.
                var identityReply: [String: Any]?
                host.unlock(identity.merging(["type": "nativeIdentityCheck", "reqId": 7_000_000_000_124]) {
                    _, value in value
                }) { identityReply = $0 }
                for _ in 0..<100 where identityReply == nil {
                    try await Task.sleep(for: .milliseconds(25))
                }
                let identityAck = try #require(identityReply)
                #expect(identityAck["error"] as? String != "invalid_call")
            }
        }
    }

    // MARK: T-LINK (receiving-end linkage with test-signed frames)

    /// A test-signed ready frame for channel `name`, carrying the given relays. Keys and frame shape follow
    /// r5FourChannelReadyMediaAuthenticatedEndAndDualLoss. The sender is the caller for e-channels and the callee for c-channels.
    private func signedReadyEvent(_ name: String, offer: [String: Any], accept: [String: Any],
                                  voiceRelay: String, videoRelay: String) throws -> [String: Any] {
        let now: Int64 = 1_796_256_002_000
        let receiver = name.hasPrefix("c") ? offer : accept
        let material = try #require(receiver[name] as? [String: Any])
        let sid = try #require(material["sid"] as? String)
        let keyText = try #require(material["key"] as? String)
        let wkText = try #require(material["wk"] as? String)
        let key = try #require(Data(base64Encoded: keyText))
        let wk = try #require(Data(base64Encoded: wkText))
        let sender = try #require((name.hasPrefix("c") ? accept : offer)["from"] as? String)
        let callId = try #require(offer["callId"] as? String)
        let sessionId = try #require(offer["sessionId"] as? String)
        var frame: [String: Any] = ["type": "voice_channel_ready_v3",
            "callId": callId, "sessionId": sessionId,
            "from": sender, "at": now, "seq": Int64(1)]
        frame["voiceRelay"] = voiceRelay
        frame["videoRelay"] = videoRelay
        let canonical = try #require(BeamioVoiceV4.frameCanonical(frame))
        let secret = String(repeating: name.hasPrefix("c") ? "22" : "11", count: 32)
        frame["sig"] = try #require(BeamioNativeEthSigner.signEip191(privateKeyHex: secret, message: canonical))
        let opened = BeamioVoiceV4Chunk.Opened(kind: 2, role: name.hasPrefix("c") ? 1 : 0, flags: 0,
            seq: 0, captureMs: UInt64(now), frameId: 0, fragIdx: 0, fragCnt: 1,
            data: try JSONSerialization.data(withJSONObject: frame))
        let literal = try BeamioVoiceV4Chunk.seal(locator: bytes(sid), key: key, wk: wk, frame: opened)
        return ["t": "c", "d": literal.dropFirst(36).base64EncodedString()]
    }

    /// T-LINK-3 (PLAN §5.4 step 0, the stop-point probe). The callee's `ev` receiver is fed the caller's first ready, whose relays
    /// differ from the accept's. Expected `.ready`. A nil result means the PLAN §5 stop point stands: stop and report; do not choose M2.
    @Test func tLink3_calleeAdoptsCallerFirstReadyWithOtherRelays() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let wire = try vector("offer-accept")
            let offer = try #require(wire["offer"] as? [String: Any])
            let accept = try #require(wire["accept"] as? [String: Any])
            let calleeEoa = try #require(accept["from"] as? String)
            let now: Int64 = 1_796_256_002_000
            let event = try signedReadyEvent("ev", offer: offer, accept: accept,
                voiceRelay: "PROBE-CALLER-A", videoRelay: "PROBE-CALLER-B")
            let receiver = try #require(VoiceV4RelayReceive(channel: "ev", offer: offer, accept: accept,
                localEoa: calleeEoa, nowMs: now, verification: VoiceV4FixtureGuardian.verification))
            guard case .ready(let relays, _)? = receiver.receiveSSE(event, nowMs: now) else {
                Issue.record("T-LINK-3: the callee rejected the caller's first ready; the PLAN §5 stop point stands")
                return
            }
            #expect(relays.voiceRelay == "PROBE-CALLER-A")
            #expect(relays.videoRelay == "PROBE-CALLER-B")
        }
    }

    /// Receiving-end linkage: the caller's session admits the callee's ready on `cv`, which carries the accept's `ev`/`eV`
    /// relays (PLAN §4.2, B6 §5.4). The session reports the peer's ready for that channel with those relays; the peer state moves.
    @Test func linkCallerSessionAdmitsCalleeReadyWithAcceptRelays() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let wire = try vector("offer-accept")
            let offer = try #require(wire["offer"] as? [String: Any])
            let accept = try #require(wire["accept"] as? [String: Any])
            let callerEoa = try #require(offer["from"] as? String)
            let now: Int64 = 1_796_256_002_000
            let keys = try acceptRelayKeyIDs(accept)
            let session = try #require(VoiceV4RuntimeSession(role: .caller, offer: offer, accept: accept,
                eoa: callerEoa, generation: String(repeating: "a", count: 32), nowMs: now,
                verification: VoiceV4FixtureGuardian.verification))
            let event = try signedReadyEvent("cv", offer: offer, accept: accept, voiceRelay: keys.ev, videoRelay: keys.eV)
            guard case .ready(let channel, let relays, _)? = session.receiveSSE(event, channel: "cv", nowMs: now) else {
                Issue.record("the caller session did not admit the callee's ready on cv")
                return
            }
            #expect(channel == "cv")
            #expect(relays.voiceRelay == keys.ev)
            #expect(relays.videoRelay == keys.eV)
        }
    }

    /// T-RX-2 negative control: a ready whose voice relay is lower case is not admitted; the receiver reports nothing.
    @Test func lowerCaseReadyRelayIsNotAdmitted() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let wire = try vector("offer-accept")
            let offer = try #require(wire["offer"] as? [String: Any])
            let accept = try #require(wire["accept"] as? [String: Any])
            let calleeEoa = try #require(accept["from"] as? String)
            let now: Int64 = 1_796_256_002_000
            let event = try signedReadyEvent("ev", offer: offer, accept: accept,
                voiceRelay: "probe-lower", videoRelay: "PROBE-CALLER-B")
            let receiver = try #require(VoiceV4RelayReceive(channel: "ev", offer: offer, accept: accept,
                localEoa: calleeEoa, nowMs: now, verification: VoiceV4FixtureGuardian.verification))
            #expect(receiver.receiveSSE(event, nowMs: now) == nil)
        }
    }

    /// T-AC-2: a callee accept whose relays are malformed (lower case, empty, leading dash) is refused as bad_request
    /// before any SDK prepare runs.
    /// T-AC-2 helper: an offer from the caller key (secret "11") to `to`, built at `nowMs` so that it passes `verifyOffer`.
    /// It follows VoiceV4ColdRingTests.signedOffer. The fixture offer's expiresAt is in the past, so it cannot reach the relay guard.
    private func freshCallerOffer(to: String, nowMs: Int64,
                                  callId: String = String(repeating: "5", count: 32),
                                  sessionId: String = String(repeating: "6", count: 32)) -> [String: Any] {
        let key = Array(bytes(String(repeating: "11", count: 32)))
        let from = BeamioNativeEthSigner.address(privateKey: key)!.lowercased()
        let expires = nowMs + 120_000
        let temp = "0x" + String(repeating: "d", count: 40)
        let armor: String = {
            if let url = Bundle(for: BundleToken.self).url(forResource: "offer-accept", withExtension: "json"),
               let root = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any],
               let offer = root["offer"] as? [String: Any],
               let cv = offer["cv"] as? [String: Any],
               let a = cv["relayArmor"] as? String { return a }
            return ""
        }()
        func channel(_ role: String, sid: String) -> [String: Any] {
            var ch: [String: Any] = ["sid": sid, "key": "AAAA", "wk": "AAAA", "temp": temp, "tempPgpFpr": "",
                                     "relayArmor": armor]
            var auth: [String: Any] = ["from": from, "validUntil": expires]
            ch["auth"] = auth
            let canonical = BeamioVoiceV4.authCanonical(callId: callId, sessionId: sessionId, role: role, channel: ch)!
            auth["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
            ch["auth"] = auth
            return ch
        }
        var offer: [String: Any] = [
            "type": "voice_call_offer_v1", "proto": 4, "callId": callId, "sessionId": sessionId,
            "from": from, "to": to, "codec": "opus", "createdAt": nowMs, "expiresAt": expires,
            "timestamp": nowMs, "cv": channel("cv", sid: String(repeating: "3", count: 32)),
            "cV": channel("cV", sid: String(repeating: "4", count: 32)),
        ]
        let canonical = BeamioVoiceV4.offerCanonical(offer)!
        offer["sig"] = BeamioNativeEthSigner.signEip191(privateKey: key, message: canonical)!
        return offer
    }

    private func acceptRelayKeyIDs(_ accept: [String: Any]) throws -> (ev: String, eV: String) {
        let evArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
        let eVArmor = try #require((accept["eV"] as? [String: Any])?["relayArmor"] as? String)
        let ev = try #require(VoiceV4FixtureGuardian.keyID(for: evArmor))
        let eV = try #require(VoiceV4FixtureGuardian.keyID(for: eVArmor))
        return (ev, eV)
    }

    @Test func acceptWithMalformedRelayIsBadRequestBeforePrepare() throws {
        try VoiceV4FixtureGuardian.withInstalled {
            let wire = try vector("offer-accept")
            let accept = try #require(wire["accept"] as? [String: Any])
            let calleeEoa = try #require(accept["from"] as? String)
            let goodArmor = try #require((accept["ev"] as? [String: Any])?["relayArmor"] as? String)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let offer = freshCallerOffer(to: calleeEoa, nowMs: nowMs)
            // Precondition: the offer passes verifyOffer, so `create` reaches the relay guard and is not refused on time or shape.
            #expect(VoiceV4FixtureGuardian.verification.verifyOffer(offer, calleeEoa, nowMs))
            // Factory uppercases domain before validRelay — use identifiers that stay invalid after that,
            // or empty armor (formatOK fails). Lower-case-only labels become valid once uppercased.
            let cases: [(ev: BeamioVoiceV3.Relay, eV: BeamioVoiceV3.Relay)] = [
                (BeamioVoiceV3.Relay(domain: "NODE_1", ip: "10.0.0.1", armor: goodArmor),
                 BeamioVoiceV3.Relay(domain: "RELAY-B", ip: "10.0.0.2", armor: goodArmor)),
                (BeamioVoiceV3.Relay(domain: "RELAY-A", ip: "10.0.0.1", armor: goodArmor),
                 BeamioVoiceV3.Relay(domain: "", ip: "10.0.0.2", armor: goodArmor)),
                (BeamioVoiceV3.Relay(domain: "-RELAY", ip: "10.0.0.1", armor: goodArmor),
                 BeamioVoiceV3.Relay(domain: "RELAY-B", ip: "10.0.0.2", armor: goodArmor)),
                (BeamioVoiceV3.Relay(domain: "RELAY-A", ip: "10.0.0.1", armor: ""),
                 BeamioVoiceV3.Relay(domain: "RELAY-B", ip: "10.0.0.2", armor: goodArmor)),
            ]
            for relays in cases {
                var outcome: Result<[String: Any], VoiceV4SdkAdapter.Failure>?
                VoiceV4HostAnswerFactory(verification: VoiceV4FixtureGuardian.verification).create(offer: offer, eoa: calleeEoa,
                    generation: String(repeating: "a", count: 32), relays: relays,
                    currentlyAuthorized: { true }) { outcome = $0 }
                guard case .failure(.badRequest)? = outcome else {
                    Issue.record("relays \(relays.ev.domain)/\(relays.eV.domain) must be refused as bad_request before any prepare")
                    continue
                }
            }
        }
    }
}
