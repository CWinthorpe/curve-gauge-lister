# CurveGaugeLister — technical reference

Mechanism internals of the current no-bounty V3 candidate: record shape, the two settlement clocks and their dispatch law, the validator-led admission proof, the escrow/split routing, the atomic FeeDistributor forfeiture routine, and the DAO router's lifecycle. Product promises live in `README.md` and `CURVE-PROPOSAL.md`; the exact compiled surface lives in `ABI.md`; operational duties live in `OPERATIONS.md`; address/pin and re-verification anchors live in `DEPLOYMENT-PINS.md`. This document describes what the shipped contracts actually do — it grants no authority, and the candidate-bound normative manifest remains the owner-held release reference.

## 1. Constants and economics

| Name | Value | Meaning |
| --- | --- | --- |
| `FEE` | `10_000e18` (= `QUARTER * EPOCHS`, so fee and drip schedule cannot drift) | exact crvUSD pulled per paid listing |
| `QUARTER` | `2_500e18` | gross tranche per matured epoch |
| `EPOCHS` | `4` | maximum funded quarters per listing |
| `WEEK` | `604800` | Curve week; Thursday 00:00 UTC boundaries (Unix epoch zero is a Thursday, so flooring needs no offset) |
| `EXPIRY` | `7_257_600` (12 weeks) | fixed life of unreleased paid escrow, measured from the ACTUAL listing timestamp |
| `BPS` | `10_000` | split denominator |
| `INITIAL_WEIGHT` | `0` | raw controller weight stamped at paid admission |
| `LISTING_GAUGE_TYPE` | `0` (int128) | the single controller type every lister admission selects, paid and DAO-free |

Every lister-admitted gauge joins group 0. Root geography and a legacy factory's former registry type do not change that result. The policy deliberately places lister additions in type 0 for future group-policy purposes; it makes NO claim of equal future emissions or equal future type policy, and there is no legacy-type exception. The DAO's separate router route (`D→R→C` `add_gauge`/`add_type`/`change_type_weight`) is unrestricted by this lister policy.

`epochStart(t) = (t / WEEK) * WEEK` — the public Thursday floor. Admission is chain 1 only, and the core starts paused.

## 2. Stored record vs materialized listing

The only newly stored listing fact required by the mechanism is the ACTUAL `listedAt` (never its Thursday floor), plus the per-lane frozen fields. The stored record is `(payer, listedAt, status, epochsReleased, votium, voteMarket, votiumBps)`; everything else is derived at read time. `getListing(gauge)` materializes the 14-field `Listing` tuple in `ABI.md` order:

- Unknown → all-zero tuple, no external reads.
- Paid → `payer` = actual caller (an owner-paid call records the owner), `listedAt` = admission `block.timestamp`, `listingEpoch = epochStart(listedAt)`, `expiryAt = listedAt + EXPIRY`, `gaugeType = 0`, `deposited = FEE`. These admission facts never change after admission. `released` is the derived `QUARTER × epochsReleased`: both `released` and `epochsReleased` advance only on successful funding, and never otherwise.
- DAO-free → `payer = 0`, `gaugeType = 0`, `listedAt` = admission timestamp, `listingEpoch = epochStart(listedAt)`, `expiryAt = 0`, status `DaoExempt`; every monetary/counter/platform field zero. It never expires and never acquires liability.
- `remaining = FEE − released` while Active — including a record that is time-expired but not yet settled; `confiscated = FEE − released` only in `Confiscated` or `Expired`, otherwise zero. No transfer or accounting success is inferred from the clock: `Expired` means a successfully accounted expiry transfer, not a date reached.
- `Exhausted` means four successfully funded quarters. Both forfeiture terminals carry zero remaining liability and differ only in the authorized trigger/event.

`epochsElapsed` retains the capped Thursday-maturity meaning for paid records (paid terminals included) and returns zero for Unknown/DaoExempt; it is not the expiry clock and not proof of funding. `getPlatformConfig` returns prospective defaults; `getListing` returns the record's frozen snapshot. Custody can include donations: neither the token balance nor a matured-due figure may be substituted for record amounts, and donations never become a listing balance or sweep budget.

## 3. Two clocks and the dispatch law

Two anchors are fixed at successful admission and are extended or reset by nothing — no release, retry, pause, configuration change, kill/unkill, router grant/handback or keeper action touches either:

