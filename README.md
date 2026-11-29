# PoisonGuard
Reactive Network hackathon entry for **Set It and Forget It**.

PoisonGuard watches ERC-20 transfer logs involving one wallet on Base Sepolia, Ethereum Sepolia and Unichain Sepolia. Address poisoning puts lookalike recipients in a wallet's history through zero-value transfers, dust or fabricated token logs. A vault checks its local copy of the trusted contacts before sending. When the ReactVM observes a lookalike, it also asks the three vaults to deny that address and record the observation. A read-only CLI and MCP server give people and agents the match and transaction evidence before they send.

## Why Reactive Network

One ReactVM instance keeps the contact list and evaluates logs from three chains. Reactive Network subscribes to the source events and routes the resulting callbacks to each vault. The owner can run this continuously with funded contracts and no service to host. A cron job or keeper would need its own cross-chain log ingestion, shared state, sender credentials and reliable delivery to each vault. Here the detection and callback decisions execute in the ReactVM, and the vaults authorize the Reactive callback proxies and the specific RVM ID.

```mermaid
flowchart LR
    A["Base Sepolia<br/>Transfer, AddressBook, Sent, DenialLifted"]
    B["Ethereum Sepolia<br/>Transfer, AddressBook, Sent, DenialLifted"]
    C["Unichain Sepolia<br/>Transfer, AddressBook, Sent, DenialLifted"]
    S["Lasna<br/>Registers 18 subscriptions"]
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
- Before sending, each vault checks active denials, then compares unknown recipients against all contacts in its trust mirror. An address with matching digits reverts with `LookalikeRecipient(recipient, matched)` even before a `deny` arrives. To send to a legitimate lookalike, explicitly trust the full address through the AddressBook and wait for the mirror. Any active denial still needs to be lifted.
- Each admitted observation emits three `deny` callbacks, at most once per recipient until a lift, once per origin chain and transaction, and four times per origin chain and block. The first otherwise eligible observation above the block cap emits `DenialSuppressed`. Each vault authenticates the callback proxy and RVM ID. The owner can lift an active denial after the timestamp delay. `DenialLifted` for the latest denial generation makes the recipient eligible again in the ReactVM. Repeat deliveries preserve the first active denial's evidence and release timestamp. The vault retains that evidence after lifting.
- The ReactVM also fans out versioned trust updates. Vaults preserve the newest received update for each address and expose the number of revisions received. On Lasna, the Reactive Network instance's learned-state getters `trustVersion()` and `trustedCount()` return `0`, and `isTrusted()` and `manuallyUntrusted()` return `false`. The learned state lives in the ReactVM. The CLI reads the vault mirrors.

| Reason | Event that matched |
| --- | --- |
| 1 | A zero-value `Transfer` named the owner as sender. |
| 2 | A `Transfer` named the owner as recipient. |
| 3 | A positive-value `Transfer` named the owner as sender. Its amount and named sender come from the emitting contract. |
| 4 | An owner-authorized vault send named a lookalike recipient. |

## Local setup

Put Foundry on `PATH` and use Node.js 22.18 or newer. From the repository root, the bootstrap script installs `reactive-lib` tag `v0.1.1` with its pinned forge-std dependency. Foundry selects Solidity 0.8.28 from `foundry.toml`.

```sh
mkdir -p .tmp
export TMPDIR="$PWD/.tmp"
export FOUNDRY_CACHE_PATH="$PWD/cache"
./script/bootstrap.sh
forge build
forge test --isolate --gas-report --color never -vv
npm ci --cache "$PWD/.tmp/npm-cache"
npm run typecheck
npm run test:tools
```

If the compiler cache is read-only, install a Solidity 0.8.28 binary for your platform in `.tools` and pass `--use "$PWD/.tools/solc-0.8.28"` to Forge. The Linux amd64 solc-bin binary at commit `7893614a` has SHA-256 `9a0fb7e0db2c0641dbae1c5cc645dc686820c83af516226abb1c0a2f76636f25`.

The Solidity tests use a mock subscription service and callback proxies. They feed actual recorded logs into `react()`, cover the vault preflight, rate limits and delayed lifts, and run the deployment, billing and demo scripts on simulated chain IDs. The mock proxy subtracts a fixed overhead from the callback limit and calls `pay()` after successful delivery. Its fee is fixed for testing. The Node tests mock RPC responses and exercise the CLI, MCP stdio and evidence report. Local validation uses no testnet RPC or wallet.
The static analysis findings are recorded in [docs/slither.md](docs/slither.md).

## Gas measurements

Measured locally with Forge 1.10.0 and Solidity 0.8.28, optimizer 200 runs, using independent calls under `--isolate`. The benchmark calls use Forge's last-call gas snapshots. They include the local transaction gas accounting and exclude the cost of live Reactive routing and callback proxy execution.

| Operation | Measured gas |
| --- | ---: |
| `react()` with 64 trusted addresses, last entry matches, three deny callbacks emitted | 291,987 |
| `react()` with 64 trusted addresses and no match | 195,263 |
| `deny()` adding the first active entry, positive origin amount | 255,422 |
| `deny()` receiving an exact replay | 30,374 |
| `syncTrust()` adding the first mirrored entry | 163,206 |

```sh
forge test --offline --isolate --color never --match-test testGas -vv
```

Each callback requests a 1,000,000 gas limit. The destination receives the remaining budget after proxy overhead, and billing uses gas consumed. The benchmark checks the 900,000 gas limit for the measured `react()` paths. Live receipt gas and end-to-end latency are unverified.

## Deploy and fund the testnet stack

`config/chains.json` records the supplied network IDs, destination callback proxies, Lasna RPC and Base/Ethereum Sepolia lREACT faucets. The supplied network table lists Base Sepolia (84532), Ethereum Sepolia (11155111), Unichain Sepolia (1301) and Lasna (5318007) as eligible origins and destinations. This stack routes among the three Sepolia networks and deploys the Reactive subscription contract on Lasna. The deployment scripts check chain IDs and endpoint code. The stack uses reactive-lib's default Lasna service at `0x0000000000000000000000000000000000fffFfF`. The supplied review also records code at `0x8888888888888888888888888888888888888888`.

1. Set the RPC URLs from `config/env.sample`. Set `OWNER_ADDRESS` to the wallet to monitor. Use a separate, dedicated `DEPLOYER_PRIVATE_KEY` with testnet native funds on all four chains. Use it for all endpoints and the Lasna deployment so the RVM IDs agree. Give the owner a small testnet balance for address-book changes and vault sends. The Base and Ethereum Sepolia faucet addresses are in `config/chains.json`. Exact fees and live faucet behavior are unverified.
2. For the submission demo, set `PREFIX_DIGITS=2` and `SUFFIX_DIGITS=2` for this single stack. The deployment scripts use 4 and 4 when these variables are omitted. `DENIAL_DELAY_SECONDS` defaults to 86400. Optionally set `VAULT_INITIAL_FUNDING` in wei to fund each vault during deployment. Run the three endpoint deployments and record each `AddressBook` and `PoisonGuardVault` address in its chain's `*_BOOK_ADDRESS` and `*_VAULT_ADDRESS` variables.

   ```sh
   forge script script/Deploy.s.sol:DeployEndpoints --rpc-url base_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployEndpoints --rpc-url ethereum_sepolia --broadcast
   forge script script/Deploy.s.sol:DeployEndpoints --rpc-url unichain_sepolia --broadcast
   ```
3. Set `BASE_LEARN_ABOVE`, `ETHEREUM_LEARN_ABOVE` and `UNICHAIN_LEARN_ABOVE` in raw ERC-20 units. Zero is allowed and learns only from positive amounts. Optionally set `REACTIVE_INITIAL_FUNDING` in wei of lREACT. Deploy the detector and save its address in `REACTIVE_ADDRESS`.

   ```sh
   forge script script/Deploy.s.sol:DeployReactive --rpc-url lasna --broadcast
   ```

   If the Lasna script simulation fails before broadcast, use `./script/lasna.sh deploy` for a direct `forge create --broadcast`. It uses the same route arguments, signer and initial funding. Set `REACTIVE_DEPLOY_GAS_LIMIT` if the RPC cannot estimate the deployment and you have a suitable limit. If a prior attempt broadcast a transaction, inspect its receipt before retrying. Check the deployed contract in Lasna Reactscan for all 18 subscriptions before adding contacts. The local mock verifies all 18 filters. Lasna's live per-contract limit and subscription charges remain unverified.
4. Before generating origin events, check the Reactive lREACT balance and the three vaults' native test ETH balances. Keep the demo balances small and monitor both balances and vendor debt. Set `REACTIVE_TOPUP` and `VAULT_TOPUP` in wei as needed. The script deposits native funding and calls `coverDebt()` when its vendor reports an amount due. With no top-up it pays existing debt from the contract's balance.

   ```sh
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url lasna --broadcast
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url base_sepolia --broadcast
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url ethereum_sepolia --broadcast
   forge script script/Billing.s.sol:FundAndCoverDebt --rpc-url unichain_sepolia --broadcast
   ```

   If the Lasna billing simulation fails before broadcast, use `./script/lasna.sh fund` for a native transfer of `REACTIVE_TOPUP` and, when debt is due, `./script/lasna.sh cover-debt`. Both send directly with `cast send`.
5. Use the owner account to call `AddressBook.setTrusted(contact, true)` after the subscriptions exist. Use `setTrusted(contact, false)` to remove a contact. Watch for the new trust revision on all three vaults before using it. An owner can fund a vault by transferring ERC-20 to its address, call `send(token, recipient, amount)` to spend, and call `lift(recipient)` once the delay elapses.

All broadcast commands are for the operator. To simulate a forge deployment or demo script against a testnet RPC first, omit `--broadcast`. `config/env.sample` lists variable names. Use the shell environment for keys and RPCs.

## Demo and evidence

Use the 2+2 stack deployed above. The demo uses two fixed example addresses and a disposable token. Preparation mints a balance to the Base Sepolia vault and marks the first address trusted. The deployer triggers a zero-value `transferFrom` naming the owner as sender and the lookalike as recipient.

1. Set `OWNER_PRIVATE_KEY` for the monitored wallet. Run preparation, save the returned token address as `DEMO_TOKEN_ADDRESS`, and wait for trust updates on all three vaults. The CLI uses the same vault addresses as the deployment scripts.

   ```sh
   export DEMO_VAULT_ADDRESS="$BASE_VAULT_ADDRESS" DEMO_BOOK_ADDRESS="$BASE_BOOK_ADDRESS"
   forge script script/Demo.s.sol:PrepareDemo --rpc-url base_sepolia --broadcast
   npm run --silent check -- 0x127654000000000000000000000000000000bb55
   ```

   Before the trigger, the check should return `review` for the matched 2+2 address.
2. Trigger the zero-value transfer. Record the token `Transfer` transaction hash. The recipient receives zero tokens. Find the three destination receipts with `Denied` events and, when available, the associated ReactVM reaction with three `Callback` events.

   ```sh
   forge script script/Demo.s.sol:TriggerDemo --rpc-url base_sepolia --broadcast
   ```
3. Run the check again for the similar address after all three `Denied` events arrive. It should return `denied` and include the origin hash. Show the vault rejecting a one-unit send with a read-only simulation.

   ```sh
   cast call "$DEMO_VAULT_ADDRESS" 'send(address,address,uint256)' \
     "$DEMO_TOKEN_ADDRESS" 0x127654000000000000000000000000000000bb55 1 \
     --from "$OWNER_ADDRESS" --rpc-url "$BASE_SEPOLIA_RPC_URL"
   ```
4. Set `ORIGIN_CHAIN_ID=84532`, `ORIGIN_TX_HASH`, and the three `*_CALLBACK_TX_HASH` variables from `config/env.sample`, then run `npm run --silent proof`. If you also have a ReactVM receipt hash, set `LASNA_REACTION_TX_HASH` and `LASNA_RPC_URL`. The report matches the configured vaults' `Denied` events by origin, recipient, matched contact, reason and log index. If the reaction receipt or matching callback events are unavailable, the report uses `evidenceSource: "destination_events"` and reports receipt gas and timestamps from the origin and three destinations. Reaction data and callback gas limits are `null` in this mode. Cross-chain timestamp deltas can reflect chain clock differences.

| Video time | Show |
| --- | --- |
| 0:00–0:25 | The two example addresses and the preflight CLI match. |
| 0:25–0:55 | The zero-value `Transfer` and its source transaction hash. |
| 0:55–1:35 | The three destination `Denied` receipts and the Lasna reaction, if available. |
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

Run `poisonguard explain <address>` for each vault's latest stored evidence. With `*_CALLBACK_TX_HASH` set, the CLI also reads that chain's receipt and explains the matching `Denied` event without Lasna RPC. From the repo root, use `node tools/cli.ts explain <address>`.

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
- Detection and delivery are asynchronous. The local send check depends on the trust updates that reached that vault. Before its first relevant update, a vault can miss a lookalike until a denial arrives. A vault whose mirror temporarily exceeds 64 entries refuses unknown recipients with `TrustMirrorOverCapacity` until removals arrive. Trust and denials can be at different stages on different chains.
- Visible prefixes and suffixes are a heuristic. Shorter settings increase false positives. A near match may be legitimate, and addresses outside the configured pattern can still be misleading. Exact trusted addresses are exempt.
- Wildcard token logs can be fabricated. Each matching log can still require a `react()` invocation paid in lREACT, including bursts from a single origin transaction. Each admitted observation can produce three callbacks, with one admission per origin transaction and at most four per origin chain and block. Competing lookalikes can exhaust that block's allowance, so a genuine observation can be suppressed. `DenialSuppressed` is emitted once per capped source block when suppression first occurs. The evidence identifies the observed log. The learning threshold is a raw token amount.
- Trust is capped at 64. Updates for a contact from the same chain are ordered by block and log position. Conflicting address-book instructions across chains are applied in Reactive delivery order. Use one address book for conflicting updates to a given contact.
- Contracts need balances for billing. Outstanding Reactive debt can stop reaction, and outstanding vault debt can stop delivery on that chain. The local model verifies resumption after settlement. Live retry behavior and recovery of missed trust revisions remain unverified. Matching trust counters reflect the observed revisions and can miss updates still in flight.
- A denial survives until the owner lifts it on that vault after its release timestamp. Once the ReactVM receives a lift for the current generation, an eligible observation from a new origin transaction can block the address again. If every denial callback or current lift is missed, the ReactVM can keep suppressing further denials for that address. Callback identity is scoped to the deployer's RVM ID.
- The local model registers 18 subscriptions. The live Lasna subscription count, per-contract limit and fees remain unverified. Verify all subscriptions in Reactscan after deployment. Standard RPC and WebSocket access to ReactVM logs also remains unverified. The evidence tools can use destination receipts independently.
