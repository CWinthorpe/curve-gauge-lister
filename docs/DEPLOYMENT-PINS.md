# Deployment pins — no-bounty CurveGaugeLister

Prospective Ethereum-mainnet configuration. These are intended pins and historical verification anchors, not a claim of current deployment readiness. Reverify all addresses, code/source identities, roles and mutable policies at a newly recorded fixed block and again before opening paid admission. Keep the test fork pin separate and unchanged.

## Deployed and verified on Ethereum mainnet (recorded 2026-12-11 UTC)

| Role | Address | Creation tx | Explorer |
| --- | --- | --- | --- |
| Router R (GaugeControllerAdmin) | `0x81Bce669b6c72A46A9EEE42525eF7D1B32BEF6F8` | `0xa3d53def114f480298229844…` | verified |
| Votium adapter | `0x8EAcC36f6C20C3c8c2317F3cef20d7C5E327dc2c` | `0x8f4ed99ac31b835697ca7fc1…` | verified |
| VoteMarket adapter (dormant, 0% share) | `0x31E30107A136E941567612105E7Fc8D988FA0E7c` | `0x6ac88e6d3c36fadcff64e4b5…` | verified |
| CurveGaugeLister L | `0x2066A0fe141218e05e0e559351C8DF887D9Ae5C5` | `0xe4582a420c24e2b5911ea2ac…` | verified |

Deployed from the accepted candidate `9f851eb56b5036654b7e77d7cb213234b49b466c` (bytecode parity PASS against the audited receipt). Post-deploy attestation: 39/41 cells PASS; the two open cells are exactly the adapters' write-once owner bindings to L, which only the adapter owner D (`0x40907540d8a6C65c637785e8f8B742ae6b0b9968`) can execute through the approved governance transport — these binds ride in the single atomic seating proposal as tuples 4 and 5; the deploy batch emitted the complete `(target, 0, calldata)` bind tuples, now recorded together with the controller two-step, the R grant and the L unpause in `scripts/deploy/onepropos/oneproposal.json`. L is paused, owner D, `controller_` = R, fee 10,000 crvUSD, split 100% Votium / 0% VoteMarket. Nothing here constitutes seating, unpause, or governance consent.

## Intended constructor dependencies

| Role | Address / value |
| --- | --- |
| Lister owner / CurveDAO Aragon org | `0x40907540d8a6C65c637785e8f8B742ae6b0b9968` |
| crvUSD | `0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E` |
| GaugeController canonical registry/regression reference (NOT an approved production `controller_` value — see Production controller composition) | `0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB` |
| Production `controller_` / separate DAO-controlled router | Implementation supplied at this commit as `contracts/GaugeControllerAdmin.sol` (see the verification-bindings section below); deployed address UNSELECTED; required composition specified below; never substitute the raw controller or an invented address |
| crvUSD FeeDistributor | `0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914` |
| trustedGaugeValidator_ | `0x888888c34a46d0b2A34e9204e5273208E670e784` |
| Gauge-validation module (intended policy module behind the validator) | `0x999902533033Cc63c8128C501e307477932B742E` |
| Votium v2 local deposit ingress | `0x63942E31E98f1833A234077f47880A66136a2D1e` |
| VoteMarket local CampaignRemoteManager | `0x53ad4cd1f1e52dd02aa9fc4a8250a1b74f351ca2` |
| VoteMarket remote destination, chain42161 | `0x8c2c5a295450ddff4cb360ca73fccc12243d14d9` |

The core has no MetaRegistry dependency: there is no registry constructor argument, no `getAdmissionConfig`/`setAdmissionConfig` surface and no registry call anywhere in the production contract set. Admission is validator-led on the gauge address; the independent MetaRegistry recognition of the former route is deliberately retired, not reproduced by the validator.

The controller row identifies the canonical raw GaugeController C, not an approved direct `controller_` value for this unchanged core. The selected composition specification is a separate DAO-controlled router R: construct the fresh lister L against R, install R as C's admin through the incumbent DAO's two-step governance action, and admit L as R's authorized adder. The DAO retains exclusive router control, independent registration, full raw administration, revocation and handback; a successful handback apply permanently closes R's delegated add lane and never silences the DAO's own administration through R, including after canonical reseating. R's implementation is provided at this commit; its production address selection, deployment, independent review and actual grants remain OPEN; no existing GaugeAdder election is assumed. Retaining C's current admin prevents direct L→C additions, while seating L as raw admin strands administration and both transfer steps. Do not silently replace a pin. The impersonated raw-admin fork transfer remains regression-only, not a deployment instruction.

