// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "forge-std/Test.sol";
import "../../src/LiquefiedStaking.sol";
import "../mocks/MockToken.sol";

/// Random stakers stake, withdraw, claim and exit; LUSDC arrives (as the autopilot's claimRevenue sends it); the rewards
/// distributor streams some or all of what is held; time passes. Ghosts count what arrived and what was paid.
contract StakingHandler is Test {
    LiquefiedStaking public immutable staking;
    MockToken public immutable laero;
    MockToken public immutable lusdc;
    address public immutable distributor;
    address[3] public actors = [makeAddr("alice"), makeAddr("bob"), makeAddr("carol")];

    uint256 public arrived;
    uint256 public paid;
    uint256 public streams;

    constructor(LiquefiedStaking _staking, MockToken _laero, MockToken _lusdc, address _distributor) {
        staking = _staking;
        laero = _laero;
        lusdc = _lusdc;
        distributor = _distributor;
    }

    function actorCount() external pure returns (uint256) {
        return 3;
    }

    function stake(uint256 who, uint256 amount) external {
        address a = actors[who % 3];
        amount = bound(amount, 1, 1e27);
        laero.mint(a, amount);
        vm.startPrank(a);
        laero.approve(address(staking), amount);
        staking.stake(amount);
        vm.stopPrank();
    }

    function withdraw(uint256 who, uint256 amount) external {
        address a = actors[who % 3];
        uint256 held = staking.balanceOf(a);
        if (held == 0) return;
        vm.prank(a);
        staking.withdraw(bound(amount, 1, held));
    }

    function getReward(uint256 who) external {
        address a = actors[who % 3];
        uint256 before = lusdc.balanceOf(a);
        vm.prank(a);
        staking.getReward();
        paid += lusdc.balanceOf(a) - before;
    }

    function exit(uint256 who) external {
        address a = actors[who % 3];
        if (staking.balanceOf(a) == 0) return;
        uint256 before = lusdc.balanceOf(a);
        vm.prank(a);
        staking.exit();
        paid += lusdc.balanceOf(a) - before;
    }

    function arrive(uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        lusdc.mint(address(staking), amount);
        arrived += amount;
    }

    function stream(uint256 share) external {
        uint256 free = staking.rewardsToStream();
        uint256 reward = free * bound(share, 1, 100) / 100;
        // a stream must pay at least a wei a second
        if (reward / staking.rewardsDuration() == 0) return;
        vm.prank(distributor);
        staking.notifyRewardAmount(reward);
        ++streams;
    }

    function warp(uint256 dt) external {
        vm.warp(block.timestamp + bound(dt, 1, 30 days));
    }
}

/// @notice LiquefiedStaking's own addition to Synthetix, the rewards owed and the rewards still to stream, holds
///         whatever the order of stakes, streams, claims and time: it never promises more than it holds.
contract LiquefiedStakingInvariantTest is Test {
    MockToken laero;
    MockToken lusdc;
    LiquefiedStaking staking;
    StakingHandler handler;
    address safe = makeAddr("safe");
    address distributor = makeAddr("distributor");

    function setUp() public {
        laero = new MockToken("LAERO");
        lusdc = new MockToken("LUSDC");
        staking = new LiquefiedStaking(safe, IERC20(address(laero)), IERC20(address(lusdc)));
        vm.prank(safe);
        staking.setRewardsDistributor(distributor);
        handler = new StakingHandler(staking, laero, lusdc, distributor);
        targetContract(address(handler));
    }

    /// Nothing is created or lost: what arrived is either still held or was paid.
    function invariant_what_arrived_is_held_or_paid() public view {
        assertEq(lusdc.balanceOf(address(staking)) + handler.paid(), handler.arrived());
    }

    /// Solvent: everything stakers have earned, plus what is left of the running period, is held.
    function invariant_every_promise_is_held() public view {
        uint256 earned;
        for (uint256 i; i < handler.actorCount(); ++i) {
            earned += staking.earned(handler.actors(i));
        }
        uint256 remaining = block.timestamp < staking.periodFinish()
            ? (staking.periodFinish() - block.timestamp) * staking.rewardRate()
            : 0;
        assertLe(earned + remaining, lusdc.balanceOf(address(staking)));
    }

    /// What can still be streamed and what is owed are both held.
    function invariant_what_can_stream_and_what_is_owed_are_held() public view {
        uint256 held = lusdc.balanceOf(address(staking));
        assertLe(staking.rewardsToStream(), held);
        assertLe(staking.rewardsOwed(), held);
    }

    /// The stakes add up and are all held.
    function invariant_the_stakes_are_held() public view {
        uint256 sum;
        for (uint256 i; i < handler.actorCount(); ++i) {
            sum += staking.balanceOf(handler.actors(i));
        }
        assertEq(staking.totalSupply(), sum);
        assertEq(laero.balanceOf(address(staking)), sum);
    }
}
