// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "../../src/LiquefiedStaking.sol";
import "../mocks/MockToken.sol";

/// @notice LiquefiedStaking against plain ERC-20s: Synthetix `StakingRewards` behaviour plus the
///         differences listed on the contract.
contract LiquefiedStakingTest is Test {
    MockToken laero;
    MockToken lusdc;
    LiquefiedStaking staking;

    address safe = makeAddr("safe");
    address distributor = makeAddr("distributor");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    uint256 constant WEEK = 7 days;

    function setUp() public {
        laero = new MockToken("LAERO");
        lusdc = new MockToken("LUSDC");
        staking = new LiquefiedStaking(safe, IERC20(address(laero)), IERC20(address(lusdc)));
        vm.prank(safe);
        staking.setRewardsDistributor(distributor);
    }

    function _stake(address user, uint256 amount) internal {
        laero.mint(user, amount);
        vm.startPrank(user);
        laero.approve(address(staking), amount);
        staking.stake(amount);
        vm.stopPrank();
    }

    /// `reward` arrives here (as the autopilot's claimRevenue sends it), then the rewards distributor streams it over
    /// `duration`, setting the duration first when it differs.
    function _notify(uint256 reward, uint256 duration) internal {
        lusdc.mint(address(staking), reward);
        if (staking.rewardsDuration() != duration) {
            vm.prank(safe);
            staking.setRewardsDuration(duration);
        }
        vm.prank(distributor);
        staking.notifyRewardAmount(reward);
    }

    // ───────────────────────────────────────────── setup

    function test_constructor() public view {
        assertEq(staking.owner(), safe);
        assertEq(address(staking.stakingToken()), address(laero));
        assertEq(address(staking.rewardsToken()), address(lusdc));
    }

    function test_constructor_refuses_zero_tokens() public {
        vm.expectRevert(LiquefiedStaking.ZeroAddress.selector);
        new LiquefiedStaking(safe, IERC20(address(0)), IERC20(address(lusdc)));
        vm.expectRevert(LiquefiedStaking.ZeroAddress.selector);
        new LiquefiedStaking(safe, IERC20(address(laero)), IERC20(address(0)));
    }

    function test_rewards_distributor_starts_unset() public {
        LiquefiedStaking fresh = new LiquefiedStaking(safe, IERC20(address(laero)), IERC20(address(lusdc)));
        assertEq(fresh.rewardsDistributor(), address(0));
    }

    // ───────────────────────────────────────────── staking

    function test_stake_and_withdraw() public {
        _stake(alice, 100e18);
        assertEq(staking.balanceOf(alice), 100e18);
        assertEq(staking.totalSupply(), 100e18);
        assertEq(laero.balanceOf(address(staking)), 100e18);

        vm.prank(alice);
        staking.withdraw(40e18);
        assertEq(staking.balanceOf(alice), 60e18);
        assertEq(staking.totalSupply(), 60e18);
        assertEq(laero.balanceOf(alice), 40e18);
    }

    function test_zero_amounts_refused() public {
        vm.startPrank(alice);
        vm.expectRevert(LiquefiedStaking.ZeroAmount.selector);
        staking.stake(0);
        vm.expectRevert(LiquefiedStaking.ZeroAmount.selector);
        staking.withdraw(0);
        vm.stopPrank();
    }

    function test_cannot_withdraw_more_than_staked() public {
        _stake(alice, 100e18);
        vm.prank(alice);
        vm.expectRevert(stdError.arithmeticError);
        staking.withdraw(100e18 + 1);
    }

    // ───────────────────────────────────────────── rewards

    function test_rewards_split_by_stake() public {
        _stake(alice, 100e18);
        _stake(bob, 300e18);
        _notify(1_000e18, WEEK);
        skip(WEEK);

        assertApproxEqAbs(staking.earned(alice), 250e18, 1e12);
        assertApproxEqAbs(staking.earned(bob), 750e18, 1e12);
    }

    function test_rewards_split_by_time() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        skip(WEEK / 2);
        _stake(bob, 100e18); // joins halfway: no share of the first half
        skip(WEEK / 2);

        assertApproxEqAbs(staking.earned(alice), 750e18, 1e12);
        assertApproxEqAbs(staking.earned(bob), 250e18, 1e12);
    }

    function test_accrual_stops_at_period_finish() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        skip(WEEK);
        uint256 atEnd = staking.earned(alice);
        skip(WEEK);
        assertEq(staking.earned(alice), atEnd);
    }

    function test_leftover_rolls_into_the_next_period() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        skip(WEEK / 2);
        _notify(500e18, WEEK); // 500 left of the first + 500 new, over a week from now
        assertApproxEqAbs(staking.rewardRate() * WEEK, 1_000e18, WEEK);
        skip(WEEK);
        assertApproxEqAbs(staking.earned(alice), 1_500e18, 2 * WEEK);
    }

    function test_nothing_accrues_while_nothing_is_staked() public {
        _notify(1_000e18, WEEK);
        skip(WEEK / 2);
        _stake(alice, 100e18);
        skip(WEEK / 2);

        // alice earns the second half only; the first half stays in the contract
        assertApproxEqAbs(staking.earned(alice), 500e18, 1e12);
        assertEq(lusdc.balanceOf(address(staking)), 1_000e18);
    }

    function test_get_reward_pays_and_resets() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        skip(WEEK);

        uint256 owed = staking.earned(alice);
        vm.expectEmit(address(staking));
        emit LiquefiedStaking.RewardPaid(alice, owed);
        vm.prank(alice);
        staking.getReward();
        assertEq(lusdc.balanceOf(alice), owed);
        assertEq(staking.earned(alice), 0);

        vm.prank(alice);
        staking.getReward(); // nothing more to pay
        assertEq(lusdc.balanceOf(alice), owed);
    }

    function test_non_staker_gets_nothing() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        skip(WEEK);
        vm.prank(bob);
        staking.getReward();
        assertEq(lusdc.balanceOf(bob), 0);
    }

    function test_exit_returns_stake_and_reward() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        skip(WEEK);
        uint256 owed = staking.earned(alice);

        vm.prank(alice);
        staking.exit();
        assertEq(laero.balanceOf(alice), 100e18);
        assertEq(lusdc.balanceOf(alice), owed);
        assertEq(staking.balanceOf(alice), 0);
    }

    function test_everyone_can_claim_after_overlapping_periods() public {
        _stake(alice, 100e18);
        _stake(bob, 300e18);
        _notify(1_000e18, WEEK);
        skip(WEEK / 2);
        _notify(500e18, 1 days);
        skip(WEEK);

        vm.prank(alice);
        staking.exit();
        vm.prank(bob);
        staking.exit();
        // only the rate's rounding is left: under `duration` wei per notify
        assertLt(lusdc.balanceOf(address(staking)), WEEK + 1 days);
    }

    /// @dev Each settle floors away under `totalSupply / 1e18` wei: 1e6 for 1M LAERO, so 5000
    ///      forced settles cost under 5e9 wei of an 18-decimal reward.
    function test_frequent_settles_cost_only_dust() public {
        _stake(alice, 1_000_000e18);
        _notify(1_000e18, WEEK);
        uint256 snap = vm.snapshotState();

        skip(WEEK);
        uint256 quiet = staking.earned(alice);
        vm.revertToState(snap);

        laero.mint(bob, 5_000);
        vm.prank(bob);
        laero.approve(address(staking), 5_000);
        for (uint256 i; i < 5_000; i++) {
            skip(2);
            vm.prank(bob);
            staking.stake(1);
        }
        skip(WEEK);
        assertApproxEqAbs(staking.earned(alice), quiet, 5_000 * 1e6);
    }

    /// @dev Whatever happens, what stakers have earned is always held.
    function testFuzz_earned_is_always_held(uint96 a, uint96 b, uint96 reward, uint32 t1, uint32 t2, uint32 duration)
        public
    {
        uint256 d = bound(duration, 1, 365 days);
        uint256 r = bound(reward, d, 1e30);
        _stake(alice, bound(a, 1, 1e30));
        _notify(r, d);
        skip(bound(t1, 0, 60 days));
        _stake(bob, bound(b, 1, 1e30));
        _notify(r, d);
        skip(bound(t2, 0, 60 days));

        assertLe(staking.earned(alice) + staking.earned(bob), lusdc.balanceOf(address(staking)));
        vm.prank(alice);
        staking.exit();
        vm.prank(bob);
        staking.exit();
    }

    // ───────────────────────────────────────────── rewards distributor

    function test_only_the_rewards_distributor_notifies() public {
        vm.prank(alice);
        vm.expectRevert(LiquefiedStaking.NotRewardsDistributor.selector);
        staking.notifyRewardAmount(1e18);
    }

    function test_zero_rewards_distributor_means_nobody() public {
        vm.prank(safe);
        staking.setRewardsDistributor(address(0));
        vm.prank(address(0));
        vm.expectRevert(LiquefiedStaking.NotRewardsDistributor.selector);
        staking.notifyRewardAmount(1e18);
    }

    function test_notify_streams_only_what_it_holds() public {
        vm.prank(distributor);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedStaking.RewardAboveToStream.selector, 1e18, 0));
        staking.notifyRewardAmount(1e18); // nothing held here yet

        lusdc.mint(address(staking), 1_000e18);
        assertEq(staking.rewardsToStream(), 1_000e18);
        vm.prank(distributor);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedStaking.RewardAboveToStream.selector, 1_000e18 + 1, 1_000e18));
        staking.notifyRewardAmount(1_000e18 + 1);
        vm.prank(distributor);
        staking.notifyRewardAmount(400e18);
        // the rate rounds down: under a wei a second of the 400 is free again
        assertApproxEqAbs(staking.rewardsToStream(), 600e18, 97 hours, "the rest waits for the next period");
    }

    /// What a running period still owes and what stakers earned but did not claim are never streamed twice.
    function test_notify_never_promises_more_than_held() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        assertLt(staking.rewardsToStream(), WEEK, "all of it is owed to the period, but the rate's rounding");

        vm.warp(block.timestamp + WEEK / 2);
        assertLt(staking.rewardsToStream(), WEEK, "half earned by alice, half still to stream");
        uint256 dust = staking.rewardsToStream();
        vm.prank(distributor);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedStaking.RewardAboveToStream.selector, dust + 1, dust));
        staking.notifyRewardAmount(dust + 1);

        vm.warp(block.timestamp + WEEK);
        assertLt(staking.rewardsToStream(), WEEK, "alice earned it all and has not claimed");
        vm.prank(alice);
        staking.getReward();
        assertLt(staking.rewardsToStream(), WEEK + 1e6, "only rounding dust is left over");
        assertApproxEqAbs(lusdc.balanceOf(alice), 1_000e18, 1e6);
    }

    /// Streaming while nothing is staked pays no one: that LUSDC can be streamed again.
    function test_rewards_streamed_to_no_one_can_be_streamed_again() public {
        _notify(1_000e18, WEEK);
        vm.warp(block.timestamp + WEEK);
        _stake(alice, 1e18); // settles the empty week
        assertApproxEqAbs(staking.rewardsToStream(), 1_000e18, 1e6, "the empty week's rewards are free again");
        uint256 free = staking.rewardsToStream();
        vm.prank(distributor);
        staking.notifyRewardAmount(free);
        vm.warp(block.timestamp + WEEK);
        vm.prank(alice);
        staking.getReward();
        assertApproxEqAbs(lusdc.balanceOf(alice), 1_000e18, 1e6);
    }

    /// A stranger cannot start or stretch a period, however much it sends here.
    function test_only_the_rewards_distributor_streams() public {
        lusdc.mint(address(staking), 1_000e18);
        vm.prank(alice);
        vm.expectRevert(LiquefiedStaking.NotRewardsDistributor.selector);
        staking.notifyRewardAmount(1e18);
    }

    /// Whatever the order of stakes, periods and claims, the stakers are paid at most what arrived, and what is still
    /// streamable is held.
    function testFuzz_payouts_never_exceed_what_arrived(uint96 a, uint96 b, uint32 t1, uint32 t2, uint96 r1, uint96 r2)
        public
    {
        a = uint96(bound(a, 1e18, 1e27));
        b = uint96(bound(b, 1e18, 1e27));
        r1 = uint96(bound(r1, 1e18, 1e27));
        r2 = uint96(bound(r2, 1e18, 1e27));
        _stake(alice, a);
        _notify(r1, WEEK);
        vm.warp(block.timestamp + bound(t1, 0, 2 * WEEK));
        _stake(bob, b);
        lusdc.mint(address(staking), r2);
        uint256 free = staking.rewardsToStream();
        if (free / WEEK > 0) {
            vm.prank(distributor);
            staking.notifyRewardAmount(free);
        }
        vm.warp(block.timestamp + bound(t2, 0, 2 * WEEK));
        vm.prank(alice);
        staking.getReward();
        vm.prank(bob);
        staking.getReward();
        assertLe(lusdc.balanceOf(alice) + lusdc.balanceOf(bob), uint256(r1) + r2, "paid at most what arrived");
        assertLe(staking.rewardsToStream(), lusdc.balanceOf(address(staking)), "what can stream is held");
        assertGe(lusdc.balanceOf(address(staking)), staking.rewardsOwed(), "what is owed is held");
    }

    /// The public views a page reads: where the period stands and the reward per staked token.
    function test_the_period_views() public {
        assertEq(staking.lastTimeRewardApplicable(), 0, "no period yet");
        assertEq(staking.rewardPerToken(), 0);
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        vm.warp(block.timestamp + WEEK / 2);
        assertEq(staking.lastTimeRewardApplicable(), block.timestamp, "inside the period: now");
        assertApproxEqRel(staking.rewardPerToken(), 5e18, 1e12, "500 LUSDC over 100 staked");
        vm.warp(block.timestamp + WEEK);
        assertEq(staking.lastTimeRewardApplicable(), staking.periodFinish(), "after it: its end");
    }

    function test_rewards_duration_starts_at_97_hours() public view {
        assertEq(staking.rewardsDuration(), 97 hours);
    }

    function test_only_the_owner_sets_the_duration() public {
        vm.prank(distributor);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, distributor));
        staking.setRewardsDuration(1 days);
        vm.startPrank(safe);
        vm.expectRevert(LiquefiedStaking.ZeroDuration.selector);
        staking.setRewardsDuration(0);
        vm.expectEmit(address(staking));
        emit LiquefiedStaking.RewardsDurationSet(97 hours, 1 days);
        staking.setRewardsDuration(1 days);
        vm.stopPrank();
        assertEq(staking.rewardsDuration(), 1 days);
    }

    /// A new duration waits for the next notify: the running period keeps its rate and its end.
    function test_a_new_duration_applies_from_the_next_notify() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        uint256 rate = staking.rewardRate();
        uint256 finish = staking.periodFinish();
        vm.prank(safe);
        staking.setRewardsDuration(1 days);
        assertEq(staking.rewardRate(), rate);
        assertEq(staking.periodFinish(), finish);
        skip(WEEK);
        assertApproxEqAbs(staking.earned(alice), 1_000e18, WEEK);

        _notify(100e18, 1 days);
        assertEq(staking.periodFinish(), block.timestamp + 1 days);
    }

    function test_zero_and_too_small_rewards_refused() public {
        lusdc.mint(address(staking), 1e18);
        vm.startPrank(distributor);
        vm.expectRevert(LiquefiedStaking.ZeroAmount.selector);
        staking.notifyRewardAmount(0);
        vm.expectRevert(LiquefiedStaking.RewardTooSmall.selector); // under one wei a second
        staking.notifyRewardAmount(97 hours - 1);
        vm.stopPrank();
    }

    function test_notify_sets_period() public {
        _notify(1_000e18, 1 hours);
        assertEq(staking.rewardsDuration(), 1 hours);
        assertEq(staking.periodFinish(), block.timestamp + 1 hours);
        assertEq(staking.rewardRate(), uint256(1_000e18) / 1 hours);
    }

    // ───────────────────────────────────────────── owner

    function test_pause_stops_new_stakes_only() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        vm.prank(safe);
        staking.pause();

        laero.mint(bob, 1e18);
        vm.startPrank(bob);
        laero.approve(address(staking), 1e18);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        staking.stake(1e18);
        vm.stopPrank();

        skip(WEEK); // rewards keep streaming while paused
        vm.startPrank(alice);
        staking.getReward();
        staking.withdraw(50e18);
        staking.exit();
        vm.stopPrank();
        assertEq(laero.balanceOf(alice), 100e18);
        assertApproxEqAbs(lusdc.balanceOf(alice), 1_000e18, WEEK);

        vm.prank(safe);
        staking.unpause();
        vm.prank(bob);
        staking.stake(1e18);
    }

    function test_owner_only() public {
        bytes memory notOwner = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice);
        vm.startPrank(alice);
        vm.expectRevert(notOwner);
        staking.pause();
        vm.expectRevert(notOwner);
        staking.unpause();
        vm.expectRevert(notOwner);
        staking.setRewardsDistributor(alice);
        vm.expectRevert(notOwner);
        staking.rescueERC20(IERC20(address(1)), alice, 1);
        vm.stopPrank();
    }

    function test_rescue_refuses_staking_and_rewards_tokens() public {
        _stake(alice, 100e18);
        _notify(1_000e18, WEEK);
        vm.startPrank(safe);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedStaking.CannotRescue.selector, address(laero)));
        staking.rescueERC20(IERC20(address(laero)), safe, 1);
        vm.expectRevert(abi.encodeWithSelector(LiquefiedStaking.CannotRescue.selector, address(lusdc)));
        staking.rescueERC20(IERC20(address(lusdc)), safe, 1);
        vm.stopPrank();
    }

    function test_rescue_refuses_the_zero_address() public {
        MockToken stray = new MockToken("STRAY");
        stray.mint(address(staking), 5e18);
        vm.prank(safe);
        vm.expectRevert(LiquefiedStaking.ZeroAddress.selector);
        staking.rescueERC20(IERC20(address(stray)), address(0), 5e18);
    }

    function test_rescue_sends_a_stray_token_to_the_recipient() public {
        MockToken stray = new MockToken("STRAY");
        stray.mint(address(staking), 5e18);
        vm.expectEmit(address(staking));
        emit LiquefiedStaking.TokensRescued(address(stray), bob, 5e18);
        vm.prank(safe);
        staking.rescueERC20(IERC20(address(stray)), bob, 5e18);
        assertEq(stray.balanceOf(bob), 5e18);
    }

    function test_ownership_moves_in_two_steps_and_cannot_be_renounced() public {
        address safe2 = makeAddr("safe2");
        vm.prank(safe);
        staking.transferOwnership(safe2);
        assertEq(staking.owner(), safe);
        vm.prank(safe2);
        staking.acceptOwnership();
        assertEq(staking.owner(), safe2);

        vm.prank(safe2);
        vm.expectRevert(LiquefiedStaking.RenounceDisabled.selector);
        staking.renounceOwnership();
    }
}
