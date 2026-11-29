import Foundation

/// LM Studio (port 1234 by convention): the v0 REST API lists the whole
/// catalog with per-model `state`, and loads/unloads per model. The docs now
/// lead with a v1 REST API; v0 ships alongside it and is what we speak until
/// v1 shapes can be field-verified.
public struct LMStudioAPI: ModelServerAPI {
    public let client: HTTPClient
    public let base: String

    public init(client: HTTPClient) {
        self.client = client
        self.base = client.base
    }

    public func fetchModels() async throws -> [ServerModel] {
        let response = try await client.get("/api/v0/models", timeout: 15)
        guard response.status == 200 else {
            throw APIError.from(status: response.status, data: response.body)
        }
        if response.truncated {
            throw APIError.decoding("LM Studio /api/v0/models response was truncated at the client size cap — this library is too large to list")
        }
        guard let rows = response.object?["data"]?.arrayValues else {
            throw APIError.decoding("LM Studio /api/v0/models response has no data array")
        }

        var models: [ServerModel] = []
        for row in rows {
            guard let id = row["id"]?.stringValue, !id.isEmpty else { continue }
            // Only chat models are switchable for Claude Code; embedding and
            // other types would be dead picks.
            if let type = row["type"]?.stringValue, type != "llm" { continue }
            let state = Self.state(from: row["state"]?.stringValue)
            var context = row["loaded_context_length"]?.intValue.map(Int.init)
            if context == nil {
                context = row["max_context_length"]?.intValue.map(Int.init)
            }
            models.append(ServerModel(
                id: id,
                loaded: state == .ready,
                state: state,
                sizeBytes: row["size"]?.intValue,
                contextLength: context
            ))
        }
        return models
    }

    public func load(_ id: String) async throws {
        let response = try await client.post(
            "/api/v0/models/\(PathSegment.encode(id))/load",
            json: .object([]),
            timeout: 1800
        )
        guard response.status == 200 else {
            throw APIError.from(status: response.status, data: response.body)
        }
    }

    public func unload(_ id: String) async throws {
        let response = try await client.post(
            "/api/v0/models/\(PathSegment.encode(id))/unload",
            json: .object([]),
            timeout: 1800
        )
        switch response.status {
        case 200, 202:
            return
        case 404:
            throw APIError.http(status: 404, message: "not loaded")
        default:
            throw APIError.from(status: response.status, data: response.body)
        }
    }

    public func health() async throws -> ServerHealth {
        let response = try await client.get("/api/v0/models", timeout: 8)
        return ServerHealth(up: response.status == 200)
    }

    /// Anything we do not recognize stays `.loading`, never `.unknown`: the
    /// engine's unload fast-path reports "already unloaded" for rows that are
    /// neither loaded nor loading, so defaulting a transitional state to
    /// unknown would claim a RAM-freeing success that never happened.
    static func state(from raw: String?) -> ModelState {
        switch raw?.lowercased() {
        case "loaded": return .ready
        case "not-loaded": return .unloaded
        default: return .loading
        }
    }
}
