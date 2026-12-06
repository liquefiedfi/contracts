// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./DeployEnv.sol";
import "../src/LiquefiedAERO.sol";

/// @title DeployLAERO
/// @notice Deploys LAERO owned by the Safe, minter unset (minting off). The Safe makes the LiquefiedAutopilot its
///         minter once `5_DeployLiquefiedAutopilot` has run. Created through Create2: Factory with LAERO_SALT, so it
///         lands at `_laero()` and a second run refuses instead of making a second LAERO.
///
///      forge script script/1_DeployLAERO.s.sol --rpc-url <base rpc> --trezor --hd-paths "m/44'/60'/0'/0/0" --sender 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813 --broadcast
contract DeployLAERO is DeployEnv {
    function run() external {
        require(SAFE.code.length > 0, "Safe has no code on this chain");
        address expected = _laero();
        _requireNotDeployed(expected, "LAERO");

        _startDeploy();
        LiquefiedAERO laero = new LiquefiedAERO{salt: LAERO_SALT}(SAFE);
        vm.stopBroadcast();
        require(address(laero) == expected, "LAERO is not at the address the plan gives");

        console2.log("LAERO        ", address(laero));
        console2.log("owner        ", laero.owner());
    }
}
