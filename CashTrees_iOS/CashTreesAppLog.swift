//
//  CashTreesAppLog.swift
//  CashTrees_iOS
//
//  Native product logging (Unified Logging and Debug NSLog).
//

import Foundation
import os

enum CashTreesAppLog {
    /// Console.app: Process CashTrees_iOS, subsystem=com.beamio.beamio, category=PWA-JS.
    static let logSubsystem = "com.beamio.beamio"
    static let logCategory = "PWA-JS"
    static let logTag = "PWA-JS"

    private static let logger = Logger(subsystem: logSubsystem, category: logCategory)

    static func appLog(_ message: String) {
        logger.info("[native] \(message, privacy: .public)")
        debugNSLog("[native] \(message)")
    }

    static func appLogBoot() {
        appLog("CashTrees_iOS app boot — filter Console.app: subsystem=\(logSubsystem) category=\(logCategory)")
    }

    #if DEBUG
    private static func debugNSLog(_ message: String) {
        NSLog("[\(logTag)] %@", message)
    }
    #else
    private static func debugNSLog(_ message: String) {}
    #endif
}
