;; LoanVault - AMM Liquidity Layer for Synthetic Bitcoin Lending
;; Enables overcollateralized debt positions and BTC-backed credit primitives on-chain.
;; Built for Stacks / Clarity 2+

;; ===========================
;; Constants
;; ===========================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED           (err u100))
(define-constant ERR-VAULT-NOT-FOUND          (err u101))
(define-constant ERR-VAULT-ALREADY-EXISTS     (err u102))
(define-constant ERR-INSUFFICIENT-COLLATERAL  (err u103))
(define-constant ERR-INSUFFICIENT-BALANCE     (err u104))
(define-constant ERR-ZERO-AMOUNT              (err u105))
(define-constant ERR-VAULT-UNDERCOLLATERALIZED (err u106))
(define-constant ERR-VAULT-HEALTHY            (err u107))
(define-constant ERR-REPAY-EXCEEDS-DEBT       (err u108))
(define-constant ERR-ORACLE-STALE             (err u109))
(define-constant ERR-POOL-PAUSED              (err u110))
(define-constant ERR-SLIPPAGE-EXCEEDED        (err u111))
(define-constant ERR-INVALID-PARAM            (err u112))

;; Precision / scaling
;; All prices are expressed in micro-units (8 decimal places, like satoshis)
(define-constant PRECISION u100000000) ;; 1e8

;; Collateralization ratios (basis points, 10000 = 100%)
;; Minimum collateral ratio to open/maintain a position: 150%
(define-constant MIN-COLLATERAL-RATIO  u15000)
;; Liquidation threshold: 120%
(define-constant LIQUIDATION-THRESHOLD u12000)
;; Liquidation bonus paid to liquidators: 10%
(define-constant LIQUIDATION-BONUS     u1000)
;; Basis-point denominator
(define-constant BPS u10000)

;; Interest rate model parameters (annual, in BPS)
;; Base rate: 2%
(define-constant BASE-RATE-BPS u200)
;; Slope when utilisation < optimal: 10%
(define-constant SLOPE1-BPS    u1000)
;; Slope when utilisation >= optimal: 100%
(define-constant SLOPE2-BPS    u10000)
;; Optimal utilisation: 80%
(define-constant OPTIMAL-UTIL  u8000)

;; Stale-price window: 144 blocks (~24 hours on Stacks)
(define-constant ORACLE-STALENESS-LIMIT u144)

;; AMM fee: 0.3% in BPS
(define-constant AMM-FEE-BPS u30)

;; Approximate blocks per year on Stacks (~10 min blocks)
(define-constant BLOCKS-PER-YEAR u52560)

;; ===========================
;; Data Variables
;; ===========================

;; Total synthetic BTC (sBTC) minted through the protocol
(define-data-var total-debt-supply uint u0)

;; Total STX collateral locked
(define-data-var total-collateral-locked uint u0)

;; AMM pool reserves
(define-data-var amm-reserve-stx  uint u0)
(define-data-var amm-reserve-sbtc uint u0)

;; Total LP shares outstanding
(define-data-var total-lp-shares uint u0)

;; Protocol fee accumulator (in STX)
(define-data-var protocol-fee-stx uint u0)

;; Protocol pause flag
(define-data-var pool-paused bool false)

;; Oracle: last known BTC/STX price (micro-STX per 1 BTC, 8 decimals)
(define-data-var oracle-price      uint u0)
;; Block height when oracle was last updated
(define-data-var oracle-updated-at uint u0)

;; Vault ID counter
(define-data-var next-vault-id uint u1)

;; Accumulated interest index (starts at PRECISION = 1.0)
(define-data-var global-interest-index uint PRECISION)

;; Block height when interest index was last updated
(define-data-var interest-last-updated uint u0)

;; ===========================
;; Data Maps
;; ===========================

