// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";
import {VotiumAdapter} from "../../contracts/adapters/VotiumAdapter.sol";
import {VoteMarketAdapter} from "../../contracts/adapters/VoteMarketAdapter.sol";
import {IFeeDistributor} from "../../contracts/interfaces/IFeeDistributor.sol";
import {IIncentivePlatform} from "../../contracts/interfaces/IIncentivePlatform.sol";
import {DeployPinsBase, IRouterReads, ITokenProbe} from "./DeployPinsBase.sol";

/// @title DeployV3 — atomic deploy-and-bind batch for the accepted V3 candidate
/// @notice Foundry script (broadcast-capable later; this leg broadcasts
/// NOTHING) implementing docs/DEPLOYMENT-PINS.md "Constructor and binding
/// order": in ONE simulated batch, deploy `VotiumAdapter(crvUSD_,owner_,
/// votium_)`, then `VoteMarketAdapter(crvUSD_,owner_,campaignRemoteManager_,
/// votemarket_)`, then `CurveGaugeLister(owner_,crvUSD_,controller_,
/// feeDistributor_,platforms_,trustedGaugeValidator_)` with
/// `platforms_ = (freshVotiumAdapter, freshVoteMarketAdapter, votiumBps)`,
/// then execute each adapter's OWNER-path `setLister` binding exactly once
/// (write-once; a misbound adapter is replaced, never rebound), then read
/// back bindings, pins, config and paused-at-construction state.
/// @dev controller_ decision (deliberate, cited): the router R is NOT
/// deployed inside this batch. docs/DEPLOYMENT-PINS.md §Production
/// controller composition keeps "R implementation/address, review,
/// governance approval and activation ... OPEN", records "Deployment
/// operator identity, deploy nonce/salt, R address, adapter owners' binding
/// transactions ... stay OPEN obligations; supplying them is separately
/// authorized work, not this document", and closes with "This documentation
/// specifies the separate dependency but authorizes no router
/// implementation or broadcast." docs/OPERATIONS.md step 4 sequences it the
/// same way: "After R's implementation and installation package are reviewed
/// and approved, deploy/verify R with fixed C target and exclusive D control
/// BEFORE constructing L with controller_=R", under the "Complete
/// pre-apply rehearsal" clause. Accordingly R is packaged SEPARATELY
/// (scripts/deploy/DeployRouterR.s.sol) with its own pre-seat rehearsal
/// gate, and any run of this script whose pins still read
/// `"router": "UNSELECTED"` fails closed with the HOLD label before any
/// deploy path proceeds.
/// @dev Foundry batch semantics used here: the whole sequence must simulate
/// cleanly before ANY transaction is broadcast (all-or-nothing entry), the
/// adapters' write-once `setLister` plus the pre-read guard make the OWNER
/// bind execute exactly once per run (a re-run against already-bound fresh
/// adapters skips; any foreign binding aborts the batch), and
/// `post-deploy-attest.sh` re-asserts the full certified state read-only.
/// @dev Live broadcast posture: `run()` broadcasts the three deploys and —
/// only when the signing account itself is the adapters' owner — the two
/// bind transactions. The production pins keep owner_ = the CurveDAO Aragon
/// org D, whose transport is governance (Aragon CALL, not EOA signing): in
/// that posture `run()` deploys nothing-until-bindable is broken, emits the
/// exact `(target, value=0, calldata)` bind tuples for the DAO's one-time
/// binding transactions (docs/DEPLOYMENT-PINS.md: "Each adapter's actual
/// owner calls setLister once after the core exists"), and leaves
/// `governancePending=true` in the receipt; `post-deploy-attest.sh` then
/// fail-closes until the DAO has bound. `rehearse()` runs the identical
/// batch with the OWNER path executed via a scoped prank of D — LOCAL/FORK
/// REHEARSAL ONLY (anvil or --fork-url, NEVER --broadcast against mainnet),
/// which is what the offline conformance test drives.

