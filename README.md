# MLX-Minions

Local AI agents for macOS. Agents run on an MLX model loaded in the app itself (no model server),
and the commands they run go to offline Apple Container sandboxes. Network access and secrets are
granted per task by the app, never by the prompt, and host files change only after you review
each one. Swift 6, SwiftUI, mlx-swift-lm. Apple Silicon, macOS 26.

## Install the app

Download the notarised DMG from this repo's latest release, open it and drag MLX-Minions to
Applications. On first run, Setup checks the Mac and offers the team's recommended models:

| Model | For | Suggested memory |
|---|---|---|
| Qwen4 35B-A3B (8-bit) | general work and coding | 96 GB |
| Inkling 2 Mini | research and writing | 32 GB |
| Ornith 1.5 9B | starter default | 16 GB |
| Qwen3.5 4B | starter default, smallest | 16 GB |

All four see images. They download from the team's private Hugging Face repo, so paste a
Hugging Face read token (kept in the Keychain) in Setup first.

## Build from source

Needs Apple Silicon, macOS 26, Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
Sandboxes need [Apple Container](https://github.com/apple/container) (`container system start`).

```sh
brew install xcodegen
Scripts/validate.sh        # build, tests and format lint (the gate before any change)
Scripts/run-app.sh         # build and run the app
```

The app runs without weights or containers on its stub backend. For a real model, download one
in Setup or put an MLX model folder in the models folder (Settings ▸ Models shows where).
`QUICKSTART.md` covers the `minions-mlx` command line: model install, tasks, sandboxes.

`Scripts/release.sh <version>` builds a signed, notarised DMG; it needs a Developer ID
certificate and a notarytool profile of your own (see the script's header).

## Layout

```text
Package.swift        MLX-free root package: engine, store, presentation, CLI (fast to build and test)
Sources/ Tests/      MinionsEngine protocols and StubBackend, stores, view models, Help corpus
MinionsMLX/          MLX backend, the app, Apple Container sandboxes, web tools, minions-mlx CLI
Scripts/             validate, run, release, image builds
docs/user/           the user guide (also the in-app Help)
docs/dev/            architecture, requirements, model ports, performance
NOTES.md             decisions (D-001…) and provenance
```

## Working on it

- App, CLI and server depend only on the `MinionsEngine` protocols; MLX, WebKit and container
  code stay in `MinionsMLX`.
- Test first for core logic and bug fixes. `Scripts/validate.sh` must be green.
- Update `docs/user` or `docs/dev` with the behaviour they describe. After a user-doc change,
  regenerate Help with `swift run minions help-corpus`.
- Never commit weights (`models/` is gitignored), secrets or build output.

## License

Apache 2.0 (`LICENSE`), source only; model weights keep their own licenses (`NOTICE`).
