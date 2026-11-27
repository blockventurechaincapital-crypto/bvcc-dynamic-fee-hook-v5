# BVCC Dynamic Fee Hook v5

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Solidity](https://img.shields.io/badge/Solidity-0.8.26-blue.svg)](https://soliditylang.org/)
[![Uniswap v4](https://img.shields.io/badge/Uniswap-v4-ff007a.svg)](https://uniswap.org/)

Uniswap v4 hook that protects liquidity providers. The LP fee follows the market: cheap when the
pool is calm, higher when the price moves, volume spikes or gas rises. Swaps that undo a recent
price move pay a surcharge, new pools start with an anti-sniper launch fee, and liquidity added
just to catch one swap pays it back when it leaves early.

## 🌐 Deployments

| Network | Chain ID | Hook | Uniswap v4 PoolManager |
|---|---|---|---|
| Ethereum | 1 | [`0xdCbB78943F2142E06232961275562bC142699Dc7`](https://etherscan.io/address/0xdCbB78943F2142E06232961275562bC142699Dc7) | `0x000000000004444c5dc75cB358380D2e3dE08A90` |
| Arbitrum | 42161 | [`0x429C97dD475767B1B35e7FE230226bB16bEDDDC7`](https://arbiscan.io/address/0x429C97dD475767B1B35e7FE230226bB16bEDDDC7) | `0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32` |
| BSC | 56 | [`0x3978F690Ce071BD9E97df3AC46aE86BAeFb31dc7`](https://bscscan.com/address/0x3978F690Ce071BD9E97df3AC46aE86BAeFb31dc7) | `0x28e2Ea090877bF75740558f6BFB36A5ffeE9e9dF` |
| Base | 8453 | [`0xff468FF5CAa7c4dF6264B54A3BA9d444aaaf5dc7`](https://basescan.org/address/0xff468FF5CAa7c4dF6264B54A3BA9d444aaaf5dc7) | `0x498581fF718922c3f8e6A244956aF099B2652b2b` |

Libraries (same address on every network):

| Library | Address |
|---|---|
| `BVCCFeeGovernance` | `0xFA863b1ab61AB8623F444C4D348B787deb0c7256` |
| `BVCCLiquidityGuard` | `0x3f1cE3C5C396149051Ecb26913b9334A0f180832` |

When creating a pool, use the hook address of your network and enable the dynamic fee: the hook
only accepts dynamic-fee pools.

## ✨ What the hook does

### 📊 Dynamic LP fee

Every pool has a **base fee** (default **0.25 %**). At normal gas the LP fee is:

```
F = base fee × volatility multiplier × volume multiplier     (capped at base fee + 2 %)
```

**Volatility** compares the current price with the pool's price snapshots (one every 15 minutes,
last 4 kept). A snapshot counts in full for 1 hour and fades to zero at 2 hours, so a pool that
has been quiet is priced as calm. The largest move against any snapshot is used.

| Price move (sqrt price) | Multiplier |
|---|---|
| below 0.3 % | ×0.8 |
| 0.3 % – 1 % | ×1 |
| 1 % – 2 % | ×2 |
| 2 % or more | ×4 |

**Volume** compares the last 60 minutes with the average hour of the last 24 hours.

| Last 60 min vs. average hour | Multiplier |
|---|---|
| below 50 % | ×0.8 |
| 50 % – 80 % | ×0.9 |
| 80 % – 150 % | ×1 |
| 150 % – 300 % | ×1.2 |
| 300 % or more | ×1.4 |

Lower multipliers apply at once, so a quiet pool is cheap right away. Higher volume multipliers
gain strength one sixth per closed hour, so a new pool cannot jump straight to ×1.4.

Each snapshot uses the time-weighted average price since the previous one, limited to a band
around it that widens with time (25 % per 15 minutes). A price pushed away for a few seconds
barely moves the snapshot; a real move is followed in full.

### ⛽ Gas levels

When gas is high, the hook skips the dynamic calculation and uses `base fee × gas multiplier`,
still capped at base fee + 2 %.

| Gas level | Multiplier |
|---|---|
| Normal | dynamic fee (above) |
| High | ×5.6 |
| Very high | ×6.5 |
| Extreme | ×7.5 |

Built-in gas thresholds (normal / high / very high):

| Network | Chain ID | Thresholds (gwei) |
|---|---|---|
| Ethereum | 1 | 7 / 12 / 20 |
| Optimism | 10 | 0.3 / 1 / 3 |
| BSC | 56 | 1.5 / 3 / 8 |
| Polygon | 137 | 50 / 100 / 200 |
| Unichain | 130 | 0.5 / 1 / 3 |
| Base | 8453 | 0.8 / 2 / 5 |
| Arbitrum | 42161 | 0.5 / 1 / 3 |
| Linea | 59144 | 1 / 2 / 6 |
| Robinhood Chain | 4663 | 0.5 / 1 / 3 |

On any other network the gas levels stay off (always normal gas) until the admin sets thresholds.

### 🤖 Anti-bot surcharges

Surcharges are added to F, so they are split between LPs and the hook like the rest of the fee.

- **Cooldown:** a second swap by the same account within **5 minutes** pays **+2.5 %**. Through
  the Uniswap Universal Router the account is the router's caller; otherwise it is `tx.origin`.
- **Reversal:** a swap that moves the price back toward where it was in the last ~60 seconds pays
  **+1 %** when the price had moved **300 – 10,000 ticks** and **+2.5 %** above 10,000 ticks. It
  applies to anyone, whatever address closes the move. The 300-tick threshold can be set per pool
  between 100 and 1,000 (6-hour delay).
- Both surcharges can add up. The **total a swapper pays never exceeds 7.5 %** (LP fee + hook fee).

### 💰 Hook fee

- Hook fee = **max(20 % of F, 0.025 %)**. Both numbers are constants in the contract.
- LPs contribute 10 % of F (they keep 0.9 × F); the swapper pays the rest on top.
- Exact-input swaps pay the hook fee in the output token; exact-output swaps pay it in the input
  token.

### 🚀 Launch fee (anti-sniper)

When a pool receives its first liquidity, the LP fee starts at **80 %** and falls linearly to the
normal fee over **5 minutes**. It all goes to LPs, with no hook fee. Snipers buying without
slippage limits pay it; normal users with slippage protection simply see their swap revert.
Create the pool and add the first liquidity in the same transaction.

### 🛡️ Liquidity rules (anti-JIT)

- **Minimum range width:** positions must span at least **400 ticks** (~4 % of price), rounded up
  to the tick spacing. Full-range positions are always allowed.
- **Early-exit penalty:** liquidity removed within **30 minutes** of its last add gives back the
  fees it earned in that window, proportional to the time left. The penalty is donated to the
  LPs in range. After 30 minutes everything is free.

### 🚨 Emergency mode

Per pool. While active, swaps keep working at base fee + hook fee, without dynamic fees,
anti-bot or gas surcharges. When it is turned off, the pool returns exactly to its previous
state. The base fee and the hook fee cannot be paused.

## 🧑‍💼 Governance

| Who | What |
|---|---|
| **Pool operator** (the address that created the pool) | Changes its pool's base fee between 0.01 % and 2 %, with a **12-hour** delay. Can hand the role over in two steps. |
| **Admin** | Base fee per pool or default (0.01 % – 2 %, **6-hour** delay), assigns or removes operators, cancels pending changes, minimum range width, reversal threshold, gas thresholds and multipliers, emergency mode and pauses, trusted routers. |

- Once the delay has passed, a pending change is applied by the admin or the pool operator (the default base fee only by the admin). It expires if not applied within 7 days.
- An admin change replaces and blocks a pending operator change.
- Roles: `DEFAULT_ADMIN_ROLE`, `FEE_MANAGER_ROLE`, `PAUSE_MANAGER_ROLE`, `HOOK_FEE_MANAGER_ROLE`.

## 🔍 Fee preview

```solidity
// What a swap would pay right now, for `user` in direction `zeroForOne`.
function quoteSwapFee(PoolKey calldata key, address user, bool zeroForOne)
    external view returns (
        uint24 finalFee,        // F, including surcharges
        uint24 lpFeePpm,        // what LPs keep (0.9 × F)
        uint256 hookPpm,        // hook fee
        uint256 totalPpm,       // total paid by the swapper
        uint24 cooldownPenalty, // cooldown surcharge included in F
        uint24 reversalPenalty  // reversal surcharge included in F
    );

function getPoolStats(PoolKey calldata key) external view returns (...);
```

Fees are in ppm (1,000,000 = 100 %).

## 🏗️ Architecture

| Contract | Role |
|---|---|
| `src/BVCCDynamicFeeHook.sol` | The hook: fee rule, snapshots, volume, surcharges, hook fee. |
| `src/BVCCFeeGovernance.sol` | Library: base fee, operator and delays. |
| `src/BVCCLiquidityGuard.sol` | Library: range width, early-exit penalty, launch fee. |

The libraries are deployed separately and reached by `delegatecall`, with ERC-7201 storage.

Hook permissions:

```solidity
Hooks.Permissions({
    beforeInitialize: false,
    afterInitialize: true,                  // pool config, operator; dynamic LP fee required
    beforeAddLiquidity: true,               // minimum range width
    afterAddLiquidity: true,                // anti-JIT window, launch start
    beforeRemoveLiquidity: false,
    afterRemoveLiquidity: true,             // early-exit penalty
    beforeSwap: true,                       // LP fee and surcharges
    afterSwap: true,                        // hook fee, volume, reversal tracking
    beforeDonate: false,
    afterDonate: false,
    beforeSwapReturnDelta: false,
    afterSwapReturnDelta: true,             // hook fee
    afterAddLiquidityReturnDelta: true,     // anti-JIT accounting
    afterRemoveLiquidityReturnDelta: true   // early-exit penalty
})
```

## 🔧 Installation

Requires [Foundry](https://book.getfoundry.sh/).

```bash
git clone --recursive https://github.com/blockventurechaincapital-crypto/bvcc-dynamic-fee-hook-v5.git
cd bvcc-dynamic-fee-hook-v5

# If you cloned without --recursive
git submodule update --init --recursive

forge build
```

The compiler setup is fixed in `foundry.toml` (solc 0.8.26, via-IR, optimizer 200 runs). The hook
only fits the 24,576-byte contract size limit with this setup.

## 🧪 Tests

```bash
# All tests
forge test

# One test contract
forge test --match-contract <ContractName> -vvv

# Contract sizes
forge build --sizes
```

The suite covers:

- Fee rule, gas levels, volatility snapshots, volume windows and their caps.
- Cooldown and reversal surcharges, including multi-hop routes and the Universal Router.
- Hook fee amount and currency in every swap mode, with 6- and 18-decimal tokens and native ETH.
- Launch fee, minimum range width and early-exit penalty, including PositionManager flows.
- Governance delays, operator handover, emergency mode and pauses.
- Fuzz tests and invariant tests (random swaps, adds, removes, admin actions) checking fee caps,
  token conservation and hook solvency.

## 📄 License

MIT License - see [LICENSE](LICENSE) for details.

## 🤝 Contributors

- **Rami8612** — Lead developer

## 📞 Contact

- **Email**: Contact@blockventurechaincapital.com
- **Website**: [blockventurechaincapital.com](https://blockventurechaincapital.com/BVCC-hook.html)
- **GitHub**: [@blockventurechaincapital-crypto](https://github.com/blockventurechaincapital-crypto)

---

**Built by [BlockVenture Chain Capital](https://blockventurechaincapital.com)** | Part of the BVCC research stack
