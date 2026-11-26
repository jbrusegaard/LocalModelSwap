# Design: LM Studio + Strata adapters

Date: 2026-11-22 · Status: awaiting approval · Sizes as a small change (two adapters, detection, fixtures, tests, README).

## Intent

Model Switch today drives only sushi and oMLX; anything else is detected as `.unknown` and every call throws
("Cannot tell sushi from oMLX"), making the two most-asked-about local engines unusable. The app should scan,
load, unload, and verify against **LM Studio** (full parity) and **Strata** (within its architectural limit).
Neither server is available to the author, so behavior is derived from their source/docs and locked in by
fixture tests; the README states honestly what is field-verified vs. code-verified.

## Goals

- `ServerKind` gains `.lmstudio` and `.strata`; detection recognizes both without port hints when possible.
- LM Studio: scan full catalog with load state, per-model load/unload, context length from the API.
- Strata: scan/load/unload/verify its one resident model; picking a *different* model fails fast with an
  actionable message (name of the server's model + how to actually switch).
- Fixture providers + fakes for both so `make fixture` demos all four engines, and unit tests cover parsing,
  detection, guard messages, and the full SwitchEngine flow.

## Non-goals

- llama-swap adapter (considered; see Approaches).
- LM Studio **v1** REST API (docs mark v1 current but we cannot verify shapes against a live server; see
  Constraints — v0 is shipped by current versions and documented).
- Any UI redesign: the Strata limit surfaces through the existing error path in SwitchProgressSheet.
- Auto-importing context length into settings.json overrides (server-reported context already flows through
  the existing `contextLength` field like sushi/oMLX).

## Approaches

- **A. Bare adapters (chosen).** One `ModelServerAPI` per engine, following SushiAPI/OMLXAPI exactly. Strata
  keeps its single-model semantics and says so. Small, faithful, testable offline.
- **B. llama-swap adapter instead of A for Strata.** Real switching, and it is Strata's documented multi-model
  path — but requires the user to run a proxy, models come from its config API, and it doubles the
  verification burden. Traded away for scope.
- **C. A + B.** Revisit if users ask; A does not block B.

## API facts (verified 2026-11-22)

### Strata — `Niko1221/Strata` `terminal/serve/server.py`, default `http://127.0.0.1:8080`

- `GET /v1/status` → always answers (auth: Bearer when an API key is set) with
  `{"service": "strata", "model": "<id>", "loaded": bool, "context": {"native": ctx}, ...}` — works cold.
  This is the detection probe and the authoritative model/state row.
- `GET /v1/models` → OpenAI list; entries carry `status: {"value": "loaded"|"unloaded"}` + context fields;
  **empty when no model is resident** (unless idle-unload keeps it listed as unloaded). Do not rely on it alone.
- `POST /v1/load` / `POST /v1/unload`, body `{"model": id}`; 404 if id ≠ the server's model (aliases included);
  unload accepts `?wait=<s>` (waits for a running turn); busy/died/stuck → 409/503 with `error.message`;
  success → 200 `{"status": ..., **v1_status}`. `POST /load|/unload` (no body) do the same for the resident model.
- CSRF guards (`_own_page`) only reject foreign browser Origins and non-JSON bodies — URLSession JSON POSTs
  with no Origin pass.
- `GET /health` answers **only while loaded** — must not be used for health/detect-while-cold.
- One server serves one config-selected model; multi-model is llama-swap territory. `/v1/messages` exists,
  so Claude Code works against Strata once loaded.

### LM Studio — docs at lmstudio.ai/docs/app/api (v0 REST; server default `http://localhost:1234`)

- `GET /api/v0/models` → `{"object": "list", "data": [...]}`; rows: `id` (`publisher/name`), `type`
  (`llm|embedding|...`), `state` (`loaded|not-loaded|...`), `publisher`, `max_context_length`, and
  `loaded_context_length` when loaded. Lists the **full catalog**, not just loaded models.
- `POST /api/v0/models/{id}/load` (body optional; blocks until loaded) and
  `POST /api/v0/models/{id}/unload` — per model, id contains `/` → must be percent-escaped as one segment
  (same gotcha as oMLX; share the helper).
- Recent versions also expose an Anthropic-compatible Messages endpoint, so written settings work.
- Docs now lead with a v1 REST API (`/api/v1/...`); v0 remains linked as legacy. Unverifiable offline →
  implement v0, note in README that v1 may require a future adapter tweak.

## How it gets built

- **`ServerKind`**: add cases + labels. Cache stays `[String: ServerKind]` per provider/base (already
  invalidates on base-URL change).
- **`detectKind`** (probes in order; first match wins, all short-timeout, existing probes keep priority):
  1. `/health` with `engine_pool`/`default_model`, then `/v1/models/status` → oMLX (unchanged)
  2. `/v1/status` with `service == "strata"` → strata
  3. `/api/v0/models` answering a `list` whose rows have `state` → lmstudio
  4. `/v1/models` row with `owned_by == "sushi"` → sushi (unchanged)
  5. port hints: 12345 sushi, 4200 omlx (unchanged), + 8080 strata, 1234 lmstudio
- **`StrataAPI`**: stateless row model from `/v1/status` (single row: id/model, loaded, context
  `context.native`); `load(id)`/`unload(id)` first re-read `/v1/status` and throw the guard error before any
  network mutation when id ≠ resident model (the 404 from the server is the same message, so a race just
  surfaces the server's copy); unload sends `?wait=180` (aligns with the engine's settle budget) and maps a
  still-busy 409 to a normal error; 404 from unload maps to a message containing `not loaded` so
  `SwitchEngine.isAlreadyUnloaded` keeps working; `health()` = `/v1/status` 200.
  Guard text: *"Strata serves only the model it was launched with (X). Switch models in Strata's app or
  Terminal, or put Strata behind llama-swap."*
- **`LMStudioAPI`**: `fetchModels` filters `type == "llm"` (skip embedding/TTS rows), maps `state`:
  `loaded→ready`, `not-loaded→unloaded`, `starting|in-progress→loading`, else `unknown`;
  `contextLength = loaded_context_length ?? max_context_length`. `load`/`unload` POST per-model with escaped
  id (extract `OMLXAPI.pathEscaped` to a shared internal helper); unload 404 → `not loaded`.
- **Fixtures**: `fixture-strata` (`http://fixture.local:8080`, one resident model) and `fixture-lmstudio`
  (`http://fixture.local:1234`, ~4 models incl. one embedding row to prove filtering) providers + fake APIs in
  `Fixtures.swift`; strata fake throws the guard message for foreign ids.
- **Tests** (existing mock-HTTP pattern from `AdapterTests`): detection routes for both kinds (including cold
  Strata where `/v1/models` is empty), LMStudio parsing/state map/llm filter, Strata load guard +
  unload-wait + 404-as-not-loaded, one SwitchEngine end-to-end switch per new engine against the fakes.
- **README**: engines table (sushi, oMLX, LM Studio, Strata + limit), detection note, "Strata: one model per
  server instance", LM Studio v0-API caveat, MIT unchanged.

## Left to the builder

Exact fixture sleeps/timeouts for fast tests; whether `/v1/status` also feeds `sizeBytes` (it does not —
Strata rows show `—` for size); JSONValue-level parse defensiveness (every field optional, skip bad rows).

## Failure modes accepted

LM Studio drops v0 someday → scan error text is the server's 404, fix = v1 adapter later. Strata renames
`/v1/status` → same story; the probe failing just returns `.unknown` (today's behavior).
