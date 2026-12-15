import Foundation
import XCTest
@testable import ModelSwitchCore

final class LMStudioAdapterTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockTransport.shared.reset()
    }

    override func tearDown() {
        MockTransport.shared.reset()
        super.tearDown()
    }

    private func lmstudioClient(handler: @escaping (URLRequest) -> (Int, Data)) -> LMStudioAPI {
        MockTransport.shared.set(handler)
        return LMStudioAPI(client: HTTPClient(
            base: "http://test:1234",
            token: "secret",
            session: MockTransport.shared.session
        ))
    }

    func testFetchModelsFiltersNonLLMAndMapsStates() async throws {
        let body = Data(#"""
        {"object":"list","data":[
          {"id":"a/loaded-llm","type":"llm","state":"loaded","max_context_length":131072,"loaded_context_length":8192},
          {"id":"b/idle-llm","type":"llm","state":"not-loaded","max_context_length":131072},
          {"id":"c/embed","type":"embedding","state":"loaded"},
          {"type":"llm","state":"loaded"}
        ]}
        """#.utf8)
        let api = lmstudioClient { request in
            XCTAssertEqual(request.url?.path, "/api/v0/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
            return (200, body)
        }

        let models = try await api.fetchModels()
        XCTAssertEqual(models.map(\.id), ["a/loaded-llm", "b/idle-llm"])
        XCTAssertEqual(models[0].state, .ready)
        XCTAssertEqual(models[0].loaded, true)
        XCTAssertEqual(models[0].contextLength, 8192)
        XCTAssertEqual(models[1].state, .unloaded)
        XCTAssertEqual(models[1].loaded, false)
        XCTAssertEqual(models[1].contextLength, 131_072)
    }

    func testLoadEscapesSlashIDAndSendsJSON() async throws {
        let api = lmstudioClient { request in
            XCTAssertEqual(request.url?.path(percentEncoded: true), "/api/v0/models/bm%2Fmodel-x/load")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
            let body = try? JSONValue.parse(MockData.body(of: request) ?? Data())
            XCTAssertEqual(body?.objectPairs?.count, 0)
            return (200, Data("{}".utf8))
        }
        try await api.load("bm/model-x")
    }

    @MainActor
    func testUnload404MapsToNotLoaded() async throws {
        let api = lmstudioClient { request in
            XCTAssertEqual(request.url?.path(percentEncoded: true), "/api/v0/models/bm%2Fmodel-x/unload")
            return (404, Data(#"{"message":"model not found"}"#.utf8))
        }
        do {
            try await api.unload("bm/model-x")
            XCTFail("expected error")
        } catch let error as APIError {
            XCTAssertTrue(SwitchEngine.isAlreadyUnloaded(error))
        }
    }

    func testUnauthorizedSurfacesAsAuthError() async throws {
        let api = lmstudioClient { _ in
            (401, Data(#"{"message":"bad key"}"#.utf8))
        }
        do {
            _ = try await api.fetchModels()
            XCTFail("expected error")
        } catch let error as APIError {
            XCTAssertTrue(error.isAuth)
        }
    }

    func testUnrecognizedStateDefaultsToLoadingNotUnloaded() {
        // A transitional/unknown state must never read as "unloaded" — the
        // engine's unload fast-path treats anything that is not loaded AND not
        // loading as already evicted, so the safe default is .loading.
        XCTAssertEqual(LMStudioAPI.state(from: "loading"), .loading)
        XCTAssertEqual(LMStudioAPI.state(from: "in-progress"), .loading)
        XCTAssertEqual(LMStudioAPI.state(from: "queued"), .loading)
        XCTAssertEqual(LMStudioAPI.state(from: nil), .loading)
        XCTAssertEqual(LMStudioAPI.state(from: "loaded"), .ready)
        XCTAssertEqual(LMStudioAPI.state(from: "not-loaded"), .unloaded)
    }

    func testLargeCatalogParses() async throws {
        // ~40 models with filler metadata ≈ 1.6 MiB — past the old global cap.
        var rows: [String] = []
        let filler = String(repeating: "x", count: 40_000)
        for i in 0..<40 {
            rows.append(#"{"id":"pub/model-\#(i)","type":"llm","state":"not-loaded","max_context_length":8192,"notes":"\#(filler)"}"#)
        }
        let body = Data(#"{"object":"list","data":[\#(rows.joined(separator: ","))]}"#.utf8)
        XCTAssertGreaterThan(body.count, 1_500_000)
        let api = LMStudioAPI(client: HTTPClient(
            base: "http://test:1234", token: "",
            session: MockTransport.shared.session, maxResponseBytes: 16_777_216
        ))
        MockTransport.shared.set { _ in (200, body) }
        let models = try await api.fetchModels()
        XCTAssertEqual(models.count, 40)
    }

    func testTruncatedCatalogNamesTruncation() async throws {
        let api = lmstudioClientTruncated()
        do {
            _ = try await api.fetchModels()
            XCTFail("expected truncation error")
        } catch let error as APIError {
            XCTAssertTrue(error.message.lowercased().contains("truncated"), error.message)
        }
    }

    private func lmstudioClientTruncated() -> LMStudioAPI {
        let filler = String(repeating: "y", count: 5_000)
        let body = Data(#"{"object":"list","data":[{"id":"a","type":"llm","state":"not-loaded","notes":"\#(filler)"}]}"#.utf8)
        MockTransport.shared.set { _ in (200, body) }
        return LMStudioAPI(client: HTTPClient(
            base: "http://test:1234", token: "secret",
            session: MockTransport.shared.session, maxResponseBytes: 1000
        ))
    }

    func testDetectKindFindsLMStudio() async {
        let list = Data(#"{"object":"list","data":[{"id":"x","type":"llm","state":"not-loaded"}]}"#.utf8)
        MockTransport.shared.set { request in
            request.url?.path == "/api/v0/models" ? (200, list) : (404, Data())
        }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:9999", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .lmstudio)
    }

    func testDetectKindFindsLargeLMStudioCatalog() async {
        let filler = String(repeating: "x", count: 40_000)
        let rows = (0..<40).map { i in
            #"{"id":"pub/model-\#(i)","type":"llm","state":"not-loaded","notes":"\#(filler)"}"#
        }
        let body = Data(#"{"object":"list","data":[\#(rows.joined(separator: ","))]}"#.utf8)
        XCTAssertGreaterThan(body.count, 1_048_576)
        MockTransport.shared.set { request in
            request.url?.path == "/api/v0/models" ? (200, body) : (404, Data())
        }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:9999", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .lmstudio)
    }

    func testDetectKindFindsEmptyLMStudioCatalog() async {
        let empty = Data(#"{"object":"list","data":[]}"#.utf8)
        MockTransport.shared.set { request in
            request.url?.path == "/api/v0/models" ? (200, empty) : (404, Data())
        }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:9999", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .lmstudio)
    }

    func testDetectKindPortHint() async {
        MockTransport.shared.set { _ in (404, Data()) }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:1234", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .lmstudio)
    }

    func testPortHintOnlyDetectionIsNotCachedButContentIs() async throws {
        let provider = TestConfig.provider(id: "p8080", name: "guess", baseURL: "http://test:8080", apiKey: "")
        let config = TestConfig.config(provider: provider)

        MockTransport.shared.reset()
        MockTransport.shared.set { _ in (404, Data()) }
        let hinted = await ServerDiscovery.servers(from: config, session: MockTransport.shared.session)
        XCTAssertEqual(hinted.servers.first?.kind, .strata)
        XCTAssertNil(hinted.kinds["p8080"], "port-hint guesses must be re-probed next refresh")

        MockTransport.shared.reset()
        let status = Data(#"{"service":"strata","model":"m","loaded":false}"#.utf8)
        MockTransport.shared.set { request in
            request.url?.path == "/v1/status" ? (200, status) : (404, Data())
        }
        let found = await ServerDiscovery.servers(from: config, session: MockTransport.shared.session)
        XCTAssertEqual(found.servers.first?.kind, .strata)
        XCTAssertEqual(found.kinds["p8080"], .strata, "content-detected kinds stay cached")
    }

    func testDetectKindIgnoresAuthFailure() async {
        MockTransport.shared.set { request in
            request.url?.path == "/api/v0/models"
                ? (401, Data(#"{"message":"bad key"}"#.utf8))
                : (404, Data())
        }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:9999", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .unknown)
    }
}
