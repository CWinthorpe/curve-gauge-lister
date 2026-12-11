// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {TestBase, Vm} from "./TestBase.sol";
import {CurveGaugeLister} from "../contracts/CurveGaugeLister.sol";
import {VotiumAdapter} from "../contracts/adapters/VotiumAdapter.sol";
import {VoteMarketAdapter} from "../contracts/adapters/VoteMarketAdapter.sol";
import {GaugeControllerAdmin} from "../contracts/GaugeControllerAdmin.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockFeeDistributor} from "../contracts/mocks/MockFeeDistributor.sol";
import {MockVotiumV2} from "../contracts/mocks/MockVotiumV2.sol";
import {MockCampaignRemoteManager} from "../contracts/mocks/MockCampaignRemoteManager.sol";
import {MockListingController} from "../contracts/mocks/MockListingController.sol";
import {AdapterOwnable} from "../contracts/libraries/AdapterOwnable.sol";
import {AlwaysTrueTrustedValidator} from "./mocks/TrustedFactoryMocks.sol";
import {DeployV3} from "../scripts/deploy/DeployV3.s.sol";
import {DeployRouterR} from "../scripts/deploy/DeployRouterR.s.sol";
import {IRouterReads} from "../scripts/deploy/DeployPinsBase.sol";

/// @dev Extended cheatcode surface for the deploy-package conformance test
/// (executor-owned, same dispatcher; mirrors the fork suite's FVm pattern).
interface H3Vm is Vm {
    function toString(address value) external view returns (string memory);
    function toString(uint256 value) external view returns (string memory);
    function writeFile(string calldata path, string calldata data) external;
    function setEnv(string calldata name, string calldata value) external;
    function getNonce(address account) external view returns (uint64);
    function parseJson(string calldata json, string calldata key) external view returns (string memory);
    function parseJsonAddress(string calldata json, string calldata key) external view returns (address);
    function parseJsonUint(string calldata json, string calldata key) external view returns (uint256);
    function parseJsonBool(string calldata json, string calldata key) external view returns (bool);
    function computeCreateAddress(address deployer, uint256 nonce) external view returns (address);
}

/// @dev FeeDistributor pin whose token() answer flips by caller identity:
/// the script's own pre-deploy battery (call from the script) sees the
/// certified pair, while the lister constructor's read (call from the
/// constructing lister) sees a foreign token, so batch step (3) fails AFTER
/// steps (1) and (2) created both adapters — the mid-batch rollback witness.
contract TamperingFeeDistributor {
    address internal immutable underlying;
    address internal immutable batteryCaller;

    constructor(address token_, address caller_) {
        underlying = token_;
        batteryCaller = caller_;
    }

    function token() external view returns (address) {
        if (msg.sender == batteryCaller) return underlying;
        return address(0xB00B);
    }

    function is_killed() external pure returns (bool) {
        return false;
    }

    function checkpoint_token() external {}

    function last_token_time() external pure returns (uint256) {
        return 0;
    }

    function token_last_balance() external pure returns (uint256) {
        return 0;
    }
}

/// @dev Canonical-C stand-in exposing the Vyper public getters the router
/// pre-seat battery reads (`admin`/`future_admin`).
contract AdminedController {
    address internal immutable _admin;
    address internal immutable _future;

    constructor(address admin_, address future_) {
        _admin = admin_;
        _future = future_;
    }

    function admin() external view returns (address) {
        return _admin;
    }

    function future_admin() external view returns (address) {
        return _future;
    }
}

