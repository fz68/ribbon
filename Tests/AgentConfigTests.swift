import Foundation
import Testing
@testable import RibbonCore

@Suite(.serialized) final class AgentConfigTests {
    init() { _ = TestBootstrap.tempRoot }

    @Test func testAgentConfigRoundTrip() {
        let path = TestTemp.path("agent-roundtrip.json")
        let previous = AgentConfig.configurationPath
        defer { AgentConfig.configurationPath = previous }
        try? FileManager.default.removeItem(atPath: path)
        AgentConfig.configurationPath = path

        #expect(AgentConfig.current().enabled, "the built-in default is enabled")
        #expect(AgentConfig.setEnabled(false), "the write reports success")

        let object = (try? Data(contentsOf: URL(fileURLWithPath: path)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        #expect(object?["enabled"] as? Bool == false, "the file holds enabled:false")

        AgentConfig.invalidate()
        #expect(AgentConfig.current().enabled == false, "the file round-trips")

        #expect(AgentConfig.setEnabled(true), "re-enabling writes")
        AgentConfig.invalidate()
        #expect(AgentConfig.current().enabled, "re-enabling round-trips")
    }

    @Test func testMalformedAgentConfigFallsBackToEnabled() {
        let path = TestTemp.path("agent-malformed.json")
        let previous = AgentConfig.configurationPath
        defer { AgentConfig.configurationPath = previous }
        try? Data("not json".utf8).write(to: URL(fileURLWithPath: path))
        AgentConfig.configurationPath = path

        #expect(AgentConfig.current().enabled, "a malformed file uses the default")
        #expect(AgentConfig.current().herdrEnabled, "the herdr switch also defaults to on")
        let after = try? String(contentsOfFile: path, encoding: .utf8)
        #expect(after == "not json", "the malformed file is left for hand repair")
    }

    @Test func testLegacyFileWithoutHerdrKeyDefaultsToEnabled() {
        let path = TestTemp.path("agent-legacy.json")
        let previous = AgentConfig.configurationPath
        defer { AgentConfig.configurationPath = previous }
        let legacy = #"{"enabled":false}"#
        try? Data(legacy.utf8).write(to: URL(fileURLWithPath: path))
        AgentConfig.configurationPath = path

        #expect(AgentConfig.current().enabled == false, "the legacy chip switch still decodes")
        #expect(AgentConfig.isHerdrEnabled, "a missing herdrEnabled key reads as true")
    }

    @Test func testHerdrConfigRoundTripsIndependentlyFromTheChipSwitch() {
        let path = TestTemp.path("agent-herdr-roundtrip.json")
        let previous = AgentConfig.configurationPath
        defer { AgentConfig.configurationPath = previous }
        try? FileManager.default.removeItem(atPath: path)
        AgentConfig.configurationPath = path

        #expect(AgentConfig.setHerdrEnabled(false), "disabling herdr writes")
        AgentConfig.invalidate()
        #expect(AgentConfig.isHerdrEnabled == false, "the herdr switch round-trips")
        #expect(AgentConfig.isEnabled, "the chip switch is untouched")

        #expect(AgentConfig.setEnabled(false), "disabling the chip writes")
        AgentConfig.invalidate()
        #expect(AgentConfig.isEnabled == false, "the chip switch round-trips")
        #expect(AgentConfig.isHerdrEnabled == false,
                "toggling the chip must not reset the herdr switch")

        let object = (try? Data(contentsOf: URL(fileURLWithPath: path)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        #expect(object?["enabled"] as? Bool == false, "the file holds the chip switch")
        #expect(object?["herdrEnabled"] as? Bool == false, "and the herdr switch")
    }
}
