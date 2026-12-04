# CurveGaugeLister — no-bounty interface

This reference describes the current no-bounty V3 candidate (fee-gated listing with twelve-week expiry, validator-led root/vault admission and fixed type-0 policy). The complete normative ABI manifest, the fresh-compiler ABI/method-identifier comparisons under both profiles and the layout receipts are held by the project owner inside the candidate-bound release evidence package and producible on demand; a disagreement between the contract and that manifest blocks release, and neither this prose nor a matching function count silently overrides the contract.

## Constructor and tuples

Nonpayable constructor, in exact order:

`(address owner_,address crvUSD_,address controller_,address feeDistributor_,PlatformConfig platforms_,address trustedGaugeValidator_)`

- `PlatformConfig`: `(address votium,address voteMarket,uint16 votiumBps)`.
- `Listing`: `(address payer,int128 gaugeType,uint256 listedAt,uint256 listingEpoch,uint256 expiryAt,Status status,uint8 epochsReleased,uint256 deposited,uint256 remaining,uint256 released,uint256 confiscated,address votium,address voteMarket,uint16 votiumBps)`.

There is no admission-configuration tuple, no registry dependency and no caller-supplied pool/LP/index/handler/class metadata anywhere in the core surface.

`status`: Unlisted=0, Active=1, Exhausted=2, Confiscated=3, DaoExempt=4, Expired=5. Unknown `getListing` returns the all-zero Unlisted tuple without external reads. `confiscated` is the entire amount sent to the fixed FeeDistributor, not a gross split allocation; both forfeiture terminals (`Confiscated`, `Expired`) have zero remaining liability and differ only in the authorized trigger/event. The gauge is the mapping key; no separate listing-ID API exists.

Per-record field semantics (binding):

- **Paid**: `payer` is the actual caller (including an owner-paid call); `listedAt` is the actual admission `block.timestamp`; `listingEpoch = floorWeek(listedAt)`; `expiryAt = listedAt + EXPIRY` (12 weeks = 7,257,600 seconds); `gaugeType = 0`; `deposited = FEE`. These admission facts never change after admission. `released` is the derived `QUARTER × epochsReleased`: both `released` and `epochsReleased` advance only on successful funding, and never otherwise. `remaining` is `FEE − released` only while Active — even if already time-expired but not yet successfully settled; `confiscated` is `FEE − released` only in Confiscated or Expired, otherwise zero. No transfer or accounting success is inferred merely from the clock. Exhausted means four successfully funded quarters; Expired means a successfully accounted expiry transfer, not just reaching a date.
- **DAO-free**: `payer = 0`, `gaugeType = 0`, `listedAt` is the admission timestamp, `listingEpoch = floorWeek(listedAt)`, `expiryAt = 0`, status DaoExempt, and every monetary/counter/platform field zero. It does not expire and never acquires liability.

Chain 1 is checked first. The owner must be nonzero; the token/controller/FD/validator must have code; crvUSD decimals must decode exactly 18 (otherwise `BadTokenDecimals()`); FD `token()==crvUSD` and not-killed checks plus platform validation apply. The core starts paused. Validator and positive-share adapters need not accept a candidate or be bound during construction; paid readiness is enforced at admission. The sixth argument is the validator, with no reserved extra argument and no fee pull or approval in construction.

## Complete callable core surface (30)

Nonpayable mutators (9):

- `listGauge(address gauge)` -> `()` — paid admission by gauge address; validator-led proof; atomic fee pull and `add_gauge(gauge, 0, 0)` with the same-transaction typed-membership postcheck.
- `listGaugeNoEscrow(address gauge,uint256 initialWeight)` -> `()` — owner-only, type 0 at the supplied weight, no fee/escrow/validator/platform reads; allowed while paused.
- `checkpoint(address gauge)` -> `(uint256 releasedNow,uint256 confiscatedNow)`
- `confiscate(address gauge)` -> `(uint256 amount)`
- `checkpointFees()` -> `(bool checkpointed)`
- `setPaused(bool paused_)` -> `()`
- `setPlatformConfig((address votium,address voteMarket,uint16 votiumBps) config)` -> `()`
- `transferOwnership(address newOwner)` -> `()`
- `acceptOwnership()` -> `()`

