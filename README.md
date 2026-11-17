# BVCC Dynamic Fee Hook v5

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Solidity](https://img.shields.io/badge/Solidity-0.8.26-blue.svg)](https://soliditylang.org/)
[![Uniswap v4](https://img.shields.io/badge/Uniswap-v4-ff007a.svg)](https://uniswap.org/)

Uniswap v4 hook that protects liquidity providers. It adjusts the LP fee to market volatility and
volume, charges a surcharge on swaps that reverse a recent price move, and keeps every fee under
fixed caps.

> **Status: in development.** v5 is not deployed and not audited. The production version is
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
| Base fee | Set per pool by its creator (0.01 – 2 %) with a 12-hour delay; the admin can override with a 6-hour delay. |
| High gas | One rule at every gas level: more gas never charges less, and F never exceeds base fee + 2 %. |
| Liquidity ranges | Minimum range width (400 ticks by default) and a 30-minute anti-JIT window. |
| Launch fee | The first 5 minutes after the first liquidity start at 80 % and fall to the normal fee, all for LPs. |

## How the fee works

### Final fee F

```
X = base fee × volatility multiplier × volume multiplier   (normal gas)
X = base fee × gas multiplier                              (high gas)
F = min(X, base fee + 2 %) + surcharges
LP fee   = 0.9 × F
hook fee = max(F / 5, 0.025 %)
swapper pays LP fee + hook fee ≤ 7.5 %
```

`MAX_FINAL_FEE = 68,181` ppm is the largest F that keeps the total under 7.5 %. The launch fee
(see below) is the only exception to this cap.

### Base fee

Each pool has an **operator**: the account that created it (`tx.origin` when the pool is
initialized). The operator schedules the pool's base fee between 0.01 % and 2 %; the change
applies 12 hours later, both up and down. Pools without their own base fee use the default
(0.025 %).

- The admin can schedule any pool's base fee, or the default, with a 6-hour delay. An admin
  change replaces a pending operator change, and scheduling 0 returns the pool to the default.
- The admin can assign, replace or remove the operator. The base fee stays as it is.
- The operator hands over the role in two steps: `transferOperator`, then `acceptOperator`.
- Anyone can execute a scheduled change once its delay has passed. After 7 more days it expires
  and has to be scheduled again.

### Gas

At high gas the fee is the base fee times the gas multiplier (×5.6, ×6.5 or ×7.5 by level),
never more than base fee + 2 %. The same rule applies at every gas level, so paying more gas
never lowers the fee. On a chain without gas settings the hook uses the normal-gas fee.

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

### Launch fee

When a pool receives its first liquidity, the LP fee starts at 80 % and falls linearly to the
normal fee over 5 minutes. All of it goes to LPs: there is no hook fee during the launch. It
starts automatically, so sniper bots that buy in the first blocks pay it. Emergency mode turns
it off.

## Liquidity rules

### Minimum range width

Positions must span at least 400 ticks (about 4 % of price), rounded up to the tick spacing. The
admin can set it between 100 and 2,000 ticks. Removing liquidity is never blocked by this rule.

### Anti-JIT window

Each position has a 30-minute window that restarts every time liquidity is added to it.

- Fees collected inside the window are recorded as a debt of the position.
- Removing liquidity inside the window pays back `(fees + debt) × time left / 30 min` from the
  principal. That amount is donated to the LPs in range.
- After the window the debt is dropped and the position keeps all its fees.

A bot that adds liquidity right before a large swap and removes it right after gets nothing.

## Emergency mode

`activateEmergencyMode(key)` keeps the pool working with the base fee and the hook fee only:
no volatility, volume, gas, anti-bot or launch fees. The anti-JIT window stays active. `deactivateEmergencyMode(key)` returns the pool to
exactly the configuration it had before. The base fee and the hook fee cannot be paused.

## Roadmap

- [x] Fee model with LP share and swapper cap
- [x] Full fee quote (`quoteSwapFee`)
- [x] Reversal surcharge
- [x] Emergency mode with exact restore
- [x] Volume and volatility in every pool
- [x] Base fee set by the pool creator (0.01 – 2 %, 12-hour delay)
- [x] Admin base-fee changes with a delay
- [x] Single high-gas rule (base fee + 2 %)
- [x] Minimum liquidity range width and anti-JIT window
- [x] Launch fee against sniper bots
- [ ] External audit

## Build and test

```bash
git clone https://github.com/blockventurechaincapital-crypto/bvcc-dynamic-fee-hook-v5.git
cd bvcc-dynamic-fee-hook-v5
forge install
forge build
forge test
```

The contract compiles with solc 0.8.26 and `via_ir` (set in `foundry.toml`). The hook calls two
deployed libraries, `BVCCLiquidityGuard` and `BVCCFeeGovernance`, through `DELEGATECALL` to stay
under the contract size limit.

| Tests | Path |
|-------|------|
| Hook basics | `test/BVCCDynamicFeeHook.t.sol` |
| One suite per feature | `test/features/` |
| Invariants (fee caps, quotes, solvency, anti-JIT, governance) | `test/invariant/` |

`FOUNDRY_PROFILE=ci forge test` runs the fuzz and invariant tests with more runs.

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

// Base fee (operator: 12 h delay, admin: 6 h delay; anyone executes)
function scheduleBaseFee(PoolKey key, uint24 fee) external;
function executeBaseFee(PoolKey key) external;
function cancelBaseFee(PoolKey key) external;
function getPoolBaseFee(PoolKey key) external view returns (uint24);
function getPoolOperator(PoolId poolId) external view returns (address);

// Operator hand-over
function transferOperator(PoolKey key, address newOperator) external;
function acceptOperator(PoolKey key) external;
```

## Access control

| Role | Permissions |
|------|-------------|
| `DEFAULT_ADMIN_ROLE` | Grant and revoke roles, network gas settings |
| `FEE_MANAGER_ROLE` | Default and pool base fees, pool operators, gas multipliers, reversal threshold, minimum range width |
| `HOOK_FEE_MANAGER_ROLE` | Withdraw hook fees |
| `PAUSE_MANAGER_ROLE` | Pause features, emergency mode |
| Pool operator | Its pool's base fee (0.01 – 2 %, 12-hour delay) |

## Notes for users

- **Liquidity providers**: wait 30 minutes after your last add before removing, or part of your
  fees is paid back to the other LPs. Adding again restarts the window.
- **Pool creators**: create the pool and add the first liquidity in the same transaction. The
  launch fee starts with the first liquidity, whoever adds it.
- **Pools created through a relayer or another contract**: the operator is the account that sent
  the transaction (`tx.origin`). If that is not the project, ask the admin to reassign it.
- **Swappers**: during the first 5 minutes of a pool the fee can be far above 7.5 %. Use
  `quoteSwapFee` and a slippage limit.
- Scheduled base fee changes do not apply on their own: someone has to call `executeBaseFee`.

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
