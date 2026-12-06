// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/interfaces/IERC4626.sol";
import "../../src/LiquefiedStaking.sol";
import "../mocks/MockToken.sol";

/// @notice LiquefiedStaking paying the live LiquefiedVault's shares on a Base fork: USDC goes into the vault
///         as LUSDC, the rewards distributor streams it, and a staker redeems what they earn at the vault.
/// @dev Needs BASE_RPC_URL; skipped otherwise.
contract LiquefiedStakingForkTest is Test {
    IERC4626 constant VAULT = IERC4626(0xc53955Ff4efED96f625a75ADDA4373A019de3690);
    IERC20 constant USDC = IERC20(0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913);

    MockToken laero;
    LiquefiedStaking staking;
    address safe = makeAddr("safe");
    address rewardsDistributor = makeAddr("rewardsDistributor");
    address alice = makeAddr("alice");

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);

        laero = new MockToken("LAERO");
        staking = new LiquefiedStaking(safe, IERC20(address(laero)), IERC20(address(VAULT)));
        vm.prank(safe);
        staking.setRewardsDistributor(rewardsDistributor);
    }

    function test_stream_lusdc_and_redeem_it() public {
        laero.mint(alice, 100e18);
        vm.startPrank(alice);
        laero.approve(address(staking), 100e18);
        staking.stake(100e18);
        vm.stopPrank();

        deal(address(USDC), rewardsDistributor, 1_000e6);
        vm.startPrank(rewardsDistributor);
        USDC.approve(address(VAULT), 1_000e6);
        // the revenue lands in the staking first, as the autopilot's claimRevenue sends it
        uint256 shares = VAULT.deposit(1_000e6, address(staking));
        vm.stopPrank();
        vm.prank(safe);
        staking.setRewardsDuration(1 hours);
        vm.prank(rewardsDistributor);
        staking.notifyRewardAmount(shares);

        skip(1 hours);
        vm.startPrank(alice);
        staking.getReward();
        uint256 earned = IERC20(address(VAULT)).balanceOf(alice);
        uint256 usdc = VAULT.redeem(earned, alice, alice);
        vm.stopPrank();

        assertApproxEqAbs(earned, shares, 1 hours, "the whole stream, but the rate's rounding");
        assertApproxEqRel(usdc, 1_000e6, 0.001e18, "worth the USDC streamed");
    }
}
