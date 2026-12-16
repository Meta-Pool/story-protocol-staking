# Changelog

Notable changes to the stIP contracts. Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).
Dates are when the code landed on `main`. Implementation addresses are on Story mainnet.

## [Unreleased]

### Added
- `StakedIP.unstakeForWithdrawals()`: a permissionless liveness fallback. When pending withdrawals exceed the `Withdrawal` balance plus IP already unbonding, anyone can pay the Story fee to cover the shortfall. Idle IP in the vault goes first, and the rest is unstaked from the validator with the largest stake. The fee is refunded when idle IP was enough.
- In-flight unbonding tracking (`unbondingAmount`, `unbondingEndTimestamp`, `unbondingInFlight()`). Operator and permissionless unstakes both record into it, so the same shortfall can't be unstaked twice.
- `withdrawalShortfall()` view.
- Owner setters `updateUnbondingWindow()` (0 = disabled, otherwise 16–90 days; 21 days recommended) and `setUnbondingInFlight()` (registers unstakes made before the upgrade).
- `minUnstakeAmount()` and `STAKE_ROUNDING()` added to `IIPTokenStakingFull`.
- README and this changelog.

### Fixed
- `unstake()` and `redelegate()` compared the validator's remaining stake against the literal `1024`, which is 1024 **wei**, not 1024 IP. They now require the remainder to be `0` or `>= ipTokenStaking.minStakeAmount()` (1024 IP on mainnet).

### Upgrade notes
- New storage is appended after `_validatorStake`. `upgrades.validateUpgrade` passes against implementation `0x6269…5907`.
- The fallback starts **disabled** (`unbondingWindow == 0`). After upgrading, in this order:
  1. `setUnbondingInFlight(amount, end)` for any unstake that is still unbonding. Otherwise its amount counts as a shortfall and can be unstaked again.
  2. `updateUnbondingWindow(21 days)`.
- Context: the operator bot was down from 2026-11-06 to 2026-12-16 after a server migration, and a 1.37M IP redemption went without unbonding until it was restarted.

## [1.1.0] - 2025-03-06

StakedIP upgraded to implementation `0x6269da41fe0Ae6576Db4fC745f36401581375907`. This is the code tagged `deployed`.

### Added
- Per-validator stake tracking (`_validatorStake`, `getValidatorStake()`).
- Operator `unstake()` and `redelegate()` refuse to leave a validator with a small remainder (see the fix in Unreleased).
- `coverWithdrawals()` is limited to what pending withdrawals still need.
- `updateWithdrawal()` reverts while users have pending withdrawals.
- `replaceOneValidator()` requires the old validator to have no stake.
- `RewardsManager` calls `sendRewardsAndFees()` before changing the rewards fee.
- Upgrade script (`scripts/upgrade_staked_ip.js`) and OpenZeppelin manifest import for the existing proxy.

### Changed
- `reportSlash()` caps the slash amount per validator stake instead of total underlying.

## [1.0.0] - 2025-02-16

Initial Story mainnet deployment: `StakedIP` (implementation `0x7d0378Fc2eaF6E266369466D05AD2B4808a65ccE`), `Withdrawal`, and `RewardsManager`.

[Unreleased]: https://github.com/Meta-Pool/story-protocol-staking/compare/deployed...HEAD
[1.1.0]: https://github.com/Meta-Pool/story-protocol-staking/releases/tag/deployed
