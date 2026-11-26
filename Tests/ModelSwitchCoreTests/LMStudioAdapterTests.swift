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

    func testDetectKindPortHint() async {
        MockTransport.shared.set { _ in (404, Data()) }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:1234", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .lmstudio)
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
