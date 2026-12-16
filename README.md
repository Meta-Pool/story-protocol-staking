# Meta Pool stIP: liquid staking for Story Protocol

Deposit IP, receive **stIP**, an ERC-4626 vault share whose price grows as staking rewards are restaked. Redeem stIP to get IP back after the validators' unbonding period.

- Chain: Story mainnet (chain id `1514`)
- Solidity `0.8.28`, Hardhat, OpenZeppelin upgradeable contracts
- Audits: [BlockSec](audit/blocksec_metapool_story-staking-v1.0-signed.pdf), [Nethermind](audit/NM_0434_METAPOOL_FINAL_STORYPROTOCOL.pdf)
- Changes: [CHANGELOG.md](CHANGELOG.md)

## Contracts

| Contract | Upgradeable | Role |
|---|---|---|
| [`StakedIP`](contracts/StakedIP.sol) | Transparent proxy | ERC-4626 vault (asset: WIP). Mints and burns stIP, holds the validator set and targets, and stakes and unstakes through Story's `IPTokenStaking` (`0xCCcC…0001`). |
| [`Withdrawal`](contracts/Withdrawal.sol) | Transparent proxy | Queues redemptions (up to 4 per user) and pays them out after `validatorsDisassembleTime` (14 days). Story's withdrawal address for the vault, so unbonded IP lands here. |
| [`RewardsManager`](contracts/RewardsManager.sol) | No | Story's rewards address. `sendRewardsAndFees()` (callable by anyone) injects rewards into `StakedIP` and sends the protocol fee to the treasury. |

### Roles

| Role | Can do |
|---|---|
| **Owner** (`Ownable2Step`) | Validator set and targets, withdrawal and rewards addresses, operator, min deposit, max slash %, pause (`toggleContractOperation`), unbonding window for the permissionless fallback. |
| **Operator** (bot) | `stake`, `unstake`, `redelegate`, `coverWithdrawals`, `reportSlash`, and `Withdrawal.sendIPToRestake`. |
| **Anyone** | Deposit, mint, withdraw, redeem, `completeWithdraw`, `RewardsManager.sendRewardsAndFees`, and `StakedIP.unstakeForWithdrawals` (see below). |

## How it works

```
deposit IP ──► StakedIP ──(operator: stake)──► IPTokenStaking ──► validators
                  ▲                                   │
   rewards ───────┘ (RewardsManager.sendRewardsAndFees)│ unstake (14-day unbonding)
                                                      ▼
redeem stIP ──► Withdrawal queue ◄────────────── unbonded IP
                     │ after unlock (14 days)
                     ▼
              completeWithdraw ──► user
```

1. **Deposit:** `depositIP` / `mintIP` take native IP, and `deposit` / `mint` take WIP. The IP stays idle in `StakedIP` until the operator stakes it.
2. **Rewards:** validator rewards accrue in `RewardsManager`. `totalAssets()` already counts them (minus the fee), so the stIP price rises before they are claimed.
3. **Redeem:** `withdraw` / `redeem` burn stIP right away and queue the IP in `Withdrawal`, with `unlockTimestamp = now + 14 days`.
4. **Funding withdrawals:** the operator funds the queue with idle IP (`coverWithdrawals`) and by unstaking (`unstake`). Unbonded IP is sent by Story straight to `Withdrawal`.
5. **Claim:** after the unlock, the user calls `completeWithdraw(id, wrap)`. It reverts unless `Withdrawal` holds enough IP.

Story rules the contract follows: 1 IP fee per staking operation, a minimum stake and unstake of 1024 IP, gwei-rounded amounts, and a validator must keep ≥ 1024 IP or be fully unstaked.

### Permissionless fallback: `unstakeForWithdrawals()`

If the operator stops, pending withdrawals would never be unbonded. Anyone can call `unstakeForWithdrawals()` (paying Story's 1 IP fee) when `withdrawalShortfall() > 0`, meaning the IP owed is more than the `Withdrawal` balance plus IP already unbonding. The call then:

1. moves idle IP from `StakedIP` into `Withdrawal`, and
2. unstakes the rest from the validator with the largest stake. If idle IP was enough, the fee is refunded.

Every unstake is tracked in `unbondingAmount` / `unbondingEndTimestamp` for `unbondingWindow`, so the same shortfall can't be unstaked twice. The fallback is **disabled while `unbondingWindow == 0`**. When enabled, the window must be between 16 and 90 days; **21 days** is recommended.

## Mainnet deployment

From [`deploys.json`](deploys.json):

| | Address |
|---|---|
| StakedIP (proxy) | `0xd07Faed671decf3C5A6cc038dAD97c8EFDb507c0` |
| StakedIP implementation | `0x6269da41fe0Ae6576Db4fC745f36401581375907` |
| StakedIP ProxyAdmin | `0x86af03287A23868d8bB805Dd8931ABB296553A48` |
| Withdrawal (proxy) | `0x9D527A65E6db07Bf5Bd219C5712B85a6ABB65a33` |
| Withdrawal implementation | `0xEB39EC594d9cbCf2C11626eEE25BD2c885794e8d` |
| Withdrawal ProxyAdmin | `0x94f2D32194EcE367AEC7E2BC282C321c072509C8` |
| RewardsManager | `0xe66F876EaeBd29cfE36737458A1B784A135F0437` |
| Owner / upgrades owner | `0xf1552d1d7CD279A7B766F431c5FaC49A2fb6e361` |
| Operator | `0xa2Ddbb7dfe3215A1122a4eDB4599002bC3359cb0` |

The git tag `deployed` marks the code that is live. OpenZeppelin upgrade metadata is in `.openzeppelin/unknown-1514.json`.

## Operator bot

Off-chain operations live in the separate `story-protocol-backend` repo. It runs from cron once a day and claims rewards, covers withdrawals, unstakes when needed and stakes idle IP. If it stops, rewards go unclaimed, deposits stay idle and withdrawals are not unbonded. Monitor it: a run log should appear every day and the operator should send transactions regularly. Keep the operator wallet funded, since each unstake costs 1 IP.

## Development

```bash
npm install
```

Configuration comes from `.env` (see [`scripts/env.js`](scripts/env.js)):

| Variable | Use |
|---|---|
| `NETWORK` | Must match a file in `constants/networks/` (`story_mainnet`, `story_odyssey`) |
| `MNEMONIC` | Accounts for the local `hardhat` network |
| `RPC_URL` | Story RPC, e.g. `https://mainnet.storyrpc.io` |
| `FORK_CHAIN`, `FORKING_CHAIN_ID`, `BLOCK_NUMBER` | Optional mainnet fork for tests |
| `PRIVATE_KEY_FILE` / `OWNER_PRIVATE_KEY` | Signer for `story_mainnet` (prefer the file) |
| `STORYSCAN_API_KEY` | Contract verification |

```bash
# tests (local mocks)
MNEMONIC="test test test test test test test test test test test junk" \
NETWORK=story_odyssey FORK_CHAIN=false npx hardhat test

# contract sizes
npx hardhat size-contracts
```

## Upgrading StakedIP

1. Only append new state variables after the existing ones, then validate against the live proxy:
   `upgrades.validateUpgrade("0xd07F…07c0", StakedIP, { kind: "transparent" })` on `story_mainnet`.
2. Upgrade with [`scripts/upgrade_staked_ip.js`](scripts/upgrade_staked_ip.js) (`--network story_mainnet`) from the upgrades owner.
3. Run the release's post-upgrade steps from [CHANGELOG.md](CHANGELOG.md), update `deploys.json`, and move the `deployed` tag.

## License

See [LICENSE.md](LICENSE.md).
