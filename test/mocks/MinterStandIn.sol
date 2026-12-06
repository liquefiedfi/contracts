// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Vm.sol";

/// Code that answers LAERO's minter check, for tests where a test address mints LAERO directly:
/// `standIn(vm, who, laero)` gives `who` this code, so `LAERO.setMinter(who)` accepts it.
contract MinterStandIn {
    address public immutable LIQUID_TOKEN;

    constructor(address laero) {
        LIQUID_TOKEN = laero;
    }
}

function standIn(Vm vm, address who, address laero) {
    vm.etch(who, address(new MinterStandIn(laero)).code);
}
