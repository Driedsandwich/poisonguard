# PoisonGuard
Reactive Network hackathon entry for **Set It and Forget It**.

PoisonGuard watches ERC-20 transfer logs involving one wallet on Base Sepolia, Ethereum Sepolia and Unichain Sepolia. Address poisoning puts lookalike recipients in a wallet's history through zero-value transfers, dust or fabricated token logs. When a recipient shares the configured leading and trailing hex digits of a known contact, PoisonGuard asks the vaults on all three chains to block future sends to that address. A read-only CLI and MCP server give people and agents the match and its transaction evidence before they send.

## Why Reactive Network

One ReactVM instance keeps the contact list and evaluates logs from three chains. Reactive Network subscribes to the source events and routes the resulting callbacks to each vault. The owner can run this continuously with funded contracts and no service to host. A cron job or keeper would need its own cross-chain log ingestion, shared state, sender credentials and reliable delivery to each vault. Here the detection and callback decisions execute in the ReactVM, and the vaults authorize the Reactive callback proxies and the specific RVM ID.

```mermaid
flowchart LR
    A["Base Sepolia<br/>Transfer, AddressBook, Vault Sent"]
    B["Ethereum Sepolia<br/>Transfer, AddressBook, Vault Sent"]
    C["Unichain Sepolia<br/>Transfer, AddressBook, Vault Sent"]
    S["Lasna<br/>Registers 15 subscriptions"]
    R["ReactVM<br/>Contact set and lookalike detection"]
    A --> R
    B --> R
    C --> R
    S --> R
    R -->|"Deny or trust update"| VA["Base Sepolia<br/>Proxy → vault"]
    R -->|"Deny or trust update"| VB["Ethereum Sepolia<br/>Proxy → vault"]
    R -->|"Deny or trust update"| VC["Unichain Sepolia<br/>Proxy → vault"]
    VA --> T["Read-only CLI and MCP"]
    VB --> T
    VC --> T
```

## How the guard works

- Each chain has two `Transfer` filters with a wildcard emitter, one for the owner in topic 1 and one for the owner in topic 2. The designated AddressBook on that chain emits owner-authorized `Trusted` and `Untrusted` events. A successful owner-authorized token call commits a `Sent` event from the designated vault.
- For an unknown address, the ReactVM looks for a trusted address with the same configured leading and trailing nibble counts. Defaults are 4 and 4. Matching treats the address as 20 bytes, so hex letter case has no effect. At most 64 addresses can be trusted. If an addition is rejected at capacity, remove an entry and submit the addition again.
- Wildcard `Transfer` logs are detection inputs. The ReactVM learns from successful owner-authorized vault sends to non-lookalike addresses with an amount strictly above the chain's threshold. An arbitrary token can claim a transfer from any owner in its logs, so autonomous trust requires the vault's independent authorization. A direct transfer can be followed by an explicit AddressBook entry. An owner removal also suspends learning for that address until it is explicitly trusted again.
- For each new matching origin log, the ReactVM emits three `deny` callbacks. The destination vault checks both the configured callback proxy and the RVM ID. Each vault can block future ERC-20 sends as soon as its callback arrives. The owner can lift an active denial after the timestamp delay. Duplicate delivery preserves the first active denial and does not reset the delay. The vault retains the last admitted denial's evidence after lifting.
- The ReactVM also fans out versioned trust updates. Vaults preserve the newest received update for each address and expose the number of revisions received. The CLI uses these mirrors because the Lasna contract instance does not hold the ReactVM's learned state.

| Reason | Event that matched |
| --- | --- |
| 1 | A zero-value `Transfer` named the owner as sender. |
| 2 | A `Transfer` named the owner as recipient. |
| 3 | A positive-value `Transfer` named the owner as sender. Its amount and named sender come from the emitting contract. |
| 4 | An owner-authorized vault send named a lookalike recipient. |

## Local setup

From the repository root on Linux amd64, put Foundry on `PATH` and use Node.js 22.18 or newer. The bootstrap script installs the official `reactive-lib` tag `v0.1.1` and verifies the Solidity 0.8.28 binary from solc-bin. The compiler and temporary files stay in the repository. The library's pinned forge-std dependency provides Foundry test helpers.

```sh
mkdir -p .tmp .solc .home
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"
./script/bootstrap.sh
forge build --offline
forge test --offline --isolate --gas-report --color never -vv
npm ci --cache "$PWD/.tmp/npm-cache"
npm run typecheck
npm run test:tools
```

The Solidity tests use a mock subscription service and three mock proxies. They cover synthetic zero-value `transferFrom`, dust and forged-log inputs, nibble boundaries, enrollment and removal, three-chain routing, callback authorization, timestamp expiry, replay, debt, and the vault balance invariant. The Node tests mock RPC responses and exercise the actual CLI and MCP stdio protocol. Local validation uses no testnet RPC or wallet.
The static analysis findings are recorded in [docs/slither.md](docs/slither.md).

