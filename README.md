# LoanVault

AMM liquidity layer for synthetic Bitcoin lending on Stacks. LoanVault enables overcollateralized debt positions and BTC-backed credit primitives on-chain using STX as collateral to mint synthetic BTC (sBTC), paired with a constant-product AMM pool for STX/sBTC liquidity.

---

## Features

- **Overcollateralized Vaults** — Lock STX collateral to mint synthetic sBTC at a minimum 150% collateral ratio.
- **Two-Slope Interest Rate Model** — Borrow APR adjusts dynamically based on pool utilisation with an optimal target of 80%.
- **Constant-Product AMM** — STX/sBTC liquidity pool with a 0.3% swap fee and LP share accounting.
- **Liquidation Engine** — Undercollateralized vaults (below 120% ratio) can be liquidated with a 10% bonus paid to the liquidator.
- **Oracle Integration** — Permissioned price feed with a 144-block (~24 hour) staleness window.
- **Protocol Fee Collection** — Half of each swap fee accrues to a protocol treasury withdrawable by the contract owner.
- **Emergency Pause** — Owner can pause all pool interactions instantly.

---

## Contract Architecture

### Constants

| Name | Value | Description |
|---|---|---|
| `MIN-COLLATERAL-RATIO` | 15000 bps (150%) | Minimum ratio to open or maintain a vault |
| `LIQUIDATION-THRESHOLD` | 12000 bps (120%) | Ratio below which a vault is liquidatable |
| `LIQUIDATION-BONUS` | 1000 bps (10%) | Bonus collateral paid to liquidators |
| `AMM-FEE-BPS` | 30 bps (0.3%) | Swap fee charged on each AMM trade |
| `BASE-RATE-BPS` | 200 bps (2%) | Annual base borrow rate |
| `SLOPE1-BPS` | 1000 bps (10%) | Rate slope below optimal utilisation |
| `SLOPE2-BPS` | 10000 bps (100%) | Rate slope above optimal utilisation |
| `OPTIMAL-UTIL` | 8000 bps (80%) | Target utilisation for the interest model |
| `ORACLE-STALENESS-LIMIT` | 144 blocks | Maximum age of an accepted price update |
| `PRECISION` | 1e8 | Scaling factor for fixed-point arithmetic |

---

## Contract Functions

### Read-Only

#### `get-oracle-price`
Returns the current BTC/STX oracle price and the block height at which it was last updated.

#### `is-oracle-fresh`
Returns `true` if the oracle was updated within the last 144 blocks.

#### `get-vault (vault-id uint)`
Returns the full vault record for the given vault ID, or `none` if it does not exist.

#### `get-owner-vault-id (owner principal)`
Returns the vault ID associated with the given owner principal, or `none`.

#### `get-accrued-debt (vault-id uint)`
Returns the interest-adjusted outstanding debt for a vault, calculated as `principal * (current-index / snapshot-index)`.

#### `get-collateral-ratio (vault-id uint)`
Returns the current collateral ratio of a vault in basis points. Returns `u999999` when no debt exists.

#### `is-liquidatable (vault-id uint)`
Returns `true` if the vault's collateral ratio is below `LIQUIDATION-THRESHOLD`.

#### `get-pool-state`
Returns the AMM reserve amounts, total LP shares, and pool pause status.

#### `get-lp-balance (provider principal)`
Returns the LP share balance for the given provider.

#### `quote-stx-to-sbtc (stx-in uint)`
Returns the expected sBTC output for a given STX input, accounting for the AMM fee.

#### `quote-sbtc-to-stx (sbtc-in uint)`
Returns the expected STX output for a given sBTC input, accounting for the AMM fee.

#### `get-utilisation`
Returns the current pool utilisation rate in basis points (`total-debt-supply / amm-reserve-sbtc`).

#### `get-borrow-apr`
Returns the current annualised borrow rate in basis points using the two-slope interest model.

#### `get-protocol-stats`
Returns a single map of all key protocol state variables in one call.

---

### Oracle Management

#### `set-oracle-updater (updater principal) (authorized bool)`
**Owner only.** Grants or revokes oracle update privileges for the given principal.

#### `update-oracle-price (price uint)`
Submits a new BTC/STX price. `price` is expressed in micro-STX per 1 BTC (8 decimal places). Callable by the contract owner or any authorized oracle updater.

---

### Admin Controls

#### `set-pool-paused (paused bool)`
**Owner only.** Pauses or unpauses all vault and AMM interactions.

