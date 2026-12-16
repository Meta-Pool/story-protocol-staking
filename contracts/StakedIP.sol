// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import './interfaces/IRewardsManager.sol';
import './interfaces/IStakedIP.sol';
import './interfaces/IWIP.sol';
import './interfaces/IWithdrawal.sol';
import '@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol';
import '@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol';
import '@openzeppelin/contracts-upgradeable/token/ERC20/extensions/ERC4626Upgradeable.sol';
import '@openzeppelin/contracts/interfaces/IERC20.sol';
import '@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol';
import '@openzeppelin/contracts/utils/Address.sol';
import '@openzeppelin/contracts/utils/math/Math.sol';
import { IIPTokenStakingFull as IIPTokenStaking } from './interfaces/story/IIPTokenStakingFull.sol';

struct Validator {
    bytes cmpPubkey; // 33 bytes compressed secp256k1 public key
    uint16 targetStakePercent;
}

/// @title Meta Pool stIP 🌒 vault contract.
/// @author Meta Pool devs team
/// @notice [FullyOperational] When NOT fully operational, users cannot: 1) mint, 2) deposit, 3) withdraw nor 4) redeem.
contract StakedIP is Initializable, ERC4626Upgradeable, Ownable2StepUpgradeable, IStakedIP {
    using Address for address payable;
    using SafeERC20 for IERC20;

    /// *************
    /// * Constants *
    /// *************

    /// @dev Absolute minimum deposit amount. Cannot be lower.
    uint256 constant private MIN_DEPOSIT_AMOUNT = 1 gwei;

    /// @dev The total sum (100%) of the validators percent as Basis Points.
    uint16 private constant ONE_HUNDRED = 10_000;
    uint16 private constant MAX_VALIDATORS = 10;

    /// @dev Minimum time between two slash reports
    uint16 private constant SLASH_REPORT_TIMELOCK = 4 hours;

    /// @dev Bounds for the expected unbonding window used by the permissionless unstake.
    /// Story unbonding is 14 days; the minimum keeps a margin for payout delays so the same shortfall
    /// is not unstaked twice. Recommended value: 21 days.
    uint32 public constant MIN_UNBONDING_WINDOW = 16 days;
    uint32 public constant MAX_UNBONDING_WINDOW = 90 days;

    /// *****************
    /// * Storage slots *
    /// *****************

    /// @dev Max amount of underlying that can be reported as slashed per call
    uint16 public maxSlashPercent;
    uint256 public slashReportTimelock;

    uint256 public minDepositAmount;
    uint256 public totalUnderlying;

    IIPTokenStaking public ipTokenStaking;
    address public operator;
    address public rewardsManager;
    address public withdrawal;

    bool public fullyOperational;

    /// @notice Target 🎯 values always sum ONE_HUNDRED, percentage on each validator.
    /// By definition, the following two arrays must be the same size ALL the time.
    /// The size must be greater than 0 and less than, or equal, to MAX_VALIDATORS.
    /// `validators` aka Starting Rotation 🏟️
    uint256 public validatorsLength;
    Validator[MAX_VALIDATORS] private _validators;
    mapping(bytes32 => bool) private _validatorExists;

    mapping(address => bool) private _rewarderWhitlisted;

    mapping(bytes32 => uint256) private _validatorStake;

    /// @dev Storage appended in the permissionless-unstake upgrade. Keep new slots BELOW this line.

    /// @notice IP unstaked from validators that is still expected to land in the Withdrawal contract.
    /// Counted as covering pending withdrawals until `unbondingEndTimestamp`.
    uint256 public unbondingAmount;
    /// @notice Time until which `unbondingAmount` is considered in flight. Extended by every new unstake.
    uint64 public unbondingEndTimestamp;
    /// @notice Expected time from an unstake until its IP arrives in the Withdrawal contract.
    /// Zero disables `unstakeForWithdrawals()`.
    uint32 public unbondingWindow;

    /// *******************
    /// * Events & errors *
    /// *******************

    event CoverWithdrawals(address _caller, uint256 _amount);
    event InsertValidator(bytes _validator);
    event RemoveValidator(bytes _validator);
    event ReplaceValidator(bytes _oldValidatorCmpPubkey, bytes _newValidatorCmpPubkey);
    event Stake(address _caller, bytes indexed _validator, uint256 _delegation_id, uint256 _amount, bytes _extraData);
    event Unstake(address _caller, bytes indexed _validator, uint256 _amount, uint256 _delegation_id, bytes _extraData);
    event UpdateContractOperation(address _caller, bool _newValue);
    event UpdateMinDepositAmount(address _caller, uint256 _new);
    event UpdateOperator(address _caller, address _newOperator);
    event UpdateRewardsManager(address _caller, address _newRewardsManager);
    event UpdateValidatorTargets(address _sender);
    event UpdateWithdrawal(address _caller, address _newWithdrawal);
    event ReportSlash(address _caller, uint256 _amount, bytes _validatorCmpPubkey);
    event UpdateMaxSlashPercent(address _caller, uint16 _newMaxSlashPercent);
    event UpdateUnbondingWindow(address _caller, uint32 _newUnbondingWindow);
    event SetUnbondingInFlight(address _caller, uint256 _amount, uint64 _endTimestamp);
    event UnstakeForWithdrawals(address _caller, uint256 _covered, uint256 _unstaked, bytes _validator);

    error ArraySizeMismatch();
    error ValidatorHasStaking(bytes _validator);
    error InvalidDepositSender(address _caller);
    error InvalidIPFee();
    error InvalidZeroAddress();
    error InvalidZeroAmount();
    error LessThanMinDeposit();
    error MaxValidatorsExceeded();
    error NotFullyOperational();
    error RewarderUnauthorized();
    error OperatorUnauthorized();
    error SetupAlreadyExecuted();
    error SetupInvalidIPValue();
    error ShouldBeOneHundred(uint256 _sumOfPercentages);
    error ValidatorAlreadyListed(bytes _invalidValidator);
    error ValidatorHasTargetPercent(Validator _validator);
    error ValidatorNotFount(bytes _validator);
    error ValidatorNotListed(bytes _validatorCmpPubkey);
    error ValidatorsEmptyList();
    error MaxSlashAmountExceeded(uint256 _maxAmount, uint256 _reportedAmount);
    error ReportSlashTimelock(uint256 _unlockTime);
    error InvalidMaxSlashPercent(uint16 _maxSlashPercent);
    error UsersHasPendingWithdrawals();
    error AmountExceedsRequieredForWithdrawals(uint256 _requestedAmount, uint256 _pendingWithdrawals);
    error InvalidUnstake(uint256 _remainingStake);
    error InvalidRedelegate(uint256 _remainingStake);
    error PendingWithdrawalsFullyCovered();
    error PermissionlessUnstakeDisabled();
    error InvalidUnbondingWindow(uint32 _unbondingWindow);
    error InvalidUnbondingEnd(uint64 _endTimestamp);
    error NothingToUnstake();

    modifier onlyFullyOperational() {
        require(fullyOperational, NotFullyOperational());
        _;
    }

    modifier onlyOperator() {
        require(msg.sender == operator, OperatorUnauthorized());
        _;
    }

    modifier onlyAuthorizedRewarder() {
        require(
            isRewarderWhitelisted(msg.sender) ||
                msg.sender == rewardsManager ||
                msg.sender == owner() ||
                msg.sender == operator,
            RewarderUnauthorized()
        );
        _;
    }

    modifier checkStakingOperationsFee() {
        require (msg.value == ipTokenStaking.fee(), InvalidIPFee());
        _;
    }

    modifier checkValidatorExists(bytes calldata _validatorCmpPubkey) {
        require(isValidatorListed(_validatorCmpPubkey), ValidatorNotListed(_validatorCmpPubkey));
        _;
    }

    modifier checkDuplicatedValidator(bytes calldata _validatorCmpPubkey) {
        require(!isValidatorListed(_validatorCmpPubkey), ValidatorAlreadyListed(_validatorCmpPubkey));
        _;
    }

    modifier checkValidSlash(bytes calldata _validatorCmpPubkey, uint256 _amount) {
        uint256 unlockTime = slashReportTimelock;
        require(block.timestamp >= unlockTime, ReportSlashTimelock(unlockTime));
        slashReportTimelock = block.timestamp + SLASH_REPORT_TIMELOCK;

        uint256 maxSlashAmount = (_validatorStake[keccak256(_validatorCmpPubkey)] * maxSlashPercent) / ONE_HUNDRED;
        require(_amount <= maxSlashAmount, MaxSlashAmountExceeded(maxSlashAmount, _amount));
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() { _disableInitializers(); }

    function initialize(
        address _owner,
        address _operator,
        IIPTokenStaking _ipTokenStaking,
        IERC20 _asset,
        string memory _stIPName,
        string memory _stIPSymbol,
        uint256 _minDepositAmount,
        bytes[] calldata _validatorsPubkey,
        uint16[] calldata _validatorsStakePercent
    ) public initializer {
        require(address(_ipTokenStaking) != address(0) && address(_asset) != address(0), InvalidZeroAddress());
        require(_validatorsPubkey.length > 0, ValidatorsEmptyList());

        // First allow deployer to run the setup.
        __Ownable_init(msg.sender);
        __ERC4626_init(_asset);
        __ERC20_init(_stIPName, _stIPSymbol);

        updateOperator(_operator);
        updateMinDepositAmount(_minDepositAmount);
        ipTokenStaking = _ipTokenStaking;

        for (uint256 i = 0; i < _validatorsPubkey.length; ++i) {
            _insertValidator(_validatorsPubkey[i]);
        }
        _updateValidatorsTarget(_validatorsStakePercent);

        // Story slash 0.02% of the stake if validator offline 95% of the time
        // https://docs.story.foundation/docs/tokenomics-staking#slashunjail
        maxSlashPercent = 2;
        fullyOperational = true;

        __Ownable_init(_owner);
    }

    /// @dev Deposit in case a user sends tokens directly to the contract
    /// Exclude in case of asset for unwrapped process and withdrawal for sendIPToRestake
    receive() external payable {
        if (msg.sender != asset() && msg.sender != withdrawal) {
            depositIP(msg.sender);
        }
    }

    /// *********
    /// * Admin *
    /// *********

    function updateWithdrawal(address _withdrawal) public payable onlyOwner checkStakingOperationsFee {
        require(_withdrawal != address(0), InvalidZeroAddress());
        require(withdrawal == address(0) || IWithdrawal(withdrawal).totalPendingWithdrawals() == 0, UsersHasPendingWithdrawals());
        withdrawal = _withdrawal;
        ipTokenStaking.setWithdrawalAddress{ value: msg.value }(_withdrawal);

        emit UpdateWithdrawal(msg.sender, _withdrawal);
    }

    function updateRewardsManager(address _rewardsManager) public payable onlyOwner checkStakingOperationsFee {
        require(_rewardsManager != address(0), InvalidZeroAddress());
        rewardsManager = _rewardsManager;
        ipTokenStaking.setRewardsAddress{ value: msg.value }(_rewardsManager);

        emit UpdateRewardsManager(msg.sender, _rewardsManager);
    }

    /// @notice Use in case of emergency 🦺.
    function toggleContractOperation() public onlyOwner {
        fullyOperational = !fullyOperational;

        emit UpdateContractOperation(msg.sender, fullyOperational);
    }

    function updateMinDepositAmount(uint256 _amount) public onlyOwner {
        require(_amount >= MIN_DEPOSIT_AMOUNT, LessThanMinDeposit());
        minDepositAmount = _amount;

        emit UpdateMinDepositAmount(msg.sender, _amount);
    }

    function updateOperator(address _newOperator) public onlyOwner {
        require(_newOperator != address(0), InvalidZeroAddress());
        operator = _newOperator;

        emit UpdateOperator(msg.sender, _newOperator);
    }

    function updateMaxSlashPercent(uint16 _newMaxSlashPercent) public onlyOwner {
        // Worst case slash can be of 5% if validator double sign
        // https://docs.story.foundation/docs/tokenomics-staking#slashunjail
        require(_newMaxSlashPercent <= 500, InvalidMaxSlashPercent(_newMaxSlashPercent));
        maxSlashPercent = _newMaxSlashPercent;

        emit UpdateMaxSlashPercent(msg.sender, _newMaxSlashPercent);
    }

    function setRewarderWhitelisted(address _rewarder, bool _whitelisted) external onlyOwner {
        _rewarderWhitlisted[_rewarder] = _whitelisted;
    }

    /// @notice Set how long an unstake is counted as in flight. Zero disables `unstakeForWithdrawals()`.
    /// @dev Must be the Story unbonding period plus a safety margin for the payout queue, so it is bounded to
    /// [MIN_UNBONDING_WINDOW, MAX_UNBONDING_WINDOW]. Too short a window lets a caller unstake the same
    /// shortfall twice (extra IP lands in Withdrawal and is restaked: lost yield, not funds); too long only
    /// delays the permissionless fallback. Err on the long side.
    /// After an upgrade, call `setUnbondingInFlight()` for unstakes still unbonding BEFORE enabling this.
    function updateUnbondingWindow(uint32 _unbondingWindow) external onlyOwner {
        require(
            _unbondingWindow == 0 ||
                (_unbondingWindow >= MIN_UNBONDING_WINDOW && _unbondingWindow <= MAX_UNBONDING_WINDOW),
            InvalidUnbondingWindow(_unbondingWindow)
        );
        unbondingWindow = _unbondingWindow;

        emit UpdateUnbondingWindow(msg.sender, _unbondingWindow);
    }

    /// @notice Register IP that is already unbonding but not tracked by this contract,
    /// e.g. unstakes made before this upgrade. Overrides the current in-flight state.
    function setUnbondingInFlight(uint256 _amount, uint64 _endTimestamp) external onlyOwner {
        require(_endTimestamp <= block.timestamp + MAX_UNBONDING_WINDOW, InvalidUnbondingEnd(_endTimestamp));
        unbondingAmount = _amount;
        unbondingEndTimestamp = _endTimestamp;

        emit SetUnbondingInFlight(msg.sender, _amount, _endTimestamp);
    }

    /// @notice Delete validators in bulk
    /// @dev The validators must have zero target percent. Call updateValidatorsTarget() before
    function bulkRemoveValidators(bytes[] calldata _validatorsCmpPubkey) external onlyOwner {
        for (uint256 i = 0; i < _validatorsCmpPubkey.length; ++i) {
            _removeValidator(_validatorsCmpPubkey[i]);
        }
    }

    /// @notice Insert validators in bul with zero target percent
    function bulkInsertValidators(bytes[] calldata _validatorsCmpPubkey) external onlyOwner {
        for (uint256 i = 0; i < _validatorsCmpPubkey.length; ++i) {
            _insertValidator(_validatorsCmpPubkey[i]);
        }
    }

    /// Update all the validators target stakes percent
    function updateValidatorsTarget(uint16[] calldata _targetStakesPercent) external onlyOwner {
        _updateValidatorsTarget(_targetStakesPercent);
    }

    /// @notice Replace one validator maintaining the target percent
    function replaceOneValidator(
        bytes calldata _oldValidatorCmpPubkey,
        bytes calldata _newValidatorCmpPubkey
    ) external onlyOwner checkValidatorExists(_oldValidatorCmpPubkey) checkDuplicatedValidator(_newValidatorCmpPubkey) {
        bytes32 _oldValidatorPubkeyHash = keccak256(_oldValidatorCmpPubkey);
        require(_validatorStake[_oldValidatorPubkeyHash] == 0, ValidatorHasStaking(_oldValidatorCmpPubkey));

        uint256 _index = getValidatorIndex(_oldValidatorCmpPubkey);
        _validators[_index].cmpPubkey = _newValidatorCmpPubkey;

        _validatorExists[_oldValidatorPubkeyHash] = false;
        _validatorExists[keccak256(_newValidatorCmpPubkey)] = true;

        emit ReplaceValidator(_oldValidatorCmpPubkey, _newValidatorCmpPubkey);
    }

    /// ************
    /// * Operator *
    /// ************

    /// @dev If there are pending withdrawals, new deposits will be used to cover them to avoid unstaking
    function coverWithdrawals(uint256 _assets) external onlyOperator {
        uint256 totalPendingWithdrawals = IWithdrawal(withdrawal).totalPendingWithdrawals();
        uint256 withdrawalBalance = withdrawal.balance;

        require(totalPendingWithdrawals > withdrawalBalance, PendingWithdrawalsFullyCovered());

        uint256 requiredForWithdrawals = totalPendingWithdrawals - withdrawalBalance;

        require(_assets <= requiredForWithdrawals, AmountExceedsRequieredForWithdrawals(_assets, requiredForWithdrawals));
        
        payable(withdrawal).sendValue(_assets);
        emit CoverWithdrawals(msg.sender, _assets);
    }

    /// @notice Operator function to stake IP into the validator
    /// @param _validatorCmpPubkey Validator uncompressed public key
    /// @param _amount Amount of IP to stake
    /// @param _period Enum staking period (flexible, short, medium, long)
    /// @param _extraData Additional data for the staking contract
    /// @return delegation_id The delegation id of the staked IP. Always 0 for flexible staking. Unique id for fixed staking
    function stake(
        bytes calldata _validatorCmpPubkey,
        uint256 _amount,
        IIPTokenStaking.StakingPeriod _period,
        bytes calldata _extraData
    ) external onlyFullyOperational onlyOperator checkValidatorExists(_validatorCmpPubkey) returns (uint256 delegation_id) {
        delegation_id = ipTokenStaking.stake{ value: _amount }(
            _validatorCmpPubkey,
            _period,
            _extraData
        );

        _validatorStake[keccak256(_validatorCmpPubkey)] += _amount;

        emit Stake(msg.sender, _validatorCmpPubkey, delegation_id, _amount, _extraData);
    }

    /// @notice Operator function to unstake IP from the validator
    /// @param _validatorCmpPubkey Validator uncompressed public key
    /// @param _amount Amount of IP to unstake
    /// @param _delegation_id The delegation id of the staked IP. Always 0 for flexible staking
    /// @param _extraData Additional data for the staking contract
    function unstake(
        bytes calldata _validatorCmpPubkey,
        uint256 _amount,
        uint256 _delegation_id,
        bytes calldata _extraData
    )
        external
        payable
        onlyFullyOperational
        onlyOperator
        checkStakingOperationsFee
        checkValidatorExists(_validatorCmpPubkey)
    {
        bytes32 validatorPubkeyHash = keccak256(_validatorCmpPubkey);
        uint256 validatorStakeAfterUnstake = _validatorStake[validatorPubkeyHash] - _amount;
        require(_isValidRemainingStake(validatorStakeAfterUnstake), InvalidUnstake(validatorStakeAfterUnstake));

        ipTokenStaking.unstake{ value: msg.value }(
            _validatorCmpPubkey,
            _delegation_id,
            _amount,
            _extraData
        );

        _validatorStake[validatorPubkeyHash] = validatorStakeAfterUnstake;
        _recordUnbonding(_amount);

        emit Unstake(msg.sender, _validatorCmpPubkey, _amount, _delegation_id, _extraData);
    }

    /// ******************
    /// * Permissionless *
    /// ******************

    /// @notice Liveness fallback: anyone can start the unbonding needed to pay pending withdrawals
    /// when the operator has not done it. Covers what it can with idle IP held here, then unstakes the
    /// remaining shortfall from the validator with the largest stake (flexible delegation, id 0).
    /// @dev The caller pays the Story staking fee (msg.value == ipTokenStaking.fee()). The fee is refunded
    /// when idle IP alone covers the shortfall. Can only ever unstake the shortfall reported by
    /// `withdrawalShortfall()`, rounded up to Story's minimum unstake and rounding rules.
    /// Trade-off: the operator bot may skip unstaking when upcoming rewards (~10 days) would cover a small
    /// shortfall. This function does not consider rewards, so a caller can unstake anyway. The cost is some
    /// yield on that amount, and only when a real shortfall exists; the operator can restake any excess
    /// with `Withdrawal.sendIPToRestake()`. It also picks the largest validator, not the target %; the
    /// operator can rebalance later with `redelegate()`.
    function unstakeForWithdrawals() external payable onlyFullyOperational checkStakingOperationsFee {
        require(unbondingWindow > 0, PermissionlessUnstakeDisabled());

        uint256 shortfall = withdrawalShortfall();
        require(shortfall > 0, PendingWithdrawalsFullyCovered());

        // 1. Use IP sitting idle in this contract (deposits not yet staked). msg.value is the fee, not idle IP.
        uint256 idle = address(this).balance - msg.value;
        uint256 covered = idle < shortfall ? idle : shortfall;
        shortfall -= covered;

        // 2. Unstake what idle IP could not cover.
        uint256 unstaked;
        bytes memory validatorCmpPubkey;
        if (shortfall > 0) {
            (validatorCmpPubkey, unstaked) = _permissionlessUnstakeTarget(shortfall);

            _validatorStake[keccak256(validatorCmpPubkey)] -= unstaked;
            _recordUnbonding(unstaked);
        }

        // Interactions last.
        if (covered > 0) {
            payable(withdrawal).sendValue(covered);
            emit CoverWithdrawals(msg.sender, covered);
        }

        if (unstaked > 0) {
            ipTokenStaking.unstake{ value: msg.value }(validatorCmpPubkey, 0, unstaked, '');
            emit Unstake(msg.sender, validatorCmpPubkey, unstaked, 0, '');
        } else {
            payable(msg.sender).sendValue(msg.value);
        }

        emit UnstakeForWithdrawals(msg.sender, covered, unstaked, validatorCmpPubkey);
    }

    /// @notice Operator function to redelegate IP from one validator to another
    /// @param _oldValidatorCmpPubkey Old validator uncompressed public key
    /// @param _newValidatorCmpPubkey New validator uncompressed public key
    /// @param _amount Amount of IP to redelegate
    /// @param _delegation_id The delegation id of the staked IP. Always 0 for flexible staking
    function redelegate(
        bytes calldata _oldValidatorCmpPubkey,
        bytes calldata _newValidatorCmpPubkey,
        uint256 _amount,
        uint256 _delegation_id
    )
        external
        payable
        onlyFullyOperational
        onlyOperator
        checkStakingOperationsFee
        checkValidatorExists(_oldValidatorCmpPubkey)
        checkValidatorExists(_newValidatorCmpPubkey)
    {
        bytes32 oldValidatorPubkeyHash = keccak256(_oldValidatorCmpPubkey);
        uint256 oldValidatorRemainingStake = _validatorStake[oldValidatorPubkeyHash] - _amount;
        require(_isValidRemainingStake(oldValidatorRemainingStake), InvalidRedelegate(oldValidatorRemainingStake));

        ipTokenStaking.redelegate{ value: msg.value }(
            _oldValidatorCmpPubkey,
            _newValidatorCmpPubkey,
            _delegation_id,
            _amount
        );

        _validatorStake[oldValidatorPubkeyHash] = oldValidatorRemainingStake;
        _validatorStake[keccak256(_newValidatorCmpPubkey)] += _amount;
    }

    /// ******************
    /// * View functions *
    /// ******************

    function getStIPPrice() public view returns (uint256) {
        return convertToAssets(1 ether);
    }

    /// @dev Assets increases as rewards are received by rewardsManager and later re-staked burning his shares
    function totalAssets() public view override returns (uint256) {
        uint256 rewards = 0;
        if (rewardsManager != address(0)) {
            (rewards, ) = IRewardsManager(rewardsManager).getManagerAccrued();
        }
        return totalUnderlying + rewards;
    }

    /// @notice IP already unstaked and still expected to arrive in the Withdrawal contract.
    function unbondingInFlight() public view returns (uint256) {
        return block.timestamp < unbondingEndTimestamp ? unbondingAmount : 0;
    }

    /// @notice IP owed to pending withdrawals that is neither in the Withdrawal contract nor in flight.
    /// Idle IP held by this contract is NOT subtracted; `unstakeForWithdrawals()` uses it first.
    function withdrawalShortfall() public view returns (uint256) {
        if (withdrawal == address(0)) return 0;
        uint256 pending = IWithdrawal(withdrawal).totalPendingWithdrawals();
        uint256 available = withdrawal.balance + unbondingInFlight();
        return pending > available ? pending - available : 0;
    }

    function getValidators() external view returns (Validator[MAX_VALIDATORS] memory) {
        return _validators;
    }

    function isValidatorListed(bytes calldata _validatorCmpPubkey) public view returns (bool) {
        return _validatorExists[keccak256(_validatorCmpPubkey)];
    }

    function isRewarderWhitelisted(address _rewarder) public view returns (bool) {
        return _rewarderWhitlisted[_rewarder];
    }

    function getValidatorStake(bytes calldata _validatorCmpPubkey) external view returns (uint256) {
        return _validatorStake[keccak256(_validatorCmpPubkey)];
    }

    /// @notice Redistribute the total amount of IP into the target percent
    function redistribute(uint256 _totalAmount) external view returns (uint256[] memory) {
        Validator[MAX_VALIDATORS] memory validators = _validators;
        uint256[] memory stakes = new uint256[](validatorsLength);

        /// @dev In case of rounding errors, do not add the leftovers to a 0 percent validator
        uint256 _indexOfNotZeroPercentValidator;
        uint256 totalDistributed = 0; // Should equal _totalIP.
        for (uint256 i = 0; i < validatorsLength; ++i) {
            if (validators[i].targetStakePercent == 0) continue;
            _indexOfNotZeroPercentValidator = i;

            uint256 delegateAmount = ((_totalAmount * uint256(validators[i].targetStakePercent)) /
                uint256(ONE_HUNDRED));

            stakes[i] = delegateAmount;
            totalDistributed += delegateAmount;
        }

        // Handle rounding errors by adding leftovers to the last distribution
        if (totalDistributed < _totalAmount) {
            stakes[_indexOfNotZeroPercentValidator] += _totalAmount - totalDistributed;
        }

        return stakes;
    }

    function getValidatorIndex(bytes memory _validatorCmpPubkey) public view returns (uint256) {
        Validator[MAX_VALIDATORS] memory validators = _validators;

        bytes32 validatorPubkeyHash = keccak256(_validatorCmpPubkey);
        for (uint256 i = 0; i < validatorsLength; ++i) {
            if (keccak256(validators[i].cmpPubkey) == validatorPubkeyHash) {
                return i;
            }
        }

        revert ValidatorNotFount(_validatorCmpPubkey);
    }

    /// *************************
    /// * Processing Rewards 💎 *
    /// *************************

    /// @notice Deposit IP rewards into the vault
    /// @dev Restricted to authorized rewarders
    function injectRewards() external payable onlyFullyOperational onlyAuthorizedRewarder {
        require(msg.value >= minDepositAmount, LessThanMinDeposit());
        totalUnderlying += msg.value;
    }

    function reportSlash(uint256 _amount, bytes calldata _validatorCmpPubkey) external onlyOperator checkValidSlash(_validatorCmpPubkey, _amount) checkValidatorExists(_validatorCmpPubkey) {
        totalUnderlying -= _amount;
        emit ReportSlash(msg.sender, _amount, _validatorCmpPubkey);
    }

    /// *********************
    /// * ERC4626 functions *
    /// *********************

    /// @notice Used to deposit IP tokens (native asset).
    function depositIP(address _receiver) public payable returns (uint256) {
        uint256 shares = previewDeposit(msg.value);

        _deposit(msg.sender, _receiver, msg.value, shares);

        return shares;
    }

    function deposit(uint256 _assets, address _receiver) public override returns (uint256) {
        _transferAndUnwrap(msg.sender, _assets);

        uint256 shares = previewDeposit(_assets);
        _deposit(msg.sender, _receiver, _assets, shares);

        return shares;
    }

    /// @param _shares are minted, but user have to pay in IP tokens.
    function mintIP(uint256 _shares, address _receiver) external payable returns (uint256) {
        uint256 assets = previewMint(_shares);

        _deposit(msg.sender, _receiver, assets, _shares);

        // Return change to the caller.
        uint256 change = msg.value - assets;
        if (change > 0) {
            payable(msg.sender).sendValue(change);
        }

        return assets;
    }

    function mint(uint256 _shares, address _receiver) public override returns (uint256) {
        uint256 assets = previewMint(_shares);

        _transferAndUnwrap(msg.sender, assets);
        _deposit(msg.sender, _receiver, assets, _shares);

        return assets;
    }

    /// ************
    /// * Internal *
    /// ************

    /// @dev For safety _deposit makes all the assets and shares checks
    function _deposit(
        address _caller,
        address _receiver,
        uint256 _assets,
        uint256 _shares
    ) internal override onlyFullyOperational {
        require(_shares > 0, InvalidZeroAmount());
        require(_assets >= minDepositAmount, LessThanMinDeposit());

        _mint(_receiver, _shares);
        totalUnderlying += _assets;

        emit Deposit(_caller, _receiver, _assets, _shares);
    }

    function _withdraw(
        address _caller,
        address _receiver,
        address _owner,
        uint256 _assets,
        uint256 _shares
    ) internal override onlyFullyOperational {
        if (_shares == 0) revert InvalidZeroAmount();
        if (_caller != _owner) _spendAllowance(_owner, _caller, _shares);

        _burn(_owner, _shares);
        totalUnderlying -= _assets;

        IWithdrawal(withdrawal).requestWithdraw(_assets, _caller, _receiver);

        emit Withdraw(_caller, _receiver, _owner, _shares, _assets);
    }

    /// ***********
    /// * Private *
    /// ***********

    /// @dev A validator must keep at least Story's minimum stake (1024 IP on mainnet) or be fully unstaked.
    /// Previously compared against the literal 1024, i.e. 1024 wei.
    function _isValidRemainingStake(uint256 _remaining) private view returns (bool) {
        return _remaining == 0 || _remaining >= ipTokenStaking.minStakeAmount();
    }

    /// @dev Adds `_amount` to the in-flight unbonding and extends its window. Amounts of an expired window
    /// are dropped, since they should already be in the Withdrawal contract.
    function _recordUnbonding(uint256 _amount) private {
        uint256 inFlight = unbondingInFlight();
        unbondingAmount = inFlight + _amount;
        unbondingEndTimestamp = uint64(block.timestamp + unbondingWindow);
    }

    /// @dev Picks the validator with the largest tracked stake and the amount to unstake from it to cover
    /// `_shortfall`, following Story rules: multiple of STAKE_ROUNDING, at least minUnstakeAmount, and never
    /// leaving a remainder below minStakeAmount (in that case the whole stake is unstaked).
    /// If the largest stake is smaller than the shortfall it is fully unstaked; call again for the rest.
    function _permissionlessUnstakeTarget(
        uint256 _shortfall
    ) private view returns (bytes memory validatorCmpPubkey, uint256 amount) {
        uint256 maxStake;
        for (uint256 i = 0; i < validatorsLength; ++i) {
            bytes memory pubkey = _validators[i].cmpPubkey;
            uint256 stake = _validatorStake[keccak256(pubkey)];
            if (stake > maxStake) {
                maxStake = stake;
                validatorCmpPubkey = pubkey;
            }
        }
        require(maxStake > 0, NothingToUnstake());

        uint256 rounding = ipTokenStaking.STAKE_ROUNDING();
        uint256 minUnstake = ipTokenStaking.minUnstakeAmount();

        amount = Math.ceilDiv(_shortfall, rounding) * rounding;
        if (amount < minUnstake) amount = minUnstake;
        if (amount >= maxStake || maxStake - amount < ipTokenStaking.minStakeAmount()) {
            amount = maxStake - (maxStake % rounding);
        }
        require(amount >= minUnstake, NothingToUnstake());
    }

    function _transferAndUnwrap(address _from, uint256 _amount) private {
        address asset = asset();
        IERC20(asset).safeTransferFrom(_from, address(this), _amount);
        IWIP(asset).withdraw(_amount);
    }

    function _updateValidatorsTarget(uint16[] calldata _targetStakesPercent) private {
        uint256 _validatorsLength = validatorsLength;
        require(_targetStakesPercent.length == _validatorsLength, ArraySizeMismatch());

        Validator[MAX_VALIDATORS] memory validators = _validators;

        uint16 stakeSum;
        for (uint256 i = 0; i < _validatorsLength; ++i) {
            validators[i].targetStakePercent = _targetStakesPercent[i];
            stakeSum += _targetStakesPercent[i];
        }

        require(stakeSum == ONE_HUNDRED, ShouldBeOneHundred(stakeSum));
        _validators = validators;

        emit UpdateValidatorTargets(msg.sender);
    }

    function _removeValidator(bytes memory _validatorCmpPubkey) private {
        uint256 _validatorsLength = validatorsLength;

        // The final validators array cannot be empty. Once initialized, it should be 
        // theoretically impossible for it to become empty.
        require(_validatorsLength > 1, ValidatorsEmptyList());

        uint256 _index = getValidatorIndex(_validatorCmpPubkey);
        Validator memory validator = _validators[_index];

        require(validator.targetStakePercent == 0, ValidatorHasTargetPercent(validator));
        require(_validatorStake[keccak256(_validatorCmpPubkey)] == 0, ValidatorHasStaking(_validatorCmpPubkey));

        if (_index != _validatorsLength - 1) {
            // Replace the element at the index with the last element in the array
            _validators[_index] = _validators[_validatorsLength - 1];
            delete _validators[_validatorsLength - 1];
        } else {
            // If the element is the last one, just remove it
            delete _validators[_index];
        }

        _validatorExists[keccak256(_validatorCmpPubkey)] = false;
        validatorsLength--;

        emit RemoveValidator(_validatorCmpPubkey);
    }

    function _insertValidator(
        bytes calldata _validatorCmpPubkey
    ) private checkDuplicatedValidator(_validatorCmpPubkey) {
        uint256 _validatorsLength = validatorsLength;

        /// notice how it needs to be at least one less than the MAX_VALIDATORS.
        require(_validatorsLength < MAX_VALIDATORS, MaxValidatorsExceeded());

        /// updating storage.
        _validatorExists[keccak256(_validatorCmpPubkey)] = true;
        _validators[_validatorsLength].cmpPubkey = _validatorCmpPubkey;
        validatorsLength++;

        emit InsertValidator(_validatorCmpPubkey);
    }
}
