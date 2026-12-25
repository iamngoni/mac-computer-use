//
//  MacComputerUse
//  ApplicationIdentityTests.swift
//
//  Created by Ngonidzashe Mangudya on 25/12/2026.
//  Copyright (c) 2026 Codecraft Solutions.
//

import XCTest
@testable import MacComputerUseCore

final class ApplicationIdentityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func isSame(
        livePath: String = "/clone/Chrome",
        launchDate: Date?,
        processStart: Date?,
        reportedBundleID: String? = "com.google.Chrome",
        liveBundleID: String? = nil
    ) -> Bool {
        isSameApplicationProcess(
            reportedPath: "/Applications/Chrome",
            livePath: livePath,
            launchDate: launchDate,
            processStart: processStart,
            reportedBundleID: reportedBundleID,
            liveBundleID: { liveBundleID }
        )
    }

    func testSamePathIsTheSameApp() {
        XCTAssertTrue(isSame(livePath: "/Applications/Chrome", launchDate: nil, processStart: nil))
    }

    func testMovedExecutableIsTheSameAppWhenItStartedAtLaunch() {
        XCTAssertTrue(isSame(launchDate: start.addingTimeInterval(-0.054), processStart: start))
    }

    func testReusedPIDIsRejectedEvenWithTheSameBundleIdentifier() {
        XCTAssertFalse(isSame(
            launchDate: start,
            processStart: start.addingTimeInterval(5),
            liveBundleID: "com.google.Chrome"
        ))
    }

    func testWithoutLaunchDateTheBundleIdentifierDecides() {
        XCTAssertTrue(isSame(launchDate: nil, processStart: start, liveBundleID: "com.google.Chrome"))
        XCTAssertFalse(isSame(launchDate: nil, processStart: start, liveBundleID: "com.example.other"))
        XCTAssertFalse(isSame(launchDate: nil, processStart: start, liveBundleID: nil))
        XCTAssertFalse(isSame(launchDate: nil, processStart: start, reportedBundleID: nil, liveBundleID: nil))
    }

    func testProcessStartDateReadsTheKernel() throws {
        let own = try XCTUnwrap(processStartDate(getpid()))
        XCTAssertLessThan(own, Date())
        XCTAssertNil(processStartDate(-1))
    }

    func testDockApplicationReadsBothPlistFlagSpellings() {
        XCTAssertTrue(isDockApplication(info: [:]))
        XCTAssertTrue(isDockApplication(info: ["LSUIElement": false]))
        XCTAssertFalse(isDockApplication(info: ["LSUIElement": true]))
        XCTAssertFalse(isDockApplication(info: ["LSUIElement": "1"]))
        XCTAssertFalse(isDockApplication(info: ["LSBackgroundOnly": "YES"]))
    }
}
