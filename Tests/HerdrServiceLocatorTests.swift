import Foundation
import Testing
import os
@testable import RibbonCore

/// Thread-safe record of what a locator reported.
private final class LocatorRecorder: Sendable {
    private struct State: Sendable {
        /// One entry per report: true for an appearance.
        var events: [Bool] = []
        var urls: [URL] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func appeared(_ url: URL) {
        state.withLock { state in
            state.events.append(true)
            state.urls.append(url)
        }
    }

    func disappeared() {
        state.withLock { $0.events.append(false) }
    }

    var events: [Bool] { state.withLock { $0.events } }
    var urls: [URL] { state.withLock { $0.urls } }
    var lastIsPresent: Bool? { events.last }
    var appearances: Int { events.filter { $0 }.count }
    var disappearances: Int { events.filter { !$0 }.count }
}

/// Creates a private directory for one locator test, so no other suite's file
/// writes can look like a socket appearing.
private func makeDirectory() throws -> String {
    let path = TestTemp.path("herdr-locator-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return path
}

@Suite final class HerdrServiceLocatorTests {
    init() { _ = TestBootstrap.tempRoot }

    @Test func testFindsASocketCreatedUnderAMissingDirectory() throws {
        // herdr's config directory may not exist yet when ribbon launches, so
        // the locator starts on the nearest existing ancestor.
        let base = try makeDirectory()
        let directory = base + "/herdr"
        let path = directory + "/herdr.sock"

        let recorder = LocatorRecorder()
        let locator = HerdrServiceLocator(socketPath: URL(fileURLWithPath: path),
                                          onAppear: { recorder.appeared($0) },
                                          onDisappear: { recorder.disappeared() })
        defer { locator.stop() }
        locator.start()

        #expect(waitUntil { recorder.events.count >= 1 }, "start reports the state it finds")
        #expect(recorder.lastIsPresent == false, "there is no socket yet")

        try FileManager.default.createDirectory(atPath: directory,
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data())

        #expect(waitUntil { recorder.lastIsPresent == true },
                "the ancestor watch promotes to the real directory and reports the socket")
        #expect(recorder.appearances == 1, "one transition, not one report per event")
        #expect(recorder.urls.last?.path == path, "the reported url is the watched socket")

        // A rewrite is not an appearance: the dedupe is on existence, not events.
        try Data("touched".utf8).write(to: URL(fileURLWithPath: path))
        usleep(200_000)
        #expect(recorder.appearances == 1, "a rewrite does not report a second appearance")

        try FileManager.default.removeItem(atPath: path)
        #expect(waitUntil { recorder.lastIsPresent == false },
                "a removed socket is reported")
        #expect(recorder.disappearances == 2,
                "the initial miss plus the removal, and nothing in between")

        FileManager.default.createFile(atPath: path, contents: Data())
        #expect(waitUntil { recorder.lastIsPresent == true },
                "a socket recreated after a removal is reported again")
        #expect(recorder.appearances == 2, "the second appearance is a fresh transition")
    }

    @Test func testStartWithAnExistingSocketReportsOnce() throws {
        let directory = try makeDirectory()
        let path = directory + "/herdr.sock"
        FileManager.default.createFile(atPath: path, contents: Data())

        let recorder = LocatorRecorder()
        let locator = HerdrServiceLocator(socketPath: URL(fileURLWithPath: path),
                                          onAppear: { recorder.appeared($0) },
                                          onDisappear: { recorder.disappeared() })
        defer { locator.stop() }
        locator.start()

        #expect(waitUntil { recorder.lastIsPresent == true }, "the existing socket is reported")
        // Two sources (file and directory) may both fire for one socket; the
        // caller must still see exactly one appearance.
        usleep(250_000)
        #expect(recorder.appearances == 1, "start with a present socket reports once")
        #expect(recorder.disappearances == 0, "a present socket never reports a miss")
    }

    @Test func testStopEndsTheReporting() throws {
        let directory = try makeDirectory()
        let path = directory + "/herdr.sock"
        FileManager.default.createFile(atPath: path, contents: Data())

        let recorder = LocatorRecorder()
        let locator = HerdrServiceLocator(socketPath: URL(fileURLWithPath: path),
                                          onAppear: { recorder.appeared($0) },
                                          onDisappear: { recorder.disappeared() })
        locator.start()
        #expect(waitUntil { recorder.lastIsPresent == true }, "the socket is reported first")

        locator.stop()
        try FileManager.default.removeItem(atPath: path)
        usleep(300_000)
        #expect(recorder.appearances == 1, "no appearance after stop")
        #expect(recorder.disappearances == 0, "no miss after stop")
    }
}
