//
//  CashTreesIOSCapabilities.swift
//  CashTrees_iOS
//
//  The capabilities this shell declares to the page through `window.__CT_IOS_CAPS__`. The page reads them before it
//  relies on a shell behaviour. The embedded-OTA capability is never declared here.
//

import Foundation

enum CashTreesIOSCapabilities {
    /// The page's new dial order: the shell answers the prepared dial before the page sends its offer.
    static let dialReserve = "voice.dial-reserve.v1"

    /// The script that declares this shell's capabilities to the page.
    static func assignmentScript() -> String {
        "window.__CT_IOS_CAPS__=Object.assign(window.__CT_IOS_CAPS__||{},{'\(CashTreesAccountCreateBridge.capability)':true,'\(dialReserve)':true});"
    }
}