1. **Maturity clock.** `listingEpoch = epochStart(listedAt)`; the four scheduled quarter boundaries are `listingEpoch + k*WEEK`, k=1..4, settled chronologically.
2. **Expiry clock.** `expiryAt = listedAt + 12 weeks`, measured from the ACTUAL timestamp. A listing admitted one second before a Thursday boundary still has a full twelve weeks to expiry even though its first ordinary quarter matures one second later. Equality (`now >= expiryAt`) is expired. There is no release-relative or payment-relative clock and no full-week review period.

Both nonpayable `checkpoint(gauge)` and `confiscate(gauge)` are permissionless — any caller, including a contract that cannot receive ETH — requiring no payer, owner, keeper designation, `msg.value`, router incumbency, adder grant, validator availability, venue readiness or bond. Dispatch order under the retained CORE lock:

1. Unknown → `UnknownGauge`. Any non-Active state, including Expired → zero return with NO gauge/validator/controller/venue/FD read and no token movement (terminal no-read).
2. Active and `now >= expiryAt` → the common safe FD forfeiture routine with the Expired reason/event. No gauge kill read and no venue call is necessary or permitted on this branch.
3. Active and `now < expiryAt` → read the actual gauge `is_killed()` flag BEFORE due arithmetic or no-due returns. True → common FD routine with the Confiscated reason/event. A failed or ABI-unusable flag read reverts — it is not false and not a kill.
4. Live, unexpired → `checkpoint` releases all matured unpaid quarters in chronological order (at most four total over the listing); `confiscate` returns zero without releasing incentives.

Kill priority is preserved: before expiry an observed kill outranks every unpaid maturity, within the listing epoch and after a partially funded catch-up alike. The per-quarter observation rule: the initial flag read covers the first quarter; each later tranche rereads immediately before its outbound calls; the two venue legs of one quarter commit as a unit with no read between them, so a flag change is observed at the next quarter boundary. A true reread seizes the remaining escrow and stops; a failing reread rolls back the entire call, including earlier complete quarters in that transaction.

**The named expiry exception.** After the deadline the Active flag-read-before-everything rule is intentionally replaced by the deadline-first dispatch: at/after expiry both killed and live listings share the same all-FD destination, so expiry is a sufficient independent trigger, the diagnostic reason is Expired and the flag is not queried. The benefit: an unavailable gauge ABI, as well as a dead venue, cannot veto the independent expiry path. This does not weaken pre-expiry fail-closed reads or any FD destination check. Docs and tests must name this exception rather than claim every Active settlement reads the flag.

`releasable(gauge)` mirrors the dispatch: zero without external calls for Unknown/terminal/expired-Active; for unexpired Active it reads the flag — killed → 0, matured-unpaid gross otherwise — and required read faults propagate. It is a release quote only, not an FD readiness or success quote.

Expiry reaches only money still held for the listing: at/after the deadline, already-matured-but-unfunded quarters are forfeited, not caught up to venues; four funded quarters stay Exhausted forever; nothing is retrievable from a venue and a zero balance never resurrects. No transaction occurs automatically at the deadline. Eligibility and completion are distinct: a failed forfeiture attempt leaves the record Active with original timestamps and full reserved liability, yet the record remains ineligible for venues — a later retry cannot take the old venue branch. Pause, revocation and handback cannot block expiry settlement; an unusable immutable FeeDistributor can block completion indefinitely. Expiry is not a refund, not a guaranteed exit time and not a replacement FD.

## 4. Validator-led admission (root, vault, legacy families)

The paid input is the GAUGE address on chain 1. No caller-supplied pool, LP address, gauge index, handler or class tag exists, and the production contract set has no MetaRegistry import, call or configuration dependency. Independent MetaRegistry recognition is deliberately retired, NOT reproduced by the validator; the retired structural guarantees (coin counts/ranges, LP equality, registry-bound type derivation) are a real loss of guarantee, and factory approval is expressly not a replacement proof of coin structure, pool safety, liquidity, economic merit or solvency. Direct registration of an arbitrary L2 child address is not in scope; Ethereum root gauges are.

