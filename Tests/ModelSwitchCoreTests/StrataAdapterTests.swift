import Foundation
import XCTest
@testable import ModelSwitchCore

final class StrataAdapterTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockTransport.shared.reset()
    }

    override func tearDown() {
        MockTransport.shared.reset()
        super.tearDown()
    }

    private func strataClient(handler: @escaping (URLRequest) -> (Int, Data)) -> StrataAPI {
        MockTransport.shared.set(handler)
        return StrataAPI(client: HTTPClient(
            base: "http://test:8080",
            token: "secret",
            session: MockTransport.shared.session
        ))
    }

    private func statusBody(model: String, loaded: Bool, ctx: Int = 131072) -> Data {
        Data(#"{"service":"strata","model":"\#(model)","loaded":\#(loaded),"context":{"native":\#(ctx)}}"#.utf8)
    }

    func testFetchModelsResidentAndCold() async throws {
        let api = strataClient { _ in (200, self.statusBody(model: "qwen-a", loaded: true)) }
        let models = try await api.fetchModels()
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(models[0].id, "qwen-a")
        XCTAssertEqual(models[0].state, .ready)
        XCTAssertEqual(models[0].contextLength, 131_072)

        MockTransport.shared.reset()
        let cold = strataClient { request in
            XCTAssertEqual(request.url?.path, "/v1/status")
            return (200, self.statusBody(model: "qwen-a", loaded: false))
        }
        let rows = try await cold.fetchModels()
        XCTAssertEqual(rows[0].state, .unloaded)
        XCTAssertEqual(rows[0].loaded, false)
        // Review Focus #1: cold Strata must be readable without touching /health.
        XCTAssertEqual(MockTransport.shared.requests.compactMap { $0.url?.path }, ["/v1/status"])
    }

    @MainActor
    func testLoadForeignIdThrowsGuardBeforePOST() async throws {
        let api = strataClient { _ in (200, self.statusBody(model: "strata-model-a", loaded: false)) }
        do {
            try await api.load("other")
            XCTFail("expected guard error")
        } catch let error as APIError {
            XCTAssertTrue(error.message.contains("llama-swap"))
            XCTAssertTrue(error.message.contains("strata-model-a"))
        }
        XCTAssertEqual(MockTransport.shared.requests.compactMap { $0.url?.path }, ["/v1/status"])
    }

    @MainActor
    func testUnloadForeignIdThrowsGuardBeforePOST() async throws {
        let api = strataClient { _ in (200, self.statusBody(model: "strata-model-a", loaded: true)) }
        do {
            try await api.unload("other")
            XCTFail("expected guard error")
        } catch let error as APIError {
            XCTAssertTrue(error.message.contains("llama-swap"))
            XCTAssertTrue(error.message.contains("strata-model-a"))
        }
        XCTAssertEqual(MockTransport.shared.requests.compactMap { $0.url?.path }, ["/v1/status"])
    }

    func testLoadSendsModelAndRejectsBadStatus() async throws {
        let api = strataClient { request in
            if request.url?.path == "/v1/status" {
                return (200, self.statusBody(model: "qwen-a", loaded: false))
            }
            XCTAssertEqual(request.url?.path, "/v1/load")
            let body = try? JSONValue.parse(MockData.body(of: request) ?? Data())
            XCTAssertEqual(body?["model"]?.stringValue, "qwen-a")
            return (200, Data(#"{"status":"loading"}"#.utf8))
        }
        do {
            try await api.load("qwen-a")
            XCTFail("expected status rejection")
        } catch let error as APIError {
            // The "status is" wording only exists on the POST path — the guard
            // would have failed earlier with the llama-swap message.
            XCTAssertTrue(error.message.contains("status is \"loading\""))
        }
    }

    func testUnloadSendsWait180() async throws {
        let api = strataClient { request in
            if request.url?.path == "/v1/status" {
                return (200, self.statusBody(model: "qwen-a", loaded: true))
            }
            XCTAssertEqual(request.url?.path, "/v1/unload")
            XCTAssertEqual(request.url?.query?.contains("wait=180"), true)
            return (200, Data(#"{"status":"unloaded"}"#.utf8))
        }
        try await api.unload("qwen-a")
    }

    @MainActor
    func testUnload404MapsToNotLoaded() async throws {
        let api = strataClient { request in
            if request.url?.path == "/v1/status" {
                return (200, self.statusBody(model: "qwen-a", loaded: true))
            }
            return (404, Data(#"{"error":{"message":"model not found"}}"#.utf8))
        }
        do {
            try await api.unload("qwen-a")
            XCTFail("expected error")
        } catch let error as APIError {
            XCTAssertTrue(SwitchEngine.isAlreadyUnloaded(error))
        }
    }

    func testUnauthorizedSurfacesAsAuthError() async throws {
        let api = strataClient { _ in (401, Data(#"{"error":{"message":"missing or wrong API key"}}"#.utf8)) }
        do {
            _ = try await api.fetchModels()
            XCTFail("expected error")
        } catch let error as APIError {
            XCTAssertTrue(error.isAuth)
        }
    }

    func testResolveHintNamesResidentModel() async throws {
        let api = strataClient { _ in (200, self.statusBody(model: "strata-qwen", loaded: false)) }
        let hint = await api.resolveHint()
        XCTAssertTrue(hint?.contains("strata-qwen") == true, hint ?? "nil")
        XCTAssertTrue(hint?.contains("llama-swap") == true, hint ?? "nil")

        MockTransport.shared.reset()
        let down = strataClient { _ in (500, Data()) }
        let noHint = await down.resolveHint()
        XCTAssertNil(noHint)
    }

    func testDetectKindFindsStrataEvenWhenCold() async {
        MockTransport.shared.set { request in
            switch request.url?.path {
            case "/v1/status": (200, self.statusBody(model: "m", loaded: false))
            case "/v1/models": (200, Data(#"{"object":"list","data":[]}"#.utf8))
            default: (404, Data())
            }
        }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:9999", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .strata)
    }

    func testDetectKindPortHintStrata() async {
        MockTransport.shared.set { _ in (404, Data()) }
        let kind = await ServerDiscovery.detectKind(
            base: "http://test:8080", token: "", session: MockTransport.shared.session
        )
        XCTAssertEqual(kind, .strata)
    }
}
