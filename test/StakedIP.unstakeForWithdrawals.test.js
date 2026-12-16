const { expect } = require("chai");
const { ethers } = require("hardhat");
const { loadFixture, time } = require("@nomicfoundation/hardhat-network-helpers");
const {
  deployStoryPoolFixture,
  ONE_DAY_SECONDS,
  DUMMY_VALIDATOR_SET,
  GWEI,
} = require("./fixtures/deployContracts");

const UNBONDING_WINDOW = 21n * ONE_DAY_SECONDS;
const VAL0 = DUMMY_VALIDATOR_SET[0].publicKey;
const VAL1 = DUMMY_VALIDATOR_SET[1].publicKey;

// Fixture: 1024 IP deposited and staked on VAL0, Story mock with fee = 1 IP,
// minStakeAmount = minUnstakeAmount = 1024 IP, STAKE_ROUNDING = 1 gwei.
async function enabledFixture() {
  const f = await deployStoryPoolFixture();
  await f.StakedIPContract.connect(f.owner).updateUnbondingWindow(UNBONDING_WINDOW);
  return f;
}

// Alice deposits `deposit` IP, the operator stakes `stake` of it on `validator`, then alice withdraws `withdraw` IP.
async function depositStakeAndWithdraw(f, { deposit, stake, withdraw, validator = VAL0 }) {
  const { StakedIPContract, operator, alice } = f;
  await StakedIPContract.connect(alice).depositIP(alice.address, { value: deposit });
  if (stake > 0n) {
    await StakedIPContract.connect(operator).stake(validator, stake, 0, "0x");
  }
  await StakedIPContract.connect(alice).withdraw(withdraw, alice.address, alice.address);
}

