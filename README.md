# YESswap Contracts (BNB Smart Chain)

Open-source contracts that users **interact with directly when trading** on YESswap, plus the **YES token**.
The **YES staking (mining) core** and the **LP pool mining (farm) contract** are mirrored here as well, byte-for-byte as verified on BscScan. The membership / subscription router and back-office services remain proprietary.

| Contract | Address | Purpose | BscScan |
|---|---|---|---|
| `UnifiedFeeRouterV6.sol` | `0x3abb96f22604c1EaFAa6852d2071cEEC332fDcED` | Swap router: PancakeSwap V2/V3 + mixed routing, 25 bps platform fee | [verified](https://bscscan.com/address/0x3abb96f22604c1EaFAa6852d2071cEEC332fDcED#code) |
| `LaunchpadFeeRouter.sol` | `0xa8dFE56554BB8bd4ABad59fBB174926073b7b209` | Launchpad (bonding-curve) buy/sell router | [verified](https://bscscan.com/address/0xa8dFE56554BB8bd4ABad59fBB174926073b7b209#code) |
| `YesToken.sol` | `0xc22955b28e092060bc5d1e1f3b9d4dcd81091111` | YES token (BEP-20) | [verified](https://bscscan.com/address/0xc22955b28e092060bc5d1e1f3b9d4dcd81091111#code) |
| `yes-mining/` → `YESMiningV35V3Core` | `0xbaa8330be1a7d0b7f298a89383ea0c89f83d14a3` | YES staking / mining core: deposits, level upgrades, referral & peer allocation | [verified](https://bscscan.com/address/0xbaa8330be1a7d0b7f298a89383ea0c89f83d14a3#code) |
| `lp-mining/` → `YesLpMiningV6P4` | `0x6f6C434779749ed72d20465340bb7498f5b4063D` | LP pool mining (farm): LP staking, lock tiers, emissions, early-exit & migration safeguards | [verified](https://bscscan.com/address/0x6f6C434779749ed72d20465340bb7498f5b4063D#code) |

## Design notes

- **No proxy, no upgradeability.** Every contract above is deployed as immutable bytecode (`Proxy = 0` on BscScan).
- **Fee parameters are immutable.** `FEE_BPS = 25` (0.25%) and `feeRecipient` are `immutable`; the owner cannot change them, cannot redirect user funds and cannot mint.
- **Router owner scope is emergency-only.** `pause()/unpause()`, `transferOwnership()`, `rescueToken()/rescueBNB()` (recovering tokens accidentally sent to the contract). `LaunchpadFeeRouter` stores its owner as `address public immutable owner`, so it cannot be transferred at all.
- **LP mining has bounded admin controls.** Owner and guardian can pause/unpause; the owner configures incentive/migration parameters and initiates YUSD-liability migration; `rescueToken()` is available to owner/guardian, restricted for YES/LP/LP1 while user liabilities or staked LP exist. See the LP mining section below.
- **No unlimited approvals.** The YESswap web app always requests the exact amount needed for the trade; approvals larger than `10^30` are rejected client-side.
- **Payment split is atomic.** The 25 bps fee is taken inside the swap transaction and sent to the treasury; there is no off-chain settlement.

## Compiler settings (must match on-chain bytecode)

| Contract | solc | optimizer | viaIR | evmVersion |
|---|---|---|---|---|
| UnifiedFeeRouterV6 | 0.8.28 | 200 runs | **true** | shanghai |
| LaunchpadFeeRouter | 0.8.28 | 200 runs | true | shanghai |
| YesToken | 0.8.28 | 200 runs | false | shanghai |
| YESMiningV35V3Core | 0.8.24+commit.e11b9ed9 | 1 run | true | paris |
| YesLpMiningV6P4 | 0.8.35-pre.1+commit.a99b6d8c | 1 run | true | cancun |

Runtime keccak256 of `UnifiedFeeRouterV6` on BSC mainnet:
`0x7125c28d8204b26ed9d521fc55c41fa6bfeb2f3768f27afb2eb378cf6db922a2`

To reproduce:

```bash
npm i -D solc@0.8.28
node -e "const s=require('solc');const fs=require('fs');const src=fs.readFileSync('contracts/UnifiedFeeRouterV6.sol','utf8');const input={language:'Solidity',sources:{'UnifiedFeeRouterV6.sol':{content:src}},settings:{optimizer:{enabled:true,runs:200},viaIR:true,evmVersion:'shanghai',outputSelection:{'*':{'*':['evm.deployedBytecode.object']}}}};const out=JSON.parse(s.compile(JSON.stringify(input)));console.log(out.contracts['UnifiedFeeRouterV6.sol'].UnifiedFeeRouterV6.evm.deployedBytecode.object.length/2)"
```

## YES staking / mining contract (source mirror)

`yes-mining/` contains all 43 source files of the deployed mining core exactly as published in the BscScan verification
(standard-JSON input, 216,569 characters). Import paths are preserved, so that folder is the compilation root.

| Item | Value |
|---|---|
| Contract | `YESMiningV35V3Core` |
| Address | `0xbaa8330be1a7d0b7f298a89383ea0c89f83d14a3` (BSC mainnet, `Proxy = 0`) |
| solc | `v0.8.24+commit.e11b9ed9` |
| optimizer | enabled, **runs = 1** |
| viaIR | **true** |
| evmVersion | `paris` |
| license | MIT |
| runtime size | 24,496 bytes |
| runtime keccak256 | `0x023bbae585ac6268f31f5722ef8feab1ea573564e4911667fb2b965d8e89966e` |

Constructor arguments (16 addresses + 2 `bytes32`, ABI-encoded) are recorded verbatim in
[`deployments/yes-mining-mainnet.json`](deployments/yes-mining-mainnet.json): the YES token `0xc22955b28e092060bc5d1e1f3b9d4dcd81091111`,
the referral allocation contract `0x162AEe3e47CE329F35ebA665Ae9BEad43FC67385`, the peer-gap store `0x8D53cf34d19593CfC15B7247a1E18B2b2df60a35` and
the final owner `0xA84AA57ce872e86E8bc9D2666154D16752f67853`.

No proxy, no mint function, no sweep of user balances, no upgrade path. Owner powers are limited to pausing,
referral/community parameters and recovery of tokens sent to the contract by mistake.

## LP pool mining / farm contract (source mirror)

`lp-mining/` contains the single self-contained source file `YesLpMiningV6P4.sol`, exactly as published in the BscScan verification (standard-JSON input, no imports).

| Item | Value |
|---|---|
| Contract | `YesLpMiningV6P4` |
| Address | `0x6f6C434779749ed72d20465340bb7498f5b4063D` (BSC mainnet, `Proxy = 0`) |
| solc | `v0.8.35-pre.1+commit.a99b6d8c` |
| optimizer | enabled, **runs = 1** |
| viaIR | **true** |
| evmVersion | `cancun` |
| metadata CBOR appended | false |
| license | MIT |
| runtime size | 24,558 bytes |
| runtime keccak256 | `0x3ba51752a0d17957e0810cf7b6e831e7cbafca54a433f55f661176b6b46ab584` |
| source sha256 | `0x8fa2444491aa59c6020956d8a615f5afd968969480e6358e07ba38d5847b280c` |
| deployment tx | `0x5417f06222713c12387aa772b325a04f15fa9de75a905cb9b16de31e347a4f06` (block `139858314`, 2026-12-17 10:36:18 UTC) |

Constructor arguments (YES token, two PancakeSwap YES pairs, WBNB/USDT conversion pair, esYES token, `startTime`, initial owner and guardian) are recorded verbatim in [`deployments/lp-mining-mainnet.json`](deployments/lp-mining-mainnet.json).

Current on-chain state: `owner() = 0xA84AA57ce872e86E8bc9D2666154D16752f67853`, `GUARDIAN() = 0x5c7fcd0a8ac57f7CDF976d2573Ec7511e8ea6779`, `paused() = false`, `programWeeks() = 104`. Ownership uses a two-step transfer.

No proxy and no upgrade path. `YES`, `LP`, `LP1`, `CONV`, `esYES` and `GUARDIAN` are `immutable`. Admin controls are explicit: `pause()/unpause()` (owner or guardian); owner-only incentive, early-exit, referral and monthly/weekly budget parameters; owner-invoked migration of YUSD liabilities; and `rescueToken()` (owner or guardian). `rescueToken()` is disabled during migration and, for core assets (`YES`, `LP`, `LP1`), only succeeds when there are no unclaimed/unsettled user liabilities and no staked LP; other tokens are unrestricted. During migration user operations are frozen; after `finalizeMigration()` the old farm is permanently read-only for staking/settlement/claims, while LP principal remains withdrawable by users directly from the old farm.

## Deployment record

See [`deployments/bsc-mainnet.json`](deployments/bsc-mainnet.json), [`deployments/yes-mining-mainnet.json`](deployments/yes-mining-mainnet.json) and [`deployments/lp-mining-mainnet.json`](deployments/lp-mining-mainnet.json) for addresses, transaction hashes, block numbers and bytecode sizes.

## Scope of this repository

Included: the swap / launchpad routers users approve and call, the YES token, the YES staking (mining) core, and the LP pool mining (farm) contract.
Excluded on purpose: the membership / subscription router and back-office services (pricing, member bookkeeping, operator tooling).
Nothing in this repository is a proxy; every listed address is immutable bytecode verified on BscScan.

## Links

- App: https://bsc.yesswap.vip
- Site: https://yesswap.vip
- Security & contracts page: https://bsc.yesswap.vip/security
- Community: https://t.me/yessolana

## License

MIT — see [LICENSE](LICENSE).