Both `checkpoint` and `confiscate` are callable by any address, including a non-ETH-receiving contract, with no payer/owner/keeper requirement and no reward to the caller. Their return values are total amounts under the respective settlement: `checkpoint`'s second return and `confiscate`'s single return are the total forfeited-to-FD amount under **either** trigger (observed pre-expiry kill or deadline expiry), not a kill-only figure. Terminal or non-Active records return zero without releasing anything; unknown gauges revert.

Views and getters (21):

- `BPS()`, `EPOCHS()`, `EXPIRY()`, `FEE()`, `INITIAL_WEIGHT()`, `QUARTER()`, `WEEK()` -> `uint256` each. `EXPIRY() = 7257600` (12 weeks).
- `LISTING_GAUGE_TYPE()` -> `int128` (0 — the single controller type every lister admission selects, paid and DAO-free).
- `controller()`, `crvUSD()`, `feeDistributor()`, `owner()`, `pendingOwner()`, `trustedGaugeValidator()` -> `address` each.
- `paused()` -> `bool`.
- `totalEscrow()` -> `uint256`.
- `getPlatformConfig()` -> `PlatformConfig` (prospective defaults; `getListing` returns the record's frozen snapshot).
- `getListing(address gauge)` -> `Listing`.
- `epochsElapsed(address gauge)` -> `uint256` — capped elapsed Thursday-maturity count for paid records (including paid terminals); 0 for Unknown/DaoExempt. Not the expiry clock, not proof of funding.
- `releasable(address gauge)` -> `uint256`.

Pure:

- `epochStart(uint256 timestamp)` -> `uint256` (Thursday-aligned Curve-week floor).

Monetary views are gross escrow accounting, not venue-delivery or funded-execution quotes: `releasable` is the status/deadline/flag-conditioned gross matured-unpaid projection; `remaining` is the Active unreleased liability (retained in full while time-expired but unsettled); `totalEscrow` is the aggregate paid Active liability, not surplus and not a guarantee that a venue or the FeeDistributor can currently execute; `epochsElapsed` is capped age under the four-quarter schedule, not a count of funded quarters.

`releasable` semantics: Unknown, any non-Active status, or an Active record at/after its `expiryAt` returns zero WITHOUT any external call. For unexpired Active it reads the gauge kill flag and returns zero if killed, otherwise the gross matured-unpaid quarters; a required flag-read fault propagates (it is not coerced to zero and is not a kill). This is a release quote, not a FeeDistributor readiness or guaranteed-success quote.

There is no payable core entrypoint, receive or fallback. Owner setters and two-step transfer cannot move funds, replace immutable destinations, alter existing listing snapshots or execute arbitrary calls. Pause blocks only new paid admission: `listGaugeNoEscrow`, `checkpoint` and `confiscate` remain available while paused, subject to their own conditions.

## Events (10)

- `GaugeListed(address indexed gauge,address indexed payer,int128 gaugeType,uint256 listedAt,uint256 listingEpoch,uint256 expiryAt,uint256 fee,bool daoExempt)` — one emission per successful admission, paid (`expiryAt>0`, `fee=FEE`, `daoExempt=false`) or DAO-free (`expiryAt=0`, `fee=0`, `daoExempt=true`, payer zero). `gaugeType` is always 0 for lister admissions.
- `PlatformDeposit(address indexed gauge,address indexed platform,uint256 indexed scheduledEpoch,uint256 executionEpoch,uint256 amount,bytes32 receipt)`
- `QuarterReleased(address indexed gauge,uint256 indexed scheduledEpoch,uint256 amount,uint256 remaining)`
- `EscrowConfiscated(address indexed gauge,address indexed feeDistributor,uint256 amount,uint256 receiptWeek)` — observed pre-expiry kill completion.
- `EscrowExpired(address indexed gauge,address indexed feeDistributor,uint256 amount,uint256 receiptWeek)` — successful expiry-forfeiture completion.
- `FeeCheckpointResult(bool success)`
- `PauseSet(bool paused)`
- `PlatformConfigSet(address votium,address voteMarket,uint16 votiumBps)`
- `OwnershipTransferStarted(address indexed owner,address indexed pendingOwner)`
- `OwnershipTransferred(address indexed previousOwner,address indexed newOwner)`

Exactly one of `EscrowConfiscated`/`EscrowExpired` follows the exact transfer and the safe FeeDistributor accounting postconditions, then `FeeCheckpointResult(true)` — the terminal event is the completion signal for its trigger's escrow accounting and commits only after both. No deadline-only success event is emitted: reaching `expiryAt` with no successful call changes nothing observable beyond the status/quote predicates. `QuarterReleased`/`PlatformDeposit` retain their scheduled/execution labels. `FeeCheckpointResult` carries two documented meanings under this ABI — standalone best-effort maintenance telemetry from the retained `checkpointFees()` wrapper, and retained compatibility telemetry emitted after the terminal forfeiture event on the forfeiture path — and neither is separately load-bearing accounting evidence beyond the fields it names. Its receipt week is the transfer's week floor, not a promise that all fees enter one upstream week bucket. A standalone `checkpointFees` result reports only whether that upstream call returned; no local change removes upstream shared-window contention.

`PlatformDeposit.amount` and `QuarterReleased.amount` are gross escrow expenditure — the amount pulled from escrow toward the platform, not a measured net venue reward: the independently observed net reward plus the current platform fee equals gross at the pinned Votium venue, and no fixed future fee, net reward or guaranteed vote count is promised; a VoteMarket deposit records funded L1 ingress, not L2 delivery.

## Errors (24 core-declared, plus 3 shared token errors)

No-argument errors (15):

`BadGaugeType()`, `BadPlatformConfig()`, `BadTokenDecimals()`, `ConfiscationDeltaMismatch()`, `DistributorUnusable()`, `FeeDeltaMismatch()`, `GaugeKilledAtAdmission()`, `ListingsPaused()`, `MembershipFailed()`, `NotOwner()`, `NotPendingOwner()`, `Reentrancy()`, `WrongChain()`, `ZeroOwner()`, `ZeroTarget()`.

Address-bearing product errors (9):

`AlreadyListed(address gauge)`, `ControllerRegistryOccupied(address gauge)`, `NoCode(address target)`, `PlatformDeltaMismatch(address platform)`, `PlatformNotReady(address platform)`, `PlatformReceiptMissing(address platform)`, `TrustedGaugeCheckFailed(address gauge)`, `UnknownGauge(address gauge)`, `UntrustedGauge(address gauge)`.

Shared errors (3):

`SafeTokenBadReturn(address token)`, `SafeTokenCallFailed(address token)`, `SafeTokenNoCode(address token)`.

The old registry/admission errors `BadAdmissionConfig`, `IndexOutOfRange`, `PoolNotRegistered`, `GaugeMismatch`, `BadLpToken`, `BadCoinCount` and `BadCoin` are retired with the registry dependency; the decimals-only construction check that previously reused `BadAdmissionConfig` now has its own error, `BadTokenDecimals()` (selector `0x3479b2b6`). `BadGaugeType()` is retained with a narrowed meaning: the controller exposes no valid type 0 (`n_gauge_types() <= 0`), which blocks every admission path.

Shared-token error boundary: a successful call returning empty data, or a canonical 32-byte `true` word, is accepted. A `false` return, or any nonempty return whose length is not exactly 32 bytes, reaches `SafeTokenBadReturn`. A length-32 word that is not a canonical Boolean can revert inside the decoder before `SafeTokenBadReturn` is reached. A failed low-level call is wrapped in `SafeTokenCallFailed`; dependency revert bytes are not bubbled through. `SafeTokenNoCode` covers an interaction attempted against an address without deployed code.

Trusted-validator call-site law: the only paid core policy call is `validateGauge(address) = 0xe92cd3d3` on the constructor-pinned validator, with the exact candidate gauge. The getter `trustedGaugeValidator() = 0x3ca09961`. A successful exact-32-byte zero returns `UntrustedGauge(address) = 0x6c706dca`; call failure, nonexact length or a word greater than one returns `TrustedGaugeCheckFailed(address) = 0x7835e9b7`. Only word one passes. The external validator's internal faults may collapse to false and therefore yield UntrustedGauge. Out-of-gas and other dependency ABI failures need not have a uniform custom error.

## Adapter interfaces and invariant boundary

The full unchanged VotiumAdapter and VoteMarketAdapter ABIs/method identifiers are included in the manifest; both adapter contracts are byte-identical to the previously reviewed shipping adapter set. Their constructors remain `(address crvUSD_,address owner_,address votium_)` and `(address crvUSD_,address owner_,address campaignRemoteManager_,address votemarket_)`, respectively.

Both implement `rewardToken()`, `lister()` and `deposit(address gauge,uint256 scheduledEpoch,uint256 amount) returns (bytes32 receipt)`. `setLister(address)` is owner-authenticated and write-once. They accept deposits only from that bound core, use exact bounded token approvals and clear allowances (a zero approval request is one checked zero approval; the final allowance is always cleared to zero). VoteMarket also accepts native ETH through `receive()` as committed message float; neither adapter exposes withdrawal, rescue or arbitrary execution. Its `getDeposit`, `depositCount` and `depositAt` expose recorded L1 ingress from the adapter's own chain-1 log — receipt values are opaque adapter-domain identifiers (a keccak tuple plus a local ordinal) attested by the emitting adapter and its deposit events, not proof of asynchronous destination delivery. The compiled-ABI allowlist witness in `test/Adapters.t.sol` checks the fresh artifact's signature-key set against the intended allowlist in both directions plus one no-fallback calldata probe; it does not attest deployed-byte equality or enumerate the dispatcher — the exact runtime/immutables byte comparison is a distinct release gate recorded with the release evidence package (see `README.md`). See `OPERATIONS.md` for mutable venue settings, gas arithmetic and residual-loss limits.

## GaugeControllerAdmin — fixed-authority DAO controller router (role R)

This is the additional shipped contract of the selected composition; every core/adapter description above is unchanged by it. The router is a new standalone manifest: the lister's three-function dependency subset in `contracts/interfaces/IListingController.sol` was not widened, and R declares its narrow controller interface locally (zero imports, exact `pragma solidity 0.8.30`). Compiled-surface equality against this section and the normative manifest is an owner-held candidate gate; this prose does not substitute for that comparison.

### Constructor

`(address controller_,address dao_)`, nonpayable. Both parameters are explicit, never derived from `msg.sender`/`tx.origin`, and stored as embedded immutables. Construction rejects `controller_ == 0` or `== address(this)` with `InvalidController(controller_)`, a code-less `controller_` with `NoCode(controller_)`, and `dao_` equal to zero, `address(this)` or `controller_` with `InvalidDao(dao_)`. There is deliberately no requirement that `controller_`'s admin be R at construction (deployment precedes installation), no requirement that `dao_` have code in the reusable ABI (production verification must pin its literal D address, chain 1 and real governance route separately), no auto-grants, no token calls, no value acceptance and no authority transfer.

### Storage

`controller` and `dao` are embedded immutables (no slots). `isAdder` is `mapping(address=>bool)` at slot 0 (key location `keccak256(abi.encode(key,uint256(0)))`); `pendingControllerAdmin` is an `address` at slot 1 offset 0; `retired` is a `bool` at slot 1 offset 20. There is no router-local lock word: the retired-router redundancy pass removed the reentrancy lock because R's only external execution target is the immutable, nonproxy canonical C (inspected controller admin/add functions make no arbitrary callback), while the CORE lister lock remains mandatory because the core touches configurable adapters/token/venue boundaries. There are no other persistent fields: no adder array, no lister economics record, no controller cache, no epoch/budget/nonce/fee/allowance/delegate state. The public mapping plus `AdderSet` logs allow off-chain enumeration; the adder set at any release pin must be reconstructed from deployment logs and re-read, because no getter grants more than the rules below.

### Complete callable surface (12 external functions, 5 events, 11 declared errors)

Views/getters (7; public, lock-free, callable after retirement; they confer no write capability):

- `controller()` -> `address` (immutable C)
- `dao()` -> `address` (immutable D)
- `isAdder(address)` -> `bool` (raw stored grant flag — history, NOT current effective capability; see the lifecycle table)
- `pendingControllerAdmin()` -> `address` (local fresh nomination; zero means no fresh R-authorized commit)
- `retired()` -> `bool` (permanent lifecycle latch on the delegated lane)
- `gauge_types(address)` -> `int128` — typed STATICCALL read-through to C; a valid stored zero is preserved, an absent gauge reverts with C's exact upstream bytes (including an empty revert), and a malformed upstream return reverts rather than fabricating membership
- `n_gauge_types()` -> `int128` — typed read-through of C's canonical exclusive type bound

Nonpayable mutators (5; authority checked first, then delegated-lane lifecycle):

- `grant(address adder,bool enabled)` — D only. An attempted POSITIVE grant after retirement reverts `Retired()` with no effect; REVOCATION (`enabled=false`) remains allowed after retirement for cleanup and performs no C call. Rejects `adder` equal to zero, R, C or D with `InvalidAdder(adder)` before any effect; writes the flag and emits `AdderSet(adder,enabled)` even when unchanged. Usable after deployment but before seating: `grant` is an authorization-key lane, not a controller-mutating lane.
- `add_gauge(address gauge,int128 gaugeType,uint256 weight)` — D always (before AND after retirement); or a granted `msg.sender` while the delegated lane is open (`NotAdder(caller)` for the ungranted; `Retired()` for a stale true grant after retirement). Effective non-D addition therefore requires `!retired && isAdder(a)` plus canonical C's own authorization of R — there is no router-local incumbency precheck, so a non-incumbent R's forwarded call reverts with C's own bytes. Synchronous `C.add_gauge` with the exact arguments — R adds no type/weight clamp, fee, validator, pool, pause, gauge-code or registry policy — and emits `GaugeAdded` only after C returns.
- `execute(bytes data)` — D only, available before AND after retirement: DAO control is never silenced. One ordinary zero-value CALL whose destination is only the immutable C: the ABI carries no target and no value. It is arbitrary valid CONTROLLER function execution, not arbitrary-target forwarding. Ownership selectors are mediated (below); every other payload reaches C unchanged, keeps C's exact return bytes, and bubbles C's failure bytes exactly, including an empty revert. `Executed` is emitted only on success, hashing the full input and returned byte arrays; it is an audit record, not a governance approval, fee receipt or emissions event, and never substitutes for the raw controller's own events.
- `commit_transfer_ownership(address successor)` — D only, before AND after retirement; the shared commit.
- `apply_transfer_ownership()` — D only, before AND after retirement; the shared apply.

There is no receive or fallback function; no other external entry exists.

### Ownership encoding rule

`execute(bytes)` decodes only the leading inner selector. For `commit_transfer_ownership(address)` the complete input must be exactly 36 bytes with a canonical 160-bit address word (upper bits zero); for `apply_transfer_ownership()` exactly 4 bytes. Anything else fails with `InvalidOwnershipCalldata()` before any C call, state write or log — malformed ownership calldata is never sent to an unmediated raw call. Valid ownership payloads route to the SAME internal commit/apply state machine as the typed methods (returning empty bytes; the ownership event precedes `Executed`). `Executed` uses `selector = 0` for inputs shorter than four bytes.

### Shared commit/apply law

Commit validates the successor against R's own strict predicate — zero, R itself and C itself are rejected with `InvalidSuccessor` (the canonical C would accept those nominations, so this is R's protection, not an upstream duplicate) — then calls C.commit as R, then stores the fresh local `pendingControllerAdmin` and emits `ControllerTransferCommitted`. Any raw failure rolls back local and C effects together (same transaction); an invalid commit never erases or replaces an existing valid nomination. There is no post-call `future_admin` readback: the pinned deterministic C writes the nomination without an intervening mutating callback, and the successful transition is asserted independently by unit/fork governance witnesses. There is no zero-commit "cancellation" exception; nominee replacement uses another valid successor, and only D may nominate.