The ONLY paid core policy call is `validateGauge(address gauge)` (`0xe92cd3d3`) on the constructor-pinned checker `0x888888c34a46d0b2A34e9204e5273208E670e784`, with the exact candidate gauge. Trust envelope: only a successful staticcall returning EXACTLY 32 bytes whose uint256 word is 1 passes. Canonical zero → `UntrustedGauge(gauge)`; call failure, missing selector, empty/short/oversized data or a word above 1 → `TrustedGaugeCheckFailed(gauge)` (checker error data normalized, never bubbled). No typed-bool widening (decode happens as uint256 AFTER the length guard), no cached acceptance, no factory-parameter substitution, no owner bypass, no proposal-validator substitution, no try/catch continuation. Upstream faults inside the real validator typically collapse to its canonical false and therefore surface as UntrustedGauge — the distinction is honest classification, not a second oracle.

Proof shape at the pinned validator: it reads `gauge.factory()` with a canonical-address response, requires a nonzero configured policy module and invokes `module.validateGauge(gauge, factory, methodId)`. A named trusted factory without the reciprocal proof admits nothing. The four family predicates:

| Method | Family | Reciprocal proof |
| --- | --- | --- |
| 1 | legacy direct LP | nonzero `gauge.lp_token()`, then `factory.get_gauge(lp) == gauge` |
| 2 | legacy pool-LP | same direct read; ONLY a successful canonical zero permits nonzero `lp.minter()→pool` then `factory.get_gauge(pool) == gauge`; a failed/malformed direct lookup must NOT activate fallback |
| 3 | lending-vault gauge | nonzero `gauge.lp_token()→vault` and `factory.gauge_for_vault(vault) == gauge` — binds the vault to its gauge; authenticates no MetaRegistry pool and reconstructs no AMM coins |
| 4 | Ethereum root gauge | `factory.is_valid_gauge(gauge)` returns canonical true; NO `lp_token()`, child-gauge, pool or L2 code dependency anywhere in the path |

Method 4 is the selected root factory's attestation scope, not a general proof of the destination-chain pool. Do not call `lp_token` on every admitted gauge — families 1/2 need it, family 4 must not. The intended module for methods 3/4 is `0x999902533033Cc63c8128C501e307477932B742E`; per-family module/method bindings are recorded and re-read in `DEPLOYMENT-PINS.md`.

Factory-only admission deliberately increases reliance on validator owner/manager policy while removing a separate registry availability/provenance dependency. The lister hardcodes no factory or module policy and its immutable pointer does not make that policy immutable; an authorized upstream policy change can alter future admissibility without changing this lister. Already-admitted listings are NEVER revalidated at release or expiry.

## 5. Admission sequences

Paid (`listGauge(gauge)`, anyone, not paused; owner-paid calls get no validator/fee exception). No listing, liability, fee-transfer or controller-add effect happens until (a)–(d) finish; the core lock itself is not an admission effect:

- (a) core lock + pause gate; gauge nonzero and code-bearing (`ZeroTarget`/`NoCode`); permanent local duplicate rejection by gauge, forever, across all states and lanes (`AlreadyListed`); canonical membership precheck via a successful `gauge_types(gauge)` result meaning occupied (`ControllerRegistryOccupied`) — the expected absent-gauge revert permits continuing, and the subsequent add + postcheck is the health proof.
- (b) the exact paid validator call of §4.
- (c) admission kill flag readable and false (`GaugeKilledAtAdmission`; a failed read reverts — authentication is not evidence of liveness) and controller type-0 availability (`n_gauge_types() > 0`, else `BadGaugeType`).
- (d) validate the current PlatformConfig snapshot and require every positive-share adapter already irrevocably bound to THIS lister by its owner's write-once `setLister` (`PlatformNotReady`; a zero-share side is never read or called; staging unbound future endpoints in owner config remains allowed — paid admission against an unbound positive share is not).
- (e) effects, atomically: write the record with actual `block.timestamp` and the frozen platform snapshot; `totalEscrow += FEE`; pull exactly FEE with an exact received-delta check (`FeeDeltaMismatch`); synchronously `add_gauge(gauge, 0, INITIAL_WEIGHT=0)`; require same-transaction canonical `gauge_types(gauge) == 0` (`MembershipFailed`); emit `GaugeListed`. Any failure reverts fee, controller addition, local record, liability and events together.

