# Fire Protocol Security Audit Report

**Project**: Fire Protocol — Token Launch Platform on Uniswap V3  
**Date**: 2026-05-11  
**Version**: Source code snapshot (no tagged release)  
**Solidity Version**: ^0.8.24  
**Files Analyzed**: 7 (FireRegistry.sol, FireLaunch.sol, FireToken.sol, FireGraduator.sol, FuelVault.sol, FireStream.sol, PositionLib.sol)  
**Total Lines of Code**: ~3,321  
**Methodology**: Deep context building, entry point analysis, Trail of Bits guidelines assessment, Semgrep static analysis, variant analysis, false positive verification  

---

## Executive Summary

Fire Protocol is a token launch platform built on Uniswap V3 that enables permissionless token creation with bonding curve mechanics, skim-based fuel credits, and graduation into perpetual fee-streaming NFTs.

The audit identified **9 confirmed findings**: 1 medium-severity DoS vector, 3 medium-severity governance centralization risks, 1 low-medium retroactive parameter change, 1 low-severity integer truncation, 2 low-severity front-running risks, and 4 low-severity missing event emissions. An additional 6 initial findings were verified as false positives and debunked.

**No critical or high-severity fund-loss vulnerabilities were identified.** The primary risks are governance centralization (single owner controls all parameters retroactively) and a DoS vector in the FuelVault credit bucket system.

### Key Strengths

- Comprehensive NatSpec documentation with architecture diagrams
- Well-structured contract decomposition with clear responsibilities
- Atomic state transitions (graduation across 4 contracts in single tx)
- Correct use of ReentrancyGuard on state-changing functions
- Balance checks in FuelVault preventing phantom credit creation
- One-time-set pattern for graduator addresses (prevents post-deployment hijacking)

### Key Concerns

- Single owner (EOA or multi-sig) can retroactively redirect all post-graduation fees
- uint128 bucket fields can overflow with accumulated gifts, causing DoS
- 5 security-critical state changes emit no events (unmonitorable off-chain)
- Interface files are missing from the repository (codebase cannot compile as-is)
- No test suite exists

---

## Finding Summary

| ID | Severity | Category | Title | Contract |
|----|----------|----------|-------|----------|
| F-01 | Medium | DoS | CreatorBucket uint128 overflow causes gift DoS | FuelVault |
| F-02 | Medium | Governance | Owner can redirect 100% of post-graduation fees from creators | FireStream |
| F-03 | Medium | Governance | Live treasury/integrator reads enable fee redirection | FireGraduator |
| F-04 | Low-Medium | Governance | Retroactive fuelVestedBps change affects existing credits | FuelVault |
| F-05 | Low | Integer | int24 truncation in PositionLib for extreme tick ranges | PositionLib |
| F-06 | Low | Governance | burnCountdownDuration front-running at graduation | FuelVault |
| F-07 | Low | Governance | gracePeriodDuration front-running at graduation | FireGraduator |
| F-08 | Low | Auditability | Missing events on 5 security-critical state changes | Multiple |
| F-09 | Low | Integer | PositionLib casting chain lacks bounds validation | PositionLib |

---

## Detailed Findings

### F-01: CreatorBucket uint128 Overflow Causes Gift DoS

**Severity**: Medium  
**Contract**: FuelVault.sol  
**Location**: Lines 316, 323, 324  
**Type**: Denial of Service  
**Status**: Confirmed (verified — Solidity 0.8.x reverts, does not silently wrap)

**Description**

The `CreatorBucket` struct uses `uint128` for `liquid` and `vested` fields. When a creator receives multiple gifts, the accumulated amounts can overflow `type(uint128).max` (~3.4 × 10^38). In Solidity 0.8.x, arithmetic on storage types reverts on overflow, so this does **not** cause silent corruption — instead, it causes all future gifts to that creator to **revert permanently**.

```solidity
// Line 316 — post-graduation gift
bucket.liquid += uint128(amount);    // reverts if bucket.liquid + amount > uint128.max

// Lines 323-324 — pre-graduation gift
bucket.liquid += uint128(liquidAmount);  // reverts if overflow
bucket.vested += uint128(vestedAmount);  // reverts if overflow
```

