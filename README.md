# Bifrost

**Bifrost** is the native-app client surface of the **Yggdrasil** personal agentic ecosystem — the bridge
(guarded by **Heimdal**) between the human and the ecosystem's constituents.

It hosts the client apps under **topology C** (one shell, two bounded clients):
- **Heimdal client** — capture / consent / device-health · iPhone + Apple Watch.
- **Heimdal macOS observer** — governed still-frame capture for the frontmost application window, with host-owned pause/exclusions and a bounded durable delivery queue.
- **Mimer client** — knowledge: chat, review, entity confirmation, settings · iPhone + **iPad-first**.

## Governance — a governed constituent, not a detached project
This repo inherits ecosystem governance and is developed by the same **Builder System** (per **ADR-0050**):
- **Authority:** ecosystem CES/ADR in `RasmusTho/agentic-pkm-mvp` (`docs/adr/`) — esp. **ADR-0049**
  (topology C, markdown-first control surface) and **ADR-0050** (cross-repo governance + this repo's
  naming + Swedish-spelling register). No separate constitution.
- **Development:** the Builder System's Issue/PR contracts, delivery skills, labels, and CI extend here,
  adapted for Swift / iOS / iPadOS / watchOS.
- **The record stays markdown:** the apps are **lenses over the same Obsidian vault** (`.md` is the source
  of record); Obsidian is retained; **no capability is app-only**. Each client binds only to its own
  constituent's contract — clients over contracts, never a merger.

## Status
Builder-System governance scaffolded (setup `RasmusTho/agentic-pkm-mvp#3055`): `AGENTS.md` (inherited
authority), Issue/PR contracts, delivery-skill routing + shared contracts (`.codex/skills/`), the label
taxonomy, and Swift/iOS CI (`.github/workflows/ci.yml`).

B1 (bifrost#1 / hub `RasmusTho/agentic-pkm-mvp#3023`) established the `Yggdrasil.xcodeproj` app shell +
Mimer-iPhone client and the Swift build/test/lint gate. The same project now also hosts Mimer's
iPad-first canvas and the Heimdal client; delivery status stays in the Epic B slice tracking below
(see `Yggdrasil/README.md` for the app's structure).

App slices: Epic B (#3020) → B1 (#3023) shell + Mimer-iPhone (landed) · B2 (#3024) Mimer-iPad · B3 (#3026)
Heimdal-iPhone + Watch. The macOS foundation was delivered by Bifrost #67; observer behavior is tracked
by Bifrost #72, with hub #3341 as the Heimdal validation pointer. Settings, consent, raw admission, and
sensor allow-list ownership remain with the hub.

## Repository layout
- `AGENTS.md` — builder-agent instructions; ecosystem authority inherited from the hub.
- `.codex/skills/` — delivery-skill routing + `_shared/` Issue & label contracts.
- `.github/` — Issue template, PR template, CI.
- `docs/adr/` — pointer to the hub ADR record (ecosystem constitution is not forked here).
- `Yggdrasil/` — the Xcode project: the Yggdrasil shell plus bounded Mimer client surfaces for
  iPhone and iPad, the Heimdal client for iPhone and Apple Watch, and the minimal
  `HeimdalMacObserver` macOS client. It reads fresh accepted screen controls before capture, samples
  only the current application's onscreen window, and retains offline requests in a private bounded
  queue until the host returns a durable acknowledgement.
- The observer defaults to `http://127.0.0.1:8000`. To use a private remote Heimdal host, configure
  `HEIMDAL_SCREEN_HUB_URL` and provide its `X-API-Key` through `HEIMDAL_SCREEN_API_KEY`; the key is
  held only in process memory and sent with control and capture requests. The app does not persist it.
  Missing or invalid remote authentication leaves capture paused and queued frames intact.
- Meeting capture uses `HEIMDAL_MEETING_HUB_URL`, then `HEIMDAL_SCREEN_HUB_URL`, then the address stored with
  `defaults write com.rasmusthornberg.heimdalmacobserver HeimdalMeetingHubURL <address>`, so an app opened
  from Finder finds its hub too. Plain HTTP works on the local network and the tailnet (by IP address); macOS
  blocks it elsewhere.
- `Packages/YggdrasilCore/` — the platform-agnostic Swift package (frontmatter/markdown parsing,
  `_heimdal/**` note models, vault path resolution) the app target depends on; `swift test` runs its
  unit tests without needing a simulator.

## Continuous integration

CI runs on pull requests and pushes to `main`. It preserves the repository-governance checks, applies
SwiftLint in strict mode to app, package, and test sources, runs the `YggdrasilCore` Swift package tests,
explicitly builds and tests the `HeimdalMacObserver` scheme on `macos-15` with
`CODE_SIGNING_ALLOWED=NO`, then builds and tests the shared `Yggdrasil` scheme (unit and UI tests) on
available iPhone and iPad simulators. The macOS lane covers control gating, capture ordering, queue
durability, FIFO backfill, and the host acknowledgement boundary. The workflow discovers the runner's
installed Xcode, iOS runtime, and simulators instead of pinning device identifiers. It uses only
standard GitHub-hosted runners
and uploads no caches or artifacts, so it is designed for GitHub's public-repository free tier.

To reproduce the code checks locally, install Xcode and SwiftLint, select installed iPhone and iPad
destinations shown by `xcodebuild -showdestinations`, and run:

```sh
swiftlint lint --strict --config .swiftlint.yml
swift test --package-path Packages/YggdrasilCore
xcodebuild test -project Yggdrasil/Yggdrasil.xcodeproj -scheme Yggdrasil \
  -destination 'platform=iOS Simulator,name=<available iPhone>,OS=latest' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project Yggdrasil/Yggdrasil.xcodeproj -scheme Yggdrasil \
  -destination 'platform=iOS Simulator,name=<available iPad>,OS=latest' CODE_SIGNING_ALLOWED=NO
xcodebuild build -project Yggdrasil/Yggdrasil.xcodeproj -scheme HeimdalMacObserver \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
xcodebuild test -project Yggdrasil/Yggdrasil.xcodeproj -scheme HeimdalMacObserver \
  -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO
```

The PR-contract fixture can be reproduced with `node .github/scripts/test-pr-contract.mjs`.
