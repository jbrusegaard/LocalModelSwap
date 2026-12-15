import Foundation
import XCTest
@testable import ModelSwitchCore

final class FixturesTests: XCTestCase {
    private func strataSetup() throws -> (TempClaudeDir, InferenceServer, ProviderConfiguration) {
        let config = Fixtures.makeConfig()
        guard let server = Fixtures.makeServers(config: config).first(where: { $0.kind == .strata }),
              let provider = config.provider(id: "fixture-strata") else {
            throw APIError.server("fixture strata provider missing")
        }
        let dir = try TempClaudeDir()
        try dir.writeSettings(TestConfig.settings(provider: provider, model: "placeholder-model"))
        return (dir, server, provider)
    }

    func testMakeServersCoversAllFourKinds() {
        let servers = Fixtures.makeServers(config: Fixtures.makeConfig())
        XCTAssertEqual(Set(servers.map(\.kind)), Set([ServerKind.sushi, .omlx, .strata, .lmstudio]))
        XCTAssertEqual(servers.count, 4)
        XCTAssertFalse(servers.contains { $0.api is UnreachableAPI })
    }

    func testLMStudioFixtureHidesEmbeddingModels() async throws {
        let config = Fixtures.makeConfig()
        let server = Fixtures.makeServers(config: config).first { $0.kind == .lmstudio }!
        let rows = try await server.api.fetchModels()
        XCTAssertEqual(Set(rows.map(\.id)), [Fixtures.lmstudioLoadedModelID, Fixtures.lmstudioIdleModelID])
        XCTAssertEqual(rows.first { $0.id == Fixtures.lmstudioLoadedModelID }?.state, .ready)
        XCTAssertEqual(rows.first { $0.id == Fixtures.lmstudioIdleModelID }?.state, .unloaded)
    }

    @MainActor
    func testLMStudioFixtureSwitchUnloadsOthersThenLoads() async throws {
        let config = Fixtures.makeConfig()
        guard let server = Fixtures.makeServers(config: config).first(where: { $0.kind == .lmstudio }),
              let provider = config.provider(id: "fixture-lmstudio") else {
            throw APIError.server("fixture lmstudio provider missing")
        }
        let dir = try TempClaudeDir()
        defer { dir.remove() }
        try dir.writeSettings(TestConfig.settings(provider: provider, model: "placeholder-model"))
        let request = SwitchRequest(
            server: server,
            modelID: Fixtures.lmstudioIdleModelID,
            options: SwitchOptions(
                pollInterval: .milliseconds(20),
                unloadTimeout: .seconds(2),
                loadTimeout: .seconds(5),
                verifyTimeout: .seconds(2)
            ),
            paths: dir.paths
        )
        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .success(let success) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(success.model.id, Fixtures.lmstudioIdleModelID)
        // The engine's unload-others loop must have evicted the loaded model.
        let rows = try await server.api.fetchModels()
        XCTAssertEqual(rows.first { $0.id == Fixtures.lmstudioLoadedModelID }?.state, .unloaded)
        let settings = try JSONValue.parse(try Data(contentsOf: dir.paths.settingsURL))
        XCTAssertEqual(settings["env"]?["ANTHROPIC_MODEL"]?.stringValue, Fixtures.lmstudioIdleModelID)
    }

    @MainActor
    func testStrataFixtureSwitchToForeignModelFailsWithGuard() async throws {
        let (dir, server, _) = try strataSetup()
        defer { dir.remove() }
        let request = SwitchRequest(
            server: server,
            modelID: "someone-elses-model",
            options: SwitchOptions(
                pollInterval: .milliseconds(20),
                unloadTimeout: .seconds(2),
                loadTimeout: .seconds(5),
                verifyTimeout: .seconds(2)
            ),
            paths: dir.paths
        )
        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .failed(let failure) = outcome else {
            return XCTFail("expected failure, got \(outcome)")
        }
        XCTAssertTrue(failure.message.contains("llama-swap"), failure.message)
    }

    @MainActor
    func testStrataFixtureSwitchToResidentModelSucceeds() async throws {
        let (dir, server, provider) = try strataSetup()
        defer { dir.remove() }
        let request = SwitchRequest(
            server: server,
            modelID: Fixtures.strataModelID,
            options: SwitchOptions(
                pollInterval: .milliseconds(20),
                unloadTimeout: .seconds(2),
                loadTimeout: .seconds(5),
                verifyTimeout: .seconds(2)
            ),
            paths: dir.paths
        )
        let outcome = await SwitchEngine().run(request) { _ in }
        guard case .success(let success) = outcome else {
            return XCTFail("expected success, got \(outcome)")
        }
        XCTAssertEqual(success.model.id, Fixtures.strataModelID)
        let settings = try JSONValue.parse(try Data(contentsOf: dir.paths.settingsURL))
        XCTAssertEqual(settings["env"]?["ANTHROPIC_BASE_URL"]?.stringValue, "http://fixture.local:8080")
        XCTAssertEqual(settings["env"]?["ANTHROPIC_MODEL"]?.stringValue, Fixtures.strataModelID)
        XCTAssertEqual(provider.normalizedBaseURL, "http://fixture.local:8080")
    }
}