Apply requires a nonzero LOCAL `pendingControllerAdmin` whose value equals canonical `C.future_admin()` — C's stale seating-era `future_admin` is never proof of a fresh commit — failing otherwise with `NoPendingTransfer()` or `PendingAdminMismatch(expected,actual)`. It then clears the local nomination and latches `retired = true` BEFORE the external `C.apply_transfer_ownership()` call made by the incumbent R, and emits `ControllerTransferApplied` only after C returns. Any revert rolls retirement, nomination, controller state and logs back together. Both steps are incumbent-only; a pending successor never accepts. Two-step does not mean two transactions or a delay. There is no post-apply admin readback: the removed readback was a redundant deterministic postcheck, and the actual admin transition is proven by witnesses.

### Lifecycle state/caller table (binding)

Retirement = a successful router-mediated handback apply. It closes the delegated admission lane only; authority gates precede lifecycle checks everywhere:

| Operation | Before retirement | After retirement (unseated OR canonically reseated) |
| --- | --- | --- |
| Canonical reads/getters | Public | Public |
| D `grant(a,true)` | Allowed for valid a, even pre-seat | Retired; no reactivation |
| D `grant(a,false)` | Allowed | Allowed for cleanup; no C call |
| Granted non-D adder `add_gauge` | Allowed locally; C must authorize R | Retired, even if its stored flag is still true and `C.admin()==R` |
| D `add_gauge` | Forward exact arguments to C | Forward exact arguments to C |
| D `execute` (non-ownership payload) | Forward to fixed C | Forward to fixed C |
| D typed/mediated commit/apply | Strict shared nomination state machine | SAME strict state machine, including a fresh onward handback |
| Non-D grant/execute/typed ownership | Reject at R authority gate | Reject at R authority gate |