/// @title H3DeployBatchTest — offline conformance for scripts/deploy/
/// @notice Proves, WITHOUT touching committed tests and without any network:
/// (1) the batch constructs VotiumAdapter -> VoteMarketAdapter ->
/// CurveGaugeLister in the docs/DEPLOYMENT-PINS.md constructor/binding
/// order (Step trace strictly increasing with the exact stage names and the
/// produced addresses); (2) each adapter's OWNER-path setLister binding
/// executes exactly once per run (write-once: a second bind reverts
/// ListerAlreadySet even for the owner, a non-owner bind reverts NotOwner);
/// (3) paused-at-construction holds together with the full certified-state
/// readback (owner D on the batch products, bindings to exactly the deployed
/// lister, 100/0 platform config, all pins, the economic constants, and no
/// fee pull/approval in construction); (4) the batch is atomic — an early
/// pin-battery failure never enters the batch, and a mid-batch fault rolls
/// the already-created adapters back to zero code and a pre-batch nonce;
/// (5) the router HOLD: while pins read `"router": "UNSELECTED"` /
/// `routerSelected: false`, DeployV3 fails closed before any deploy path
/// proceeds, and the separately packaged DeployRouterR refuses without the
/// pre-seat rehearsal confirmation, then deploys with initial-state
/// readbacks; (6) the committed pins.json equals the
/// docs/DEPLOYMENT-PINS.md pins verbatim; (7) the governance-pending posture
/// never fakes an owner bind.
/// @dev Drives the scripts' real entry points (rehearseFrom/runFrom/
/// checkFrom) against in-EVM mocks with the chain id forced to 1, exactly as
/// the committed fixtures do. Per-test pins files under cache/ avoid any
/// shared-file or environment races across parallel test execution.
contract H3DeployBatchTest is TestBase {
    H3Vm internal constant hvm = H3Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 internal constant T0 = 1_794_512_471; // regression-fork anchor ts
    uint256 internal constant GWEI = 1 gwei;
    address internal constant VM_L2 = 0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9;

    // docs/DEPLOYMENT-PINS.md verbatim pins, for the fidelity cell.
    address internal constant DOC_OWNER = 0x40907540d8a6C65c637785e8f8B742ae6b0b9968;
    address internal constant DOC_CRVUSD = 0xf939E0A03FB07F59A73314E73794Be0E57ac1b4E;
    address internal constant DOC_FD = 0xD16d5eC345Dd86Fb63C6a9C43c517210F1027914;
    address internal constant DOC_VALIDATOR = 0x888888c34a46d0b2A34e9204e5273208E670e784;
    address internal constant DOC_VOTIUM = 0x63942E31E98f1833A234077f47880A66136a2D1e;
    address internal constant DOC_CRM = 0x53aD4Cd1F1e52DD02aa9FC4A8250A1b74F351CA2;
    address internal constant DOC_VM_REMOTE = 0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9;
    address internal constant DOC_C = 0x2F50D538606Fa9EDD2B11E2446BEb18C9D5846bB;

    string internal constant ROUTER_HOLD_LABEL =
        "h3deploy: HOLD - complete the OPERATIONS Complete pre-apply rehearsal on the selected production bytecode first, then set ROUTER_PRESEAT_REHEARSAL_CONFIRMED=true";

    MockERC20 internal token;
    MockERC20 internal otherToken;
    MockFeeDistributor internal fd;
    MockFeeDistributor internal wrongFd;
    MockVotiumV2 internal votiumIngress;
    MockCampaignRemoteManager internal crm;
    MockListingController internal cMock;
    AlwaysTrueTrustedValidator internal validatorMock;
    GaugeControllerAdmin internal router;

    address internal dao = address(uint160(uint256(keccak256(bytes("h3deploy-dao")))));
    address internal stranger = address(uint160(uint256(keccak256(bytes("h3deploy-stranger")))));

    function setUp() public {
        vm.chainId(1);
        vm.warp(T0);
        token = new MockERC20(18);
        otherToken = new MockERC20(18);
        fd = new MockFeeDistributor(address(token), dao, T0);
        wrongFd = new MockFeeDistributor(address(otherToken), dao, T0);
        address[] memory allowed = new address[](1);
        allowed[0] = address(token);
        votiumIngress = new MockVotiumV2(allowed);
        address[] memory platforms = new address[](1);
        platforms[0] = VM_L2;
        crm = new MockCampaignRemoteManager(GWEI, platforms);
        cMock = new MockListingController(dao, int128(13));
        validatorMock = new AlwaysTrueTrustedValidator();
        // The separately packaged router posture: fixed C, exclusive D.
        router = new GaugeControllerAdmin(address(cMock), dao);
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _writePins(
        string memory path,
        string memory routerField,
        bool routerSelected,
        address feeDistributorPin,
        address canonicalCPin
    ) internal {
        bytes memory acc;
        acc = abi.encodePacked(
            acc,
            "{",
            '"chain": 1,',
            '"owner": "',
            hvm.toString(dao),
            '",',
            '"crvUSD": "',
            hvm.toString(address(token)),
            '",'
        );
        acc = abi.encodePacked(
            acc,
            '"feeDistributor": "',
            hvm.toString(feeDistributorPin),
            '",',
            '"trustedGaugeValidator": "',
            hvm.toString(address(validatorMock)),
            '",',
            '"votiumIngress": "',
            hvm.toString(address(votiumIngress)),
            '",'
        );
        acc = abi.encodePacked(
            acc,
            '"campaignRemoteManager": "',
            hvm.toString(address(crm)),
            '",',
            '"votemarketRemote": "',
            hvm.toString(VM_L2),
            '",',
            '"canonicalController": "',
            hvm.toString(canonicalCPin),
            '",'
        );
        acc = abi.encodePacked(
            acc,
            '"router": ',
            routerField,
            ",",
            '"routerSelected": ',
            (routerSelected ? "true" : "false"),
            ",",
            '"votiumBps": 10000',
            "}"
        );
        hvm.writeFile(path, string(acc));
    }

    function _selectedPins(string memory path) internal {
        _writePins(
            path, string(abi.encodePacked('"', hvm.toString(address(router)), '"')), true, address(fd), address(cMock)
        );
    }

    function _err(string memory label) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(bytes4(keccak256("Error(string)")), label);
    }

    /// @dev Extract the ordered (seq, what, at) trace from Step events,
    /// asserting seq increases strictly by one from 1 with nonzero stage
    /// addresses (the atomic-order witness).
    function _stepNames(DeployV3 s, Vm.Log[] memory logs) internal pure returns (string[] memory names) {
        bytes32 sig = keccak256("Step(uint256,string,address)");
        uint256 n;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(s) && logs[i].topics.length == 2 && logs[i].topics[0] == sig) n += 1;
        }
        names = new string[](n);
        uint256 k;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == address(s) && logs[i].topics.length == 2 && logs[i].topics[0] == sig) {
                (string memory what, address at) = abi.decode(logs[i].data, (string, address));
                uint256 seq = uint256(logs[i].topics[1]);
                require(seq == k + 1, "step seq must increase by one, starting at 1");
                require(bytes(what).length > 0, "step name empty");
                require(at != address(0), "step address zero");
                names[k] = what;
                k += 1;
            }
        }
    }

    // ------------------------------------------------------------------
    // (1)(2)(3) Batch order, exactly-once OWNER bind, certified state
    // ------------------------------------------------------------------

    function test_Batch_OrderOnceBinding_CertifiedState() public {
        string memory path = "cache/h3deploy-pins-order.json";
        _selectedPins(path);
        DeployV3 s = new DeployV3();
        vm.recordLogs();
        s.rehearseFrom(path);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        DeployV3.Batch memory b = s.batchView();
        assertTrue(b.boundInRun, "owner-path binds executed in run");
        assertFalse(b.governancePending, "governance path not taken under rehearsal");
        assertTrue(s.batchExecuted(), "batch executed flag");

        string[] memory names = _stepNames(s, logs);
        require(names.length == 6, "expected six batch steps");
        require(
            keccak256(bytes(names[0])) == keccak256(bytes("deploy_votium_adapter"))
                && keccak256(bytes(names[1])) == keccak256(bytes("deploy_votemarket_adapter"))
                && keccak256(bytes(names[2])) == keccak256(bytes("deploy_lister"))
                && keccak256(bytes(names[3])) == keccak256(bytes("bind_votium_adapter"))
                && keccak256(bytes(names[4])) == keccak256(bytes("bind_votemarket_adapter"))
                && keccak256(bytes(names[5])) == keccak256(bytes("readback_certified_state")),
            "batch order must be adapter, adapter, lister, bind, bind, readback"
        );

        // Constructed products carry the certified configuration.
        CurveGaugeLister l = CurveGaugeLister(payable(b.lister));
        VotiumAdapter a1 = VotiumAdapter(payable(b.votiumAdapter));
        VoteMarketAdapter a2 = VoteMarketAdapter(payable(b.voteMarketAdapter));
        assertTrue(l.paused(), "paused-at-construction must hold");
        assertEq(l.owner(), dao, "lister owner == D");
        assertEq(a1.owner(), dao, "votium adapter owner == D");
        assertEq(a2.owner(), dao, "votemarket adapter owner == D");
        assertEq(a1.lister(), b.lister, "votium bound to exactly the deployed lister");
        assertEq(a2.lister(), b.lister, "votemarket bound to exactly the deployed lister");
        assertEq(l.crvUSD(), address(token), "lister crvUSD pin");
        assertEq(l.controller(), address(router), "lister controller == separately packaged R");
        assertEq(l.feeDistributor(), address(fd), "lister FD pin");
        assertEq(l.trustedGaugeValidator(), address(validatorMock), "lister validator pin");
        assertEq(a1.rewardToken(), address(token), "votium rewardToken pin");
        assertEq(a2.rewardToken(), address(token), "votemarket rewardToken pin");

        CurveGaugeLister.PlatformConfig memory cfg = l.getPlatformConfig();
        assertEq(cfg.votium, b.votiumAdapter, "config votium == fresh adapter");
        assertEq(cfg.voteMarket, b.voteMarketAdapter, "config voteMarket == fresh adapter");
        assertEq(uint256(cfg.votiumBps), 10_000, "launch split 100% Votium / 0% VoteMarket");

        assertEq(l.FEE(), 10_000e18, "fee constant 10000e18");
        assertEq(l.QUARTER(), 2_500e18, "weekly tranche 2500e18");
        assertEq(l.EPOCHS(), 4, "epochs");
        assertEq(l.BPS(), 10_000, "bps denominator");
        assertEq(l.WEEK(), 604_800, "cadence week");
        assertEq(l.EXPIRY(), 7_257_600, "expiry constant 12 weeks");
        assertEq(int128(l.LISTING_GAUGE_TYPE()), 0, "listing gauge type 0");

        // No fee pull or approval performed in construction (H3-M06).
        assertEq(token.balanceOf(b.lister), 0, "no escrow at construction");
        assertEq(token.allowance(b.lister, b.votiumAdapter), 0, "no votium approval at construction");
        assertEq(token.allowance(b.lister, b.voteMarketAdapter), 0, "no votemarket approval at construction");

        // (2) exactly once: the write-once bind cannot be repeated by D.
        vm.prank(dao);
        vm.expectRevert(VotiumAdapter.ListerAlreadySet.selector);
        a1.setLister(address(0xdead));
        vm.prank(dao);
        vm.expectRevert(VoteMarketAdapter.ListerAlreadySet.selector);
        a2.setLister(address(0xdead));

        // A second rehearse on the same instance cannot double-bind.
        vm.expectRevert(_err("h3deploy: batch already executed on this instance"));
        s.rehearseFrom(path);
    }

    function test_Bind_NonOwnerPath_Rejected() public {
        string memory path = "cache/h3deploy-pins-nonowner.json";
        _selectedPins(path);
        DeployV3 s = new DeployV3();
        s.rehearseFrom(path);
        DeployV3.Batch memory b = s.batchView();
        vm.prank(stranger);
        vm.expectRevert(AdapterOwnable.NotOwner.selector);
        VotiumAdapter(payable(b.votiumAdapter)).setLister(b.lister);
        vm.prank(stranger);
        vm.expectRevert(AdapterOwnable.NotOwner.selector);
        VoteMarketAdapter(payable(b.voteMarketAdapter)).setLister(b.lister);
    }

    // ------------------------------------------------------------------
    // (4) Atomicity: early battery failure and mid-batch fault
    // ------------------------------------------------------------------

    function test_Batch_Atomic_On_Verification_Failure() public {
        // FD pin whose token() is not the pinned crvUSD: the pre-deploy
        // battery fails BEFORE any step runs — nothing is even attempted.
        string memory path = "cache/h3deploy-pins-wrongfd.json";
        _writePins(
            path,
            string(abi.encodePacked('"', hvm.toString(address(router)), '"')),
            true,
            address(wrongFd),
            address(cMock)
        );
        DeployV3 s = new DeployV3();
        vm.recordLogs();
        vm.expectRevert(_err("h3deploy: pin feeDistributor token != crvUSD"));
        s.rehearseFrom(path);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(!hasEventFrom(logs, address(s), keccak256("Step(uint256,string,address)")), "no steps before failure");
        assertEq(s.stepSeq(), 0, "trace state untouched");
        assertFalse(s.batchExecuted(), "batch not executed");
        (address v1, address v2, address l, bool bound, bool pending) = s.lastBatch();
        require(v1 == address(0) && v2 == address(0) && l == address(0) && !bound && !pending, "no half-batch");
    }

    function test_Batch_Atomic_MidBatch_Fault_Rolls_Back_Creates() public {
        // Mid-batch fault: the battery passes, both adapters are created,
        // then the lister constructor's own FD read fails. A sequential
        // non-atomic runner would leave two orphan adapters; the
        // single-call batch must roll every create back (script nonce
        // returns to its post-creation value; predicted CREATE addresses
        // hold no code).
        DeployV3 s = new DeployV3();
        TamperingFeeDistributor tampered = new TamperingFeeDistributor(address(token), address(s));
        string memory path = "cache/h3deploy-pins-tampered.json";
        _writePins(
            path,
            string(abi.encodePacked('"', hvm.toString(address(router)), '"')),
            true,
            address(tampered),
            address(cMock)
        );
        address predictedA1 = hvm.computeCreateAddress(address(s), 1);
        address predictedA2 = hvm.computeCreateAddress(address(s), 2);
        address predictedL = hvm.computeCreateAddress(address(s), 3);
        vm.expectRevert(CurveGaugeLister.DistributorUnusable.selector);
        s.rehearseFrom(path);
        assertEq(predictedA1.code.length, 0, "votium adapter create rolled back");
        assertEq(predictedA2.code.length, 0, "votemarket adapter create rolled back");
        assertEq(predictedL.code.length, 0, "lister create rolled back");
        assertEq(uint256(hvm.getNonce(address(s))), 1, "script nonce rolled back to post-creation value");
        assertEq(s.stepSeq(), 0, "trace state rolled back");
        assertFalse(s.batchExecuted(), "batch not executed");
    }

    // ------------------------------------------------------------------
    // (5) Router HOLD — controller_ UNSELECTED fails closed; separately
    //     packaged R refuses without the pre-seat rehearsal confirmation
    // ------------------------------------------------------------------

    function test_Batch_Hold_When_Router_UNSELECTED() public {
        string memory path = "cache/h3deploy-pins-unselected.json";
        _writePins(path, '"UNSELECTED"', false, address(fd), address(cMock));
        DeployV3 s = new DeployV3();
        vm.expectRevert(_err("h3deploy: HOLD - controller_ pin is UNSELECTED"));
        s.rehearseFrom(path);
        assertFalse(s.batchExecuted(), "HOLD precedes any deploy");
    }

    function test_Router_SeparatePackage_GateAndDeploy() public {
        AdminedController c = new AdminedController(dao, dao);
        string memory path = "cache/h3deploy-pins-router.json";
        _writePins(path, '"UNSELECTED"', false, address(fd), address(c));

        DeployRouterR r = new DeployRouterR();
        r.checkFrom(path); // C posture verified: code present, admin == D
        vm.expectRevert(_err(ROUTER_HOLD_LABEL));
        r.runFrom(path); // refuses without the rehearsal confirmation
        hvm.setEnv("ROUTER_PRESEAT_REHEARSAL_CONFIRMED", "true");
        vm.recordLogs();
        r.runFrom(path);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(hasEventFrom(logs, address(r), keccak256("Step(uint256,string,address)")), "router deployed");
        IRouterReads rr = IRouterReads(r.lastRouter());
        assertEq(rr.controller(), address(c), "router fixed C");
        assertEq(rr.dao(), dao, "router exclusive D");
        assertEq(rr.pendingControllerAdmin(), address(0), "router pending admin zero");
        assertFalse(rr.retired(), "router not retired");
        // Pre-seat posture disclosure: C's future_admin read back
        // (DEPLOYMENT-PINS: apply does not clear that slot; a stale
        // nomination must be reset by D, never silently overwritten here).
        require(hasEventFrom(logs, address(r), keccak256("FutureAdminReadback(address)")), "future admin disclosed");
    }

    // ------------------------------------------------------------------
    // (6) Committed pins.json equals docs/DEPLOYMENT-PINS.md verbatim
    // ------------------------------------------------------------------

    function test_PinsJson_FidelityToDeploymentPins() public {
        string memory json = hvm.readFile("scripts/deploy/pins.json");
        assertEq(hvm.parseJsonUint(json, ".chain"), 1, "pins chain");
        assertEq(hvm.parseJsonAddress(json, ".owner"), DOC_OWNER, "pins owner == CurveDAO org");
        assertEq(hvm.parseJsonAddress(json, ".crvUSD"), DOC_CRVUSD, "pins crvUSD");
        assertEq(hvm.parseJsonAddress(json, ".feeDistributor"), DOC_FD, "pins FD");
        assertEq(hvm.parseJsonAddress(json, ".trustedGaugeValidator"), DOC_VALIDATOR, "pins validator");
        assertEq(hvm.parseJsonAddress(json, ".votiumIngress"), DOC_VOTIUM, "pins Votium ingress");
        assertEq(hvm.parseJsonAddress(json, ".campaignRemoteManager"), DOC_CRM, "pins CRM");
        assertEq(hvm.parseJsonAddress(json, ".votemarketRemote"), DOC_VM_REMOTE, "pins VoteMarket remote");
        assertEq(hvm.parseJsonAddress(json, ".canonicalController"), DOC_C, "pins canonical C");
        // h3deploy (2026-12-11) recorded the selected, deployed and
        // explorer-verified router; the committed package pins reflect that
        // state. The UNSELECTED sentinel remains exercised by the scratch
        // HOLD fixtures below (test_Batch_Hold_When_Router_UNSELECTED).
        require(hvm.parseJsonBool(json, ".routerSelected"), "router selected in the deployed package");
        assertEq(
            hvm.parseJsonAddress(json, ".router"),
            0x81Bce669b6c72A46A9EEE42525eF7D1B32BEF6F8,
            "pins router == deployed R"
        );
        assertEq(hvm.parseJsonUint(json, ".votiumBps"), 10_000, "launch 100/0");
        assertEq(hvm.parseJsonAddress(json, ".expected.feeDistributorToken"), DOC_CRVUSD, "FD token expectation");
        assertEq(hvm.parseJsonUint(json, ".expected.week"), 604_800, "week expectation");
        assertEq(hvm.parseJsonUint(json, ".expected.expiry"), 7_257_600, "expiry expectation");
    }

    // ------------------------------------------------------------------
    // (7) Governance-pending posture never fakes the OWNER bind
    // ------------------------------------------------------------------

    function test_Batch_GovernancePending_NoFakeBind() public {
        string memory path = "cache/h3deploy-pins-gov.json";
        _selectedPins(path);
        DeployV3 s = new DeployV3();
        // run(): the test contract's tx.origin is not the adapter owner, so
        // the script must NOT bind and must hand the one-time binds to the
        // owner's governance route instead.
        vm.recordLogs();
        s.runFrom(path);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        DeployV3.Batch memory b = s.batchView();
        assertFalse(b.boundInRun, "no fake owner bind");
        assertTrue(b.governancePending, "binds handed to governance");
        require(hasEventFrom(logs, address(s), keccak256("GovernanceBindCalls(bytes)")), "bind obligations emitted");
        assertEq(VotiumAdapter(payable(b.votiumAdapter)).lister(), address(0), "votium stays unbound");
        assertEq(VoteMarketAdapter(payable(b.voteMarketAdapter)).lister(), address(0), "votemarket stays unbound");
        // Certified readback still ran: paused, config and pins hold while
        // unbound (paid admission is what requires binding).
        assertTrue(CurveGaugeLister(payable(b.lister)).paused(), "paused while pending governance bind");
    }
}
