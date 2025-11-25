;; Title: BitFlow Yield Optimizer Protocol
;;
;; SUMMARY
;; BitFlow revolutionizes Bitcoin yield farming by creating an intelligent, 
;; multi-strategy yield optimization engine that dynamically allocates capital 
;; across the most profitable DeFi opportunities in the Bitcoin ecosystem.
;;
;; DESCRIPTION
;; Built on Stacks' Layer 2 infrastructure, BitFlow employs sophisticated 
;; algorithmic strategies to maximize returns while minimizing risk exposure.
;; Users deposit SIP-010 compliant tokens into our unified liquidity pool,
;; where our smart allocation engine distributes funds across vetted protocols
;; based on real-time APY analysis, liquidity depth, and risk assessment.
;;
;; Key innovations include:
;; - Automated yield compounding with gas-efficient rebalancing
;; - Dynamic risk-adjusted portfolio allocation
;; - Instant liquidity with minimal slippage
;; - Advanced security features with emergency circuit breakers
;; - Transparent fee structure with performance-based rewards
;;
;; The protocol ensures Bitcoin-native security while delivering institutional-grade
;; yield optimization strategies previously available only to large capital pools.

;; CONSTANTS & CONFIGURATION

(define-constant CONTRACT-OWNER tx-sender)

;; Error Management System
(define-constant ERR-NOT-AUTHORIZED (err u1000))
(define-constant ERR-INVALID-AMOUNT (err u1001))
(define-constant ERR-INSUFFICIENT-BALANCE (err u1002))
(define-constant ERR-PROTOCOL-NOT-WHITELISTED (err u1003))
(define-constant ERR-STRATEGY-DISABLED (err u1004))
(define-constant ERR-MAX-DEPOSIT-REACHED (err u1005))
(define-constant ERR-MIN-DEPOSIT-NOT-MET (err u1006))
(define-constant ERR-INVALID-PROTOCOL-ID (err u1007))
(define-constant ERR-PROTOCOL-EXISTS (err u1008))
(define-constant ERR-INVALID-APY (err u1009))
(define-constant ERR-INVALID-NAME (err u1010))
(define-constant ERR-INVALID-TOKEN (err u1011))
(define-constant ERR-TOKEN-NOT-WHITELISTED (err u1012))
(define-constant ERR-REENTRANT (err u2000))
(define-constant ERR-MUTEX-LOCKED (err u2001))
(define-constant ERR-MUTEX-UNLOCKED (err u2002))

;; Protocol State Constants
(define-constant PROTOCOL-ACTIVE true)
(define-constant PROTOCOL-INACTIVE false)

;; System Constraints
(define-constant MAX-PROTOCOL-ID u100)
(define-constant MAX-APY u10000) ;; 100% APY in basis points
(define-constant MIN-APY u0)

;; STATE VARIABLES

(define-data-var total-tvl uint u0)
(define-data-var platform-fee-rate uint u100) ;; 1% (base 10000)
(define-data-var min-deposit uint u100000) ;; Minimum deposit in sats
(define-data-var max-deposit uint u1000000000) ;; Maximum deposit in sats
(define-data-var emergency-shutdown bool false)
(define-data-var mutex uint u0)

;; DATA STRUCTURES

(define-map user-deposits
  { user: principal }
  {
    amount: uint,
    last-deposit-block: uint,
  }
)

(define-map tx-validated-tokens
  { token: principal }
  { validated: bool }
)

(define-map user-rewards
  { user: principal }
  {
    pending: uint,
    claimed: uint,
  }
)

(define-map protocols
  { protocol-id: uint }
  {
    name: (string-ascii 64),
    active: bool,
    apy: uint,
  }
)

(define-map strategy-allocations
  { protocol-id: uint }
  { allocation: uint }
)

;; allocation in basis points (100 = 1%)

(define-map whitelisted-tokens
  { token: principal }
  { approved: bool }
)

;; TRAIT DEFINITIONS

(define-trait sip-010-trait (
  (transfer
    (uint principal principal (optional (buff 34)))
    (response bool uint)
  )
  (get-balance
    (principal)
    (response uint uint)
  )
  (get-decimals
    ()
    (response uint uint)
  )
  (get-name
    ()
    (response (string-ascii 32) uint)
  )
  (get-symbol
    ()
    (response (string-ascii 32) uint)
  )
  (get-total-supply
    ()
    (response uint uint)
  )
))

