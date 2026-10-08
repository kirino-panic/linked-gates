#!/bin/zsh
# Fetches the third-party playback helper source (ungive/mediaremote-adapter, BSD-3-Clause) at the commit this project was built and tested against.
# It lives in vendor/ (git-ignored). Then run scripts/build-adapter.sh to compile it.
set -euo pipefail
cd "$(dirname "$0")/.."
PIN=73f14ab1568371e6e3c44063f21c34c5e2712c4d
DIR=vendor/mediaremote-adapter
if [[ ! -d $DIR/.git ]]; then mkdir -p vendor; git clone --quiet https://github.com/ungive/mediaremote-adapter $DIR; fi
git -C $DIR fetch --quiet origin
git -C $DIR checkout --quiet $PIN
echo "mediaremote-adapter at $(git -C $DIR rev-parse --short HEAD)"
