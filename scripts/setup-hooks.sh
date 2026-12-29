#!/usr/bin/env bash
# Point git at the repo's hooks. Run once on every clone; scripts/agent also does it.
set -e
cd "$(dirname "$0")/.."
git config core.hooksPath .githooks
echo "hooks active: no commits or pushes to main, conventional commit messages"
