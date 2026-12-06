// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import "../../src/LiquefiedAERO.sol";
import "../../src/LiquefiedStaking.sol";
import "../../src/LiquefiedAutopilot.sol";
import "../../src/interfaces/aero/IAeroV3.sol";
import "../../src/interfaces/aero/IAeroRelay.sol";
import "../mocks/MockToken.sol";

interface IRelayAdmin {
    function notifyReward(address token, uint256 amount) external;
    function processWithdrawals(uint256 maxEntries) external;
}

/// Aero's root Voter on Base (chain0), from the verified source of 0x49d7d4f17Ec56Ef8fA04E464AF5D1A4942CC31e6:
/// allocation for sAERO.
interface IAeroVoter {
    struct GaugeAllocation {
        address gauge;
        uint128 allocated;
        bytes data;
    }

    struct ChainAllocationDispatch {
        uint256 chainId;
        uint128 delta;
        uint256 gasLimit;
        uint256 value;
    }

    struct GaugeAllocationDispatch {
        uint256 chainId;
        uint256 gasLimit;
        uint256 value;
        GaugeAllocation[] gauges;
    }

    function allocate(
        uint256 _tokenId,
        ChainAllocationDispatch[] calldata _chainDispatches,
        GaugeAllocationDispatch[] calldata _gaugeDispatches,
        address _refundRecipient
    ) external payable;
}

