#!/bin/sh
set -eu

mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"

if [ ! -f lib/reactive-lib/src/abstract-base/AbstractReactive.sol ]; then
    forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
fi
