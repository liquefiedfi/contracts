// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./DeployEnv.sol";

/// @title DeployLiquefiedAutopilot
/// @notice Deploys the LiquefiedAutopilot over LAERO, Aero's USDC Autopilot (RELAY) and LiquefiedStaking, owned by the
///         Safe, which is also its treasury. Created through Create2: Factory with AUTOPILOT_SALT, so it lands at
///         `_autopilot(staking)` and a second run refuses. Its rakes start at 0 (revenue) and 1% (instant redeem);
///         no operator. Then, from the Safe: the rakes, LAERO.setMinter(autopilot), the staking's rewards distributor
///         and the operator.
///
///      forge script script/5_DeployLiquefiedAutopilot.s.sol --rpc-url <base rpc> --trezor --hd-paths "m/44'/60'/0'/0/0" --sender 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813 --broadcast
contract DeployLiquefiedAutopilot is DeployEnv {
    function run() external {
        require(SAFE.code.length > 0, "Safe has no code on this chain");
        LiquefiedAERO laero = LiquefiedAERO(_laero());
        require(address(laero).code.length > 0, "LAERO is not deployed yet (1_DeployLAERO)");
        IVaultV2 vault = _vault();
        _requireVaultHandedOver(vault);
        LiquefiedStaking staking = LiquefiedStaking(_staking(address(vault)));
        require(address(staking).code.length > 0, "LiquefiedStaking is not deployed yet (4_DeployLiquefiedStaking)");
        address expected = _autopilot(address(staking));
        _requireNotDeployed(expected, "LiquefiedAutopilot");

        _startDeploy();
        LiquefiedAutopilot autopilot = new LiquefiedAutopilot{salt: AUTOPILOT_SALT}(SAFE, laero, RELAY, staking, SAFE);
        vm.stopBroadcast();
        require(address(autopilot) == expected, "LiquefiedAutopilot is not at the address the plan gives");
        require(autopilot.owner() == SAFE && autopilot.treasury() == SAFE, "owner and treasury");
        require(address(autopilot.TOKEN()) == AERO, "the Autopilot does not stake Aero's AERO");
        require(address(autopilot.REWARD_TOKEN()) == USDC, "the Autopilot does not earn USDC");
        require(address(autopilot.LIQUEFIED_VAULT()) == address(vault), "the Autopilot's Vault");
        require(autopilot.operator() == address(0), "operator");

        console2.log("LiquefiedAutopilot     ", address(autopilot));
        console2.log("Aero Autopilot         ", address(autopilot.RELAY()));
        console2.log("redeem window (s)      ", autopilot.REDEEM_WINDOW());
        console2.log("LAERO minter now       ", laero.minter());
    }
}