describe("Staked IP - permissionless unstakeForWithdrawals()", function () {
  describe("Configuration", function () {
    it("[PU01] is disabled until the owner sets an unbonding window", async function () {
      const f = await loadFixture(deployStoryPoolFixture);
      const { StakedIPContract, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("3000"),
        stake: ethers.parseEther("3000"),
        withdraw: ethers.parseEther("2000"),
      });

      expect(await StakedIPContract.unbondingWindow()).to.equal(0);
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "PermissionlessUnstakeDisabled");
    });

    it("[PU02] only the owner can set the window and the in-flight state, within bounds", async function () {
      const { StakedIPContract, owner, alice } = await loadFixture(deployStoryPoolFixture);
      const max = await StakedIPContract.MAX_UNBONDING_WINDOW();

      await expect(StakedIPContract.connect(alice).updateUnbondingWindow(UNBONDING_WINDOW))
        .to.be.revertedWithCustomError(StakedIPContract, "OwnableUnauthorizedAccount");
      const min = await StakedIPContract.MIN_UNBONDING_WINDOW();
      expect(min).to.equal(16n * ONE_DAY_SECONDS);
      await expect(StakedIPContract.connect(owner).updateUnbondingWindow(max + 1n))
        .to.be.revertedWithCustomError(StakedIPContract, "InvalidUnbondingWindow");
      await expect(StakedIPContract.connect(owner).updateUnbondingWindow(min - 1n))
        .to.be.revertedWithCustomError(StakedIPContract, "InvalidUnbondingWindow");
      await expect(StakedIPContract.connect(owner).updateUnbondingWindow(14n * ONE_DAY_SECONDS))
        .to.be.revertedWithCustomError(StakedIPContract, "InvalidUnbondingWindow");
      await StakedIPContract.connect(owner).updateUnbondingWindow(min);
      await StakedIPContract.connect(owner).updateUnbondingWindow(max);
      await StakedIPContract.connect(owner).updateUnbondingWindow(0); // disabling is always allowed
      await expect(StakedIPContract.connect(owner).updateUnbondingWindow(UNBONDING_WINDOW))
        .to.emit(StakedIPContract, "UpdateUnbondingWindow")
        .withArgs(owner.address, UNBONDING_WINDOW);

      const now = BigInt(await time.latest());
      await expect(StakedIPContract.connect(alice).setUnbondingInFlight(1n, now + 100n))
        .to.be.revertedWithCustomError(StakedIPContract, "OwnableUnauthorizedAccount");
      await expect(StakedIPContract.connect(owner).setUnbondingInFlight(1n, now + max + 100n))
        .to.be.revertedWithCustomError(StakedIPContract, "InvalidUnbondingEnd");

      const end = now + 10n * ONE_DAY_SECONDS;
      await StakedIPContract.connect(owner).setUnbondingInFlight(ethers.parseEther("500"), end);
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("500"));
      await time.increaseTo(end);
      expect(await StakedIPContract.unbondingInFlight()).to.equal(0);
    });
  });

  describe("Guards", function () {
    it("[PU03] reverts when pending withdrawals are fully covered", async function () {
      const { StakedIPContract, bob, FEE } = await loadFixture(enabledFixture);
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(0);
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "PendingWithdrawalsFullyCovered");
    });

    it("[PU04] requires the exact Story fee", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("3000"),
        stake: ethers.parseEther("3000"),
        withdraw: ethers.parseEther("2000"),
      });
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE - 1n })
      ).to.be.revertedWithCustomError(StakedIPContract, "InvalidIPFee");
    });

    it("[PU05] is blocked when the contract is not fully operational", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, owner, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("3000"),
        stake: ethers.parseEther("3000"),
        withdraw: ethers.parseEther("2000"),
      });
      await StakedIPContract.connect(owner).toggleContractOperation();
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "NotFullyOperational");
    });
  });

  describe("Covering and unstaking", function () {
    it("[PU06] covers from idle IP only and refunds the fee", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, WithdrawalContract, IPTokenStakingContract, bob, FEE } = f;
      const withdrawAmount = ethers.parseEther("2");
      // Nothing staked: the 5 IP deposit stays idle in the vault.
      await depositStakeAndWithdraw(f, { deposit: ethers.parseEther("5"), stake: 0n, withdraw: withdrawAmount });

      const bobBefore = await ethers.provider.getBalance(bob.address);
      const tx = await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      const receipt = await tx.wait();
      const gas = receipt.gasUsed * receipt.gasPrice;

      await expect(tx).to.emit(StakedIPContract, "UnstakeForWithdrawals").withArgs(bob.address, withdrawAmount, 0, "0x");
      await expect(tx).to.not.emit(IPTokenStakingContract, "Withdraw");
      expect(await ethers.provider.getBalance(bob.address)).to.equal(bobBefore - gas);
      expect(await ethers.provider.getBalance(WithdrawalContract.target)).to.equal(withdrawAmount);
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(0);
      expect(await StakedIPContract.unbondingInFlight()).to.equal(0);
    });

    it("[PU07] uses idle IP first, then unstakes the rest from the largest validator", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, WithdrawalContract, IPTokenStakingContract, bob, FEE } = f;
      // 1024 (fixture) + 5000 on VAL1 => VAL1 is the largest. 100 IP stays idle.
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("5100"),
        stake: ethers.parseEther("5000"),
        withdraw: ethers.parseEther("3100.5"),
        validator: VAL1,
      });
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(ethers.parseEther("3100.5"));

      const tx = StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      const expectedUnstake = ethers.parseEther("3000.5");
      await expect(tx)
        .to.emit(StakedIPContract, "UnstakeForWithdrawals")
        .withArgs(bob.address, ethers.parseEther("100"), expectedUnstake, VAL1);
      await expect(tx)
        .to.emit(IPTokenStakingContract, "Withdraw")
        .withArgs(StakedIPContract.target, VAL1, expectedUnstake, 0, StakedIPContract.target, "0x");

      expect(await StakedIPContract.getValidatorStake(VAL1)).to.equal(ethers.parseEther("1999.5"));
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(ethers.parseEther("1024"));
      expect(await ethers.provider.getBalance(StakedIPContract.target)).to.equal(0);
      expect(await ethers.provider.getBalance(WithdrawalContract.target)).to.equal(ethers.parseEther("100"));
      expect(await StakedIPContract.unbondingInFlight()).to.equal(expectedUnstake);
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(0);

      // A second call cannot unstake the same shortfall again.
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "PendingWithdrawalsFullyCovered");
    });

    it("[PU08] rounds the unstake up to Story's gwei precision", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, bob, FEE } = f;
      const withdrawAmount = ethers.parseEther("2000") + 1n; // 1 wei over a gwei multiple
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("5000"),
        stake: ethers.parseEther("5000"),
        withdraw: withdrawAmount,
      });

      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("2000") + GWEI);
    });

    it("[PU09] unstakes at least Story's minimum unstake amount", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("5000"),
        stake: ethers.parseEther("5000"),
        withdraw: ethers.parseEther("10"),
      });

      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("1024"));
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(ethers.parseEther("5000"));
    });

    it("[PU10] unstakes the whole validator when the remainder would be under the minimum stake", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, operator, alice, bob, FEE } = f;
      // VAL0: 1024 + 1100 = 2124 (largest), VAL1: 1500. Unstaking 1500 from VAL0 would leave 624 < 1024.
      await StakedIPContract.connect(alice).depositIP(alice.address, { value: ethers.parseEther("2600") });
      await StakedIPContract.connect(operator).stake(VAL1, ethers.parseEther("1500"), 0, "0x");
      await StakedIPContract.connect(operator).stake(VAL0, ethers.parseEther("1100"), 0, "0x");
      await StakedIPContract.connect(alice).withdraw(ethers.parseEther("1500"), alice.address, alice.address);

      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(0);
      expect(await StakedIPContract.getValidatorStake(VAL1)).to.equal(ethers.parseEther("1500"));
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("2124"));
    });

    it("[PU11] takes several calls when the shortfall exceeds the largest validator", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, operator, alice, bob, FEE } = f;
      await StakedIPContract.connect(alice).depositIP(alice.address, { value: ethers.parseEther("4100") });
      await StakedIPContract.connect(operator).stake(VAL1, ethers.parseEther("3000"), 0, "0x");
      await StakedIPContract.connect(operator).stake(VAL0, ethers.parseEther("1100"), 0, "0x"); // VAL0: 2124
      await StakedIPContract.connect(alice).withdraw(ethers.parseEther("4100"), alice.address, alice.address);

      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      expect(await StakedIPContract.getValidatorStake(VAL1)).to.equal(0);
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(ethers.parseEther("1100"));

      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(ethers.parseEther("1024"));
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("4100"));
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(0);
    });
  });

  describe("In-flight accounting", function () {
    it("[PU12] an operator unstake counts as in flight and blocks a duplicate permissionless unstake", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, operator, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("5000"),
        stake: ethers.parseEther("5000"),
        withdraw: ethers.parseEther("2000"),
      });

      await StakedIPContract.connect(operator).unstake(VAL0, ethers.parseEther("2000"), 0, "0x", { value: FEE });
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("2000"));
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "PendingWithdrawalsFullyCovered");
    });

    it("[PU13] new withdrawals during an unbonding only unstake the extra shortfall", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, alice, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("8000"),
        stake: ethers.parseEther("8000"),
        withdraw: ethers.parseEther("2000"),
      });
      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });

      await time.increase(5n * ONE_DAY_SECONDS);
      await StakedIPContract.connect(alice).withdraw(ethers.parseEther("1500"), alice.address, alice.address);
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(ethers.parseEther("1500"));

      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });
      expect(await StakedIPContract.unbondingInFlight()).to.equal(ethers.parseEther("3500"));
      // The window restarts from the latest unstake.
      expect(await StakedIPContract.unbondingEndTimestamp()).to.equal(BigInt(await time.latest()) + UNBONDING_WINDOW);
    });

    it("[PU14] once unbonded IP lands, nothing more is unstaked; expired windows are dropped", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, WithdrawalContract, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("5000"),
        stake: ethers.parseEther("5000"),
        withdraw: ethers.parseEther("2000"),
      });
      await StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE });

      // Story pays the unbonded IP into the Withdrawal contract.
      await time.increase(14n * ONE_DAY_SECONDS);
      await ethers.provider.send("hardhat_setBalance", [
        WithdrawalContract.target,
        ethers.toQuantity(ethers.parseEther("2000")),
      ]);
      await time.increase(8n * ONE_DAY_SECONDS); // 22 days > 21-day window: expired

      expect(await StakedIPContract.unbondingInFlight()).to.equal(0);
      expect(await StakedIPContract.withdrawalShortfall()).to.equal(0);
      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "PendingWithdrawalsFullyCovered");
    });

    it("[PU15] setUnbondingInFlight registers unstakes made before the upgrade", async function () {
      const f = await loadFixture(enabledFixture);
      const { StakedIPContract, owner, bob, FEE } = f;
      await depositStakeAndWithdraw(f, {
        deposit: ethers.parseEther("5000"),
        stake: ethers.parseEther("5000"),
        withdraw: ethers.parseEther("2000"),
      });
      const end = BigInt(await time.latest()) + UNBONDING_WINDOW;
      await StakedIPContract.connect(owner).setUnbondingInFlight(ethers.parseEther("2000"), end);

      await expect(
        StakedIPContract.connect(bob).unstakeForWithdrawals({ value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "PendingWithdrawalsFullyCovered");
    });
  });
  describe("Operator minimum remaining stake", function () {
    it("[PU16] operator unstake must leave at least minStakeAmount (1024 IP) or zero", async function () {
      const { StakedIPContract, operator, alice, FEE } = await loadFixture(deployStoryPoolFixture);
      await StakedIPContract.connect(alice).depositIP(alice.address, { value: ethers.parseEther("1100") });
      await StakedIPContract.connect(operator).stake(VAL0, ethers.parseEther("1100"), 0, "0x"); // VAL0: 2124

      // Leaving 500 IP used to pass (500e18 >= 1024 wei). It must now revert.
      await expect(
        StakedIPContract.connect(operator).unstake(VAL0, ethers.parseEther("1624"), 0, "0x", { value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "InvalidUnstake").withArgs(ethers.parseEther("500"));

      // Leaving exactly 1024 IP is fine.
      await StakedIPContract.connect(operator).unstake(VAL0, ethers.parseEther("1100"), 0, "0x", { value: FEE });
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(ethers.parseEther("1024"));

      // Unstaking everything is fine.
      await StakedIPContract.connect(operator).unstake(VAL0, ethers.parseEther("1024"), 0, "0x", { value: FEE });
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(0);
    });

    it("[PU17] operator redelegate must leave at least minStakeAmount (1024 IP) or zero", async function () {
      const { StakedIPContract, operator, alice, FEE } = await loadFixture(deployStoryPoolFixture);
      await StakedIPContract.connect(alice).depositIP(alice.address, { value: ethers.parseEther("1100") });
      await StakedIPContract.connect(operator).stake(VAL0, ethers.parseEther("1100"), 0, "0x"); // VAL0: 2124

      await expect(
        StakedIPContract.connect(operator).redelegate(VAL0, VAL1, ethers.parseEther("1624"), 0, { value: FEE })
      ).to.be.revertedWithCustomError(StakedIPContract, "InvalidRedelegate").withArgs(ethers.parseEther("500"));

      await StakedIPContract.connect(operator).redelegate(VAL0, VAL1, ethers.parseEther("2124"), 0, { value: FEE });
      expect(await StakedIPContract.getValidatorStake(VAL0)).to.equal(0);
      expect(await StakedIPContract.getValidatorStake(VAL1)).to.equal(ethers.parseEther("2124"));
    });
  });
});