;; Vault: overcollateralized debt position
(define-map vaults
  { vault-id: uint }
  {
    owner:               principal,
    collateral-stx:      uint,  ;; STX locked as collateral
    debt-sbtc:           uint,  ;; sBTC borrowed (normalized at snapshot index)
    debt-index-snapshot: uint,  ;; global-interest-index at last interaction
    opened-at:           uint   ;; stacks-block-height at open
  }
)

;; Index from owner to vault-id (one active vault per owner)
(define-map owner-vault
  { owner: principal }
  { vault-id: uint }
)

;; LP share balances
(define-map lp-balances
  { provider: principal }
  { shares: uint }
)

;; Whitelist for oracle updaters
(define-map oracle-updaters
  { updater: principal }
  { authorized: bool }
)

;; ===========================
;; Read-Only Helpers
;; ===========================

;; Get the current BTC/STX oracle price and its freshness block
(define-read-only (get-oracle-price)
  (ok {
    price:      (var-get oracle-price),
    updated-at: (var-get oracle-updated-at)
  })
)

;; Returns true if the oracle price was updated within the staleness window
(define-read-only (is-oracle-fresh)
  (let ((updated (var-get oracle-updated-at)))
    (and
      (> updated u0)
      (<= (- stacks-block-height updated) ORACLE-STALENESS-LIMIT)
    )
  )
)

;; Retrieve a vault record by ID
(define-read-only (get-vault (vault-id uint))
  (map-get? vaults { vault-id: vault-id })
)

;; Retrieve the vault ID belonging to a given owner
(define-read-only (get-owner-vault-id (owner principal))
  (map-get? owner-vault { owner: owner })
)

;; Compute the accrued (interest-adjusted) debt of a vault
(define-read-only (get-accrued-debt (vault-id uint))
  (match (map-get? vaults { vault-id: vault-id })
    vault
      (let (
        (snapshot    (get debt-index-snapshot vault))
        (principal-d (get debt-sbtc vault))
        (cur-idx     (var-get global-interest-index))
      )
        ;; accrued = principal * (current-index / snapshot-index)
        (ok (/ (* principal-d cur-idx) snapshot))
      )
    ERR-VAULT-NOT-FOUND
  )
)

;; Compute collateral ratio of a vault in BPS (e.g., 15000 = 150%)
(define-read-only (get-collateral-ratio (vault-id uint))
  (match (map-get? vaults { vault-id: vault-id })
    vault
      (let (
        (price      (var-get oracle-price))
        (collateral (get collateral-stx vault))
        (debt-norm  (get debt-sbtc vault))
        (idx-snap   (get debt-index-snapshot vault))
        (cur-idx    (var-get global-interest-index))
        (accrued    (/ (* debt-norm cur-idx) idx-snap))
      )
        (if (is-eq accrued u0)
          (ok u999999) ;; no debt = effectively infinite collateral ratio
          (let ((collateral-sbtc (/ (* collateral PRECISION) price)))
            (ok (/ (* collateral-sbtc BPS) accrued))
          )
        )
      )
    ERR-VAULT-NOT-FOUND
  )
)

;; Check whether a vault is eligible for liquidation
(define-read-only (is-liquidatable (vault-id uint))
  (match (get-collateral-ratio vault-id)
    ratio (ok (< ratio LIQUIDATION-THRESHOLD))
    err   (err err)
  )
)

;; Get the full AMM pool state
(define-read-only (get-pool-state)
  (ok {
    reserve-stx:  (var-get amm-reserve-stx),
    reserve-sbtc: (var-get amm-reserve-sbtc),
    total-shares: (var-get total-lp-shares),
    paused:       (var-get pool-paused)
  })
)

;; Get LP share balance for a provider
(define-read-only (get-lp-balance (provider principal))
  (default-to { shares: u0 } (map-get? lp-balances { provider: provider }))
)