DAO-free (`listGaugeNoEscrow(gauge, initialWeight)`, owner-only, allowed while paused): retains (a)+(c) and the same synchronous add-then-postcheck with the supplied weight — passing `(gauge, 0, initialWeight)` exactly — and stores `DaoExempt`. It deliberately skips the validator, fees, platform reads and escrow. This is an express broadening of the free lane; it does not restrict the DAO executor's separate direct router route, and a DAO wanting a different controller type uses `D→R→C`, not a hidden lister override.

## 6. Escrow routing, split arithmetic and custody

Per gross quarter, the split is exact: `votiumAmount = (QUARTER × votiumBps) / 10000`, `voteMarketAmount = QUARTER − votiumAmount`. The one computed split is the single source of truth for which destinations are read, called or approved at config validation, paid binding and frozen-record routing: zero share means never touched. Positive-share endpoints must be distinct when both shares are positive (the two legs of one quarter arrive as two same-`(gauge, scheduledEpoch)` calls at the shared endpoint; aliasing the two venue roles onto one endpoint could never fully release a mixed listing — this is a product-role rule, not a universal adapter rule). Each listing freezes the defaults in force at its execution; later configuration never redirects old escrow or resets old clocks.

For each positive share of a matured quarter, `_fundPlatform` performs: balance-before read → `forceApprove(platform, amount)` → `deposit(gauge, scheduledEpoch, amount)` → require nonzero receipt (`PlatformReceiptMissing`) → require the exact lister-side debit (`PlatformDeltaMismatch`, direction-first so an opposite-direction observation surfaces through the named error, never an arithmetic Panic) → `forceApprove(platform, 0)` → emit `PlatformDeposit(gauge, platform, scheduledEpoch, executionEpoch, amount, receipt)`. All four surviving spending edges — L→VotiumAdapter, L→VoteMarketAdapter, VotiumAdapter→Votium ingress, VoteMarketAdapter→CampaignRemoteManager — carry bounded-approval-plus-return-to-zero witnesses; a final-zero observation alone never stands in for the bounded-approval assertion, and a reverted operation must leave pre/post allowances equal. Either leg of a mixed quarter failing reverts the whole call; there is no fallback to the healthy leg and no net-of-fee reduction of recorded gross expenditure.

The adapters keep their mainnet custody model unchanged: owner-authenticated write-once binding, exact bounded approvals, funded nonzero receipts, cleared allowances, two-step local ownership, bounded gas settings, one-way ETH float at VoteMarket, and no withdrawal/rescue/sweep/reclaim surface. `PlatformDeposit`/`QuarterReleased` amounts are gross escrow expenditure, not net venue receipts, and a VoteMarket deposit records funded L1 ingress only.

## 7. The atomic forfeiture routine (both triggers)

`_forfeit` is shared by the pre-expiry kill and the deadline branches; `isExpiry` selects only the reason, terminal status and event. No skip-during-cooldown branch, no transfer-before-allocation terminal record, no pending-FD bucket, no later retry that completes an already-committed transfer. Steps, all inside the transaction's rollback boundary:

1. Fixed destination: code at the immutable FD, `token() == crvUSD`, `is_killed() == false` — else `DistributorUnusable`.
2. Before any effect or transfer, read cursor `t = last_token_time()`; reject zero, future, or `now > epochStart(t) + 20*WEEK`. Equality at the horizon is permitted. The horizon is the real allocator's bounded-loop coverage measured from the cursor's WEEK FLOOR (the first partial week consumes an iteration), not `t + 20 weeks`. Listing age and FD cursor age are independent.
3. `remaining = FEE − QUARTER × epochsReleased` (derived from the funded count directly); set the terminal status; reduce `totalEscrow` by exactly `remaining` — before token interaction.
4. Direct `transfer` of exactly `remaining` (never `FD.burn` from pooled custody or approval): require exact core debit and exact FD credit (`ConfiscationDeltaMismatch` on either side).
5. Mandatory `checkpoint_token()` AFTER the transfer — no swallowed failure, no in-core pre-checkpoint; then require `last_token_time == block.timestamp` and `token_last_balance == actual FD token balance`; underlying read/call/decode failures revert the whole transaction.
6. Only then emit exactly one of `EscrowConfiscated` / `EscrowExpired` (with `receiptWeek = epochStart(now)` labeling receipt/execution, not a promise that every unit lands in that one bucket or is claimed by voters), followed by `FeeCheckpointResult(true)`.

