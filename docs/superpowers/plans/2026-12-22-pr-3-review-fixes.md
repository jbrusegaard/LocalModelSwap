# PR #3 Review Fix Plan — Multi-Target Switching

- **PR:** https://github.com/jbrusegaard/LocalModelSwap/pull/3
- **Review:** `CHANGES_REQUESTED` by `jbrusegaard`, submitted 2026-12-22, reviewed commit `2f93fd5`
- **Branch:** `multi-target-switching` (`fork/multi-target-switching`)
- **Baseline:** reviewer reports 108 tests passing (`make test`) and `make build` working
- **Working file:** this document is the tracking source of truth. Update the status boxes and Progress Log as work lands.

## Status Overview

| # | Priority | Area | Finding | Status |
| --- | --- | --- | --- | --- |
| 1 | Must fix | `AppModel.swift:758-805` | Provider edits fan out using Claude's active provider/model, hijacking or missing Pi/OpenCode | [ ] |
| 2 | Must fix | `PiAdapter.swift:86-101`, `SwitchEngine.swift:216-239` | Pi can write `models.json` then fail on `settings.json` without reporting the first write | [x] |
| 3 | Must fix | `AgentConfigWriter.swift:132-149`, `ModelSwitchConfig.swift:102-122` | Colliding names (`work laptop` / `work-laptop`) map to the same `localswap-work-laptop` | [x] |
| 4 | Must fix | `OpenCodeAdapter.swift:30-39` | `.json` is preferred over `.jsonc`, but OpenCode loads `.jsonc` last and wins | [x] |
| 5 | Should fix | `JSONFileEdit.swift:58-66` | Same-second edits overwrite the same backup file | [ ] |
| 6 | Should fix | `AgentSettingsSheet.swift:123-135`, `AppModel.swift:904-908` | Reminder lists sidebar-enabled targets, not the targets actually written | [ ] |
| 7 | Should fix | `README.md:57`, `OpenCodeAdapter.swift:80-97` | OpenCode 2.x requirement undocumented; 1.x detected as installed and silently succeeds | [ ] |
| 8 | Should fix | `AgentDiagnostics.swift:89-95` | Empty config files are skipped, so no warning before a switch refuses them | [ ] |
| 9 | Nice to have | `AgentConfigWriter.swift:31-35` | Unused `AgentSnapshot.normalizedBaseURL` | [ ] |

Reviewer verdict: fix **1, 2, 3, and 4 first**. Items 5–8 are should-fix, item 9 is cleanup.

---

## Stage 1 — Must-fix core adapter correctness (#3, #4, #2)

Small, isolated core changes first; each lands with focused tests.

### [x] #3 Reject duplicate agent provider IDs

- **Files:** `Sources/ModelSwitchCore/ModelSwitchConfig.swift` (`validationProblem`, lines 102–122), `Sources/ModelSwitchCore/AgentConfigWriter.swift` (`AgentProviderID`, lines 132–149).
- **Change:** after the duplicate-name check, compare `AgentProviderID.id(for:)` against every other provider's slug. Return an actionable message naming the collision, e.g.
  `Another provider produces the same agent provider id (localswap-work-laptop); rename it`.
- **Decision:** keep the readable slug scheme; do **not** add UUIDs to IDs (would break existing `localswap-*` blocks and configs).
- **Tests (`Tests/ModelSwitchCoreTests/ProviderRegistryTests.swift`):**
  - `work laptop` + `work-laptop` rejects the second provider.
  - Editing a provider against itself passes.
  - Existing duplicate-name/URL cases unchanged.
- **Note:** if a config already contains colliding slugs, editing either one will be rejected until one is renamed.

### [x] #4 Prefer existing `opencode.jsonc` when both exist

- **Files:** `Sources/ModelSwitchCore/OpenCodeAdapter.swift` (`OpenCodePaths.resolvedConfigURL()`, lines 30–39).
- **Change:** resolution order becomes:
  explicit `configURL` → existing `.jsonc` → existing `.json` → create `.json`.
  Update the doc comment; `configFiles` and diagnostics automatically follow `resolvedConfigURL()`.
- **Decision:** prefer `.jsonc` to match OpenCode's own update choice, rather than refusing when both exist.
- **Tests (`Tests/ModelSwitchCoreTests/OpenCodeAdapterTests.swift`):**
  - With both files present, `apply` writes `.jsonc` and leaves `.json` byte-for-byte untouched.
  - `snapshot` reads `.jsonc`.
  - Explicit `configURL` override still wins.
  - Only `.json` present still writes `.json`.
  - Commented `.jsonc` still refuses without writing (existing plain-JSON policy).

