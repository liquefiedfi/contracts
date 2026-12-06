// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./DeployEnv.sol";

/// @title DeployLiquefiedStaking
/// @notice Deploys LiquefiedStaking for LAERO, paying the Vault's shares (LUSDC), owned by the Safe, once the Vault is
///         the Safe's (`3_SetUpVault`). Created through Create2: Factory with STAKING_SALT, so it lands at
///         `_staking(vault)` and a second run refuses. The rewards distributor is unset: the Safe sets it.
///
///      forge script script/4_DeployLiquefiedStaking.s.sol --rpc-url <base rpc> --trezor --hd-paths "m/44'/60'/0'/0/0" --sender 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813 --broadcast
contract DeployLiquefiedStaking is DeployEnv {
    function run() external {
        require(SAFE.code.length > 0, "Safe has no code on this chain");
        IERC20 laero = IERC20(_laero());
        require(address(laero).code.length > 0, "LAERO is not deployed yet (1_DeployLAERO)");
        IVaultV2 vault = _vault();
        _requireVaultHandedOver(vault);
        address expected = _staking(address(vault));
        _requireNotDeployed(expected, "LiquefiedStaking");

        _startDeploy();
        LiquefiedStaking staking = new LiquefiedStaking{salt: STAKING_SALT}(SAFE, laero, IERC20(address(vault)));
        vm.stopBroadcast();
        require(address(staking) == expected, "LiquefiedStaking is not at the address the plan gives");
        require(staking.owner() == SAFE, "LiquefiedStaking owner");

        console2.log("LiquefiedStaking     ", address(staking));
        console2.log("stakes               ", address(staking.stakingToken()));
        console2.log("pays                 ", address(staking.rewardsToken()));
        console2.log("rewards duration     ", staking.rewardsDuration());
    }
}
