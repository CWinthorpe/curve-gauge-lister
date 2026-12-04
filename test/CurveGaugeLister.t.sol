// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {TestBase} from "./TestBase.sol";
import {CurveGaugeLister} from "../contracts/CurveGaugeLister.sol";
import {IERC20Minimal} from "../contracts/interfaces/IERC20Minimal.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockPool} from "../contracts/mocks/MockPool.sol";
import {MockGauge} from "../contracts/mocks/MockGauge.sol";
import {MockListingController} from "../contracts/mocks/MockListingController.sol";
import {MockFeeDistributor} from "../contracts/mocks/MockFeeDistributor.sol";
import {MockIncentivePlatform} from "../contracts/mocks/MockIncentivePlatform.sol";
import {
    AlwaysTrueTrustedValidator,
    ConfigurableTrustedValidator,
    GaugeValidationModuleModel,
    TrustedFactoryModel,
    FactoryClaimGauge
} from "./mocks/TrustedFactoryMocks.sol";

/// @dev Test-only faulty deployment (plan §9): add_gauge does nothing so the
/// product's membership postcondition must reject a lying integration instead
/// of silently accepting an unfunded registration. No additional external
/// functions or storage.
contract NoOpListingController is MockListingController {
    constructor(address dao_, int128 gaugeTypeCount_) MockListingController(dao_, gaugeTypeCount_) {}

    function add_gauge(address, int128, uint256) public override {}
}

/// @dev exec7 narrow faulty deployment: ONLY the weight getter reverts, while
/// add_gauge and membership remain functional. Proves paid admission performs
/// no weight read and holds no nonzero-weight postcondition — without a global
/// failing-reader shortcut that would also break membership.
contract WeightReaderRevertingController is MockListingController {
    error WeightReadFailed();

    constructor(address dao_, int128 gaugeTypeCount_) MockListingController(dao_, gaugeTypeCount_) {}

    function get_gauge_weight(address) external view override returns (uint256) {
        revert WeightReadFailed();
    }
}

/// @dev exec7 narrow faulty deployment: registers the gauge under a DIFFERENT
/// type than the admission derived type, so only the membership postcondition
/// can catch the lie. Registered type stays inside the valid type range.
contract WrongTypeListingController is MockListingController {
    constructor(address dao_, int128 gaugeTypeCount_) MockListingController(dao_, gaugeTypeCount_) {}

    function add_gauge(address gauge, int128 gaugeType, uint256 weight) public override {
        super.add_gauge(gauge, gaugeType + 1, weight);
    }
}

/// @dev auditfix001 §4/§5: small test-local platform getter-fault endpoints
/// for the readiness cases. Each keeps a VALID reward-token identity (and
/// code) so core platform validation passes and the fault is isolated to the
/// readiness read itself. These are faults, not claimed upstream features.
contract NoListerGetterPlatform {
    address private immutable _token;

    constructor(address token_) {
        _token = token_;
    }

    function rewardToken() external view returns (address) {
        return _token;
    }

    // No lister() at all and no fallback: the readiness staticcall reverts
    // with empty returndata — a hard failure that must propagate.
}

contract FaultyListerGetterPlatform {
    error ListerReadFailed();

    address private immutable _token;
    uint8 private immutable _mode; // 1 revert, 2 short return

    constructor(address token_, uint8 mode_) {
        require(mode_ == 1 || mode_ == 2, "mode");
        _token = token_;
        _mode = mode_;
    }

    function rewardToken() external view returns (address) {
        return _token;
    }

    function lister() external view returns (address) {
        if (_mode == 1) revert ListerReadFailed();
        // Malformed: fewer than 32 bytes of returndata.
        address value = address(0xA11CE);
        assembly {
            mstore(0, value)
            return(0, 31)
        }
    }
}

