#!/bin/sh
set -eu

mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"

if [ ! -f lib/reactive-lib-omni/src/base/AbstractReactive.sol ]; then
    forge install Reactive-Network/reactive-lib-omni@v0.1.0 --no-git
fi