Public eligibility stays the ordinary non-admin caller's dependency on `can_checkpoint_token` and the STRICT cooldown `now > t + 86400`; the outer DAO/keeper identity is not the FD caller. `checkpointFees()` remains separate best-effort maintenance telemetry — its `true` means only that the upstream call returned; it is not evidence of completed forfeiture, and failed atomic forfeiture is retryable LOCAL escrow, not deferred allocation of already-transferred money. Shared-cursor contention can delay local settlement indefinitely. Stale recovery follows the OPERATIONS sequence (hold escrow, verify zero unaccounted delta, refresh canonically, wait beyond strict cooldown, retry forfeiture directly — a successful pre-checkpoint immediately before core settlement resets the shared clock and can defeat the attempt).

## 8. Router mechanics (role R)

Authority gates precede lifecycle checks on every path. Constructor pins C and D as immutables; no ownership of R itself exists to rotate.

- `grant` is D-only and is the authorization-key lane: usable pre-seat, performing no C call. Post-retirement it narrows to revocation-only — an attempted positive grant reverts `Retired()` before any effect; `grant(a,false)` remains allowed for cleanup.
- `add_gauge` is the only adder-gated entry. Effective delegated addition requires `!retired && isAdder(msg.sender)` plus canonical C's own authorization of R — with the router-local incumbency precheck retired, a non-incumbent R's forwarded call reverts with C's own bytes, and tests attribute a pre-seat failure to C honestly. D's additions bypass the lifecycle gate entirely: `D→R→C` add/type/weight administration is available before AND after retirement, whether R is unseated or canonically reseated.
- `execute(bytes)` is D-only, un gated by retirement for non-ownership payloads: one zero-value CALL to fixed C, exact return bytes, exact bubbled failure bytes, `Executed` audit hash pair on success only. The two ownership selectors are mediated into the shared commit/apply state machine with canonical encodings only (commit payload exactly 36 bytes with a high-bits-zero address word; apply exactly 4 bytes; anything else → `InvalidOwnershipCalldata()` before any C call, state write or log). There is no raw ownership escape at any lifecycle point.
- Commit: D-only; strict local successor predicate rejects zero, R and C (`InvalidSuccessor`) — protections R adds itself, since canonical C accepts zero/self nominations; then `C.commit`, store fresh `pendingControllerAdmin`, emit. An invalid commit never erases an existing valid local or canonical nomination; there is no zero-commit cancellation.
- Apply: D-only; requires nonzero LOCAL nomination AND `C.future_admin() == pending` (`NoPendingTransfer` / `PendingAdminMismatch`); the stale seating-era `future_admin` is never proof. Clear local pending and latch `retired = true` BEFORE the external `C.apply`, emit `ControllerTransferApplied` only after C returns; any revert rolls back latch, nomination, C state and logs together.
- Removed as redundant against the pinned deterministic C: the router-local reentrancy lock, the incumbency pre-reads, the commit-side `future_admin` postcheck and the apply-side admin postcheck (with the local pre-apply equality check retained as the binding of the selected lifecycle). The successful admin transition is instead asserted by independent unit/fork governance witnesses. The CORE lock remains mandatory — the core touches configurable adapters/token/venue boundaries.
- Lifecycle summary (binding; same table in `ABI.md`): retirement closes delegated admission and positive grants permanently — stale true grants never add again, even after canonical reseating, and there is no unretire/reset/revival — while D's read, add, execute and typed-handback lanes, including a fresh onward handback, never close. The router is never mute to its immutable D while canonical C admin; forced-admin storage edits are never a reseating proof, and successors beyond the mechanical rejects require authenticated onward-control rehearsal.

## 9. Storage layouts (candidate-bound, compiled)

Fresh-deployment layouts; not upgrade-compatible with any prior deployment.

CurveGaugeLister (default profile, recursive):

| Slot | Field |
| --- | --- |
| 0 | `owner` (address) |
| 1 | `pendingOwner` (address, offset 0) + `paused` (bool, offset 20) |
| 2–3 | `_platformConfig` `(votium, voteMarket, votiumBps)` |
| 4 | `_listings` mapping(address => StoredListing) |
| 5 | `totalEscrow` (uint256) |
| 6 | `_lockState` (uint256, core reentrancy word) |