/// @notice Business/admission/roles matrix (plan §9 R1, R4, R5, R6 rows).
contract CurveGaugeListerTest is TestBase {
    uint256 internal constant FEE = 10_000e18;
    uint256 internal constant QUARTER = 2_500e18;
    uint256 internal constant WEEK = 604800;
    /// @notice Thursday 2026-11-12 00:00 UTC (plan §5 concrete vector).
    uint256 internal constant T0 = 1794441600;
    address internal constant NATIVE = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    MockERC20 internal token;
    MockERC20 internal otherToken;
    MockListingController internal controller;
    MockFeeDistributor internal fd;
    MockIncentivePlatform internal votium;
    MockIncentivePlatform internal voteMarket;
    CurveGaugeLister internal lister;

    address internal daoOwner;
    address internal controllerDao;
    address internal fdAdmin;
    address internal payer;
    address internal stranger;

    function setUp() public virtual {
        daoOwner = actor("daoMultisig");
        controllerDao = actor("controllerDao");
        fdAdmin = actor("fdAdmin");
        payer = actor("payer");
        stranger = actor("stranger");

        token = new MockERC20(18);
        otherToken = new MockERC20(18);
        controller = new MockListingController(controllerDao, int128(2));
        vm.warp(T0);
        fd = new MockFeeDistributor(address(token), fdAdmin, T0);
        votium = new MockIncentivePlatform(address(token));
        voteMarket = new MockIncentivePlatform(address(token));

        // Explicit chain 1 before ordinary deployment: the amended
        // constructor checks WrongChain FIRST (V1ALIGN §2.1).
        vm.chainId(1);
        lister = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        );

        vm.prank(controllerDao);
        controller.setLister(address(lister));
        votium.setLister(address(lister));
        voteMarket.setLister(address(lister));

        // V1ALIGN §1.3: the fresh core starts paused. Observe that shipped
        // state, then the owner unpauses after binding so every retained
        // downstream obligation runs on its original path.
        assertTrue(lister.paused(), "core starts paused");
        vm.prank(daoOwner);
        lister.setPaused(false);

        token.mint(payer, FEE * 16);
        vm.startPrank(payer);
        token.approve(address(lister), type(uint256).max);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------
    // fixtures
    // ---------------------------------------------------------------

    function deployAuthenticatedPool(uint256 handlerId, uint256 gaugeIndex)
        internal
        returns (address pool, address gauge, address lp)
    {
        // HYBRID3: no MetaRegistry prerequisite. The factory-authenticated
        // trust shapes are witnessed by the trusted-factory and family
        // suites; this suite's candidates are plain live code-bearing gauges.
        handlerId;
        gaugeIndex;
        lp = address(new MockERC20(18));
        pool = address(new MockPool());
        gauge = address(new MockGauge(lp));
    }

    function listPaid(address pool, address gauge) internal {
        pool; // informational fixture marker; the core input is the gauge
        vm.prank(payer);
        lister.listGauge(gauge);
    }

    function listDao(address pool, address gauge, uint256 weight) internal {
        pool; // informational fixture marker; the core input is the gauge
        vm.prank(daoOwner);
        lister.listGaugeNoEscrow(gauge, weight);
    }

    /// @dev Kill the gauge for settlement via its admin-side flag (A2): flip
    /// MockGauge's independent killed switch. Weight is never touched.
    function killGauge(address gauge) internal {
        MockGauge(gauge).setKilled(true);
    }

    // ---------------------------------------------------------------
    // R1 — paid listing, immediate addition, atomicity, provenance
    // ---------------------------------------------------------------

    function test_PaidListingTransfersExactFeeIntoEscrow() public {
        (address pool, address gauge, address lp) = deployAuthenticatedPool(0, 0);
        uint256 payerBefore = token.balanceOf(payer);

        vm.expectEmit(true, true, false, true);
        emit GaugeListed(gauge, payer, int128(0), T0, T0, T0 + 12 * WEEK, FEE, false);
        listPaid(pool, gauge);

        assertEq(token.balanceOf(payer), payerBefore - FEE, "unrelated caller loses FEE");
        assertEq(token.balanceOf(address(lister)), FEE, "lister gained FEE");
        assertEq(lister.totalEscrow(), FEE, "totalEscrow gained FEE");
        assertEq(token.balanceOf(address(votium)), 0, "votium gained zero");
        assertEq(token.balanceOf(address(voteMarket)), 0, "votemarket gained zero");
        assertEq(token.balanceOf(address(fd)), 0, "feeDistributor gained zero");

        CurveGaugeLister.Listing memory rec = lister.getListing(gauge);
        assertEq(uint8(rec.status), uint8(CurveGaugeLister.Status.Active), "Active");
        assertEq(rec.payer, payer, "payer");
        assertEq(rec.gaugeType, int128(0), "fixed lister type 0");
        assertEq(rec.gaugeType, lister.LISTING_GAUGE_TYPE(), "displayed type equals the constant");
        assertEq(rec.listedAt, T0, "listedAt is the actual admission timestamp");
        assertEq(rec.listingEpoch, T0, "listingEpoch floored timestamp");
        assertEq(rec.expiryAt, T0 + 7_257_600, "expiryAt is actual+12 weeks");
        assertEq(lister.EXPIRY(), 7_257_600, "EXPIRY constant");
        assertEq(uint256(rec.epochsReleased), 0, "epochsReleased");
        assertEq(rec.deposited, FEE, "deposited");
        assertEq(rec.remaining, FEE, "remaining");
        assertEq(rec.released, 0, "released");
        assertEq(rec.confiscated, 0, "confiscated");
        assertEq(rec.votium, address(votium), "snapshot votium");
        assertEq(rec.voteMarket, address(voteMarket), "snapshot voteMarket");
        assertEq(uint256(rec.votiumBps), 5000, "snapshot bps");
    }

    // Shared fixture state for the split atomicity sub-scenarios (stack-depth
    // relief only; every assertion stays in place inside the named test).
    address internal negPoolA;
    address internal negGaugeA;
    address internal negPoolB;
    address internal negGaugeB;
    address internal poorPayerActor;
    address internal unapprovedPayerActor;

    /// @dev exec7 (A2.3/E7.2): paid listing stamps weight 0 with a
    /// membership-only postcondition; no weight read is needed, and a lying
    /// integration still rolls the fee/record/registration back atomically.
    function test_PaidListingUsesZeroWeightAndMembershipOnly() public {
        // (a) Standard controller: constant and actual add argument are both
        // zero; membership is the derived type; the exact fee was received.
        (address pool, address gauge,) = deployAuthenticatedPool(0, 0);
        uint256 payerBefore = token.balanceOf(payer);
        listPaid(pool, gauge);
        assertEq(lister.INITIAL_WEIGHT(), 0, "paid initial weight constant is zero");
        assertEq(controller.get_gauge_weight(gauge), 0, "actual add argument was zero");
        assertEq(controller.gauge_types(gauge), int128(0), "immediate derived-type membership");
        assertEq(controller.effectiveWeight(gauge, T0 + WEEK), 0, "scheduled point bias is the zero argument");
        assertEq(token.balanceOf(address(lister)), FEE, "exact fee receipt");
        assertEq(token.balanceOf(payer), payerBefore - FEE, "payer lost exactly FEE");

        // (b) Narrow deployment whose ONLY fault is a reverting weight getter
        // (add/membership stay functional): zero-weight paid admission succeeds
        // with no weight read anywhere on the path. auditfix001 §5: each of
        // these cores gets its own FRESH mock adapter pair, bound after that
        // core's construction (reusing adapters bound to the default core
        // would now fail paid-admission readiness).
        MockIncentivePlatform bVotium = new MockIncentivePlatform(address(token));
        MockIncentivePlatform bVoteMarket = new MockIncentivePlatform(address(token));
        WeightReaderRevertingController badReader = new WeightReaderRevertingController(controllerDao, int128(2));
        vm.chainId(1);
        CurveGaugeLister noWeightLister = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(badReader),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(bVotium), address(bVoteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        );
        vm.prank(controllerDao);
        badReader.setLister(address(noWeightLister));
        bVotium.setLister(address(noWeightLister));
        bVoteMarket.setLister(address(noWeightLister));
        // Owner unpause after binding (V1ALIGN §1.3 fixture wiring).
        vm.prank(daoOwner);
        noWeightLister.setPaused(false);
        (address poolB, address gaugeB,) = deployAuthenticatedPool(5, 0);
        vm.startPrank(payer);
        token.approve(address(noWeightLister), FEE);
        noWeightLister.listGauge(gaugeB);
        vm.stopPrank();
        assertEq(
            uint8(noWeightLister.getListing(gaugeB).status),
            uint8(CurveGaugeLister.Status.Active),
            "zero-weight admission succeeds without weight reads"
        );
        assertEq(noWeightLister.totalEscrow(), FEE, "escrow taken without a weight read");
        assertEq(badReader.addCalls(), 1, "addition still functional on the faulty reader");
        assertEq(badReader.gauge_types(gaugeB), int128(0), "membership still functional on the faulty reader");
        vm.expectRevert(WeightReaderRevertingController.WeightReadFailed.selector);
        badReader.get_gauge_weight(gaugeB);

        // (c) No-op addition: the membership postcondition rejects a lying
        // integration and the whole paid listing rolls back.
        MockIncentivePlatform cVotium = new MockIncentivePlatform(address(token));
        MockIncentivePlatform cVoteMarket = new MockIncentivePlatform(address(token));
        NoOpListingController noOp = new NoOpListingController(controllerDao, int128(2));
        vm.chainId(1);
        CurveGaugeLister noOpLister = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(noOp),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(cVotium), address(cVoteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        );
        vm.prank(controllerDao);
        noOp.setLister(address(noOpLister));
        cVotium.setLister(address(noOpLister));
        cVoteMarket.setLister(address(noOpLister));
        // Owner unpause after binding (V1ALIGN §1.3 fixture wiring).
        vm.prank(daoOwner);
        noOpLister.setPaused(false);
        (address poolC, address gaugeC,) = deployAuthenticatedPool(6, 0);
        uint256 payerBeforeC = token.balanceOf(payer);
        vm.startPrank(payer);
        token.approve(address(noOpLister), FEE);
        vm.expectRevert(MockListingController.GaugeNotAdded.selector);
        noOpLister.listGauge(gaugeC);
        vm.stopPrank();
        assertEq(
            uint8(noOpLister.getListing(gaugeC).status),
            uint8(CurveGaugeLister.Status.Unlisted),
            "no-op addition: no record"
        );
        assertEq(token.balanceOf(payer), payerBeforeC, "no-op addition: fee rolled back");
        assertEq(token.balanceOf(address(noOpLister)), 0, "no-op addition: no custody");

        // (d) Wrong-type addition: registered under a different type, the
        // membership read exposes the lie and everything rolls back.
        MockIncentivePlatform dVotium = new MockIncentivePlatform(address(token));
        MockIncentivePlatform dVoteMarket = new MockIncentivePlatform(address(token));
        WrongTypeListingController wrongType = new WrongTypeListingController(controllerDao, int128(2));
        vm.chainId(1);
        CurveGaugeLister wrongTypeLister = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(wrongType),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(dVotium), address(dVoteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        );
        vm.prank(controllerDao);
        wrongType.setLister(address(wrongTypeLister));
        dVotium.setLister(address(wrongTypeLister));
        dVoteMarket.setLister(address(wrongTypeLister));
        // Owner unpause after binding (V1ALIGN §1.3 fixture wiring).
        vm.prank(daoOwner);
        wrongTypeLister.setPaused(false);
        (address poolD, address gaugeD,) = deployAuthenticatedPool(7, 0);
        uint256 payerBeforeD = token.balanceOf(payer);
        vm.startPrank(payer);
        token.approve(address(wrongTypeLister), FEE);
        vm.expectRevert(CurveGaugeLister.MembershipFailed.selector);
        wrongTypeLister.listGauge(gaugeD);
        vm.stopPrank();
        assertEq(
            uint8(wrongTypeLister.getListing(gaugeD).status),
            uint8(CurveGaugeLister.Status.Unlisted),
            "wrong-type addition: no record"
        );
        assertEq(token.balanceOf(payer), payerBeforeD, "wrong-type addition: fee rolled back");
        assertEq(token.balanceOf(address(wrongTypeLister)), 0, "wrong-type addition: no custody");
        // The in-flight wrong-type registration rolled back with the listing:
        // the controller no longer knows the gauge at all.
        vm.expectRevert(MockListingController.GaugeNotAdded.selector);
        wrongType.gauge_types(gaugeD);
    }

    function test_ListingFailureRollsBackFeeAndRegistration() public {
        _feePullNegatives();
        _controllerFailureRollback();
        _feePullPositiveControls();
    }

    function _feePullNegatives() internal {
        // (a) insufficient FUNDS: payer holds zero but has a valid FEE
        // allowance, so the pull reaches — and fails on — the balance path
        // specifically (review1 finding 4: approve FEE for the unfunded payer
        // before the insufficient-balance expectRevert).
        poorPayerActor = actor("poorPayer");
        (negPoolA, negGaugeA,) = deployAuthenticatedPool(1, 0);
        vm.startPrank(poorPayerActor);
        token.approve(address(lister), FEE);
        vm.expectRevert();
        lister.listGauge(negGaugeA);
        vm.stopPrank();
        assertNoRecord(negGaugeA);
        assertEq(token.balanceOf(address(lister)), 0, "no fee from unfunded payer");
        assertEq(lister.totalEscrow(), 0, "no escrow from unfunded payer");

        // (b) insufficient allowance (funded but never approved).
        (negPoolB, negGaugeB,) = deployAuthenticatedPool(2, 0);
        unapprovedPayerActor = actor("unapprovedPayer");
        token.mint(unapprovedPayerActor, FEE);
        vm.prank(unapprovedPayerActor);
        vm.expectRevert();
        lister.listGauge(negGaugeB);
        assertNoRecord(negGaugeB);
        assertEq(token.balanceOf(address(lister)), 0, "no fee from unapproved payer");
    }

    function _controllerFailureRollback() internal {
        // (c) injected controller addition failure.
        (address poolC, address gaugeC,) = deployAuthenticatedPool(3, 0);
        uint256 allowanceBefore = token.allowance(payer, address(lister));
        uint256 payerBefore = token.balanceOf(payer);
        controller.setAddRevert(true);
        vm.prank(payer);
        vm.expectRevert();
        lister.listGauge(gaugeC);
        controller.setAddRevert(false);
        assertNoRecord(gaugeC);
        assertEq(token.balanceOf(payer), payerBefore, "fee rolled back");
        assertEq(token.allowance(payer, address(lister)), allowanceBefore, "allowance rolled back");
        assertEq(controller.addCalls(), 0, "no addition");
        assertEq(lister.totalEscrow(), 0, "no escrow");
    }

    function _feePullPositiveControls() internal {
        // Positive controls (review1 finding 4): with the missing piece
        // supplied, the identical (a)/(b) calls succeed — the earlier failures
        // were the balance/allowance paths specifically, not fixture accidents
        // or an otherwise-invalid registration.
        token.mint(poorPayerActor, FEE);
        vm.prank(poorPayerActor);
        lister.listGauge(negGaugeA);
        assertEq(
            uint8(lister.getListing(negGaugeA).status),
            uint8(CurveGaugeLister.Status.Active),
            "unfunded payer lists once funded"
        );
        assertEq(lister.getListing(negGaugeA).deposited, FEE, "control (a) deposited FEE");
        vm.startPrank(unapprovedPayerActor);
        token.approve(address(lister), FEE);
        lister.listGauge(negGaugeB);
        vm.stopPrank();
        assertEq(
            uint8(lister.getListing(negGaugeB).status),
            uint8(CurveGaugeLister.Status.Active),
            "unapproved payer lists once allowed"
        );
        assertEq(lister.getListing(negGaugeB).deposited, FEE, "control (b) deposited FEE");
        assertEq(lister.totalEscrow(), 2 * FEE, "both controls hold FEE each");
        assertEq(controller.addCalls(), 2, "both controls added");
    }

    function assertNoRecord(address gauge) internal view {
        CurveGaugeLister.Listing memory rec = lister.getListing(gauge);
        assertEq(uint8(rec.status), uint8(CurveGaugeLister.Status.Unlisted), "unlisted");
        assertEq(rec.deposited, 0, "deposited zero");
        assertEq(rec.remaining, 0, "remaining zero");
        assertEq(rec.payer, address(0), "payer zero");
    }

    function listPaidExpectRevert(address gauge) internal {
        vm.prank(payer);
        vm.expectRevert();
        lister.listGauge(gauge);
    }

    /// @notice H3 §8.3 rewrite of the old unknown-pool/spoof identity: the
    /// reciprocal factory proof is the authentication. A spoof gauge COPYING
    /// the legitimate factory/LP getters (it names the honest factory and a
    /// real LP address) still fails, because the factory's reverse lookup
    /// does not associate that LP with the spoof; the honest candidate
    /// succeeds on the same world. Unknown-pool/handler errors are retired
    /// with the registry prerequisite — nothing here is a registry claim.
    function test_H3_FactoryAuthenticationRejectsSpoofGauge() public {
        ConfigurableTrustedValidator v = new ConfigurableTrustedValidator();
        TrustedFactoryModel f = new TrustedFactoryModel();
        GaugeValidationModuleModel m = new GaugeValidationModuleModel();
        v.setPolicy(address(f), address(m), 1);

        MockIncentivePlatform pVotium = new MockIncentivePlatform(address(token));
        MockIncentivePlatform pVoteMarket = new MockIncentivePlatform(address(token));
        MockListingController pCtl = new MockListingController(controllerDao, int128(2));
        vm.chainId(1);
        CurveGaugeLister authCore = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(pCtl),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(pVotium), address(pVoteMarket), 5000),
            address(v)
        );
        vm.prank(controllerDao);
        pCtl.setLister(address(authCore));
        pVotium.setLister(address(authCore));
        pVoteMarket.setLister(address(authCore));
        vm.prank(daoOwner);
        authCore.setPaused(false);
        vm.startPrank(payer);
        token.approve(address(authCore), type(uint256).max);
        vm.stopPrank();

        address lp = address(new MockERC20(18));
        FactoryClaimGauge honest = new FactoryClaimGauge(lp, address(f));
        f.setGauge(lp, address(honest));
        // Spoof: copies the same legitimate getter shapes — it reports the
        // authenticated LP and the trusted factory — but the factory's
        // reverse association has never been set for it.
        FactoryClaimGauge spoof = new FactoryClaimGauge(lp, address(f));

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.UntrustedGauge.selector, address(spoof)));
        authCore.listGauge(address(spoof));
        assertEq(
            uint8(authCore.getListing(address(spoof)).status), uint8(CurveGaugeLister.Status.Unlisted), "spoof unlisted"
        );
        assertEq(pCtl.addCalls(), 0, "spoof added nothing");
        assertEq(authCore.totalEscrow(), 0, "spoof paid no fee");

        // Plain gauge without any factory claim: also refused by the
        // reciprocal policy (no registry gate exists to bypass).
        address plainGauge = address(new MockGauge(address(new MockERC20(18))));
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.UntrustedGauge.selector, plainGauge));
        authCore.listGauge(plainGauge);

        // Honest control on the same world.
        vm.prank(payer);
        authCore.listGauge(address(honest));
        assertEq(
            uint8(authCore.getListing(address(honest)).status), uint8(CurveGaugeLister.Status.Active), "honest listed"
        );
        assertEq(authCore.totalEscrow(), FEE, "honest fee");
    }

    /// @notice H3 §8.3 rewrite of the invalid-addresses/LP/killed identity:
    /// zero and EOA gauges, an unusable (reverting) kill read, an observed-
    /// true kill flag and an absent controller type 0 are refused with no
    /// fee/record/liability effect; there is NO universal LP prerequisite —
    /// a healthy code-bearing gauge with an arbitrary reported LP token (a
    /// zero liquidity fixture) lists on the AlwaysTrue validator world
    /// exactly like the honest one.
    function test_H3_AdmissionRejectsInvalidGaugeAndKilledFlag() public {
        // (a) zero gauge.
        listPaidExpectRevert(address(0));
        // (b) EOA gauge: NoCode.
        address eoaGauge = actor("eoaGauge");
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.NoCode.selector, eoaGauge));
        lister.listGauge(eoaGauge);
        // (c) kill flag true at admission.
        (address poolK, address gaugeK,) = deployAuthenticatedPool(1, 0);
        MockGauge(gaugeK).setKilled(true);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.GaugeKilledAtAdmission.selector));
        lister.listGauge(gaugeK);
        assertNoRecord(gaugeK);
        // (d) unusable kill flag read: the fault PROPAGATES (fail closed);
        // it is never treated as false-or-kill silently.
        (address poolR, address gaugeR,) = deployAuthenticatedPool(2, 0);
        MockGauge(gaugeR).setKilledReadRevert(true);
        vm.prank(payer);
        vm.expectRevert(MockGauge.KilledReadFailed.selector);
        lister.listGauge(gaugeR);
        assertNoRecord(gaugeR);
        assertEq(token.balanceOf(address(lister)), 0, "no fee behind the fault");
        assertEq(controller.addCalls(), 0, "no add behind the fault");

        // (e) controller without a valid type 0: BadGaugeType before any
        // fee/record/add effect, on a freshly bound core.
        MockListingController zeroTypeCtl = new MockListingController(controllerDao, int128(0));
        MockIncentivePlatform zVotium = new MockIncentivePlatform(address(token));
        MockIncentivePlatform zVoteMarket = new MockIncentivePlatform(address(token));
        vm.chainId(1);
        CurveGaugeLister zeroTypeCore = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(zeroTypeCtl),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(zVotium), address(zVoteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        );
        vm.prank(controllerDao);
        zeroTypeCtl.setLister(address(zeroTypeCore));
        zVotium.setLister(address(zeroTypeCore));
        zVoteMarket.setLister(address(zeroTypeCore));
        vm.prank(daoOwner);
        zeroTypeCore.setPaused(false);
        (address poolT, address gaugeT,) = deployAuthenticatedPool(3, 0);
        poolT;
        uint256 payerBeforeT = token.balanceOf(payer);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadGaugeType.selector));
        zeroTypeCore.listGauge(gaugeT);
        assertEq(
            uint8(zeroTypeCore.getListing(gaugeT).status),
            uint8(CurveGaugeLister.Status.Unlisted),
            "no record without type 0"
        );
        assertEq(zeroTypeCore.totalEscrow(), 0, "no liability without type 0");
        assertEq(token.balanceOf(payer), payerBeforeT, "no fee without type 0");
        assertEq(zeroTypeCtl.addCalls(), 0, "no add attempt without type 0");

        // (f) healthy controls: no LP prerequisite — the marker LP is an
        // EOA-ish address here and the LP-less root shape passes on its own
        // family policy; both list on this AlwaysTrue world.
        (address poolW, address gaugeW, address eoaLp) =
            (address(new MockPool()), address(new MockGauge(actor("someLp"))), actor("someLp2"));
        eoaLp;
        vm.prank(payer);
        lister.listGauge(gaugeW);
        assertEq(uint8(lister.getListing(gaugeW).status), uint8(CurveGaugeLister.Status.Active), "control listed");
    }

    /// @notice H3 §8.3 rewrite of the same-pool distinct-gauges identity:
    /// no global pool/vault-address uniqueness rule exists. Two distinct
    /// individually authenticated gauges that SHARE one reported LP address
    /// both list; uniqueness is per-gauge, forever.
    function test_H3_DistinctAuthenticatedGaugesCanList() public {
        address lp = address(new MockERC20(18));
        address gauge1 = address(new MockGauge(lp));
        address gauge2 = address(new MockGauge(lp));

        listPaid(address(0), gauge1);
        listPaid(address(0), gauge2);

        assertEq(lister.totalEscrow(), 2 * FEE, "both fees held");
        assertEq(token.balanceOf(address(lister)), 2 * FEE, "both fees in");
        assertEq(uint8(lister.getListing(gauge1).status), uint8(CurveGaugeLister.Status.Active), "g1 active");
        assertEq(uint8(lister.getListing(gauge2).status), uint8(CurveGaugeLister.Status.Active), "g2 active");
        assertEq(lister.getListing(gauge1).gaugeType, int128(0), "g1 type 0");
        assertEq(lister.getListing(gauge2).gaugeType, int128(0), "g2 type 0");
        assertEq(controller.gauge_types(gauge1), int128(0), "g1 canonical type 0");
        assertEq(controller.gauge_types(gauge2), int128(0), "g2 canonical type 0");
        // Same reported LP, distinct gauges: the shared-address shape the
        // old registry model refused to distinguish is now plainly legal.
        assertEq(MockGauge(gauge1).lp_token(), MockGauge(gauge2).lp_token(), "shared LP fixture shape");
    }

    /// @notice H3 §8.3 rewrite of the admission+platforms configuration
    /// identity: only the platform configuration remains owner-configurable.
    /// All platform/split/aliasing/owner-atomicity and zero-share cells are
    /// retained; the registry setters and reads are gone with the MetaRegistry
    /// prerequisite (a deleted property is not re-proven).
    function test_H3_OnlyOwnerCanConfigurePlatforms() public {
        CurveGaugeLister.PlatformConfig memory goodPlatforms =
            CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 5000);

        // unauthorized
        vm.prank(stranger);
        vm.expectRevert();
        lister.setPlatformConfig(goodPlatforms);

        // invalid platform configs reject atomically
        vm.startPrank(daoOwner);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 10001));
        vm.expectRevert();
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(0), address(voteMarket), 5000));
        vm.expectRevert();
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(actor("eoaVotium"), address(voteMarket), 5000));
        MockIncentivePlatform wrongToken = new MockIncentivePlatform(address(otherToken));
        vm.expectRevert();
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(wrongToken), address(voteMarket), 5000));
        // review1 finding 9: a mixed split onto identical endpoints is
        // refused by the shared validator; every aliased combination
        // rejects atomically.
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(votium), 5000));
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(voteMarket), address(voteMarket), 1));
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(votium), 9999));
        vm.stopPrank();
        CurveGaugeLister.PlatformConfig memory stillPlat = lister.getPlatformConfig();
        assertEq(stillPlat.votium, address(votium), "platform atomic");
        assertEq(stillPlat.voteMarket, address(voteMarket), "platform atomic 2");
        assertEq(uint256(stillPlat.votiumBps), 5000, "platform atomic 3");

        // zero-share side may be the zero address
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(0), address(voteMarket), 0));
        assertEq(uint256(lister.getPlatformConfig().votiumBps), 0, "zero-share accepted");
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(0), 10000));
        assertEq(lister.getPlatformConfig().voteMarket, address(0), "zero-share complement accepted");
        // A single-share config keeps even an aliased never-called side
        // acceptable.
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(votium), 0));
        assertEq(lister.getPlatformConfig().votium, address(votium), "aliased single share accepted");

        // Prospective configuration stays owner-only and future-only: a
        // staged unbound endpoint is legal to configure (staging), while
        // paid admission against it is separately refused (AuditH01 cells).
        MockIncentivePlatform staged = new MockIncentivePlatform(address(token));
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(staged), 5000));
        assertEq(lister.getPlatformConfig().voteMarket, address(staged), "future endpoint staged");
        (address poolS, address gaugeS,) = deployAuthenticatedPool(9, 0);
        poolS;
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.PlatformNotReady.selector, address(staged)));
        lister.listGauge(gaugeS);
        assertNoRecord(gaugeS);
        vm.prank(daoOwner);
        lister.setPlatformConfig(goodPlatforms);
        listPaid(address(0), gaugeS);
        assertEq(uint8(lister.getListing(gaugeS).status), uint8(CurveGaugeLister.Status.Active), "bound config lists");
    }

    function test_DoubleListingRejectedAcrossAllPathsAndTerminalStates() public {
        // paid -> paid and paid -> DAO on one gauge.
        (address poolA, address gaugeA,) = deployAuthenticatedPool(0, 0);
        listPaid(poolA, gaugeA);
        uint256 payerBefore = token.balanceOf(payer);
        listPaidExpectRevert(gaugeA);
        listDaoExpectRevert(gaugeA, 0);
        assertEq(token.balanceOf(payer), payerBefore, "no second fee (paid repeats)");
        assertEq(controller.addCalls(), 1, "no second addition");

        // DAO -> paid and DAO -> DAO on another gauge.
        (address poolB, address gaugeB,) = deployAuthenticatedPool(1, 0);
        listDao(poolB, gaugeB, 0);
        listPaidExpectRevert(gaugeB);
        listDaoExpectRevert(gaugeB, 3);
        assertEq(controller.addCalls(), 2, "no additions from rejected paths");

        // After exhaustion: re-listing both ways is rejected.
        (address poolC, address gaugeC,) = deployAuthenticatedPool(2, 0);
        listPaid(poolC, gaugeC);
        vm.warp(T0 + 4 * WEEK);
        (uint256 r, uint256 c) = lister.checkpoint(gaugeC);
        assertEq(r, FEE, "exhausted");
        assertEq(c, 0, "no confiscation");
        listPaidExpectRevert(gaugeC);
        listDaoExpectRevert(gaugeC, 0);

        // After confiscation: terminal, never re-admittable.
        (address poolD, address gaugeD,) = deployAuthenticatedPool(3, 0);
        listPaid(poolD, gaugeD);
        killGauge(gaugeD);
        lister.confiscate(gaugeD);
        listPaidExpectRevert(gaugeD);
        listDaoExpectRevert(gaugeD, 0);

        // After expiry: terminal, never re-admittable — and a PAST-DEADLINE
        // record that has not been settled yet (still Active) is likewise
        // never re-admittable: the clock alone never reopens admission.
        (address poolF, address gaugeF,) = deployAuthenticatedPool(5, 0);
        uint256 listedF = block.timestamp; // T0 + 4 weeks (warp above)
        listPaid(poolF, gaugeF);
        vm.warp(listedF + 12 * WEEK);
        listPaidExpectRevert(gaugeF);
        listDaoExpectRevert(gaugeF, 0);
        assertEq(
            uint8(lister.getListing(gaugeF).status),
            uint8(CurveGaugeLister.Status.Active),
            "clock moved, status did not"
        );
        lister.confiscate(gaugeF);
        assertEq(uint8(lister.getListing(gaugeF).status), uint8(CurveGaugeLister.Status.Expired), "expired terminal");
        listPaidExpectRevert(gaugeF);
        listDaoExpectRevert(gaugeF, 0);

        // Externally controller-listed gauge: the controller's permanent
        // registry rejects it on both paths. CX-NEG: name the exact checked
        // rejection (occupied controller registry, with the gauge argument)
        // on BOTH admission lanes instead of a bare revert; the full-
        // rollback fee assertion below stays.
        (address poolE, address gaugeE,) = deployAuthenticatedPool(4, 0);
        vm.prank(controllerDao);
        controller.add_gauge(gaugeE, int128(0), 3);
        uint256 payerBeforeE = token.balanceOf(payer);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.ControllerRegistryOccupied.selector, gaugeE));
        lister.listGauge(gaugeE);
        vm.prank(daoOwner);
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.ControllerRegistryOccupied.selector, gaugeE));
        lister.listGaugeNoEscrow(gaugeE, 0);
        assertEq(token.balanceOf(payer), payerBeforeE, "no fee for controller-listed rejection");
    }

    function listDaoExpectRevert(address gauge, uint256 weight) internal {
        vm.prank(daoOwner);
        vm.expectRevert();
        lister.listGaugeNoEscrow(gauge, weight);
    }

    // ---------------------------------------------------------------
    // R4 — DAO no-escrow path
    // ---------------------------------------------------------------

    function test_DaoZeroFeeListingNeverDrips() public {
        // Owner holds no fee tokens at all: zero balance, zero allowance.
        assertEq(token.balanceOf(daoOwner), 0, "owner unfunded");
        assertEq(token.allowance(daoOwner, address(lister)), 0, "owner no allowance");

        // A stranger cannot choose the free path (absorbed from the retired
        // standalone non-owner test).
        (address poolN, address gaugeN,) = deployAuthenticatedPool(9, 0);
        vm.prank(stranger);
        vm.expectRevert();
        lister.listGaugeNoEscrow(gaugeN, 0);
        assertNoRecord(gaugeN);
        assertEq(controller.addCalls(), 0, "no addition from the free-attempt");

        (address poolA, address gaugeA,) = deployAuthenticatedPool(0, 0);
        listDao(poolA, gaugeA, 0);
        (address poolB, address gaugeB,) = deployAuthenticatedPool(1, 0);
        listDao(poolB, gaugeB, 3);

        CurveGaugeLister.Listing memory recA = lister.getListing(gaugeA);
        assertEq(uint8(recA.status), uint8(CurveGaugeLister.Status.DaoExempt), "DaoExempt");
        assertEq(recA.payer, address(0), "free payer zero");
        assertEq(recA.deposited, 0, "deposited zero");
        assertEq(recA.remaining, 0, "remaining zero");
        assertEq(recA.released, 0, "released zero");
        assertEq(recA.confiscated, 0, "confiscated zero");
        assertEq(uint256(recA.epochsReleased), 0, "epochsReleased zero");
        assertEq(recA.votium, address(0), "votium snapshot zero");
        assertEq(recA.voteMarket, address(0), "voteMarket snapshot zero");
        assertEq(uint256(recA.votiumBps), 0, "bps snapshot zero");
        assertEq(controller.get_gauge_weight(gaugeA), 0, "zero initial weight valid on this path");
        assertEq(controller.get_gauge_weight(gaugeB), 3, "nonzero weight stored");

        uint256 listerBefore = token.balanceOf(address(lister));
        vm.warp(T0 + 10 * WEEK);
        (uint256 r, uint256 c) = lister.checkpoint(gaugeA);
        assertEq(r + c, 0, "never drips");
        (r, c) = lister.checkpoint(gaugeB);
        assertEq(r + c, 0, "never drips (nonzero weight)");
        assertEq(lister.confiscate(gaugeB), 0, "no confiscation on DAO record");
        killGauge(gaugeA);
        // still a no-op after a DAO kill attempt on the DAO-exempt record
        (r, c) = lister.checkpoint(gaugeA);
        assertEq(r + c, 0, "still no-op after kill attempt");

        assertEq(token.balanceOf(address(lister)), listerBefore, "no token movement");
        assertEq(token.balanceOf(address(votium)) + token.balanceOf(address(voteMarket)), 0, "no deposits");
        assertEq(votium.depositCount() + voteMarket.depositCount(), 0, "no receipts");
        assertEq(token.balanceOf(address(fd)), 0, "no confiscation money");
        assertEq(lister.epochsElapsed(gaugeA), 0, "epochsElapsed 0 for DaoExempt");
        assertEq(lister.releasable(gaugeA), 0, "releasable 0 for DaoExempt");
        assertEq(lister.totalEscrow(), 0, "no escrow liability");
        assertEq(uint8(lister.getListing(gaugeA).status), uint8(CurveGaugeLister.Status.DaoExempt), "lifetime status");

        // review1 finding 3: lifetime re-read of ALL financial/platform fields
        // after the warps/kills/checkpoints, not just at creation.
        recA = lister.getListing(gaugeA);
        assertEq(uint8(recA.status), uint8(CurveGaugeLister.Status.DaoExempt), "lifetime DaoExempt status");
        assertEq(recA.payer, address(0), "lifetime payer zero");
        assertEq(recA.deposited, 0, "lifetime deposited zero");
        assertEq(recA.remaining, 0, "lifetime remaining zero");
        assertEq(recA.released, 0, "lifetime released zero");
        assertEq(recA.confiscated, 0, "lifetime confiscated zero");
        assertEq(uint256(recA.epochsReleased), 0, "lifetime counter zero");
        assertEq(recA.votium, address(0), "lifetime votium zero");
        assertEq(recA.voteMarket, address(0), "lifetime voteMarket zero");
        assertEq(uint256(recA.votiumBps), 0, "lifetime bps zero");
        CurveGaugeLister.Listing memory recBChk = lister.getListing(gaugeB);
        assertEq(recBChk.deposited + recBChk.remaining + recBChk.released + recBChk.confiscated, 0, "lifetime B zero");
        assertEq(uint256(recBChk.epochsReleased), 0, "lifetime B counter zero");
    }

    // ---------------------------------------------------------------
    // R5 — pause, configuration, custody, registry, ownership, drain surface
    // ---------------------------------------------------------------

    function test_OwnerPauseOnlyBlocksPermissionlessAdmission() public {
        (address poolLive, address gaugeLive,) = deployAuthenticatedPool(0, 0);
        listPaid(poolLive, gaugeLive);
        (address poolKill, address gaugeKill,) = deployAuthenticatedPool(1, 0);
        listPaid(poolKill, gaugeKill);

        vm.prank(stranger);
        vm.expectRevert();
        lister.setPaused(true);
        assertTrue(lister.paused() == false, "stranger cannot pause");

        vm.prank(daoOwner);
        lister.setPaused(true);
        assertTrue(lister.paused(), "paused");

        // paid admission blocked
        (address poolC, address gaugeC,) = deployAuthenticatedPool(3, 0);
        poolC;
        listPaidExpectRevert(gaugeC);

        // DAO-free addition continues
        (address poolD, address gaugeD,) = deployAuthenticatedPool(4, 0);
        listDao(poolD, gaugeD, 2);
        assertEq(
            uint8(lister.getListing(gaugeD).status), uint8(CurveGaugeLister.Status.DaoExempt), "dao path while paused"
        );

        // releases continue
        vm.warp(T0 + WEEK);
        (uint256 r,) = lister.checkpoint(gaugeLive);
        assertEq(r, QUARTER, "release while paused");

        // zero-weight confiscation continues
        killGauge(gaugeKill);
        uint256 seized = lister.confiscate(gaugeKill);
        assertEq(seized, FEE, "confiscation while paused");
        assertEq(token.balanceOf(address(fd)), FEE, "distributor paid while paused");

        // unpause restores admission
        vm.prank(daoOwner);
        lister.setPaused(false);
        listPaid(poolC, gaugeC);
        assertEq(uint8(lister.getListing(gaugeC).status), uint8(CurveGaugeLister.Status.Active), "unpaused admission");
    }

    // review1 finding 9: a mixed split onto identical endpoints makes the
    // frozen listing unreleasable (the shared adapter rejects the second
    // same-gauge/same-epoch deposit). The shared validator rejects it at
    // configuration time; 0/10000 single-share configs keep working.

    function test_ConstructorRejectsAliasedEndpoints() public {
        // Created BEFORE the armed reverts: the validator CREATE would
        // otherwise consume the next-call expectation.
        address okValidator = address(new AlwaysTrueTrustedValidator());

        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(votium), address(votium), 5000),
            // Healthy code-bearing validator (created before the armed
            // reverts): the NoCode(validator) guard runs before platform
            // validation, so these probes must supply code to keep
            // discriminating BadPlatformConfig.
            okValidator
        );
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(voteMarket), address(voteMarket), 1),
            okValidator
        );
        vm.expectRevert(abi.encodeWithSelector(CurveGaugeLister.BadPlatformConfig.selector));
        new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(votium), address(votium), 9999),
            okValidator
        );

        // Single-share constructions keep working, zero address allowed unused.
        CurveGaugeLister soloVm = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(0), address(voteMarket), 0),
            okValidator
        );
        assertEq(soloVm.owner(), daoOwner, "0-bps single-share constructor ok");
        CurveGaugeLister soloVotium = new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(votium), address(0), 10000),
            okValidator
        );
        assertEq(soloVotium.owner(), daoOwner, "10000-bps single-share constructor ok");
    }

    function test_PlatformChangesCannotRedirectExistingEscrow() public {
        (address poolA, address gaugeA,) = deployAuthenticatedPool(0, 0);
        listPaid(poolA, gaugeA);

        MockIncentivePlatform votium2 = new MockIncentivePlatform(address(token));
        MockIncentivePlatform voteMarket2 = new MockIncentivePlatform(address(token));
        uint256 listerBefore = token.balanceOf(address(lister));
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium2), address(voteMarket2), 2500));
        assertEq(token.balanceOf(address(lister)), listerBefore, "setter moved no tokens");
        assertEq(token.allowance(address(lister), address(votium)), 0, "setter created no allowance");
        assertEq(token.allowance(address(lister), address(voteMarket)), 0, "setter created no allowance 2");
        assertEq(token.allowance(address(lister), address(votium2)), 0, "setter created no allowance 3");

        vm.warp(T0 + WEEK);
        (uint256 r,) = lister.checkpoint(gaugeA);
        assertEq(r, QUARTER, "old escrow releases");
        // Original endpoints and original 5000/5000 split, not the new config.
        (uint256 amtA, uint256 execA, bytes32 receiptA) = votium.getDeposit(gaugeA, T0 + WEEK);
        assertEq(amtA, QUARTER / 2, "old votium share");
        assertTrue(execA == T0 + WEEK, "execution epoch");
        assertTrue(receiptA != bytes32(0), "receipt A");
        (, uint256 execB, bytes32 receiptB) = voteMarket.getDeposit(gaugeA, T0 + WEEK);
        assertTrue(receiptB != bytes32(0) && execB == T0 + WEEK, "old voteMarket share");
        assertEq(token.balanceOf(address(votium2)), 0, "new votium untouched");
        assertEq(token.balanceOf(address(voteMarket2)), 0, "new voteMarket untouched");

        // New listing pays the NEW defaults/split.
        votium2.setLister(address(lister));
        voteMarket2.setLister(address(lister));
        (address poolB, address gaugeB,) = deployAuthenticatedPool(1, 0);
        listPaid(poolB, gaugeB);
        assertEq(lister.getListing(gaugeB).votium, address(votium2), "new snapshot");
        assertEq(uint256(lister.getListing(gaugeB).votiumBps), 2500, "new bps snapshot");

        vm.warp(T0 + 2 * WEEK);
        (uint256 rB,) = lister.checkpoint(gaugeB);
        assertEq(rB, QUARTER, "new gauge releases");
        assertEq(token.balanceOf(address(votium2)), (QUARTER * 2500) / 10000, "new split votium");
        assertEq(token.balanceOf(address(voteMarket2)), QUARTER - (QUARTER * 2500) / 10000, "new split votemarket");
    }

    function test_TwoStepOwnershipTransfer() public {
        assertEq(lister.owner(), daoOwner, "explicit owner, not deployer");
        assertTrue(lister.owner() != address(this), "no silent deployer privilege");
        assertTrue(lister.pendingOwner() == address(0), "no pending initially");

        address newOwner = actor("nextDao");
        vm.prank(stranger);
        vm.expectRevert();
        lister.transferOwnership(newOwner);
        vm.prank(daoOwner);
        vm.expectRevert();
        lister.transferOwnership(address(0));

        vm.prank(daoOwner);
        vm.expectEmit(true, true, false, false);
        emit OwnershipTransferStarted(daoOwner, newOwner);
        lister.transferOwnership(newOwner);
        assertEq(lister.owner(), daoOwner, "owner unchanged until acceptance");
        assertEq(lister.pendingOwner(), newOwner, "nonzero pending owner");

        // Old owner keeps rights pre-acceptance but cannot be the accepter.
        vm.prank(daoOwner);
        lister.setPaused(true);
        assertTrue(lister.paused(), "old owner retains rights until accept");
        vm.prank(daoOwner);
        lister.setPaused(false);

        vm.prank(stranger);
        vm.expectRevert();
        lister.acceptOwnership();
        vm.prank(newOwner);
        vm.expectEmit(true, true, false, false);
        emit OwnershipTransferred(daoOwner, newOwner);
        lister.acceptOwnership();
        assertEq(lister.owner(), newOwner, "new owner active");
        assertEq(lister.pendingOwner(), address(0), "pending cleared");

        vm.prank(daoOwner);
        vm.expectRevert();
        lister.setPaused(true);
        vm.prank(newOwner);
        lister.setPaused(true);
        assertTrue(lister.paused(), "new owner configures");
        // The old owner cannot list for free either.
        (address pool, address gauge,) = deployAuthenticatedPool(3, 0);
        vm.prank(daoOwner);
        vm.expectRevert();
        lister.listGaugeNoEscrow(gauge, 0);
        vm.prank(newOwner);
        lister.listGaugeNoEscrow(gauge, 0);
        assertEq(uint8(lister.getListing(gauge).status), uint8(CurveGaugeLister.Status.DaoExempt), "new owner path");
    }

    function test_NoOwnerWithdrawalOrArbitraryExecutionSurface() public {
        (address pool, address gauge,) = deployAuthenticatedPool(0, 0);
        listPaid(pool, gauge);
        uint256 listerBal = token.balanceOf(address(lister));
        uint256 ownerBal = token.balanceOf(daoOwner);

        // No owner withdrawal/sweep/rescue/execute/mark-killed surface exists:
        // review1 finding 4 (the same capabilities with COMPLETE, correctly
        // ABI-encoded payloads — real token, valid recipient, spendable
        // amount, properly encoded dynamic arguments — executed AS OWNER and
        // again as a stranger), plus the full setKilled(address,bool) probe
        // from the retired mock-controller permission test. Nothing can pass
        // on a bare-selector decoding accident, and an owner-only function
        // cannot hide behind its argument shape.
        bytes[] memory innerCalls = new bytes[](1);
        innerCalls[0] = abi.encodeWithSignature("transfer(address,uint256)", address(stranger), uint256(1e18));
        bytes[] memory payloads = new bytes[](13);
        payloads[0] = abi.encodeWithSignature("withdraw()");
        payloads[1] = abi.encodeWithSignature("withdraw(uint256)", uint256(1));
        payloads[2] = abi.encodeWithSignature("sweep(address)", address(token));
        payloads[3] = abi.encodeWithSignature("rescue(address)", address(token));
        payloads[4] = abi.encodeWithSignature(
            "rescue(address,address,uint256)", address(token), address(stranger), uint256(1e18)
        );
        payloads[5] = abi.encodeWithSignature(
            "execute(address,bytes)",
            address(token),
            abi.encodeWithSignature("transfer(address,uint256)", address(stranger), uint256(1e18))
        );
        payloads[6] = abi.encodeWithSignature("multicall(bytes[])", innerCalls);
        payloads[7] = abi.encodeWithSignature("markKilled(address)", gauge);
        payloads[8] = abi.encodeWithSignature("change_gauge_weight(address,uint256)", gauge, uint256(0));
        payloads[9] = abi.encodeWithSignature("setKilled(address,bool)", gauge, true);
        payloads[10] = abi.encodeWithSignature("removeGauge(address)", gauge);
        payloads[11] = abi.encodeWithSignature("setFeeDistributor(address)", address(fd));
        payloads[12] = abi.encodeWithSignature("refund(address)", payer);
        bool ok;
        for (uint256 i = 0; i < payloads.length; ++i) {
            vm.prank(daoOwner);
            (ok,) = address(lister).call(payloads[i]);
            assertFalse(ok, "full-ABI forbidden payload must fail as owner");
            vm.prank(stranger);
            (ok,) = address(lister).call(payloads[i]);
            assertFalse(ok, "full-ABI forbidden payload must fail as stranger");
        }
        // No receive/fallback: raw value transfer fails.
        (ok,) = address(lister).call{value: 1}("");
        assertFalse(ok, "no receive");

        assertEq(token.balanceOf(address(lister)), listerBal, "balances unchanged");
        assertEq(token.balanceOf(daoOwner), ownerBal, "owner gained nothing");
        assertEq(address(lister).balance, 0, "no ETH custody");

        // Full read surface of plan §3.1 exists with exact constants.
        assertEq(lister.WEEK(), WEEK, "WEEK");
        assertEq(lister.FEE(), FEE, "FEE");
        assertEq(lister.QUARTER(), QUARTER, "QUARTER");
        assertEq(lister.EPOCHS(), 4, "EPOCHS");
        assertEq(lister.BPS(), 10_000, "BPS");
        assertEq(lister.INITIAL_WEIGHT(), 0, "INITIAL_WEIGHT");
        assertEq(lister.epochStart(T0 + 123), T0, "epochStart floors");
        assertEq(lister.crvUSD(), address(token), "crvUSD immutable");
        assertEq(lister.controller(), address(controller), "controller immutable");
        assertEq(lister.feeDistributor(), address(fd), "feeDistributor immutable");
    }

    /// @dev auditfix001 §2/§5 (V-H01 admission defense): paid positive-share
    /// admissions fail for missing, reverting and malformed readiness getters
    /// with the failure traced AT the readiness read (exact propagated
    /// selector, no fee/custody/record/controller/receipt effect); both
    /// single-share extremes skip the unused faulty endpoint; the DAO-free
    /// path stays independent of readiness; a healthy paid admission calls
    /// no deposit and performs no FeeDistributor checkpoint.
    function test_AuditH01_ReadinessGetterFailuresAndZeroShareExemption() public {
        uint256 payerBefore = token.balanceOf(payer);
        uint256 listerBefore = token.balanceOf(address(lister));
        uint256 addsBefore = controller.addCalls();

        // (a) Missing getter: no lister() on the endpoint at all; the
        // staticcall reverts with empty returndata and the hard failure
        // propagates.
        NoListerGetterPlatform missing = new NoListerGetterPlatform(address(token));
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(missing), address(voteMarket), 5000));
        (address poolA, address gaugeA,) = deployAuthenticatedPool(4, 0);
        vm.prank(payer);
        vm.expectRevert();
        lister.listGauge(gaugeA);

        // (b) Reverting getter: the fault's own selector propagates — proof
        // the revert IS the readiness read, before fee pull, listing effects
        // or controller addition.
        FaultyListerGetterPlatform reverting = new FaultyListerGetterPlatform(address(token), 1);
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(reverting), address(voteMarket), 5000));
        (address poolB, address gaugeB,) = deployAuthenticatedPool(5, 0);
        vm.prank(payer);
        vm.expectRevert(FaultyListerGetterPlatform.ListerReadFailed.selector);
        lister.listGauge(gaugeB);

        // (c) Malformed short-return getter: ABI-decode failure reverts.
        FaultyListerGetterPlatform shortRet = new FaultyListerGetterPlatform(address(token), 2);
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(shortRet), address(voteMarket), 5000));
        (address poolC, address gaugeC,) = deployAuthenticatedPool(6, 0);
        vm.prank(payer);
        vm.expectRevert();
        lister.listGauge(gaugeC);

        // Nothing persisted through any failed admission.
        assertEq(token.balanceOf(payer), payerBefore, "readiness failures moved no fee");
        assertEq(token.balanceOf(address(lister)), listerBefore, "readiness failures moved no custody");
        assertEq(lister.totalEscrow(), 0, "no liability created");
        assertNoRecord(gaugeA);
        assertNoRecord(gaugeB);
        assertNoRecord(gaugeC);
        assertEq(controller.addCalls(), addsBefore, "no controller addition on readiness failure");
        assertEq(votium.depositCount() + voteMarket.depositCount(), 0, "no platform deposit attempted");
        assertEq(token.balanceOf(address(fd)), 0, "no FeeDistributor interaction");
        assertEq(token.allowance(payer, address(lister)), type(uint256).max, "allowance untouched");

        // (d) listGaugeNoEscrow stays independent of platform readiness.
        listDao(poolA, gaugeA, 0);
        assertEq(
            uint8(lister.getListing(gaugeA).status),
            uint8(CurveGaugeLister.Status.DaoExempt),
            "DAO path needs no platform readiness"
        );

        // (e) Zero-share exemption: each single-share extreme skips the
        // unused faulty endpoint entirely.
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(missing), address(voteMarket), 0));
        (address poolD, address gaugeD,) = deployAuthenticatedPool(7, 0);
        listPaid(poolD, gaugeD);
        assertEq(
            uint8(lister.getListing(gaugeD).status), uint8(CurveGaugeLister.Status.Active), "0-bps skips faulty votium"
        );
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(reverting), 10_000));
        (address poolE, address gaugeE,) = deployAuthenticatedPool(8, 0);
        listPaid(poolE, gaugeE);
        assertEq(
            uint8(lister.getListing(gaugeE).status),
            uint8(CurveGaugeLister.Status.Active),
            "10000-bps skips faulty votemarket"
        );

        // (f) Healthy paid admission calls no deposit and no FD checkpoint.
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 5000));
        uint256 fdCalls = fd.checkpointCalls();
        uint256 deposits = votium.depositCount() + voteMarket.depositCount();
        (address poolF, address gaugeF,) = deployAuthenticatedPool(9, 0);
        listPaid(poolF, gaugeF);
        assertEq(fd.checkpointCalls(), fdCalls, "admission performs no FeeDistributor checkpoint");
        assertEq(votium.depositCount() + voteMarket.depositCount(), deposits, "admission calls no platform deposit");
    }
}
