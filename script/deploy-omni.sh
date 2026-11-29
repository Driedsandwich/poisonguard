#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"

: "${BASE_SEPOLIA_RPC_URL:?Set BASE_SEPOLIA_RPC_URL}"
: "${ETHEREUM_SEPOLIA_RPC_URL:?Set ETHEREUM_SEPOLIA_RPC_URL}"
: "${UNICHAIN_SEPOLIA_RPC_URL:?Set UNICHAIN_SEPOLIA_RPC_URL}"
: "${LASNA_RPC_URL:?Set LASNA_RPC_URL}"
: "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}"
: "${OWNER_PRIVATE_KEY:?Set OWNER_PRIVATE_KEY}"
: "${OWNER_ADDRESS:?Set OWNER_ADDRESS}"
: "${BASE_LEARN_ABOVE:?Set BASE_LEARN_ABOVE in raw token units}"
: "${ETHEREUM_LEARN_ABOVE:?Set ETHEREUM_LEARN_ABOVE in raw token units}"
: "${UNICHAIN_LEARN_ABOVE:?Set UNICHAIN_LEARN_ABOVE in raw token units}"
: "${REACTIVE_INITIAL_FUNDING:?Set REACTIVE_INITIAL_FUNDING in wei of lREACT}"
: "${VAULT_INITIAL_FUNDING:?Set VAULT_INITIAL_FUNDING in wei per vault}"

fail() { printf '%s\n' "$*" >&2; exit 1; }

require_code() {
    local code
    code=$(cast code "$2" --rpc-url "$1")
    [[ -n "$code" && "$code" != 0x ]] || fail "Expected contract code at $2 on chain $3."
}

# Keep newly mined addresses and hashes even if a later stage fails.
update_manifest() {
    local updated
    updated=$(jq "$@" "$manifest")
    printf '%s\n' "$updated" > "$pending"
    mv -f "$pending" "$manifest"
}

create_contract() {
    local rpc=$1 contract=$2
    shift 2
    local args=(--broadcast --json --rpc-url "$rpc" --private-key "$DEPLOYER_PRIVATE_KEY")
    if [[ -n "${SOLC_PATH:-}" ]]; then
        args+=(--use "$SOLC_PATH")
    fi
    forge create "$contract" "${args[@]}" "$@"
}

record_creation() {
    local output=$1 kind=$2 network=$3
    deployed_address=$(jq -er '.deployedTo | strings | select(test("^0x[0-9a-fA-F]{40}$"))' <<< "$output")
    local tx
    tx=$(jq -er '.transactionHash | strings | select(test("^0x[0-9a-fA-F]{64}$"))' <<< "$output")
    update_manifest --arg kind "$kind" --arg network "$network" --arg address "$deployed_address" --arg tx "$tx" '
        if $kind == "reactive" then .reactive += {address: $address, deployTxHash: $tx}
        else .destinations[$network] += {($kind): $address, ($kind + "TxHash"): $tx} end'
}

send_transaction() {
    local rpc=$1 key=$2
    shift 2
    local receipt tx
    receipt=$(cast send --json --rpc-url "$rpc" --private-key "$key" "$@")
    tx=$(jq -er '.transactionHash | strings | select(test("^0x[0-9a-fA-F]{64}$"))' <<< "$receipt")
    if ! jq -e '.status == "0x1" or .status == "1" or .status == 1' <<< "$receipt" >/dev/null; then
        fail "Transaction $tx did not report success."
    fi
    printf '%s\n' "$tx"
}

config=config/chains.json
manifest=deployments/lasna-omni.json
prefix=${PREFIX_DIGITS:-4}
suffix=${SUFFIX_DIGITS:-4}
delay=${DENIAL_DELAY_SECONDS:-86400}
lasna_gas_price=${LASNA_GAS_PRICE:-100gwei}
networks=(baseSepolia ethereumSepolia unichainSepolia)
rpcs=("$BASE_SEPOLIA_RPC_URL" "$ETHEREUM_SEPOLIA_RPC_URL" "$UNICHAIN_SEPOLIA_RPC_URL")
thresholds=("$BASE_LEARN_ABOVE" "$ETHEREUM_LEARN_ABOVE" "$UNICHAIN_LEARN_ABOVE")

for cmd in forge cast jq; do command -v "$cmd" >/dev/null || fail "Install $cmd before deploying."; done
[[ ! -e "$manifest" ]] || fail "$manifest already exists. Inspect its transactions before starting another deployment."
[[ "$prefix" =~ ^[1-9][0-9]?$ && "$suffix" =~ ^[1-9][0-9]?$ ]] && (( prefix + suffix < 40 )) ||
    fail 'PREFIX_DIGITS and SUFFIX_DIGITS must be positive and sum to less than 40.'
[[ "$delay" =~ ^[1-9][0-9]*$ ]] && cast abi-encode 'delay(uint64)' "$delay" >/dev/null ||
    fail 'DENIAL_DELAY_SECONDS must be a positive uint64.'
for value in "$REACTIVE_INITIAL_FUNDING" "$VAULT_INITIAL_FUNDING"; do
    [[ "$value" =~ ^[1-9][0-9]*$ ]] && cast to-uint256 "$value" >/dev/null ||
        fail 'Initial funding amounts must be positive integers in wei.'