The lister owner controls pause, prospective platform configuration and two-step ownership, not discretionary token withdrawal. It is an Aragon governance executor, not described here as a deployer multisig. Actual gauge kill roles are separate, implementation-specific upstream authorities; they are not new constructor dependencies or lister privileges.

## Constructor and binding order

- `CurveGaugeLister(owner_,crvUSD_,controller_,feeDistributor_,platforms_,trustedGaugeValidator_)`: six parameters, the validator last. Platforms are `(freshVotiumAdapter,freshVoteMarketAdapter,approvedVotiumBps)`. The split is an explicit DAO-approved deployment choice, not implied by any test fixture's example. The recommended authorized launch default is `(reviewed-and-bound VotiumAdapter, address(0), 10000)`: 100% Votium, zero VoteMarket share — at zero share the VoteMarket side is never read, called or approved, so launch requires no CRM whitelist claim; any positive share first requires the readiness/whitelist flip gate in `OPERATIONS.md`. Supply the validator pin exactly; no default or setter exists. Chain1 is checked first; owner/code/token/FD/config validation follows; the core starts paused and performs no fee pull or approval in construction.
- `VotiumAdapter(crvUSD_,owner_,votium_)`: the token and local ingress need code. The manager is explicitly assigned, never an unexamined deployer default.
- `VoteMarketAdapter(crvUSD_,owner_,campaignRemoteManager_,votemarket_)`: local token/CRM need code; verify the nonzero remote on Arbitrum, not by an L1 code lookup.
- Both adapter contracts are byte-identical to the previously reviewed shipping adapter set — custody checks, funded receipts, cleared approvals, configuration, ownership and receipt surfaces unchanged.
- Use an authorized atomic deploy-and-bind batch. The deployed adapters' write-once `setLister(L)` bindings are D-owned calls that ride in the single atomic seating proposal: the seating script contains, in order, `C.commit_transfer_ownership(R)`, `C.apply_transfer_ownership()`, `R.grant(L,true)`, `VotiumAdapter.setLister(L)`, `VoteMarketAdapter.setLister(L)` and `L.setPaused(false)` — the two binds are tuples 4 and 5, the unpause is tuple 6; there is no separate post-vote unpause. Read back both bindings and all pins/config before the vote becomes executable. L stays paused until the seating script executes; passing that proposal makes paid listing immediately possible, so pre-vote assurance is the exact-bytes fork simulation (`test/fork/ForkOneProposal.t.sol`) plus the executor's retained pre-execution readbacks. A misbound adapter must be replaced before accepting fees, not rebound later.

## Production controller composition — separate DAO-controlled router

The composition specification is selected; router implementation/address, review, governance approval and activation remain OPEN. Define C as raw GaugeController `0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB`, D as DAO executor `0x40907540d8a6C65c637785e8f8B742ae6b0b9968`, R as the separate router and L as the fresh lister. R/L are labels, not deployment pins.

### Supplied router contract and verification bindings

The router is candidate product, not a deployment claim. Before any seating vote becomes executable, the selected-deployment package must bind each field below for the actual instance; every value not yet chosen stays explicitly UNSELECTED (no probe addresses):