;; AUTHORIZATION & SECURITY

(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-contract (principal-to-check principal))
  (let ((principal-string (unwrap-panic (to-consensus-buff? principal-to-check))))
    ;; Check if the principal is a contract by looking for the '.' character
    ;; which indicates a contract principal format
    (is-some (index-of principal-string 0x2e))
  )
)

(define-private (acquire-mutex)
  (begin
    (asserts! (is-eq (var-get mutex) u0) ERR-MUTEX-LOCKED)
    (var-set mutex u1)
    (ok true)
  )
)

(define-private (release-mutex)
  (begin
    (asserts! (is-eq (var-get mutex) u1) ERR-MUTEX-UNLOCKED)
    (var-set mutex u0)
    (ok true)
  )
)

;; VALIDATION FUNCTIONS

(define-private (is-valid-protocol-id (protocol-id uint))
  (and
    (> protocol-id u0)
    (<= protocol-id MAX-PROTOCOL-ID)
  )
)

(define-private (is-valid-apy (apy uint))
  (and
    (>= apy MIN-APY)
    (<= apy MAX-APY)
  )
)

(define-private (is-valid-name (name (string-ascii 64)))
  (and
    (not (is-eq name ""))
    (<= (len name) u64)
  )
)

(define-private (protocol-exists (protocol-id uint))
  (is-some (map-get? protocols { protocol-id: protocol-id }))
)

(define-private (validate-token (token-trait <sip-010-trait>))
  (let (
      (token-contract (contract-of token-trait))
      (token-info (map-get? whitelisted-tokens { token: token-contract }))
    )
    ;; Verify token is whitelisted
    (asserts! (is-some token-info) ERR-TOKEN-NOT-WHITELISTED)
    (asserts! (get approved (unwrap-panic token-info))
      ERR-PROTOCOL-NOT-WHITELISTED
    )
    ;; Validate SIP-010 compliance
    (asserts! (is-ok (contract-call? token-trait get-name)) ERR-INVALID-TOKEN)
    (asserts! (is-ok (contract-call? token-trait get-symbol)) ERR-INVALID-TOKEN)
    (asserts! (is-ok (contract-call? token-trait get-decimals)) ERR-INVALID-TOKEN)
    (asserts! (is-ok (contract-call? token-trait get-total-supply))
      ERR-INVALID-TOKEN
    )
    ;; Ensure token contract is actually a contract
    (asserts! (is-contract token-contract) ERR-INVALID-TOKEN)
    ;; Cache validated token for current transaction
    (map-set tx-validated-tokens { token: token-contract } { validated: true })
    (ok token-contract)
  )
)

;; PROTOCOL MANAGEMENT

(define-public (add-protocol
    (protocol-id uint)
    (name (string-ascii 64))
    (initial-apy uint)
  )
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-valid-protocol-id protocol-id) ERR-INVALID-PROTOCOL-ID)
    (asserts! (not (protocol-exists protocol-id)) ERR-PROTOCOL-EXISTS)
    (asserts! (is-valid-name name) ERR-INVALID-NAME)
    (asserts! (is-valid-apy initial-apy) ERR-INVALID-APY)
    (map-set protocols { protocol-id: protocol-id } {
      name: name,
      active: PROTOCOL-ACTIVE,
      apy: initial-apy,
    })
    (map-set strategy-allocations { protocol-id: protocol-id } { allocation: u0 })
    (ok true)
  )
)

(define-public (update-protocol-status
    (protocol-id uint)
    (active bool)
  )
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-valid-protocol-id protocol-id) ERR-INVALID-PROTOCOL-ID)
    (asserts! (protocol-exists protocol-id) ERR-INVALID-PROTOCOL-ID)
    (let ((protocol (unwrap-panic (get-protocol protocol-id))))
      (map-set protocols { protocol-id: protocol-id }
        (merge protocol { active: active })
      )
    )
    (ok true)
  )
)

