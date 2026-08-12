# VM Bridger

`VMBridger` lets one bot transaction claim Yearn's Curve VoteMarket rewards on Arbitrum and bridge the resulting reward-token balances to Yearn's Fee Burner on Ethereum. Its read-only planner turns candidate claims into exact transaction calldata and a refundable bridge-fee budget. Yearn's yLockers Safe owns and upgrades the proxy; the bot cannot change custody, integrations, destinations, or bridge policy.

The project is a standalone Foundry repository using Solidity 0.8.36 and OpenZeppelin Contracts and Contracts Upgradeable [5.7.0](https://github.com/OpenZeppelin/openzeppelin-contracts/releases/tag/v5.7.0).

## Live integration

The integration was re-verified on 2026-08-12 against Stake DAO's current source, registry, and Arbitrum state.

| Role | Address |
| --- | --- |
| Current Curve VoteMarket on Arbitrum | [`0x8c2c…14D9`](https://arbiscan.io/address/0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9) |
| VoteMarket Bundler | [`0x6734…59c8`](https://arbiscan.io/address/0x67346f8b9B7dDA4639600C190DDaEcDc654359c8) |
| LaPoste TokenFactory on Arbitrum | [`0x9600…345e`](https://arbiscan.io/address/0x96006425Da428E45c282008b00004a00002B345e) |
| Yearn veCRV voter | [`0xF147…3934`](https://etherscan.io/address/0xF147b8125d2ef93FB6965Db97D6746952a133934) |
| Owner / current Arbitrum reward recipient | [`0x4444…ce4a`](https://app.safe.global/home?safe=arb1:0x4444AAAACDBa5580282365e25b16309Bd770ce4a) |
| Ethereum destination / Fee Burner | [`0xb911…1eE8`](https://etherscan.io/address/0xb911Fcce8D5AFCEc73E072653107260bb23C1eE8) |

Stake DAO's maintained [VoteMarket deployment table](https://github.com/stake-dao/contracts-monorepo/blob/a474527b6c2055952b8a20163244036bc1420acc/packages/votemarket/README.md#deployment-addresses) and [off-chain registry](https://github.com/stake-dao/offchain-registry/blob/ae157b682042254cb5fd70ca3e120d25906edb9b/data/address-book/address-book.json) identify `0x8c2c…` as the current Curve v2 platform. The older `0x5e5C…` deployment is not used. The contract behavior follows the maintained [VoteMarket claim implementation](https://github.com/stake-dao/contracts-monorepo/blob/a474527b6c2055952b8a20163244036bc1420acc/packages/votemarket/src/Votemarket.sol) and [Bundler bridge implementation](https://github.com/stake-dao/contracts-monorepo/blob/a474527b6c2055952b8a20163244036bc1420acc/packages/periphery/src/votemarket/bundler/Bridge.sol).

Live state also confirms that:

- Yearn's voter is protected and currently pays `0x4444…ce4a` on Arbitrum.
- `0x4444…ce4a` is a 2-of-5 Safe.
- The Bundler resolves to LaPoste `0xF000…01C2` and TokenFactory `0x9600…345e`.
- A real [Yearn claim transaction](https://arbiscan.io/tx/0xa025d24dc1ef483e0465aa7134346dddc6e1ae3be89c9e7b2b27f37ae51f5cce) paid 47 campaigns for the voter on 2026-08-06.
- The subsequent [manual Safe bridge](https://arbiscan.io/tx/0xd410b71840725dfb5fde29de5b9a436d3191789254216f7de67fbed0b77bfdff) approved LaPoste-wrapped tokens, converted them to 12 mainnet token addresses, paid the CCIP fee, and targeted `0xb911…1eE8`.

## Why this redesign

The previous contract could not execute the live bridge flow: its bridge entrypoint was non-payable, so it could not fund CCIP, and it approved the addresses supplied to the Bundler even though the Bundler expects mainnet-native addresses and pulls their TokenFactory wrappers on Arbitrum.

`getExecutionPlan` reads the supplied campaigns from VoteMarket, derives and deduplicates their `rewardToken` addresses, filters settled claims, and returns an exact call to `execute`. `execute` independently validates every token with TokenFactory, approves its wrapped balance, passes the corresponding mainnet address to the Bundler, and forwards `msg.value`. LaPoste refunds unused native value to the contract, which immediately refunds the caller.

`_validateRewardToken` is the trust boundary for that conversion. It proves the supplied Arbitrum token and derived mainnet token map back to each other in TokenFactory. It also rejects duplicates because each supplied wrapper bridges the contract's full balance; allowing the same balance twice would make the Bundler's second pull fail.

The operational address is an ERC-1967 UUPS proxy. Stake DAO points protected Yearn rewards at that stable proxy once, while the Safe can upgrade Yearn's implementation without changing the reward recipient. VoteMarket and the Bundler are stored configuration because either deployment can migrate; `setDependencies` updates the pair atomically and derives TokenFactory from the new Bundler so it cannot be mismatched.

## Bot flow

The normal weekly flow is one planning call followed by at most one state-changing call:

1. Discover candidate `(campaignId, epoch)` pairs off-chain from VoteMarket data.
2. Call `getExecutionPlan(claims)`.
3. If `claimsPending` is true but `recipientReady` is false, alert. The returned transaction is empty unless an existing
   reward balance can still be bridged safely.
4. If `data` is non-empty, simulate `{to: bridger, from: operator, data, value}`. The simulation returns
   `(claimsPaid, tokensBridged)`.
5. Send that exact transaction only when simulation succeeds and reports useful work.

```solidity
ExecutionPlan memory plan = bridger.getExecutionPlan(claims);

// RPC transaction fields supplied directly by the plan:
// to:    address(bridger)
// data:  plan.data
// value: plan.value
```

`getExecutionPlan` returns:

- `recipientReady`: whether VoteMarket currently routes Yearn voter rewards to this contract;
- `claimsPending`: whether any supplied claim is unclaimed, independently of recipient configuration;
- `bridgePending`: whether any derived wrapped token already has a balance to bridge;
- `value`: management's conservative bridge-fee budget, or zero when there is no executable work;
- `data`: exact `execute` calldata, or empty bytes when there is no executable work;
- the deduplicated Arbitrum reward tokens, corresponding mainnet-native tokens, and current balances.

`claimsPending` is an idempotency check, not full eligibility proof. Campaign timing, oracle validity, hooks, and
allowlists should remain part of off-chain campaign discovery. Simulation exercises the actual claim and bridge path.
`execute` revalidates everything and skips claims completed after planning, so stale or racing plans remain harmless.

The planner derives tokens from every supplied campaign, including settled claims, so it can produce bridge-only calldata
for balances already held by the proxy. Operators may still call `execute([], rewardTokens)` directly to recover an
unexpected canonical wrapper not represented by the current claim candidates. An empty reward-token list supports
claim-only runs. Supplying both arrays empty reverts.

### Destination gas policy

The bot does not choose or estimate destination execution gas. Arbitrum transaction estimation only covers the source transaction; it cannot reliably measure the later Ethereum `LaPoste.receiveMessage` call, whose work grows with the token count. LaPoste's [CCIP adapter](https://github.com/stake-dao/laposte/blob/c7c7d196a15cb6e91977b5a2b12b73c669838898/src/ccip/Adapter.sol#L76-L101) adds its own 50,000 base gas to the configured execution limit.

The proxy starts with `destinationGasLimit = 1_000_000`. The observed 12-token manual bridge used `644,136`, so the default leaves meaningful headroom for the same batch shape. The planner also starts with `bridgeFeeBudget = 1 ether`. This is a conservative budget rather than an exact quote because CCIP prices the message inside the bridge call. Only the Safe can update either policy; `getExecutionPlan` returns the current budget and LaPoste refunds the unused amount in the same transaction. If the budget becomes insufficient, simulation fails before the bot sends anything.

## Security model

- Only an owner-approved executor or the owner can call `execute`.
- Executors can only claim for the fixed Yearn voter.
- The destination chain is fixed to Ethereum (`1`).
- Executors cannot choose the L1 receiver; only the Safe owner can change it.
- Only the Safe can change destination execution gas or the planner's recommended fee budget.
- Only canonical TokenFactory wrappers can be bridged, and duplicate inputs revert explicitly.
- Token allowances are exact and consumed by each bridge rather than left unlimited.
- Bridge value comes only from the current call. Pre-existing native balance is retained for owner recovery.
- Excess bridge fee is refunded to the caller in the same transaction.
- The owner can add or revoke executors, repoint migrated integrations, and recover stranded ERC-20 or native assets.
- Ownership uses OpenZeppelin's two-step transfer flow.
- Ownership renunciation is disabled so governance recovery cannot be accidentally bricked.
- UUPS upgrades are authorized only by the Safe, implementation initializers are locked, and proxy initialization is atomic.

The Yearn voter and Ethereum destination chain remain fixed in bytecode. Before the Safe can repoint VoteMarket, the new deployment must already route that voter to the proxy; otherwise `setDependencies` reverts. A completely new VoteMarket deployment still controls its own protected-recipient mapping, so Stake DAO must migrate or configure the existing proxy address there before Yearn switches over.

## One-time deployment setup

Create `.env` from `.env.example` and set the bot EOA:

```sh
cp .env.example .env
# Set ARBITRUM_RPC_URL, OPERATOR, and PRIVATE_KEY.
```

`OWNER` defaults to the yLockers Safe, `L1_RECIPIENT` defaults to the Fee Burner, `DESTINATION_GAS_LIMIT` defaults to `1,000,000`, and `BRIDGE_FEE_BUDGET` defaults to `1 ether`. They may be overridden during simulation/deployment.

```sh
set -a
source .env
set +a

forge script script/DeployVMBridger.s.sol:DeployVMBridger \
  --rpc-url "$ARBITRUM_RPC_URL" \
  --broadcast \
  --verify
```

Supply the deployer through Foundry's preferred wallet option, for example `--account <keystore>`, a hardware wallet, or `--private-key "$PRIVATE_KEY"`.

The script deploys a locked implementation and an atomically initialized ERC-1967 proxy. Record both addresses, but use only the proxy as `VMBridger`. After deployment, Stake DAO VoteMarket governance must perform the protected-recipient update:

```solidity
VOTEMARKET.setRecipient(YEARN_VOTER, address(vmBridgerProxy));
```

Until that happens, `recipientReady` is false and pending claim execution reverts with `RecipientNotConfigured`. This prevents a bot from accidentally sending newly claimed assets back into the old manual Safe workflow.

## Upgrades and integration migrations

For a code upgrade, deploy a new `VMBridger` implementation and have the Safe call the proxy's `upgradeToAndCall(newImplementation, data)`. Use empty `data` when the new version needs no migration. Preserve the existing storage order, consume space from `__gap` for new variables, and repeat the fork and storage-layout checks before execution.

For a VoteMarket or Bundler migration:

1. Confirm the new contracts and their TokenFactory on a fork.
2. Ensure the new VoteMarket routes `YEARN_VOTER` to the existing proxy.
3. Have the Safe call `setDependencies(newVotemarket, newBundler)`.

TokenFactory is read from `newBundler` during the setter. A failed recipient check leaves all prior configuration unchanged.

## Verification

The test suite contains no protocol or token mocks and forks whatever Arbitrum head the configured RPC returns. It verifies the deployed VoteMarket, Safe, Bundler, TokenFactory, and LaPoste configuration rather than recreating those dependencies. Tests deploy the real OZ proxy, initialize it atomically, prove implementation and proxy initializers are locked, perform a multisig-authorized upgrade, and verify every storage value survives.

At the current head, Yearn's observed weekly claims are already settled. The suite uses that durable on-chain state to verify that the planner derives pWFRAX from the live campaign, filters settled claims, deduplicates repeated campaigns, reports blocked claims, and returns exact combined or bridge-only calldata. A test sends the returned `data` and `value` without reconstructing them. The suite also repoints to the real legacy VoteMarket only after configuring the proxy there. To exercise the bridge independently, it moves a small amount of deployed pWFRAX from VoteMarket's real fork balance into the proxy, then verifies the live Bundler and LaPoste burn it, consume the exact approval, increment the Ethereum message nonce, preserve pre-existing native funds, and refund unused execution value. No token storage is rewritten.

The fork verifies the complete Arbitrum-side handoff. It does not impersonate the CCIP adapter to relay an asynchronous message on a separate mainnet fork; destination delivery remains the bridge protocol's responsibility.

```sh
./run.sh
```

The fork tests require `ARBITRUM_RPC_URL`. CI skips them when that secret is unavailable; formatting, lint, and compilation still run.
