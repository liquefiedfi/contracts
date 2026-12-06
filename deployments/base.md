# Liquefied on Base

Chain: Base mainnet (8453). Machine-readable copy: `base.json`.

Owner of LAERO, the LiquefiedVault, LiquefiedStaking and the LiquefiedAutopilot: the Liquefied Safe
`0x049DE430D3f1915799B07807040af3F5F5Bc4628` (Safe 1.4.1, 2-of-3). The Vault's adapter has no owner; the Safe is its skim
recipient.
Deployer: `0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813` (a hardware wallet that signs the deploy scripts; it holds no
role).

## Deployed

LAERO, the LiquefiedVault and its adapter, LiquefiedStaking and the LiquefiedAutopilot are deployed, wired and verified
on Basescan.

| Contract | Address | Source |
|---|---|---|
| LAERO (`LiquefiedAERO`) | `0x6fA2752241e0098bBf150c1cD222f24196246f21` | `src/LiquefiedAERO.sol` |
| LiquefiedVault (a Morpho Vault V2, share token LUSDC) | `0xc53955Ff4efED96f625a75ADDA4373A019de3690` | Morpho's VaultV2 factory |
| LiquefiedVault adapter (MorphoMarketV1AdapterV2) | `0x4B3d37bfe6b6fbbAAfACE1DA912D098e17dd6182` | Morpho's adapter factory |
| LiquefiedStaking | `0x1538d14d20A0FFCB46b0Ba6E81DC6b572699Ef52` | `src/LiquefiedStaking.sol` |
| LiquefiedAutopilot | `0xb030f90ccFDFF9699d43F3610eB1d16fF0fE2d2E` | `src/LiquefiedAutopilot.sol` |

## Deploy order

The deployed contracts come from these scripts, run in order with the same code, salts and constructor arguments.

| # | Script | Creates or sets |
|---|---|---|
| 1 | `script/1_DeployLAERO.s.sol` | LAERO |
| 2 | `script/2_DeployVault.s.sol` | LiquefiedVault and its adapter |
| 3 | `script/3_SetUpVault.s.sol` | LiquefiedVault settings, then handed to the Safe |
| 4 | `script/4_DeployLiquefiedStaking.s.sol` | LiquefiedStaking |
| 5 | `script/5_DeployLiquefiedAutopilot.s.sol` | LiquefiedAutopilot |

LAERO, LiquefiedStaking and LiquefiedAutopilot are created through CREATE2, so each address follows from the
contract's bytecode and constructor arguments. Morpho's factories key the LiquefiedVault by its first owner (the
deployer) and salt, and the adapter by the LiquefiedVault.

Then the Safe wires them in one transaction:
1. `LiquefiedAutopilot.setRakes(50_000, 10_000)`
2. `LAERO.setMinter(autopilot)`
3. `LiquefiedStaking.setRewardsDistributor(operator)`
4. `LiquefiedAutopilot.setOperator(operator)`

## Settings

- LiquefiedAutopilot rakes: 5% of the USDC revenue claimed and 1% of an instant redeem, to the Safe (each at most 20%).
- LiquefiedAutopilot redeem window: 49 hours, read from the Aero USDC Autopilot.
- LiquefiedStaking rewards duration: 97 hours.
- LiquefiedVault fees: 10% performance, 0% management, to the Safe. Its fourteen markets and their caps, timelocks,
  force-deallocate penalty and max rate are in `script/DeployEnv.sol`.

## Roles

| Contract | Role | Holder |
|---|---|---|
| LAERO | owner | Safe |
| LAERO | minter | LiquefiedAutopilot |
| LiquefiedVault | owner, allocator, sentinel, fee recipient | Safe |
| LiquefiedVault | curator | `0xa16D6040B78eCBD358C71D4FdfD0d447ea9BF2f9` |
| LiquefiedVault | allocator, sentinel | operator `0xdfe665c120215d4E50b4E54b56685A0d182B8514` |
| LiquefiedVault adapter | skim recipient | Safe |
| LiquefiedStaking | owner | Safe |
| LiquefiedStaking | rewards distributor | operator `0xdfe665c120215d4E50b4E54b56685A0d182B8514` |
| LiquefiedAutopilot | owner and treasury | Safe |
| LiquefiedAutopilot | operator (may send requested redeems before the redeem window) | `0xdfe665c120215d4E50b4E54b56685A0d182B8514` |

`claimRevenue` (anyone) sends the revenue to LiquefiedStaking as LUSDC, and only the rewards distributor calls
`notifyRewardAmount` to stream it.

## Aero (external)

| Contract | Address |
|---|---|
| AERO | `0x3f5bF3EdAc59d650D8fDf9657a71F2f904A3a4Ee` |
| VotingEscrow (sAERO) | `0xBF7977E1521e9a3032bf7243Ee4712f311f13915` |
| Voter | `0x49d7d4f17Ec56Ef8fA04E464AF5D1A4942CC31e6` |
| USDC Autopilot (Maxi Relay) | `0xAfa7cA53e0A63d94218728842ED286308435DD86` |
| USDC-Maxi-PT | `0xdaa2A6b9CD7dED74e5972615C86290e48620341a` |
| USDC-Maxi-YT | `0x3bADfF3a06d6aC215B7a7a6Fc4d1B6B3c081c246` |
| VoterPaymentsModule | `0xBe8e5149Dc0fE28d124dE4222b7Fb332De99AA79` |
