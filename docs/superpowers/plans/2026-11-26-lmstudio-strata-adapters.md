# LM Studio + Strata Adapters Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `ModelServerAPI` adapters and auto-detection for LM Studio and Strata so Model Switch can scan, load, unload, and verify against all four local engines.

**Architecture:** Two new adapter structs (`LMStudioAPI`, `StrataAPI`) following `SushiAPI`/`OMLXAPI` exactly, two new `ServerKind` cases wired through `detectKind`/`makeAPI`, and a `resolveHint` extension point on the protocol so Strata's single-model limit surfaces as actionable text in the existing error sheet. Fixtures + mock-HTTP tests carry correctness since neither server is available to the author.

**Tech Stack:** Swift 6 / SwiftPM, Foundation only, XCTest (`make test`).

**Spec:** `docs/superpowers/specs/2026-11-22-lmstudio-strata-adapters-design.md`

## Global Constraints

- macOS 14+, no new dependencies; core target stays Foundation-only (no SwiftUI/AppKit in `ModelSwitchCore`).
- Every `ServerKind` switch is exhaustive — adding a case must update `Models.swift label`, `ServerDiscovery.swift makeAPI`.
- Tests never touch `~/.claude` or `~/.model-switch.json` (temp dirs + `MockTransport` only).
- Run tests with `make test` (it sets `DEVELOPER_DIR` for Xcode's XCTest).
- Commit messages: plain summary + body, **no co-author or attribution trailers**.
- Exact user-facing strings from the spec must be copied verbatim (guard/hint messages below).

## Review Focus

Behaviors no single task's happy-path test covers, each pinned by a test in the owning task:

1. **Cold Strata** — `/health` answers only while loaded and `/v1/models` is empty when nothing is resident; a stopped Strata must still be detected and show its model as `unloaded`, never "unreachable". (Task 3)
2. **LM Studio catalog noise** — `/api/v0/models` lists embedding and other non-chat models; only `type == "llm"` rows may appear as switchable. (Task 2)
3. **Double-unload race** — unloading something the server already evicted must read as "already unloaded", not a failure sheet: LM Studio 404 and Strata 404 both map to a message containing `not loaded`. (Tasks 2, 3)
4. **Model ids that break URLs** — LM Studio ids are `publisher/name` with slashes; path segments must be percent-escaped exactly like oMLX's, or load 404s. (Task 2)
5. **Auth failure vs. wrong engine** — a wrong API key returns 401/403 from either server; detection must fall through to `.unknown` (not misclassify) and adapter calls must surface `.unauthorized` so the UI's auth warning path still fires. (Tasks 2, 3)

---

### Task 1: Shared path-escape helper

**Files:**
- Create: `Sources/ModelSwitchCore/PathSegment.swift`
- Modify: `Sources/ModelSwitchCore/OMLXAdapter.swift:68-73`
- Test: `Tests/ModelSwitchCoreTests/AdapterTests.swift` (append)

**Interfaces:**
- Consumes: nothing new.
- Produces: `enum PathSegment { static func encode(_ id: String) -> String }` (public) — percent-encodes a whole model id as one path segment (unreserved set only, so `/` becomes `%2F`). `OMLXAPI.pathEscaped` forwards to it.

- [ ] **Step 1: Write the failing test** in `AdapterTests.swift`:

```swift
func testPathSegmentEncodeKeepsOneSegment() {
    XCTAssertEqual(PathSegment.encode("beamster/GLM-5.3~2.4bpw"), "beamster%2FGLM-5.3~2.4bpw")
    XCTAssertEqual(PathSegment.encode("qwen 3 space"), "qwen%203%20space")
    XCTAssertEqual(PathSegment.encode("plain-id._-"), "plain-id._-")
}
```

- [ ] **Step 2: Run it, verify it fails to compile** — `make test 2>&1 | tail` expects `cannot find 'PathSegment' in scope`.
- [ ] **Step 3: Implement** `PathSegment.swift` by moving the `CharacterSet` logic out of `OMLXAPI.pathEscaped` (bodies must be identical), then make `OMLXAPI.pathEscaped` a one-line forward to `PathSegment.encode` (keeps existing call sites and any test references working).
- [ ] **Step 4: `make test`** — all tests pass, including the pre-existing oMLX load/unload tests.
- [ ] **Step 5: Commit**

```bash
git add Sources/ModelSwitchCore/PathSegment.swift Sources/ModelSwitchCore/OMLXAdapter.swift Tests/ModelSwitchCoreTests/AdapterTests.swift
git commit -m "refactor: extract shared path-segment escaping from OMLXAPI"
```

---

### Task 2: LM Studio adapter + detection

**Files:**
- Create: `Sources/ModelSwitchCore/LMStudioAPI.swift`
- Create: `Tests/ModelSwitchCoreTests/LMStudioAdapterTests.swift`
- Modify: `Sources/ModelSwitchCore/Models.swift` (`ServerKind`)
- Modify: `Sources/ModelSwitchCore/ServerDiscovery.swift` (`detectKind`, `makeAPI`)

**Interfaces:**
- Consumes: `HTTPClient`, `PathSegment.encode`, `APIError`, `ServerModel/ModelState` (existing signatures).
- Produces: `public struct LMStudioAPI: ModelServerAPI` with `init(client: HTTPClient)`; `ServerKind.lmstudio` (label `"LM Studio"`); detection returns `.lmstudio`.

**API facts (from spec, verified 2026-11-22):** `GET /api/v0/models` → `{"object":"list","data":[{id, type, state, max_context_length, loaded_context_length?}]}`; `state` ∈ `loaded|not-loaded|starting|in-progress`. `POST /api/v0/models/{escaped-id}/load` and `/unload`, JSON body `{}`, load blocks until loaded.

`LMStudioAPI` behavior:
- `fetchModels`: GET `/api/v0/models` (timeout 15). Require 200 (else `APIError.from`) and a `data` array (else `.decoding("LM Studio /api/v0/models response has no data array")`). Skip rows without non-empty `id`; skip rows where `type` exists and `type != "llm"`. Map state: `loaded→.ready`, `not-loaded→.unloaded`, `starting`/`in-progress→.loading`, else `.unknown`; `loaded = (state == .ready)`; `contextLength = loaded_context_length ?? max_context_length` (ints); `sizeBytes = row["size"]?.intValue`.
- `load(_:)`: POST `/api/v0/models/\(PathSegment.encode(id))/load`, `json: .object([])`, timeout 1800; 200 ok, else `APIError.from`.
- `unload(_:)`: same path `/unload`; 200 and 202 ok; **404 → `APIError.http(status: 404, message: "not loaded")`** (feeds `isAlreadyUnloaded`); else `APIError.from`.
- `health()`: GET `/api/v0/models` timeout 8; `ServerHealth(up: status == 200)`.

`ServerKind`: add `case lmstudio` (after `.omlx`) and `label` → `"LM Studio"`.
`detectKind`: after the two oMLX probes and **before** the sushi `owned_by` probe, add: GET `/api/v0/models` (timeout 4) — if `status == 200`, root `["object"] == "list"`, and the first row of `data.arrayValues` (non-empty) has a non-nil `state` string → return `.lmstudio`. In the port-hint block add `if port == 1234 { return .lmstudio }`.
`makeAPI`: `case .lmstudio: return LMStudioAPI(client: client)`.

- [ ] **Step 1: Write failing tests** in `LMStudioAdapterTests.swift` (same file setup idiom as `AdapterTests`: `MockTransport.shared.reset()` in setUp/tearDown; private `lmstudioClient(handler:) -> LMStudioAPI` built with `HTTPClient(base: "http://test:1234", token: "secret", session: MockTransport.shared.session)`):
  - `testFetchModelsFiltersNonLLMAndMapsStates` — body with four rows: llm loaded (with `loaded_context_length: 8192`), llm not-loaded (`max_context_length: 131072`), `type: "embedding"` loaded, and a row with no id; assert two rows returned, ids in order, states `.ready`/`.unloaded`, context `8192`/`131072` (proves Review Focus #2).
  - `testLoadEscapesSlashIDAndSendsJSON` — assert `request.url?.path == "/api/v0/models/bm%2Fmodel-x/load"` (via `(request.url?.path ?? "").removingPercentEncoding` NOT used — compare the raw path so `%2F` must be literal), method POST, `Authorization == "Bearer secret"`, body parses to `{}`; return `(200, Data("{}".utf8))`.
  - `testUnload404MapsToNotLoaded` — return `(404, Data(#"{"message":"model not found"}"#.utf8))`; assert `SwitchEngine.isAlreadyUnloaded(error)` is true (proves Review Focus #3).
  - `testUnauthorizedSurfacesAsAuthError` — return `(401, Data(#"{"message":"bad key"}"#.utf8))` from fetchModels; assert `(error as? APIError)?.isAuth == true` (proves Review Focus #5).
  - `testDetectKindFindsLMStudio` — handler answering `/api/v0/models` with a list whose first row has `state`, 404 elsewhere; `ServerDiscovery.detectKind(base: "http://test:9999", token: "", session: MockTransport.shared.session)` == `.lmstudio`.
  - `testDetectKindPortHint` — every probe 404 except nothing (all 404), base `http://test:1234` → `.lmstudio`.
  - `testDetectKindIgnoresAuthFailure` — `/api/v0/models` returns 401 (probe uses `try?` so it must not match), base port 9999 → `.unknown` (proves Review Focus #5 at detection level).
- [ ] **Step 2: Run `make test`** — new file fails to compile (`cannot find 'LMStudioAPI'`).
- [ ] **Step 3: Implement** `LMStudioAPI.swift` + the three `ServerKind`/`detectKind`/`makeAPI` edits per the behavior spec above.
- [ ] **Step 4: `make test`** — all green (new + pre-existing).
- [ ] **Step 5: Commit**

```bash
git add Sources/ModelSwitchCore/LMStudioAPI.swift Sources/ModelSwitchCore/Models.swift Sources/ModelSwitchCore/ServerDiscovery.swift Tests/ModelSwitchCoreTests/LMStudioAdapterTests.swift
git commit -m "feat: LM Studio adapter with catalog scan and per-model load/unload"
```

---

### Task 3: Strata adapter + detection

**Files:**
- Create: `Sources/ModelSwitchCore/StrataAPI.swift`
- Create: `Tests/ModelSwitchCoreTests/StrataAdapterTests.swift`
- Modify: `Sources/ModelSwitchCore/Models.swift` (`ServerKind`)
- Modify: `Sources/ModelSwitchCore/ServerDiscovery.swift` (`detectKind`, `makeAPI`)

**Interfaces:**
- Consumes: `HTTPClient`, `APIError`, `PathSegment` (unused here — Strata takes ids in the body).
- Produces: `public struct StrataAPI: ModelServerAPI` with `init(client:)`; `ServerKind.strata` (label `"Strata"`); `public static func guardMessage(resident: String) -> String` (used by Tasks 3–5 verbatim).

**API facts (verified 2026-11-22 from `terminal/serve/server.py`):** `GET /v1/status` → `{"service":"strata","model":id,"loaded":bool,"context":{"native":ctx}}`, answers even when nothing is loaded. `POST /v1/load` / `POST /v1/unload` body `{"model": id}` — 404 `{"error":{"message":"model not found"}}` when id ≠ resident; unload accepts `?wait=<s>`; success → 200 `{"status": "loaded"|"unloaded", ...}`; busy/died → 409/503 with `error.message`. `GET /health` answers only while loaded — never use it.

`StrataAPI` behavior:
- `fetchModels`: GET `/v1/status` (timeout 15); 200 required (else `APIError.from`); require `service == "strata"` and non-empty `model` (else `.decoding("not a Strata server")`); return exactly one row: `ServerModel(id: model, loaded: loaded, state: loaded ? .ready : .unloaded, sizeBytes: nil, contextLength: root["context"]["native"]?.intValue)`.
- `load(_:)`: read `fetchModels()` first; if no row with `id == id` → `throw APIError.server(StrataAPI.guardMessage(resident: <row's id or "unknown">))` **before** any POST. Else POST `/v1/load` with `{"model": id}`, timeout 1800; require 200 and `status == "loaded"` (else `APIError.from` / `.server("load answered \(id) but status is \"\(status)\"")`).
- `unload(_:)`: same guard, but tolerate the already-unloaded race: guard throws `APIError.http(status: 404, message: "not loaded")` when the resident row exists yet `loaded == false` and id matches is the *normal* path (POST anyway; server-side 404/409 map below). POST `/v1/unload?wait=180` with `{"model": id}`, timeout 1800; 200 ok; **404 → `APIError.http(status: 404, message: "not loaded")`**; else `APIError.from`.
- `health()`: GET `/v1/status` timeout 8; `ServerHealth(up: status == 200)`.
- `static func guardMessage(resident:)`: `"Strata serves only the model it was launched with (\(resident)). Switch models in Strata's app or Terminal, or put Strata behind llama-swap."` (verbatim from spec)

`ServerKind`: add `case strata`, label `"Strata"`. `detectKind`: insert probe after the two oMLX probes and before the LM Studio probe: GET `/v1/status` (timeout 4) → `status == 200 && root["service"]?.stringValue == "strata"` ⇒ `.strata`. Port hints: add `if port == 8080 { return .strata }`. `makeAPI`: `case .strata: return StrataAPI(client: client)`.

- [ ] **Step 1: Write failing tests** in `StrataAdapterTests.swift` (mock idiom as in Task 2, base `http://test:8080`, token `secret`):
  - `testFetchModelsResidentAndCold` — `/v1/status` body with `"loaded": true` → one row `.ready`, `contextLength` parsed from nested `context.native`; then body with `"loaded": false` → `.unloaded`, `loaded == false` (proves Review Focus #1 — nothing here touches `/health` or `/v1/models`; additionally assert in the cold case that only `/v1/status` was requested via `MockTransport.shared.requests`).
  - `testLoadForeignIdThrowsGuardBeforePOST` — status says resident `strata-model-a`; `api.load("other")` throws `APIError.server` whose message contains `llama-swap` and `strata-model-a`; assert `MockTransport.shared.requests.map(\.url?.path)` == `["/v1/status"]` (no POST happened).
  - `testLoadSendsModelAndRejectsBadStatus` — resident id load; assert POST path `/v1/load`, body `{"model":...}`; handler returns 200 `{"status":"loading"}` → error message contains `status is "loading"`.
  - `testUnloadSendsWait180` — assert `request.url?.path == "/v1/unload"` and `request.url?.query?.contains("wait=180") == true`; 200 `{"status":"unloaded"}` passes.
  - `testUnload404MapsToNotLoaded` and `testUnauthorizedSurfacesAsAuthError` — same assertions as Task 2's (Review Focus #3, #5).
  - `testDetectKindFindsStrataEvenWhenCold` — `/health` fails, `/v1/models` returns empty `data` list, `/v1/status` returns `service: "strata", loaded: false` → `.strata`.
  - `testDetectKindPortHintStrata` — all probes 404, base `http://test:8080` → `.strata`.
- [ ] **Step 2: `make test`** — fails to compile (`cannot find 'StrataAPI'`).
- [ ] **Step 3: Implement** `StrataAPI.swift` + `ServerKind`/`detectKind`/`makeAPI` edits.
- [ ] **Step 4: `make test`** — all green.
- [ ] **Step 5: Commit**

```bash
git add Sources/ModelSwitchCore/StrataAPI.swift Sources/ModelSwitchCore/Models.swift Sources/ModelSwitchCore/ServerDiscovery.swift Tests/ModelSwitchCoreTests/StrataAdapterTests.swift
git commit -m "feat: Strata adapter for the resident model with single-model guard"
```

---

### Task 4: `resolveHint` — make the Strata limit actionable in the switch flow

Both switch and standalone-unload resolve from `fetchModels()` before touching `load()`, so the Strata guard in Task 3 fires *after* the generic `"model 'X' not found; available: ..."` — this task appends the hint to that message at the one choke point that knows the server.

**Files:**
- Modify: `Sources/ModelSwitchCore/Models.swift` (protocol + extension)
- Modify: `Sources/ModelSwitchCore/StrataAPI.swift` (override)
- Modify: `Sources/ModelSwitchCore/SwitchEngine.swift` (`run` resolve site, `unload` not-found site, new `augment` helper)
- Test: `Tests/ModelSwitchCoreTests/SwitchEngineTests.swift` (append), `Tests/ModelSwitchCoreTests/StrataAdapterTests.swift` (append)

**Interfaces:**
- Consumes: `StrataAPI.guardMessage(resident:)` (Task 3), `SwitchEngine.resolve/isAlreadyUnloaded` (existing).
- Produces: `protocol ModelServerAPI { ... func resolveHint() async -> String? }` default `nil` via `public extension`; `static func SwitchEngine.augment(_ message: String, hint: String?) -> String` returning `hint == nil ? message : message + " — " + hint`.

Edits:
- `Models.swift`: add `func resolveHint() async -> String?` to the protocol; extension provides `nil` default. (`FakeServerAPI`/fixtures keep compiling untouched; Strata overrides.)
- `StrataAPI`: `public func resolveHint() async -> String?` → try `fetchModels()`, return `guardMessage(resident: <the single row's id>)`, `catch` → `nil`.
- `SwitchEngine.run` (`let target = try Self.resolve(...)`): wrap so a thrown `not found` error's message goes through `augment(_, hint: await request.server.api.resolveHint())` before failing; leave the `ambiguous` branch untouched.
- `SwitchEngine.unload` (`guard let row = ... else { return fail(...) }`): `fail(augment("unload: model '\(modelID)' not found on \(server.name)", hint: await server.api.resolveHint()))`.

- [ ] **Step 1: Write failing tests.**
  - In `SwitchEngineTests.swift` (uses existing `TestConfig.server`/`FakeServerAPI` harness): `testResolveFailureAppendsServerHint` — a `HintedFakeAPI: FakeServerAPI` subclass or a small local final class implementing `ModelServerAPI` returning one row `"resident-a"` and `resolveHint() == "try llama-swap"`; `run` for model `"other"` → `.failed` whose message contains both `not found` and `try llama-swap`. Also `testResolveFailureWithoutHintUnchanged` — plain `FakeServerAPI`, assert message still ends with the available list (no dangling ` — `).
  - In `StrataAdapterTests.swift`: `testResolveHintNamesResidentModel` — mock `/v1/status` resident `strata-qwen`; `await api.resolveHint()?` contains `strata-qwen` and `llama-swap`; handler fails all → `resolveHint()` is `nil`.
- [ ] **Step 2: `make test`** — fails (protocol method / augment missing).
- [ ] **Step 3: Implement** the four edits above.
- [ ] **Step 4: `make test`** — all green, including every pre-existing engine test.
- [ ] **Step 5: Commit**

```bash
git add Sources/ModelSwitchCore/Models.swift Sources/ModelSwitchCore/StrataAPI.swift Sources/ModelSwitchCore/SwitchEngine.swift Tests/ModelSwitchCoreTests/SwitchEngineTests.swift Tests/ModelSwitchCoreTests/StrataAdapterTests.swift
git commit -m "feat: resolveHint so Strata's single-model limit is explained on failed switch"
```

---

### Task 5: Fixture mode covers all four engines

**Files:**
- Modify: `Sources/ModelSwitchCore/Fixtures.swift`
- Test: `Tests/ModelSwitchCoreTests/ProviderRegistryTests.swift` (append, or a new `FixturesTests.swift` — builder's choice)

**Interfaces:**
- Consumes: `StrataAPI.guardMessage` (Task 3), existing `Fixtures.makeConfig/makeServers`, `SwitchEngine.run`.
- Produces: fixture providers `fixture-strata` (`http://fixture.local:8080`) and `fixture-lmstudio` (`http://fixture.local:1234`); `StrataFixtureAPI`, `LMStudioFixtureAPI` (internal, same `@unchecked Sendable` NSLock style as existing fakes); `Fixtures.strataModelID = "Qwen3.8-Flash-Next-IQ2_XS"`, `Fixtures.lmstudioLoadedModelID = "lmstudio-community/llama-3.2-3b"`, `Fixtures.lmstudioIdleModelID = "lmstudio-community/gemma-3-4b"`.

Fakes mirror server truth: `StrataFixtureAPI` holds one resident id + loaded flag — `load(id)`/`unload(id)` first `fetchModels()` and throw `guardMessage(resident:)` for foreign ids, sleep 2 s on load like the sushi fake; `LMStudioFixtureAPI` stores the three ids (plus returns an `embedding` row for `vendor/embed-me` to prove UI filtering in fixture mode), `load`/`unload` flip state after 2 s sleep. `makeConfig()` gains both providers (`apiKey: "fixture-lmstudio-key"` / `"fixture-strata-key"`, `defaultContextTokens: "262144"`, strata `manualModels: [strataModelID]`); `makeServers` maps the two new bases to `.strata`/`.lmstudio` + the fakes.

- [ ] **Step 1: Write failing test** `testMakeServersCoversAllFourKinds`: `Fixtures.makeServers(config: Fixtures.makeConfig())` → set of `kind` == `[.sushi, .omlx, .strata, .lmstudio]`; no server's api is `UnreachableAPI`. Plus `testStrataFixtureSwitchToForeignModelFailsWithGuard`: `SwitchEngine(options: fast).run` against the strata fixture server for id `"someone-elses-model"` → `.failed`, message contains `llama-swap`; and for `Fixtures.strataModelID` → `.written` with settings env pointing at `http://fixture.local:8080` (use the existing fast-`SwitchOptions` pattern from `SwitchEngineTests`).
- [ ] **Step 2: `make test`** — fails (missing providers/fakes).
- [ ] **Step 3: Implement** `Fixtures.swift` edits.
- [ ] **Step 4: `make test`** — green. Then **manual feel check**: `make run-fixture` opens the app with four providers; the LM Studio provider shows 2 switchable models + no embedding row, Strata shows one model, selecting it switches, and a manual foreign id fails with the guard text. (No real files touched — fixtures use `Library/Application Support/ModelSwitch/fixture`.)
- [ ] **Step 5: Commit**

```bash
git add Sources/ModelSwitchCore/Fixtures.swift Tests/ModelSwitchCoreTests/
git commit -m "feat: fixture providers and fakes for Strata and LM Studio"
```

---

### Task 6: README + final verification + push

**Files:**
- Modify: `README.md`

- [ ] **Step 1: Update README** — replace every "sushi and oMLX are supported natively" claim with the four engines; requirements row becomes "a reachable sushi (`:12345`), oMLX (`:4200`), LM Studio (`:1234`) or Strata (`:8080`) server"; add to Features: "**LM Studio** — scans the full catalog (chat models only), loads and unloads per model. **Strata** — drives the model its server instance was launched with; picking a different model explains why (use Strata's app, or llama-swap for switching over HTTP)."; detection bullet mentions all four probes + port hints; a short `### Verified vs. best-effort` note: sushi/oMLX field-verified on the author's LAN, LM Studio/Strata adapters written against their documented/current source and unit-tested offline — report mismatches.
- [ ] **Step 2: `make test && make app`** — full suite green, bundle builds.
- [ ] **Step 3: Commit and push**

```bash
git add README.md
git commit -m "docs: LM Studio and Strata support, verified-vs-best-effort note"
git push origin main
```

---

## Self-review notes

- Spec coverage: detection probes ✓ (T2/T3), guard text ✓ (T3 + T4 at the resolve choke point), unload `not loaded` mapping ✓, llm-filter ✓, fixture + tests ✓, README ✓. Spec's "aliases are not listed" is satisfied by the single-row `/v1/status` design (T3).
- Deviation from spec, deliberate: spec put the guard message in `load()`, but `SwitchEngine.run`/`unload` resolve from `fetchModels()` first, so the message would rarely be seen; Task 4's `resolveHint()` is the smallest core change that delivers the spec's *intent* (actionable text on failed switch) while keeping the `load()` guard for races.
- Names used consistently: `PathSegment.encode`, `resolveHint() async -> String?`, `StrataAPI.guardMessage(resident:)`, `augment(_:hint:)`, fixture ids/constants.
