#!/bin/zsh
# Builds data/ecdict.sqlite (scripts/build-ecdict.py) when it is missing or older than its builder or lists. Run by
# build.sh and by the iPhone app's build, which bundle it.
set -euo pipefail
cd "$(dirname "$0")/.."
/usr/bin/python3 scripts/build-ecdict.py --if-stale
