import Foundation

public enum ServerDiscovery {
    /// LM Studio's `/api/v0/models` is the whole catalog with verbose per-model
    /// metadata; 1 MiB would truncate large libraries into a permanently
    /// undiagnosable parse failure. Detection and the adapter share the cap.
    private static let lmStudioCatalogBytes = 16_777_216

    /// Identifies the server the way modelswitch's `DetectKind` does: health
    /// payload, then the status tables, then each engine's content signature,
    /// then port hints.
    public static func detectKind(
        base: String,
        token: String,
        timeout: TimeInterval = 4,
        session: URLSession? = nil
    ) async -> ServerKind {
        await detectKindDetailed(base: base, token: token, timeout: timeout, session: session).kind
    }

    /// `usedPortHint` marks a kind guessed from the port alone after every
    /// content probe failed. Guesses apply for the current refresh but are not
    /// cached (see `servers(from:)`), so a wrong guess over a generic dev port
    /// is re-probed next refresh instead of sticking until the provider is
    /// edited.
    public static func detectKindDetailed(
        base: String,
        token: String,
        timeout: TimeInterval = 4,
        session: URLSession? = nil
    ) async -> (kind: ServerKind, usedPortHint: Bool) {
        let client = HTTPClient(
            base: base, token: token, session: session,
            maxResponseBytes: Self.lmStudioCatalogBytes
        )

        if let response = try? await client.get("/health", timeout: timeout),
           let root = response.object,
           root["engine_pool"] != nil || root["default_model"] != nil {
            return (.omlx, false)
        }

        if let response = try? await client.get("/v1/models/status", timeout: timeout),
           response.status == 200,
           response.object?["models"] != nil {
            return (.omlx, false)
        }

        if let response = try? await client.get("/v1/status", timeout: timeout),
           response.status == 200,
           response.object?["service"]?.stringValue == "strata" {
            return (.strata, false)
        }

        if let response = try? await client.get("/api/v0/models", timeout: timeout),
           response.status == 200,
           response.object?["object"]?.stringValue == "list",
           let rows = response.object?["data"]?.arrayValues,
           rows.isEmpty || rows.first?["state"]?.stringValue != nil {
            return (.lmstudio, false)
        }

        if let response = try? await client.get("/v1/models", timeout: timeout),
           response.status == 200,
           let rows = response.object?["data"]?.arrayValues,
           rows.contains(where: { $0["owned_by"]?.stringValue == "sushi" }) {
            return (.sushi, false)
        }

        if let url = URL(string: base), let port = url.port {
            switch port {
            case 12345: return (.sushi, true)
            case 4200: return (.omlx, true)
            case 1234: return (.lmstudio, true)
            case 8080: return (.strata, true)
            default: break
            }
        }

        return (.unknown, false)
    }

    public static func parseHealth(_ response: HTTPResponse) -> ServerHealth {
        var health = ServerHealth(up: response.status == 200 || response.status == 503)
        guard let root = response.object else { return health }
        health.up = health.up || root["status"] != nil
        return health
    }

    public static func makeAPI(base: String, token: String, kind: ServerKind) -> any ModelServerAPI {
        let client = HTTPClient(
            base: base, token: token,
            maxResponseBytes: kind == .lmstudio ? Self.lmStudioCatalogBytes : 1_048_576
        )
        switch kind {
        case .sushi:
            return SushiAPI(client: client)
        case .omlx:
            return OMLXAPI(client: client)
        case .lmstudio:
            return LMStudioAPI(client: client)
        case .strata:
            return StrataAPI(client: client)
        case .unknown:
            return UnreachableAPI(base: client.base, reason: "Cannot identify the server at \(client.base) — expected sushi, oMLX, LM Studio, or Strata; check the base URL and API key.")
        }
    }

    /// Builds one InferenceServer per configured provider, reusing a module
    /// kind only while that provider keeps the same base URL.
    public static func servers(
        from config: ModelSwitchConfig,
        cachedKinds: [String: ServerKind] = [:],
        session: URLSession? = nil
    ) async -> (servers: [InferenceServer], kinds: [String: ServerKind]) {
        var kinds = cachedKinds
        var servers: [InferenceServer] = []

        for provider in config.sortedProviders {
            let kind: ServerKind
            if let cached = kinds[provider.id] {
                kind = cached
            } else {
                let detail = await detectKindDetailed(
                    base: provider.normalizedBaseURL,
                    token: provider.apiKey,
                    session: session
                )
                kind = detail.kind
                if kind != .unknown && !detail.usedPortHint {
                    kinds[provider.id] = kind
                }
            }

            servers.append(InferenceServer(
                provider: provider,
                kind: kind,
                api: makeAPI(
                    base: provider.normalizedBaseURL,
                    token: provider.apiKey,
                    kind: kind
                )
            ))
        }

        return (servers: servers, kinds: kinds)
    }
}

public struct UnreachableAPI: ModelServerAPI {
    public let base: String
    public let reason: String

    public init(base: String, reason: String) {
        self.base = base
        self.reason = reason
    }

    public func fetchModels() async throws -> [ServerModel] { throw APIError.server(reason) }
    public func load(_ id: String) async throws { throw APIError.server(reason) }
    public func unload(_ id: String) async throws { throw APIError.server(reason) }
    public func health() async throws -> ServerHealth { throw APIError.server(reason) }
}
