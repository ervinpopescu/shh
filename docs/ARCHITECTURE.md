# Architecture

Shh is organized into modular packages and targets enforcing clean
separation of concerns between core domain logic, Apple platform
adapters, network transports, terminal emulation, and background
extensions.

## Layered Modules

### 1. ShhCore (Foundation-Only Core)
- **Domain & Models:** Host metadata, endpoint configurations,
  identities with opaque Keychain references, tags, groups, snippets,
  and metadata-only `IdentityCatalogReconciliation` detecting missing
  references and colliding identities across catalog mutations.
- **Keychain Credential Store:** `KeychainCredentialStore` managing
  isolated private key secrets with serialized access, immediate probe
  cleanup, and simulator-scoped access group fallback while preserving
  strict device entitlement scoping.
- **Safety Policy:** `CommandPolicy` quote-aware tokenizer and allowlist
  blocking destructive commands and flagging review-required syntax.
- **Terminal Primitives:** `ANSIParser`, `TerminalGrid`, and cell models.
- **Sync & Vault:** `EncryptedVaultService`, `EncryptedVaultBackup`,
  PBKDF2-HMAC-SHA256 key derivation, AES-256-GCM encryption, secret
  detection, and replace/merge restore logic.
- **File Provider Contracts:** Stable item identifiers, metadata
  contracts, change anchors, and LRU cache eviction rules.
- **Mosh & Herdr Contracts:** Datagram parsing, command templates, and
  output parsers.
- **Command Dial & Multiplexer Controls:** Node hierarchies, navigation
  state, preferences, insert-only literal validation, typed tmux/herdr
  control commands (`TmuxControl`, `HerdrControl`), and client identity
  resolution.
- **Send Image Validation:** `SendImageValidator` ImageIO payload and
  dimension bounds checking, safe destination resolution, and POSIX
  shell path escaping.

### 2. ShhSSH (Network & Transports)
- **Citadel / SwiftNIO SSH:** Live SSH connection management, PTY
  allocation, remote command execution channels, and host-key callbacks.
- **Direct SSH routes:** A shared bounded attempt policy selects ordered
  alternate endpoints for fresh SSH handshakes only. The primary permanent
  host-key pin gates fallback and validates each alternate before credentials;
  existing channels remain attached to their established endpoint.
- **ProxyJump Pipeline:** Recursive multi-hop bastion SSH channels.
- **Port Forwarding:** Local port forwarding, remote port forwarding,
  and dynamic SOCKS5 server handlers.
- **Mosh Bootstrap & Transport:** Remote `mosh-server` invocation over
  SSH and UDP datagram client with network roaming recovery.
- **Live SFTP:** SFTP channel client for directory navigation, remote
  file CRUD, atomic upload, and streamed download.
- **Bonjour Discovery:** Local network SSH service browsing (`_ssh._tcp`)
  via `NWBrowser` with peer-to-peer support, reference-counted lifecycle
  ownership, observable `BonjourDiscoveryState` transitions, and
  advertised mDNS hostname and port resolution via `NetService` scheduled
  on the main run loop.

### 3. ShhTerminal (Rendering & Input)
- **SwiftTerm Engine:** Native terminal view and rendering.
- **Controller:** Alternate screen buffer coordination, debounced resize
  handling (150ms window), bracketed paste encoding, and copy-mode
  fallback signaling.
- **Input Coordinator:** Sticky modifier state coordination
  (`TerminalInputCoordinator`) bridging accessory controls with SwiftTerm
  keyboard input, one-shot modifier consumption, exact Ctrl+Space NUL
  encoding, and passthrough safety for escape sequences, UTF-8, and
  bracketed paste.
- **Touch Scroll Reducer & Gestures:** `TerminalScrollIntentReducer`
  pure state machine translating touch gestures into bounded intents:
  preserving native `UIScrollView` primary scrollback without PTY bytes
  for local mouse-off sessions, routing enabled mouse wheel events
  (including primary-screen tmux) through SwiftTerm's negotiated
  protocol, quantizing alternate-screen swipes to navigation keys, and
  requesting safe UI affordances for multiplexer copy-mode fallback
  without CLI text injection.

### 4. ShhVoice (Local Speech Processing)
- **WhisperKit Transcriber:** On-device CoreML Whisper model
  management and transcription.
- **Apple Speech Transcriber:** On-device `SFSpeechRecognizer` fallback.
- **Audio Recorder:** Secure temporary audio file capture with 0600
  permissions, file protection, and immediate post-transcription
  deletion.

### 5. App (SwiftUI & Application Coordination)
- **`AppContainer`:** `@MainActor` state coordinator binding UI scenes
  with transport, catalog, audio, forwarding, trust stores, Command Dial
  preferences, out-of-band multiplexer/image transfers, and Live Activities.
  Reconciles catalog identity references on mutation and persistence load,
  resolving exact identities without silent degradation, and managing
  reference-counted Keychain credential deletion.
  Coordinates finite iOS background execution grace periods via
  standard UIKit background tasks (`BackgroundTaskManaging`),
  preserving active SSH, Mosh, and port forwarding sessions without
  background audio modes, and probes transport responsiveness on
  foreground return before reconnecting. Forwards Bonjour discovery
  state invalidations to drive reactive status and retry banners in
  host views.
- **Command Dial UI:** `CommandDialSurface` and `CommandDialTrigger`
  providing thumb-reachable overlay navigation, hit-testing isolation,
  and gesture handling over the terminal view.
- **Send Image Workflow:** `SendImageView` coordinating image source
  selection, background upload progress, cancellation, and PTY prompt
  path insertion.