## Gas measurements

Measured locally with Forge 1.10.0 and Solidity 0.8.28, optimizer 200 runs, using independent calls under `--isolate`. The benchmark calls use Forge's last-call gas snapshots. They include the local transaction gas accounting and exclude the cost of live Reactive routing and callback proxy execution.

| Operation | Measured gas |
| --- | ---: |
| `react()` with 64 trusted addresses, last entry matches, three deny callbacks emitted | 244,521 |
| `react()` with 64 trusted addresses and no match | 188,419 |
| `deny()` adding the first active entry, positive origin amount | 232,725 |
| `deny()` receiving an exact replay | 30,539 |
| `syncTrust()` adding the first mirrored entry | 163,184 |

```sh
forge test --offline --isolate --color never --match-test testGas -vv
```

Each callback requests 300,000 gas. The measured detection paths are within the supplied 900,000 Reactive execution limit. A live run is needed to measure receipt gas and end-to-end latency.

## Deploy and fund the testnet stack

`config/chains.json` records the supplied network IDs, destination callback proxies, Lasna RPC and Base/Ethereum Sepolia lREACT faucets. The deployment scripts check chain IDs and the presence of the relevant endpoint code. The official library's default service address is used on Lasna.

1. Set the RPC URLs from `config/env.sample`. Set `OWNER_ADDRESS` to the wallet to monitor. Set `DEPLOYER_PRIVATE_KEY` to a dedicated Reactive deployer with testnet native funds on all four chains. Use it for all endpoint deployments and the Lasna deployment so the RVM IDs agree. Give the owner a small testnet balance for address-book changes and vault sends. Obtain Lasna lREACT using the testnet faucet information in `config/chains.json`. Exact fees and live faucet behavior are unverified.
2. Set `PREFIX_DIGITS` and `SUFFIX_DIGITS` once for all four deployments, or omit them for 4 and 4. `DENIAL_DELAY_SECONDS` defaults to 86400. Set it before the vault deployments. Run these three endpoint deployments from the repository root. Record each `AddressBook` and `PoisonGuardVault` address in its chain's `*_BOOK_ADDRESS` and `*_VAULT_ADDRESS` variables.

   ```sh
   forge script script/Deploy.s.sol:DeployEndpoints --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployEndpoints --rpc-url ethereum_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployEndpoints --rpc-url unichain_sepolia --broadcast
   ```
3. Set `BASE_LEARN_ABOVE`, `ETHEREUM_LEARN_ABOVE` and `UNICHAIN_LEARN_ABOVE` in raw ERC-20 units. Zero is allowed and learns only from positive amounts. Deploy the detector and save its address in `REACTIVE_ADDRESS`.

   ```sh
   forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
   ```
4. Before generating origin events, fund the Reactive contract in lREACT and the three vaults in each chain's native test ETH. Set `REACTIVE_TOPUP` and `VAULT_TOPUP` in wei. The script deposits native funding into the contract and calls the official `coverDebt()` when its vendor reports an amount due. It can also be run with the top-up unset to pay existing debt from the contract's balance.

   ```sh
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url lasna --broadcast
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url base_sepolia --broadcast
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url ethereum_sepolia --broadcast
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url unichain_sepolia --broadcast
   ```
5. Use the owner account to call `AddressBook.setTrusted(contact, true)` after the subscriptions exist. Use `setTrusted(contact, false)` to remove a contact. Watch for the new trust revision on all three vaults before using it. An owner can fund a vault by transferring ERC-20 to its address, call `send(token, recipient, amount)` to spend, and call `lift(recipient)` once the delay elapses.

All broadcast commands are for the operator. To simulate a forge deployment or demo script against a testnet RPC first, omit `--broadcast`. `config/env.sample` lists variable names. Use the shell environment for keys and RPCs.

## Demo and evidence

Use a fresh demo stack with `PREFIX_DIGITS=2` and `SUFFIX_DIGITS=2`. The demo uses two fixed example addresses and a disposable token with no market value. The preparation script creates the token with a vault balance and marks the first example address trusted. The trigger produces an ordinary owner-authorized vault send to the similar fixture. The Solidity suite provides the zero-value, dust and fabricated-log cases locally.

1. Set `OWNER_PRIVATE_KEY`, `DEMO_BOOK_ADDRESS` and `DEMO_VAULT_ADDRESS` for Base Sepolia. Run preparation, save the returned token address as `DEMO_TOKEN_ADDRESS` and wait for trust updates on all three vaults.

   ```sh
   forge script script/Demo.s.sol:PrepareDemo --rpc-url base_sepolia --broadcast
   npm run --silent check -- 0x127654000000000000000000000000000000bb55
   ```

   Before the trigger, the check should return `review` for the matched 2+2 address.
