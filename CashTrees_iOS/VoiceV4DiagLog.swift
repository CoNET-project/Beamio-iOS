//
//  VoiceV4DiagLog.swift
//  CashTrees_iOS
//
//  Low-frequency call diagnostics for the V4 voice path.
//  Zero PII: callers pass fixed event names and enumerated fields only
//  (channel names, attempt counts). Never a handle, address, IP, key or payload.
//

import Foundation
import os

enum VoiceV4DiagLog {
    private static let logger = Logger(subsystem: CashTreesAppLog.logSubsystem, category: "VoiceV4Diag")

    /// Level is .default for every diagnostic point. Fixed event names and enumerated fields only.
    static func event(_ name: String, _ fields: String) {
        logger.log(level: .default, "[v4] \(name, privacy: .public) \(fields, privacy: .public)")
    }
}

/// Rising-edge detector: `rise(true)` is true once per run of `true`; a `false` re-arms it.
struct VoiceV4EdgeLatch {
    private var high = false

    mutating func rise(_ on: Bool) -> Bool {
        let fired = on && !high
        high = on
        return fired
    }
}

/// First-time-per-key gate, so one fixed point is logged once per call.
struct VoiceV4OnceKeys {
    private var seen = Set<String>()

    mutating func first(_ key: String) -> Bool {
        seen.insert(key).inserted
    }
}