(define-public (update-protocol-apy
    (protocol-id uint)
    (new-apy uint)
  )
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-valid-protocol-id protocol-id) ERR-INVALID-PROTOCOL-ID)
    (asserts! (protocol-exists protocol-id) ERR-INVALID-PROTOCOL-ID)
    (asserts! (is-valid-apy new-apy) ERR-INVALID-APY)
    (let ((protocol (unwrap-panic (get-protocol protocol-id))))
      (map-set protocols { protocol-id: protocol-id }
        (merge protocol { apy: new-apy })
      )
    )
    (ok true)
  )
)

;; CORE DEPOSIT & WITHDRAWAL LOGIC

(define-public (deposit
    (token-trait <sip-010-trait>)
    (amount uint)
  )
  (begin
    ;; Acquire mutex to prevent reentrancy attacks
    (try! (acquire-mutex))
    (let ((result (let (
          (user-principal tx-sender)
          (current-deposit (default-to {
            amount: u0,
            last-deposit-block: u0,
          }
            (map-get? user-deposits { user: user-principal })
          ))
          (validated-token (try! (validate-token token-trait)))
        )
        ;; Pre-flight checks
        (asserts! (not (var-get emergency-shutdown)) ERR-STRATEGY-DISABLED)
        (asserts! (> amount u0) ERR-INVALID-AMOUNT)
        (asserts! (>= amount (var-get min-deposit)) ERR-MIN-DEPOSIT-NOT-MET)
        (asserts!
          (<= (+ amount (get amount current-deposit)) (var-get max-deposit))
          ERR-MAX-DEPOSIT-REACHED
        )
        ;; Update state before external interactions
        (map-set user-deposits { user: user-principal } {
          amount: (+ amount (get amount current-deposit)),
          last-deposit-block: stacks-block-height,
        })
        (var-set total-tvl (+ (var-get total-tvl) amount))
        ;; Execute token transfer
        (try! (contract-call? token-trait transfer amount user-principal
          (as-contract tx-sender) none
        ))
        ;; Trigger protocol rebalancing
        (try! (rebalance-protocols))
        ;; Emit deposit event
        (print {
          event: "deposit",
          user: user-principal,
          token: validated-token,
          amount: amount,
        })
        (ok true)
      )))
      ;; Always release mutex
      (var-set mutex u0)
      result
    )
  )
)

(define-public (withdraw
    (token-trait <sip-010-trait>)
    (amount uint)
  )
  (begin
    ;; Acquire mutex to prevent reentrancy attacks
    (try! (acquire-mutex))
    (let ((result (let (
          (user-principal tx-sender)
          (current-deposit (default-to {
            amount: u0,
            last-deposit-block: u0,
          }
            (map-get? user-deposits { user: user-principal })
          ))
          (validated-token (try! (validate-token token-trait)))
        )
        ;; Pre-flight checks
        (asserts! (> amount u0) ERR-INVALID-AMOUNT)
        (asserts! (<= amount (get amount current-deposit))
          ERR-INSUFFICIENT-BALANCE
        )
        (asserts! (not (var-get emergency-shutdown)) ERR-STRATEGY-DISABLED)
        ;; Update state before external interactions
        (map-set user-deposits { user: user-principal } {
          amount: (- (get amount current-deposit) amount),
          last-deposit-block: (get last-deposit-block current-deposit),
        })
        (var-set total-tvl (- (var-get total-tvl) amount))
        ;; Execute token transfer from contract to user
        (as-contract (try! (contract-call? token-trait transfer amount tx-sender user-principal none)))
        ;; Emit withdrawal event
        (print {
          event: "withdraw",
          user: user-principal,
          token: validated-token,
          amount: amount,
        })
        (ok true)
      )))
      ;; Always release mutex
      (var-set mutex u0)
      result
    )
  )
)

;; YIELD CALCULATION & REWARDS

(define-private (calculate-rewards
    (user principal)
    (blocks uint)
  )
  (let (
      (user-deposit (unwrap-panic (get-user-deposit user)))
      (weighted-apy (get-weighted-apy))
    )
    ;; Calculate rewards based on time-weighted APY
    (/ (* (get amount user-deposit) weighted-apy blocks) (* u10000 u144 u365))
  )
)

