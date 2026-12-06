// SPDX-License-Identifier: GPL-2.0-or-later
// Copied verbatim from Morpho's vault-v2 (src/interfaces/IVaultV2Factory.sol), as verified on Basescan for the deployed VaultV2Factory
// (0x4501125508079A99ebBebCE205DeC9593C2b5857, solc 0.8.28). Only import paths are changed, to this folder. Liquefied never deploys this code: the
// launch scripts use these interfaces to create and set up a Morpho Vault V2 and its adapter through Morpho's factories.
// Copyright (c) 2025 Morpho Association
pragma solidity >=0.5.0;

interface IVaultV2Factory {
    /* EVENTS */

    event CreateVaultV2(address indexed owner, address indexed asset, bytes32 salt, address indexed newVaultV2);

    /* FUNCTIONS */

    function isVaultV2(address account) external view returns (bool);
    function vaultV2(address owner, address asset, bytes32 salt) external view returns (address);
    function createVaultV2(address owner, address asset, bytes32 salt) external returns (address newVaultV2);
}