2. Trigger a one-unit transfer of the disposable token. Record the vault `Sent` transaction hash. Find the associated ReactVM reaction with three `Callback` events and the three destination receipts with `Denied` events.

   ```sh
   forge script script/Demo.s.sol:TriggerDemo --rpc-url base_sepolia --broadcast
   ```
3. Run the check again for the similar address. Once the callbacks have arrived it should return `denied` and include the origin hash. Demonstrate that the next transfer would revert with a read-only simulation.

   ```sh
   cast call "$DEMO_VAULT_ADDRESS" 'send(address,address,uint256)' \
     "$DEMO_TOKEN_ADDRESS" 0x127654000000000000000000000000000000bb55 1 \
     --from "$OWNER_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
   ```
4. Set `ORIGIN_CHAIN_ID` and the five receipt hashes in `config/env.sample`, then run `npm run --silent proof`. It correlates three callback payloads with destination evidence and prints receipt gas, timestamps and origin-to-destination timestamp deltas. This requires the RPCs to serve all five receipts, including the ReactVM receipt through the configured Lasna RPC. If Lasna RPC does not serve it, record the ReactVM transaction and callback events directly from the explorer along with the destination receipts. Cross-chain timestamps are coarse evidence and can reflect chain clock differences.

| Video time | Show |
| --- | --- |
| 0:00–0:25 | The two example addresses and the preflight CLI match. |
| 0:25–0:55 | The source `Sent` transaction and its hash. |
| 0:55–1:35 | The Lasna reaction, three destinations and the three `Denied` receipts. |
| 1:35–2:15 | The vault simulation reverting and MCP `explain` showing the contact, digit counts and origin hash. |
| 2:15–2:40 | The elapsed-time lift policy, the README instructions and the repo URL. |

For submission, publish the repo, contract addresses, origin/reaction/destination transaction hashes, and a video under three minutes. Live deployment, receipt collection and recording are pending. The 2+2 fixture uses static addresses, so there is no CREATE2 search timing.

## CLI and MCP

Set the three destination RPC variables and vault addresses. The tools need no signing key, trust indexer, or Lasna RPC. They pin the reads on each vault to a single block and show missing RPCs, gaps in trust revisions, and disagreements among the chain snapshots.

```sh
npm link
poisonguard check 0x127654000000000000000000000000000000bb55
```

From the repo root, `npm run --silent check -- <address>` also works. The CLI emits JSON and exits with 0 for `no_alert_observed`, 1 for `denied` or `review`, and 2 for invalid input. A match or incomplete/conflicting trust mirrors requires review. `no_alert_observed` describes the returned snapshots.

An MCP host can launch Node with the absolute path to `tools/mcp.ts`. Set the six read-only RPC and vault variables in the host environment.

```json
{
  "mcpServers": {
    "poisonguard": {
      "command": "node",
      "args": ["/absolute/path/to/poisonguard/tools/mcp.ts"]
    }
  }
}
```

| Tool | Input | Result |
| --- | --- | --- |
| `check_recipient` | `address` | Denial state, trust revisions and closest contacts on all vaults. |
| `list_denied` | Optional `offset` and `limit` | Active denials and evidence per chain, with per-chain offsets for more results. |
| `explain` | `address` | Latest evidence held by each vault, including the matched address, digit counts, reason, source chain, token, amount, transaction hash and log index. |

Have agents call `check_recipient` with the full recipient address before producing a transaction. For a first transfer, confirm the full address with the recipient through a trusted channel.

## Limits

- Enforcement covers ERC-20 sends through the vaults. Ordinary wallet transfers and spending through other contracts are outside that boundary. A transfer that has already settled cannot be recalled.
- Detection and delivery are asynchronous. A first send can settle before its callback, which is why new recipients should be checked first. Trust and denials can be at different stages on different chains.
- Visible prefixes and suffixes are a heuristic. Shorter settings increase false positives. A near match may be legitimate, and addresses outside the configured pattern can still be misleading. Exact trusted addresses are exempt.
- Wildcard token logs can be fabricated. They can trigger denials and consume delivery resources. The evidence records what log the detector observed. Asset behavior depends on the owner choosing genuine tokens, and the learning threshold is a raw integer that does not normalize decimals or value.
- Trust is capped at 64. Updates for a contact from the same chain are ordered by block and log position. Conflicting address-book instructions across chains are applied in Reactive delivery order. Use one address book for conflicting updates to a given contact.
- Contracts need balances for billing. Outstanding Reactive debt can stop reaction, and outstanding vault debt can stop delivery on that chain. The local model verifies resumption after settlement. Live retry behavior and recovery of missed trust revisions remain unverified. Matching trust counters reflect the observed revisions and can miss updates still in flight.
- A denial survives until the owner lifts it on that vault after its release timestamp. A distinct observation can block the address again. Callback identity is scoped to the deployer's RVM ID, so reserve that deployer for this stack.