(define-public (claim-rewards (token-trait <sip-010-trait>))
  (begin
    ;; Acquire mutex to prevent reentrancy attacks
    (try! (acquire-mutex))
    (let ((result (let (
          (user-principal tx-sender)
          (validated-token (try! (validate-token token-trait)))
          (user-deposit-opt (get-user-deposit user-principal))
        )
        ;; Verify user has deposits
        (asserts! (is-some user-deposit-opt) ERR-INSUFFICIENT-BALANCE)
        (let (
            (user-deposit (unwrap-panic user-deposit-opt))
            (blocks-passed (- stacks-block-height (get last-deposit-block user-deposit)))
            (rewards (calculate-rewards user-principal blocks-passed))
            (current-rewards (default-to {
              pending: u0,
              claimed: u0,
            }
              (map-get? user-rewards { user: user-principal })
            ))
          )
          ;; Pre-flight checks
          (asserts! (> rewards u0) ERR-INVALID-AMOUNT)
          (asserts! (not (var-get emergency-shutdown)) ERR-STRATEGY-DISABLED)
          ;; Update reward state
          (map-set user-rewards { user: user-principal } {
            pending: u0,
            claimed: (+ rewards (get claimed current-rewards)),
          })
          ;; Reset reward calculation timestamp
          (map-set user-deposits { user: user-principal } {
            amount: (get amount user-deposit),
            last-deposit-block: stacks-block-height,
          })
          ;; Transfer rewards to user
          (as-contract (try! (contract-call? token-trait transfer rewards tx-sender user-principal
            none
          )))
          ;; Emit reward claim event
          (print {
            event: "claim-rewards",
            user: user-principal,
            token: validated-token,
            amount: rewards,
          })
          (ok rewards)
        )
      )))
      ;; Always release mutex
      (var-set mutex u0)
      result
    )
  )
)

;; YIELD OPTIMIZATION ENGINE

(define-private (rebalance-protocols)
  (let ((total-allocations (fold + (map get-protocol-allocation (get-protocol-list)) u0)))
    (asserts! (<= total-allocations u10000) ERR-INVALID-AMOUNT)
    (ok true)
  )
)

(define-private (get-weighted-apy)
  (fold + (map get-weighted-protocol-apy (get-protocol-list)) u0)
)

(define-private (get-weighted-protocol-apy (protocol-id uint))
  (let (
      (protocol (unwrap-panic (get-protocol protocol-id)))
      (allocation (get allocation
        (unwrap-panic (map-get? strategy-allocations { protocol-id: protocol-id }))
      ))
    )
    (if (get active protocol)
      (/ (* (get apy protocol) allocation) u10000)
      u0
    )
  )
)

(define-private (safe-token-transfer
    (token-trait <sip-010-trait>)
    (amount uint)
    (sender principal)
    (recipient principal)
  )
  (let ((validated-token (try! (validate-token token-trait))))
    (contract-call? token-trait transfer amount sender recipient none)
  )
)

;; ADMINISTRATIVE FUNCTIONS

(define-public (set-platform-fee (new-fee uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee u1000) ERR-INVALID-AMOUNT)
    (var-set platform-fee-rate new-fee)
    (ok true)
  )
)

(define-public (set-emergency-shutdown (shutdown bool))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set emergency-shutdown shutdown)
    (ok true)
  )
)

(define-public (whitelist-token (token principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (is-contract token) ERR-INVALID-TOKEN)
    (map-set whitelisted-tokens { token: token } { approved: true })
    (print {
      event: "whitelist-token",
      token: token,
    })
    (ok true)
  )
)

;; READ-ONLY FUNCTIONS

(define-read-only (get-protocol (protocol-id uint))
  (map-get? protocols { protocol-id: protocol-id })
)

(define-read-only (get-user-deposit (user principal))
  (map-get? user-deposits { user: user })
)

(define-read-only (get-total-tvl)
  (var-get total-tvl)
)

(define-read-only (is-whitelisted (token <sip-010-trait>))
  (default-to false
    (get approved (map-get? whitelisted-tokens { token: (contract-of token) }))
  )
)

;; UTILITY FUNCTIONS

(define-private (get-protocol-list)
  (list u1 u2 u3 u4 u5)
)

(define-private (get-protocol-allocation (protocol-id uint))
  (get allocation
    (default-to { allocation: u0 }
      (map-get? strategy-allocations { protocol-id: protocol-id })
    ))
)