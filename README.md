# BVCC Dynamic Fee Hook v5

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Solidity](https://img.shields.io/badge/Solidity-0.8.26-blue.svg)](https://soliditylang.org/)
[![Uniswap v4](https://img.shields.io/badge/Uniswap-v4-ff007a.svg)](https://uniswap.org/)

Uniswap v4 hook that protects liquidity providers. It adjusts the LP fee to market volatility and
volume, charges a surcharge on swaps that reverse a recent price move, and keeps every fee under
fixed caps.

> **Status: in development.** v5 is being built during the
> [Uniswap Hook Incubator](https://atrium.academy/uniswap) (UHI11). It is not deployed and not
> audited. The production version is
> [v4.3](https://github.com/blockventurechaincapital-crypto/bvcc-dynamic-fee-hook).

## What v5 changes

| Area | v5 |
|------|----|
| Fee model | One fee **F** per swap: LPs keep 90 % of F and the hook fee is 20 % of F (min 0.025 %), on top. |
| Swapper cap | The swapper never pays more than **7.5 %** in total (LP fee + hook fee). |
| Fee quote | `quoteSwapFee` returns the full cost of a swap before sending it. |
| Reversal surcharge | Swaps that move the price back toward where it was a few blocks ago pay a surcharge. |
| Volatility and volume | Work in every pool from the first swap, whatever the token decimals. |
| Emergency mode | Turns off the variable parts of the fee and restores the pool exactly as it was. |
| Pool type | Only pools created with a dynamic LP fee are accepted. |

## How the fee works

### Final fee F

```
F = base fee × volatility multiplier × volume multiplier   (+ surcharges)
LP fee   = 0.9 × F
hook fee = max(F / 5, 0.025 %)
swapper pays LP fee + hook fee ≤ 7.5 %
```

`MAX_FINAL_FEE = 68,181` ppm is the largest F that keeps the total under 7.5 %.

### Volatility

The hook stores up to four price snapshots, at least 15 minutes apart. Each swap compares the
current price with the newest and the oldest snapshot.

| Price move (approx.) | Multiplier |
|----------------------|------------|
| < 0.6 % | ×0.8 |
| 0.6 – 2 % | ×1 |
| 2 – 4 % | ×2 |
| > 4 % | ×4 |

### Volume

Every swap is counted, always in token0 units, so both directions use the same unit. The current
hour is compared with the average of the recorded hours. The multiplier (×0.8 to ×1.4) starts after
6 hours of history.

### Reversal surcharge

The hook remembers the pool price at the start of each of the last 5 blocks. A swap that moves the
price back toward one of those prices pays:

| Distance the price had moved away | Surcharge |
|-----------------------------------|-----------|
| 300 – 10,000 ticks | +1 % |
| > 10,000 ticks | +2.5 % |

The surcharge is based on the farthest point reached, so splitting the reversal into smaller swaps
does not avoid it. The 300-tick threshold can be set per pool between 100 and 1,000 ticks by the
admin, with a 6-hour delay.

### Anti-bot cooldown

A second swap from the same `tx.origin` within 5 minutes pays +2.5 %.

### Exact-output swaps

The hook fee is charged in the input token, on the real input amount. It is held as PoolManager
ERC-6909 claims until withdrawn.

## Emergency mode

`activateEmergencyMode(key)` keeps the pool working with the base fee and the hook fee only:
no volatility, volume, gas or anti-bot fees. `deactivateEmergencyMode(key)` returns the pool to
exactly the configuration it had before. The base fee and the hook fee cannot be paused.

## Roadmap (UHI11)

- [x] Fee model with LP share and swapper cap
- [x] Full fee quote (`quoteSwapFee`)
- [x] Reversal surcharge
- [x] Emergency mode with exact restore
- [x] Volume and volatility in every pool
- [ ] Base fee set by the pool creator (0.01 – 2 %, 12-hour delay)
- [ ] Admin base-fee changes with a delay
- [ ] Single high-gas rule (base fee + 2 %)
- [ ] Minimum liquidity range width and anti-JIT window

## Build and test

```bash
git clone https://github.com/blockventurechaincapital-crypto/bvcc-dynamic-fee-hook-v5.git
cd bvcc-dynamic-fee-hook-v5
forge install
forge build
forge test
```

The contract compiles with solc 0.8.26 and `via_ir` (set in `foundry.toml`).

## Key functions

```solidity
// Full cost of a swap: F, LP fee, hook fee, total and surcharges.
function quoteSwapFee(PoolKey key, address user, bool zeroForOne) external view returns (
    uint24 finalFee,
    uint24 lpFeePpm,
    uint256 hookPpm,
    uint256 totalPpm,
    uint24 cooldownPenalty,
    uint24 reversalPenalty
);

// Emergency mode
function activateEmergencyMode(PoolKey key) external;
function deactivateEmergencyMode(PoolKey key) external;

// Reversal threshold (applies after 6 hours)
function scheduleReversalThreshold(PoolKey key, uint16 ticks) external;
```

## Access control

| Role | Permissions |
|------|-------------|
| `DEFAULT_ADMIN_ROLE` | Grant and revoke roles, network gas settings |
| `FEE_MANAGER_ROLE` | Base fees, emergency caps, reversal threshold |
| `HOOK_FEE_MANAGER_ROLE` | Withdraw hook fees |
| `PAUSE_MANAGER_ROLE` | Pause features, emergency mode |

## License

MIT License. See [LICENSE](LICENSE).

## Contributors

- **Rami8612**: lead developer

## Contact

- **Email**: Contact@blockventurechaincapital.com
- **Website**: [blockventurechaincapital.com](https://blockventurechaincapital.com/BVCC-hook.html)
- **GitHub**: [@blockventurechaincapital-crypto](https://github.com/blockventurechaincapital-crypto)

---

**Built by [BlockVenture Chain Capital](https://blockventurechaincapital.com)**
