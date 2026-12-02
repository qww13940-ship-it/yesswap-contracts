# YESswap Contracts (BNB Smart Chain)

Open-source contracts that users **interact with directly when trading** on YESswap, plus the **YES token**.
Everything else (staking / mining accounting, membership back office) is proprietary and not part of this repository.

| Contract | Address | Purpose | BscScan |
|---|---|---|---|
| `UnifiedFeeRouterV6.sol` | `0x3abb96f22604c1EaFAa6852d2071cEEC332fDcED` | Swap router: PancakeSwap V2/V3 + mixed routing, 25 bps platform fee | [verified](https://bscscan.com/address/0x3abb96f22604c1EaFAa6852d2071cEEC332fDcED#code) |
| `LaunchpadFeeRouter.sol` | `0xa8dFE56554BB8bd4ABad59fBB174926073b7b209` | Launchpad (bonding-curve) buy/sell router | [verified](https://bscscan.com/address/0xa8dFE56554BB8bd4ABad59fBB174926073b7b209#code) |
| `YesToken.sol` | `0xc22955b28e092060bc5d1e1f3b9d4dcd81091111` | YES token (BEP-20) | [verified](https://bscscan.com/address/0xc22955b28e092060bc5d1e1f3b9d4dcd81091111#code) |

## Design notes

- **No proxy, no upgradeability.** Every contract above is deployed as immutable bytecode (`Proxy = 0` on BscScan).
- **Fee parameters are immutable.** `FEE_BPS = 25` (0.25%) and `feeRecipient` are `immutable`; the owner cannot change them, cannot redirect user funds and cannot mint.
- **Owner scope is emergency-only.** `pause()/unpause()`, `transferOwnership()`, `rescueToken()/rescueBNB()` (recovering tokens accidentally sent to the contract). `LaunchpadFeeRouter` stores its owner as `address public immutable owner`, so it cannot be transferred at all.
- **No unlimited approvals.** The YESswap web app always requests the exact amount needed for the trade; approvals larger than `10^30` are rejected client-side.
- **Payment split is atomic.** The 25 bps fee is taken inside the swap transaction and sent to the treasury; there is no off-chain settlement.

## Compiler settings (must match on-chain bytecode)

| Contract | solc | optimizer | viaIR | evmVersion |
|---|---|---|---|---|
| UnifiedFeeRouterV6 | 0.8.28 | 200 runs | **true** | shanghai |
| LaunchpadFeeRouter | 0.8.28 | 200 runs | true | shanghai |
| YesToken | 0.8.28 | 200 runs | false | shanghai |

Runtime keccak256 of `UnifiedFeeRouterV6` on BSC mainnet:
`0x7125c28d8204b26ed9d521fc55c41fa6bfeb2f3768f27afb2eb378cf6db922a2`

To reproduce:

```bash
npm i -D solc@0.8.28
node -e "const s=require('solc');const fs=require('fs');const src=fs.readFileSync('contracts/UnifiedFeeRouterV6.sol','utf8');const input={language:'Solidity',sources:{'UnifiedFeeRouterV6.sol':{content:src}},settings:{optimizer:{enabled:true,runs:200},viaIR:true,evmVersion:'shanghai',outputSelection:{'*':{'*':['evm.deployedBytecode.object']}}}};const out=JSON.parse(s.compile(JSON.stringify(input)));console.log(out.contracts['UnifiedFeeRouterV6.sol'].UnifiedFeeRouterV6.evm.deployedBytecode.object.length/2)"
```

## Deployment record

See [`deployments/bsc-mainnet.json`](deployments/bsc-mainnet.json) for addresses, transaction hashes, block numbers and bytecode sizes.

## Scope of this repository

Included: the swap / launchpad routers users approve and call, and the YES token.
Excluded on purpose: internal mining & staking accounting, membership subscription router, back-office services. Those contracts are already publicly verifiable on BscScan where they are user-facing; their source is not mirrored here.

## Links

- App: https://bsc.yesswap.vip
- Site: https://yesswap.vip
- Security & contracts page: https://bsc.yesswap.vip/security
- Community: https://t.me/yessolana

## License

MIT — see [LICENSE](LICENSE).