contract DeployV3 is DeployPinsBase {
    /// @notice Ordered batch trace: strictly increasing seq with the stage
    /// name and the address it produced. The offline test asserts the exact
    /// order adapter -> adapter -> lister -> binds -> readback from these.
    event Step(uint256 indexed seq, string what, address at);
    /// @notice Human-readable progress/review note.
    event Note(string line);
    /// @notice The owner-bind obligations handed to the DAO route when the
    /// run's signer is not the adapter owner: complete
    /// `(target, value, calldata)` tuples, value fixed at 0, per
    /// docs/DEPLOYMENT-PINS.md proposal/script bindings.
    event GovernanceBindCalls(bytes callsScript);

    struct Batch {
        address votiumAdapter;
        address voteMarketAdapter;
        address lister;
        /// @notice True when this run executed the OWNER-path setLister for
        /// both adapters (EOA-signer or rehearsal path).
        bool boundInRun;
        /// @notice True when binds were handed to the adapter owner's
        /// governance route (adapter owner is not the run's signer).
        bool governancePending;
    }

    /// @notice Trace sequence counter, starts at 1 per fresh script run.
    uint256 public stepSeq;
    /// @notice Result of the most recent executeBatch on this instance.
    Batch public lastBatch;

    /// @notice Struct-form view of the last batch result (the auto-generated
    /// `lastBatch()` getter destructs the members).
    function batchView() external view returns (Batch memory) {
        return lastBatch;
    }
    /// @notice One batch per script instance; a re-run needs a fresh sim.
    bool public batchExecuted;

    // ------------------------------------------------------------------
    // Entry points
    // ------------------------------------------------------------------

    /// @notice Read-only pin re-verification. Runs code-exists / non-null
    /// getter probes against the connected RPC for EVERY pin and reports
    /// each cell; no state-changing call, no deploy. The deploy paths call
    /// this same battery first and fail closed on any mismatch.
    function check() external {
        Pins memory p = loadPins();
        _verifyPins(p);
        emit Note("h3deploy check: all pin re-verifications passed");
    }

    /// @notice Broadcast-capable entry (used later with
    /// `forge script ... --rpc-url ... --broadcast`, never in this leg).
    function run() external {
        Pins memory p = loadPins();
        _executeBatch(p, false);
    }

    /// @notice Path-parameterized variant of `run()` (same live posture).
    function runFrom(string memory path) external {
        Pins memory p = _loadPinsFrom(path);
        _executeBatch(p, false);
    }

    /// @notice Local/fork rehearsal entry: identical batch with the
    /// OWNER-path bind executed via a narrowly-scoped prank of the adapter
    /// owner. NEVER combine with --broadcast against mainnet: prank-based
    /// transactions cannot be signed by D's governance transport, and the
    /// production posture requires the real owner binding (OPERATIONS step
    /// 4). The offline conformance test drives this path.
    function rehearse() external {
        Pins memory p = loadPins();
        _executeBatch(p, true);
    }

    /// @notice Path-parameterized variant of `rehearse()`.
    function rehearseFrom(string memory path) external {
        Pins memory p = _loadPinsFrom(path);
        _executeBatch(p, true);
    }

    // ------------------------------------------------------------------
    // Pin re-verification (docs/DEPLOYMENT-PINS.md "Re-verification
    // procedure": code exists / non-null getters, one current block)
    // ------------------------------------------------------------------

    /// @dev Fail-closed battery; every require carries the cell label so
    /// `check()` output names the exact pin that moved. Code presence is a
    /// wiring guard, never authentication (constructor docs): full runtime
    /// hash, role and policy re-reads remain operator obligations recorded
    /// at a fresh fixed block before broadcast.
    function _verifyPins(Pins memory p) internal view {
        _requireChain(p);
        require(p.owner != address(0), "h3deploy: pins owner zero");

        require(p.crvUSD.code.length > 0, "h3deploy: pin no code crvUSD");
        require(ITokenProbe(p.crvUSD).decimals() == 18, "h3deploy: pin crvUSD decimals != 18");

        require(p.feeDistributor.code.length > 0, "h3deploy: pin no code feeDistributor");
        require(IFeeDistributor(p.feeDistributor).token() == p.crvUSD, "h3deploy: pin feeDistributor token != crvUSD");
        require(!IFeeDistributor(p.feeDistributor).is_killed(), "h3deploy: pin feeDistributor killed");

        // Validator: code-exists wiring guard (the product pins it exactly;
        // runtime hash / owner / per-family policy re-reads are the
        // DEPLOYMENT-PINS "Trusted validator lineage" obligations).
        require(p.validator.code.length > 0, "h3deploy: pin no code trustedGaugeValidator");

        require(p.votiumIngress.code.length > 0, "h3deploy: pin no code votiumIngress");
        require(p.campaignRemoteManager.code.length > 0, "h3deploy: pin no code campaignRemoteManager");
        // VoteMarket remote: nonzero only — verified on chain 42161, never
        // by an L1 code lookup (docs/DEPLOYMENT-PINS.md VoteMarketAdapter).
        require(p.votemarketRemote != address(0), "h3deploy: pins votemarketRemote zero");

        require(p.canonicalController.code.length > 0, "h3deploy: pin no code canonicalController C");

        require(p.routerSelected, "h3deploy: HOLD - controller_ pin is UNSELECTED");
        require(p.router != address(0), "h3deploy: router zero while selected");
        require(p.router.code.length > 0, "h3deploy: pin no code router R");
        IRouterReads r = IRouterReads(p.router);
        require(r.controller() == p.canonicalController, "h3deploy: router fixed-C mismatch");
        require(r.dao() == p.owner, "h3deploy: router exclusive-D mismatch");
        require(r.pendingControllerAdmin() == address(0), "h3deploy: router pendingControllerAdmin nonzero");
        require(!r.retired(), "h3deploy: router retired");

        require(p.votiumBps == 10_000, "h3deploy: launch posture requires votiumBps 10000 (100/0)");
    }

    // ------------------------------------------------------------------
    // Atomic deploy-and-bind batch
    // ------------------------------------------------------------------

    /// @notice The batch body. One simulated all-or-nothing sequence: pin
    /// battery -> adapter -> adapter -> lister -> OWNER-path binds
    /// (exactly once each) -> certified-state readback. The offline test
    /// calls this directly with rehearsal pins.
    function _executeBatch(Pins memory p, bool allowOwnerPrank) internal returns (Batch memory b) {
        require(!batchExecuted, "h3deploy: batch already executed on this instance");
        // No deploy path proceeds before the live pin battery has passed.
        _verifyPins(p);

        stepSeq = 1;

        // (1) Fresh correctly pinned VotiumAdapter (pins doc order).
        vm.broadcast();
        VotiumAdapter votiumA = new VotiumAdapter(p.crvUSD, p.owner, p.votiumIngress);
        _step("deploy_votium_adapter", address(votiumA));

        // (2) Fresh correctly pinned VoteMarketAdapter (deployed and bound
        // even at zero share per the batch definition; its side is never
        // read, called or approved at 10000 bps).
        vm.broadcast();
        VoteMarketAdapter vmA = new VoteMarketAdapter(p.crvUSD, p.owner, p.campaignRemoteManager, p.votemarketRemote);
        _step("deploy_votemarket_adapter", address(vmA));

        // (3) The unchanged six-argument lister; owner D; paused start;
        // platforms are the two fresh adapters at the DAO-approved 100/0
        // launch split. No fee pull or approval happens in construction
        // (asserted in the readback below).
        vm.broadcast();
        CurveGaugeLister lister = new CurveGaugeLister(
            p.owner,
            p.crvUSD,
            p.router,
            p.feeDistributor,
            CurveGaugeLister.PlatformConfig(address(votiumA), address(vmA), p.votiumBps),
            p.validator
        );
        _step("deploy_lister", address(lister));

        // (4) OWNER-path setLister binding, exactly once per adapter.
        bool boundInRun;
        bool governancePending;
        (boundInRun, governancePending) =
            _bindAdapters(p, address(lister), address(votiumA), address(vmA), allowOwnerPrank);
        b.boundInRun = boundInRun;
        b.governancePending = governancePending;

        // (5) Read back bindings, pins, config and construction state
        // (OPERATIONS step 4: "read back bindings, token/ingress pins, all
        // core immutables and future platform config").
        _readbackCertifiedState(p, address(lister), address(votiumA), address(vmA), boundInRun, governancePending);
        _step("readback_certified_state", address(lister));

        b.votiumAdapter = address(votiumA);
        b.voteMarketAdapter = address(vmA);
        b.lister = address(lister);
        lastBatch = b;
        batchExecuted = true;

        string memory receiptPath = vm.envOr("DEPLOY_RECEIPT_FILE", "");
        if (bytes(receiptPath).length > 0) {
            vm.writeFile(receiptPath, _receiptJson(p, b));
            emit Note("h3deploy: deployment receipt written");
        }
    }

    /// @dev Each adapter's actual owner calls setLister once after the core
    /// exists (docs/DEPLOYMENT-PINS.md binding order). Write-once contract:
    /// pre-read zero -> bind via the owner path; pre-read == L -> already
    /// bound exactly once, skip (idempotent resume); pre-read foreign ->
    /// abort: "A misbound adapter must be replaced before accepting fees,
    /// not rebound later." When the run's signer is not the owner (the
    /// DAO-org production posture), emit the exact bind tuples for the
    /// owner's one-time governance transactions instead of faking them.
    function _bindAdapters(Pins memory p, address l, address a1, address a2, bool allowOwnerPrank)
        internal
        returns (bool boundInRun, bool governancePending)
    {
        address signer = tx.origin;
        bool ownerSigns = (signer == p.owner) || allowOwnerPrank;

        address n1 = IIncentivePlatform(a1).lister();
        address n2 = IIncentivePlatform(a2).lister();
        require(n1 == address(0) || n1 == l, "h3deploy: votium adapter misbound - replace, never rebind");
        require(n2 == address(0) || n2 == l, "h3deploy: votemarket adapter misbound - replace, never rebind");

        if (!ownerSigns) {
            // Contract-owner posture: hand the single bind per adapter to
            // the actual owner's authorized route; never bind from the
            // deployer.
            _emitGovernanceBinds(a1, a2, l);
            emit Note("h3deploy: binds handed to adapter owner governance route (one setLister per adapter)");
            _step("bind_votium_adapter_governance", a1);
            _step("bind_votemarket_adapter_governance", a2);
            return (false, true);
        }

        if (n1 == address(0)) {
            if (allowOwnerPrank) vm.startPrank(p.owner);
            else vm.broadcast();
            VotiumAdapter(a1).setLister(l);
            if (allowOwnerPrank) vm.stopPrank();
        }
        _step("bind_votium_adapter", a1);
        if (n2 == address(0)) {
            if (allowOwnerPrank) vm.startPrank(p.owner);
            else vm.broadcast();
            VoteMarketAdapter(payable(a2)).setLister(l);
            if (allowOwnerPrank) vm.stopPrank();
        }
        _step("bind_votemarket_adapter", a2);
        return (true, false);
    }

    /// @dev (target, value=0, calldata) tuple encoding for the DAO
    /// CallsScript binding; value is explicitly zero per the pins doc.
    function _callTuple(address target, uint256 value, bytes memory data) internal pure returns (bytes memory) {
        return abi.encode(target, value, data);
    }

    function _emitGovernanceBinds(address a1, address a2, address l) private {
        bytes memory cd = abi.encodeWithSignature("setLister(address)", l);
        emit GovernanceBindCalls(abi.encodePacked(_callTuple(a1, 0, cd), _callTuple(a2, 0, cd)));
    }

    /// @dev The certified-state battery asserted post-batch (mirrored
    /// read-only over RPC by post-deploy-attest.sh).
    function _readbackCertifiedState(
        Pins memory p,
        address l,
        address a1,
        address a2,
        bool boundInRun,
        bool governancePending
    ) internal view {
        CurveGaugeLister lister = CurveGaugeLister(payable(l));
        // Paused-at-construction must hold; the core starts paused and only
        // the owner unpauses after every activation gate.
        require(lister.paused(), "h3deploy: readback not paused");
        require(lister.owner() == p.owner, "h3deploy: readback lister owner != D");
        require(lister.crvUSD() == p.crvUSD, "h3deploy: readback lister crvUSD pin");
        require(lister.controller() == p.router, "h3deploy: readback lister controller != R");
        require(lister.feeDistributor() == p.feeDistributor, "h3deploy: readback lister FD pin");
        require(lister.trustedGaugeValidator() == p.validator, "h3deploy: readback lister validator pin");

        CurveGaugeLister.PlatformConfig memory cfg = lister.getPlatformConfig();
        require(cfg.votium == a1, "h3deploy: readback platform config votium");
        require(cfg.voteMarket == a2, "h3deploy: readback platform config voteMarket");
        require(cfg.votiumBps == 10_000, "h3deploy: readback launch split != 100/0");

        require(VotiumAdapter(payable(a1)).owner() == p.owner, "h3deploy: readback votium adapter owner != D");
        require(VoteMarketAdapter(payable(a2)).owner() == p.owner, "h3deploy: readback vm adapter owner != D");
        require(VotiumAdapter(payable(a1)).rewardToken() == p.crvUSD, "h3deploy: readback votium rewardToken");
        require(VoteMarketAdapter(payable(a2)).rewardToken() == p.crvUSD, "h3deploy: readback vm rewardToken");
        if (boundInRun) {
            require(IIncentivePlatform(a1).lister() == l, "h3deploy: readback votium not bound to L");
            require(IIncentivePlatform(a2).lister() == l, "h3deploy: readback vm not bound to L");
        } else {
            require(
                governancePending && IIncentivePlatform(a1).lister() == address(0)
                    && IIncentivePlatform(a2).lister() == address(0),
                "h3deploy: readback bind state neither bound nor pending"
            );
        }

        // Economic constants of the accepted candidate (release-bound; any
        // drift means the artifact is not the certified candidate).
        require(lister.FEE() == 10_000e18, "h3deploy: readback FEE");
        require(lister.QUARTER() == 2_500e18, "h3deploy: readback QUARTER");
        require(lister.EPOCHS() == 4, "h3deploy: readback EPOCHS");
        require(lister.BPS() == 10_000, "h3deploy: readback BPS");
        require(lister.WEEK() == 604_800, "h3deploy: readback WEEK");
        require(lister.EXPIRY() == 7_257_600, "h3deploy: readback EXPIRY");
        require(lister.LISTING_GAUGE_TYPE() == 0, "h3deploy: readback LISTING_GAUGE_TYPE");

        // Construction performed no fee pull or approval (H3-M06 witness).
        require(ITokenProbe(p.crvUSD).balanceOf(l) == 0, "h3deploy: readback lister custody nonzero");
        require(ITokenProbe(p.crvUSD).allowance(l, a1) == 0, "h3deploy: readback lister->votium approval nonzero");
        require(ITokenProbe(p.crvUSD).allowance(l, a2) == 0, "h3deploy: readback lister->vm approval nonzero");
    }

    function _step(string memory what, address at) internal {
        emit Step(stepSeq, what, at);
        stepSeq += 1;
    }

    // ------------------------------------------------------------------
    // Receipt (consumed by verify-on-etherscan.sh and post-deploy-attest.sh)
    // ------------------------------------------------------------------

    /// @dev Exact constructor-argument blobs (encoder order = the deployed
    /// calls) so verification reuses THE SAME arguments the batch used,
    /// never a re-derivation that could drift.
    function _ctorArgs(Pins memory p, Batch memory b) internal pure returns (bytes[4] memory args) {
        args[0] = abi.encode(p.crvUSD, p.owner, p.votiumIngress);
        args[1] = abi.encode(p.crvUSD, p.owner, p.campaignRemoteManager, p.votemarketRemote);
        args[2] = abi.encode(
            p.owner,
            p.crvUSD,
            p.router,
            p.feeDistributor,
            CurveGaugeLister.PlatformConfig(b.votiumAdapter, b.voteMarketAdapter, p.votiumBps),
            p.validator
        );
        args[3] = abi.encode(p.canonicalController, p.owner); // router (separate package)
    }

    function _receiptJson(Pins memory p, Batch memory b) internal view returns (string memory) {
        bytes[4] memory args = _ctorArgs(p, b);
        bytes memory acc;
        acc = abi.encodePacked(
            acc,
            "{\n",
            '  "candidate": "9f851eb (contracts/ byte-identical); package h3deploy",\n',
            '  "chain": ',
            vm.toString(p.chain),
            ",\n",
            '  "owner": "',
            vm.toString(p.owner),
            '",\n'
        );
        acc = abi.encodePacked(
            acc,
            '  "lister": "',
            vm.toString(b.lister),
            '",\n',
            '  "votiumAdapter": "',
            vm.toString(b.votiumAdapter),
            '",\n',
            '  "voteMarketAdapter": "',
            vm.toString(b.voteMarketAdapter),
            '",\n',
            '  "router": "',
            vm.toString(p.router),
            '",\n'
        );
        acc = abi.encodePacked(
            acc,
            '  "boundInRun": ',
            (b.boundInRun ? "true" : "false"),
            ",\n",
            '  "governancePending": ',
            (b.governancePending ? "true" : "false"),
            ",\n"
        );
        acc = abi.encodePacked(
            acc,
            '  "constructorArgs": {\n',
            '    "votiumAdapter": "',
            _hex(args[0]),
            '",\n',
            '    "voteMarketAdapter": "',
            _hex(args[1]),
            '",\n',
            '    "lister": "',
            _hex(args[2]),
            '"\n',
            "  }\n",
            "}"
        );
        return string(acc);
    }

    function _hex(bytes memory data) internal pure returns (string memory out) {
        bytes16 alphabet = "0123456789abcdef";
        bytes memory buf = new bytes(2 + data.length * 2);
        buf[0] = "0";
        buf[1] = "x";
        for (uint256 i = 0; i < data.length; i++) {
            buf[2 + i * 2] = alphabet[uint8(data[i]) >> 4];
            buf[3 + i * 2] = alphabet[uint8(data[i]) & 0x0f];
        }
        out = string(buf);
    }
}