;; Quote: how many sBTC out for a given STX input (includes fee)
(define-read-only (quote-stx-to-sbtc (stx-in uint))
  (let (
    (rx           (var-get amm-reserve-stx))
    (ry           (var-get amm-reserve-sbtc))
    (dx-after-fee (/ (* stx-in (- BPS AMM-FEE-BPS)) BPS))
  )
    (if (or (is-eq rx u0) (is-eq ry u0))
      (ok u0)
      (let ((dy (- ry (/ (* rx ry) (+ rx dx-after-fee)))))
        (ok dy)
      )
    )
  )
)

;; Quote: how many STX out for a given sBTC input (includes fee)
(define-read-only (quote-sbtc-to-stx (sbtc-in uint))
  (let (
    (rx           (var-get amm-reserve-stx))
    (ry           (var-get amm-reserve-sbtc))
    (dy-after-fee (/ (* sbtc-in (- BPS AMM-FEE-BPS)) BPS))
  )
    (if (or (is-eq rx u0) (is-eq ry u0))
      (ok u0)
      (let ((dx (- rx (/ (* rx ry) (+ ry dy-after-fee)))))
        (ok dx)
      )
    )
  )
)

;; Compute current utilisation rate in BPS (borrowed / pool sBTC)
(define-read-only (get-utilisation)
  (let (
    (supply    (var-get total-debt-supply))
    (pool-sbtc (var-get amm-reserve-sbtc))
  )
    (if (is-eq pool-sbtc u0)
      (ok u0)
      (ok (/ (* supply BPS) pool-sbtc))
    )
  )
)

;; Compute current annualised borrow rate in BPS using a two-slope model
(define-read-only (get-borrow-apr)
  (let ((util (unwrap-panic (get-utilisation))))
    (if (<= util OPTIMAL-UTIL)
      ;; rate = BASE + (util / optimal) * SLOPE1
      (ok (+ BASE-RATE-BPS (/ (* util SLOPE1-BPS) OPTIMAL-UTIL)))
      ;; rate = BASE + SLOPE1 + ((util - optimal) / (BPS - optimal)) * SLOPE2
      (ok (+
            BASE-RATE-BPS
            SLOPE1-BPS
            (/ (* (- util OPTIMAL-UTIL) SLOPE2-BPS) (- BPS OPTIMAL-UTIL))
          ))
    )
  )
)

;; Aggregate protocol statistics in a single read call
(define-read-only (get-protocol-stats)
  (ok {
    total-debt-supply:       (var-get total-debt-supply),
    total-collateral-locked: (var-get total-collateral-locked),
    amm-reserve-stx:         (var-get amm-reserve-stx),
    amm-reserve-sbtc:        (var-get amm-reserve-sbtc),
    total-lp-shares:         (var-get total-lp-shares),
    global-interest-index:   (var-get global-interest-index),
    protocol-fee-stx:        (var-get protocol-fee-stx),
    pool-paused:             (var-get pool-paused),
    oracle-price:            (var-get oracle-price),
    oracle-updated-at:       (var-get oracle-updated-at)
  })
)

;; ===========================
;; Private Helpers
;; ===========================

;; Accrue interest: update global-interest-index based on elapsed blocks.
;; APR is annual; ~10 min block time gives ~52560 blocks per year.
(define-private (accrue-interest)
  (let (
    (cur-block  stacks-block-height)
    (prev-block (var-get interest-last-updated))
    (cur-idx    (var-get global-interest-index))
  )
    (if (> cur-block prev-block)
      (let (
        (elapsed  (- cur-block prev-block))
        (apr      (unwrap-panic (get-borrow-apr)))
        ;; growth = elapsed * apr * cur-idx / (blocks-per-year * BPS)
        (growth   (/ (* elapsed (* apr cur-idx)) (* BLOCKS-PER-YEAR BPS)))
        (new-idx  (+ cur-idx growth))
      )
        (var-set global-interest-index new-idx)
        (var-set interest-last-updated cur-block)
        new-idx
      )
      cur-idx
    )
  )
)

