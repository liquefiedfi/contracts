# Liquefied contracts

Liquefied is liquid staking for AERO on Base. Deposit AERO or sAERO and get LAERO, 1:1 to the AERO deposited. The
deposit goes into Aero's USDC Autopilot, which allocates the staking weight and turns its exchange revenue into USDC.
That USDC is deposited into the LiquefiedVault and streams to LAERO stakers as LUSDC. Burning LAERO takes a deposit
back as sAERO.

```
AERO / sAERO ──deposit──▶ LiquefiedAutopilot ──▶ Aero USDC Autopilot ──allocates──▶ Aero pools
      ▲                        │   mints LAERO                 │ exchange revenue (USDC)
      └───────redeem───────────┘                               ▼
                                 claimRevenue ──▶ LiquefiedVault (LUSDC) ──▶ LiquefiedStaking ──▶ LAERO stakers
```

## Contracts

| Contract | What it does |
|---|---|
| `src/LiquefiedAERO.sol` | LAERO, an ERC-20 minted only by its `minter` (the LiquefiedAutopilot) |
| `src/LiquefiedAutopilot.sol` | deposits into Aero's USDC Autopilot, mints and redeems LAERO, claims the USDC revenue |
| `src/LiquefiedStaking.sol` | stake LAERO, earn a per-second stream of LUSDC; unstake at any time |
| `src/interfaces/aero/` | the parts of Aero's contracts these call (Aero's code, described here) |
| `src/interfaces/morpho/` | Morpho Vault V2 interfaces, copied verbatim from Morpho |

The LiquefiedVault is a Morpho Vault V2 created by Morpho's factory; it has no Solidity in this repository. Its
markets, caps and timelocks are in `script/DeployEnv.sol`.

## Addresses

The contracts are live on Base mainnet and verified on Basescan. The Liquefied Safe owns them and the operator runs
them.

| Contract | Address |
|---|---|
| LAERO | `0x6fA2752241e0098bBf150c1cD222f24196246f21` |
| LiquefiedStaking | `0x1538d14d20A0FFCB46b0Ba6E81DC6b572699Ef52` |
| LiquefiedAutopilot | `0xb030f90ccFDFF9699d43F3610eB1d16fF0fE2d2E` |
| LiquefiedVault (LUSDC) | `0xc53955Ff4efED96f625a75ADDA4373A019de3690` |
| LiquefiedVault adapter (MorphoMarketV1AdapterV2) | `0x4B3d37bfe6b6fbbAAfACE1DA912D098e17dd6182` |
| Liquefied Safe (owner) | `0x049DE430D3f1915799B07807040af3F5F5Bc4628` |
| Operator (role) | `0xdfe665c120215d4E50b4E54b56685A0d182B8514` |

`deployments/base.md` lists every role and the deploy order; `deployments/base.json` has the same addresses.

## Build and test

Requires [Foundry](https://book.getfoundry.sh).

```sh
git clone --recursive https://github.com/liquefiedfi/contracts
cd contracts
forge build
forge test                                   # unit and invariant tests
BASE_RPC_URL=<base rpc> forge test -j 1      # adds the fork tests against Base mainnet
```

Tests are grouped by kind: `test/unit`, `test/fork`, `test/invariant`.

## Deploying

The deployed contracts come from the scripts in `script/`, run in numbered order with the same code, salts and
constructor arguments and signed by the deployer's hardware wallet. Each script's header has its command, for example:

```sh
forge script script/1_DeployLAERO.s.sol --rpc-url <base rpc> --trezor --hd-paths "m/44'/60'/0'/0/0" --sender 0x0B64Cf530dd2E480B730f327Ee9178dD12C6f813 --broadcast
```

Each script refuses to run against the wrong chain, signer or state, and a second run creates nothing that already
exists.

Anyone can check that this build gives the deployed LAERO, LiquefiedStaking and LiquefiedAutopilot. Each sits at a
CREATE2 address that follows from its bytecode, its constructor arguments and a salt in `script/DeployEnv.sol`. Run
without a signer or `--broadcast`, scripts 1, 4 and 5 compute those addresses from this build and stop with
`already exists at` the deployed address:

```sh
forge script script/4_DeployLiquefiedStaking.s.sol --rpc-url <base rpc>
```

## Security

See `SECURITY.md` to report a vulnerability.

## License

MIT, see `LICENSE`. The files in `src/interfaces/morpho/` keep Morpho's GPL-2.0-or-later license.
