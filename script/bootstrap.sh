#!/bin/sh
set -eu

mkdir -p .tmp .solc .home
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"

solc_path=".solc/solc-0.8.28"
solc_sha="9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25"
if [ ! -x "$solc_path" ]; then
    curl --fail --location --silent --show-error --max-time 90 \
        'https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/solc-linux-amd64-v0.8.28+commit.7893614a' \
        -o "$solc_path"
fi
printf '%s  %s\n' "$solc_sha" "$solc_path" | sha256sum --check
chmod +x "$solc_path"

if [ ! -f lib/reactive-lib/src/abstract-base/AbstractReactive.sol ]; then
    forge install Reactive-Network/reactive-lib@v0.1.1 --no-git
fi
