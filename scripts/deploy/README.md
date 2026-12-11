# h3deploy — deployment package for the accepted V3 candidate

Package for deploying the accepted HYBRID3 V3 candidate (candidate commit
`9f851eb56b5036654b7e77d7cb213234b49b466c`; current main's `contracts/`
tree is byte-identical, tree `f0b6e614a2e78fd0c24124c509b2002db68877c0`).
This leg delivered the package only: **nothing here has been broadcast;
no transaction of any kind was sent to mainnet.** Authority:
`docs/DEPLOYMENT-PINS.md` (constructor+binding order, atomic batch, pins)
and `docs/OPERATIONS.md` (pre-activation verification sequence).

## Files

| File | Role |
| --- | --- |
| `pins.json` | The single constructor-argument source (transcribed from `docs/DEPLOYMENT-PINS.md`; machine-checked against the doc by `test/H3DeployBatch.t.sol`) |
| `DeployPinsBase.sol` | Shared pins loader / live pin re-verification surface |
| `DeployV3.s.sol` | Atomic deploy-and-bind batch: VotiumAdapter → VoteMarketAdapter → CurveGaugeLister → exactly-once OWNER-path `setLister` bindings → certified-state readback; `check()` / `run()` / `runFrom()` / `rehearse()` |
| `DeployRouterR.s.sol` | The router R, packaged SEPARATELY, gated on the pre-seat rehearsal confirmation |
| `bytecode-parity.sh` | Fail-closed build-artifact parity vs the audited receipt (`release-receipts.json`, plus external receipts when present) |
| `verify-on-etherscan.sh` | `forge verify-contract --watch` sequence; compiler profile read from `foundry.toml`; constructor args reused verbatim from the deployment receipt |
| `post-deploy-attest.sh` | Read-only RPC battery, 41 cells, deployed state == certified state; nonzero exit on any mismatch |
| `e2e-rehearsal-local.sh` | Development-only end-to-end exercise against a local anvil (chain id 1) |
| `release-receipts.json` | Audited artifact hashes, compiler settings, per-file `contracts/` sha256, conf3 anchors |

Conformance test: `test/H3DeployBatch.t.sol` (8 tests, offline, no network;
proves batch order, exactly-once owner bind, paused-at-construction,
atomic rollback — including a mid-batch fault rolling back both adapter
creates — the router HOLD, pins fidelity, and the governance-pending
posture).

## The controller_ decision (cited)

**R is NOT in the atomic batch.** `docs/DEPLOYMENT-PINS.md`
(§Production controller composition) states: "The router is candidate
product, not a deployment claim", "R's implementation is provided at this
commit; its production address selection, deployment, independent review
and actual grants remain OPEN", "Deployment operator identity, deploy
nonce/salt, R address, adapter owners' binding transactions ... stay OPEN
obligations; supplying them is separately authorized work, not this
document", and "This documentation specifies the separate dependency but
authorizes no router implementation or broadcast."
`docs/OPERATIONS.md` step 4 sequences it the same way: "After R's
implementation and installation package are reviewed and approved,
deploy/verify R with fixed C target and exclusive D control **before**
constructing L with `controller_=R`", under "Complete pre-apply rehearsal"
(rehearse install, both lister lanes, D route, revocation, handback,
canonical reseating, onward handback on a fork with the selected production
bytecode; then discard).

Therefore: `DeployV3.s.sol` refuses (`HOLD - controller_ pin is
UNSELECTED`, before any deploy path proceeds) while
`pins.json` reads `"router": "UNSELECTED"` / `"routerSelected": false`.
Filling a real R address without flipping the boolean is a two-key
confirmation failure (also fail-closed). R itself is packaged in
`DeployRouterR.s.sol`, whose `run()` refuses unless
`ROUTER_PRESEAT_REHEARSAL_CONFIRMED=true` — set only after the OPERATIONS
pre-apply rehearsal with the selected bytecode is complete. Deploying and
seating R (C's two-step transfer by incumbent D, L's adder grant) remain
separately authorized governance actions outside this package.

## OWNER-path binding semantics