| Binding field | Requirement |
| --- | --- |
| R source and artifact | `contracts/GaugeControllerAdmin.sol`, exact pragma 0.8.30, zero imports; compiler/profile pinned to the release policy (default profile: Paris, optimizer enabled/200, viaIR=false); local full-byte reproduction of creation and runtime (metadata included), never explorer verification alone |
| Constructor and immutables | `(address controller_,address dao_)` nonpayable with the pinned C and D explicitly supplied; runtime independently bound to the artifact by full bytes with the embedded immutables patched, plus `controller()`/`dao()` readbacks and the two 20-byte literals located in the runtime |
| ABI/layout | Full compiled surface equals `docs/ABI.md` (constructor, 12 external functions, 5 events, 11 declared errors; no receive/fallback); storage: `isAdder` slot 0 mapping, `pendingControllerAdmin` slot 1 offset 0, `retired` slot 1 offset 20 — no lock word or other persistent field; ceilings runtime <=24,576 and initcode-with-two-address-arguments <=49,152 under both profiles |
| Initial-state readbacks | `pendingControllerAdmin()==0`, `retired()==false`, no grants beyond the approved set, deployer holds no authority; recorded at an explicit block/transaction identity with receipt/log identities |
| Adder enumeration | The complete granted-adder set is reconstructed from all `AdderSet` logs since deployment and re-read at the release pin; the mapping alone is not trusted history |
| Proposal/script bindings | The seating is one proposal: the single atomic six-tuple CallsScript (`scripts/deploy/onepropos/oneproposal.json` — controller commit/apply, R grant, both adapter binds, L unpause) binds the exact CallsScript bytes, per-action `(target, value=0, calldata)` tuples, proposal id, script hash and real executor/version, independently decoded before execution — not the template alone; handback/reseating proposals bind their own exact scripts the same way |
| Governance route | Current Voting/Agent/proxy/Kernel/ACL implementation and role reads at one fresh fixed block, with per-action `canPerform(V, EXECUTE_ROLE, [uint160(target), 0, uint32(selector)])` checks for every C/R/L target action |

Deployment operator identity, deploy nonce/salt, R address, adapter owners' binding transactions, the selected observation block for pre-production re-reads and all approvals above stay OPEN obligations; supplying them is separately authorized work, not this document.

### Verified live baseline

At chain 1 block `26490527`, hash `0x2d08e56a768c84718784469563bf0f89e1824e8bec675eae5c3570470fb53727`, timestamp `1795589567` (2026-11-25 06:52:47 UTC), C returned `admin()==D`, `future_admin()==D`, `n_gauge_types()==13` and `n_gauges()==1056`. `gauges(0)` returned `0x7ca5b0a2910B33e9759DC7dDB0413949071D7575`, whose `gauge_types` returned valid type zero; `gauge_types(0x0000000000000000000000000000000000000000)` reverted with empty data. The future-admin value is not proof of a new pending transfer; apply does not clear that slot. This observation pin does not replace the regression-fork anchor below or future pre-activation re-reads. All lister admissions select type 0; the thirteen pinned type multipliers are an upstream DAO administration fact, and every controller type — including type 0 — is governed by the DAO independently of this lister.