/// @dev LiquefiedAutopilot on a Base fork, against Aero's live USDC Autopilot pool: AERO and sAERO deposits for LAERO,
///      the pool processing them, USDC rewards claimed and streamed to LAERO stakers as LUSDC (the live
///      LiquefiedVault), and redeems back to the redeemer's sAERO. LAERO's supply always equals the weight deposited
///      and not redeemed. Runs only with BASE_RPC_URL set; skipped otherwise.
contract LiquefiedAutopilotForkTest is Test {
    IAeroVotingEscrow constant VE = IAeroVotingEscrow(0xBF7977E1521e9a3032bf7243Ee4712f311f13915);
    IAeroVoter constant VOTER = IAeroVoter(0x49d7d4f17Ec56Ef8fA04E464AF5D1A4942CC31e6);
    IERC20 constant AERO = IERC20(0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee);
    IERC20 constant USDC = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);
    IERC4626 constant VAULT = IERC4626(0xc53955Ff4efED96f625a75ADDA4373A019de3690);
    /// Aero's USDC Autopilot (Maxi) pool
    IAeroRelay constant RELAY = IAeroRelay(0xAfa7cA53e0A63d94218728842ED286308435DD86);
    /// Aero's converter for it, which turns the pool's fees into USDC (`RelayCreated`)
    address constant CONVERTER = 0x0b3ECEDa818318c0f0fC4445cE5376Cf538346b5;
    uint256 constant BASE = 8453;
    address constant GAUGE_AU = 0xd424BA8ca9d4E278753DE76651a0095451e65cD1; // AERO/USDC basic
    uint256 constant KEEPER_WINDOW = 176_400;

    address safe = makeAddr("safe");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    /// streams what the autopilot's claimRevenue sends the staking
    address rewardsDistributor = makeAddr("rewardsDistributor");

    LiquefiedAERO laero;
    LiquefiedStaking staking;
    LiquefiedAutopilot autopilot;

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        _drainAeroQueue();

        laero = new LiquefiedAERO(safe);
        staking = new LiquefiedStaking(safe, IERC20(address(laero)), IERC20(address(VAULT)));
        autopilot = new LiquefiedAutopilot(safe, laero, RELAY, staking, treasury);
        vm.startPrank(safe);
        laero.setMinter(address(autopilot));
        staking.setRewardsDistributor(rewardsDistributor);
        vm.stopPrank();

        deal(address(AERO), alice, 10_000e18);
        deal(address(AERO), bob, 10_000e18);
        deal(address(AERO), carol, 10_000e18);
    }

    function test_wiring() public view {
        assertEq(address(autopilot.VOTING_ESCROW()), address(VE));
        assertEq(address(autopilot.TOKEN()), address(AERO));
        assertEq(address(autopilot.REWARD_TOKEN()), address(USDC));
        assertEq(address(autopilot.LIQUEFIED_VAULT()), address(VAULT));
        assertEq(address(autopilot.PRINCIPAL_TOKEN()), RELAY.principalToken());
        assertEq(address(autopilot.YIELD_TOKEN()), RELAY.yieldToken());
        assertEq(laero.minter(), address(autopilot));
    }

    function test_the_whole_lifecycle() public {
        // alice deposits AERO, bob his own sAERO
        uint256 idA = _depositAero(alice, 1_000e18);
        uint256 bobStake = _stake(bob, 500e18);
        uint256 idB = _depositStake(bob, bobStake);
        assertEq(laero.balanceOf(alice), 1_000e18, "alice LAERO 1:1");
        assertEq(laero.balanceOf(bob), 500e18, "bob LAERO 1:1");
        assertEq(VE.staked(bobStake).amount, 0, "bob's sAERO emptied");
        assertEq(VE.ownerOf(bobStake), bob, "bob keeps his sAERO");
        _solvent();

        // a pending deposit cannot be redeemed
        uint256 aliceStake = _lastStakeOf(alice);
        vm.startPrank(alice);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.DepositNotProcessed.selector, idA));
        autopilot.requestRedeem(idA, aliceStake);
        vm.stopPrank();

        // the pool processes both; their PT and YT come here
        _process(idA, idB);
        IERC20 pt = autopilot.PRINCIPAL_TOKEN();
        IERC20 yt = autopilot.YIELD_TOKEN();
        assertGt(pt.balanceOf(address(autopilot)), 0, "PT here");
        assertEq(pt.balanceOf(address(autopilot)), yt.balanceOf(address(autopilot)), "PT = YT");
        (,,, uint128 sharesA) = RELAY.deposits(idA);
        assertApproxEqRel(uint256(sharesA), 1_000e18, 0.01e18, "shares about the weight");

        // USDC reaches the pool; anyone claims it: 10% rake, the rest into the Vault for the staking
        _reward(10_000e6);
        uint256 owed = RELAY.claimable(address(autopilot), address(USDC));
        assertGt(owed, 0, "USDC accrued to the YT");
        vm.prank(safe);
        autopilot.setRakes(100_000, 10_000);
        vm.prank(carol);
        uint256 sent = autopilot.claimRevenue();
        assertGt(sent, 0, "LUSDC sent");
        assertApproxEqAbs(USDC.balanceOf(treasury), owed / 10, 1, "10% rake");
        assertEq(USDC.balanceOf(address(autopilot)), 0, "all USDC out");
        assertEq(VAULT.balanceOf(address(staking)), sent, "the staking holds it");
        assertEq(staking.rewardRate(), 0, "nothing streams until the rewards distributor says so");

        // carol stakes LAERO; the rewards distributor streams what the staking holds
        uint256 idC = _depositAero(carol, 2_000e18);
        vm.startPrank(carol);
        laero.approve(address(staking), type(uint256).max);
        staking.stake(2_000e18);
        vm.stopPrank();
        uint256 streamed = staking.rewardsToStream();
        assertEq(streamed, sent);
        vm.prank(rewardsDistributor);
        staking.notifyRewardAmount(streamed);
        skip(97 hours);
        vm.prank(carol);
        staking.getReward();
        assertApproxEqRel(VAULT.balanceOf(carol), streamed, 0.001e18, "carol earned the stream");

        // alice redeems her deposit to her emptied sAERO; the pool settles it from its idle weight
        _process(idC, idC);
        uint256 before = laero.totalSupply();
        vm.prank(alice);
        uint256 burned = autopilot.requestRedeem(idA, aliceStake);
        assertEq(burned, 1_000e18, "burns the weight it brought");
        assertEq(laero.totalSupply(), before - 1_000e18);
        assertEq(autopilot.getDeposit(idA).weight, 0);
        _solvent();
        _processRedeem(idA);
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        assertApproxEqAbs(VE.staked(aliceStake).amount, 1_000e18, 1e9, "alice has her AERO back as sAERO");

        // and cannot redeem it twice
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.NotDeposited.selector, idA));
        autopilot.requestRedeem(idA, aliceStake);
    }

    function test_getDeposits_lists_what_can_be_redeemed() public {
        uint256 idA = _depositAero(alice, 10e18);
        uint256 idB = _depositAero(bob, 30e18);
        uint256 idC = _depositAero(carol, 100e18);

        // all pending, each with the LAERO its redeem burns
        (LiquefiedAutopilot.DepositRecord[] memory list, uint256 total) = autopilot.getDeposits(0, 10);
        assertEq(total, 3);
        assertEq(list.length, 3);
        for (uint256 i; i < 3; ++i) {
            assertFalse(list[i].depositProcessed, "in the activation queue");
            assertGt(list[i].requestedAt, 0);
            assertGt(list[i].weight, 0);
            assertEq(list[i].shares, 0, "no shares while pending");
            LiquefiedAutopilot.DepositRecord memory one = autopilot.getDeposit(list[i].depositId);
            assertEq(one.depositId, list[i].depositId);
            assertEq(one.weight, list[i].weight);
            assertEq(one.requestedAt, list[i].requestedAt);
            assertEq(one.tokenId, list[i].tokenId);
        }
        // paging, also with a limit too large to add to the offset
        _assertPage(1, type(uint256).max, 2);
        _assertPage(0, type(uint256).max, 3);
        _assertPage(5, type(uint256).max, 0);
        _assertPage(1, 10, 2);
        _assertPage(0, 2, 2);
        _assertPage(3, 10, 0);
        _assertPage(9, 10, 0);
        // a deposit not made here reads all zero
        assertEq(autopilot.getDeposit(999_999_999).depositId, 0);

        // processed: shares, no request time
        skip(KEEPER_WINDOW + 1);
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (idA, idB, idC);
        RELAY.processOverduePending(ids);
        (list,) = autopilot.getDeposits(0, 10);
        for (uint256 i; i < 3; ++i) {
            assertTrue(list[i].depositProcessed, "processed");
            assertEq(list[i].requestedAt, 0);
            assertApproxEqRel(list[i].shares, list[i].weight, 0.01e18, "shares about the weight");
        }

        // a redeemed deposit leaves the list
        uint256 aliceStake = _lastStakeOf(alice);
        vm.startPrank(alice);
        laero.approve(address(autopilot), type(uint256).max);
        autopilot.requestRedeem(idA, aliceStake);
        vm.stopPrank();
        (list, total) = autopilot.getDeposits(0, 10);
        assertEq(total, 2);
        assertEq(autopilot.getDeposit(idA).weight, 0, "redeemed: all zero");
        for (uint256 i; i < list.length; ++i) {
            assertTrue(list[i].depositId != idA, "redeemed one gone");
        }

        // claimable: what the Autopilot owes plus what is held
        assertEq(autopilot.claimable(), 0);
        _reward(1_000e6);
        uint256 owed = RELAY.claimable(address(autopilot), address(USDC));
        assertGt(owed, 0);
        assertEq(autopilot.claimable(), owed);
        uint256 sent = autopilot.claimRevenue();
        assertEq(autopilot.claimable(), 0, "all claimed and sent on");
        assertEq(VAULT.balanceOf(address(staking)), sent, "the staking holds it");
    }

    function test_withdrawal_is_tracked_until_processed() public {
        uint256 idA = _depositAero(alice, 50e18);
        uint256 idB = _depositAero(bob, 20e18);
        // pending deposits count by their weight
        assertApproxEqAbs(autopilot.totalBacking(), autopilot.totalDeposited(), 2, "backing while pending");
        _process(idA, idB);
        assertApproxEqRel(autopilot.totalBacking(), autopilot.totalDeposited(), 0.001e18, "backing once processed");
        assertGe(autopilot.totalBacking() + 2, autopilot.totalDeposited(), "never short but for rounding");

        // not redeemed: nothing to show
        LiquefiedAutopilot.WithdrawalRecord memory withdrawal = autopilot.getWithdrawal(idA);
        assertEq(uint8(withdrawal.status), uint8(LiquefiedAutopilot.WithdrawalStatus.None));
        assertEq(withdrawal.redeemer, address(0));
        assertEq(autopilot.getPendingWithdrawals().length, 0);

        // requested: the LAERO is burned, the shares wait here out the window
        uint256 aliceStake = _lastStakeOf(alice);
        uint256 before = VE.staked(aliceStake).amount;
        vm.startPrank(alice);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.RedeemRequested(alice, idA, aliceStake, 50e18, 0, block.timestamp + KEEPER_WINDOW);
        autopilot.requestRedeem(idA, aliceStake);
        vm.stopPrank();
        withdrawal = autopilot.getWithdrawal(idA);
        assertEq(uint8(withdrawal.status), uint8(LiquefiedAutopilot.WithdrawalStatus.Requested));
        assertEq(withdrawal.depositId, idA);
        assertEq(withdrawal.redeemer, alice);
        assertEq(withdrawal.destination, aliceStake);
        assertEq(withdrawal.weight, 50e18);
        assertEq(withdrawal.withdrawalId, 0, "not at the Autopilot yet");
        assertEq(withdrawal.processableAt, block.timestamp + KEEPER_WINDOW);
        _assertPending(withdrawal);
        assertEq(RELAY.escrowedShares(address(autopilot)), 0, "nothing queued at Aero");
        // the requested shares do not count as backing
        assertApproxEqRel(autopilot.totalBacking(), autopilot.totalDeposited(), 0.001e18, "backing after the request");

        // not before the window
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));
        skip(KEEPER_WINDOW - 1);
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));

        // queued: anyone sends it once due
        skip(1);
        (, uint40 tailBefore,) = RELAY.withdrawQueue();
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.RedeemProcessed(idA, tailBefore + 1);
        vm.prank(carol);
        assertEq(autopilot.processRedeems(_one(idA)), 1);
        withdrawal = autopilot.getWithdrawal(idA);
        assertEq(uint8(withdrawal.status), uint8(LiquefiedAutopilot.WithdrawalStatus.Queued));
        (uint40 head, uint40 tail,) = RELAY.withdrawQueue();
        assertEq(withdrawal.withdrawalId, tail, "the Autopilot's withdrawal id");
        assertEq(withdrawal.queuePosition, withdrawal.withdrawalId - head + 1);
        assertEq(withdrawal.processableAt, 0);
        _assertPending(withdrawal);
        assertApproxEqRel(autopilot.totalBacking(), autopilot.totalDeposited(), 0.001e18, "backing once queued");
        // a second time: already sent
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));

        // paid
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        withdrawal = autopilot.getWithdrawal(idA);
        assertEq(uint8(withdrawal.status), uint8(LiquefiedAutopilot.WithdrawalStatus.Paid));
        assertEq(withdrawal.queuePosition, 0);
        assertEq(withdrawal.weight, 50e18, "the record stays");
        assertEq(autopilot.getPendingWithdrawals().length, 0, "paid: not pending");
        assertApproxEqAbs(VE.staked(aliceStake).amount - before, 50e18, 1e9, "weight landed");
    }

    function test_only_the_owner_votes_and_it_reaches_the_autopilot() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.expressVote(1, 1, "", "");

        bytes memory call = abi.encodeCall(IAeroRelay.expressVote, (1, 1, bytes(""), "for"));
        vm.mockCall(address(RELAY), call, "");
        vm.expectCall(address(RELAY), call);
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.VoteExpressed(1, 1, "", "for");
        vm.prank(safe);
        autopilot.expressVote(1, 1, "", "for");
    }

    function test_only_the_owner_delegates_the_pt() public {
        IAeroRelayVotes pt = IAeroRelayVotes(address(autopilot.PRINCIPAL_TOKEN()));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.delegate(bob);

        vm.prank(safe);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        autopilot.delegate(address(0));

        address before = pt.delegates(address(autopilot));
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.DelegateChanged(before, bob);
        vm.prank(safe);
        autopilot.delegate(bob);
        assertEq(pt.delegates(address(autopilot)), bob, "delegated");

        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.DelegateChanged(bob, address(autopilot));
        vm.prank(safe);
        autopilot.delegate(address(autopilot));
        assertEq(pt.delegates(address(autopilot)), address(autopilot), "back to itself");
    }

    /// Moving to a new LiquefiedAutopilot: the Safe makes it LAERO's minter; the old one only redeems and its revenue
    /// still reaches the same staking; holders move by redeeming on the old one and depositing into the new one.
    function test_migration_to_a_new_autopilot() public {
        uint256 idA = _depositAero(alice, 100e18);
        uint256 idC = _depositAero(carol, 50e18);
        vm.startPrank(carol);
        laero.approve(address(staking), type(uint256).max);
        staking.stake(50e18);
        vm.stopPrank();
        _process(idA, idC);

        LiquefiedAutopilot next = new LiquefiedAutopilot(safe, laero, RELAY, staking, treasury);
        vm.startPrank(safe);
        autopilot.setRakes(100_000, 10_000);
        laero.setMinter(address(next));
        vm.stopPrank();

        // the old one takes no more deposits: it cannot mint
        vm.startPrank(bob);
        AERO.approve(address(autopilot), 10e18);
        vm.expectRevert(LiquefiedAERO.NotMinter.selector);
        autopilot.deposit(10e18, bob);
        vm.stopPrank();

        // what the old deposits still earn reaches the same staking: no role to move
        _reward(1_000e6);
        uint256 streamed = autopilot.claimRevenue();
        assertGt(streamed, 0, "the old one still sends its revenue");
        vm.prank(rewardsDistributor);
        staking.notifyRewardAmount(streamed);
        skip(97 hours);
        vm.prank(carol);
        staking.getReward();
        assertApproxEqRel(VAULT.balanceOf(carol), streamed, 0.001e18, "stakers earned it");

        // alice moves: redeem on the old one, then deposit the sAERO into the new one
        uint256 aliceStake = _lastStakeOf(alice);
        vm.startPrank(alice);
        laero.approve(address(autopilot), type(uint256).max);
        autopilot.requestRedeem(idA, aliceStake);
        vm.stopPrank();
        _processRedeem(idA);
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        uint256 back = VE.staked(aliceStake).amount;
        assertApproxEqAbs(back, 100e18, 1e9, "alice has her weight back");
        vm.startPrank(alice);
        VE.approve(address(next), aliceStake);
        next.depositStake(aliceStake, alice);
        vm.stopPrank();
        assertEq(laero.balanceOf(alice), back, "LAERO again, 1:1");

        // one LAERO, backed across both
        assertEq(laero.totalSupply(), autopilot.totalDeposited() + next.totalDeposited(), "supply = both");
        assertEq(autopilot.totalDeposited(), 50e18, "carol's still in the old one");
    }

    function test_redeem_needs_a_permanent_sAERO_of_the_caller() public {
        uint256 id = _depositAero(alice, 100e18);
        _process(id, id);
        uint256 aliceStake = _lastStakeOf(alice);
        vm.prank(alice);
        laero.approve(address(autopilot), type(uint256).max);

        // someone else's sAERO
        uint256 bobStake = _stake(bob, 10e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.NotTokenOwner.selector, bobStake));
        autopilot.requestRedeem(id, bobStake);

        // a decaying one would fall back to a fresh sAERO minted here
        vm.startPrank(alice);
        AERO.approve(address(VE), 10e18);
        uint256 decaying = VE.createStake(10e18, 52, false);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.DestinationNotPermanent.selector, decaying));
        autopilot.requestRedeem(id, decaying);
        autopilot.requestRedeem(id, aliceStake);
        vm.stopPrank();
    }

    function test_redeem_needs_the_LAERO() public {
        uint256 id = _depositAero(alice, 100e18);
        _process(id, id);
        uint256 aliceStake = _lastStakeOf(alice);
        vm.startPrank(alice);
        laero.transfer(bob, 1);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectRevert();
        autopilot.requestRedeem(id, aliceStake);
        vm.stopPrank();
    }

    function test_allocated_sAERO_is_refused() public {
        uint256 stake = _stake(bob, 100e18);
        IAeroVoter.GaugeAllocation[] memory gauges = new IAeroVoter.GaugeAllocation[](1);
        gauges[0] = IAeroVoter.GaugeAllocation({gauge: GAUGE_AU, allocated: 100e18, data: ""});
        _allocate(bob, stake, gauges);
        vm.startPrank(bob);
        VE.approve(address(autopilot), stake);
        vm.expectRevert();
        autopilot.depositStake(stake, bob);
        vm.stopPrank();
        assertEq(VE.ownerOf(stake), bob);
        assertEq(laero.totalSupply(), 0);
    }

    /// An expired decaying sAERO still holds its AERO, and the Autopilot takes its whole amount: LAERO 1:1 for it.
    function test_an_expired_sAERO_deposits() public {
        vm.startPrank(bob);
        AERO.approve(address(VE), 20e18);
        uint256 stake = VE.createStake(20e18, 1, false);
        vm.stopPrank();
        skip(15 days);
        assertLt(VE.staked(stake).end, block.timestamp, "expired");

        uint256 id = _depositStake(bob, stake);
        assertEq(laero.balanceOf(bob), autopilot.getDeposit(id).weight, "LAERO for the weight received");
        assertApproxEqRel(autopilot.getDeposit(id).weight, 20e18, 0.01e18, "its whole amount, net of any VPM fee");
        assertEq(VE.staked(stake).amount, 0, "emptied");
        assertEq(VE.ownerOf(stake), bob, "back to bob");
        _solvent();
    }

    function test_deposit_floor_and_pause() public {
        vm.startPrank(alice);
        AERO.approve(address(autopilot), type(uint256).max);
        // no floor of its own: Aero's (an sAERO holds at least 1 AERO, the Autopilot takes at least its minDeposit) refuses it
        vm.expectRevert();
        autopilot.deposit(0.5e18, alice);
        vm.stopPrank();
        assertEq(laero.totalSupply(), 0);

        vm.prank(safe);
        autopilot.pause();
        vm.prank(alice);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        autopilot.deposit(10e18, alice);
    }

    function test_owner_cannot_move_the_position() public {
        uint256 id = _depositAero(alice, 100e18);
        _process(id, id);
        address pt = address(autopilot.PRINCIPAL_TOKEN());
        address yt = address(autopilot.YIELD_TOKEN());
        vm.startPrank(safe);
        for (uint256 i; i < 3; ++i) {
            address token = [pt, yt, address(USDC)][i];
            vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.CannotRescue.selector, token));
            autopilot.rescueERC20(IERC20(token), safe, 1);
        }
        vm.expectRevert(LiquefiedAutopilot.RakeAboveCeiling.selector);
        autopilot.setRakes(200_001, 10_000);
        vm.expectRevert(LiquefiedAutopilot.RenounceDisabled.selector);
        autopilot.renounceOwnership();
        vm.stopPrank();
    }

    function test_strangers_cannot_steer() public {
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.setRakes(1, 10_000);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.rescueStake(1, alice);
        vm.expectRevert(LiquefiedAERO.NotMinter.selector);
        laero.mint(alice, 1);
        vm.stopPrank();
    }

    // ───────────────────────────────────────────── constructor

    function test_the_constructor_refuses_missing_or_wrong_parts() public {
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        new LiquefiedAutopilot(safe, LiquefiedAERO(address(0)), RELAY, staking, treasury);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        new LiquefiedAutopilot(safe, laero, IAeroRelay(address(0)), staking, treasury);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, LiquefiedStaking(address(0)), treasury);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, staking, address(0));

        // a staking of another LAERO
        LiquefiedAERO other = new LiquefiedAERO(safe);
        LiquefiedStaking otherStaking = new LiquefiedStaking(safe, IERC20(address(other)), IERC20(address(VAULT)));
        vm.expectRevert(LiquefiedAutopilot.WrongStaking.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, otherStaking, treasury);

        // an Autopilot that does not pay the vault's asset alone
        address[] memory rewards = new address[](1);
        rewards[0] = address(AERO);
        vm.mockCall(address(RELAY), abi.encodeWithSelector(IAeroRelay.rewardTokens.selector), abi.encode(rewards));
        vm.expectRevert(LiquefiedAutopilot.WrongRelay.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, staking, treasury);
        address[] memory two = new address[](2);
        (two[0], two[1]) = (address(USDC), address(AERO));
        vm.mockCall(address(RELAY), abi.encodeWithSelector(IAeroRelay.rewardTokens.selector), abi.encode(two));
        vm.expectRevert(LiquefiedAutopilot.WrongRelay.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, staking, treasury);
        vm.clearMockedCalls();

        // a Protocol Autopilot, whose owner could eject the LiquefiedAutopilot's deposits
        assertEq(uint8(RELAY.relayType()), uint8(IAeroRelay.RelayType.Maxi), "the live USDC Autopilot is a Maxi");
        vm.mockCall(
            address(RELAY),
            abi.encodeWithSelector(IAeroRelay.relayType.selector),
            abi.encode(IAeroRelay.RelayType.ProtocolL1)
        );
        vm.expectRevert(LiquefiedAutopilot.WrongRelay.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, staking, treasury);
    }

    // ───────────────────────────────────────────── deposits

    function test_deposits_need_a_recipient_and_the_callers_sAERO() public {
        vm.startPrank(alice);
        AERO.approve(address(autopilot), type(uint256).max);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        autopilot.deposit(10e18, address(0));
        vm.stopPrank();

        uint256 bobStake = _stake(bob, 10e18);
        vm.prank(bob);
        VE.approve(address(autopilot), bobStake);
        vm.prank(bob);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        autopilot.depositStake(bobStake, address(0));
        // alice cannot deposit bob's sAERO, even with his approval to the autopilot
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.NotTokenOwner.selector, bobStake));
        autopilot.depositStake(bobStake, alice);
        assertEq(VE.ownerOf(bobStake), bob, "bob keeps it");
    }

    /// The autopilot mints only for a deposit the Autopilot recorded for it, from that sAERO, with weight.
    function test_a_deposit_the_autopilot_did_not_record_mints_nothing() public {
        vm.mockCall(
            address(RELAY),
            abi.encodeWithSelector(IAeroRelay.deposits.selector),
            abi.encode(address(0xdead), uint48(block.timestamp), uint128(0), uint128(1e18))
        );
        vm.startPrank(alice);
        AERO.approve(address(autopilot), 10e18);
        vm.expectRevert(); // DepositNotRecorded(the new sAERO)
        autopilot.deposit(10e18, alice);
        vm.stopPrank();
        assertEq(laero.totalSupply(), 0, "no LAERO");
    }

    // ───────────────────────────────────────────── revenue

    function test_a_claim_with_nothing_to_claim_does_nothing() public {
        vm.recordLogs();
        vm.prank(carol);
        assertEq(autopilot.claimRevenue(), 0);
        assertEq(vm.getRecordedLogs().length, 0, "no transfer, no event");
        assertEq(VAULT.balanceOf(address(staking)), 0);
    }

    function test_usdc_sent_here_by_anyone_reaches_the_staking() public {
        deal(address(USDC), address(autopilot), 50e6);
        vm.prank(safe);
        autopilot.setRakes(100_000, 10_000);
        uint256 sent = autopilot.claimRevenue();
        assertEq(USDC.balanceOf(treasury), 5e6, "10% rake");
        assertEq(VAULT.balanceOf(address(staking)), sent, "the rest, as LUSDC");
        assertEq(staking.rewardsToStream(), sent, "waiting for the rewards distributor");
    }

    // ───────────────────────────────────────────── VoterPaymentsModule

    function test_anyone_syncs_the_voter_payments_module() public {
        address previous = RELAY.vpm();
        assertTrue(VE.isApprovedForAll(address(autopilot), previous));
        address next = makeAddr("nextVpm");
        vm.mockCall(address(RELAY), abi.encodeWithSelector(IAeroRelay.vpm.selector), abi.encode(next));
        assertFalse(VE.isApprovedForAll(address(autopilot), next));
        vm.prank(carol);
        autopilot.syncVoterPaymentsModule();
        assertTrue(VE.isApprovedForAll(address(autopilot), next), "the new VPM may move its sAERO");
        assertFalse(VE.isApprovedForAll(address(autopilot), previous), "the previous VPM may not");
        // nothing changed: nothing to do
        autopilot.syncVoterPaymentsModule();
        assertTrue(VE.isApprovedForAll(address(autopilot), next));
    }

    // ───────────────────────────────────────────── owner

    function test_the_owner_pauses_and_unpauses_deposits() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.pause();
        vm.prank(safe);
        autopilot.pause();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.unpause();
        vm.prank(safe);
        vm.expectEmit(address(autopilot));
        emit Pausable.Unpaused(safe);
        autopilot.unpause();
        assertGt(_depositAero(alice, 10e18), 0, "deposits again");
    }

    function test_the_owner_moves_the_treasury() public {
        address next = makeAddr("nextTreasury");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.setTreasury(next);
        vm.startPrank(safe);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        autopilot.setTreasury(address(0));
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.TreasurySet(treasury, next);
        autopilot.setTreasury(next);
        autopilot.setRakes(200_000, 10_000);
        vm.stopPrank();
        assertEq(autopilot.treasury(), next);

        deal(address(USDC), address(autopilot), 10e6);
        autopilot.claimRevenue();
        assertEq(USDC.balanceOf(next), 2e6, "the rake goes to the new treasury");
        assertEq(USDC.balanceOf(treasury), 0);
    }

    function test_the_owner_rescues_a_stray_token() public {
        MockToken stray = new MockToken("STRAY");
        stray.mint(address(autopilot), 7e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.rescueERC20(IERC20(address(stray)), alice, 7e18);
        vm.startPrank(safe);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        autopilot.rescueERC20(IERC20(address(stray)), address(0), 7e18);
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.TokensRescued(address(stray), carol, 7e18);
        autopilot.rescueERC20(IERC20(address(stray)), carol, 7e18);
        vm.stopPrank();
        assertEq(stray.balanceOf(carol), 7e18);
    }

    function test_the_owner_rescues_a_stray_sAERO() public {
        uint256 stray = _stake(carol, 5e18);
        vm.prank(carol);
        VE.transferFrom(carol, address(autopilot), stray);
        vm.startPrank(safe);
        vm.expectRevert(LiquefiedAutopilot.ZeroAddress.selector);
        autopilot.rescueStake(stray, address(0));
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.StakeRescued(stray, carol);
        autopilot.rescueStake(stray, carol);
        vm.stopPrank();
        assertEq(VE.ownerOf(stray), carol, "back with its owner");
    }

    // ───────────────────────────────────────────── redeem window

    function test_the_redeem_window_is_the_autopilots_keeper_window() public {
        assertEq(autopilot.REDEEM_WINDOW(), RELAY.relayConfig().keeperWindow);
        assertEq(autopilot.REDEEM_WINDOW(), KEEPER_WINDOW);
        assertEq(autopilot.rakes().instantRedeemPips, 10_000, "1% to start");

        // an Autopilot without a keeper window is refused
        IAeroRelay.RelayConfig memory config = RELAY.relayConfig();
        config.keeperWindow = 0;
        vm.mockCall(address(RELAY), abi.encodeWithSelector(IAeroRelay.relayConfig.selector), abi.encode(config));
        vm.expectRevert(LiquefiedAutopilot.WrongRelay.selector);
        new LiquefiedAutopilot(safe, laero, RELAY, staking, treasury);
    }

    /// Fresh LAERO from a pending deposit cannot take the processed deposits' shares out at once: the redeem waits the
    /// window, by which time the pending deposit can be processed, and the operator has it processed before sending.
    function test_a_pending_deposit_cannot_rotate_the_position_out() public {
        uint256 idA = _depositAero(alice, 1_000e18);
        _process(idA, idA);
        IERC20 pt = autopilot.PRINCIPAL_TOKEN();
        uint256 sharesBefore = pt.balanceOf(address(autopilot));

        // the attacker deposits and at once redeems alice's processed deposit with the LAERO just minted
        uint256 idX = _depositAero(bob, 1_000e18);
        uint256 bobStake = _lastStakeOf(bob);
        vm.startPrank(bob);
        laero.approve(address(autopilot), type(uint256).max);
        autopilot.requestRedeem(idA, bobStake);
        vm.stopPrank();
        assertEq(pt.balanceOf(address(autopilot)), sharesBefore, "nothing left the Autopilot");
        assertEq(RELAY.escrowedShares(address(autopilot)), 0, "no exit queued");
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));

        // the Autopilot's keeper ignores the attacker's deposit; once the window has passed, the operator has it
        // processed through the Autopilot's own processOverduePending, then the redeem is sent
        skip(KEEPER_WINDOW);
        (, uint48 pendingAt,,) = RELAY.deposits(idX);
        assertGt(pendingAt, 0, "still pending at Aero");
        vm.prank(makeAddr("operator"));
        RELAY.processOverduePending(_one(idX));
        autopilot.processRedeems(_one(idA));
        (, pendingAt,,) = RELAY.deposits(idX);
        assertEq(pendingAt, 0, "the attacker's deposit holds its shares");

        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        (,,, uint128 sharesX) = RELAY.deposits(idX);
        assertEq(pt.balanceOf(address(autopilot)), sharesX, "this contract still holds shares for all it owes");
        assertGt(sharesX, 0);
        _solvent();
    }

    function test_processRedeems_sends_anyones_due_redeems_and_skips_the_rest() public {
        uint256 idA = _depositAero(alice, 10e18);
        uint256 idB = _depositAero(bob, 20e18);
        uint256 idC = _depositAero(carol, 30e18);
        _process3(idA, idB, idC);
        _request(alice, idA);
        skip(1 hours);
        _request(bob, idB);
        skip(KEEPER_WINDOW - 1 hours);

        // alice's is due, bob's not yet, carol's not requested, an unknown id: only alice's goes
        uint256[] memory ids = new uint256[](4);
        (ids[0], ids[1], ids[2], ids[3]) = (idA, idB, idC, 999_999_999);
        vm.prank(carol);
        assertEq(autopilot.processRedeems(ids), 1);
        assertEq(uint8(autopilot.getWithdrawal(idB).status), uint8(LiquefiedAutopilot.WithdrawalStatus.Requested));

        skip(1 hours);
        vm.prank(carol);
        assertEq(autopilot.processRedeems(ids), 1, "bob's now; alice's already sent");
        assertEq(uint8(autopilot.getWithdrawal(idB).status), uint8(LiquefiedAutopilot.WithdrawalStatus.Queued));
    }

    function test_the_operator_releases_redeems_before_the_window() public {
        uint256 idA = _depositAero(alice, 10e18);
        uint256 idB = _depositAero(bob, 20e18);
        _process(idA, idB);
        _request(alice, idA);

        // inside the window: anyone's call sends nothing, and nobody is the operator yet
        vm.prank(carol);
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));
        vm.prank(safe);
        autopilot.setOperator(bob);
        vm.prank(carol);
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));

        // the operator's call sends it at once: alice's goes; bob's deposit (not requested) and an unknown id are skipped
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (idA, idB, 999_999_999);
        (, uint40 tailBefore,) = RELAY.withdrawQueue();
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.RedeemProcessed(idA, tailBefore + 1);
        vm.prank(bob);
        assertEq(autopilot.processRedeems(ids), 1);
        LiquefiedAutopilot.WithdrawalRecord memory withdrawal = autopilot.getWithdrawal(idA);
        assertEq(uint8(withdrawal.status), uint8(LiquefiedAutopilot.WithdrawalStatus.Queued));
        assertEq(withdrawal.withdrawalId, tailBefore + 1);
        assertGt(autopilot.getDeposit(idB).weight, 0, "bob's deposit stays");

        // already sent, for the operator and for anyone after the window
        vm.prank(bob);
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));
        skip(KEEPER_WINDOW);
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idA));

        // with the operator unset, the window holds again
        vm.prank(safe);
        autopilot.setOperator(address(0));
        _request(bob, idB);
        vm.prank(bob);
        vm.expectRevert(LiquefiedAutopilot.NothingToProcess.selector);
        autopilot.processRedeems(_one(idB));
        _solvent();
    }

    function test_redeems_are_checked_before_the_autopilot_is_called() public {
        uint256 id = _depositAero(alice, 10e18);
        uint256 aliceStake = _lastStakeOf(alice);
        vm.startPrank(alice);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.DepositNotProcessed.selector, id));
        autopilot.requestRedeem(id, aliceStake);
        vm.stopPrank();

        _process(id, id);
        uint256 relayToken = RELAY.relayConfig().tokenId;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.InvalidDestination.selector, relayToken));
        autopilot.requestRedeem(id, relayToken);
        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(LiquefiedAutopilot.InvalidDestination.selector, uint256(type(uint72).max) + 1)
        );
        autopilot.requestRedeem(id, uint256(type(uint72).max) + 1);
    }

    // ───────────────────────────────────────────── instant redeem

    function test_instant_redeem_pays_the_rake_and_queues_at_once() public {
        uint256 idA = _depositAero(alice, 100e18);
        _depositAero(bob, 10e18);
        _process(idA, idA);
        vm.prank(bob);
        laero.transfer(alice, 1e18); // the rake: 1% of 100
        uint256 aliceStake = _lastStakeOf(alice);
        assertEq(autopilot.instantRedeemRake(idA), 1e18);

        vm.startPrank(alice);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.RakeAboveMax.selector, 1e18, 1e18 - 1));
        autopilot.instantRedeem(idA, aliceStake, 1e18 - 1);
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.RedeemRequested(alice, idA, aliceStake, 100e18, 1e18, block.timestamp);
        (uint256 weight, uint256 rake) = autopilot.instantRedeem(idA, aliceStake, 1e18);
        vm.stopPrank();
        assertEq(weight, 100e18);
        assertEq(rake, 1e18);
        assertEq(laero.balanceOf(alice), 0);
        assertEq(laero.balanceOf(treasury), 1e18, "the rake, in LAERO, to the treasury");
        _solvent(); // sent, not burned

        LiquefiedAutopilot.WithdrawalRecord memory w = autopilot.getWithdrawal(idA);
        assertEq(uint8(w.status), uint8(LiquefiedAutopilot.WithdrawalStatus.Queued), "no window");
        assertEq(w.rake, 1e18);
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        assertApproxEqAbs(VE.staked(aliceStake).amount, 100e18, 1e9, "paid");
    }

    /// The rake rounds up, so splitting nothing off and dust deposits cannot dodge it.
    function test_the_instant_rake_rounds_up() public {
        vm.prank(safe);
        autopilot.setRakes(0, 5_000);
        uint256 id = _depositAero(alice, 1e18 + 1);
        _process(id, id);
        uint256 w = autopilot.getDeposit(id).weight;
        assertEq(autopilot.instantRedeemRake(id), (w * 5_000 + 999_999) / 1_000_000);
    }

    function test_the_operator_pays_the_instant_rake_and_redeems_at_once_by_request_and_release() public {
        uint256 id = _depositAero(bob, 100e18);
        uint256 other = _depositAero(carol, 50e18);
        _process(id, other);
        uint256 bobStake = _lastStakeOf(bob);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.setOperator(bob);
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.OperatorSet(address(0), bob);
        vm.prank(safe);
        autopilot.setOperator(bob);
        assertEq(autopilot.operator(), bob);
        assertEq(autopilot.instantRedeemRake(id), 1e18, "the same for everyone");

        // the instant redeem charges the operator too
        vm.startPrank(bob);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedAutopilot.RakeAboveMax.selector, 1e18, 0));
        autopilot.instantRedeem(id, bobStake, 0);

        // free and at once: request, then release
        autopilot.requestRedeem(id, bobStake);
        assertEq(autopilot.processRedeems(_one(id)), 1);
        vm.stopPrank();
        assertEq(uint8(autopilot.getWithdrawal(id).status), uint8(LiquefiedAutopilot.WithdrawalStatus.Queued));
        assertEq(autopilot.getWithdrawal(id).rake, 0);
        assertEq(laero.balanceOf(treasury), 0);

        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.OperatorSet(bob, address(0));
        vm.prank(safe);
        autopilot.setOperator(address(0));
        assertEq(autopilot.operator(), address(0));
    }

    function test_the_rakes_stay_within_their_ceiling() public {
        uint256 max = autopilot.MAX_RAKE_PIPS();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        autopilot.setRakes(0, 0);
        vm.startPrank(safe);
        vm.expectRevert(LiquefiedAutopilot.RakeAboveCeiling.selector);
        autopilot.setRakes(0, max + 1);
        vm.expectEmit(address(autopilot));
        emit LiquefiedAutopilot.RakesSet(max, 0);
        autopilot.setRakes(max, 0);
        vm.stopPrank();
        LiquefiedAutopilot.Rakes memory r = autopilot.rakes();
        assertEq(r.protocolPips, max);
        assertEq(r.instantRedeemPips, 0);
    }

    /// Pausing stops `instantRedeem`, never `requestRedeem` or `processRedeems`, the operator's early release included.
    function test_pause_stops_instant_redeems_but_never_redeems() public {
        uint256 idA = _depositAero(alice, 10e18);
        uint256 idB = _depositAero(bob, 10e18);
        _process(idA, idB);
        uint256 bobStake = _lastStakeOf(bob);
        // the rake
        _depositAero(bob, 1e18);
        vm.prank(safe);
        autopilot.pause();

        vm.startPrank(bob);
        laero.approve(address(autopilot), type(uint256).max);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        autopilot.instantRedeem(idB, bobStake, type(uint256).max);
        vm.stopPrank();

        // the operator still releases at once
        vm.prank(safe);
        autopilot.setOperator(carol);
        _request(bob, idB);
        vm.prank(carol);
        assertEq(autopilot.processRedeems(_one(idB)), 1);
        assertEq(
            uint8(autopilot.getWithdrawal(idB).status),
            uint8(LiquefiedAutopilot.WithdrawalStatus.Queued),
            "released while paused"
        );

        _request(alice, idA);
        _processRedeem(idA);
        assertEq(
            uint8(autopilot.getWithdrawal(idA).status),
            uint8(LiquefiedAutopilot.WithdrawalStatus.Queued),
            "redeems never stop"
        );
    }

    /// Rotating the position out through `instantRedeem` costs the rake on all the weight rotated out.
    function test_rotating_through_instant_redeem_costs_the_rake() public {
        uint256 idA = _depositAero(alice, 1_000e18);
        _process(idA, idA);
        _depositAero(bob, 1_010e18);
        uint256 bobStake = _lastStakeOf(bob);
        vm.startPrank(bob);
        laero.approve(address(autopilot), type(uint256).max);
        (, uint256 rake) = autopilot.instantRedeem(idA, bobStake, type(uint256).max);
        vm.stopPrank();
        assertEq(rake, 10e18, "1% of the weight rotated out");
        assertEq(laero.balanceOf(treasury), 10e18, "kept by the protocol");
        _solvent();
    }

    /// Pending: the requested redeems and those still in the Autopilot's queue, which pays oldest first.
    function test_pending_withdrawals_drop_off_once_paid() public {
        uint256 idA = _depositAero(alice, 10e18);
        uint256 idB = _depositAero(bob, 20e18);
        uint256 idC = _depositAero(carol, 30e18);
        _process3(idA, idB, idC);
        _depositAero(carol, 1e18); // the rake

        _request(alice, idA);
        _processRedeem(idA);
        _request(bob, idB);
        uint256 carolStake = _lastStakeOf(carol);
        vm.startPrank(carol);
        laero.approve(address(autopilot), type(uint256).max);
        autopilot.instantRedeem(idC, carolStake, type(uint256).max);
        vm.stopPrank();

        // bob's requested, then alice's and carol's in queue order
        LiquefiedAutopilot.WithdrawalRecord[] memory list = autopilot.getPendingWithdrawals();
        assertEq(list.length, 3);
        assertEq(list[0].depositId, idB);
        assertEq(uint8(list[0].status), uint8(LiquefiedAutopilot.WithdrawalStatus.Requested));
        assertEq(list[1].depositId, idA);
        assertEq(list[2].depositId, idC);
        assertEq(list[2].queuePosition, list[1].queuePosition + 1);
        assertEq(list[2].rake, autopilot.getWithdrawal(idC).rake);

        // the Autopilot pays its queue up to alice's: hers drops off, carol's waits first in line
        (uint40 head,,) = RELAY.withdrawQueue();
        IRelayAdmin(address(RELAY)).processWithdrawals(list[1].withdrawalId - head + 1);
        list = autopilot.getPendingWithdrawals();
        assertEq(list.length, 2);
        assertEq(list[1].depositId, idC);
        assertEq(list[1].queuePosition, 1);
        assertEq(uint8(autopilot.getWithdrawal(idA).status), uint8(LiquefiedAutopilot.WithdrawalStatus.Paid));

        // the rest paid, bob's sent and paid: none pending
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        _processRedeem(idB);
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        assertEq(autopilot.getPendingWithdrawals().length, 0);
        assertEq(uint8(autopilot.getWithdrawal(idB).status), uint8(LiquefiedAutopilot.WithdrawalStatus.Paid));
    }

    // ───────────────────────────────────────────── helpers

    /// Aero's queue pays exits only from the pool's unallocated weight and stops at the first it can't pay, so
    /// another holder's exits waiting at the fork block would hold ours. Enough unallocated weight pays them all.
    function _drainAeroQueue() internal {
        (,, uint40 waiting) = RELAY.withdrawQueue();
        if (waiting == 0) return;
        address whale = makeAddr("whale");
        deal(address(AERO), whale, 10_000_000e18);
        uint256 tokenId = _stake(whale, 10_000_000e18);
        vm.startPrank(whale);
        VE.setApprovalForAll(address(RELAY), true);
        VE.setApprovalForAll(RELAY.vpm(), true);
        RELAY.requestDeposit(tokenId, type(uint256).max, whale);
        vm.stopPrank();
        (, uint40 id,) = RELAY.depositList();
        _process(id, id);
        IRelayAdmin(address(RELAY)).processWithdrawals(type(uint256).max);
        (,, waiting) = RELAY.withdrawQueue();
        assertEq(waiting, 0, "Aero's queue drained");
    }

    function _depositAero(address who, uint256 amount) internal returns (uint256 id) {
        vm.startPrank(who);
        AERO.approve(address(autopilot), amount);
        id = autopilot.deposit(amount, who);
        vm.stopPrank();
    }

    function _depositStake(address who, uint256 tokenId) internal returns (uint256 id) {
        vm.startPrank(who);
        VE.approve(address(autopilot), tokenId);
        id = autopilot.depositStake(tokenId, who);
        vm.stopPrank();
    }

    function _stake(address who, uint256 amount) internal returns (uint256 tokenId) {
        vm.startPrank(who);
        AERO.approve(address(VE), amount);
        tokenId = VE.createStake(uint128(amount), 0, true);
        vm.stopPrank();
    }

    function _lastStakeOf(address who) internal view returns (uint256) {
        return VE.tokenOfOwnerByIndex(who, VE.balanceOf(who) - 1);
    }

    function _one(uint256 id) internal pure returns (uint256[] memory ids) {
        ids = new uint256[](1);
        ids[0] = id;
    }

    /// past the redeem window, anyone sends a requested redeem to the Autopilot
    function _processRedeem(uint256 id) internal {
        skip(KEEPER_WINDOW);
        autopilot.processRedeems(_one(id));
    }

    function _request(address who, uint256 id) internal {
        uint256 dest = _lastStakeOf(who);
        vm.startPrank(who);
        laero.approve(address(autopilot), type(uint256).max);
        autopilot.requestRedeem(id, dest);
        vm.stopPrank();
    }

    function _process3(uint256 a, uint256 b, uint256 c) internal {
        skip(KEEPER_WINDOW + 1);
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (a, b, c);
        RELAY.processOverduePending(ids);
    }

    /// past the keeper window, anyone processes them
    function _process(uint256 a, uint256 b) internal {
        skip(KEEPER_WINDOW + 1);
        uint256[] memory ids = new uint256[](a == b ? 1 : 2);
        ids[0] = a;
        if (a != b) ids[1] = b;
        RELAY.processOverduePending(ids);
    }

    function _reward(uint256 amount) internal {
        deal(address(USDC), address(RELAY), USDC.balanceOf(address(RELAY)) + amount);
        vm.prank(CONVERTER);
        IRelayAdmin(address(RELAY)).notifyReward(address(USDC), amount);
    }

    function _allocate(address who, uint256 tokenId, IAeroVoter.GaugeAllocation[] memory gauges) internal {
        uint256 total;
        for (uint256 i; i < gauges.length; ++i) {
            total += gauges[i].allocated;
        }
        IAeroVoter.ChainAllocationDispatch[] memory chains = new IAeroVoter.ChainAllocationDispatch[](1);
        chains[0] = IAeroVoter.ChainAllocationDispatch({chainId: BASE, delta: uint128(total), gasLimit: 0, value: 0});
        IAeroVoter.GaugeAllocationDispatch[] memory dispatches = new IAeroVoter.GaugeAllocationDispatch[](1);
        dispatches[0] = IAeroVoter.GaugeAllocationDispatch({chainId: BASE, gasLimit: 0, value: 0, gauges: gauges});
        vm.prank(who);
        VOTER.allocate(tokenId, chains, dispatches, who);
    }

    function _assertPage(uint256 offset, uint256 limit, uint256 length) internal view {
        (LiquefiedAutopilot.DepositRecord[] memory list, uint256 total) = autopilot.getDeposits(offset, limit);
        assertEq(list.length, length);
        assertEq(total, 3);
    }

    /// `w` is among the pending withdrawals, read the same
    function _assertPending(LiquefiedAutopilot.WithdrawalRecord memory w) internal view {
        LiquefiedAutopilot.WithdrawalRecord[] memory list = autopilot.getPendingWithdrawals();
        assertEq(list.length, 1);
        assertEq(keccak256(abi.encode(list[0])), keccak256(abi.encode(w)), "as getWithdrawal reads it");
    }

    /// LAERO's supply is exactly the weight deposited here and not redeemed
    function _solvent() internal view {
        assertEq(laero.totalSupply(), autopilot.totalDeposited(), "supply = weight deposited");
    }
}
