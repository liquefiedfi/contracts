// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

import "../../src/LiquefiedAERO.sol";
import "../mocks/MinterStandIn.sol";

contract LiquefiedAEROTest is Test {
    LiquefiedAERO laero;

    address safe = address(0x5AFE);
    address minter = address(0x10C);
    address alice = address(0xA);
    address bob = address(0xB);

    function setUp() public {
        laero = new LiquefiedAERO(safe);
        standIn(vm, minter, address(laero));
        vm.prank(safe);
        laero.setMinter(minter);
    }

    function _mint(address to, uint256 amount) internal {
        vm.prank(minter);
        laero.mint(to, amount);
    }

    // ───────────────────────────────────────────── identity

    function test_metadata() public view {
        assertEq(laero.name(), "Liquefied AERO");
        assertEq(laero.symbol(), "LAERO");
        assertEq(laero.decimals(), 18);
        assertEq(laero.owner(), safe);
        assertEq(laero.totalSupply(), 0, "starts empty");
    }

    // ───────────────────────────────────────────── minting

    function test_only_the_minter_mints() public {
        _mint(alice, 100e18);
        assertEq(laero.balanceOf(alice), 100e18);

        // not the owner, not a holder, not anyone else
        for (uint160 i = 0; i < 3; i++) {
            address who = [safe, alice, bob][i];
            vm.prank(who);
            vm.expectRevert(LiquefiedAERO.NotMinter.selector);
            laero.mint(who, 1);
        }
    }

    function test_nobody_mints_before_a_minter_is_set() public {
        LiquefiedAERO fresh = new LiquefiedAERO(safe);
        assertEq(fresh.minter(), address(0));
        vm.prank(address(0)); // not even a call "from" the zero address
        vm.expectRevert(LiquefiedAERO.NotMinter.selector);
        fresh.mint(alice, 1);
        vm.prank(safe);
        vm.expectRevert(LiquefiedAERO.NotMinter.selector);
        fresh.mint(alice, 1);
    }

    // ───────────────────────────────────────────── the minter

    function test_owner_moves_the_minter_immediately() public {
        address next = address(0x20C);
        standIn(vm, next, address(laero));
        vm.expectEmit(true, true, false, false);
        emit LiquefiedAERO.MinterSet(minter, next);
        vm.prank(safe);
        laero.setMinter(next);

        vm.prank(minter);
        vm.expectRevert(LiquefiedAERO.NotMinter.selector);
        laero.mint(alice, 1); // the old minter is out at once

        vm.prank(next);
        laero.mint(alice, 1);
        assertEq(laero.balanceOf(alice), 1);
    }

    function test_owner_can_stop_minting() public {
        vm.prank(safe);
        laero.setMinter(address(0));
        vm.prank(minter);
        vm.expectRevert(LiquefiedAERO.NotMinter.selector);
        laero.mint(alice, 1);
    }

    /// Only a contract made for this LAERO can be its minter, so no account can be made one by mistake and mint
    /// unbacked LAERO.
    function test_the_minter_must_be_made_for_this_laero() public {
        vm.startPrank(safe);
        vm.expectRevert(LiquefiedAERO.WrongMinter.selector);
        laero.setMinter(alice); // an account

        LiquefiedAERO other = new LiquefiedAERO(safe);
        address othersMinter = address(new MinterStandIn(address(other)));
        vm.expectRevert(LiquefiedAERO.WrongMinter.selector);
        laero.setMinter(othersMinter); // made for another LAERO

        vm.expectRevert(); // a contract with no LIQUID_TOKEN()
        laero.setMinter(address(other));
        vm.stopPrank();
        assertEq(laero.minter(), minter, "the minter changed");
    }

    function test_only_the_owner_sets_the_minter() public {
        vm.prank(minter);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, minter));
        laero.setMinter(minter);
    }

    // ───────────────────────────────────────────── burning

    function test_holders_burn_their_own() public {
        _mint(alice, 100e18);
        vm.prank(alice);
        laero.burn(40e18);
        assertEq(laero.balanceOf(alice), 60e18);
        assertEq(laero.totalSupply(), 60e18);
    }

    /// No privileged address can destroy a holder's balance.
    function test_neither_minter_nor_owner_can_burn_a_holders_balance() public {
        _mint(alice, 100e18);

        vm.prank(minter);
        vm.expectRevert(); // ERC20InsufficientAllowance
        laero.burnFrom(alice, 1);

        vm.prank(safe);
        vm.expectRevert();
        laero.burnFrom(alice, 1);

        assertEq(laero.balanceOf(alice), 100e18, "untouched");
    }

    /// Redeem path: the holder approves, the minter (the LiquefiedAutopilot) burns exactly that much.
    function test_burnFrom_spends_an_approval() public {
        _mint(alice, 100e18);
        vm.prank(alice);
        laero.approve(minter, 30e18);

        vm.prank(minter);
        laero.burnFrom(alice, 30e18);
        assertEq(laero.balanceOf(alice), 70e18);
        assertEq(laero.allowance(alice, minter), 0, "approval used up");

        vm.prank(minter);
        vm.expectRevert();
        laero.burnFrom(alice, 1);
    }

    // ───────────────────────────────────────────── approvals

    function test_approve_and_transferFrom_work() public {
        _mint(alice, 100e18);
        vm.prank(alice);
        laero.approve(bob, 25e18);
        vm.prank(bob);
        laero.transferFrom(alice, bob, 25e18);
        assertEq(laero.balanceOf(bob), 25e18);
    }

    // ───────────────────────────────────────────── rescueERC20

    function test_rescue_recovers_laero_sent_to_the_token() public {
        _mint(alice, 100e18);
        vm.prank(alice);
        laero.transfer(address(laero), 10e18); // the mistake

        vm.prank(safe);
        laero.rescueERC20(laero, alice, 10e18);
        assertEq(laero.balanceOf(alice), 100e18, "back where it came from");
        assertEq(laero.balanceOf(address(laero)), 0);
    }

    function test_rescue_recovers_other_tokens() public {
        LiquefiedAERO other = new LiquefiedAERO(safe); // any ERC20 will do
        address othersMinter = address(0x30C);
        standIn(vm, othersMinter, address(other));
        vm.prank(safe);
        other.setMinter(othersMinter);
        vm.prank(othersMinter);
        other.mint(address(laero), 5e18);

        vm.prank(safe);
        laero.rescueERC20(other, bob, 5e18);
        assertEq(other.balanceOf(bob), 5e18);
    }

    /// A rescue moves only what the token contract itself holds — never a holder's balance.
    function test_rescue_cannot_touch_holder_balances() public {
        _mint(alice, 100e18);
        vm.prank(safe);
        vm.expectRevert(); // ERC20InsufficientBalance: the contract holds nothing
        laero.rescueERC20(laero, safe, 1);
        assertEq(laero.balanceOf(alice), 100e18);
    }

    function test_only_the_owner_rescues() public {
        _mint(alice, 100e18);
        vm.prank(alice);
        laero.transfer(address(laero), 1e18);

        for (uint160 i = 0; i < 2; i++) {
            address who = [minter, alice][i];
            vm.prank(who);
            vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who));
            laero.rescueERC20(laero, who, 1e18);
        }
    }

    function test_rescue_refuses_the_zero_address() public {
        _mint(alice, 100e18);
        vm.prank(alice);
        laero.transfer(address(laero), 1e18);
        vm.prank(safe);
        vm.expectRevert(LiquefiedAERO.ZeroAddress.selector);
        laero.rescueERC20(laero, address(0), 1e18);
    }

    // ───────────────────────────────────────────── ownership

    function test_ownership_moves_in_two_steps() public {
        address newSafe = address(0x5AF2);
        vm.prank(safe);
        laero.transferOwnership(newSafe);
        assertEq(laero.owner(), safe, "nothing moves until accepted");
        assertEq(laero.pendingOwner(), newSafe);

        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        laero.acceptOwnership(); // only the proposed owner

        vm.prank(newSafe);
        laero.acceptOwnership();
        assertEq(laero.owner(), newSafe);

        vm.prank(safe);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, safe));
        laero.setMinter(safe); // the old Safe has no power left
    }

    function test_only_the_owner_proposes_a_new_owner() public {
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, bob));
        laero.transferOwnership(bob);
    }

    /// Renouncing is refused: without an owner the minter could never be set again.
    function test_ownership_cannot_be_renounced() public {
        vm.prank(safe);
        vm.expectRevert(LiquefiedAERO.RenounceDisabled.selector);
        laero.renounceOwnership();
        assertEq(laero.owner(), safe);
    }

    function test_a_zero_owner_is_refused() public {
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0)));
        new LiquefiedAERO(address(0));
    }
}
