#!/usr/bin/env bash
# Advance the read-only reference submodules to their tracked upstream branch.
# Reference repos are STUDIED, not imported — adapt patterns into independent
# Swift in Sources/. After syncing, record each repo + pinned commit + licence
# in NOTES.md.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -f .gitmodules ]; then
  echo "No .gitmodules yet — reference submodules not wired."
  echo "Add one with: git submodule add <fork-url> Reference/<name> (see reference-code notes in NOTES.md)."
  exit 0
fi

echo "==> git submodule update --remote --merge"
git submodule update --init --remote --merge

echo "==> pinned commits:"
git submodule status
