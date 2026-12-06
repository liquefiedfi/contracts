// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "@openzeppelin/contracts/access/Ownable2Step.sol";
import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";
import "@openzeppelin/contracts/utils/math/SafeCast.sol";
import "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "./LiquefiedAERO.sol";
import "./LiquefiedStaking.sol";
import "./interfaces/aero/IAeroV3.sol";
import "./interfaces/aero/IAeroRelay.sol";

/// @title LiquefiedAutopilot
/// @notice Deposit AERO or sAERO into Aero's USDC Autopilot and get LAERO 1:1 for the weight it received; burn LAERO
///         to take one deposit back as sAERO. The USDC the deposits earn streams to LAERO stakers as LUSDC.
/// @dev - Must be LAERO's `minter`. Each LAERO is tied to one deposit, so LAERO never exceeds the weight deposited.
///        A successor takes over by becoming the minter; this one keeps redeeming and claiming.
///      - A redeem waits `REDEEM_WINDOW` (the Autopilot's `keeperWindow`) before it reaches the Autopilot. LAERO is
///        minted while a deposit is still pending; by the end of the wait anyone may process every deposit made
///        before the redeem, so those deposits can hold their shares before it leaves. `instantRedeem` skips the
///        wait for a rake in LAERO; the `operator` may skip it once it has checked that the Autopilot processed every
///        deposit made before the redeem.
///      - The owner (the Safe) pauses deposits and `instantRedeem`, sets the rakes, the treasury and the operator,
///        votes with the PT or delegates it, and rescues stray tokens and sAERO. The owner can never move the
///        shares, nor the USDC beyond the protocol rake, nor stop `requestRedeem` or `processRedeems`.
contract LiquefiedAutopilot is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;
    using EnumerableSet for EnumerableSet.UintSet;

    uint256 public constant MAX_PIPS = 1_000_000;
    uint256 public constant MAX_RAKE_PIPS = 200_000;
    /// The Autopilot takes only an sAERO's whole weight.
    uint256 internal constant FULL_STAKE = type(uint256).max;

    LiquefiedAERO public immutable LIQUID_TOKEN;
    /// @notice Aero's USDC Autopilot.
    IAeroRelay public immutable RELAY;
    IAeroVotingEscrow public immutable VOTING_ESCROW;
    IERC20 public immutable TOKEN;
    IERC20 public immutable PRINCIPAL_TOKEN;
    IERC20 public immutable YIELD_TOKEN;
    LiquefiedStaking public immutable LIQUEFIED_STAKING;
    IERC4626 public immutable LIQUEFIED_VAULT;
    IERC20 public immutable REWARD_TOKEN;
    uint256 public immutable REDEEM_WINDOW;
    uint256 internal immutable RELAY_TOKEN_ID;

    enum WithdrawalStatus {
        None,
        Requested,
        Queued,
        Paid
    }

    struct DepositRecord {
        uint256 depositId;
        uint256 weight;
        bool depositProcessed;
        uint48 requestedAt;
        uint256 shares;
        uint256 tokenId;
    }

    struct Withdrawal {
        address redeemer;
        uint48 requestedAt;
        uint256 destination;
        uint256 withdrawalId;
        uint256 weight;
        uint256 rake;
    }

    struct WithdrawalRecord {
        uint256 depositId;
        address redeemer;
        uint48 requestedAt;
        uint256 destination;
        uint256 withdrawalId;
        uint256 weight;
        uint256 rake;
        WithdrawalStatus status;
        uint256 processableAt;
        /// 1 is the next the Autopilot pays
        uint256 queuePosition;
    }

    /// In millionths: `protocolPips` of the USDC claimed, `instantRedeemPips` of an `instantRedeem`'s weight.
    struct Rakes {
        uint24 protocolPips;
        uint24 instantRedeemPips;
    }

    /// The LAERO a redeem of each deposit made here burns; zero once redeemed and for any other deposit.
    mapping(uint256 depositId => uint256 weight) internal _weightOf;
    /// @notice The weight of the deposits made here and not yet redeemed.
    uint256 public totalDeposited;
    EnumerableSet.UintSet internal _depositIds;
    mapping(uint256 depositId => Withdrawal) internal _withdrawals;
    EnumerableSet.UintSet internal _requestedRedeems;
    /// The redeems sent to the Autopilot, in its withdrawal queue's order.
    uint256[] internal _queuedRedeems;
    Rakes internal _rakes;
    address public treasury;
    address public operator;
    address internal _voterPaymentsModule;

    event Deposited(
        address indexed sender, address indexed recipient, uint256 indexed depositId, uint256 tokenId, uint256 weight
    );
    event RedeemRequested(
        address indexed redeemer,
        uint256 indexed depositId,
        uint256 indexed destination,
        uint256 weight,
        uint256 rake,
        uint256 processableAt
    );
    event RedeemProcessed(uint256 indexed depositId, uint256 indexed withdrawalId);
    event RevenueClaimed(uint256 revenue, uint256 rake, uint256 rewards);
    event VoteExpressed(uint256 indexed proposalId, uint8 support, bytes params, string reason);
    event DelegateChanged(address indexed fromDelegate, address indexed toDelegate);
    event RakesSet(uint256 protocolPips, uint256 instantRedeemPips);
    event TreasurySet(address indexed previousTreasury, address indexed newTreasury);
    event OperatorSet(address indexed previousOperator, address indexed newOperator);
    event TokensRescued(address indexed token, address indexed to, uint256 amount);
    event StakeRescued(uint256 indexed tokenId, address indexed to);

    error ZeroAddress();
    error NotTokenOwner(uint256 tokenId);
    error WrongRelay();
    error WrongStaking();
    error DepositNotRecorded(uint256 tokenId);
    error NotDeposited(uint256 depositId);
    error DestinationNotPermanent(uint256 tokenId);
    error RakeAboveCeiling();
    error CannotRescue(address token);
    error RenounceDisabled();
    error DepositNotProcessed(uint256 depositId);
    error InvalidDestination(uint256 tokenId);
    error NothingToProcess();
    error RakeAboveMax(uint256 rake, uint256 maxRake);

    /// @param _owner The Safe.
    /// @param _liquidToken LAERO.
    /// @param _relay Aero's USDC Autopilot; the VotingEscrow, AERO, PT and YT are read from it.
    /// @param _liquefiedStaking LiquefiedStaking for `_liquidToken`; the Vault and USDC are read from it.
    /// @param _treasury Where the rakes go. The protocol rake starts at zero, the instant-redeem rake at 1%.
    constructor(
        address _owner,
        LiquefiedAERO _liquidToken,
        IAeroRelay _relay,
        LiquefiedStaking _liquefiedStaking,
        address _treasury
    ) Ownable(_owner) {
        if (
            address(_liquidToken) == address(0) || address(_relay) == address(0)
                || address(_liquefiedStaking) == address(0) || _treasury == address(0)
        ) {
            revert ZeroAddress();
        }
        if (address(_liquefiedStaking.stakingToken()) != address(_liquidToken)) revert WrongStaking();
        LIQUID_TOKEN = _liquidToken;
        RELAY = _relay;
        VOTING_ESCROW = IAeroVotingEscrow(_relay.VOTING_ESCROW());
        TOKEN = IERC20(VOTING_ESCROW.TOKEN());
        PRINCIPAL_TOKEN = IERC20(_relay.principalToken());
        YIELD_TOKEN = IERC20(_relay.yieldToken());
        LIQUEFIED_STAKING = _liquefiedStaking;
        LIQUEFIED_VAULT = IERC4626(address(_liquefiedStaking.rewardsToken()));
        REWARD_TOKEN = IERC20(LIQUEFIED_VAULT.asset());

        // a Maxi Autopilot (no owner can eject this contract's deposits) whose only reward is the Vault's asset
        if (_relay.relayType() != IAeroRelay.RelayType.Maxi) revert WrongRelay();
        address[] memory rewards = _relay.rewardTokens();
        if (rewards.length != 1 || rewards[0] != address(REWARD_TOKEN)) revert WrongRelay();
        IAeroRelay.RelayConfig memory config = _relay.relayConfig();
        if (config.keeperWindow == 0) revert WrongRelay();
        REDEEM_WINDOW = config.keeperWindow;
        RELAY_TOKEN_ID = config.tokenId;

        // the Autopilot moves weight through its VoterPaymentsModule, so both are approved for this contract's sAERO
        VOTING_ESCROW.setApprovalForAll(address(_relay), true);
        _voterPaymentsModule = _relay.vpm();
        VOTING_ESCROW.setApprovalForAll(_voterPaymentsModule, true);

        treasury = _treasury;
        emit TreasurySet(address(0), _treasury);
        _rakes.instantRedeemPips = 10_000;
        emit RakesSet(0, 10_000);
    }

    // ───────────────────────────────────────────── users

    /// @notice Stake `amount` AERO (approve this contract first) as a new permanent sAERO and deposit it: `recipient`
    ///         gets LAERO for the weight the Autopilot received, the caller gets the emptied sAERO.
    function deposit(uint256 amount, address recipient)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 depositId)
    {
        if (recipient == address(0)) revert ZeroAddress();
        TOKEN.safeTransferFrom(msg.sender, address(this), amount);
        TOKEN.forceApprove(address(VOTING_ESCROW), amount);
        uint256 tokenId = VOTING_ESCROW.createStake(amount.toUint128(), 0, true);
        depositId = _enter(tokenId, recipient);
    }

    /// @notice Deposit the caller's sAERO `tokenId` (approve this contract first): it must be idle (not allocated) but
    ///         may be decaying or expired. `recipient` gets LAERO for the weight the Autopilot received, the caller
    ///         gets the emptied sAERO back.
    function depositStake(uint256 tokenId, address recipient)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 depositId)
    {
        if (recipient == address(0)) revert ZeroAddress();
        if (VOTING_ESCROW.ownerOf(tokenId) != msg.sender) revert NotTokenOwner(tokenId);
        VOTING_ESCROW.transferFrom(msg.sender, address(this), tokenId);
        depositId = _enter(tokenId, recipient);
    }

    /// @notice Burn the LAERO deposit `depositId` brought (approve this contract first) and redeem that deposit, which
    ///         the Autopilot must have processed, to `destination`, a permanent sAERO of the caller's. Free; after
    ///         `REDEEM_WINDOW` anyone may `processRedeems` it.
    function requestRedeem(uint256 depositId, uint256 destination) external nonReentrant returns (uint256 weight) {
        weight = _takeDeposit(depositId, destination);
        LIQUID_TOKEN.burnFrom(msg.sender, weight);
        _withdrawals[depositId] = Withdrawal({
            redeemer: msg.sender,
            requestedAt: uint48(block.timestamp),
            destination: destination,
            withdrawalId: 0,
            weight: weight,
            rake: 0
        });
        _requestedRedeems.add(depositId);
        emit RedeemRequested(msg.sender, depositId, destination, weight, 0, block.timestamp + REDEEM_WINDOW);
    }

    /// @notice Send the requested redeems among `depositIds` into the Autopilot's withdrawal queue: anyone's once its
    ///         `REDEEM_WINDOW` has passed, or at any time when the `operator` calls. Skips the rest. The Autopilot
    ///         then pays its queue, oldest first, through its own `processWithdrawals`.
    function processRedeems(uint256[] calldata depositIds) external nonReentrant returns (uint256 count) {
        bool early = msg.sender == operator;
        for (uint256 i; i < depositIds.length; ++i) {
            uint256 depositId = depositIds[i];
            Withdrawal storage w = _withdrawals[depositId];
            if (w.redeemer == address(0) || w.withdrawalId != 0) continue;
            if (!early && block.timestamp < uint256(w.requestedAt) + REDEEM_WINDOW) continue;
            w.withdrawalId = _register(depositId, w.destination);
            _requestedRedeems.remove(depositId);
            ++count;
        }
        if (count == 0) revert NothingToProcess();
    }

    /// @notice Redeem like `requestRedeem`, without the wait, for a rake in LAERO to the treasury (approve this
    ///         contract for the LAERO and the rake). Reverts if the rake is above `maxRake`.
    function instantRedeem(uint256 depositId, uint256 destination, uint256 maxRake)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 weight, uint256 rake)
    {
        weight = _takeDeposit(depositId, destination);
        rake = _instantRake(weight);
        if (rake > maxRake) revert RakeAboveMax(rake, maxRake);
        LIQUID_TOKEN.burnFrom(msg.sender, weight);
        // sent, not burned: LAERO's supply stays the weight deposited and not redeemed
        if (rake > 0) IERC20(address(LIQUID_TOKEN)).safeTransferFrom(msg.sender, treasury, rake);
        emit RedeemRequested(msg.sender, depositId, destination, weight, rake, block.timestamp);
        uint256 withdrawalId = _register(depositId, destination);
        _withdrawals[depositId] = Withdrawal({
            redeemer: msg.sender,
            requestedAt: uint48(block.timestamp),
            destination: destination,
            withdrawalId: withdrawalId,
            weight: weight,
            rake: rake
        });
    }

    /// @notice Claim this contract's USDC from the Autopilot, send the rake to `treasury` and deposit the rest into
    ///         the Vault for LiquefiedStaking.
    function claimRevenue() external nonReentrant returns (uint256 rewards) {
        if (RELAY.claimable(address(this), address(REWARD_TOKEN)) > 0) {
            RELAY.claim(address(REWARD_TOKEN), address(this));
        }
        uint256 revenue = REWARD_TOKEN.balanceOf(address(this));
        if (revenue == 0) return 0;
        uint256 rake = revenue * _rakes.protocolPips / MAX_PIPS;
        if (rake > 0) REWARD_TOKEN.safeTransfer(treasury, rake);
        REWARD_TOKEN.forceApprove(address(LIQUEFIED_VAULT), revenue - rake);
        rewards = LIQUEFIED_VAULT.deposit(revenue - rake, address(LIQUEFIED_STAKING));
        emit RevenueClaimed(revenue, rake, rewards);
    }

    /// @notice Approve the Autopilot's current VoterPaymentsModule for this contract's sAERO, revoking the old one.
    function syncVoterPaymentsModule() external {
        address previous = _voterPaymentsModule;
        address current = RELAY.vpm();
        if (current == previous) return;
        _voterPaymentsModule = current;
        VOTING_ESCROW.setApprovalForAll(previous, false);
        VOTING_ESCROW.setApprovalForAll(current, true);
    }

    // ───────────────────────────────────────────── views

    /// @notice A deposit made here and not redeemed; all zero for any other.
    function getDeposit(uint256 depositId) external view returns (DepositRecord memory) {
        return _depositRecord(depositId);
    }

    /// @notice Up to `limit` of the deposits not redeemed, from `offset`, in no fixed order, and how many there are.
    function getDeposits(uint256 offset, uint256 limit)
        external
        view
        returns (DepositRecord[] memory list, uint256 total)
    {
        total = _depositIds.length();
        uint256 end = offset >= total ? offset : limit > total - offset ? total : offset + limit;
        list = new DepositRecord[](end - offset);
        for (uint256 i = offset; i < end; ++i) {
            list[i - offset] = _depositRecord(_depositIds.at(i));
        }
    }

    /// @notice The redeem of deposit `depositId` and where it stands; all zero if not redeemed.
    function getWithdrawal(uint256 depositId) external view returns (WithdrawalRecord memory) {
        (uint40 head,,) = RELAY.withdrawQueue();
        return _withdrawalRecord(depositId, head);
    }

    /// @notice Every redeem not yet paid: the `Requested` ones in no fixed order, then the `Queued` ones in queue
    ///         order. Walks them all, so it is for reading offchain.
    function getPendingWithdrawals() external view returns (WithdrawalRecord[] memory list) {
        (uint40 head,,) = RELAY.withdrawQueue();
        // the first of this contract's queued redeems not yet paid: the Autopilot pays oldest first
        uint256 n = _queuedRedeems.length;
        uint256 lo = head == 0 ? n : 0;
        uint256 hi = n;
        while (lo < hi) {
            uint256 mid = (lo + hi) / 2;
            if (_withdrawals[_queuedRedeems[mid]].withdrawalId < head) lo = mid + 1;
            else hi = mid;
        }
        uint256 r = _requestedRedeems.length();
        list = new WithdrawalRecord[](r + n - lo);
        for (uint256 i; i < r; ++i) {
            list[i] = _withdrawalRecord(_requestedRedeems.at(i), head);
        }
        for (uint256 i = lo; i < n; ++i) {
            list[r + i - lo] = _withdrawalRecord(_queuedRedeems[i], head);
        }
    }

    function rakes() external view returns (Rakes memory) {
        return _rakes;
    }

    function instantRedeemRake(uint256 depositId) external view returns (uint256) {
        return _instantRake(_weightOf[depositId]);
    }

    /// @notice The AERO behind the LAERO minted here: the shares held here and not leaving, at the Autopilot's backing
    ///         per share, plus the weight of the deposits it has not processed. Walks every deposit and requested
    ///         redeem, so it is for reading offchain.
    function totalBacking() external view returns (uint256 total) {
        uint256 free = PRINCIPAL_TOKEN.balanceOf(address(this)) - RELAY.escrowedShares(address(this));
        // a requested redeem's LAERO is burned while its shares are still here, not yet in the queue
        uint256 r = _requestedRedeems.length();
        for (uint256 i; i < r; ++i) {
            (,,, uint128 shares) = RELAY.deposits(_requestedRedeems.at(i));
            free -= shares;
        }
        uint256 supply = PRINCIPAL_TOKEN.totalSupply();
        if (supply > 0) total = free * RELAY.totalBacking() / supply;
        uint256 n = _depositIds.length();
        for (uint256 i; i < n; ++i) {
            uint256 id = _depositIds.at(i);
            (, uint48 requestedAt,, uint128 amount) = RELAY.deposits(id);
            if (requestedAt != 0) total += amount;
        }
    }

    /// @notice The USDC the next `claimRevenue` would take: what the Autopilot owes this contract plus what it holds.
    function claimable() external view returns (uint256) {
        return RELAY.claimable(address(this), address(REWARD_TOKEN)) + REWARD_TOKEN.balanceOf(address(this));
    }

    // ───────────────────────────────────────────── owner

    /// @notice Stop deposits and `instantRedeem`. `requestRedeem`, `processRedeems` and `claimRevenue` stay open.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Vote in Aero's governance with the PT votes this contract has at the proposal's snapshot: the Autopilot
    ///         casts the same share of its own sAERO's votes as those PT votes are of all PT. `support` 0 against,
    ///         1 for, 2 abstain, 255 fractional (weights in `params`).
    function expressVote(uint256 proposalId, uint8 support, bytes calldata params, string calldata reason)
        external
        onlyOwner
    {
        RELAY.expressVote(proposalId, support, params, reason);
        emit VoteExpressed(proposalId, support, params, reason);
    }

    /// @notice Delegate the PT held here: `delegatee` then votes with them through the Autopilot's `expressVote`.
    ///         Delegate to this contract to vote with `expressVote` here.
    function delegate(address delegatee) external onlyOwner {
        if (delegatee == address(0)) revert ZeroAddress();
        IAeroRelayVotes pt = IAeroRelayVotes(address(PRINCIPAL_TOKEN));
        address fromDelegate = pt.delegates(address(this));
        pt.delegate(delegatee);
        emit DelegateChanged(fromDelegate, delegatee);
    }

    function setRakes(uint256 protocolPips, uint256 instantRedeemPips) external onlyOwner {
        if (protocolPips > MAX_RAKE_PIPS || instantRedeemPips > MAX_RAKE_PIPS) revert RakeAboveCeiling();
        _rakes = Rakes({protocolPips: uint24(protocolPips), instantRedeemPips: uint24(instantRedeemPips)});
        emit RakesSet(protocolPips, instantRedeemPips);
    }

    function setTreasury(address newTreasury) external onlyOwner {
        if (newTreasury == address(0)) revert ZeroAddress();
        emit TreasurySet(treasury, newTreasury);
        treasury = newTreasury;
    }

    /// @notice Set the account whose `processRedeems` skips the window, or zero for none. It must restrict who acts
    ///         through it: with `requestRedeem` it can redeem freshly minted LAERO at once, with no rake.
    function setOperator(address newOperator) external onlyOwner {
        emit OperatorSet(operator, newOperator);
        operator = newOperator;
    }

    function rescueERC20(IERC20 token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        if (
            address(token) == address(PRINCIPAL_TOKEN) || address(token) == address(YIELD_TOKEN)
                || address(token) == address(REWARD_TOKEN)
        ) {
            revert CannotRescue(address(token));
        }
        token.safeTransfer(to, amount);
        emit TokensRescued(address(token), to, amount);
    }

    /// @notice Send an sAERO held here to `to`: one sent by mistake, or one the Autopilot minted here for a redeem
    ///         whose destination stopped being permanent. This contract holds no other sAERO.
    function rescueStake(uint256 tokenId, address to) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        VOTING_ESCROW.transferFrom(address(this), to, tokenId);
        emit StakeRescued(tokenId, to);
    }

    /// @notice Disabled: pausing and the rakes need an owner.
    function renounceOwnership() public pure override {
        revert RenounceDisabled();
    }

    // ───────────────────────────────────────────── internal

    function _enter(uint256 tokenId, address recipient) internal returns (uint256 depositId) {
        RELAY.requestDeposit(tokenId, FULL_STAKE, address(this));
        // the Autopilot appends each request, so this one is the tail of its deposit list
        (, uint40 tail,) = RELAY.depositList();
        depositId = tail;
        (address holder,, uint128 source, uint128 weight) = RELAY.deposits(depositId);
        if (holder != address(this) || source != tokenId || weight == 0) revert DepositNotRecorded(tokenId);

        _weightOf[depositId] = weight;
        _depositIds.add(depositId);
        totalDeposited += weight;
        LIQUID_TOKEN.mint(recipient, weight);
        VOTING_ESCROW.transferFrom(address(this), msg.sender, tokenId);
        emit Deposited(msg.sender, recipient, depositId, tokenId, weight);
    }

    /// The Autopilot is called only once the redeem is sent, so its checks are made here first.
    function _takeDeposit(uint256 depositId, uint256 destination) internal returns (uint256 weight) {
        weight = _weightOf[depositId];
        if (weight == 0) revert NotDeposited(depositId);
        // only a processed deposit holds shares to withdraw
        (, uint48 requestedAt,,) = RELAY.deposits(depositId);
        if (requestedAt != 0) revert DepositNotProcessed(depositId);
        // the Autopilot refuses its own sAERO and an id wider than its 72-bit field
        if (destination == RELAY_TOKEN_ID || destination > type(uint72).max) revert InvalidDestination(destination);
        // a decaying destination would fall back to a fresh sAERO minted here, not to the caller
        if (VOTING_ESCROW.ownerOf(destination) != msg.sender) revert NotTokenOwner(destination);
        if (!VOTING_ESCROW.staked(destination).isPermanent) revert DestinationNotPermanent(destination);

        delete _weightOf[depositId];
        _depositIds.remove(depositId);
        totalDeposited -= weight;
    }

    function _register(uint256 depositId, uint256 destination) internal returns (uint256 withdrawalId) {
        RELAY.registerOnWithdrawQueue(depositId, destination);
        // the Autopilot appends each withdrawal, so this one is the tail of its queue
        (, withdrawalId,) = RELAY.withdrawQueue();
        _queuedRedeems.push(depositId);
        emit RedeemProcessed(depositId, withdrawalId);
    }

    function _depositRecord(uint256 depositId) internal view returns (DepositRecord memory record) {
        uint256 weight = _weightOf[depositId];
        if (weight == 0) return record;
        // the Autopilot clears `requestedAt` once it processes a deposit; `amount` is the net weight until then, then
        // the shares
        (, uint48 requestedAt, uint128 tokenId, uint128 amount) = RELAY.deposits(depositId);
        bool processed = requestedAt == 0;
        record = DepositRecord({
            depositId: depositId,
            weight: weight,
            depositProcessed: processed,
            requestedAt: requestedAt,
            shares: processed ? amount : 0,
            tokenId: tokenId
        });
    }

    /// The Autopilot pays oldest first: a withdrawal before `head` is paid, and every one is when `head` is zero.
    function _withdrawalRecord(uint256 depositId, uint40 head) internal view returns (WithdrawalRecord memory record) {
        Withdrawal memory w = _withdrawals[depositId];
        if (w.redeemer == address(0)) return record;
        record = WithdrawalRecord({
            depositId: depositId,
            redeemer: w.redeemer,
            requestedAt: w.requestedAt,
            destination: w.destination,
            withdrawalId: w.withdrawalId,
            weight: w.weight,
            rake: w.rake,
            status: WithdrawalStatus.Paid,
            processableAt: 0,
            queuePosition: 0
        });
        if (w.withdrawalId == 0) {
            record.status = WithdrawalStatus.Requested;
            record.processableAt = uint256(w.requestedAt) + REDEEM_WINDOW;
        } else if (head != 0 && w.withdrawalId >= head) {
            record.status = WithdrawalStatus.Queued;
            record.queuePosition = w.withdrawalId - head + 1;
        }
    }

    function _instantRake(uint256 weight) internal view returns (uint256) {
        return Math.mulDiv(weight, _rakes.instantRedeemPips, MAX_PIPS, Math.Rounding.Ceil);
    }
}