#### `collect-protocol-fees`
**Owner only.** Transfers all accumulated STX protocol fees to the contract owner's wallet.

---

### Vault Operations

#### `open-vault (collateral-stx uint) (borrow-sbtc uint)`
Opens a new vault by depositing STX collateral. Optionally mints sBTC if `borrow-sbtc` is greater than zero. The resulting collateral ratio must meet or exceed 150%. Each principal may hold at most one active vault.

| Parameter | Type | Description |
|---|---|---|
| `collateral-stx` | `uint` | Amount of STX to lock as collateral |
| `borrow-sbtc` | `uint` | Amount of sBTC to mint (pass `u0` for collateral-only) |

Returns the new `vault-id`.

#### `deposit-collateral (vault-id uint) (amount uint)`
Adds additional STX collateral to an existing vault. Must be called by the vault owner.

| Parameter | Type | Description |
|---|---|---|
| `vault-id` | `uint` | Target vault ID |
| `amount` | `uint` | STX amount to deposit |

#### `borrow (vault-id uint) (amount uint)`
Mints additional sBTC against an existing vault. Accrues interest before computing the new debt total and verifies the post-borrow ratio remains above 150%.

| Parameter | Type | Description |
|---|---|---|
| `vault-id` | `uint` | Target vault ID |
| `amount` | `uint` | Additional sBTC to borrow |

Returns the updated total accrued debt.

#### `repay (vault-id uint) (amount uint)`
Burns sBTC to reduce the outstanding debt on a vault. Partial or full repayment is accepted. The repayment amount must not exceed the current accrued debt.

| Parameter | Type | Description |
|---|---|---|
| `vault-id` | `uint` | Target vault ID |
| `amount` | `uint` | sBTC amount to repay |

Returns the remaining debt after repayment.

#### `withdraw-collateral (vault-id uint) (amount uint)`
Withdraws STX collateral from a vault. If outstanding debt exists, verifies the vault remains above the 150% minimum ratio after withdrawal.

| Parameter | Type | Description |
|---|---|---|
| `vault-id` | `uint` | Target vault ID |
| `amount` | `uint` | STX amount to withdraw |

Returns the remaining collateral balance.

#### `close-vault (vault-id uint)`
Closes a vault in full. Burns all accrued debt and returns the entire collateral balance to the owner. Deletes both the vault and owner-vault records.

| Parameter | Type | Description |
|---|---|---|
| `vault-id` | `uint` | Vault to close |

Returns the amount of STX collateral returned.

---

### Liquidation

#### `liquidate (vault-id uint)`
Liquidates an undercollateralized vault whose ratio is below 120%. The caller (liquidator) receives the STX collateral value of the repaid debt plus a 10% bonus. Any residual collateral above the claimed amount is returned to the original vault owner.

| Parameter | Type | Description |
|---|---|---|
| `vault-id` | `uint` | Vault to liquidate |

Returns `{ seized-stx, debt-repaid }`.

---

### AMM Liquidity Pool

#### `add-liquidity (stx-amount uint) (sbtc-amount uint) (min-shares uint)`
Deposits STX and sBTC into the constant-product pool. On bootstrap (empty pool), LP shares are initialised as the geometric mean of both deposit amounts. Subsequent deposits receive shares proportional to the smaller contribution ratio. `min-shares` guards against slippage.

| Parameter | Type | Description |
|---|---|---|
| `stx-amount` | `uint` | STX to deposit |
| `sbtc-amount` | `uint` | sBTC to deposit |
| `min-shares` | `uint` | Minimum LP shares to accept |

Returns `{ shares-minted }`.

#### `remove-liquidity (shares uint) (min-stx uint) (min-sbtc uint)`
Burns LP shares and returns a proportional amount of STX and sBTC from the pool. `min-stx` and `min-sbtc` guard against slippage.

| Parameter | Type | Description |
|---|---|---|
| `shares` | `uint` | LP shares to burn |
| `min-stx` | `uint` | Minimum STX to accept |
| `min-sbtc` | `uint` | Minimum sBTC to accept |

Returns `{ stx-out, sbtc-out }`.

#### `swap-stx-to-sbtc (stx-in uint) (min-sbtc-out uint)`
Swaps STX for sBTC using the constant-product formula. A 0.3% fee is applied; half accumulates to the protocol treasury and half increases LP reserves. `min-sbtc-out` guards against slippage.

| Parameter | Type | Description |
|---|---|---|
| `stx-in` | `uint` | STX amount to sell |
| `min-sbtc-out` | `uint` | Minimum sBTC to accept |

