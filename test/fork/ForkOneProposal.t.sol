// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ForkFixture, IControllerVenue, FVm} from "./ForkFixture.sol";
import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";
import {VotiumAdapter} from "../../contracts/adapters/VotiumAdapter.sol";
import {VoteMarketAdapter} from "../../contracts/adapters/VoteMarketAdapter.sol";
import {GaugeControllerAdmin} from "../../contracts/GaugeControllerAdmin.sol";

/// @dev h3oneprop cheatcode subset (new declarations; shared interfaces are
/// not edited). Same dispatcher, distinct contract identity.
interface OnePropVm {
    function setNonce(address account, uint64 newNonce) external;
    function load(address account, bytes32 slot) external view returns (bytes32);
    function store(address account, bytes32 slot, bytes32 value) external;
    function parseJsonString(string memory json, string memory key) external pure returns (string memory);
}

/// @dev Voting observation/execution surface (mirrors the deployed Aragon
/// Voting app used by the retained F09/F10 transport witnesses).
interface IOnePropVoting {
    function token() external view returns (address);
    function minBalance() external view returns (uint256);
    function minTime() external view returns (uint64);
    function votesLength() external view returns (uint256);
    function lastCreateVoteTimes(address) external view returns (uint64);
    function getVote(uint256)
        external
        view
        returns (bool, bool, uint64, uint64, uint64, uint64, uint256, uint256, uint256, bytes memory);
    function canExecute(uint256) external view returns (bool);
    function newVote(bytes calldata, string calldata, bool, bool) external returns (uint256);
    function vote(uint256, bool, bool) external;
    function executeVote(uint256) external;
    function getEVMScriptExecutor(bytes calldata) external view returns (address);
}

interface IOnePropRegistry {
    function getScriptExecutor(bytes calldata script) external view returns (address);
}

interface IOnePropEscrow {
    function balanceOf(address, uint256) external view returns (uint256);
    function balanceOfAt(address, uint256) external view returns (uint256);
    function totalSupplyAt(uint256) external view returns (uint256);
}

