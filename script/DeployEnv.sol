// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";

import "../src/LiquefiedAERO.sol";
import "../src/LiquefiedStaking.sol";
import "../src/LiquefiedAutopilot.sol";
import {IVaultV2} from "../src/interfaces/morpho/IVaultV2.sol";
import {IVaultV2Factory} from "../src/interfaces/morpho/IVaultV2Factory.sol";
import {IMorphoMarketV1AdapterV2} from "../src/interfaces/morpho/IMorphoMarketV1AdapterV2.sol";
import {IMorphoMarketV1AdapterV2Factory} from "../src/interfaces/morpho/IMorphoMarketV1AdapterV2Factory.sol";
import {MarketParams} from "../src/interfaces/morpho/IMorpho.sol";

/// @title DeployEnv
/// @notice What the deploy scripts share: the Safe, the deployer and the roles, Aero's USDC Autopilot, Morpho's
///         factories, the Vault's markets, caps and timelocks, and the salts and planned addresses of LAERO, the Vault,
///         its adapter, LiquefiedStaking and the LiquefiedAutopilot. The scripts run in their numbered order,
///         `1_DeployLAERO` … `5_DeployLiquefiedAutopilot`, signed by DEPLOYER on the Trezor (`--trezor --sender`).
///         test/fork/DeployEnvFork.t.sol checks the markets, their caps, the liquidity market, max rate and
///         force-deallocate penalty against Morpho and the live LiquefiedVault, and that RELAY is the USDC Maxi.
///
/// @dev The addresses are constants, so no environment variable can point a run elsewhere.
///
///      LAERO, LiquefiedStaking and the LiquefiedAutopilot are created owned by the Safe through "Create2: Factory"
///      with fixed salts, so each address follows from its code and arguments alone: known before the deploy,
///      and a second deploy of the same contract reverts instead of creating a second one. The Vault is created owned
///      by DEPLOYER, set up by it, and handed to the Safe (owner, allocator, sentinel, fee recipient),
///      CURATOR (curator) and OPERATOR (allocator, sentinel) by `3_SetUpVault`.
abstract contract DeployEnv is Script {
    /// Aero's AERO.
    address constant AERO = 0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee;

    /// Owner and treasury: a 2-of-3 Safe 1.4.1 on Base.
    address constant SAFE = 0x049DE430D3f1915799B07807040af3F5F5Bc4628;
    /// Pays gas, holds no role, signs nothing on the Safe.
    address constant DEPLOYER = 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813;

    /// Aero's USDC Autopilot, a Maxi (its sAERO #20366).
    IAeroRelay constant RELAY = IAeroRelay(0xAfa7cA53e0A63d94218728842ED286308435DD86);
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;

    IVaultV2Factory constant VAULT_FACTORY = IVaultV2Factory(0x4501125508079A99ebBebCE205DeC9593C2b5857);
    IMorphoMarketV1AdapterV2Factory constant ADAPTER_FACTORY =
        IMorphoMarketV1AdapterV2Factory(0x9a1B378C43BA535cDB89934230F0D3890c51C0EB);
    /// Morpho's adapter registry: set, then abdicated, so the Vault only ever takes Morpho's own adapters
    address constant ADAPTER_REGISTRY = 0x5C2531Cbd2cf112Cf687da3Cd536708aDd7DB10a;
    address constant ADAPTIVE_CURVE_IRM = 0x46415998764C29aB2a25CbeA6254146D50D22687;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
    /// The Vault's curator.
    address constant CURATOR = 0xa16D6040B78eCBD358C71D4FdfD0d447ea9BF2f9;
    /// The Vault's allocator and sentinel beside the Safe, LiquefiedStaking's rewards distributor and the
    /// LiquefiedAutopilot's operator.
    address constant OPERATOR = 0xdfe665c120215d4E50b4E54b56685A0d182B8514;

    string constant VAULT_NAME = "Liquefied USDC";
    string constant VAULT_SYMBOL = "LUSDC";
    /// Gauntlet's, on its USDC Prime and Frontier Vault V2s: 100% a year, per second
    uint256 constant MAX_RATE = 31_709_791_983;
    /// what a forceDeallocate pays: 1% (Morpho's ceiling is 2%)
    uint256 constant FORCE_DEALLOCATE_PENALTY = 0.01e18;
    /// the Vault's performance fee: 10% of the interest it earns, to the Safe (Morpho's ceiling is 50%); the management
    /// fee stays 0
    uint256 constant PERFORMANCE_FEE = 0.1e18;
    /// Morpho's dead deposit for a USDC vault: 1e18 shares (1 USDC) to 0xdEaD, before anyone else deposits
    uint256 constant DEAD_SHARES = 1e18;
    uint256 constant DEAD_ASSETS = 1e6;
    /// the adapter's burnShares (writing a market off) waits 3 days, as Gauntlet's does
    uint256 constant BURN_SHARES_TIMELOCK = 3 days;

    /// The salts. LAERO, LiquefiedStaking and the LiquefiedAutopilot go through forge-std's CREATE2_FACTORY (Base.sol):
    /// Arachnid's deterministic deployment proxy, "Create2: Factory" on Basescan, 0x4e59…956C on every chain; Foundry
    /// sends `new C{salt: s}(...)` in a broadcast through it. The Vault's goes to Morpho's factory.
    bytes32 constant LAERO_SALT = keccak256("liquefied.laero");
    bytes32 constant VAULT_SALT = keccak256("liquefied.vault");
    bytes32 constant STAKING_SALT = keccak256("liquefied.staking");
    bytes32 constant AUTOPILOT_SALT = keccak256("liquefied.autopilot");

    /// A market the Vault lends USDC into, and its caps (set on the market and on its collateral token, as the adapter
    /// checks both): `relCap` a share of the Vault in WAD, `absCap` USDC.
    struct Market {
        string symbol;
        MarketParams params;
        uint256 relCap;
        uint256 absCap;
    }

    /// The fourteen markets, the first being the liquidity market (cbBTC): deposits land there and withdrawals come
    /// from it.
    function _markets() internal pure returns (Market[] memory m) {
        m = new Market[](14);
        m[0] = _market(
            "cbBTC",
            0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf,
            0x663BECd10daE6C4A3Dcd89F1d76c1174199639B9,
            860,
            100,
            10_000_000e6
        );
        m[1] = _market(
            "WETH",
            0x4200000000000000000000000000000000000006,
            0xFEa2D58cEfCb9fcb597723c6bAE66fFE4193aFE4,
            860,
            100,
            10_000_000e6
        );
        m[2] = _market(
            "cbETH",
            0x2Ae3F1Ec7F1F5012CFEab0185bfc7aa3cf0DEc22,
            0x97FF9CbD7E77348b2B8FfBB883bF29452aD18295,
            770,
            30,
            1_000_000e6
        );
        m[3] = _market(
            "cbXRP",
            0xcb585250f852C6c6bf90434AB21A00f02833a4af,
            0x031b2EFC8d70042Ac8d9f5c793c4149eC4b60fdE,
            625,
            30,
            1_000_000e6
        );
        m[4] = _market(
            "SOL",
            0x311935Cd80B76769bF2ecC9D8Ab7635b2139cf82,
            0xE9725430f3A72611ac72EdDc650625bce4F45DC7,
            625,
            30,
            1_000_000e6
        );
        m[5] = _market(
            "cbADA",
            0xcbADA732173e39521CDBE8bf59a6Dc85A9fc7b8c,
            0x35D87a743D1F2f7CaFb42D855dC1c5Df857Ce45f,
            625,
            10,
            100_000e6
        );
        m[6] = _market(
            "cbDOGE",
            0xcbD06E5A2B0C65597161de254AA074E489dEb510,
            0xA9D36600Fb9eba7548857e61F836Ec951e3091B2,
            625,
            10,
            100_000e6
        );
        m[7] = _market(
            "cbZEC",
            0xB2000000000000000000008501b13360000cb2EC,
            0xa3CB2d7204F47a468B82C6fAb1CA9675e9F7A272,
            625,
            10,
            100_000e6
        );
        m[8] = _market(
            "cbLTC",
            0xcb17C9Db87B595717C857a08468793f5bAb6445F,
            0x47f961E6653423A77b1EF8Fb680eE53bf7d8a00d,
            625,
            10,
            100_000e6
        );
        m[9] = _market(
            "cbHYPE",
            0xB200000000000000000000451d033a5000cb479e,
            0x7FaD8B8De2DDb7b4B415e1Aa3613e45EeF9E4bFf,
            625,
            10,
            100_000e6
        );
        m[10] = _market(
            "GOOGLc",
            0xb2000000000000000000002D0BA3164cc74f58B7,
            0x24DC11055aa5b2C5692E4B77d7285c4f0fd9Cf99,
            625,
            5,
            50_000e6
        );
        m[11] = _market(
            "AAPLc",
            0xb200000000000000000000C2e324d24d7eEcd1fb,
            0xEcC5c9bf18CB2CfC94C2f7EFf8BDd5837A60AB0e,
            625,
            5,
            50_000e6
        );
        m[12] = _market(
            "NVDAc",
            0xb20000000000000000000078ee7ce2fE4908108C,
            0x4F698C04d01d9CebCDd9494c189aBdD6C5453f84,
            625,
            5,
            50_000e6
        );
        m[13] = _market(
            "METAc",
            0xb2000000000000000000008bC8786B856E61707C,
            0x4752B27dFc1931eb9a5DFEFC7FBC9d0af9020dC7,
            625,
            5,
            50_000e6
        );
    }

    /// `lltvPermille` 860 = 86%, `relCapPct` in percent
    function _market(
        string memory symbol,
        address collateral,
        address oracle,
        uint256 lltvPermille,
        uint256 relCapPct,
        uint256 absCap
    ) internal pure returns (Market memory) {
        return Market({
            symbol: symbol,
            params: MarketParams({
                loanToken: USDC,
                collateralToken: collateral,
                oracle: oracle,
                irm: ADAPTIVE_CURVE_IRM,
                lltv: lltvPermille * 1e15
            }),
            relCap: relCapPct * 1e16,
            absCap: absCap
        });
    }

    /// The Vault's timelocks: Morpho's required minimums (adding an adapter, raising a cap 3 days; removing an adapter,
    /// abdicating, raising a timelock 7 days), and Gauntlet's for the fees (1 day) and the forceDeallocate penalty
    /// (1.2 hours). Everything else stays at 0, the allocator role among them. increaseTimelock comes last: after it,
    /// every later increase waits 7 days.
    function _timelocks() internal pure returns (bytes4[] memory selectors, uint256[] memory durations) {
        selectors = new bytes4[](9);
        durations = new uint256[](9);
        (selectors[0], durations[0]) = (IVaultV2.addAdapter.selector, 3 days);
        (selectors[1], durations[1]) = (IVaultV2.increaseAbsoluteCap.selector, 3 days);
        (selectors[2], durations[2]) = (IVaultV2.increaseRelativeCap.selector, 3 days);
        (selectors[3], durations[3]) = (IVaultV2.removeAdapter.selector, 7 days);
        (selectors[4], durations[4]) = (IVaultV2.abdicate.selector, 7 days);
        (selectors[5], durations[5]) = (IVaultV2.setPerformanceFee.selector, 1 days);
        (selectors[6], durations[6]) = (IVaultV2.setManagementFee.selector, 1 days);
        (selectors[7], durations[7]) = (IVaultV2.setForceDeallocatePenalty.selector, 4320);
        (selectors[8], durations[8]) = (IVaultV2.increaseTimelock.selector, 7 days);
    }

    /// The setters abdicated for good: the adapter registry, so only Morpho's adapters can join, and the four gates, so
    /// the Vault stays open to everyone.
    function _abdicated() internal pure returns (bytes4[] memory s) {
        s = new bytes4[](5);
        s[0] = IVaultV2.setAdapterRegistry.selector;
        s[1] = IVaultV2.setReceiveSharesGate.selector;
        s[2] = IVaultV2.setSendSharesGate.selector;
        s[3] = IVaultV2.setReceiveAssetsGate.selector;
        s[4] = IVaultV2.setSendAssetsGate.selector;
    }

    /// The adapter's cap ids, as MorphoMarketV1AdapterV2.ids() builds them.
    function _adapterIdData(address adapter) internal pure returns (bytes memory) {
        return abi.encode("this", adapter);
    }

    function _collateralIdData(address collateral) internal pure returns (bytes memory) {
        return abi.encode("collateralToken", collateral);
    }

    function _marketIdData(address adapter, MarketParams memory params) internal pure returns (bytes memory) {
        return abi.encode("this/marketParams", adapter, params);
    }

    // ---------------------------------------------------------------- planned addresses

    /// Where LAERO is: CREATE2 over the factory, the salt, and the code with its constructor arguments.
    function _laero() internal pure returns (address) {
        return _create2(LAERO_SALT, abi.encodePacked(type(LiquefiedAERO).creationCode, abi.encode(SAFE)));
    }

    function _create2(bytes32 salt, bytes memory initCode) internal pure returns (address) {
        return vm.computeCreate2Address(salt, keccak256(initCode), CREATE2_FACTORY);
    }

    /// A contract already at `target` means this step already ran: refuse rather than create another.
    function _requireNotDeployed(address target, string memory what) internal view {
        require(target.code.length == 0, string.concat(what, " already exists at ", vm.toString(target)));
    }

    /// The Vault: Morpho's factory keys it by its first owner, DEPLOYER; zero until `2_DeployVault`.
    function _vault() internal view returns (IVaultV2) {
        return IVaultV2(VAULT_FACTORY.vaultV2(DEPLOYER, USDC, VAULT_SALT));
    }

    function _adapter(IVaultV2 vault) internal view returns (IMorphoMarketV1AdapterV2) {
        return IMorphoMarketV1AdapterV2(ADAPTER_FACTORY.morphoMarketV1AdapterV2(address(vault)));
    }

    function _staking(address vault) internal pure returns (address) {
        bytes memory args = abi.encode(SAFE, _laero(), vault);
        return _create2(STAKING_SALT, abi.encodePacked(type(LiquefiedStaking).creationCode, args));
    }

    function _autopilot(address staking) internal pure returns (address) {
        bytes memory args = abi.encode(SAFE, _laero(), address(RELAY), staking, SAFE);
        return _create2(AUTOPILOT_SALT, abi.encodePacked(type(LiquefiedAutopilot).creationCode, args));
    }

    /// The Vault as `3_SetUpVault` leaves it: handed over and set up.
    function _requireVaultHandedOver(IVaultV2 vault) internal view {
        require(address(vault) != address(0), "the Vault is not created yet (2_DeployVault)");
        require(vault.asset() == USDC, "the Vault does not hold USDC");
        require(vault.owner() == SAFE && vault.curator() == CURATOR, "Vault not handed over");
        require(
            vault.isAllocator(SAFE) && vault.isAllocator(OPERATOR) && !vault.isAllocator(DEPLOYER), "Vault allocators"
        );
        require(vault.adapterRegistry() == ADAPTER_REGISTRY, "the Vault is not set up (3_SetUpVault)");
        require(vault.balanceOf(DEAD) >= DEAD_SHARES, "the Vault has no dead deposit");
    }

    // ---------------------------------------------------------------- signers

    /// The signer comes from `--trezor --sender` (or `--account`) and must be DEPLOYER.
    /// Never a key from the environment.
    function _startDeploy() internal returns (address signer) {
        require(block.chainid == 8453, "not Base mainnet");
        vm.startBroadcast();
        signer = msg.sender;
        require(signer == DEPLOYER, "sign as DEPLOYER (--trezor --sender)");
    }
}