;; Internal: increase total sBTC supply (mint)
(define-private (mint-sbtc (amount uint))
  (var-set total-debt-supply (+ (var-get total-debt-supply) amount))
)

;; Internal: decrease total sBTC supply (burn)
(define-private (burn-sbtc (amount uint))
  (let ((supply (var-get total-debt-supply)))
    (asserts! (>= supply amount) ERR-INSUFFICIENT-BALANCE)
    (var-set total-debt-supply (- supply amount))
    (ok true)
  )
)

;; Transfer STX from a sender into the contract
(define-private (receive-stx (amount uint) (sender principal))
  (stx-transfer? amount sender (as-contract tx-sender))
)

;; Send STX from the contract to a recipient
(define-private (send-stx (amount uint) (recipient principal))
  (as-contract (stx-transfer? amount tx-sender recipient))
)

;; ===========================
;; Oracle Management
;; ===========================

;; Grant or revoke oracle-updater privilege (owner only)
(define-public (set-oracle-updater (updater principal) (authorized bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set oracle-updaters { updater: updater } { authorized: authorized })
    (ok true)
  )
)

;; Submit a new BTC/STX price feed update.
;; price: micro-STX per 1 BTC (8 decimal precision)
(define-public (update-oracle-price (price uint))
  (begin
    (asserts!
      (or
        (is-eq tx-sender CONTRACT-OWNER)
        (default-to false
          (get authorized (map-get? oracle-updaters { updater: tx-sender })))
      )
      ERR-NOT-AUTHORIZED
    )
    (asserts! (> price u0) ERR-INVALID-PARAM)
    (var-set oracle-price price)
    (var-set oracle-updated-at stacks-block-height)
    (ok price)
  )
)

;; ===========================
;; Admin Controls
;; ===========================

;; Pause or unpause all pool interactions (owner only)
(define-public (set-pool-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set pool-paused paused)
    (ok paused)
  )
)

