import Foundation
import Testing
@testable import CashTrees_iOS

struct PrepareDialerReplyTests {
    @Test func busyPrepareReplyCarriesTheContractReason() {
        let reply = BeamioPrepareDialerReply.answer(prepareId: "prepare-a", busy: true)
        #expect(reply as NSDictionary == ["action": "callDialerFailed", "prepareId": "prepare-a", "reason": "busy"] as NSDictionary)
    }

    @Test func availablePrepareReplyCarriesOnlyItsPrepareId() {
        let reply = BeamioPrepareDialerReply.answer(prepareId: "prepare-a", busy: false)
        #expect(reply as NSDictionary == ["action": "callDialerStarted", "prepareId": "prepare-a"] as NSDictionary)
    }

    @Test func emptyPrepareIdKeepsTheLegacyOneWayFlow() {
        #expect(!BeamioPrepareDialerReply.wantsAnswer(prepareId: ""))
        #expect(BeamioPrepareDialerReply.wantsAnswer(prepareId: "prepare-a"))
    }

    @Test func reservationsArePublishedAndReleasedAtTheirExistingBridgePoints() {
        let text = ProductSourceReader.read("BeamioVoipIncomingBootstrap.swift")
        #expect(text.contains("func admitPreparedDial(prepareId: String) -> Bool"))
        #expect(text.contains("func releasePreparedDial(prepareId: String)"))
        #expect(text.contains("func clearPreparedDialReservations()"))
        #expect(text.contains("inputs.preparedDialReservations = preparedDialReservations.mapValues(\\.startedAt)"))
    }
}
