import Foundation

/// Strata (port 8080 by convention): one server instance serves exactly one
/// model, chosen by the config it was launched with. `/v1/status` answers even
/// while cold and names that model; `/health` does NOT answer until a model is
/// loaded, and `/v1/models` is empty when nothing is resident — so `/v1/status`
/// is the only source we read rows from. Load/unload go through the JSON
/// `/v1/load` / `/v1/unload` endpoints with the id in the body.
public struct StrataAPI: ModelServerAPI {
    public let client: HTTPClient
    public let base: String

    public init(client: HTTPClient) {
        self.client = client
        self.base = client.base
    }

    public func fetchModels() async throws -> [ServerModel] {
        let response = try await client.get("/v1/status", timeout: 15)
        guard response.status == 200 else {
            throw APIError.from(status: response.status, data: response.body)
        }
        guard let root = response.object,
              root["service"]?.stringValue == "strata",
              let id = root["model"]?.stringValue, !id.isEmpty else {
            throw APIError.decoding("not a Strata server")
        }
        let loaded = root["loaded"]?.boolValue ?? false
        return [ServerModel(
            id: id,
            loaded: loaded,
            state: loaded ? .ready : .unloaded,
            contextLength: root["context"]?["native"]?.intValue.map(Int.init)
        )]
    }

    public func load(_ id: String) async throws {
        try await Self.residentGuard(fetchModels: fetchModels, id: id)
        let response = try await client.post(
            "/v1/load",
            json: .object([JSONPair(key: "model", value: .string(id))]),
            timeout: 1800
        )
        guard response.status == 200 else {
            throw APIError.from(status: response.status, data: response.body)
        }
        let status = response.object?["status"]?.stringValue ?? "unknown"
        if status != "loaded" {
            throw APIError.server("load answered \(id) but status is \"\(status)\"")
        }
    }

    public func unload(_ id: String) async throws {
        try await Self.residentGuard(fetchModels: fetchModels, id: id)
        let response = try await client.post(
            "/v1/unload?wait=180",
            json: .object([JSONPair(key: "model", value: .string(id))]),
            timeout: 1800
        )
        guard response.status == 200 else {
            if response.status == 404 {
                throw APIError.http(status: 404, message: "not loaded")
            }
            throw APIError.from(status: response.status, data: response.body)
        }
    }

    public func health() async throws -> ServerHealth {
        let response = try await client.get("/v1/status", timeout: 8)
        return ServerHealth(up: response.status == 200)
    }

    public func resolveHint() async -> String? {
        guard let row = try? await fetchModels().first else { return nil }
        return Self.guardMessage(resident: row.id)
    }

    static func guardMessage(resident: String) -> String {
        "Strata serves only the model it was launched with (\(resident)). Switch models in Strata's app or Terminal, or put Strata behind llama-swap."
    }

    /// Refuses a mutation for a model this instance cannot serve before any
    /// POST happens; the resident id comes from the same status row the UI
    /// shows, so a race just falls through to the server's own 404.
    private static func residentGuard(
        fetchModels: () async throws -> [ServerModel],
        id: String
    ) async throws {
        let rows = try await fetchModels()
        if !rows.contains(where: { $0.id == id }) {
            throw APIError.server(guardMessage(resident: rows.first?.id ?? "unknown"))
        }
    }
}
