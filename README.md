# Echo

Echo is a macOS-native assistant that observes, remembers, and acts on your machine on your behalf. It runs as a persistent app that you talk to through a chat window and ambient suggestions, while it works on the other side through screen analysis, mouse and keyboard control, terminal commands, file editing, and code execution.

The goal is simple: give you a tireless operator that holds context across your day, runs the tedious sequences for you, and surfaces what actually matters. Echo is built to feel like a proper macOS citizen. It is notarized, respectful of permissions, fast, and quiet. It also gives honest feedback rather than flattery, and it will tell you when something is a bad idea.

## A look at Echo

**Talk to it like a colleague.** Echo greets you, builds a memory of who you are, and works through a clean native chat window. On first contact it has no stored memories, so it asks about you and writes what it learns to its long-term memory.

![Echo chat onboarding](images/chat-onboarding.png)

**It can see your screen.** Using ScreenCaptureKit and the Accessibility API, Echo reads what is actually on your display - open apps, windows, and on-screen elements - so its help is grounded in your current context rather than guesswork.

![Echo reading the screen and accessibility tree](images/screen-awareness.png)

**It produces rich, inline artifacts.** Beyond plain replies, Echo can generate and render interactive artifacts right inside the conversation.

![Animated text artifact rendered in chat](images/artifact-animation.png)

**Its behavior is a file you control.** Echo's personality and operating principles live in `soul.md`. Every edit - whether made by you or refined by Echo itself - is versioned, diffable, and restorable, so you always know why it behaves the way it does and can roll back at any time.

![soul.md version history and diff view](images/soul-editor.png)

**Every system action runs behind a policy gate.** Each tool - screen capture, file reads and writes, terminal commands, code execution - has an explicit Allow / Confirm / Block policy. Reads default to Allow; writes and destructive actions default to Confirm or Block.

![Per-tool action policies](images/tool-policies.png)

## What makes it different

Echo keeps a memory of your work and uses it to stay useful over time. It maintains a behavior file called `soul.md` that shapes how it acts, and it can refine that file as it learns your preferences. A separate `heartbeat.md` drives scheduled background checks so it can stay aware without you having to ask.

Everything that touches the operating system runs behind an action gate, so sensitive actions are confirmed, blocked, or allowed according to clear policies. Code execution happens inside a sandbox, and credentials live in the system Keychain.

## How it works

Echo ships as a single `.app` bundle that contains two cooperating processes.

The Swift app is the body. It owns the window, the menu bar, the lifecycle, and every capability that talks to macOS: screen capture, the Accessibility API, input events, file access, notifications, and a local SQLite audit log.

The Python process is the mind. It runs the agent loop, assembles prompts, retrieves context, talks to the language model, and interprets `soul.md` and `heartbeat.md`.

The two sides talk over stdio using JSON-RPC with Content-Length framing, similar to the Language Server Protocol. The Swift app supervises the Python process and restarts it with state recovery if it ever stops.

## Technology

On the Swift side: Swift 5.9 and SwiftUI targeting macOS 14 (Sonoma) or newer, Swift Concurrency, ScreenCaptureKit, the Accessibility API, CoreGraphics events, GRDB for SQLite, Sparkle for updates, and the Security framework for the Keychain.

On the Python side: Python 3.12 with asyncio, a custom JSON-RPC handler, boto3 for AWS, mistune for Markdown, ruamel.yaml for round-tripping config edits, and sqlite-vec for an embedded vector store.

The language model runs on AWS Bedrock and you supply your own credentials. The main agent uses Claude Sonnet, summarization and reflection use Claude Haiku, and embeddings use Amazon Titan.

Echo also bundles a few helper binaries that its tools rely on: Node.js for JavaScript execution, and ripgrep and fd for fast filesystem search.

## Requirements

To build Echo from source you need:

- macOS 14 (Sonoma) or newer
- Xcode and the Swift 5.9 toolchain
- Python 3.12
- An internet connection on the first build, so the build can download the bundled Python runtime, Node.js, ripgrep, and fd

To run Echo you need AWS Bedrock credentials.

## Building

All build steps run through the `Makefile` at the repository root.

For a quick development build that assembles the full app bundle without signing or notarization:

```
make build
```

The result is written to `dist/Echo.app`. This needs no secrets and is the right starting point for local development.

If you only want fast Swift feedback without assembling the bundle:

```
make swift-build
```

To run the test suite, which covers both the Swift app and the Python brain:

```
make test
```

To run the evaluation suite for the agent on its own:

```
make evals
```

To remove build outputs and caches:

```
make clean
```

On the first build the sidecar binaries are downloaded and cached. On later builds you can reuse the cache by setting `SKIP_DOWNLOAD=1`.

## Signed and notarized releases

Producing a signed, notarized DMG requires an Apple Developer ID and a few secrets in the environment:

- `SIGN_ID` is your Developer ID Application identity
- `APPLE_ID` is the Apple ID email used for notarization
- `TEAM_ID` is your ten character Developer Team ID
- `NOTARYTOOL_APP_PASSWORD` is an app specific password for notarytool

With those set, build a signed and notarized DMG with:

```
make dmg
```

To verify the architecture of an assembled bundle:

```
make verify-arch
```

## Configuration

Build time configuration lives in the `config` directory, including the app `Info.plist` and the entitlements file. The bundled Python brain reads its model IDs from constants in the brain code, and `versions.txt` mirrors the pinned versions of the Python runtime and the helper binaries for build time visibility.

## Repository layout

- `Sources/Echo` is the Swift app: UI, system integration, tools, storage, and safety.
- `brain/echo_brain` is the Python brain: the agent loop, context engine, language model orchestration, and config interpretation.
- `brain/evals` holds the agent evaluation cases.
- `build` holds the build script, signing notes, and supporting scripts.
- `config` holds the bundle metadata and entitlements.

## Scope

The current version targets macOS only, on both Apple Silicon and Intel. It uses AWS Bedrock as the sole language model provider with your own credentials, runs for a single user with no cloud sync, and is English first. Distribution is by direct DMG download rather than the App Store.
