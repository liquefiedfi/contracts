// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "forge-std/Test.sol";
import {IVaultV2} from "../../src/interfaces/morpho/IVaultV2.sol";
import {IVaultV2Factory} from "../../src/interfaces/morpho/IVaultV2Factory.sol";
import {IMorphoMarketV1AdapterV2} from "../../src/interfaces/morpho/IMorphoMarketV1AdapterV2.sol";
import {IMorphoMarketV1AdapterV2Factory} from "../../src/interfaces/morpho/IMorphoMarketV1AdapterV2Factory.sol";

/// The Morpho interfaces in src/interfaces/morpho read the live factories, the live LiquefiedVault (a Morpho Vault V2)
/// and its adapter on a Base fork: a wrong signature reverts here. Runs only with BASE_RPC_URL set; skipped otherwise.
contract MorphoInterfacesForkTest is Test {
    IVaultV2Factory constant VAULT_FACTORY = IVaultV2Factory(0x4501125508079A99ebBebCE205DeC9593C2b5857);
    IMorphoMarketV1AdapterV2Factory constant ADAPTER_FACTORY =
        IMorphoMarketV1AdapterV2Factory(0x9a1B378C43BA535cDB89934230F0D3890c51C0EB);
    address constant MORPHO = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    /// the live LiquefiedVault (a Morpho Vault V2) and its adapter
    IVaultV2 constant VAULT = IVaultV2(0xc53955Ff4efED96f625a75ADDA4373A019de3690);
    IMorphoMarketV1AdapterV2 constant ADAPTER = IMorphoMarketV1AdapterV2(0x4B3d37bfe6b6fbbAAfACE1DA912D098e17dd6182);

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
    }

    function test_the_interfaces_read_the_live_contracts() public view {
        assertTrue(VAULT_FACTORY.isVaultV2(address(VAULT)), "a factory vault");
        assertEq(VAULT.asset(), USDC);
        assertTrue(VAULT.owner() != address(0));
        assertEq(VAULT.liquidityAdapter(), address(ADAPTER));
        assertTrue(VAULT.isAdapter(address(ADAPTER)));

        assertTrue(ADAPTER_FACTORY.isMorphoMarketV1AdapterV2(address(ADAPTER)), "a factory adapter");
        assertEq(ADAPTER_FACTORY.morphoMarketV1AdapterV2(address(VAULT)), address(ADAPTER));
        assertEq(ADAPTER_FACTORY.morpho(), MORPHO);
        assertEq(ADAPTER.parentVault(), address(VAULT));
        assertEq(ADAPTER.asset(), USDC);
        assertEq(ADAPTER.morpho(), MORPHO);
    }

    function test_the_factories_create_a_vault_and_its_adapter() public {
        address vault = VAULT_FACTORY.createVaultV2(address(this), USDC, keccak256("liquefied.interface-check"));
        assertTrue(VAULT_FACTORY.isVaultV2(vault));
        assertEq(IVaultV2(vault).owner(), address(this));
        address adapter = ADAPTER_FACTORY.createMorphoMarketV1AdapterV2(vault);
        assertEq(IMorphoMarketV1AdapterV2(adapter).parentVault(), vault);
    }
}