Per `docs/DEPLOYMENT-PINS.md`: "Each adapter's actual owner calls
`setLister` once after the core exists ... A misbound adapter must be
replaced before accepting fees, not rebound later." `setLister` is
write-once in the contract. The batch enforces exactly-once per run:
pre-read `lister()`; zero → bind via the owner path; equal to L → skip
(idempotent resume); foreign → abort. Two owner postures:

- **EOA owner == the run's signer:** both bind transactions are broadcast
  inside the batch (`run()`/`runFrom()`). This is what
  `e2e-rehearsal-local.sh` exercises on anvil.
- **DAO-org owner (the pinned posture, `0x40907540d8a6C65c637785e8f8B742ae6b0b9968`):**
  the Aragon transport signs nothing from this script; the batch emits the
  complete `(target, value=0, calldata)` bind tuples
  (`GovernanceBindCalls`) and records `governancePending` in the receipt.
  The actual owner executes each bind exactly once through the approved
  governance route; `post-deploy-attest.sh` fail-closes until both adapters
  are bound to exactly the deployed lister.

`rehearse()`/`rehearseFrom()` execute the same OWNER path against a local/
fork chain via a narrowly-scoped prank of D (rehearsal evidence only; never
with `--broadcast` against mainnet — a prank cannot be signed by D's
governance transport).

## Operator runbook (exact order)

Everything below is run by the assigned deployment operator AFTER the
DEPLOYMENT-PINS "Deployment gates still open" items and the OPERATIONS
pre-activation sequence are closed for the concrete instance. No step here
authorizes any of them.

1. **Bind the artifact first.**
   `bash scripts/deploy/bytecode-parity.sh` must print
   `bytecode-parity: PASS`. (It rebuilds with the pinned solc 0.8.30 /
   optimizer 200 / Paris in an isolated out+cache and diffs against the
   audited receipt; fail-closed with the diff printed. The external
   receipts dir `~/audits-work/hybrid3gate/receipts` is absent on the build
   host — disclosed by the script — and the conf3 manifest anchors recorded
   in `release-receipts.json` are the acceptance references. The leg brief's
   `9a1e799847653bea…` tree-sha prefix matches none of the locally
   verifiable anchors; it is recorded as unverified rather than guessed.)

2. **Fund the burner.** One funded EOA (the operator key) with ETH for gas
   only. It receives no protocol role: lister owner, both adapter owners
   and router `dao` are D (`pins.json`); the burner never gains custody
   (no withdrawal path exists anywhere in the product) and after a
   successful run its only remaining duty is submitting receipts for
   verification. Keep the private key off disk in shell history; supply it
   via `--private-key` from a sealed source or an signer account.

3. **Re-verify the pins live, at one recorded current block**
   (`docs/DEPLOYMENT-PINS.md` "Re-verification procedure"): record chain
   id, block number/hash/timestamp, then
   `forge script scripts/deploy/DeployV3.s.sol:DeployV3 --sig "check()" --rpc-url "$RPC"`.
   Every pin is code-exists / non-null-getter checked (crvUSD decimals 18,
   FD token/is_killed, router fixed-C/exclusive-D/pending-zero/not-retired,
   etc.) and the batch path is unreachable while the router is UNSELECTED.
   Full runtime-hash, validator-owner/managers/policy-per-family, Votium
   acceptance, CRM-whitelist and FD policy re-reads remain operator
   obligations at that same recorded block; code presence is never
   authentication.

4. **Deploy/verify R separately, after its rehearsal.** Fork-rehearse with
   the selected production bytecode per OPERATIONS "Complete pre-apply
   rehearsal"; then
   `ROUTER_PRESEAT_REHEARSAL_CONFIRMED=true ROUTER_RECEIPT_FILE=scripts/deploy/router-deployed.json forge script scripts/deploy/DeployRouterR.s.sol:DeployRouterR --rpc-url "$RPC" --private-key <burner> --broadcast`.
   Then `verify-on-etherscan.sh` (it picks up `router-deployed.json`
   automatically). Only now fill the reviewed R address in `pins.json` and
   flip `"routerSelected": true`.