done
for value in "${thresholds[@]}"; do
    [[ "$value" =~ ^(0|[1-9][0-9]*)$ ]] && cast to-uint256 "$value" >/dev/null ||
        fail 'Learning thresholds must be unsigned integers in raw token units.'
done

owner=$(cast wallet address --private-key "$OWNER_PRIVATE_KEY")
deployer=$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")
[[ "$(printf '%s' "$owner" | tr '[:upper:]' '[:lower:]')" == "$(printf '%s' "$OWNER_ADDRESS" | tr '[:upper:]' '[:lower:]')" ]] ||
    fail 'OWNER_PRIVATE_KEY must belong to OWNER_ADDRESS.'

lasna_id=$(jq -er '.reactive.chainId' "$config")
system=$(jq -er '.reactive.systemContract' "$config")
[[ "$(cast chain-id --rpc-url "$LASNA_RPC_URL")" == "$lasna_id" ]] || fail "Expected Lasna ($lasna_id)."
require_code "$LASNA_RPC_URL" "$system" "$lasna_id"
for i in 0 1 2; do
    chain_ids[i]=$(jq -er --arg network "${networks[i]}" '.destinations[$network].chainId' "$config")
    proxies[i]=$(jq -er --arg network "${networks[i]}" '.destinations[$network].callbackProxy' "$config")
    [[ "$(cast chain-id --rpc-url "${rpcs[i]}")" == "${chain_ids[i]}" ]] || fail "Expected chain ${chain_ids[i]}."
    require_code "${rpcs[i]}" "${proxies[i]}" "${chain_ids[i]}"
done

mkdir -p deployments
pending=$(mktemp deployments/.lasna-omni.XXXXXX)
trap 'rm -f "$pending"' EXIT
initial=$(jq --arg owner "$owner" --arg deployer "$deployer" '{
    status: "deploying", owner: $owner, deployer: $deployer,
    reactive: (.reactive | {chainId, systemContract}), destinations
}' "$config")
(set -o noclobber; printf '%s\n' "$initial" > "$manifest") || fail "Could not create $manifest exclusively."

for i in 0 1 2; do
    printf 'Deploying AddressBook on %s\n' "${networks[i]}" >&2
    output=$(create_contract "${rpcs[i]}" src/AddressBook.sol:AddressBook --constructor-args "$owner")
    record_creation "$output" book "${networks[i]}"
    origins[i]="(${chain_ids[i]},$deployed_address,${thresholds[i]})"
done

printf 'Deploying PoisonGuardReactive on Lasna\n' >&2
lasna_args=(--gas-price "$lasna_gas_price")
if [[ -n "${REACTIVE_DEPLOY_GAS_LIMIT:-}" ]]; then
    lasna_args+=(--gas-limit "$REACTIVE_DEPLOY_GAS_LIMIT")
fi
output=$(create_contract "$LASNA_RPC_URL" src/PoisonGuardReactive.sol:PoisonGuardReactive "${lasna_args[@]}" \
    --constructor-args "$owner" "$prefix" "$suffix" "[${origins[0]},${origins[1]},${origins[2]}]")
record_creation "$output" reactive lasna
reactive=$deployed_address

for i in 0 1 2; do
    printf 'Deploying PoisonGuardVault on %s\n' "${networks[i]}" >&2
    output=$(create_contract "${rpcs[i]}" src/PoisonGuardVault.sol:PoisonGuardVault \
        --constructor-args "$owner" "${proxies[i]}" "$reactive" "$delay" "$prefix" "$suffix")
    record_creation "$output" vault "${networks[i]}"
    vaults[i]=$deployed_address
done

printf 'Registering the vaults on Lasna\n' >&2
tx=$(send_transaction "$LASNA_RPC_URL" "$OWNER_PRIVATE_KEY" --gas-price "$lasna_gas_price" \
    "$reactive" 'setVaults(address[3])' "[${vaults[0]},${vaults[1]},${vaults[2]}]")
update_manifest --arg tx "$tx" '.reactive.setVaultsTxHash = $tx'

# Fund the destination reserves before funding reactions that can queue callbacks.
for i in 0 1 2; do
    printf 'Funding the callback reserve on %s\n' "${networks[i]}" >&2
    tx=$(send_transaction "${rpcs[i]}" "$DEPLOYER_PRIVATE_KEY" --value "$VAULT_INITIAL_FUNDING" \
        "${proxies[i]}" 'depositTo(address)' "${vaults[i]}")
    update_manifest --arg network "${networks[i]}" --arg tx "$tx" '.destinations[$network].depositTxHash = $tx'
done
printf 'Funding the reactive reserve on Lasna\n' >&2
tx=$(send_transaction "$LASNA_RPC_URL" "$DEPLOYER_PRIVATE_KEY" --gas-price "$lasna_gas_price" \
    --value "$REACTIVE_INITIAL_FUNDING" "$system" 'depositTo(address)' "$reactive")
update_manifest --arg tx "$tx" '.reactive.depositTxHash = $tx | .status = "complete"'
printf '%s\n' "$manifest"
