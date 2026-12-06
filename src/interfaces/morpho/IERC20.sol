// SPDX-License-Identifier: GPL-2.0-or-later
// Copied verbatim from Morpho's vault-v2 (src/interfaces/IERC20.sol), as verified on Basescan for the deployed VaultV2Factory
// (0x4501125508079A99ebBebCE205DeC9593C2b5857, solc 0.8.28). Only import paths are changed, to this folder. Liquefied never deploys this code: the
// launch scripts use these interfaces to create and set up a Morpho Vault V2 and its adapter through Morpho's factories.
// Copyright (c) 2025 Morpho Association
pragma solidity >=0.5.0;

interface IERC20 {
    function decimals() external view returns (uint8);
    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function transfer(address to, uint256 shares) external returns (bool success);
    function transferFrom(address from, address to, uint256 shares) external returns (bool success);
    function approve(address spender, uint256 shares) external returns (bool success);
    function allowance(address owner, address spender) external view returns (uint256);
}