Returns `{ sbtc-out, fee-paid }`.

#### `swap-sbtc-to-stx (sbtc-in uint) (min-stx-out uint)`
Swaps sBTC for STX using the constant-product formula. The 0.3% sBTC fee remains in the pool as LP profit. `min-stx-out` guards against slippage.

| Parameter | Type | Description |
|---|---|---|
| `sbtc-in` | `uint` | sBTC amount to sell |
| `min-stx-out` | `uint` | Minimum STX to accept |

Returns `{ stx-out, fee-paid }`.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| `u100` | `ERR-NOT-AUTHORIZED` | Caller lacks permission |
| `u101` | `ERR-VAULT-NOT-FOUND` | No vault exists for the given ID |
| `u102` | `ERR-VAULT-ALREADY-EXISTS` | Owner already has an active vault |
| `u103` | `ERR-INSUFFICIENT-COLLATERAL` | Collateral ratio would fall below minimum |
| `u104` | `ERR-INSUFFICIENT-BALANCE` | Insufficient token or share balance |
| `u105` | `ERR-ZERO-AMOUNT` | Amount parameter must be greater than zero |
| `u106` | `ERR-VAULT-UNDERCOLLATERALIZED` | Withdrawal would undercollateralize the vault |
| `u107` | `ERR-VAULT-HEALTHY` | Vault is above liquidation threshold |
| `u108` | `ERR-REPAY-EXCEEDS-DEBT` | Repayment amount exceeds accrued debt |
| `u109` | `ERR-ORACLE-STALE` | Oracle price has not been updated recently |
| `u110` | `ERR-POOL-PAUSED` | All pool operations are paused |
| `u111` | `ERR-SLIPPAGE-EXCEEDED` | Output is below the caller's minimum threshold |
| `u112` | `ERR-INVALID-PARAM` | An input parameter is invalid |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for testing scripts, optional)

### Setup

```bash
# Install Clarinet via Homebrew (macOS/Linux)
brew install clarinet

# Or via cargo
cargo install clarinet

# Clone the repository
git clone https://github.com/your-org/loanvault.git
cd loanvault

# Verify the project structure
clarinet check
```

### Project Structure

```
loanvault/
├── contracts/
│   └── loan-vault.clar
├── tests/
│   └── loan-vault.test.ts
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
└── Clarinet.toml
```

---

## Running Tests

```bash
# Run all contract tests
clarinet test

# Run with verbose output
clarinet test --coverage

# Open an interactive REPL session
clarinet console
```

---

## Deployment

### Devnet (Local)

```bash
# Start a local Stacks devnet
clarinet devnet start

# In a separate terminal, deploy the contract
clarinet deployments apply --devnet
```

### Testnet

1. Configure your deployer wallet in `settings/Testnet.toml` with a funded testnet address.
2. Obtain testnet STX from the [Stacks Testnet Faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

### Mainnet

1. Configure your deployer wallet in `settings/Mainnet.toml`.
2. Ensure the deployment wallet holds sufficient STX for transaction fees.

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

### Post-Deployment Configuration

After deployment, the contract owner must perform the following before the protocol is operational:

```clarity
;; 1. Authorize an oracle price feed updater
(contract-call? .loan-vault set-oracle-updater 'SP_ORACLE_ADDRESS true)

;; 2. Submit an initial BTC/STX price (micro-STX per 1 BTC, 8 decimal precision)
;; Example: 1 BTC = 500,000 STX expressed as 50000000000000
(contract-call? .loan-vault update-oracle-price u50000000000000)

;; 3. Bootstrap the AMM pool with initial liquidity
(contract-call? .loan-vault add-liquidity u1000000000 u100000000 u1)
```

---

## Security Considerations

- **Oracle dependency** — All borrow, withdraw, and liquidation operations require a fresh oracle price. Ensure the oracle updater is a reliable, tamper-resistant feed.
- **One vault per address** — Each principal can hold only one active vault. Use separate addresses for multiple positions.
- **Interest accrual** — Interest accrues on every state-changing call via `accrue-interest`. Long periods of inactivity between interactions will increase debt without explicit notice.
- **Liquidation bot** — Healthy protocol operation depends on external liquidators monitoring vault ratios and calling `liquidate` when positions fall below the 120% threshold.
- **Pause mechanism** — The contract owner holds unilateral power to pause all interactions. This is intended for emergency use.

---

## License

MIT