**Impact**: A creator who receives a large volume of gifts (or gifts in a token with a very high total supply) will have their bucket overflow, causing all subsequent `gift()` calls targeting that creator to revert. The creator's credits become permanently stuck — they cannot receive new gifts, and existing credits in their bucket cannot be withdrawn because `withdraw()` would also attempt to transfer the full `liquidAmount`.

**Exploitability**: Requires a token with total supply near `type(uint128).max` or a creator receiving extremely many small gifts that accumulate. Not easily exploitable by an attacker for tokens with normal supply ranges, but is a realistic DoS vector for popular tokens.

**Recommendation**: Use `uint256` for `liquid` and `vested` fields in `CreatorBucket`, or add overflow checks before the cast:

```solidity
require(bucket.liquid + liquidAmount <= type(uint128).max, "BucketOverflow");
bucket.liquid += uint128(liquidAmount);
```

---

### F-02: Owner Can Redirect 100% of Post-Graduation Fees from Creators

**Severity**: Medium  
**Contract**: FireStream.sol  
**Location**: Lines 262-268  
**Type**: Governance / Trust  
**Status**: Confirmed

**Description**

`FireStream._collectAndDistributeFees()` reads `streamingRecipients` and `totalBps` from the registry **live at claim time**. When `totalBps == 10000`, the creator receives zero fees:

```solidity
// Line 262-266
uint16 totalBps = registry.getStreamingRecipientsTotalBps();
bool creatorGetsShare = totalBps < 10000;  // false when totalBps == 10000
```

The owner can call `setStreamingRecipients()` at any time to set `totalBps = 10000`, which **retroactively** cuts off all creators from receiving any fees from their graduated tokens. The only mitigation is `lockStreamingRecipients()`, which is irreversible and must be proactively called.

**Impact**: Complete redirection of post-graduation fee income from creators to protocol-defined recipients. Affects all graduated tokens simultaneously.

**Threat Model**: If the owner is a single EOA, this is a high-severity trust issue. If the owner is a time-locked multi-sig, the risk is reduced.

**Recommendation**: 
1. Add a timelock (e.g., 7 days, matching the migration timelock) to `setStreamingRecipients()` changes.
2. Consider snapshooting `streamingRecipients` at graduation time for each token, so changes only affect future graduates.

---

### F-03: Live Treasury/Integrator Reads Enable Fee Redirection

**Severity**: Medium  
**Contract**: FireGraduator.sol  
**Location**: Lines 579-580  
**Type**: Governance / Trust  
**Status**: Confirmed

**Description**

`FireGraduator._distributeFees()` reads `treasury` and `integrator` addresses from the registry **live at distribution time**:

```solidity
// Lines 579-580
address treasury = registry.treasury();
address integrator = registry.integrator();
```

The owner can change these addresses at any time, redirecting all accumulated fees. Unlike `graduationFeeBps` (which is snapshotted at launch time), the fee recipients are not snapshotted.

**Impact**: Owner can redirect graduation fees and pre-graduation fee collections to any address at any time.

**Recommendation**: Snapshot `treasury` and `integrator` addresses at launch time (similar to how `graduationFeeBps` is snapshotted), or add a timelock to address changes.

---

### F-04: Retroactive fuelVestedBps Change Affects Existing Credits

**Severity**: Low-Medium  
**Contract**: FuelVault.sol  
**Location**: Line 319  
**Type**: Governance / Logic  
**Status**: Confirmed

**Description**

`FuelVault._gift()` reads `fuelVestedBps` from the registry **live at gift time**:

```solidity
// Line 319
uint256 vestedBps = registry.fuelVestedBps();
```

The owner can change `fuelVestedBps` between gifts, altering the liquid/vested split for credits that were already deposited but not yet gifted. If set to 10000, all future gifts would be fully vested (illiquid until graduation).

**Impact**: Owner can retroactively change the liquidity profile of creator credits. Vested credits unlock at graduation, so this does not cause permanent fund loss — only temporary illiquidity.

**Recommendation**: Consider snapshotting `fuelVestedBps` at token launch time, similar to `graduationFeeBps`.

---

### F-05: int24 Truncation in PositionLib for Extreme Tick Ranges

**Severity**: Low  
**Contract**: PositionLib.sol  
**Location**: Lines 81, 84  
**Type**: Integer Safety  
**Status**: Confirmed