5. **Dry-run the batch (no broadcast).**
   `DEPLOY_RECEIPT_FILE= forge script scripts/deploy/DeployV3.s.sol:DeployV3 --sig "runFrom(string)" <pins-path> --rpc-url "$RPC"`
   — simulation only: the pin battery, constructor order and (in the EOA-
   owner posture) the bind path all execute locally; any revert aborts the
   whole simulation. Confirm the trace shows
   `deploy_votium_adapter → deploy_votemarket_adapter → deploy_lister →
   bind_* → readback_certified_state`.

6. **Broadcast the batch.**
   `DEPLOY_RECEIPT_FILE=scripts/deploy/deployed.json forge script scripts/deploy/DeployV3.s.sol:DeployV3 --sig "runFrom(string)" scripts/deploy/pins.json --rpc-url "$RPC" --private-key <burner> --broadcast --slow`.
   Foundry submits transactions only for a fully clean simulation; each is
   sequenced. In the DAO-org posture the binds are the emitted
   `GovernanceBindCalls` tuples executed as D's one-time governance
   transactions. A misbound adapter is replaced — there is no rebind.

7. **Verify on the explorer.**
   `ETHERSCAN_API_KEY=*** MAINNET_RPC_URL=$RPC bash scripts/deploy/verify-on-etherscan.sh`
   (key from the environment only, never printed; profile values are read
   from `foundry.toml` via `forge config`; the script asserts the
   library/interface edge law — inlined libraries, no linker placeholders,
   no unexpected deployable contracts). Explorer verification is not local
   byte reproduction: parity (step 1) + full-byte readback receipts per
   `docs/DEPLOYMENT-PINS.md` verification bindings remain owed.

8. **Attest.**
   `MAINNET_RPC_URL=$RPC PINS_FILE=scripts/deploy/pins.json DEPLOYED_FILE=scripts/deploy/deployed.json bash scripts/deploy/post-deploy-attest.sh`
   — 41 read-only cells: paused=true; owner==DAO org on all four (router
   via `dao()`); adapters bound to exactly the deployed lister; platform
   config = both adapter addresses at `votiumBps=10000` (100% Votium / 0%
   VoteMarket); validator/FD/crvUSD/controller pins; cadence constants
   (WEEK 604800, EPOCHS 4, BPS 10000); fee=10000e18; weekly=2500e18;
   expiry=12 weeks (7257600); router initial state; dependency liveness
   getters and code. Any FAIL ⇒ nonzero exit ⇒ do not proceed.

9. **Everything else stays gated.** The package never unpauses. Unpause is
   a separate owner/DAO action only after the full OPERATIONS pre-activation
   sequence (controller seating, L adder grant via D, venue/FD/whitelist
   gates, W1–W8 evidence). Admission stays paused until then.

## Rollback posture: paused forever = inert

The core starts paused and performs no fee pull or approval in
construction (asserted pre- and post-batch). A deployed-but-never-unpaused
batch is permanently inert: no payer fee can be accepted, no registration
can occur, escrow is empty, no approvals exist, and no authority has been
granted by the package (C's admin is untouched; the lister is not and can
never be raw admin). The burner keeps its leftover ETH; nothing in the
product can move tokens toward it. The only irreversible artifact states
are a misbound (write-once) adapter — replaced, never rebound — and, after
seating, the documented permanent registrations; neither is reachable
through these scripts without the separately authorized governance steps.
Discovery of an actual deployed raw-pinned core or existing liability
triggers the existing stop condition, not migration.

## Local gates on this host (as delivered)

- `forge test` — 121/121 offline (113 committed + 8 package tests), stable
  across repeated runs; committed tests untouched.
- `forge fmt --check` clean; `bash -n` clean on every shell script.
- `bytecode-parity.sh` PASS (and proven fail-closed against a tampered
  receipt entry).
- `post-deploy-attest.sh` 41/41 PASS against the anvil e2e deployment;
  nonzero exit on the bogus-state negative control.
- `DeployV3 check()` against live mainnet RPC: battery passes on the real
  pins and fail-closes with the router HOLD label; `DeployRouterR check()`
  passes on the live C posture. No transaction was sent by any of this.
