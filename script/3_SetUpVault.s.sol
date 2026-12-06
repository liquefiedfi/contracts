// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "./DeployEnv.sol";

/// @title SetUpVault
/// @notice Sets up the Vault `2_DeployVault` created and hands it to the Safe, in up to five steps, each skipped when
///         already done, so a failed run can be resumed:
///         1. one multicall: name and symbol; DEPLOYER curator, allocator and sentinel for the setup, and the Safe
///            and OPERATOR allocators and sentinels; the Safe as both fee recipients; the 10% performance fee
///            (the management fee stays 0); Morpho's adapter registry; the adapter; every cap; the forceDeallocate
///            penalty; the abdications; cbBTC as the liquidity market; the max rate; then the timelocks
///            (DeployEnv._timelocks);
///         2. the Safe as the adapter's skim recipient (Morpho's reward tokens);
///         3. a 3-day timelock on the adapter's burnShares;
///         4. the dead deposit: 1e18 shares (1 USDC) to 0xdEaD (DEPLOYER needs 1 USDC);
///         5. DEPLOYER gives up allocator and sentinel, and makes CURATOR curator and the Safe owner.
///
///      forge script script/3_SetUpVault.s.sol --rpc-url <base rpc> --trezor --hd-paths "m/44'/60'/0'/0/0" --sender 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813 --broadcast --gas-estimate-multiplier 150
contract SetUpVault is DeployEnv {
    function run() external {
        require(SAFE.code.length > 0, "Safe has no code on this chain");
        IVaultV2 vault = _vault();
        require(address(vault) != address(0), "the Vault is not created yet (2_DeployVault)");
        address adapter = address(_adapter(vault));
        require(adapter != address(0), "the adapter is not created yet (2_DeployVault)");
        require(vault.owner() == DEPLOYER, "the Vault is already the Safe's");

        _startDeploy();
        if (vault.adapterRegistry() == address(0)) vault.multicall(_setupCalls(adapter));
        if (IMorphoMarketV1AdapterV2(adapter).skimRecipient() != SAFE) {
            _submitOnce(adapter, abi.encodeCall(IMorphoMarketV1AdapterV2.setSkimRecipient, (SAFE)));
            IMorphoMarketV1AdapterV2(adapter).setSkimRecipient(SAFE);
        }
        bytes4 burnShares = IMorphoMarketV1AdapterV2.burnShares.selector;
        if (IMorphoMarketV1AdapterV2(adapter).timelock(burnShares) != BURN_SHARES_TIMELOCK) {
            _submitOnce(
                adapter, abi.encodeCall(IMorphoMarketV1AdapterV2.increaseTimelock, (burnShares, BURN_SHARES_TIMELOCK))
            );
            IMorphoMarketV1AdapterV2(adapter).increaseTimelock(burnShares, BURN_SHARES_TIMELOCK);
        }
        if (vault.balanceOf(DEAD) < DEAD_SHARES) {
            require(IERC20(USDC).balanceOf(DEPLOYER) >= DEAD_ASSETS, "DEPLOYER needs 1 USDC");
            IERC20(USDC).approve(address(vault), DEAD_ASSETS);
            vault.mint(DEAD_SHARES, DEAD);
        }
        vault.multicall(_handOverCalls());
        vm.stopBroadcast();

        _check(vault, adapter);
        _requireVaultHandedOver(vault);
        console2.log("Vault        ", address(vault));
        console2.log("adapter      ", adapter);
        console2.log("owner        ", vault.owner());
        console2.log("curator      ", vault.curator());
        console2.log("total assets ", vault.totalAssets());
    }

    function _setupCalls(address adapter) internal pure returns (bytes[] memory calls) {
        Market[] memory markets = _markets();
        bytes4[] memory abdicated = _abdicated();
        (bytes4[] memory locks, uint256[] memory durations) = _timelocks();
        calls = new bytes[](
            8 + 2 * 3 + 2 * 4 + 4 * (1 + 2 * markets.length) + 2 + 2 * abdicated.length + 2 + 2 * locks.length
        );
        uint256 n;
        calls[n++] = abi.encodeCall(IVaultV2.setName, (VAULT_NAME));
        calls[n++] = abi.encodeCall(IVaultV2.setSymbol, (VAULT_SYMBOL));
        calls[n++] = abi.encodeCall(IVaultV2.setCurator, (DEPLOYER));
        calls[n++] = abi.encodeCall(IVaultV2.setIsSentinel, (DEPLOYER, true));
        calls[n++] = abi.encodeCall(IVaultV2.setIsSentinel, (SAFE, true));
        calls[n++] = abi.encodeCall(IVaultV2.setIsSentinel, (OPERATOR, true));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setIsAllocator, (DEPLOYER, true)));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setIsAllocator, (SAFE, true)));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setIsAllocator, (OPERATOR, true)));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setPerformanceFeeRecipient, (SAFE)));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setManagementFeeRecipient, (SAFE)));
        // after its recipient (the Vault refuses a fee without one) and before its 1-day timelock
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setPerformanceFee, (PERFORMANCE_FEE)));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setAdapterRegistry, (ADAPTER_REGISTRY)));
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.addAdapter, (adapter)));
        n = _caps(calls, n, _adapterIdData(adapter), type(uint128).max, 1e18);
        for (uint256 i; i < markets.length; i++) {
            Market memory m = markets[i];
            n = _caps(calls, n, _collateralIdData(m.params.collateralToken), m.absCap, m.relCap);
            n = _caps(calls, n, _marketIdData(adapter, m.params), m.absCap, m.relCap);
        }
        n = _timelocked(
            calls, n, abi.encodeCall(IVaultV2.setForceDeallocatePenalty, (adapter, FORCE_DEALLOCATE_PENALTY))
        );
        for (uint256 i; i < abdicated.length; i++) {
            n = _timelocked(calls, n, abi.encodeCall(IVaultV2.abdicate, (abdicated[i])));
        }
        calls[n++] = abi.encodeCall(IVaultV2.setLiquidityAdapterAndData, (adapter, abi.encode(markets[0].params)));
        calls[n++] = abi.encodeCall(IVaultV2.setMaxRate, (MAX_RATE));
        for (uint256 i; i < locks.length; i++) {
            n = _timelocked(calls, n, abi.encodeCall(IVaultV2.increaseTimelock, (locks[i], durations[i])));
        }
        require(n == calls.length, "setup calls");
    }

    /// DEPLOYER steps out: allocator and sentinel off, CURATOR curator, then the Safe owner.
    function _handOverCalls() internal pure returns (bytes[] memory calls) {
        calls = new bytes[](5);
        uint256 n;
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.setIsAllocator, (DEPLOYER, false)));
        calls[n++] = abi.encodeCall(IVaultV2.setIsSentinel, (DEPLOYER, false));
        calls[n++] = abi.encodeCall(IVaultV2.setCurator, (CURATOR));
        calls[n++] = abi.encodeCall(IVaultV2.setOwner, (SAFE));
    }

    /// an adapter change is submitted and executed in two transactions: a rerun after the submit landed only executes
    function _submitOnce(address adapter, bytes memory data) internal {
        if (IMorphoMarketV1AdapterV2(adapter).executableAt(data) == 0) IMorphoMarketV1AdapterV2(adapter).submit(data);
    }

    /// a curator change while its timelock is 0: submitted and executed in the same multicall
    function _timelocked(bytes[] memory calls, uint256 n, bytes memory data) internal pure returns (uint256) {
        calls[n++] = abi.encodeCall(IVaultV2.submit, (data));
        calls[n++] = data;
        return n;
    }

    function _caps(bytes[] memory calls, uint256 n, bytes memory idData, uint256 abs, uint256 rel)
        internal
        pure
        returns (uint256)
    {
        n = _timelocked(calls, n, abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, abs)));
        return _timelocked(calls, n, abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, rel)));
    }

    /// Every setting the setup makes, read back.
    function _check(IVaultV2 vault, address adapter) internal view {
        require(vault.isAdapter(adapter) && vault.adaptersLength() == 1, "adapter");
        require(vault.liquidityAdapter() == adapter, "liquidity adapter");
        require(keccak256(vault.liquidityData()) == keccak256(abi.encode(_markets()[0].params)), "liquidity market");
        require(vault.maxRate() == MAX_RATE, "max rate");
        require(vault.performanceFee() == PERFORMANCE_FEE && vault.managementFee() == 0, "fees");
        require(vault.performanceFeeRecipient() == SAFE && vault.managementFeeRecipient() == SAFE, "fee recipients");
        require(vault.forceDeallocatePenalty(adapter) == FORCE_DEALLOCATE_PENALTY, "penalty");
        require(vault.isSentinel(SAFE) && vault.isSentinel(OPERATOR) && !vault.isSentinel(DEPLOYER), "sentinels");
        require(IMorphoMarketV1AdapterV2(adapter).skimRecipient() == SAFE, "skim recipient");
        require(
            IMorphoMarketV1AdapterV2(adapter).timelock(IMorphoMarketV1AdapterV2.burnShares.selector)
                == BURN_SHARES_TIMELOCK,
            "burnShares timelock"
        );
        Market[] memory markets = _markets();
        for (uint256 i; i < markets.length; i++) {
            bytes32 id = keccak256(_marketIdData(adapter, markets[i].params));
            bytes32 col = keccak256(_collateralIdData(markets[i].params.collateralToken));
            require(
                vault.absoluteCap(id) == markets[i].absCap && vault.relativeCap(id) == markets[i].relCap,
                markets[i].symbol
            );
            require(
                vault.absoluteCap(col) == markets[i].absCap && vault.relativeCap(col) == markets[i].relCap,
                markets[i].symbol
            );
        }
        bytes4[] memory abdicated = _abdicated();
        for (uint256 i; i < abdicated.length; i++) {
            require(vault.abdicated(abdicated[i]), "abdications");
        }
        (bytes4[] memory locks, uint256[] memory durations) = _timelocks();
        for (uint256 i; i < locks.length; i++) {
            require(vault.timelock(locks[i]) == durations[i], "timelocks");
        }
    }
}