### [x] #2 Make Pi's two-file write all-or-nothing before writing

- **Files:** `Sources/ModelSwitchCore/JSONFileEdit.swift`, `Sources/ModelSwitchCore/PiAdapter.swift` (`apply`, lines 86–101), `Sources/ModelSwitchCore/SwitchEngine.swift` (lines 216–239).
- **Change (recommended):**
  - Split `JSONFileEdit` into a **prepare** phase (read → parse → transform, no writes) and a **commit** phase (backup → atomic write → prune).
  - In `PiAdapter.apply`, prepare/transform **both** `models.json` and `settings.json` before committing either. If either parse/transform fails, write neither and name the failing file.
  - If the second commit fails at the IO layer after the first committed, wrap the error so it includes the already-written `models.json` path and backup URL.
  - Preserve `SwitchEngine`'s existing partial-failure contract for targets that already succeeded.
- **Tests:**
  - Update `PiAdapterTests.testBrokenSettingsJSONNamesSettingsFileAfterModelsWritten`: with the new behavior, commented `settings.json` means `models.json` is not created; assert neither file is modified.
  - Add an engine-level test in `MultiTargetSwitchTests`: valid `models.json` + commented `settings.json` → failure names Pi/`settings.json`, does not falsely report partial writes, and other targets' behavior remains consistent.

---

## Stage 2 — Must-fix provider edit fan-out (#1)

Largest must-fix because it touches `AppModel` and needs careful URL matching.

### [ ] #1 Rework `AppModel.saveProvider(_:)`

- **Files:** `Sources/ModelSwitch/AppModel.swift:758-805`, plus a small helper in `Sources/ModelSwitchCore/`.
- **Change:** consider each enabled target independently:
  - **Claude:** rewrite `settings.json` only when Claude's active base URL matches the provider being edited (old or new URL), using Claude's own active model/context/small model.
  - **Pi / OpenCode:** read `writer.snapshot()`. If the snapshot's base URL matches the edited provider's old or new URL, rewrite that target using **its own snapshot model**, with `provider.contextTokens(for: snapshot.model)`. If the snapshot is nil or points at another provider, do nothing.
  - Aggregate per-target results and failures; status/error must state the provider was saved, which targets updated, and which failed, without claiming Claude updated when it wasn't active.
- **URL matching detail:** Pi snapshots store the `/v1` OpenAI root, OpenCode snapshots strip `/v1`, Claude snapshots are normalized without `/v1`. Match against both `provider.normalizedBaseURL` and `OpenAIDialect.baseURL(for: provider)`.
- **Testing constraint:** `AppModel` is not in the test target. Put the match/selection decision in `ModelSwitchCore` and unit-test it there; cover the UI flow manually/fixture.
- **Tests:**
  - Edited provider matches Pi using the old URL.
  - OpenCode with stripped `/v1` matches.
  - Unrelated provider is skipped.
  - Pi using provider B/model M2 keeps M2 when editing provider B.
  - Claude inactive does not block Pi update.

---

## Stage 3 — Should-fix durability and reminder accuracy (#5, #6)

### [ ] #5 Collision-safe backups

- **Files:** `Sources/ModelSwitchCore/JSONFileEdit.swift` (backup naming, lines 58–66; prune at 70–79).
- **Change:** include milliseconds (e.g. `yyyyMMdd-HHmmss-SSS`) and, if the target path still exists, add a fixed-width numeric suffix. Ensure prune still keeps the newest 20 and lexicographic ordering remains sane.
- **Tests:** call `edit` twice with the same `now` and assert two distinct backup files exist with the expected contents; existing prune test still passes.

### [ ] #6 Reminder uses targets actually written

- **Files:** `Sources/ModelSwitch/Views/AgentSettingsSheet.swift:123-135`, `Sources/ModelSwitch/AppModel.swift:904-908`, `Sources/ModelSwitch/Views/SwitchProgressSheet.swift` (`RestartReminder`, lines 224–239).
- **Change:**
  - Add `AppModel.restartReminder(for targets: [AgentTarget])`; keep the existing computed `restartReminder` delegating with `enabledTargets` for the switch flow.
  - Update `AgentSettingsSheet` to derive targets from `results?.map(\.target) ?? orderedSelection` for both the reminder view and “Copy reminder”.
  - Update `RestartReminder` to take targets explicitly; `SwitchProgressSheet` can pass `success.results.map(\.target)` (more accurate) or its existing enabled list.