[Blockscout's source response](https://eth.blockscout.com/api/v2/smart-contracts/0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB) binds Vyper source SHA-256 `515270588d23b15b1aa0f3cd1f6bc17ddfbe0a972b6c65122f31313e29f1af94`: `add_gauge` at lines 289–324 gates on `assert msg.sender == self.admin` at line 297; both ownership steps at lines 128–148 require the incumbent admin; `add_type`, `change_type_weight` and `change_gauge_weight` are admin-only at lines 428, 444 and 480. Storage declarations at lines 68–109 and the complete source/ABI expose no native disciple/wrapper-election, epoch or budget authorization mechanism. Weight-accounting weeks are not wrapper-election epochs.

The service's deployed runtime matched pinned `eth_getCode` byte-for-byte: 12,013 bytes, Keccak-256 `0x655bec9519bc4e87c56bb2c54767c5ae6407f8be1b29140f5110c29d9607d42d`. The service reports partial verification (`is_partially_verified=true`, `is_fully_verified=false`, compiler `0.2.4+commit.7949850`); no fresh local Vyper reproduction or full creation verification is claimed. [Current Curve documentation](https://docs.curve.finance/protocol/gauge/whitelisting-gauge/) describes a per-gauge 7-day on-chain vote and 2,500 veCRV to create it; that is a documentation observation, not a new Voting-parameter read. The exact reads/source capture are owner-held and producible on demand.

### Required installation and continuing authority

- R has fixed canonical target C and exclusive DAO governance authority D, without independent deployer/manager control. Only D and adders explicitly admitted by D may register; initial delegated admission names exact L. D alone grants/revokes that capability. No lister, payer or other adder obtains administration, grant, upgrade or arbitrary-execution rights.
- L is freshly constructed with immutable `controller_=R`, owner D and its existing paused start. R implements `add_gauge(address,int128,uint256)`, `gauge_types(address)` and `n_gauge_types()` with synchronous canonical addition/read-through and whole-call rollback. Preserve actual gauge/type/weight: every lister addition arrives at type 0; paid weight zero; DAO-free owner-supplied weight. Both calls originate at R from L; do not impose zero on all L calls, do not clamp the type, and do not infer the outer caller. Preserve valid type zero and revert-on-absence; no shadow registry, queued addition or invented membership qualifies.
- D retains independent D→R→C addition without L's fee/validator/pause restrictions, plus DAO-only callable routes for raw `add_type`, `change_type_weight`, `change_gauge_weight`, `commit_transfer_ownership` and `apply_transfer_ownership` — before AND after a router-mediated handback retirement, and again after canonical reseating. Preserve raw default-argument overloads through matching router overloads or explicitly equivalent approved proposal payloads. No generic arbitrary-target executor is required in R. The lister gets no admin-forwarder, generic execution, new ownership method or controller setter.
- The incumbent D executes `C.commit_transfer_ownership(R)` then `C.apply_transfer_ownership()`, BOTH as D, inside the single atomic seating CallsScript together with `R.grant(L,true)`, both adapters' D-owned `setLister(L)` binds and `L.setPaused(false)`; pending R cannot perform the apply step, and there is no separate post-vote unpause. The governance package binds exact R/L deployment/configuration, D's exclusive control, L's adder grant and adapter bindings. "One-time" means the seating policy arrives as one atomic proposal. Post-installation `C.admin()==R`, NEVER L. D retains ultimate control through R, not a continuing direct raw-admin caller role.
- Preserve the DAO proposal process by updating its target/payload route to D→R→C. Old D→C admin calldata will fail after seating R. Inventory queued/in-flight proposals and execute before transition or explicitly reissue/migrate under DAO approval. No already-seated wrapper is assumed; independently evidenced external routes must be accounted for explicitly. Handback/replacement is D directing incumbent R through BOTH raw ownership steps. Handback to D restores direct DAO administration and permanently closes R's delegated add lane — stale grants never revive, including after reseating — while D's own administration through R (add/type/weight, generic execute, fresh commit/apply, onward handback) remains callable: this router is never mute to its immutable D while canonical C admin. Forced-admin storage edits are never an acceptable reseating proof. Retirement, reseating and handback never redirect immutable L or migrate escrow.
- Revoking L disables both lister admission lanes while retaining direct DAO registration/administration. Core pause alone disables only paid admission. Neither revocation, pause, retirement nor handback removes existing permanent registrations, gates existing escrow settlement (release, kill forfeiture or expiry forfeiture), supplies kill authority or creates a refund. The lister MUST NEVER be raw admin, even temporarily; a raw-pinned instance cannot be repaired by changing defaults.

### Activation evidence — controller-composition cells

These cells verify the concrete composition above, not an election under a nonexistent native wrapper mechanism. All remain OPEN. The deployment operator supplies selected-implementation evidence; governance approves the installation, retained powers and enablement alongside independent release authorities.

| Cell | Required evidence for C/D/R/L |
| --- | --- |
| W1 | Current fixed chain/block/hash/time; source/full runtime and roles for C, R and any actual governance/proxy components; fixed C target, D-only router control, exact L candidate/immutables and all authorized adders. Implementation/address selection and independent router review are required, not inferred from this specification. |
| W2 | Exact caller/target/selector/grant/grant-authority graph; ordered incumbent-D commit/apply installation, L grant, and funded paid positive simulation through L→R→C. Verify C's final admin is R, never L. The install/grant/bind/unpause arrive in one atomic seating script, so the executor's pre-execution readbacks (`C.admin()==D` and the two-step state at a fresh block immediately before execution) and the exact-bytes fork simulation `test/fork/ForkOneProposal.t.sol` are the owed pre-vote assurance. |
| W3 | DAO-free L admission with supplied weight (at type 0) AND independent DAO registration without L restrictions, including nonzero-type additions through D; actual authorized governance/proposal payload route, queued-proposal disposition, every raw type/weight admin operation and both handback steps remain reachable. No EOA impersonation of L/R substitutes for a callable route. |
| W4 | D-only grant/revoke; rejection of outsider/adder administration and unauthorized addition; after L revocation both L lanes fail while independent DAO additions/admin remain usable. Core pause is not router revocation. No fictional seated-wrapper certificate is required; account for any separately evidenced existing external route. |
| W5 | Paid immediate canonical typed membership at type 0, exact raw gauge/type/zero-weight call, raw NewGauge and gauge-count advance; DAO-free supplied-weight/readback in W3. Independently observe C rather than accept router-local claims. |
| W6 | Selected R's absence-revert encoding and canonical count/type/absence read-through, including zero type. Preserve the core's existing bare-catch occupancy rule; absence bytes alone prove no authorization. |
| W7 | Approve W1–W6/W8 simulations and independent FD/venue/operations gates; actual authorized deploy/bind/handoff/install/grant readbacks, current mutable roles and proposal continuity, then execution of the single atomic seating proposal (which contains the unpause) and post-execution state verification. |
| W8 | Disposable, explicitly unpaused, otherwise-valid funded pre-grant/revoked negative reaches R's real adder authorization frame; unauthorized R→C authority failure is separately attributed where applicable. Bind full fee/record/liability/membership/approval/receipt/event rollback. Pause/validator/binding failures or revert bytes alone do not prove authorization reachability. |

Selected-composition simulations and separate router review precede production installation/enablement approval. Actual authorized grants, deployment/bindings, ownership and role readbacks precede the seating vote. The seating proposal is one atomic CallsScript that seats both contracts and unpauses in the same vote; there is no separate post-vote unpause and no trial listing — the first listing through the system is a real listing funded by the project sponsor. Pre-vote assurance is the exact-bytes fork simulation (`test/fork/ForkOneProposal.t.sol`) plus the executor's retained pre-execution readback duties; the incumbent-admin requires inside tuples 1–2 are the script's own protection. No destructive live governance action is demanded merely to obtain a certificate. No viable reviewed installation or any missing mandatory cell means HOLD, with no claim of production DAO-free integration either. This documentation specifies the separate dependency but authorizes no router implementation or broadcast.

The fork `_seat` helper's impersonated raw-admin transfer and historical "production composition" label remain a raw-target REGRESSION ONLY, INVALID AS A PRODUCTION INTEGRATION TEMPLATE. Existing paid/absence/type-zero/count/rollback observations remain useful for their actual scope and prove no router, retained governance or handback. Tests, fixtures and native regression identities are unchanged; W1–W8 are separate deployment evidence, not additions to that census. Discovery of an actual deployed raw-pinned core or existing liability triggers the existing stop condition, not migration authority.

The same owner-held package retains the independent FeeDistributor allocator/eligibility/accounting obligation and the invariant-to-clause-to-implementation-to-evidence index. This correction changes no FD/venue certificate, economic term, escrow mechanism or release approval.

## Fixed regression-fork anchor

Chain1; block `26401019`; hash `0x55810b079923a14fb97ad548f5024f65530dbc4fb2357a38f41e13b3d27cb6d3`; timestamp `1794512471`.

`scripts/test-fork.sh` verifies the exact header over RPC before invoking Forge. Its endpoint override is MAINNET_RPC_URL, not a block override. The historical PublicNode endpoint can lack old-state access; an archive error is a failure, not empty code or a negative predicate. Blast's public mainnet endpoint was used for archived state in the preceding evidence. Recheck availability; do not silently repin or replace live contracts with fixture code.

Fork code/hash/role assertions and holder/DAO impersonations are in `test/fork/ForkFixture.sol` and the fork scenario files under `test/fork/`. These are simulations, not broadcast receipts, production seating or destination-delivery certificates.

## Trusted validator lineage and mutable policy

The prior source-verification record, preserved at Git commit `e18bee54c08832dd7fd6d0a11932290155bf9178`, binds these historical facts:

| Item | Historical observation |
| --- | --- |
| Validator predicate | `validateGauge(address)`, selector `0xe92cd3d3`; argument is the GAUGE |
| Validator runtime | 3,402 bytes; Keccak256 `0x2d684822a3f2bf6f99f902474289219041443a9d9cc94cbc28505050185016cd` |
| Validator owner | `0x40907540d8a6C65c637785e8f8B742ae6b0b9968` |
| One checked enabled manager | `0xc0DE00005F21Fa7846BA0EA2E3F2FC4F048a72C9` |
| Gauge-validation module | `0x999902533033Cc63c8128C501e307477932B742E` |
| Module runtime | 1,336 bytes; Keccak-256 `0xfc5562e86bbf44b97a41e6e1e1f578a396c0fd4a5aaac85805ef62630fca36ff` |
| SS-ng regular gauge factory | `0x6A8cbed756804B16E05E741eDaBd5cB544AE21bf`, module above, method 1 (direct LP; gauge `0x9f96B45A2ea3Fea791513aa3A7921d474105B23e`) |
| Legacy crypto factory | `0xF18056Bbd320E96A48e3Fbf8bC061322531aac99`, same module, method 2 (direct-or-pool LP via `minter`; gauge `0xfB389aCa09ddC676fC9D5aC3cfD2Cd133bf44E19`; distinct legacy LP `0x1AEa495539B514A5538878D3D3695c7AEDdC61F1` / minter pool `0x03470B57B05089EE40c651dAC9E0387F1f3cb46f`) |
| Ethereum root gauge factory | `0xabC000d88f23Bb45525E447528DBF656A9D55bf5`, same module, method 4 (factory-side `is_valid_gauge` attestation; candidate root gauge `0x4eD2ea51f31e226567D63cf009051E6e81c0aF97`) |
| Lending-vault gauge factory | `0xeA6876DDE9e3467564acBeE1Ed5bac88783205E0`, same module, method 3 (`gauge_for_vault` reverse binding; candidate vault gauge `0x173c8B67823a4F7d80cB4D2B4ef375c2137d70cd`, its vault reported by `lp_token()` as `0x878fC567D55fFc9c3f4ef45296b1b129bca06fe0` — re-read and bind, never fabricate) |

Source: https://github.com/wavey0x/curve-gauge-validator/blob/c1246600ef8aeea452ab0c849bf9135647ee8c4f/src/GaugeValidator.sol and adjacent GaugeValidationModuleV1.sol, reported reproduced from Solidity `0.8.28+commit.7893614a`, optimizer200, Cancun, remapping `forge-std/=lib/forge-std/src/`. This is a dependency-source anchor, not this repository's compiler policy; deployed-runtime/source/role matching remains a fresh dependency gate, not an inference from the repository name. Do not infer Curve-organization authorship or an AutoWrapper precedent from the address; the earlier `curvefi/automation` attribution was not corroborated.

Method semantics (validator-led reciprocal proof, not reimplemented in the core): method 1 requires a nonzero `gauge.lp_token()` and `factory.get_gauge(lp)==gauge`; method 2 permits the `lp.minter()->pool` route ONLY after a successful canonical-zero direct lookup, and a failed or malformed direct read must not activate fallback; method 3 binds `gauge.lp_token()->vault` through `factory.gauge_for_vault(vault)==gauge` — it does not authenticate a MetaRegistry pool or reconstruct an AMM's coins; method 4 is the selected root factory's `is_valid_gauge(gauge)` attestation with no LP/child/pool code dependency at all — an attestation scope for the destination-chain root, not a general proof of any pool. A named trusted factory without the reciprocal proof admits nothing.

The pointer is immutable in the lister, but upstream owner/managers may change policies — an authorized upstream change can alter future admissibility without changing this lister, and already-admitted listings are never revalidated at release or expiry. The one manager above is not an exhaustive role inventory. Review ManagerSet/FactoryPolicySet history and current relevant manager keys. Record owner, relevant managers, module, method and exact deployed proof per enabled family at release/activation. Verify each intended factory's module/method and actual reciprocal gauge predicate; a factory name or nonzero mapping alone does not pass.

Never substitute `validateProposalGauges(uint256)` (`0x2da285c4`), a proposal module, a pool, LP, factory or transaction deployer for the per-gauge predicate. The core's code check alone proves none of this. DAO-free listing does not query the checker; policy changes do not add a settlement gate to existing escrow.

## Current venue whitelist state (launch gate)

Recorded read-only policy observation at chain 1, block `26555445`, hash `0x4edf43a16459980e35cb843d6234020506ea211a9b17c2448310440153992d9e`, timestamp `1796371103`, endpoint `https://ethereum-rpc.publicnode.com`:

- CRM `0x53aD4Cd1F1e52DD02aa9FC4A8250A1b74F351CA2` returned canonical FALSE for `whitelistedPlatforms(0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9)`.
- The validator's root-factory policy returned the pinned module with method 4; the vault-factory policy returned that module with method 3; `validateGauge` returned canonical true for BOTH exact root/vault candidates above.

These are point-in-time policy reads, not a venue fork run, a code-reproduction certificate, a controller-absence proof or activation approval. A previously recorded read-only check at block `26549524` likewise showed a false whitelist with a `PlatformNotWhitelisted` createCampaign rejection. The older regression-fork pin `26401019` observed the destination whitelisted TRUE — historical readiness and current launch state are separate evidence. Consequence: launch at 100/0; any positive VoteMarket share requires the flip gate in `OPERATIONS.md`, verified live at a new fixed block.

## Re-verification procedure

Select one endpoint and explicit block. Record chain ID, block number/hash/timestamp before reading code and state; use that same block for every observation. The following read-only example preserves the regression anchor; deployment must use its separately selected current block.

```sh
RPC=https://eth-mainnet.public.blastapi.io
BLOCK=26401019
cast chain-id --rpc-url "$RPC"
cast block "$BLOCK" --json --rpc-url "$RPC"
cast code 0x888888c34a46d0b2A34e9204e5273208E670e784 --block "$BLOCK" --rpc-url "$RPC"
cast call 0x888888c34a46d0b2A34e9204e5273208E670e784 'owner()(address)' --block "$BLOCK" --rpc-url "$RPC"
cast call 0x888888c34a46d0b2A34e9204e5273208E670e784 'policyForFactory(address)(address,uint8)' 0xabC000d88f23Bb45525E447528DBF656A9D55bf5 --block "$BLOCK" --rpc-url "$RPC"
cast call 0x888888c34a46d0b2A34e9204e5273208E670e784 'policyForFactory(address)(address,uint8)' 0xeA6876DDE9e3467564acBeE1Ed5bac88783205E0 --block "$BLOCK" --rpc-url "$RPC"
cast call 0x888888c34a46d0b2A34e9204e5273208E670e784 'validateGauge(address)(bool)' 0x4eD2ea51f31e226567D63cf009051E6e81c0aF97 --block "$BLOCK" --rpc-url "$RPC"
cast call 0x888888c34a46d0b2A34e9204e5273208E670e784 'validateGauge(address)(bool)' 0x173c8B67823a4F7d80cB4D2B4ef375c2137d70cd --block "$BLOCK" --rpc-url "$RPC"
cast call 0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914 'token()(address)' --block "$BLOCK" --rpc-url "$RPC"
cast call 0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914 'is_killed()(bool)' --block "$BLOCK" --rpc-url "$RPC"
```

Additionally record/hash full runtime bytes and verified sources for each dependency and any proxy implementation; confirm crvUSD decimals18, controller ABI and authority, validator owner/managers/policy/module, the actual reciprocal predicate of each enabled gauge family (factory reports, `get_gauge`/`gauge_for_vault`/`is_valid_gauge` results for the real candidate) and real kill authorization. Full runtime hashes, not size or proxy shape alone, establish code identity. Validate literal addresses before lookup, never silently correct a malformed pin.

For the FD, record admin, can_checkpoint_token, last_token_time, token_last_balance, actual crvUSD balance and bounded-loop/cooldown source. Require public checkpoint availability for the ordinary lister, nonzero/nonfuture cursor, `now<=floor(t/604800)*604800+20*604800` and strict public eligibility `now>t+86400`. Shared-cursor contention can indefinitely delay settlement, for both forfeiture triggers. Stale zero-delta refresh and direct retry are governed by `OPERATIONS.md`; positive stale unaccounted money is not safely repaired by a claimed best-effort refresh.

## Deployment gates still open

Current pin/source/role and validator-policy verification per enabled family (including root/vault factory/module/method reads at a fresh block); current CRM whitelist state for any proposed positive VoteMarket share (launch posture 100/0 meanwhile); separately reviewed R implementation/address and DAO-approved installation of the concrete controller composition above, delivered as the one atomic seating proposal (controller commit/apply, R grant, both adapter binds, L unpause in a single CallsScript), including proposal-payload continuity, revocation, handback and the retired-router reseating/onward-handback rehearsal (L as raw admin remains prohibited); approved selected-composition simulations and actual authorized deployment/grant/binding/ownership readbacks verified before the seating vote becomes executable; Votium crvUSD acceptance and execution-round behavior; remote VoteMarket whitelist/MINIMUM_PERIODS and destination delivery whenever a positive share is proposed; funded real venue probes; committed ETH float; assigned operational roles; and a safe FD window. The seating carries no separate post-vote unpause and no funded trial listing: the first listing is a real listing funded by the project sponsor. No authority document, attestation commit or historical fork receipt closes these gates. Emergency kills remain independent authorized actions; a failing combined kill-and-confiscate batch would roll back the kill. Expiry forfeiture needs no kill, no venue and no permission beyond a passing caller — keep the FD checks above continuously current through every listing's twelfth week.