**Description**

`calculatePositionTicks()` computes `startingTick` using a chain of integer casts:

```solidity
// Line 81
startingTick = closeTick + int24(int256((index * uint256(int256(spread))) / numPositions));

// Line 84
startingTick = closeTick - int24(int256((index * uint256(int256(spread))) / numPositions));
```

When `spread` exceeds approximately 855,000 ticks, the intermediate value can exceed `int24.max` (8,388,607), causing the `int24` cast to silently truncate. This would produce an invalid or misaligned starting tick.

**Impact**: In practice, bonding curves typically span thousands of ticks, not millions. The maximum tick range for standard fee tiers (0.3% = tickSpacing 60, 1% = tickSpacing 200) is well within safe bounds. However, the code does not validate this.

**Recommendation**: Add a bounds check after the `int24` cast:

```solidity
startingTick = alignTick(startingTick, tickSpacing, isToken0);
require(startingTick >= TickMath.MIN_TICK && startingTick <= TickMath.MAX_TICK, "InvalidTick");
```

---

### F-06: burnCountdownDuration Front-Running at Graduation

**Severity**: Low  
**Contract**: FuelVault.sol  
**Location**: Line 368  
**Type**: Governance / TOCTOU  
**Status**: Confirmed

**Description**

`FuelVault.onGraduated()` reads `burnCountdownDuration` from the registry **live at graduation time**:

```solidity
// Line 368
burnTime[token] = block.timestamp + registry.burnCountdownDuration();
```

The owner can front-run the graduation transaction to change the countdown duration (1-90 days), affecting how long creators have to withdraw their credits before unclaimed credits are burned.

**Impact**: Limited — the countdown range is bounded (1-90 days), and the value is only read once at graduation. Creators are not guaranteed any specific countdown duration.

**Recommendation**: Consider snapshotting `burnCountdownDuration` at launch time or adding a timelock to parameter changes.

---

### F-07: gracePeriodDuration Front-Running at Graduation

**Severity**: Low  
**Contract**: FireGraduator.sol  
**Location**: Line 447  
**Type**: Governance / TOCTOU  
**Status**: Confirmed

**Description**

`FireGraduator.graduate()` reads `gracePeriodDuration` from the registry **live at graduation time**:

```solidity
// Line 447
if (block.timestamp < state.graduationConditionMetAt + registry.gracePeriodDuration()) {
```

The owner can front-run the graduation transaction to extend the grace period (up to 7 days maximum), delaying permissionless graduation.

**Impact**: Limited — the guardian can bypass the grace period entirely and graduate immediately. Only affects non-guardian callers.

**Recommendation**: Consider snapshooting `gracePeriodDuration` when `recordGraduationCondition` is called, similar to how `graduationConditionMetAt` is snapshotted.

---

### F-08: Missing Events on Security-Critical State Changes

**Severity**: Low  
**Contracts**: FireToken.sol, FuelVault.sol, FireStream.sol  
**Locations**: Lines listed below  
**Type**: Auditability  
**Status**: Confirmed

**Description**

Five security-critical state-changing functions emit no events, making them invisible to off-chain monitoring:

| Function | Contract:Line | Impact |
|----------|--------------|--------|
| `setPool(address)` | FireToken.sol:203 | Enables/disables skim hook — critical for token lifecycle |
| `setBypass(bool)` | FireToken.sol:303 | Temporarily disables skim during fee collection — security-sensitive toggle |
| `setGraduator(address)` | FuelVault.sol:188 | One-time grant of graduation notification power |
| `setGraduator(address)` | FireStream.sol:166 | One-time grant of NFT registration power |

All other `set*` functions in the protocol emit events. These four are the exception.

**Impact**: Off-chain monitors (indexers, dashboards, alerting systems) cannot detect when these critical state changes occur. For example, if `setBypass(true)` is called and never reset, the skim hook would be permanently disabled without any on-chain record.

**Recommendation**: Add events to all four functions:

```solidity
event PoolSet(address indexed token, address pool);
event BypassSet(address indexed token, bool enabled);
event GraduatorSet(address indexed graduator);  // Missing in FuelVault and FireStream
```

---

