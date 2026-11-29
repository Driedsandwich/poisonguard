#!/bin/sh
set -eu

action=${1:-}
case "$action" in
    deploy|fund|cover-debt) ;;
    *) echo 'Usage: script/lasna.sh deploy|fund|cover-debt' >&2; exit 2 ;;
esac

: "${LASNA_RPC_URL:?Set LASNA_RPC_URL}"
: "${DEPLOYER_PRIVATE_KEY:?Set DEPLOYER_PRIVATE_KEY}"
service=0x0000000000000000000000000000000000fffFfF
if [ "$(cast chain-id --rpc-url "$LASNA_RPC_URL")" != 5318007 ] ||
   [ "$(cast code --rpc-url "$LASNA_RPC_URL" "$service")" = 0x ]; then
    echo 'Expected Lasna (5318007) with the reactive-lib service contract.' >&2
    exit 1
fi

if [ "$action" = deploy ]; then
    : "${OWNER_ADDRESS:?Set OWNER_ADDRESS}"
    base="(84532,${BASE_BOOK_ADDRESS:?},${BASE_VAULT_ADDRESS:?},${BASE_LEARN_ABOVE:?})"
    ethereum="(11155111,${ETHEREUM_BOOK_ADDRESS:?},${ETHEREUM_VAULT_ADDRESS:?},${ETHEREUM_LEARN_ABOVE:?})"
    unichain="(1301,${UNICHAIN_BOOK_ADDRESS:?},${UNICHAIN_VAULT_ADDRESS:?},${UNICHAIN_LEARN_ABOVE:?})"
    set --
    if [ -n "${REACTIVE_DEPLOY_GAS_LIMIT:-}" ]; then
        set -- --gas-limit "$REACTIVE_DEPLOY_GAS_LIMIT"
    fi
    exec forge create src/PoisonGuardReactive.sol:PoisonGuardReactive --broadcast \
        --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY" \
        --value "${REACTIVE_INITIAL_FUNDING:-0}" "$@" --constructor-args \
        "$OWNER_ADDRESS" "${PREFIX_DIGITS:-4}" "${SUFFIX_DIGITS:-4}" "[$base,$ethereum,$unichain]"
fi

: "${REACTIVE_ADDRESS:?Set REACTIVE_ADDRESS}"
if [ "$(cast code --rpc-url "$LASNA_RPC_URL" "$REACTIVE_ADDRESS")" = 0x ]; then
    echo 'REACTIVE_ADDRESS must be a deployed contract on Lasna.' >&2
    exit 1
fi

if [ "$action" = fund ]; then
    : "${REACTIVE_TOPUP:?Set REACTIVE_TOPUP in wei}"
    exec cast send --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY" \
        "$REACTIVE_ADDRESS" --value "$REACTIVE_TOPUP"
fi
exec cast send --rpc-url "$LASNA_RPC_URL" --private-key "$DEPLOYER_PRIVATE_KEY" \
    "$REACTIVE_ADDRESS" 'coverDebt()'