- **Tests:** add/keep a small core test for reminder formatting if the formatting is moved to `ModelSwitchCore`.

---

## Stage 4 — Should-fix OpenCode compatibility and empty-file diagnostics (#7, #8)

### [ ] #7 Document and detect OpenCode 2.4+

- **Files:** `README.md` (Requirements row, line 57), `Sources/ModelSwitchCore/OpenCodeAdapter.swift:80-97`, `Sources/ModelSwitchCore/AgentDiagnostics.swift`, `AgentToolLocator`.
- **Change:**
  - Update README Requirements row: OpenCode **2.4+ required** (writes the 2.x `providers` format; 1.x is not supported), plus a troubleshooting note.
  - Add binary version detection: run the discovered `opencode` binary with `--version` (short timeout, tolerant parsing), parse semver, and surface a warning/advisory when older than 2.4.
  - Inject binary path/environment so tests can use a temp shell script printing `1.19.5` and `2.4.2`.
  - Prefer a visible warning (updating `AgentStatus.warning`'s doc comment if needed) since a 1.x switch currently reports success while doing nothing; an advisory is the fallback if warning semantics must remain "switch refused".
- **Tests:**
  - Version parser cases.
  - `AgentDiagnostics.status(for: .opencode, ...)` with fake 1.x binary produces a warning/advisory; 2.4.2 produces none; missing/garbage version does not crash.

### [ ] #8 Empty config files warn consistently

- **Files:** `Sources/ModelSwitchCore/AgentDiagnostics.swift:89-95`.
- **Change:** remove the `!data.isEmpty` skip so empty files go through `JSONValue.parse` and get a warning. Optional UX improvement: special-case empty data with a clearer message (`<path> is empty; switching refuses until it contains a JSON object`).
- **Decision:** remove-skip rather than treating empty as `{}` everywhere, because it matches current switch refusal behavior with minimal blast radius.
- **Tests (`Tests/ModelSwitchCoreTests/AgentDiagnosticsTests.swift`):** empty `models.json` and empty `opencode.json` produce warnings; commented-file and clean-file tests unchanged.

---

## Stage 5 — Cleanup, docs, and validation (#9)

### [ ] #9 Delete unused `AgentSnapshot.normalizedBaseURL`

- **Files:** `Sources/ModelSwitchCore/AgentConfigWriter.swift:31-35`.
- Confirm no callers/tests remain. Do not revive it for #1; use the explicit matching helper from Stage 2.

### [ ] Docs and final verification

- Update README/docs where behavior changed:
  - OpenCode 2.4+ requirement and `.jsonc` precedence note.
  - Provider ID collision validation rule if user-facing.
  - Backup naming note if documented.
- Run full verification:
  - [ ] `make test` (all existing 108 tests + new tests)
  - [ ] `make build` / `make app`
  - [ ] `make run-fixture` manual smoke: switch/unload for all three targets, both-files OpenCode case, Pi broken-settings case.
- Reply on the PR review summarizing each finding and commit; ensure PR description reflects behavior/spec changes.

---

## Ordering and Risk Notes

- Stage 1 has no UI dependencies and resolves the reviewer's explicit "fix 1, 2, 3, 4 first" mandate together with Stage 2.
- Stage 2 depends on the URL-matching helper from #1; doing #3/#4/#2 first keeps the provider fan-out change isolated.
- Stage 3's backup change touches shared `JSONFileEdit`, so it should land after #2's prepare/commit split to avoid conflicting edits to the same file.
- Stage 4's version check introduces process execution in diagnostics; keep it bounded by a timeout and test via injected binaries to avoid relying on the machine's installed OpenCode.
- Stage 5's cleanup is trivial once the matching helper exists; verify `normalizedBaseURL` has zero references before deleting.

## Progress Log

- 2026-12-22 — Plan created from PR #3 review; no code changes yet. Working tree on `multi-target-switching` at `2f93fd5`.
- 2026-12-22 — Stage 1 complete (items #2, #3, #4); `make test` passes 111 tests, `make build` succeeds. Changes uncommitted.

| Date | Item | Commit | Notes |
| --- | --- | --- | --- |
| 2026-12-22 | #3, #4, #2 | — | Stage 1 implemented; 111 tests pass; build succeeds; uncommitted |