;; Collect accumulated protocol fees to the owner wallet
(define-public (collect-protocol-fees)
  (let ((fees (var-get protocol-fee-stx)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (> fees u0)                      ERR-ZERO-AMOUNT)
    (var-set protocol-fee-stx u0)
    (send-stx fees CONTRACT-OWNER)
  )
)

;; ===========================
;; Vault Operations
;; ===========================

;; Open a new vault: lock STX collateral and optionally mint sBTC.
;; collateral-stx - amount of STX to deposit as collateral
;; borrow-sbtc    - amount of sBTC to mint (0 = collateral-only deposit)
(define-public (open-vault (collateral-stx uint) (borrow-sbtc uint))
  (let (
    (owner    tx-sender)
    (vault-id (var-get next-vault-id))
    (price    (var-get oracle-price))
    (cur-idx  (accrue-interest))
  )
    (asserts! (not (var-get pool-paused))                       ERR-POOL-PAUSED)
    (asserts! (is-oracle-fresh)                                 ERR-ORACLE-STALE)
    (asserts! (> collateral-stx u0)                             ERR-ZERO-AMOUNT)
    (asserts! (is-none (map-get? owner-vault { owner: owner })) ERR-VAULT-ALREADY-EXISTS)

    ;; When borrowing, verify the opening ratio meets the minimum threshold
    (if (> borrow-sbtc u0)
      (let (
        (coll-sbtc (/ (* collateral-stx PRECISION) price))
        (ratio     (/ (* coll-sbtc BPS) borrow-sbtc))
      )
        (asserts! (>= ratio MIN-COLLATERAL-RATIO) ERR-INSUFFICIENT-COLLATERAL)
        true
      )
      true
    )

    ;; Pull collateral from caller
    (try! (receive-stx collateral-stx owner))

    ;; Record the vault
    (map-set vaults
      { vault-id: vault-id }
      {
        owner:               owner,
        collateral-stx:      collateral-stx,
        debt-sbtc:           borrow-sbtc,
        debt-index-snapshot: cur-idx,
        opened-at:           stacks-block-height
      }
    )
    (map-set owner-vault { owner: owner } { vault-id: vault-id })
    (var-set next-vault-id           (+ vault-id u1))
    (var-set total-collateral-locked (+ (var-get total-collateral-locked) collateral-stx))

    ;; Mint sBTC if a borrow amount was requested
    (if (> borrow-sbtc u0)
      (mint-sbtc borrow-sbtc)
      true
    )

    (ok vault-id)
  )
)

;; Deposit additional STX collateral into an existing vault
(define-public (deposit-collateral (vault-id uint) (amount uint))
  (let (
    (owner   tx-sender)
    (vault   (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    (cur-idx (accrue-interest))
  )
    (asserts! (not (var-get pool-paused))     ERR-POOL-PAUSED)
    (asserts! (is-eq owner (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0)                  ERR-ZERO-AMOUNT)

    (try! (receive-stx amount owner))

    (map-set vaults
      { vault-id: vault-id }
      (merge vault { collateral-stx: (+ (get collateral-stx vault) amount) })
    )
    (var-set total-collateral-locked (+ (var-get total-collateral-locked) amount))
    (ok true)
  )
)

;; Borrow additional sBTC against an existing vault
(define-public (borrow (vault-id uint) (amount uint))
  (let (
    (owner   tx-sender)
    (vault   (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    (price   (var-get oracle-price))
    (cur-idx (accrue-interest))
  )
    (asserts! (not (var-get pool-paused))     ERR-POOL-PAUSED)
    (asserts! (is-oracle-fresh)               ERR-ORACLE-STALE)
    (asserts! (is-eq owner (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0)                  ERR-ZERO-AMOUNT)

    (let (
      (snap      (get debt-index-snapshot vault))
      (old-debt  (get debt-sbtc vault))
      ;; Bring old debt up to the current index before adding the new borrow
      (accrued   (/ (* old-debt cur-idx) snap))
      (new-debt  (+ accrued amount))
      (coll-sbtc (/ (* (get collateral-stx vault) PRECISION) price))
      (new-ratio (/ (* coll-sbtc BPS) new-debt))
    )
      (asserts! (>= new-ratio MIN-COLLATERAL-RATIO) ERR-INSUFFICIENT-COLLATERAL)

      (map-set vaults
        { vault-id: vault-id }
        (merge vault {
          debt-sbtc:           new-debt,
          debt-index-snapshot: cur-idx
        })
      )
      (mint-sbtc amount)
      (ok new-debt)
    )
  )
)

;; Repay sBTC debt (partial or full)
(define-public (repay (vault-id uint) (amount uint))
  (let (
    (owner   tx-sender)
    (vault   (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    (cur-idx (accrue-interest))
  )
    (asserts! (is-eq owner (get owner vault)) ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0)                  ERR-ZERO-AMOUNT)

    (let (
      (snap     (get debt-index-snapshot vault))
      (old-debt (get debt-sbtc vault))
      (accrued  (/ (* old-debt cur-idx) snap))
    )
      (asserts! (<= amount accrued) ERR-REPAY-EXCEEDS-DEBT)

      (try! (burn-sbtc amount))
      (let ((new-debt (- accrued amount)))
        (map-set vaults
          { vault-id: vault-id }
          (merge vault {
            debt-sbtc:           new-debt,
            debt-index-snapshot: cur-idx
          })
        )
        (ok new-debt)
      )
    )
  )
)

;; Withdraw STX collateral while keeping the vault above the minimum ratio
(define-public (withdraw-collateral (vault-id uint) (amount uint))
  (let (
    (owner   tx-sender)
    (vault   (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    (price   (var-get oracle-price))
    (cur-idx (accrue-interest))
  )
    (asserts! (is-oracle-fresh)                          ERR-ORACLE-STALE)
    (asserts! (is-eq owner (get owner vault))            ERR-NOT-AUTHORIZED)
    (asserts! (> amount u0)                             ERR-ZERO-AMOUNT)
    (asserts! (<= amount (get collateral-stx vault))     ERR-INSUFFICIENT-BALANCE)

    (let (
      (snap     (get debt-index-snapshot vault))
      (old-debt (get debt-sbtc vault))
      (accrued  (/ (* old-debt cur-idx) snap))
      (new-coll (- (get collateral-stx vault) amount))
    )
      ;; If there is outstanding debt, ensure vault remains above the min ratio
      (if (> accrued u0)
        (let (
          (coll-sbtc (/ (* new-coll PRECISION) price))
          (new-ratio (/ (* coll-sbtc BPS) accrued))
        )
          (asserts! (>= new-ratio MIN-COLLATERAL-RATIO) ERR-VAULT-UNDERCOLLATERALIZED)
          true
        )
        true
      )

      (map-set vaults
        { vault-id: vault-id }
        (merge vault { collateral-stx: new-coll })
      )
      (var-set total-collateral-locked (- (var-get total-collateral-locked) amount))
      (try! (send-stx amount owner))
      (ok new-coll)
    )
  )
)

;; Close a vault completely: repay all accrued debt and return collateral
(define-public (close-vault (vault-id uint))
  (let (
    (owner   tx-sender)
    (vault   (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    (cur-idx (accrue-interest))
  )
    (asserts! (is-eq owner (get owner vault)) ERR-NOT-AUTHORIZED)

    (let (
      (snap       (get debt-index-snapshot vault))
      (old-debt   (get debt-sbtc vault))
      (accrued    (/ (* old-debt cur-idx) snap))
      (collateral (get collateral-stx vault))
    )
      ;; Burn all outstanding debt
      (if (> accrued u0)
        (try! (burn-sbtc accrued))
        true
      )

      (var-set total-collateral-locked (- (var-get total-collateral-locked) collateral))
      (map-delete vaults      { vault-id: vault-id })
      (map-delete owner-vault { owner: owner })

      (try! (send-stx collateral owner))
      (ok collateral)
    )
  )
)

;; ===========================
;; Liquidation
;; ===========================

;; Liquidate an undercollateralized vault.
;; The liquidator repays the full accrued debt and receives the equivalent
;; STX collateral value plus a LIQUIDATION-BONUS, capped at available collateral.
(define-public (liquidate (vault-id uint))
  (let (
    (liquidator tx-sender)
    (vault      (unwrap! (map-get? vaults { vault-id: vault-id }) ERR-VAULT-NOT-FOUND))
    (price      (var-get oracle-price))
    (cur-idx    (accrue-interest))
  )
    (asserts! (not (var-get pool-paused)) ERR-POOL-PAUSED)
    (asserts! (is-oracle-fresh)           ERR-ORACLE-STALE)

    (let (
      (snap       (get debt-index-snapshot vault))
      (old-debt   (get debt-sbtc vault))
      (accrued    (/ (* old-debt cur-idx) snap))
      (collateral (get collateral-stx vault))
      (coll-sbtc  (/ (* collateral PRECISION) price))
      (ratio      (if (is-eq accrued u0) u999999 (/ (* coll-sbtc BPS) accrued)))
    )
      ;; Vault must be below the liquidation threshold to proceed
      (asserts! (< ratio LIQUIDATION-THRESHOLD) ERR-VAULT-HEALTHY)

      ;; STX value of the debt plus the bonus owed to the liquidator
      (let (
        (debt-stx-value (/ (* accrued price) PRECISION))
        (bonus-stx      (/ (* debt-stx-value LIQUIDATION-BONUS) BPS))
        (total-claim    (+ debt-stx-value bonus-stx))
        ;; Cannot seize more STX than what is available in the vault
        (seized         (if (>= collateral total-claim) total-claim collateral))
        (remainder      (- collateral seized))
        (vault-owner    (get owner vault))
      )
        ;; Burn the repaid debt amount
        (try! (burn-sbtc accrued))

        ;; Deliver seized collateral to the liquidator
        (var-set total-collateral-locked (- (var-get total-collateral-locked) seized))
        (try! (send-stx seized liquidator))

        ;; Return any residual collateral to the original vault owner
        (if (> remainder u0)
          (begin
            (var-set total-collateral-locked
              (- (var-get total-collateral-locked) remainder))
            (try! (send-stx remainder vault-owner))
            true
          )
          true
        )

        ;; Remove vault records
        (map-delete vaults      { vault-id: vault-id })
        (map-delete owner-vault { owner: vault-owner })

        (ok { seized-stx: seized, debt-repaid: accrued })
      )
    )
  )
)

;; ===========================
;; AMM Liquidity Pool
;; ===========================

;; Add liquidity to the STX/sBTC constant-product AMM pool.
;; stx-amount  - STX to deposit
;; sbtc-amount - sBTC to deposit (protocol-internal accounting units)
;; min-shares  - minimum LP shares expected (slippage guard)
(define-public (add-liquidity
  (stx-amount  uint)
  (sbtc-amount uint)
  (min-shares  uint)
)
  (let (
    (provider tx-sender)
    (rx       (var-get amm-reserve-stx))
    (ry       (var-get amm-reserve-sbtc))
    (total-sh (var-get total-lp-shares))
  )
    (asserts! (not (var-get pool-paused)) ERR-POOL-PAUSED)
    (asserts! (> stx-amount u0)          ERR-ZERO-AMOUNT)
    (asserts! (> sbtc-amount u0)         ERR-ZERO-AMOUNT)

    ;; Compute LP shares to mint
    (let (
      (shares
        (if (is-eq total-sh u0)
          ;; Bootstrap: geometric mean as initial share supply
          (sqrti (* stx-amount sbtc-amount))
          ;; Subsequent: proportional to the smaller contribution ratio
          (let (
            (s-stx  (/ (* stx-amount  total-sh) rx))
            (s-sbtc (/ (* sbtc-amount total-sh) ry))
          )
            (if (<= s-stx s-sbtc) s-stx s-sbtc)
          )
        )
      )
    )
      (asserts! (>= shares min-shares) ERR-SLIPPAGE-EXCEEDED)

      ;; Pull STX into pool
      (try! (receive-stx stx-amount provider))

      ;; Update reserves
      (var-set amm-reserve-stx  (+ rx stx-amount))
      (var-set amm-reserve-sbtc (+ ry sbtc-amount))

      ;; Credit LP shares to provider
      (var-set total-lp-shares (+ total-sh shares))
      (let ((current-bal (get shares (get-lp-balance provider))))
        (map-set lp-balances
          { provider: provider }
          { shares: (+ current-bal shares) }
        )
      )

      (ok { shares-minted: shares })
    )
  )
)

;; Remove liquidity from the pool, receiving proportional STX and sBTC.
;; shares   - LP shares to burn
;; min-stx  - minimum STX expected (slippage guard)
;; min-sbtc - minimum sBTC expected (slippage guard)
(define-public (remove-liquidity
  (shares   uint)
  (min-stx  uint)
  (min-sbtc uint)
)
  (let (
    (provider tx-sender)
    (bal      (get shares (get-lp-balance provider)))
    (total-sh (var-get total-lp-shares))
    (rx       (var-get amm-reserve-stx))
    (ry       (var-get amm-reserve-sbtc))
  )
    (asserts! (>= bal shares) ERR-INSUFFICIENT-BALANCE)
    (asserts! (> shares u0)   ERR-ZERO-AMOUNT)

    (let (
      (stx-out  (/ (* shares rx) total-sh))
      (sbtc-out (/ (* shares ry) total-sh))
    )
      (asserts! (>= stx-out  min-stx)  ERR-SLIPPAGE-EXCEEDED)
      (asserts! (>= sbtc-out min-sbtc) ERR-SLIPPAGE-EXCEEDED)

      ;; Burn shares
      (map-set lp-balances { provider: provider } { shares: (- bal shares) })
      (var-set total-lp-shares (- total-sh shares))

      ;; Update reserves
      (var-set amm-reserve-stx  (- rx stx-out))
      (var-set amm-reserve-sbtc (- ry sbtc-out))

      ;; Return STX to provider
      (try! (send-stx stx-out provider))

      (ok { stx-out: stx-out, sbtc-out: sbtc-out })
    )
  )
)

;; Swap STX for sBTC using the constant-product formula.
;; stx-in       - amount of STX to sell
;; min-sbtc-out - minimum sBTC to accept (slippage guard)
(define-public (swap-stx-to-sbtc (stx-in uint) (min-sbtc-out uint))
  (let (
    (trader tx-sender)
    (rx     (var-get amm-reserve-stx))
    (ry     (var-get amm-reserve-sbtc))
  )
    (asserts! (not (var-get pool-paused)) ERR-POOL-PAUSED)
    (asserts! (> stx-in u0)              ERR-ZERO-AMOUNT)
    (asserts! (> rx u0)                  ERR-INSUFFICIENT-BALANCE)

    (let (
      (fee-amount (/ (* stx-in AMM-FEE-BPS) BPS))
      (stx-net    (- stx-in fee-amount))
      ;; constant-product: new_ry = k / (rx + dx_net); dy = ry - new_ry
      (k          (* rx ry))
      (new-rx     (+ rx stx-net))
      (new-ry     (/ k new-rx))
      (sbtc-out   (- ry new-ry))
    )
      (asserts! (>= sbtc-out min-sbtc-out) ERR-SLIPPAGE-EXCEEDED)

      (try! (receive-stx stx-in trader))

      ;; Half of the fee goes to the protocol treasury; the rest stays as LP profit
      (let ((proto-fee (/ fee-amount u2)))
        (var-set protocol-fee-stx (+ (var-get protocol-fee-stx) proto-fee))
        (var-set amm-reserve-stx  (+ rx (- stx-in proto-fee)))
        (var-set amm-reserve-sbtc new-ry)
      )

      (ok { sbtc-out: sbtc-out, fee-paid: fee-amount })
    )
  )
)

;; Swap sBTC for STX using the constant-product formula.
;; sbtc-in     - amount of sBTC to sell
;; min-stx-out - minimum STX to accept (slippage guard)
(define-public (swap-sbtc-to-stx (sbtc-in uint) (min-stx-out uint))
  (let (
    (trader tx-sender)
    (rx     (var-get amm-reserve-stx))
    (ry     (var-get amm-reserve-sbtc))
  )
    (asserts! (not (var-get pool-paused)) ERR-POOL-PAUSED)
    (asserts! (> sbtc-in u0)             ERR-ZERO-AMOUNT)
    (asserts! (> ry u0)                  ERR-INSUFFICIENT-BALANCE)

    (let (
      (fee-amount (/ (* sbtc-in AMM-FEE-BPS) BPS))
      (sbtc-net   (- sbtc-in fee-amount))
      (k          (* rx ry))
      (new-ry     (+ ry sbtc-net))
      (new-rx     (/ k new-ry))
      (stx-out    (- rx new-rx))
    )
      (asserts! (>= stx-out min-stx-out) ERR-SLIPPAGE-EXCEEDED)

      ;; Update reserves (sBTC fee stays in pool for LP benefit)
      (var-set amm-reserve-stx  new-rx)
      (var-set amm-reserve-sbtc (+ ry sbtc-net))

      ;; Deliver STX to trader
      (try! (send-stx stx-out trader))

      (ok { stx-out: stx-out, fee-paid: fee-amount })
    )
  )
)
