// SPDX-License-Identifier: GPL-2.0-or-later
// Copied verbatim from Morpho's vault-v2 (src/interfaces/IERC2612.sol), as verified on Basescan for the deployed VaultV2Factory
// (0x4501125508079A99ebBebCE205DeC9593C2b5857, solc 0.8.28). Only import paths are changed, to this folder. Liquefied never deploys this code: the
// launch scripts use these interfaces to create and set up a Morpho Vault V2 and its adapter through Morpho's factories.
// Copyright (c) 2025 Morpho Association
pragma solidity >=0.5.0;

interface IERC2612 {
    function permit(address owner, address spender, uint256 shares, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
    function nonces(address owner) external view returns (uint256);
    function DOMAIN_SEPARATOR() external view returns (bytes32);
}
