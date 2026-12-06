// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title LiquefiedStaking
/// @notice Stake LAERO, earn Vault shares (LUSDC) streamed over time.
/// @dev - Synthetix `StakingRewards`: the LiquefiedAutopilot's `claimRevenue` sends the LUSDC here, then
///        `rewardsDistributor` streams it. `notifyRewardAmount` streams only LUSDC not yet owed (`rewardsToStream`),
///        so it never promises more than it holds.
///      - The owner (the Safe) pauses new stakes, sets `rewardsDistributor` and `rewardsDuration`, and rescues
///        stray tokens, never LAERO or LUSDC. `withdraw`, `getReward` and `exit` never pause.
contract LiquefiedStaking is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable stakingToken;
    IERC20 public immutable rewardsToken;

    address public rewardsDistributor;

    uint256 public periodFinish;
    uint256 public rewardRate;
    uint256 public rewardsDuration = 97 hours;
    uint256 public lastUpdateTime;
    uint256 public rewardPerTokenStored;
    /// @notice LUSDC streamed to LAERO stakers up to `lastUpdateTime` and not yet paid: theirs, never streamed again.
    uint256 public rewardsOwed;

    mapping(address => uint256) public userRewardPerTokenPaid;
    mapping(address => uint256) public rewards;

    uint256 private _totalSupply;
    mapping(address => uint256) private _balances;

    event RewardAdded(uint256 reward, uint256 duration);
    event Staked(address indexed user, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event RewardPaid(address indexed user, uint256 reward);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event RewardsDistributorSet(address indexed previousRewardsDistributor, address indexed newRewardsDistributor);
    event RewardsDurationSet(uint256 previousRewardsDuration, uint256 newRewardsDuration);

    error ZeroAddress();
    error ZeroAmount();
    error ZeroDuration();
    error NotRewardsDistributor();
    error RewardTooSmall();
    error RewardAboveToStream(uint256 reward, uint256 toStream);
    error CannotRescue(address token);
    error RenounceDisabled();

    /// @param _owner The Safe. `rewardsDistributor` starts unset.
    /// @param _stakingToken LAERO.
    /// @param _rewardsToken Vault shares (LUSDC).
    constructor(address _owner, IERC20 _stakingToken, IERC20 _rewardsToken) Ownable(_owner) {
        if (address(_stakingToken) == address(0) || address(_rewardsToken) == address(0)) revert ZeroAddress();
        stakingToken = _stakingToken;
        rewardsToken = _rewardsToken;
    }

    modifier onlyRewardsDistributor() {
        if (msg.sender != rewardsDistributor || rewardsDistributor == address(0)) revert NotRewardsDistributor();
        _;
    }

    modifier updateReward(address account) {
        // what streamed since the last update is owed to LAERO stakers; with nothing staked it is owed to no one
        if (_totalSupply > 0) rewardsOwed += (lastTimeRewardApplicable() - lastUpdateTime) * rewardRate;
        rewardPerTokenStored = rewardPerToken();
        lastUpdateTime = lastTimeRewardApplicable();
        if (account != address(0)) {
            rewards[account] = earned(account);
            userRewardPerTokenPaid[account] = rewardPerTokenStored;
        }
        _;
    }

    // ───────────────────────────────────────────── views

    function totalSupply() external view returns (uint256) {
        return _totalSupply;
    }

    function balanceOf(address account) external view returns (uint256) {
        return _balances[account];
    }

    function lastTimeRewardApplicable() public view returns (uint256) {
        return block.timestamp < periodFinish ? block.timestamp : periodFinish;
    }

    function rewardPerToken() public view returns (uint256) {
        if (_totalSupply == 0) return rewardPerTokenStored;
        return rewardPerTokenStored + ((lastTimeRewardApplicable() - lastUpdateTime) * rewardRate * 1e18) / _totalSupply;
    }

    function earned(address account) public view returns (uint256) {
        return (_balances[account] * (rewardPerToken() - userRewardPerTokenPaid[account])) / 1e18 + rewards[account];
    }

    /// @notice LUSDC held here that `notifyRewardAmount` can stream: the balance less what LAERO stakers are owed
    ///         and what is left of the running period.
    function rewardsToStream() public view returns (uint256) {
        uint256 now_ = lastTimeRewardApplicable();
        uint256 owed = rewardsOwed + (_totalSupply > 0 ? (now_ - lastUpdateTime) * rewardRate : 0);
        uint256 remaining = block.timestamp < periodFinish ? (periodFinish - block.timestamp) * rewardRate : 0;
        uint256 held = rewardsToken.balanceOf(address(this));
        return held > owed + remaining ? held - owed - remaining : 0;
    }

    // ───────────────────────────────────────────── LAERO stakers

    function stake(uint256 amount) external nonReentrant whenNotPaused updateReward(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        _totalSupply += amount;
        _balances[msg.sender] += amount;
        stakingToken.safeTransferFrom(msg.sender, address(this), amount);
        emit Staked(msg.sender, amount);
    }

    function withdraw(uint256 amount) public nonReentrant updateReward(msg.sender) {
        if (amount == 0) revert ZeroAmount();
        _totalSupply -= amount;
        _balances[msg.sender] -= amount;
        stakingToken.safeTransfer(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    function getReward() public nonReentrant updateReward(msg.sender) {
        uint256 reward = rewards[msg.sender];
        if (reward > 0) {
            rewards[msg.sender] = 0;
            // per-token rounding pays at most what was counted owed
            rewardsOwed = reward > rewardsOwed ? 0 : rewardsOwed - reward;
            rewardsToken.safeTransfer(msg.sender, reward);
            emit RewardPaid(msg.sender, reward);
        }
    }

    function exit() external {
        withdraw(_balances[msg.sender]);
        getReward();
    }

    // ───────────────────────────────────────────── rewards distributor

    /// @notice Stream `reward`, at most `rewardsToStream`, over `rewardsDuration`. What is left of a running period
    ///         rolls into the new one.
    function notifyRewardAmount(uint256 reward) external onlyRewardsDistributor nonReentrant updateReward(address(0)) {
        if (reward == 0) revert ZeroAmount();
        uint256 toStream = rewardsToStream();
        if (reward > toStream) revert RewardAboveToStream(reward, toStream);
        uint256 duration = rewardsDuration;

        if (block.timestamp >= periodFinish) {
            rewardRate = reward / duration;
        } else {
            uint256 leftover = (periodFinish - block.timestamp) * rewardRate;
            rewardRate = (reward + leftover) / duration;
        }
        if (rewardRate == 0) revert RewardTooSmall();

        lastUpdateTime = block.timestamp;
        periodFinish = block.timestamp + duration;
        emit RewardAdded(reward, duration);
    }

    // ───────────────────────────────────────────── owner

    /// @notice Set `rewardsDuration`, from the next `notifyRewardAmount` on; a running period keeps its rate.
    function setRewardsDuration(uint256 duration) external onlyOwner {
        if (duration == 0) revert ZeroDuration();
        emit RewardsDurationSet(rewardsDuration, duration);
        rewardsDuration = duration;
    }

    /// @notice Stop new stakes. `withdraw`, `getReward` and `exit` stay open.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Set `rewardsDistributor`, or zero to stop new reward periods; a running period keeps streaming.
    function setRewardsDistributor(address newRewardsDistributor) external onlyOwner {
        emit RewardsDistributorSet(rewardsDistributor, newRewardsDistributor);
        rewardsDistributor = newRewardsDistributor;
    }

    function rescueERC20(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (address(token) == address(stakingToken) || address(token) == address(rewardsToken)) {
            revert CannotRescue(address(token));
        }
        token.safeTransfer(to, amount);
        emit TokensRescued(address(token), to, amount);
    }

    /// @notice Disabled: `rewardsDistributor` must stay replaceable and staking pausable.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }
}
