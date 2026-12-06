// SPDX-License-Identifier: GPL-2.0-or-later
// Copied verbatim from Morpho's vault-v2 (src/adapters/interfaces/IMorphoMarketV1AdapterV2Factory.sol), as verified on Basescan for the deployed MorphoMarketV1AdapterV2Factory
// (0x9a1B378C43BA535cDB89934230F0D3890c51C0EB, solc 0.8.28). Only import paths are changed, to this folder. Liquefied never deploys this code: the
// launch scripts use these interfaces to create and set up a Morpho Vault V2 and its adapter through Morpho's factories.
// Copyright (c) 2025 Morpho Association
pragma solidity >=0.5.0;

interface IMorphoMarketV1AdapterV2Factory {
    /* EVENTS */

    event CreateMorphoMarketV1AdapterV2Factory(address indexed morpho, address indexed adaptiveCurveIrm);
    event CreateMorphoMarketV1AdapterV2(address indexed parentVault, address indexed morphoMarketV1AdapterV2);

    /* VIEW FUNCTIONS */

    function morpho() external view returns (address);
    function adaptiveCurveIrm() external view returns (address);
    function morphoMarketV1AdapterV2(address parentVault) external view returns (address);
    function isMorphoMarketV1AdapterV2(address account) external view returns (bool);

    /* NON-VIEW FUNCTIONS */

    function createMorphoMarketV1AdapterV2(address parentVault) external returns (address);
}
