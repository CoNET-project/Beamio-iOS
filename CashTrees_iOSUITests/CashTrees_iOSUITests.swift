//
//  CashTrees_iOSUITests.swift
//  CashTrees_iOSUITests
//
//  Created by peter on 2026-03-27.
//

import XCTest

final class CashTrees_iOSUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
    }

    @MainActor
    func testLaunchPerformance() throws {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
