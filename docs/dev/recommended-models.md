# Recommended models (hf-onboarding, D-136)

`RecommendedModels` (MinionsEngine) lists the team's models with one `ModelManifest` each,
pinned to a commit of the private repo `FiditeNemini/mlx-minions`; each model is a folder, and
each mirror template carries it: `https://huggingface.co/FiditeNemini/mlx-minions/resolve/{revision}/<Folder>/{path}`.

Setup (`TeamModelsSection`, `SetupModel+Team`) downloads them through `ModelStore` with a
`URLSessionRangeFetcher` whose token closure reads the Keychain entry `huggingface.token`.
`HubAuthorization` sends `Bearer <token>` only over HTTPS to huggingface.co and strips it from
any redirect to another host (the Hub redirects file downloads to its CDN).

## Publishing a new set

1. Stage the folders (file links are fine) and `hf upload-large-folder FiditeNemini/mlx-minions <dir> --private`.
2. Note the repo commit (`HfApi().model_info(repo).sha`).
3. Hash each local folder into a manifest (path, size, sha256 for every non-hidden file) with
   that revision and the folder's mirror template, as `ModelStore.manifest(for:id:revision:mirrors:)`
   does, and replace `manifestsJSON` in `RecommendedModels.swift`; update the entries' roles and
   memory guidance. `RecommendedModelsTests` checks they decode, validate and point at the folder.