### F-09: PositionLib Casting Chain Lacks Bounds Validation

**Severity**: Low  
**Contract**: PositionLib.sol  
**Location**: Lines 81, 84  
**Type**: Integer Safety  
**Status**: Confirmed

**Description**

The calculation chain `int24(int256((index * uint256(int256(spread))) / numPositions))` involves multiple type conversions: `int24` → `int256` → `uint256` → arithmetic → `int256` → `int24`. While each individual step is safe for normal tick ranges, the final `int24` cast is unchecked.

Additionally, `uint256(int256(spread))` is only valid when `spread > 0`. The code ensures this via the conditional `spread = farTick > closeTick ? farTick - closeTick : closeTick - farTick`, but there is no explicit `require(spread > 0)` guard.

**Impact**: For typical bonding curve parameters, this is safe. For extreme parameters (very wide tick ranges with many positions), the `int24` cast could truncate. This is the same root cause as F-05 but focuses on the casting chain rather than the final truncation.

**Recommendation**: Add explicit bounds validation:

```solidity
require(spread > 0, "InvalidSpread");
require(startingTick >= TickMath.MIN_TICK && startingTick <= TickMath.MAX_TICK, "InvalidTick");
```

---

## False Positives (Debunked)

| ID | Claim | Why False Positive |
|----|-------|-------------------|
| FP-01 | FuelVault.deposit() has no access control — anyone can deposit | Balance check (`balanceOf >= totalCredits + amount`) prevents phantom credits. EVM atomicity prevents front-running `ignite()` (safeTransfer + deposit are atomic). Depositing just creates legitimately-backed credits. |
| FP-02 | FireToken._update() skim hook reentrancy via FuelVault.deposit() | FuelVault.deposit() makes no external calls and has no callbacks. No viable reentrancy path exists. The `graduated`/`bypass` guards provide defense-in-depth. |
| FP-03 | uint128 accumulation silently wraps | Solidity 0.8.x **reverts** on uint128 overflow, it does not silently wrap. The real issue is DoS (F-01), not silent corruption. |
| FP-04 | FuelVault.depositFrom() missing whenNotPaused | By design. Code comments explicitly state that `deposit` and `onGraduated` remain functional during pause to avoid breaking trades/graduation. Consistent with `deposit()` also lacking `whenNotPaused`. |
| FP-05 | Negative tick rounding in alignTick() | The rounding behavior is correct for the protocol's semantics. `roundDown=true` rounds toward MIN_TICK, `roundDown=false` rounds toward MAX_TICK. Both branches correctly implement this for positive and negative ticks. |
| FP-06 | CreatorBucket uint128 silent wrap | Same as FP-03. Solidity 0.8.x reverts on overflow for storage types. Not a silent wrap. |

---

## Additional Observations (Non-Finding)

These are architectural observations that do not constitute vulnerabilities but are worth documenting:

### A-01: Centralized Governance Model

All contracts use `registry.owner()` for administrative functions. A single address controls:
- All fee recipients (treasury, integrator, streaming recipients)
- All duration parameters (burn countdown, grace period, force graduation delay)
- All protocol parameters (skim %, vesting %, positions, etc.)
- Pause/unpause on FireLaunch, FireGraduator, and FuelVault
- NFT migration (with 7-day timelock)
- Graduator addresses (one-time set)

**Recommendation**: Consider a timelock contract for parameter changes and multi-sig for critical operations.

### A-02: No Proxy/Upgrade Pattern

All contracts are deployed as immutable implementations. The only "upgrade" mechanism is the live-reading registry pattern and NFT migration in FireStream (7-day timelock). This is a security strength (no storage collision risks, no delegatecall) but means any bugs require full redeployment.

### A-03: FireStream Accepts All ERC721 Tokens

`onERC721Received()` at FireStream.sol:177 accepts any ERC721 token without validation. No accounting is created for spurious tokens, and there is no admin function to rescue them. This is a minor cleanup issue, not a security risk.

### A-04: Missing Build Configuration and Tests

The codebase lacks:
- `foundry.toml` or `hardhat.config.*` — cannot compile as-is
- `src/interfaces/` directory — 6 interface files referenced but absent
- Test suite — zero test files exist
- Deployment scripts — none present

