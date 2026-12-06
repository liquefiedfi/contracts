// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "forge-std/Test.sol";
import "../../script/DeployEnv.sol";
import {IMorpho, Id} from "../../src/interfaces/morpho/IMorpho.sol";

/// The deploy scripts' Vault markets (script/DeployEnv.sol) are the ones the live LiquefiedVault was set up with, with
/// the same caps, and each is a live Morpho market. Runs only with BASE_RPC_URL set; skipped otherwise.
contract DeployEnvForkTest is Test, DeployEnv {
    IVaultV2 constant VAULT = IVaultV2(0xc53955Ff4efED96f625a75ADDA4373A019de3690);
    address constant ADAPTER = 0x4B3d37bfe6b6fbbAAfACE1DA912D098e17dd6182;
    IMorpho constant MORPHO = IMorpho(0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb);

    function setUp() public {
        string memory rpc = vm.envOr("BASE_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
    }

    function test_the_markets_match_the_live_vault_and_morpho() public view {
        Market[] memory m = _markets();
        for (uint256 i; i < m.length; i++) {
            Id id = Id.wrap(keccak256(abi.encode(m[i].params)));
            MarketParams memory live = MORPHO.idToMarketParams(id);
            assertEq(live.collateralToken, m[i].params.collateralToken, m[i].symbol);
            assertEq(live.oracle, m[i].params.oracle, m[i].symbol);
            assertEq(live.lltv, m[i].params.lltv, m[i].symbol);
            assertGt(MORPHO.market(id).lastUpdate, 0, m[i].symbol);

            bytes32 market = keccak256(_marketIdData(ADAPTER, m[i].params));
            bytes32 collateral = keccak256(_collateralIdData(m[i].params.collateralToken));
            assertEq(VAULT.absoluteCap(market), m[i].absCap, m[i].symbol);
            assertEq(VAULT.relativeCap(market), m[i].relCap, m[i].symbol);
            assertEq(VAULT.absoluteCap(collateral), m[i].absCap, m[i].symbol);
            assertEq(VAULT.relativeCap(collateral), m[i].relCap, m[i].symbol);
        }
        assertEq(keccak256(VAULT.liquidityData()), keccak256(abi.encode(m[0].params)), "cbBTC is the liquidity market");
        assertEq(VAULT.maxRate(), MAX_RATE);
        assertEq(VAULT.forceDeallocatePenalty(ADAPTER), FORCE_DEALLOCATE_PENALTY);
    }

    function test_the_relay_is_the_usdc_maxi() public view {
        assertEq(uint8(RELAY.relayType()), uint8(IAeroRelay.RelayType.Maxi));
        assertEq(RELAY.VOTING_ESCROW(), 0xBF7977E1521e9a3032bf7243Ee4712f311f13915);
        assertEq(IAeroVotingEscrow(RELAY.VOTING_ESCROW()).TOKEN(), AERO);
        address[] memory rewards = RELAY.rewardTokens();
        assertEq(rewards.length, 1);
        assertEq(rewards[0], USDC);
    }
}