`StoredListing` = `(payer address, listedAt uint256, status Status(uint8), epochsReleased uint8, votium address, voteMarket address, votiumBps uint16)`. `crvUSD`, `controller`, `feeDistributor` and `trustedGaugeValidator` are embedded immutables (no slots). No pool, LP, admission-registry or variable gauge-type storage exists; `listingEpoch`, `expiryAt`, monetary displays and the fixed type are derived at read.

GaugeControllerAdmin:

| Slot | Field |
| --- | --- |
| 0 | `isAdder` mapping(address => bool) |
| 1 | `pendingControllerAdmin` (address, offset 0) + `retired` (bool, offset 20) |

`controller` and `dao` are embedded immutables; there is no lock word. The Votium/VoteMarket adapter layouts are unchanged from the previously reviewed shipping adapter set.

## 10. Keeper / indexer integration notes

- Index the two terminal events separately: `EscrowConfiscated` (pre-expiry observed kill) and `EscrowExpired` (deadline) — exactly one fires per successful forfeiture, immediately followed by `FeeCheckpointResult(true)`. No deadline-only event exists: reaching `expiryAt` unattended leaves status Active.
- Derive settlement state from `getListing`: `remaining` stays full while Active even past `expiryAt`; `confiscated` becomes nonzero only after a successful accounted transfer; `Exhausted` vs `Expired` vs `Confiscated` vs `DaoExempt` are the four non-Active paid/DAO endings (with `Unlisted` for unknown).
- `releasable` is advisory gross, never success-proof: it faults (does not return zero) when a required pre-expiry flag read faults, and it returns zero without reads for expired-Active — do not read zero as "nothing owed" for a record past its deadline; that money is owed to the FD via `checkpoint`/`confiscate`.
- Settlement is permissionless and reward-free; keepers need no ETH-receiving capability. Callers can be contracts. Track each paid listing against its own `expiryAt`; before the deadline keep venue funding on the at-least-hourly pending-work cadence, after it the remaining balance is FD-forfeiture retry work only.
- The validator read is admission-only. Do not gate existing settlement on validator health, adapter readiness, pause or router state. On the at/after-deadline expiry branch the FD's own conditions are the only gate — that branch performs neither gauge nor venue reads; pre-expiry forfeiture additionally requires the gauge kill-flag read to succeed and be true (a failed read is fail-closed, not a kill), and the token-transfer and two-sided custody checks remain binding in both branches. Shared-cursor contention can delay any forfeiture without bound.

## 11. Verification estate

The candidate's committed test estate covers this mechanism at two profiles: the default offline suite (113 compiled test identities, including the multi-listing conservation fuzz model, the expiry boundary/retry/open-settlement matrices, root/vault reciprocal-policy fixtures and the retired-router lifecycle witnesses) and the pinned mainnet-fork suite (30 identities, including the root-gauge and vault-gauge list/settle/kill completions on real deployed validator/module/factory/token/controller/venues/FD state with their kill-authority proxies and gauge-bound venue/campaign-parameter oracles, the live-gauge expiry atomic-accounting-and-retry witness, the canonical-reseating handback lifecycle against the selected controller artifact, the selected-Paris-artifact reseating rehearsal composed end-to-end on the genuine Voting/Agent transport, and the whitelist launch/flip cells under the recommended 100/0 posture and a separately disclosed 6,500/3,500 witness split). The one-for-one census amendment above the certified 29 is append-only under §8.4: `test_Fork_H3_SelectedParisReseatThroughRealTransport` (test/fork/ForkGaugeControllerAdmin.t.sol, runner `GaugeControllerAdminForkTest`) closes H3-R02's selected-artifact/real-transport reseating requirement without retiring any identity. The one-for-one census amendment above the certified 112 is append-only under the same clause: `test_H3_ExpiryWeekFloorHorizonIncludesPartialWeekEdges` (test/HYBRID3Expiry.t.sol) is the expiry-trigger counterpart of the retained partial-week FeeDistributor accounting-horizon oracle — H permitted, H+1 refused, on viable expired Active records with cursors at nonzero offsets from their week floor — required by `/home/winny/audits-work/hybrid3conf2/RULING.txt` residual 5, raising that file's per-file count 6 to 7 while every previously committed expiry identity stays byte-identical. Adapter-hardening regressions remain intact, including the five named configuration witnesses. Run counts are re-earned per candidate: consult freshly executed receipts (the commands in `README.md`) rather than any historical total, and treat fork impersonations and simulations strictly as regression evidence, never production authorization.