**Recommendation**: Add foundry.toml, interface files, comprehensive test suite, and deployment scripts before mainnet deployment.

---

## Audit Methodology

| Phase | Description |
|-------|-------------|
| **Phase 1: Initial Orientation** | Module mapping, actor identification, storage variable mapping, entrypoint identification across all 7 contracts |
| **Phase 2: Ultra-Granular Function Analysis** | Line-by-line analysis of all non-trivial functions with First Principles, 5 Whys, and 5 Hows for each |
| **Phase 3: Global System Understanding** | State/invariant reconstruction, workflow reconstruction, trust boundary mapping, complexity & fragility clustering |
| **Entry Point Analysis** | Systematic identification of all 35 state-changing entry points, classified by access level (public, role-restricted, contract-only) |
| **Trail of Bits Guidelines Assessment** | 11-category assessment covering documentation, architecture, implementation, dependencies, and testing |
| **Semgrep Static Analysis** | 4 rulesets (p/smart-contracts, p/owasp-top-ten, p/default, trailofbits/solidity) — 0 security findings, 54 performance/best-practice |
| **Variant Analysis** | 7 vulnerability patterns searched across codebase, yielding 14 initial variants |
| **False Positive Verification** | Full data-flow tracing and devil's advocate review of all 15 initial findings, resulting in 9 confirmed + 6 debunked |

---

## Appendix: Codebase Overview

### Contract Architecture

```
FireRegistry ──────────────────────────────────────────────────
    │ owner, guardian, treasury, integrator, all params       │
    │ (read LIVE by all other contracts)                      │
    └───┬──────┬──────┬──────┬──────────────────────────────┘
        │      │      │      │
  ┌─────▼┐ ┌──▼───┐ ┌▼────┐ ┌▼────────┐
  │Fire  │ │Fuel  │ │Fire │ │Fire     │
  │Launch│ │Vault │ │Stream│ │Graduator│
  │      │ │      │ │      │ │         │
  │ignite│ │deposit│ │claim │ │graduate │
  │record│ │gift  │ │Fees  │ │claimFees│
  └──┬───┘ │withdraw│migrate│ └──┬──┬───┘
     │     │burn  │ │     │    │  │
 ┌───▼──┐  └──┬───┘ └────┘    │  │
 │Fire  │     │                 │  │
 │Token │◄────┼─────────────────┼──┘
 │      │     │                 │
 │skim()│     │              setGraduated
 │vest()│     │              setBypass
 └──────┘     │
         ┌─────┘
         │
    ┌────▼────────────────────────┐
    │   Uniswap V3 Pool            │
    │ (bonding curve + tail pos.)  │
    └───────────────────────────────┘
```

### Key Invariants (Verified)

| # | Invariant | Status |
|---|-----------|--------|
| I1 | Supply conservation: `creatorAllocation + tokensToSell + tailTokens == totalSupply` | Verified (computed as residual) |
| I2 | Creator allocation: `creatorToVault + creatorToVesting == creatorAllocation` | Verified (remainder-based) |
| I3 | Fee distribution: `fireFees + integratorFees == totalFees` | Verified (remainder-based) |
| I4 | FuelVault solvency: `balanceOf(vault) >= totalCredits` | Verified (deposit balance check) |
| I5 | Gift conservation: credits deducted == bucket amounts added | Verified |
| I6 | Graduation atomicity: all 3 `graduated` flags set in single tx | Verified (EVM atomicity) |

### Snapshotted vs Live Registry Parameters

| Parameter | Mode | Risk |
|-----------|------|------|
| `graduationFeeBps` | **SNAPSHOTTED** at launch | Low |
| `creatorGiftBalanceCaptureBps` | **SNAPSHOTTED** at launch | Low |
| `fuelVestedBps` | LIVE | **F-04** |
| `burnCountdownDuration` | LIVE (read once at graduation) | **F-06** |
| `gracePeriodDuration` | LIVE (read at graduation) | **F-07** |
| `streamingRecipients` | LIVE (read at each claim) | **F-02** |
| `treasury` / `integrator` | LIVE (read at each distribution) | **F-03** |
| `guardian` | LIVE | Governance risk |
| `minGiftAmount` | LIVE | Low |

---

*End of Audit Report*