/// @title ForkOneProposalSpec
/// @notice h3oneprop (operator ruling 2026-12-11, fact #2276): the seating
/// happens as ONE proposal — both contracts seated AND unpaused in the same
/// atomic CallsScript; no separate post-vote unpause; no trial listing, the
/// first listing is a real listing funded by the project sponsor.
///
/// This witness executes the EXACT recorded seating CallsScript bytes from
/// scripts/deploy/onepropos/oneproposal.json at the pinned regression block
/// through the REAL deployed Aragon transport
/// (Voting -> EVMScriptRegistry -> CallsScript executor -> Agent), driven by
/// a D-impersonated executor, and proves:
///   ONP-01 end state after one atomic execution:
///          C.admin == R, R grants L, VotiumAdapter.lister == L,
///          VoteMarketAdapter.lister == L, L paused == false;
///   ONP-02 sabotage (one tampered tuple — the Votium bind tuple retargeted
///          at the WRONG adapter) reverts the WHOLE script with every prior
///          state cell unchanged, and the exact bubbled cause is the
///          VoteMarketAdapter ListerAlreadySet rejection, not a transport
///          authentication failure.
///
/// Disclosed simulation mechanics (identical to the retained F09/F10
/// transport witnesses): the four production addresses carried no code at
/// the pinned block (they were deployed 2026-12-11, after the pin), so the
/// test replays the RECORDED production CREATE transactions (same deployer,
/// same nonces, same constructor arguments) to seat them at the exact live
/// addresses; one disclosed funded-holder storage seed closes ballot quorum
/// (the escrow user_point shape is written, then read back through the
/// public balanceOfAt — never a vote tally, ACL role or admin slot edit);
/// the clock is warped past the vote window; executeVote is sent by the
/// D-impersonated executor. All governance contracts — Voting, the script
/// registry, the CallsScript executor and the Agent — are the real pinned
/// deployments. Fork simulation only: no broadcast, no production authority.
abstract contract ForkOneProposalSpec is ForkFixture {
    OnePropVm internal constant op = OnePropVm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    /// @dev The recorded real addresses (docs/DEPLOYMENT-PINS.md).
    address internal constant ONP_ROUTER = 0x81Bce669b6c72A46A9EEE42525eF7D1B32BEF6F8;
    address internal constant ONP_LISTER = 0x2066A0fe141218e05e0e559351C8DF887D9Ae5C5;
    address internal constant ONP_VOTIUM_ADAPTER = 0x8EAcC36f6C20C3c8c2317F3cef20d7C5E327dc2c;
    address internal constant ONP_VEMKT_ADAPTER = 0x31E30107A136E941567612105E7Fc8D988FA0E7c;

    /// @dev Recorded production deployment reproduction inputs.
    address internal constant ONP_PROD_DEPLOYER = 0x7c5EFe88EDEBA12DC87c8Ea36B6b3eca6070E43f;
    uint64 internal constant ONP_DEPLOY_NONCE_BASE = 345; // 0x159 (R), +1 VA, +1 VMA, +1 L

    /// @dev Real governance transport pins at the regression header (same
    /// deployed apps the F09/F10 witnesses traverse).
    address internal constant ONP_VOTING = 0xE478de485ad2fe566d49342Cbd03E49ed7DB3356;
    address internal constant ONP_REGISTRY = 0x1b13e8E7b85b2F92CA4436F98F88CE169f63D567;
    address internal constant ONP_CALLS_EXECUTOR = 0x5cEb19e1890f677c3676d5ecDF7c501eBA01A054;
    address internal constant ONP_CRV_VOTING_TOKEN = 0x5f3b5DfEb7B28CDbD7FAba78963EE202a494e2A2;
    address internal constant ONP_HISTORIC_HOLDER = 0xf7Bd34Dd44B92fB2f9C3D2e31aAAd06570a853A6;

    /// @dev Agent.execute(address,uint256,bytes) selector, re-verified with
    /// `cast sig 'execute(address,uint256,bytes)'`.
    bytes4 internal constant ONP_AGENT_EXECUTE_SELECTOR = 0xb61d27f6;

    /// @dev Canonical binding of the executed bytes to the committed
    /// artifact. The script hash was produced from the cast-sig selectors by
    /// scripts/deploy/onepropos/encode_oneproposal.py and cross-checked
    /// independently against `cast keccak` of the recorded script bytes.
    string internal constant ONP_ARTIFACT_PATH = "scripts/deploy/onepropos/oneproposal.json";
    string internal constant ONP_SCRIPT_HASH_STRING =
        "0xd309b17897717ac4b901d6da5fdbee3c9e369a0112ca1f765ae160e7040d0fae";

    /// @dev Event shapes observed through the transport and the four product
    /// surfaces (full topics + exact data, not topic0 counts).
    bytes32 internal constant ONP_T_COMMIT_OWNERSHIP = keccak256("CommitOwnership(address)");
    bytes32 internal constant ONP_T_APPLY_OWNERSHIP = keccak256("ApplyOwnership(address)");
    bytes32 internal constant ONP_T_ADDER_SET = keccak256("AdderSet(address,bool)");
    bytes32 internal constant ONP_T_LISTER_SET = keccak256("ListerSet(address)");
    bytes32 internal constant ONP_T_PAUSE_SET = keccak256("PauseSet(bool)");
    bytes32 internal constant ONP_T_AGENT_EXECUTE = keccak256("Execute(address,address,uint256,bytes)");
    bytes32 internal constant ONP_T_SCRIPT_RESULT = keccak256("ScriptResult(address,bytes,bytes,bytes)");
    bytes32 internal constant ONP_T_LOG_SCRIPT_CALL = keccak256("LogScriptCall(address,address,address)");
    bytes32 internal constant ONP_T_EXECUTE_VOTE = keccak256("ExecuteVote(uint256)");

    /// @dev Escrow user_point map bases (Vyper 0.2.x base-first maps; same
    /// shape the retained funded-holder simulation witness derives live).
    uint256 internal constant ONP_ESCROW_USER_POINTS_BASE = 5;
    uint256 internal constant ONP_ESCROW_USER_EPOCH_BASE = 6;

    struct OnpAction {
        address scriptTarget;
        bytes outerCalldata;
        address innerTarget;
        bytes innerCalldata;
    }

    struct OnpDeployment {
        GaugeControllerAdmin router;
        VotiumAdapter va;
        VoteMarketAdapter vma;
        CurveGaugeLister lister;
    }

    // ------------------------------------------------------------------
    // ONP-01 — the exact seating script passes through the real transport
    // ------------------------------------------------------------------

    function test_Fork_OneProposalSeatingScriptExecutesAtomically() public {
        _freshFork();
        _onpAssertProductionAbsenceAtPin();
        OnpDeployment memory d = _onpReplayProductionDeployment();
        _onpAssertPreVoteStateCells(d);

        // The committed artifact bytes and the independently typed
        // construction are the SAME script, and it resolves to the pinned
        // CallsScript executor in the real registry.
        bytes memory typedScript = _onpTypedScript();
        bytes memory artifactScript = _onpScriptFromArtifact();
        require(keccak256(artifactScript) == keccak256(typedScript), "H3ONEPROP artifact == typed script");
        require(keccak256(artifactScript) == bytes32(_onpUnhex(ONP_SCRIPT_HASH_STRING)), "H3ONEPROP hash not pinned");
        require(
            IOnePropVoting(ONP_VOTING).getEVMScriptExecutor(artifactScript) == ONP_CALLS_EXECUTOR,
            "H3ONEPROP script resolves to the real CallsScript executor"
        );
        require(
            IOnePropRegistry(ONP_REGISTRY).getScriptExecutor(artifactScript) == ONP_CALLS_EXECUTOR,
            "H3ONEPROP registry binds the executor"
        );

        (uint256 voteId, FVm.Log[] memory logs) = _onpPassingBallot(artifactScript, "h3oneprop seating");

        // ---- ONP-01 end-state cells ----
        assertEq(_onpControllerAdmin(), ONP_ROUTER, "H3ONEPROP ONP-01 C.admin == R");
        assertEq(_onpControllerFutureAdmin(), ONP_ROUTER, "H3ONEPROP ONP-01 pending reads R at apply");
        assertTrue(d.router.isAdder(ONP_LISTER), "H3ONEPROP ONP-01 R grants L");
        assertEq(d.va.lister(), ONP_LISTER, "H3ONEPROP ONP-01 Votium adapter bound to L");
        assertEq(d.vma.lister(), ONP_LISTER, "H3ONEPROP ONP-01 VoteMarket adapter bound to L");
        assertFalse(d.lister.paused(), "H3ONEPROP ONP-01 L unpaused by the same proposal");
        assertEq(d.router.pendingControllerAdmin(), address(0), "H3ONEPROP R local pending untouched");
        assertFalse(d.router.retired(), "H3ONEPROP R active");

        // ---- transport and per-action payload bindings ----
        (,, uint64 startDate,,,,,,,) = IOnePropVoting(ONP_VOTING).getVote(voteId);
        require(block.timestamp == uint256(startDate) + 7 days + 1 hours, "H3ONEPROP ballot window observed");
        _onpRequireScriptResult(logs, artifactScript, "ScriptResult binds the exact executed bytes");
        _onpRequireScriptCalls(logs, 6, "one LogScriptCall per action, executor D-sent");
        OnpAction[] memory actions = _onpTypedActions();
        require(actions.length == 6, "H3ONEPROP six ordered tuples");
        for (uint256 i = 0; i < 6; ++i) {
            _onpRequireAgentExecuted(logs, actions[i], "Agent.Execute payload");
        }
        // Vyper 0.2.x logs are non-indexed: C carries the nominee in DATA
        // (same shape the retained F09 install bindings observe).
        _onpRequireLog1(
            logs, CONTROLLER, ONP_T_COMMIT_OWNERSHIP, bytes32(0), abi.encode(ONP_ROUTER), "CommitOwnership(R)"
        );
        _onpRequireLog1(
            logs, CONTROLLER, ONP_T_APPLY_OWNERSHIP, bytes32(0), abi.encode(ONP_ROUTER), "ApplyOwnership(R)"
        );
        _onpRequireLog1(
            logs,
            ONP_ROUTER,
            ONP_T_ADDER_SET,
            bytes32(uint256(uint160(ONP_LISTER))),
            abi.encode(true),
            "AdderSet(L,true)"
        );
        _onpRequireLog1(
            logs, ONP_VOTIUM_ADAPTER, ONP_T_LISTER_SET, bytes32(uint256(uint160(ONP_LISTER))), "", "ListerSet(L) votium"
        );
        _onpRequireLog1(
            logs, ONP_VEMKT_ADAPTER, ONP_T_LISTER_SET, bytes32(uint256(uint160(ONP_LISTER))), "", "ListerSet(L) vemkt"
        );
        _onpRequireLog1(logs, ONP_LISTER, ONP_T_PAUSE_SET, bytes32(0), abi.encode(false), "PauseSet(false)");
        require(_onpCountTopic0(logs, ONP_VOTING, ONP_T_EXECUTE_VOTE) == 1, "H3ONEPROP ExecuteVote observed");
    }

    // ------------------------------------------------------------------
    // ONP-02 — one tampered tuple reverts the whole script atomically
    // ------------------------------------------------------------------

    /// @dev Sabotage: tuple 4 (the Votium adapter write-once bind) is
    /// retargeted at the WRONG adapter (the VoteMarket adapter). Tuples 1–4
    /// then all succeed against live state (the wrong adapter gets bound by
    /// tuple 4), tuple 5 hits the VoteMarket adapter's write-once guard and
    /// reverts ListerAlreadySet — the bubbled cause is the product rejection
    /// itself, proving the transport accepted the actions and the script
    /// failed for the domain reason only. Every prior cell must roll back.
    function test_Fork_OneProposalSeatingScriptSabotageRevertsEntirely() public {
        _freshFork();
        _onpAssertProductionAbsenceAtPin();
        OnpDeployment memory d = _onpReplayProductionDeployment();
        _onpAssertPreVoteStateCells(d);

        OnpAction[] memory actions = _onpTypedActions();
        // Tamper tuple 4: same recorded payload, WRONG inner target — the
        // Votium bind action now hits the VoteMarket adapter.
        actions[3] = _onpAction(ONP_VEMKT_ADAPTER, _onpSetListerCalldata(VotiumAdapter.setLister.selector));
        require(
            keccak256(actions[3].outerCalldata) != keccak256(_onpTypedActions()[3].outerCalldata),
            "H3ONEPROP sabotage must change bytes"
        );
        bytes memory sabotaged = _onpCallsScript(actions);

        // The attempted inner call at the wrong adapter (tuple 5's exact
        // payload) is registered BEFORE the ballot runs, so the failing
        // cell cannot be credited to any other revert site.
        fvm.expectCall(ONP_VEMKT_ADAPTER, _onpSetListerCalldata(VoteMarketAdapter.setLister.selector));

        bytes memory wantRevert = abi.encodeWithSelector(VoteMarketAdapter.ListerAlreadySet.selector);
        _onpFailingBallot(sabotaged, "h3oneprop sabotage", wantRevert);

        // ---- every prior state cell unchanged ----
        assertEq(_onpControllerAdmin(), DAO, "H3ONEPROP ONP-02 C.admin still D");
        assertEq(_onpControllerFutureAdmin(), DAO, "H3ONEPROP ONP-02 rolled back before commit effect");
        assertFalse(d.router.isAdder(ONP_LISTER), "H3ONEPROP ONP-02 grant rolled back");
        assertEq(d.va.lister(), address(0), "H3ONEPROP ONP-02 votium bind unchanged");
        assertEq(d.vma.lister(), address(0), "H3ONEPROP ONP-02 wrong-adapter bind rolled back");
        assertTrue(d.lister.paused(), "H3ONEPROP ONP-02 L still paused");
        assertEq(d.router.pendingControllerAdmin(), address(0), "H3ONEPROP ONP-02 R pending unchanged");
        assertFalse(d.router.retired(), "H3ONEPROP ONP-02 R not retired");
    }

    // ------------------------------------------------------------------
    // artifact / script construction
    // ------------------------------------------------------------------

    /// @dev Replays the RECORDED production CREATEs (deployer
    /// 0x7c5efe88…, nonces 0x159..0x15c, constructor arguments exactly as
    /// recorded in scripts/deploy/pins.json / the deployment records) at the
    /// pinned block. The four addresses provably had no code there, so this
    /// is a reproduction of the live deployment, not a substitution of live
    /// contracts with fixture code.
    function _onpReplayProductionDeployment() internal returns (OnpDeployment memory d) {
        op.setNonce(ONP_PROD_DEPLOYER, ONP_DEPLOY_NONCE_BASE);

        fvm.prank(ONP_PROD_DEPLOYER);
        d.router = new GaugeControllerAdmin(CONTROLLER, DAO);
        require(address(d.router) == ONP_ROUTER, "H3ONEPROP router CREATE reproduction drifted");

        fvm.prank(ONP_PROD_DEPLOYER);
        d.va = new VotiumAdapter(CRVUSD, DAO, VOTIUM);
        require(address(d.va) == ONP_VOTIUM_ADAPTER, "H3ONEPROP votium adapter CREATE reproduction drifted");

        fvm.prank(ONP_PROD_DEPLOYER);
        d.vma = new VoteMarketAdapter(CRVUSD, DAO, CRM, VM_DESTINATION);
        require(address(d.vma) == ONP_VEMKT_ADAPTER, "H3ONEPROP vemkt adapter CREATE reproduction drifted");

        fvm.prank(ONP_PROD_DEPLOYER);
        d.lister = new CurveGaugeLister(
            DAO,
            CRVUSD,
            ONP_ROUTER,
            FEEDIST,
            CurveGaugeLister.PlatformConfig(ONP_VOTIUM_ADAPTER, ONP_VEMKT_ADAPTER, 10000),
            TRUSTED_VALIDATOR
        );
        require(address(d.lister) == ONP_LISTER, "H3ONEPROP lister CREATE reproduction drifted");
    }

    function _onpAssertProductionAbsenceAtPin() internal view {
        // Fail closed if the pin ever gains live code (a silent repin would
        // show up here before any fixture write touches these addresses).
        require(ONP_ROUTER.code.length == 0, "H3ONEPROP pin drifted: router already has code");
        require(ONP_VOTIUM_ADAPTER.code.length == 0, "H3ONEPROP pin drifted: votium adapter already has code");
        require(ONP_VEMKT_ADAPTER.code.length == 0, "H3ONEPROP pin drifted: vemkt adapter already has code");
        require(ONP_LISTER.code.length == 0, "H3ONEPROP pin drifted: lister already has code");
    }

    /// @dev Pre-vote readbacks: every cell the proposal will change is in
    /// its recorded pre-state, and the reproduced instances match the live
    /// configuration.
    function _onpAssertPreVoteStateCells(OnpDeployment memory d) internal view {
        assertEq(_onpControllerAdmin(), DAO, "H3ONEPROP pre-vote C.admin == D");
        assertEq(_onpControllerFutureAdmin(), DAO, "H3ONEPROP pre-vote C.future == D (stale history)");
        assertEq(d.router.controller(), CONTROLLER, "H3ONEPROP R fixed C target");
        assertEq(d.router.dao(), DAO, "H3ONEPROP R exclusive D control");
        assertFalse(d.router.isAdder(ONP_LISTER), "H3ONEPROP pre-vote L not yet granted");
        assertEq(d.lister.owner(), DAO, "H3ONEPROP L owner D");
        assertTrue(d.lister.paused(), "H3ONEPROP L starts paused");
        assertEq(d.lister.controller(), ONP_ROUTER, "H3ONEPROP L endpoint is R");
        assertEq(d.lister.crvUSD(), CRVUSD, "H3ONEPROP L token pin");
        assertEq(d.lister.feeDistributor(), FEEDIST, "H3ONEPROP L FD pin");
        assertEq(d.lister.trustedGaugeValidator(), TRUSTED_VALIDATOR, "H3ONEPROP L validator pin");
        CurveGaugeLister.PlatformConfig memory pc = d.lister.getPlatformConfig();
        assertEq(pc.votium, ONP_VOTIUM_ADAPTER, "H3ONEPROP L platform votium pin");
        assertEq(pc.voteMarket, ONP_VEMKT_ADAPTER, "H3ONEPROP L platform vemkt pin");
        assertEq(uint256(pc.votiumBps), 10000, "H3ONEPROP L launch split 10000");
        assertEq(d.va.owner(), DAO, "H3ONEPROP votium adapter owner D");
        assertEq(d.vma.owner(), DAO, "H3ONEPROP vemkt adapter owner D");
        assertEq(d.va.lister(), address(0), "H3ONEPROP votium bind pending");
        assertEq(d.vma.lister(), address(0), "H3ONEPROP vemkt bind pending");
    }

    function _onpControllerAdmin() internal view returns (address) {
        return IControllerVenue(CONTROLLER).admin();
    }

    function _onpControllerFutureAdmin() internal view returns (address) {
        return IControllerVenue(CONTROLLER).future_admin();
    }

    /// @dev The six ordered (target, value=0, calldata) tuples as recorded,
    /// each carried as an Agent-wrapped CallsScript action targeting D.
    function _onpTypedActions() internal pure returns (OnpAction[] memory actions) {
        actions = new OnpAction[](6);
        actions[0] = _onpAction(
            CONTROLLER, abi.encodeWithSelector(IControllerVenue.commit_transfer_ownership.selector, ONP_ROUTER)
        );
        actions[1] = _onpAction(CONTROLLER, abi.encodeWithSelector(IControllerVenue.apply_transfer_ownership.selector));
        actions[2] =
            _onpAction(ONP_ROUTER, abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, ONP_LISTER, true));
        actions[3] = _onpAction(ONP_VOTIUM_ADAPTER, _onpSetListerCalldata(VotiumAdapter.setLister.selector));
        actions[4] = _onpAction(ONP_VEMKT_ADAPTER, _onpSetListerCalldata(VoteMarketAdapter.setLister.selector));
        actions[5] = _onpAction(ONP_LISTER, abi.encodeWithSelector(CurveGaugeLister.setPaused.selector, false));
    }

    function _onpAction(address innerTarget, bytes memory innerCalldata) internal pure returns (OnpAction memory a) {
        a.scriptTarget = DAO; // every tuple runs as D (the Agent) — D-owned calls
        a.innerTarget = innerTarget;
        a.innerCalldata = innerCalldata;
        a.outerCalldata =
            abi.encodePacked(ONP_AGENT_EXECUTE_SELECTOR, abi.encode(innerTarget, uint256(0), innerCalldata));
    }

    function _onpSetListerCalldata(bytes4 selector_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(selector_, ONP_LISTER);
    }

    function _onpCallsScript(OnpAction[] memory actions) internal pure returns (bytes memory script) {
        script = abi.encodePacked(bytes4(0x00000001));
        for (uint256 i = 0; i < actions.length; ++i) {
            bytes memory a = actions[i].outerCalldata;
            require(a.length < 2 ** 32, "H3ONEPROP action length");
            bytes memory len = new bytes(4);
            len[0] = bytes1(uint8(a.length >> 24));
            len[1] = bytes1(uint8(a.length >> 16));
            len[2] = bytes1(uint8(a.length >> 8));
            len[3] = bytes1(uint8(a.length));
            script = abi.encodePacked(script, bytes20(actions[i].scriptTarget), len, a);
        }
    }

    function _onpTypedScript() internal pure returns (bytes memory) {
        return _onpCallsScript(_onpTypedActions());
    }

    /// @dev Reads the committed artifact and returns the EXACT recorded
    /// script bytes, binding the artifact's recorded hash string to the
    /// test's pinned constant.
    function _onpScriptFromArtifact() internal returns (bytes memory) {
        string memory json = vm.readFile(ONP_ARTIFACT_PATH);
        require(
            keccak256(bytes(op.parseJsonString(json, ".callsScript.scriptHash")))
                == keccak256(bytes(ONP_SCRIPT_HASH_STRING)),
            "H3ONEPROP artifact hash != pinned hash"
        );
        require(
            keccak256(bytes(op.parseJsonString(json, ".addresses.R")))
                == keccak256(bytes("0x81Bce669b6c72A46A9EEE42525eF7D1B32BEF6F8")),
            "H3ONEPROP artifact R address"
        );
        require(
            keccak256(bytes(op.parseJsonString(json, ".addresses.L")))
                == keccak256(bytes("0x2066A0fe141218e05e0e559351C8DF887D9Ae5C5")),
            "H3ONEPROP artifact L address"
        );
        return _onpUnhex(op.parseJsonString(json, ".callsScript.script"));
    }

    function _onpUnhex(string memory s) internal pure returns (bytes memory out) {
        bytes memory b = bytes(s);
        require(b.length % 2 == 0 && b[0] == 0x30 && (b[1] == 0x78 || b[1] == 0x58), "H3ONEPROP hex string");
        out = new bytes((b.length - 2) / 2);
        for (uint256 i = 2; i < b.length; i += 2) {
            out[(i - 2) / 2] = bytes1(uint8((_onpNib(b[i]) << 4) | _onpNib(b[i + 1])));
        }
    }

    function _onpNib(bytes1 c) internal pure returns (uint8) {
        uint8 v = uint8(c);
        if (v >= 48 && v <= 57) return v - 48;
        if (v >= 97 && v <= 102) return v - 87;
        if (v >= 65 && v <= 70) return v - 55;
        revert("H3ONEPROP hex digit");
    }

    // ------------------------------------------------------------------
    // ballots through the real transport
    // ------------------------------------------------------------------

    /// @dev One passing genuine ballot over the exact script bytes, executed
    /// by the D-impersonated executor. Returns the vote id and the complete
    /// recorded logs.
    function _onpPassingBallot(bytes memory script, string memory tag)
        internal
        returns (uint256 voteId, FVm.Log[] memory logs)
    {
        _onpHoldingsChecks(tag);
        uint256 votesBefore = IOnePropVoting(ONP_VOTING).votesLength();

        fvm.recordLogs();
        fvm.prank(ONP_HISTORIC_HOLDER);
        voteId = IOnePropVoting(ONP_VOTING).newVote(script, tag, false, false);
        require(voteId == votesBefore, "H3ONEPROP vote id");
        (,, uint64 startDate, uint64 snapshotBlock,,,,,,) = IOnePropVoting(ONP_VOTING).getVote(voteId);
        require(snapshotBlock == FORK_BLOCK - 1, "H3ONEPROP snapshot one below head");

        _onpCastYea(voteId, ONP_HISTORIC_HOLDER);
        address simHolder = actor(string(abi.encodePacked(tag, "-funded-sim-holder")));
        uint256 power = IOnePropEscrow(ONP_CRV_VOTING_TOKEN).totalSupplyAt(snapshotBlock);
        uint256 needed = power * 31 / 100;
        uint256 realYea = IOnePropEscrow(ONP_CRV_VOTING_TOKEN).balanceOfAt(ONP_HISTORIC_HOLDER, snapshotBlock);
        uint256 simBias = needed > realYea ? needed - realYea + 1 : 1;
        _onpFundSimulatedHolder(simHolder, simBias, FORK_TIMESTAMP - 60, FORK_BLOCK - 2);
        _onpCastYea(voteId, simHolder);

        fvm.warp(uint256(startDate) + 7 days + 1 hours);
        require(IOnePropVoting(ONP_VOTING).canExecute(voteId), "H3ONEPROP canExecute");
        fvm.prank(DAO); // D-impersonated executor drives the real transport
        IOnePropVoting(ONP_VOTING).executeVote(voteId);
        logs = fvm.getRecordedLogs();

        (, bool executed,,,,,,,,) = IOnePropVoting(ONP_VOTING).getVote(voteId);
        require(executed, "H3ONEPROP ballot consumed");
    }

    /// @dev One ballot whose script must revert with the exact bubbled
    /// cause; the executed flag and every state cell roll back atomically.
    function _onpFailingBallot(bytes memory script, string memory tag, bytes memory wantRevert)
        internal
        returns (uint256 voteId)
    {
        _onpHoldingsChecks(tag);
        fvm.prank(ONP_HISTORIC_HOLDER);
        voteId = IOnePropVoting(ONP_VOTING).newVote(script, tag, false, false);
        (,, uint64 startDate, uint64 snapshotBlock,,,,,,) = IOnePropVoting(ONP_VOTING).getVote(voteId);
        require(snapshotBlock == FORK_BLOCK - 1, "H3ONEPROP failing snapshot");

        _onpCastYea(voteId, ONP_HISTORIC_HOLDER);
        address simHolder = actor(string(abi.encodePacked(tag, "-funded-sim-holder")));
        uint256 power = IOnePropEscrow(ONP_CRV_VOTING_TOKEN).totalSupplyAt(snapshotBlock);
        uint256 needed = power * 31 / 100;
        uint256 realYea = IOnePropEscrow(ONP_CRV_VOTING_TOKEN).balanceOfAt(ONP_HISTORIC_HOLDER, snapshotBlock);
        uint256 simBias = needed > realYea ? needed - realYea + 1 : 1;
        _onpFundSimulatedHolder(simHolder, simBias, FORK_TIMESTAMP - 60, FORK_BLOCK - 2);
        _onpCastYea(voteId, simHolder);

        fvm.warp(uint256(startDate) + 7 days + 1 hours);
        require(IOnePropVoting(ONP_VOTING).canExecute(voteId), "H3ONEPROP failing canExecute");

        // enforce the exact bubbled cause, not any revert
        vm.expectRevert(wantRevert);
        fvm.prank(DAO); // D-impersonated executor drives the real transport
        IOnePropVoting(ONP_VOTING).executeVote(voteId);

        (, bool executed,,,,,,,,) = IOnePropVoting(ONP_VOTING).getVote(voteId);
        require(!executed, "H3ONEPROP failed ballot not consumed");
    }

    // ------------------------------------------------------------------
    // transport helpers (mirrors the retained F09/F10 shapes, new identity)
    // ------------------------------------------------------------------

    function _onpHoldingsChecks(string memory tag) internal view {
        require(IOnePropVoting(ONP_VOTING).token() == ONP_CRV_VOTING_TOKEN, "H3ONEPROP token pin");
        uint256 bal = IOnePropEscrow(ONP_CRV_VOTING_TOKEN).balanceOf(ONP_HISTORIC_HOLDER, FORK_TIMESTAMP);
        require(bal >= IOnePropVoting(ONP_VOTING).minBalance(), "H3ONEPROP historical holder funded");
        uint64 last = IOnePropVoting(ONP_VOTING).lastCreateVoteTimes(ONP_HISTORIC_HOLDER);
        require(
            uint256(block.timestamp) >= uint256(last) + uint256(IOnePropVoting(ONP_VOTING).minTime()),
            "H3ONEPROP create cooldown"
        );
        require(bytes(tag).length > 0, "H3ONEPROP tag");
    }

    /// @dev DISCLOSED FUNDED-HOLDER SIMULATION (same shape as the retained
    /// transport witnesses): seeds `who` with veCRV voting power strictly
    /// below the vote snapshot via the escrow's own user_point storage
    /// shape, read back through the public balanceOfAt. Vote tallies, ACL
    /// roles and controller admin slots are never edited.
    function _onpFundSimulatedHolder(address who, uint256 bias, uint256 ts, uint256 blk) internal {
        uint256 key = uint256(uint160(who));
        op.store(ONP_CRV_VOTING_TOKEN, bytes32(_onpEscrowSlot(key, ONP_ESCROW_USER_EPOCH_BASE)), bytes32(uint256(1)));
        uint256 arrBase =
            uint256(keccak256(abi.encodePacked(bytes32(_onpEscrowSlot(key, ONP_ESCROW_USER_POINTS_BASE)))));
        uint256 e1 = uint256(keccak256(abi.encodePacked(bytes32(arrBase + 1))));
        op.store(ONP_CRV_VOTING_TOKEN, bytes32(e1), bytes32(bias)); // bias
        op.store(ONP_CRV_VOTING_TOKEN, bytes32(e1 + 1), bytes32(0)); // slope
        op.store(ONP_CRV_VOTING_TOKEN, bytes32(e1 + 2), bytes32(ts)); // ts
        op.store(ONP_CRV_VOTING_TOKEN, bytes32(e1 + 3), bytes32(blk)); // blk
        require(
            IOnePropEscrow(ONP_CRV_VOTING_TOKEN).balanceOfAt(who, blk) == bias,
            "H3ONEPROP funded holder simulation not visible"
        );
    }

    function _onpEscrowSlot(uint256 key, uint256 base) internal pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked(bytes32(base), bytes32(key))));
    }

    function _onpCastYea(uint256 voteId, address voter) internal {
        uint256 voteData = uint256(voteId) | (uint256(1e18) << 192);
        fvm.prank(voter);
        IOnePropVoting(ONP_VOTING).vote(voteData, false, false);
    }

    /// @dev The deployed 0.4.24 Agent writes the trailing bytes field
    /// WITHOUT word padding (retained F09 ground truth): 96-byte heads
    /// [ethValue=0][offset=0x40] + [len][raw bytes].
    function _onpRequireAgentExecuted(FVm.Log[] memory logs, OnpAction memory action, string memory label)
        internal
        pure
    {
        bytes32[] memory topics = new bytes32[](3);
        topics[0] = ONP_T_AGENT_EXECUTE;
        topics[1] = bytes32(uint256(uint160(ONP_VOTING)));
        topics[2] = bytes32(uint256(uint160(action.innerTarget)));
        bytes memory wantData = abi.encodePacked(
            bytes32(0), bytes32(uint256(0x40)), bytes32(uint256(action.innerCalldata.length)), action.innerCalldata
        );
        require(_onpCountExactLog(logs, DAO, topics, wantData) == 1, string(abi.encodePacked("H3ONEPROP ", label, " ")));
    }

    function _onpRequireScriptResult(FVm.Log[] memory logs, bytes memory script, string memory label) internal pure {
        bytes32[] memory topics = new bytes32[](2);
        topics[0] = ONP_T_SCRIPT_RESULT;
        topics[1] = bytes32(uint256(uint160(ONP_CALLS_EXECUTOR)));
        require(
            _onpCountExactLog(logs, ONP_VOTING, topics, abi.encode(script, new bytes(0), new bytes(0))) == 1,
            string(abi.encodePacked("H3ONEPROP ", label))
        );
    }

    function _onpRequireScriptCalls(FVm.Log[] memory logs, uint256 actions, string memory label) internal pure {
        bytes32[] memory topics = new bytes32[](4);
        topics[0] = ONP_T_LOG_SCRIPT_CALL;
        topics[1] = bytes32(uint256(uint160(DAO))); // D-impersonated executor drove executeVote
        topics[2] = bytes32(uint256(uint160(ONP_VOTING)));
        topics[3] = bytes32(uint256(uint160(DAO))); // every action targets the Agent
        require(
            _onpCountExactLog(logs, ONP_VOTING, topics, "") == actions, string(abi.encodePacked("H3ONEPROP ", label))
        );
    }

    function _onpRequireLog1(
        FVm.Log[] memory logs,
        address emitter,
        bytes32 topic0,
        bytes32 topic1,
        bytes memory data,
        string memory label
    ) internal pure {
        bytes32[] memory topics = new bytes32[](topic1 == bytes32(0) ? 1 : 2);
        topics[0] = topic0;
        if (topics.length == 2) topics[1] = topic1;
        require(_onpCountExactLog(logs, emitter, topics, data) == 1, string(abi.encodePacked("H3ONEPROP ", label)));
    }

    function _onpCountExactLog(FVm.Log[] memory logs, address emitter, bytes32[] memory topics, bytes memory data)
        internal
        pure
        returns (uint256 hits)
    {
        bytes32 wantDataHash = keccak256(data);
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != emitter) continue;
            if (logs[i].topics.length != topics.length) continue;
            bool same = true;
            for (uint256 j = 0; j < topics.length; ++j) {
                if (logs[i].topics[j] != topics[j]) {
                    same = false;
                    break;
                }
            }
            if (!same) continue;
            if (keccak256(logs[i].data) != wantDataHash) continue;
            hits += 1;
        }
    }

    function _onpCountTopic0(FVm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic0) n += 1;
        }
    }
}