There is no `unretire`, reset, grant epoch or automatic grant revival. Governance should revoke adders before a planned transfer, but forgetting a grant cannot reactivate it on reseating after a completed handback. Governance may canonically reseat R via C's own two-step transfer; forced-admin storage edits are not an acceptable positive reseating proof. The guarantee is that this router is never mute to its immutable D while it is canonical C admin — it is not a claim that every arbitrary successor address is operable.

### Funding boundary

R has no intended custody or money-handling path (nonpayable everywhere, zero-value C calls, no deposit/withdrawal/rescue/sweep/approve API and no balance-dependent behavior), but forced ETH and unsolicited ERC20 balances can arrive and remain stranded: they create no privilege, block no operation, and no recovery API exists or may be assumed. There is no selfdestruct and no revival/rescue/accept/cancel/rename surface; a pending transfer neither transfers authority nor pauses adds, and D may leave a nomination pending or replace it with another valid successor. Production handback policy revokes delegated adders first; the state machine deliberately does not require that, and retirement never erases historical grant flags. Upstream reverts bubble unwrapped; standard ABI-decoding and nonpayable/unknown-selector rejections are compiler behavior, not additional declared errors.

### Errors (11, exact)

No-argument: `Retired()`, `InvalidOwnershipCalldata()`, `NoPendingTransfer()`. Address-bearing: `InvalidController(address controller)`, `NoCode(address target)`, `InvalidDao(address dao)`, `NotDao(address caller)`, `NotAdder(address caller)`, `InvalidAdder(address adder)`, `InvalidSuccessor(address successor)`. Two-address: `PendingAdminMismatch(address expected,address actual)`.

The former router-local `ReentrantCall()`, `NotControllerAdmin(address)` and `ControllerAdminMismatch(address,address)` are retired with the redundant lock, incumbency precheck and deterministic postchecks; canonical-controller authorization failures surface as C's own raw revert bytes.

### Events (5, exact)

`AdderSet(address indexed adder,bool enabled)`, `GaugeAdded(address indexed caller,address indexed gauge,int128 gaugeType,uint256 weight)`, `Executed(bytes4 indexed selector,bytes32 calldataHash,bytes32 returndataHash)`, `ControllerTransferCommitted(address indexed successor)`, `ControllerTransferApplied(address indexed successor)`.