- **Live Activity Manager:** `SSHSessionLiveActivityManager` coordinating
  ActivityKit lifecycle events from session and reconnect transitions,
  enforcing single-activity invariants, and sanitizing endpoint labels.
- **File Provider Manager:** `FileProviderManagerHelper` coordinating
  domain registration, unregistration, and atomic updates to shared App
  Group storage (`snapshot.json` and `known_hosts.json`) via
  `SharedContainerResolver`, maintaining an isolated simulator fallback.
- **Vault Backup UI:** `VaultBackupView` managing encrypted backup
  export, import, preview, replace/merge restore, and security-scoped
  staging.

### 6. ShhFileProvider (App Extension)
- **`NSFileProviderReplicatedExtension`:** Exposes remote SFTP files in
  the iOS Files app.
- **Operation-Scoped Lifecycle:** SSH/SFTP sessions are opened on demand
  per operation and torn down promptly, preventing background connection
  leaks.
- **Shared App Group Storage:** Loads catalog and known-host records
  from `catalogs/snapshot.json` and `catalogs/known_hosts.json` resolved
  via `SharedContainerResolver`.
- **Cache Eviction:** Bounded LRU cache for materialized files.

### 7. ShhLiveActivity (App Extension)
- **`ShhLiveActivityWidget`:** WidgetKit Live Activity rendering
  truthful SSH session status (`connected`, `reconnecting`, `failed`,
  `disconnected`) and reconnect progress across Lock Screen and Dynamic
  Island presentations (expanded, compact, minimal).
- **Privacy & Lifecycle Isolation:** Driven by sanitized
  `ShhSSHSessionActivityAttributes` and minimal `ContentState`. Operates
  strictly as an ambient status surface; does not alter or extend
  background socket lifetime, and never ingests or displays command
  buffers, credentials, or terminal contents.
- **Freshness boundary:** Connected snapshots expire after 60 seconds. A
  stale snapshot is rendered as `Status unverified` with `Last confirmed`
  timing rather than claiming the SSH socket is still connected. No continuous
  heartbeat is used because iOS suspension cannot make one reliable; foreground
  probes and transport events refresh the state when the app is running.

## CI Workflow Architecture

GitHub Actions runs `fast-lane` on `ubuntu-latest`, while build and test jobs
run on `macos-26` runners with Xcode 26 (or `ubuntu-latest` with no-op build
steps for docs-only PRs). The iOS deployment target remains 17.0, and the runner
provides iOS 26 simulators for its iPhone and iPad simulator tests. Workflows
select the newest installed Xcode 26 application. SwiftTerm 1.99 declares
SwiftPM tools-version 6.2, which sets Xcode 26 or newer as the minimum developer
toolchain; the root package remains at tools-version 5.10.

- Immutable SPM dependency caching (`spm-deps`) keyed on `Package.swift`
  (covering `Package.resolved`, `.build/checkouts`,
  `.build/workspace-state.json`,
  `Shh.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`,
  and `build/DerivedData/SourcePackages` checkouts, workspace state, and
  artifacts without redundant git mirrors), separated from incremental
  `ios-generic` and shared `ios-sim` build caches (saved on `main` pushes).
- Automated package resolution and test verification (`swift test`).
- Project generation via XcodeGen (`xcodegen generate`) before cache restore
  and save so generated `App/Info.plist` hashes stay consistent and Xcode's
  workspace `Package.resolved` restores directly into `Shh.xcodeproj`.
- Single-call `-alltargets` warning settings verification enforcing
  warnings-as-errors on first-party targets while isolating third-party
  dependencies, reusing `build/DerivedData/SourcePackages`.
- App Group entitlement and build settings validation for generic iOS
  and simulator targets, with build-settings inspection reusing the cached
  `build/DerivedData` package checkout.
- Generic unsigned iOS builds for `Shh` (including `ShhLiveActivity`)
  and `ShhFileProvider`.
- Shared simulator `build-for-testing` targeting an available iOS Simulator
  destination (building only the runner architecture while preserving
  `CodeCoverageBuildableInfos` in `.xctestrun`) in `build-simulator-tests`,
  packaging runtime test products (`.xctestrun`, `.app`, `.appex`,
  `PackageFrameworks`, and resource bundles) as a workflow artifact consumed
  by the iPhone and iPad `simulator-tests` matrix via
  `test-without-building -xctestrun`.
- Dynamic simulator discovery selecting available iPhone and iPad
  runtimes without hardcoded identifiers.
- Bounded test execution with `xccov` coverage export, Codecov upload, and
  diagnostic log capture on failure.
- Docs-only Markdown changes (`*.md` / `*.markdown` outside code, test,
  workflow, resource, and fixture directories) are validated in `fast-lane`,
  while downstream jobs switch to `ubuntu-latest` and skip macOS build/test
  steps. `core-build-and-test` and `build-simulator-tests` avoid job-level
  `if:`, while `simulator-tests` uses fail-propagation
  (`${{ !cancelled() && needs.fast-lane.result == 'success' }}`) and switches to
  `ubuntu-latest` to fail fast if `build-simulator-tests` fails or is
  cancelled. This preserves all required PR status contexts
  (`Fast Lane Validation`, `Build and Core Tests`, `iPhone Simulator Tests`,
  `iPad Simulator Tests`) unconditionally.
- Least-privilege permissions (`contents: read`) and concurrency
  cancellation.
- Automated CodeQL Swift static analysis using the extended security
  query suite on pushes, pull requests, and scheduled runs. The CodeQL job
  retains the separate Metal component installation and full traced build, but
  is currently blocked after initialization by the upstream macOS 26/Xcode 26
  Metal lookup bug ([CodeQL #3978](https://github.com/github/codeql-action/issues/3978));
  analysis is not disabled or narrowed to hide this external failure.
