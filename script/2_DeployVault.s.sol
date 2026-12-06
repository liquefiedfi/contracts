// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./DeployEnv.sol";

/// @title DeployVault
/// @notice Creates the Vault (a Morpho Vault V2 over USDC) from Morpho's VaultV2Factory with VAULT_SALT, owned by
///         DEPLOYER until `3_SetUpVault` hands it to the Safe, and its MorphoMarketV1AdapterV2 from Morpho's
///         adapter factory. A second run creates nothing that already exists.
///
///      forge script script/2_DeployVault.s.sol --rpc-url <base rpc> --trezor --hd-paths "m/44'/60'/0'/0/0" --sender 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813 --broadcast
contract DeployVault is DeployEnv {
    function run() external {
        require(SAFE.code.length > 0, "Safe has no code on this chain");
        IVaultV2 vault = _vault();
        bool fresh = address(vault) == address(0);

        _startDeploy();
        if (fresh) vault = IVaultV2(VAULT_FACTORY.createVaultV2(DEPLOYER, USDC, VAULT_SALT));
        if (address(_adapter(vault)) == address(0)) ADAPTER_FACTORY.createMorphoMarketV1AdapterV2(address(vault));
        vm.stopBroadcast();

        IMorphoMarketV1AdapterV2 adapter = _adapter(vault);
        require(VAULT_FACTORY.isVaultV2(address(vault)) && vault.asset() == USDC, "not a factory USDC vault");
        require(adapter.parentVault() == address(vault) && adapter.asset() == USDC, "adapter");
        if (fresh) require(vault.owner() == DEPLOYER, "Vault owner");

        console2.log("Vault        ", address(vault));
        console2.log("adapter      ", address(adapter));
        console2.log("owner        ", vault.owner());
    }
}
