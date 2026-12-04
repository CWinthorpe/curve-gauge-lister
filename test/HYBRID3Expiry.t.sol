// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {TestBase, Vm} from "./TestBase.sol";
import {CurveGaugeLister} from "../contracts/CurveGaugeLister.sol";
import {MockERC20} from "../contracts/mocks/MockERC20.sol";
import {MockGauge} from "../contracts/mocks/MockGauge.sol";
import {MockListingController} from "../contracts/mocks/MockListingController.sol";
import {MockFeeDistributor} from "../contracts/mocks/MockFeeDistributor.sol";
import {MockIncentivePlatform} from "../contracts/mocks/MockIncentivePlatform.sol";
import {AlwaysTrueTrustedValidator} from "./mocks/TrustedFactoryMocks.sol";

interface VmEtchX {
    function etch(address target, bytes calldata newRuntime) external;
    function mockCall(address target, bytes calldata data, bytes memory returnData) external;
    function clearMockedCalls() external;
}

/// @dev One venue receipt face at a scheduled key: (amount, executionEpoch,
/// receipt) exactly as the venue's own getDeposit answers.
struct ReceiptFace {
    uint256 amount;
    uint256 executionEpoch;
    bytes32 receipt;
}

/// @dev COMPLETE retention snapshot: the whole materialized Listing tuple,
/// every receipt face at every scheduled key on BOTH venues, the FD
/// cursor/accounted-balance/bucket window, call counts, two-sided custody,
/// all three lister-side allowances and the aggregate liability. A failed
/// expiry attempt must leave ALL of this unchanged (spec §8.4 identity 4 /
/// §8.3 full oracles) — not merely the handful of fields an earlier helper
/// compared.
struct RetentionSnap {
    CurveGaugeLister.Listing rec;
    ReceiptFace[4] votiumFaces;
    ReceiptFace[4] vmFaces;
    uint256 fdCursor;
    uint256 fdAccounted;
    uint256 fdBucketFloor;
    uint256[24] fdBuckets;
    uint256 votiumDeposits;
    uint256 vmDeposits;
    uint256 listerBalance;
    uint256 fdBalance;
    uint256 allowanceVotium;
    uint256 allowanceVoteMarket;
    uint256 allowanceFd;
    uint256 escrow;
    address gauge;
    uint256 listedAt;
}

/// @dev Caller without any receive arm: settles through the permissionless
/// entry points and can hold no ETH (H3-X02 callable-by-any-address cell).
contract NoReceiveCaller {
    function poke(address target, bytes calldata data) external returns (bool, bytes memory) {
        return target.call(data);
    }
}

/// @dev Generic self-funded payer contract (also a non-ETH-receiving caller).
contract OutsiderCaller {
    function settle(address lister, address gauge) external returns (bool ok, bytes memory ret) {
        (ok, ret) = address(lister).call(abi.encodeWithSelector(CurveGaugeLister.checkpoint.selector, gauge));
    }
}

/// @title HYBRID3ExpiryTest
/// @notice The six born expiry identities of plans/HYBRID3-SPEC.md §8.4 on
/// the two-clocks law (H3-X01..X04): fixed 12-week expiry of unreleased
/// paid escrow measured from the ACTUAL listing timestamp, permissionless
/// dispatch with kill-priority preserved BELOW the deadline and an
/// independent, gauge-read-free expiry branch AT/AFTER it, common atomic
/// safe-FD completion for both triggers, payer-facing semantics, and
/// multi-listing isolation with frozen anchors.
contract HYBRID3ExpiryTest is TestBase {
    VmEtchX internal constant vmx = VmEtchX(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 internal constant FEE = 10_000e18;
    uint256 internal constant QUARTER = 2_500e18;
    uint256 internal constant WEEK = 604800;
    uint256 internal constant EXPIRY = 7_257_600; // 12 weeks
    /// @notice Thursday 2026-11-12 00:00 UTC (baseline fixture anchor).
    uint256 internal constant T0 = 1794441600;

    bytes32 internal constant T_ESCROW_CONFISCATED = keccak256("EscrowConfiscated(address,address,uint256,uint256)");
    bytes32 internal constant T_ESCROW_EXPIRED = keccak256("EscrowExpired(address,address,uint256,uint256)");
    bytes32 internal constant T_FEE_CHECKPOINT_RESULT = keccak256("FeeCheckpointResult(bool)");
    bytes32 internal constant T_QUARTER_RELEASED = keccak256("QuarterReleased(address,uint256,uint256,uint256)");

    MockERC20 internal token;
    MockFeeDistributor internal fd;
    MockListingController internal controller;
    MockIncentivePlatform internal votium;
    MockIncentivePlatform internal voteMarket;
    CurveGaugeLister internal lister;

    address internal daoOwner;
    address internal controllerDao;
    address internal fdAdmin;
    address internal payer;
    address internal stranger;

    function setUp() public {
        daoOwner = actor("daoMultisig");
        controllerDao = actor("controllerDao");
        fdAdmin = actor("fdAdmin");
        payer = actor("payer");
        stranger = actor("stranger");
        _compose();
    }

    /// @dev Fresh world on fresh mocks at T0 (unpaused, both adapters bound).
    function _compose() internal {
        token = new MockERC20(18);
        controller = new MockListingController(controllerDao, int128(2));
        vm.warp(T0);
        fd = new MockFeeDistributor(address(token), fdAdmin, T0);
        votium = new MockIncentivePlatform(address(token));
        voteMarket = new MockIncentivePlatform(address(token));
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
        vm.prank(daoOwner);
        lister.setPaused(false);
        token.mint(payer, 100 * FEE);
        vm.startPrank(payer);
        token.approve(address(lister), type(uint256).max);
        vm.stopPrank();
    }

    function listFreshAt(uint256 when) internal returns (address gauge) {
        vm.warp(when);
        gauge = address(new MockGauge(address(new MockERC20(18))));
        vm.prank(payer);
        lister.listGauge(gauge);
    }

    /// @dev Space the shared FD cursor so the next settlement's mandatory
    /// public checkpoint is cooldown-eligible (disclosed fixture control,
    /// same convention as the settlement suite).
    function _fdSpace() internal {
        fd.setLastTokenTime(block.timestamp - 2 days);
    }

    // ---------------------------------------------------------------
    // 1. actual-listing-timestamp clock
    // ---------------------------------------------------------------

    function test_H3_ExpiryUsesActualListingTimestamp() public {
        // Exactly on the Thursday boundary.
        address gExact = listFreshAt(T0);
        CurveGaugeLister.Listing memory recE = lister.getListing(gExact);
        assertEq(recE.listedAt, T0, "exact-Thursday listedAt");
        assertEq(recE.listingEpoch, T0, "exact-Thursday listingEpoch");
        assertEq(recE.expiryAt, T0 + EXPIRY, "exact-Thursday expiry = actual+12w");
        assertEq(lister.EXPIRY(), EXPIRY, "EXPIRY constant is 7,257,600");

        // One second BEFORE the Thursday boundary: distinct listedAt/floor;
        // first ordinary quarter matures one second later, yet expiry keeps
        // the FULL twelve weeks from the actual timestamp (H3-X01).
        address gPre = listFreshAt(T0 - 1);
        CurveGaugeLister.Listing memory recP = lister.getListing(gPre);
        assertEq(recP.listedAt, T0 - 1, "pre-Thursday listedAt");
        assertEq(recP.listingEpoch, T0 - WEEK, "pre-Thursday floor is the PRIOR Thursday");
        assertTrue(recP.listedAt != recP.listingEpoch, "stored fact is the actual timestamp, not its floor");
        assertEq(recP.expiryAt, T0 - 1 + EXPIRY, "pre-Thursday expiry = actual+12w (full twelve weeks)");
        vm.warp(T0 - 1);
        assertEq(lister.releasable(gPre), 0, "nothing due one second before the boundary");
        vm.warp(T0);
        assertEq(lister.releasable(gPre), QUARTER, "first ordinary quarter matures one second after listing");
        // Still fully releasable just before its own deadline; forfeits at it.
        vm.warp(T0 - 1 + EXPIRY - 1);
        (uint256 rLate, uint256 cLate) = lister.checkpoint(gPre);
        assertEq(rLate, 4 * QUARTER, "a near-deadline call still releases all four quarters");
        assertEq(cLate, 0, "pre-deadline forfeits nothing");

        // One second AFTER the boundary.
        address gPost = listFreshAt(T0 + 1);
        CurveGaugeLister.Listing memory recQ = lister.getListing(gPost);
        assertEq(recQ.listedAt, T0 + 1, "post-Thursday listedAt");
        assertEq(recQ.listingEpoch, T0, "post-Thursday floor is THIS Thursday");
        assertEq(recQ.expiryAt, T0 + 1 + EXPIRY, "post-Thursday expiry = actual+12w");

        // DAO-free: listedAt stamped, expiryAt zero forever; 13 weeks later
        // it never expires and never acquires liability.
        vm.warp(T0);
        address gDao = address(new MockGauge(address(new MockERC20(18))));
        vm.prank(daoOwner);
        lister.listGaugeNoEscrow(gDao, 123);
        CurveGaugeLister.Listing memory recD = lister.getListing(gDao);
        assertEq(recD.listedAt, T0, "DAO-free actual listedAt");
        assertEq(recD.expiryAt, 0, "DAO-free expiryAt is zero");
        assertEq(uint8(recD.status), uint8(CurveGaugeLister.Status.DaoExempt), "DAO-free status");
        vm.warp(T0 + 13 * WEEK);
        (uint256 rD, uint256 cD) = lister.checkpoint(gDao);
        assertEq(rD + cD, 0, "DAO-free never releases");
        assertEq(lister.confiscate(gDao), 0, "DAO-free never forfeits");
        assertEq(uint8(lister.getListing(gDao).status), uint8(CurveGaugeLister.Status.DaoExempt), "still DaoExempt");
        assertEq(lister.getListing(gDao).expiryAt, 0, "still no expiry acquired");
        assertEq(lister.totalEscrow(), 2 * FEE, "only the two paid records hold liability");
    }

    // ---------------------------------------------------------------
    // 2. boundary dispatch + matured-unpaid priority
    // ---------------------------------------------------------------

    function test_H3_ExpiryBoundariesAndMaturedUnpaidPriority() public {
        // expiry - 1: ordinary release branch is selected.
        address gA = listFreshAt(T0);
        vm.warp(T0 + EXPIRY - 1);
        (uint256 rA, uint256 cA) = lister.checkpoint(gA);
        assertEq(rA, 4 * QUARTER, "expiry-1 releases all matured quarters");
        assertEq(cA, 0, "expiry-1 forfeits nothing");
        assertEq(
            uint8(lister.getListing(gA).status), uint8(CurveGaugeLister.Status.Exhausted), "Exhausted before deadline"
        );

        // release counts 0..3 across independent live gauges: at equality the
        // entire still-unspent remainder goes to the FD; already-funded
        // quarters are untouched at the venues.
        uint256[4] memory counts = [uint256(0), 1, 2, 3];
        address[] memory gs = new address[](4);
        for (uint256 i = 0; i < 4; ++i) {
            gs[i] = listFreshAt(T0 + (i + 1) * WEEK); // distinct timestamps/snapshots stay legal
            for (uint256 k = 0; k < counts[i]; ++k) {
                _fdSpace();
                vm.warp(T0 + (i + 1) * WEEK + (k + 1) * WEEK);
                (uint256 rr,) = lister.checkpoint(gs[i]);
                assertEq(rr, QUARTER, "sequential funding before expiry");
            }
        }
        // Advance every live record well past its own deadline and settle.
        vm.warp(T0 + 20 * WEEK);
        for (uint256 i = 0; i < 4; ++i) {
            _h2SettlePastDeadline(gs[i], counts[i]);
        }

        // expiry + 1: the boundary witness at one second AFTER the deadline,
        // on its own record (split out for stack relief).
        _h2ExpiryPlusOne();

        // Equality dispatch on a gauge killed BEFORE the deadline but never
        // observed: at/after the deadline the reason is Expired regardless
        // (the flag is not queried; the destination is the same).
        address gK = listFreshAt(T0);
        MockGauge(gK).setKilled(true);
        vm.warp(T0 + EXPIRY);
        _fdSpace();
        vm.recordLogs();
        (uint256 rK, uint256 cK) = lister.checkpoint(gK);
        assertEq(rK, 0, "equality is expired, not late-release");
        assertEq(cK, FEE, "whole fee forfeits at equality");
        Vm.Log[] memory logsK = vm.getRecordedLogs();
        assertTrue(hasEventFrom(logsK, address(lister), T_ESCROW_EXPIRED), "expired event at equality");
        assertFalse(
            hasEventFrom(logsK, address(lister), T_ESCROW_CONFISCATED), "kill reason not used at/after deadline"
        );

        // Exhausted stays Exhausted forever; expiry cannot retrieve from a
        // venue or resurrect a zero balance.
        vm.warp(T0 + EXPIRY + WEEK);
        vm.recordLogs();
        (uint256 rE2, uint256 cE2) = lister.checkpoint(gA);
        assertEq(rE2 + cE2, 0, "Exhausted no-op past deadline");
        assertEq(lister.confiscate(gA), 0, "Exhausted confiscate no-op");
        assertEq(countEvents(vm.getRecordedLogs(), address(lister), T_ESCROW_EXPIRED), 0, "no event on terminal no-op");
        assertEq(uint8(lister.getListing(gA).status), uint8(CurveGaugeLister.Status.Exhausted), "Exhausted forever");
    }

    /// @dev Split-out settle cell of identity 2 (stack relief).
    function _h2SettlePastDeadline(address gauge, uint256 funded) private {
        uint256 expected = FEE - funded * QUARTER;
        _fdSpace();
        uint256 fdBefore = token.balanceOf(address(fd));
        vm.recordLogs();
        (uint256 rX, uint256 cX) = lister.checkpoint(gauge);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(rX, 0, "at-deadline call releases nothing");
        assertEq(cX, expected, "at-deadline forfeits exactly the unspent remainder");
        assertEq(token.balanceOf(address(fd)) - fdBefore, expected, "FD gained exactly the remainder");
        assertTrue(hasEventFrom(logs, address(lister), T_ESCROW_EXPIRED), "EscrowExpired emitted");
        assertFalse(hasEventFrom(logs, address(lister), T_ESCROW_CONFISCATED), "no EscrowConfiscated on expiry");
        assertEq(uint8(lister.getListing(gauge).status), uint8(CurveGaugeLister.Status.Expired), "Expired terminal");
        CurveGaugeLister.Listing memory rec = lister.getListing(gauge);
        assertEq(rec.confiscated, expected, "confiscated ledger");
        assertEq(rec.released, funded * QUARTER, "spent quarters unchanged");
        assertEq(rec.remaining, 0, "zero remaining liability");
        // Earlier spent quarters untouched: their receipts survive.
        (uint256 amt0,, bytes32 rcpt0) = votium.getDeposit(gauge, lister.epochStart(rec.listedAt) + WEEK);
        if (funded >= 1) {
            assertEq(amt0, QUARTER / 2, "pre-expiry funded quarter survives");
            assertTrue(rcpt0 != bytes32(0), "pre-expiry receipt survives");
        } else {
            assertEq(amt0 + uint256(rcpt0), 0, "unfunded quarter never reached the venue");
        }
    }

    /// @dev Split-out expiry+1 boundary cell of identity 2 (stack relief).
    /// No late-release grace exists between the deadline and the next tick:
    /// one second AFTER expiry the same FD-only dispatch as equality holds
    /// and the release branch stays closed (spec §8.4 identity 2:
    /// "expiry-1, expiry, expiry+1").
    function _h2ExpiryPlusOne() private {
        address gB1 = listFreshAt(T0 + 2 * WEEK);
        vm.warp(T0 + 2 * WEEK + EXPIRY + 1);
        _fdSpace();
        vm.recordLogs();
        (uint256 rB1, uint256 cB1) = lister.checkpoint(gB1);
        assertEq(rB1, 0, "expiry+1 releases nothing");
        assertEq(cB1, FEE, "expiry+1 forfeits the whole remainder");
        assertEq(uint8(lister.getListing(gB1).status), uint8(CurveGaugeLister.Status.Expired), "Expired at expiry+1");
        assertEq(lister.confiscate(gB1), 0, "expiry+1 replay is a no-op");
        assertTrue(hasEventFrom(vm.getRecordedLogs(), address(lister), T_ESCROW_EXPIRED), "expiry+1 EscrowExpired");
    }

    // ---------------------------------------------------------------
    // 3. bypasses gauge and venues, never the FD
    // ---------------------------------------------------------------

    function test_H3_ExpiryBypassesGaugeAndVenuesButNotFd() public {
        // (a) Pre-expiry, a dead gauge ABI blocks EVERYTHING on the release
        // path (fail-closed read); at/after expiry the same dead ABI cannot
        // veto the independent expiry branch (H3-X03 named exception).
        address gA = listFreshAt(T0);
        MockGauge(gA).setKilledReadRevert(true);
        vm.warp(T0 + WEEK);
        vm.expectRevert(MockGauge.KilledReadFailed.selector);
        lister.checkpoint(gA);
        vm.warp(T0 + EXPIRY);
        _fdSpace();
        (uint256 rA, uint256 cA) = lister.checkpoint(gA);
        assertEq(rA, 0, "expiry releases nothing");
        assertEq(cA, FEE, "dead gauge ABI did not veto expiry forfeiture");
        assertEq(uint8(lister.getListing(gA).status), uint8(CurveGaugeLister.Status.Expired), "Expired with dead ABI");

        // (b) Pre-expiry, a dead positive-share venue blocks releases; the
        // deadline branch never touches venues.
        address gB = listFreshAt(T0 + WEEK);
        vm.warp(T0 + 2 * WEEK);
        votium.setFailureMode(1);
        vm.expectRevert(MockIncentivePlatform.DepositFailed.selector);
        lister.checkpoint(gB);
        votium.setFailureMode(0);
        vm.warp(T0 + WEEK + EXPIRY);
        _fdSpace();
        (uint256 rB, uint256 cB) = lister.checkpoint(gB);
        assertEq(rB + cB, FEE, "venue death never blocks (or aliases) the expiry branch");
        assertEq(
            uint8(lister.getListing(gB).status), uint8(CurveGaugeLister.Status.Expired), "Expired via FD-only path"
        );
        assertEq(votium.depositCount() + voteMarket.depositCount(), 0, "expiry branch made no venue call");

        // (c) The FD checks still bind the expiry path: killed FD blocks the
        // forfeiture, the record stays Active with full liability retained.
        address gC = listFreshAt(T0 + 2 * WEEK);
        vm.warp(T0 + 2 * WEEK + EXPIRY);
        fd.setKilled(true);
        vm.expectRevert(CurveGaugeLister.DistributorUnusable.selector);
        lister.checkpoint(gC);
        fd.setKilled(false);
        assertEq(
            uint8(lister.getListing(gC).status), uint8(CurveGaugeLister.Status.Active), "unusable FD keeps it Active"
        );
        assertEq(lister.getListing(gC).remaining, FEE, "liability retained under FD failure");
        // A cleared kill flag can NEVER restore venue eligibility after the
        // deadline (H3-X03): even the healthy path stays closed.
        address gD = listFreshAt(T0 + 3 * WEEK);
        vm.warp(T0 + 3 * WEEK + EXPIRY);
        _fdSpace();
        (uint256 rD, uint256 cD) = lister.checkpoint(gD);
        assertEq(rD, 0, "no post-deadline release even while live and healthy");
        assertEq(cD, FEE, "post-deadline is FD-only");

        // (d) Wrong-token FD destination reverts (constructed check cannot
        // be swapped: immutables). Exercise via a fresh core wired to a
        // mismatching distributor: construction itself refuses.
        vm.chainId(1);
        MockFeeDistributor wrongFd = new MockFeeDistributor(address(new MockERC20(18)), fdAdmin, block.timestamp);
        try new CurveGaugeLister(
            daoOwner,
            address(token),
            address(controller),
            address(wrongFd),
            CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        ) {
            assertTrue(false, "wrong-token FD must be refused at construction");
        } catch {}
    }

    // ---------------------------------------------------------------
    // 4. FD-failure retry is atomic
    // ---------------------------------------------------------------

    function test_H3_ExpiryFdFailureRetryIsAtomic() public {
        // Zero-released record.
        address g = listFreshAt(T0);
        // Partially released companion: two quarters funded BEFORE its
        // deadline; every failed expiry attempt must preserve the COMPLETE
        // before/after state of this partially released listing, including
        // both spent receipt faces (§8.4 identity 4).
        address gp = listFreshAt(T0 - 2 * WEEK);
        vm.warp(T0 - WEEK);
        (uint256 p1,) = lister.checkpoint(gp);
        assertEq(p1, QUARTER, "companion quarter one released");
        vm.warp(T0);
        (uint256 p2,) = lister.checkpoint(gp);
        assertEq(p2, QUARTER, "companion quarter two released");

        vm.warp(T0 + EXPIRY); // both records at/after their own deadlines

        RetentionSnap memory base = _captureRetention(g, T0, true);
        RetentionSnap memory baseP = _captureRetention(gp, T0 - 2 * WEEK, true);
        assertEq(uint8(baseP.rec.status), uint8(CurveGaugeLister.Status.Active), "companion Active past deadline");
        assertEq(baseP.rec.released, 2 * QUARTER, "companion released ledger pre-attempt");
        assertEq(baseP.rec.epochsReleased, 2, "companion funded count pre-attempt");

        // Poison matrix — every attempt reverts and the COMPLETE snapshot
        // (record tuple, liability, custody, every receipt face, FD
        // cursor/accounted-balance/buckets, allowances, logs) is unchanged
        // for BOTH the zero-released and the partially released record.
        fd.setCanCheckpoint(false);
        _expectAtomicFail(g, T0, true, "public checkpoint disabled");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "public checkpoint disabled (partial)");
        fd.setCanCheckpoint(true);

        fd.setLastTokenTime(block.timestamp);
        _expectAtomicFail(g, T0, true, "strict cooldown");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "strict cooldown (partial)");
        fd.setLastTokenTime(T0);

        fd.setLastTokenTime(0);
        _expectAtomicFail(g, T0, true, "zero cursor");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "zero cursor (partial)");
        fd.setLastTokenTime(T0);

        fd.setLastTokenTime(block.timestamp + WEEK);
        _expectAtomicFail(g, T0, true, "future cursor");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "future cursor (partial)");
        fd.setLastTokenTime(T0);

        // Missing checkpoint progress (no-op checkpoint) and cursor-only
        // false success are caught by the mandatory postconditions.
        fd.setCheckpointMode(1);
        _expectAtomicFail(g, T0, true, "no-op checkpoint");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "no-op checkpoint (partial)");
        fd.setCheckpointMode(2);
        _expectAtomicFail(g, T0, true, "cursor-only checkpoint");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "cursor-only checkpoint (partial)");
        fd.setCheckpointMode(0);

        // Short transfer: a taxed transfer that delivers less than debited
        // fails the two-sided custody check.
        token.setTransferBehavior(10, false, false); // 0.1% burn
        _expectAtomicFail(g, T0, true, "short transfer");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "short transfer (partial)");
        token.setTransferBehavior(0, false, false);

        _h4DestinationFaults(g, gp, base, baseP);
        _h4CompletionRetries(g, gp, base, baseP);
    }

    /// @dev Identity 4 tail part one (stack relief): the three destination
    /// cells the conformance ruling named — stale/week-floor horizon against
    /// an EXPIRED Active record, runtime wrong-token FD and no-code FD —
    /// each with complete retention. The retained Settlement stale/horizon
    /// tests keep listings below expiry to preserve the KILL branch; they
    /// are not reused as this matrix (§8.3/§8.4 identity 4). Runtime
    /// destination failure here is distinct from the constructor rejection
    /// exercised in identity 3.
    function _h4DestinationFaults(address g, address gp, RetentionSnap memory base, RetentionSnap memory baseP)
        private
    {
        // 40-week-stale week-floor cursor beyond FD_ACCOUNTING_HORIZON_WEEKS.
        fd.setLastTokenTime((block.timestamp / WEEK) * WEEK - 40 * WEEK);
        _expectAtomicFail(g, T0, true, "stale/week-floor horizon");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "stale/week-floor horizon (partial)");
        fd.setLastTokenTime(T0);

        // Runtime WRONG-TOKEN FD: the pinned destination starts honest and
        // is intercepted into returning a foreign token only at settlement
        // read time. Step 1 refuses before any transfer or checkpoint.
        bytes memory tokenCalldata = abi.encodeWithSignature("token()");
        vmx.mockCall(address(fd), tokenCalldata, abi.encode(address(new MockERC20(18))));
        _expectAtomicFail(g, T0, true, "runtime wrong-token FD");
        _expectAtomicFail(gp, T0 - 2 * WEEK, true, "runtime wrong-token FD (partial)");
        vmx.clearMockedCalls();

        // NO-CODE FD: the destination runtime is etched away (captured code
        // restored afterwards); step 1 refuses before any external read.
        bytes memory fdCode = address(fd).code;
        require(fdCode.length > 0, "FD had runtime to capture");
        vmx.etch(address(fd), "");
        _expectAtomicFail(g, T0, false, "no-code FD");
        _expectAtomicFail(gp, T0 - 2 * WEEK, false, "no-code FD (partial)");
        vmx.etch(address(fd), fdCode);
        require(address(fd).code.length > 0, "FD runtime restored");
        // The etch round-trip left the destination's own accounting state
        // exactly as the clean baseline recorded it.
        assertEq(fd.last_token_time(), base.fdCursor, "FD cursor survived the etch round-trip");
        assertEq(fd.token_last_balance(), base.fdAccounted, "FD accounted balance survived the etch round-trip");
    }

    /// @dev Identity 4 tail part two (stack relief): direct eligible retry
    /// terminalizes each record ONCE — full fee for the zero-released
    /// record, exactly the unspent remainder for the partially released
    // companion, whose spent quarters and receipt faces survive intact —
    /// followed by pure no-op replays.
    function _h4CompletionRetries(address g, address gp, RetentionSnap memory base, RetentionSnap memory baseP)
        private
    {
        _h4RetryZeroReleased(g, base);
        _h4RetryPartial(gp, baseP);
    }

    function _h4RetryZeroReleased(address g, RetentionSnap memory base) private {
        _fdSpace();
        vm.recordLogs();
        (uint256 r2, uint256 c2) = lister.checkpoint(g);
        Vm.Log[] memory okLogs = vm.getRecordedLogs();
        assertEq(r2, 0, "retry releases nothing");
        assertEq(c2, FEE, "retry forfeits the whole remainder");
        assertEq(token.balanceOf(address(fd)), base.fdBalance + FEE, "exact FD credit");
        assertEq(token.balanceOf(address(lister)), base.listerBalance - FEE, "exact core debit");
        assertEq(uint8(lister.getListing(g).status), uint8(CurveGaugeLister.Status.Expired), "terminal Expired");
        assertTrue(hasEventFrom(okLogs, address(lister), T_ESCROW_EXPIRED), "one EscrowExpired");
        assertEq(countEvents(okLogs, address(lister), T_ESCROW_EXPIRED), 1, "exactly one expiry event");
        assertTrue(hasEventFrom(okLogs, address(lister), T_FEE_CHECKPOINT_RESULT), "accounting success event");
        assertEq(fd.last_token_time(), block.timestamp, "cursor accounted in-tx");
        assertEq(fd.token_last_balance(), token.balanceOf(address(fd)), "accounted balance equals custody");

        (uint256 r3, uint256 c3) = lister.checkpoint(g);
        assertEq(r3 + c3, 0, "replay no-op");
        assertEq(lister.confiscate(g), 0, "replay confiscate no-op");
        assertEq(token.balanceOf(address(fd)), base.fdBalance + FEE, "no double payment");
    }

    function _h4RetryPartial(address gp, RetentionSnap memory baseP) private {
        // Partial companion: exactly the still-unspent remainder is
        // forfeited; the two released quarters, both receipt faces and the
        // venue custody recorded in baseP stay untouched.
        _fdSpace();
        vm.recordLogs();
        (uint256 r4, uint256 c4) = lister.checkpoint(gp);
        Vm.Log[] memory okLogsP = vm.getRecordedLogs();
        assertEq(r4, 0, "companion retry releases nothing");
        assertEq(c4, FEE - 2 * QUARTER, "companion forfeits exactly the unspent remainder");
        assertEq(uint8(lister.getListing(gp).status), uint8(CurveGaugeLister.Status.Expired), "companion Expired");
        assertEq(countEvents(okLogsP, address(lister), T_ESCROW_EXPIRED), 1, "one EscrowExpired for companion");
        CurveGaugeLister.Listing memory finP = lister.getListing(gp);
        assertEq(finP.released, 2 * QUARTER, "companion spent quarters unchanged");
        assertEq(finP.confiscated, FEE - 2 * QUARTER, "companion confiscated ledger");
        assertEq(finP.remaining, 0, "companion liability cleared");
        assertEq(lister.totalEscrow(), 0, "aggregate liability cleared");
        assertEq(token.balanceOf(address(fd)), baseP.fdBalance + FEE + (FEE - 2 * QUARTER), "companion FD credit");
        (ReceiptFace[4] memory vNow, ReceiptFace[4] memory mNow) = _venueFaces(gp, T0 - 2 * WEEK);
        assertEq(
            keccak256(abi.encode(vNow, mNow)),
            keccak256(abi.encode(baseP.votiumFaces, baseP.vmFaces)),
            "companion receipt faces preserved through completion"
        );

        (uint256 r5, uint256 c5) = lister.checkpoint(gp);
        assertEq(r5 + c5, 0, "companion replay no-op");
        assertEq(lister.confiscate(gp), 0, "companion confiscate replay zero");
    }

    /// @dev Every receipt face at every scheduled key on both venues.
    function _venueFaces(address g, uint256 listedTs)
        private
        view
        returns (ReceiptFace[4] memory v, ReceiptFace[4] memory m)
    {
        uint256 anchor = (listedTs / WEEK) * WEEK;
        for (uint256 k = 1; k <= 4; ++k) {
            (v[k - 1].amount, v[k - 1].executionEpoch, v[k - 1].receipt) = votium.getDeposit(g, anchor + k * WEEK);
            (m[k - 1].amount, m[k - 1].executionEpoch, m[k - 1].receipt) = voteMarket.getDeposit(g, anchor + k * WEEK);
        }
    }

    function _captureRetention(address g, uint256 listedTs, bool fdReadable)
        private
        view
        returns (RetentionSnap memory s)
    {
        s.gauge = g;
        s.listedAt = listedTs;
        s.rec = lister.getListing(g);
        (s.votiumFaces, s.vmFaces) = _venueFaces(g, listedTs);
        if (fdReadable) {
            s.fdCursor = fd.last_token_time();
            s.fdAccounted = fd.token_last_balance();
            s.fdBucketFloor = (s.fdCursor / WEEK) * WEEK;
            for (uint256 i = 0; i < 24; ++i) {
                s.fdBuckets[i] = fd.tokens_per_week(s.fdBucketFloor + i * WEEK);
            }
        }
        s.votiumDeposits = votium.depositCount();
        s.vmDeposits = voteMarket.depositCount();
        s.listerBalance = token.balanceOf(address(lister));
        s.fdBalance = token.balanceOf(address(fd));
        s.allowanceVotium = token.allowance(address(lister), address(votium));
        s.allowanceVoteMarket = token.allowance(address(lister), address(voteMarket));
        s.allowanceFd = token.allowance(address(lister), address(fd));
        s.escrow = lister.totalEscrow();
    }

    /// @dev One poisoned expiry-settlement attempt: capture the COMPLETE
    /// snapshot after the fixture fault is armed (so fixture-side cursor
    /// overrides are the compared baseline), require the call to revert with
    /// NO terminal/accounting/release event, and require every captured
    /// field — record tuple, liability, custody, every receipt face, FD
    /// cursor/accounted-balance/buckets, allowances — to be unchanged.
    function _expectAtomicFail(address g, uint256 listedTs, bool fdReadable, string memory why) private {
        RetentionSnap memory s = _captureRetention(g, listedTs, fdReadable);
        vm.recordLogs();
        (bool ok, bytes memory ret) = address(lister).call(abi.encodeCall(CurveGaugeLister.checkpoint, (g)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(!ok, string(abi.encodePacked("expiry attempt should revert: ", why)));
        assertEq(countEvents(logs, address(lister), T_ESCROW_EXPIRED), 0, "no expiry event on failed attempt");
        assertEq(countEvents(logs, address(lister), T_ESCROW_CONFISCATED), 0, "no confiscation event on failed attempt");
        assertEq(
            countEvents(logs, address(lister), T_FEE_CHECKPOINT_RESULT), 0, "no accounting event on failed attempt"
        );
        assertEq(countEvents(logs, address(lister), T_QUARTER_RELEASED), 0, "no release event on failed attempt");
        _assertRetention(s, fdReadable, why);
        ret;
    }

    function _assertRetention(RetentionSnap memory s, bool fdReadable, string memory why) private view {
        CurveGaugeLister.Listing memory nowRec = lister.getListing(s.gauge);
        assertEq(
            keccak256(abi.encode(nowRec)),
            keccak256(abi.encode(s.rec)),
            string(abi.encodePacked("complete Listing tuple unchanged: ", why))
        );
        assertEq(uint8(nowRec.status), uint8(s.rec.status), "status unchanged");
        assertEq(nowRec.remaining, s.rec.remaining, "remaining liability unchanged");
        assertEq(nowRec.released, s.rec.released, "released ledger unchanged");
        assertEq(nowRec.confiscated, s.rec.confiscated, "confiscated ledger unchanged");
        assertEq(uint256(nowRec.epochsReleased), uint256(s.rec.epochsReleased), "funded count unchanged");
        assertEq(uint256(nowRec.deposited), uint256(s.rec.deposited), "deposited unchanged");
        assertEq(nowRec.listedAt, s.listedAt, "listedAt unchanged");
        assertEq(nowRec.expiryAt, s.listedAt + EXPIRY, "expiryAt unchanged");
        assertEq(nowRec.payer, s.rec.payer, "payer unchanged");
        assertEq(nowRec.gaugeType, s.rec.gaugeType, "gaugeType unchanged");
        assertEq(nowRec.votium, s.rec.votium, "frozen votium unchanged");
        assertEq(nowRec.voteMarket, s.rec.voteMarket, "frozen votemarket unchanged");
        assertEq(uint256(nowRec.votiumBps), uint256(s.rec.votiumBps), "frozen split unchanged");
        (ReceiptFace[4] memory v, ReceiptFace[4] memory m) = _venueFaces(s.gauge, s.listedAt);
        assertEq(
            keccak256(abi.encode(v, m)),
            keccak256(abi.encode(s.votiumFaces, s.vmFaces)),
            string(abi.encodePacked("every receipt face unchanged: ", why))
        );
        assertEq(votium.depositCount(), s.votiumDeposits, "votium call count unchanged");
        assertEq(voteMarket.depositCount(), s.vmDeposits, "votemarket call count unchanged");
        assertEq(token.balanceOf(address(lister)), s.listerBalance, "core custody unchanged");
        assertEq(token.balanceOf(address(fd)), s.fdBalance, "FD custody unchanged");
        assertEq(lister.totalEscrow(), s.escrow, "aggregate liability unchanged");
        assertEq(token.allowance(address(lister), address(votium)), s.allowanceVotium, "no residual votium allowance");
        assertEq(
            token.allowance(address(lister), address(voteMarket)),
            s.allowanceVoteMarket,
            "no residual votemarket allowance"
        );
        assertEq(token.allowance(address(lister), address(fd)), s.allowanceFd, "no residual FD allowance");
        if (fdReadable) {
            assertEq(fd.last_token_time(), s.fdCursor, "FD cursor unchanged");
            assertEq(fd.token_last_balance(), s.fdAccounted, "FD accounted balance unchanged");
            for (uint256 i = 0; i < 24; ++i) {
                assertEq(
                    fd.tokens_per_week(s.fdBucketFloor + i * WEEK),
                    s.fdBuckets[i],
                    string(abi.encodePacked("FD bucket unchanged: ", why))
                );
            }
        }
    }

    // ---------------------------------------------------------------
    // 5. open settlement + terminal no-read
    // ---------------------------------------------------------------

    function test_H3_ExpiryOpenSettlementAndTerminalNoRead() public {
        // Four independent past-deadline records, settled by four DIFFERENT
        // caller classes with no privileges, no reward and no receiver.
        address gPayer = listFreshAt(T0);
        address gStranger = listFreshAt(T0);
        address gDao = listFreshAt(T0);
        OutsiderCaller outsider = new OutsiderCaller();
        address gContract = listFreshAt(T0);
        vm.warp(T0 + EXPIRY);

        vm.prank(payer);
        (, uint256 c1) = lister.checkpoint(gPayer);
        assertEq(c1, FEE, "payer settles own record");
        _fdSpace();
        vm.prank(stranger);
        (, uint256 c2) = lister.checkpoint(gStranger);
        assertEq(c2, FEE, "stranger settles");
        _fdSpace();
        _h5DaoCallerCell(gDao);
        // A no-receive contract settles through a plain external call.
        _fdSpace();
        (bool cok, bytes memory cret) = outsider.settle(address(lister), gContract);
        require(cok, "no-receive contract settled");
        (uint256 rC, uint256 ccC) = abi.decode(cret, (uint256, uint256));
        assertEq(rC, 0, "contract caller released nothing");
        assertEq(ccC, FEE, "contract caller forfeited");
        assertEq(token.balanceOf(address(stranger)), 0, "no caller reward");
        assertEq(address(outsider).balance, 0, "no caller payment");
        assertEq(address(lister).balance, 0, "core holds no ETH");
        // No receiver parameter exists on any settlement entry: the ABI has
        // exactly the retained four-entry shape.
        (bool recvProbe,) =
            address(lister).call(abi.encodeWithSignature("checkpoint(address,address)", gPayer, stranger));
        assertFalse(recvProbe, "no receiver-parameter settlement entry");

        // Pause/revoke/faults do not veto the expiry branch: freeze the
        // controller reads, unbind-irrelevant venue faults and the
        // admission-only validator, then settle the remaining live record.
        address gFrozen = listFreshAt(T0 + WEEK);
        vm.warp(T0 + WEEK + EXPIRY);
        vm.prank(daoOwner);
        lister.setPaused(true);
        controller.setReadsRevert(true);
        votium.setFailureMode(1);
        voteMarket.setFailureMode(1);
        vmx.etch(address(lister.trustedGaugeValidator()), ""); // validator gone
        _fdSpace();
        vm.prank(stranger);
        (, uint256 cF) = lister.checkpoint(gFrozen);
        assertEq(cF, FEE, "paused + poisoned dependencies still expire");
        controller.setReadsRevert(false);
        votium.setFailureMode(0);
        voteMarket.setFailureMode(0);
        vm.prank(daoOwner);
        lister.setPaused(false);

        // Terminal external-read poison is ignored for ALL terminal states.
        _h5TerminalNoRead(gPayer, gStranger, gDao, gContract, gFrozen);
    }

    /// @dev Split-out DAO-caller cell of identity 5 (stack relief): the
    /// settled call is made BY daoOwner — a distinct address established in
    /// setup, not the test contract itself — and the prescribed forfeiture
    /// is asserted, never discarded (spec §8.4 identity 5).
    function _h5DaoCallerCell(address gauge) private {
        uint256 fdBeforeDao = token.balanceOf(address(fd));
        uint256 daoTokenBefore = token.balanceOf(daoOwner);
        vm.prank(daoOwner);
        uint256 c3 = lister.confiscate(gauge);
        assertEq(c3, FEE, "DAO caller settles with the prescribed full forfeiture");
        assertEq(
            uint8(lister.getListing(gauge).status),
            uint8(CurveGaugeLister.Status.Expired),
            "DAO call terminalizes Expired"
        );
        assertEq(token.balanceOf(address(fd)) - fdBeforeDao, FEE, "DAO call credited the FD exactly");
        assertEq(token.balanceOf(daoOwner), daoTokenBefore, "DAO caller received no reward");
    }

    /// @dev Split-out tail of identity 5 (stack relief): with EVERY
    /// dependency getter poisoned (gauge kill read, controller reads, FD
    /// cursor read), settled records answer the terminal no-read law:
    /// zero returns, no reverts, and the elapsed counter survives.
    function _h5TerminalNoRead(address gPayer, address gStranger, address gDao, address gContract, address gFrozen)
        private
    {
        MockGauge(gPayer).setKilledReadRevert(true);
        MockGauge(gStranger).setKilledReadRevert(true);
        MockGauge(gDao).setKilledReadRevert(true);
        MockGauge(gContract).setKilledReadRevert(true);
        MockGauge(gFrozen).setKilledReadRevert(true);
        controller.setReadsRevert(true);
        fd.setCursorReadMode(1);
        (uint256 tr1, uint256 tr2) = lister.checkpoint(gPayer);
        assertEq(tr1 + tr2, 0, "terminal checkpoint ignores all poisoned reads");
        assertEq(lister.confiscate(gStranger), 0, "terminal confiscate ignores all poisoned reads");
        assertEq(lister.releasable(gDao), 0, "terminal releasable ignores all poisoned reads");
        assertEq(lister.epochsElapsed(gContract), 4, "elapsed counter survives without external reads");
        controller.setReadsRevert(false);
        fd.setCursorReadMode(0);
    }

    // ---------------------------------------------------------------
    // 6. multi-listing isolation and no reset
    // ---------------------------------------------------------------

    function test_H3_MultiListingExpiryIsolationAndNoReset() public {
        // Two paid listings at different actual timestamps and different
        // frozen snapshots.
        address g1 = listFreshAt(T0);
        MockIncentivePlatform votium2 = new MockIncentivePlatform(address(token));
        MockIncentivePlatform voteMarket2 = new MockIncentivePlatform(address(token));
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium2), address(voteMarket2), 2500));
        votium2.setLister(address(lister));
        voteMarket2.setLister(address(lister));
        address g2 = listFreshAt(T0 + WEEK + 5);
        CurveGaugeLister.Listing memory rec1 = lister.getListing(g1);
        CurveGaugeLister.Listing memory rec2 = lister.getListing(g2);
        assertEq(rec1.votium, address(votium), "g1 frozen to old venue");
        assertEq(rec2.votium, address(votium2), "g2 frozen to new venue");
        assertEq(rec2.votiumBps, 2500, "g2 frozen split");

        // Donations are never any listing's balance or a sweep budget.
        address donor = actor("donor");
        token.mint(donor, 777e18);
        vm.prank(donor);
        token.transfer(address(lister), 777e18);

        // Churn that must NOT reset anchors: config changes back and forth,
        // a failed expiry retry, ownership transfer+accept, kill/unkill.
        vm.prank(daoOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 5000));
        MockGauge(g2).setKilled(true); // observed pre-deadline kill...
        MockGauge(g2).setKilled(false); // ...cleared before observation later
        vm.prank(daoOwner);
        lister.transferOwnership(stranger);
        vm.prank(stranger);
        lister.acceptOwnership();
        daoOwner = stranger; // subsequent owner calls use the new owner

        // g1 hits its deadline with a poisoned FD (failed retry), then the
        // healthy settle: only g1's remainder moves.
        vm.warp(rec1.listedAt + EXPIRY);
        fd.setKilled(true);
        vm.expectRevert(CurveGaugeLister.DistributorUnusable.selector);
        lister.checkpoint(g1);
        fd.setKilled(false);
        uint256 fdBefore = token.balanceOf(address(fd));
        uint256 escrowBefore = lister.totalEscrow();
        _fdSpace();
        (, uint256 c1) = lister.checkpoint(g1);
        assertEq(c1, FEE, "g1 forfeits exactly its own fee");
        assertEq(token.balanceOf(address(fd)) - fdBefore, FEE, "FD received exactly g1");
        assertEq(lister.totalEscrow(), escrowBefore - FEE, "aggregate liability moved by g1 only");
        assertEq(token.balanceOf(address(lister)), 2 * FEE - FEE + 777e18, "g2 fee plus donation still held");
        // g2 anchors untouched by everything above.
        CurveGaugeLister.Listing memory rec2b = lister.getListing(g2);
        assertEq(rec2b.listedAt, rec2.listedAt, "g2 listedAt never reset");
        assertEq(rec2b.expiryAt, rec2.listedAt + EXPIRY, "g2 expiry never reset");
        assertEq(uint8(rec2b.status), uint8(CurveGaugeLister.Status.Active), "g2 still Active pre-deadline");
        assertEq(rec2b.remaining, FEE, "g2 liability intact");
        assertEq(rec2b.votium, address(votium2), "g2 endpoints frozen despite config churn");
        assertEq(rec2b.votiumBps, 2500, "g2 split frozen despite config churn");

        // g1 stays Expired-terminal; g2 expires on its own clock and only
        // its own money moves.
        (, uint256 again) = lister.checkpoint(g1);
        assertEq(again, 0, "g1 never pays twice");
        vm.warp(rec2.listedAt + EXPIRY);
        _fdSpace();
        (, uint256 c2) = lister.checkpoint(g2);
        assertEq(c2, FEE, "g2 forfeits its own fee");
        assertEq(token.balanceOf(address(fd)), fdBefore + 2 * FEE, "FD totals both remainders");
        assertEq(lister.totalEscrow(), 0, "aggregate liability empty");
        assertEq(token.balanceOf(address(lister)), 777e18, "donation survives, never swept");
    }

    // ---------------------------------------------------------------
    // 7. expiry-trigger week-floor accounting horizon (partial weeks)
    // ---------------------------------------------------------------

    /// @dev Storage-backed pre-attempt figures for the horizon probes below
    /// (stack-depth relief only — the same convention the retained Settlement
    /// horizon fixture uses for its `hFd_`/`hGauge_` fields).
    uint256 internal h7FdBalanceBefore;
    uint256 internal h7CoreBefore;
    uint256 internal h7EscrowBefore;
    uint256 internal h7CallsBefore;
    /// @dev Refused probes that unexpectedly COMPLETED (see `_h7Reject`).
    uint256 internal h7NaiveAdmitted;
    /// @dev Refused probes attempted by this identity (label denominator).
    uint256 internal h7RefusedProbes;

    /// @dev Two-digit decimal rendering for the probe counters — labels only;
    /// every counter in this identity is far below 100.
    function _h7Num(uint256 n) private pure returns (string memory) {
        require(n < 100, "probe counter out of label range");
        bytes memory b = new bytes(n < 10 ? 1 : 2);
        if (n >= 10) {
            b[0] = bytes1(uint8(48 + n / 10));
        }
        b[b.length - 1] = bytes1(uint8(48 + (n % 10)));
        return string(b);
    }

    /// @dev EXPIRY counterpart of the retained partial-week accounting-horizon
    /// oracle (HYBRID3-SPEC.md §6.1 H3-F01 item 2 and §8.3 "New expiry
    /// witnesses exercise the other trigger against the same FD fault matrix";
    /// /home/winny/audits-work/hybrid3conf2/RULING.txt residual 5). Every probe
    /// runs the expiry dispatch against a VIABLE EXPIRED ACTIVE record —
    /// permissionless `checkpoint` at/after its own `expiryAt`, nothing yet
    /// funded — with the shared FeeDistributor cursor armed at a NONZERO offset
    /// from its own week floor. The coverage bound is
    /// H = floorWeek(t) + FD_ACCOUNTING_HORIZON_WEEKS * WEEK, computed here by
    /// independent floor arithmetic over this suite's own constants (never by
    /// the product's `epochStart`, which is the helper under witness): H-1 and
    /// H complete, crediting the allocator's interval-coverage buckets, while
    /// H+1 refuses with `DistributorUnusable` before any transfer and leaves
    /// the COMPLETE snapshot unchanged, and a refused record stays viable for
    /// exactly one successful in-horizon retry.
    ///
    /// Why the offsets matter: with a partially advanced cursor the unsafe raw
    /// span `t + 20*WEEK` admits instants the floor-relative horizon refuses.
    /// Each such probe asserts both inequalities arithmetically before
    /// attempting them, so the cell distinguishes the two laws instead of
    /// agreeing with both. The aligned 40-week stale cell in
    /// `_h4DestinationFaults` stays exactly as committed and is credited for
    /// stale rejection only: its cursor offset is 0, where the two laws
    /// coincide. An `epochStart(t) -> t` mutation of the product guard turns
    /// the nonzero-offset refusals into unexpected successes — behavioral red
    /// here — which is the same discrimination the retained pre-expiry
    /// Settlement cell already provides for the kill trigger.
    function test_H3_ExpiryWeekFloorHorizonIncludesPartialWeekEdges() public {
        uint256[3] memory offsets = [uint256(0), uint256(1), WEEK - 1];
        uint256[3] memory bases = [T0 + 10 * WEEK, T0 + 40 * WEEK, T0 + 70 * WEEK];
        for (uint256 oi = 0; oi < 3; ++oi) {
            uint256 offset = offsets[oi];
            uint256 cursor = bases[oi] + offset;
            uint256 cursorFloor = (cursor / WEEK) * WEEK;
            assertEq(cursor - cursorFloor, offset, "cursor armed at the intended partial-week offset");
            uint256 h = cursorFloor + 20 * WEEK;
            // Inside the coverage horizon, including the final partial week.
            _h7Probe(cursor, h - 1, true, "H-1 inside the horizon");
            _h7Probe(cursor, h, true, "H at the floor-relative equality");
            // One second outside it. For a partially advanced cursor the naive
            // raw span is still within 20 weeks here, so only the
            // floor-relative bound refuses the attempt.
            if (offset != 0) {
                assertTrue(h + 1 - cursor <= 20 * WEEK, "raw-span t+20W would admit this H+1 probe");
                assertTrue(h + 1 - cursorFloor > 20 * WEEK, "floor-relative horizon refuses this H+1 probe");
            }
            _h7Probe(cursor, h + 1, false, "H+1 beyond the horizon");
            // The exact instant the WRONG raw-span horizon would admit. At
            // offset 1 it coincides with H+1, already probed above.
            if (offset > 1) {
                uint256 naiveH = cursor + 20 * WEEK;
                assertTrue(naiveH != h + 1, "naive-horizon probe is a distinct instant");
                assertEq(naiveH - cursor, 20 * WEEK, "raw span is exactly 20 weeks at the naive horizon");
                assertTrue(naiveH - cursorFloor > 20 * WEEK, "floor-relative horizon refuses the naive horizon");
                _h7Probe(cursor, naiveH, false, "t+20W, the naive horizon instant");
            }
        }
        // Every refused probe really refused: no out-of-coverage expiry
        // attempt was admitted (a raw-span `t + 20*WEEK` guard admits the
        // nonzero-offset ones — this is the counting discriminator, and its
        // label reports how many of the refused probes a naive horizon took).
        assertEq(
            h7NaiveAdmitted,
            0,
            string(
                abi.encodePacked(
                    "expiry week-floor refusals must all revert; a raw-span horizon admitted ",
                    _h7Num(h7NaiveAdmitted),
                    " of ",
                    _h7Num(h7RefusedProbes),
                    " refused probes"
                )
            )
        );
        // No probe left escrow, custody or a live record behind.
        assertEq(lister.totalEscrow(), 0, "every probe record reached its terminal expiry state");
        assertEq(token.balanceOf(address(lister)), 0, "no escrow stranded in the core");
    }

    /// @dev One expiry-horizon probe on its own viable expired Active record:
    /// a fresh paid listing made exactly `when - EXPIRY` (an allowed probe is
    /// settled AT its deadline instant) or `when - EXPIRY - 1` (a refused
    /// probe is settled one second past it), the raw FD cursor armed at
    /// `cursor`, then one permissionless settlement attempt by `stranger` at
    /// `when`.
    function _h7Probe(uint256 cursor, uint256 when, bool expectOk, string memory why) private {
        uint256 listedAt = when - EXPIRY - (expectOk ? 0 : 1);
        vm.warp(listedAt);
        address g = address(new MockGauge(address(new MockERC20(18))));
        vm.prank(payer);
        lister.listGauge(g);
        fd.setLastTokenTime(cursor);
        vm.warp(when);
        _h7AssertViableExpired(g, listedAt, cursor, when);
        if (expectOk) {
            _h7Allow(g, listedAt, cursor, when, why);
        } else {
            _h7Reject(g, listedAt, cursor, when, why);
        }
    }

    /// @dev The preconditions the ruling requires of every expiry-horizon
    /// probe: a genuinely expired, still-Active, fully unspent, funded record
    /// against a positive non-future cursor — not an inactive replay, not a
    /// pre-expiry kill, not a rejection reached for some other reason.
    function _h7AssertViableExpired(address g, uint256 listedAt, uint256 cursor, uint256 when) private view {
        CurveGaugeLister.Listing memory pre = lister.getListing(g);
        assertEq(uint8(pre.status), uint8(CurveGaugeLister.Status.Active), "probe record is Active at the attempt");
        assertEq(pre.listedAt, listedAt, "probe listedAt is the actual listing instant");
        assertEq(pre.expiryAt, listedAt + EXPIRY, "probe expiryAt is actual+12w");
        assertTrue(when >= pre.expiryAt, "viable expired Active: at/after its own deadline");
        assertEq(pre.remaining, FEE, "full remainder still owed to the FD");
        assertEq(pre.released, 0, "no quarter funded on this record");
        assertEq(uint256(pre.epochsReleased), 0, "funded count is zero");
        assertTrue(cursor != 0, "cursor is positive");
        assertTrue(cursor <= when, "cursor is not in the future");
        assertEq(fd.last_token_time(), cursor, "raw cursor armed at its partial-week offset");
        assertTrue(when > cursor + 86400, "attempt is public-checkpoint cooldown-eligible");
    }

    /// @dev Allowed probe: the expiry branch completes in this transaction —
    /// zero released, the whole remainder forfeited, exactly one Expired
    /// terminal event plus accounting success, exact two-sided custody, the
    /// cursor and accounted balance at their mandatory postconditions, and
    /// every weekly bucket equal to its independent interval-coverage share —
    /// followed by a pure no-op replay on both entries. Pre-attempt figures
    /// live in storage (stack-depth relief only, the same convention the
    /// retained Settlement horizon helper uses).
    function _h7Allow(address g, uint256 listedAt, uint256 cursor, uint256 when, string memory why) private {
        fd.setLastTokenTime(cursor);
        RetentionSnap memory base = _captureRetention(g, listedAt, true);
        assertEq(base.fdCursor, cursor, "baseline cursor is the armed one");
        h7FdBalanceBefore = token.balanceOf(address(fd));
        h7CoreBefore = token.balanceOf(address(lister));
        h7EscrowBefore = lister.totalEscrow();
        h7CallsBefore = fd.checkpointCalls();
        vm.recordLogs();
        vm.prank(stranger);
        (bool ok, bytes memory ret) = address(lister).call(abi.encodeCall(CurveGaugeLister.checkpoint, (g)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        require(ok, string(abi.encodePacked("expiry attempt should succeed inside the horizon: ", why)));
        (uint256 releasedNow, uint256 confiscatedNow) = abi.decode(ret, (uint256, uint256));
        assertEq(releasedNow, 0, string(abi.encodePacked("horizon probe releases nothing: ", why)));
        assertEq(confiscatedNow, FEE, string(abi.encodePacked("horizon probe forfeits the whole remainder: ", why)));
        assertEq(countEvents(logs, address(lister), T_ESCROW_EXPIRED), 1, "exactly one EscrowExpired");
        assertEq(countEvents(logs, address(lister), T_ESCROW_CONFISCATED), 0, "kill reason never used by expiry");
        assertEq(countEvents(logs, address(lister), T_FEE_CHECKPOINT_RESULT), 1, "accounting success once");
        _h7AllowEffects(g, base, cursor, when, why);
    }

    /// @dev Tail of an allowed probe: terminal status, exact two-sided
    /// custody deltas, the mandatory accounting postconditions, one allocator
    /// pass, the independent interval-coverage bucket oracle and the replay
    /// no-ops.
    function _h7AllowEffects(address g, RetentionSnap memory base, uint256 cursor, uint256 when, string memory why)
        private
    {
        assertEq(uint8(lister.getListing(g).status), uint8(CurveGaugeLister.Status.Expired), "Expired terminal");
        assertEq(token.balanceOf(address(fd)) - h7FdBalanceBefore, FEE, "exact FD credit");
        assertEq(h7CoreBefore - token.balanceOf(address(lister)), FEE, "exact core debit");
        assertEq(h7EscrowBefore - lister.totalEscrow(), FEE, "liability cleared by exactly the fee");
        assertEq(fd.last_token_time(), when, "cursor accounted to now");
        assertEq(fd.token_last_balance(), token.balanceOf(address(fd)), "accounted balance equals actual custody");
        assertEq(fd.checkpointCalls() - h7CallsBefore, 1, "exactly one allocator pass");
        _h7AssertAllocation(base, cursor, when, why);
        _h7ReplayNoOp(g);
    }

    /// @dev Refused probe: the attempt reverts with the named
    /// unusable-destination error, emits nothing, and leaves the COMPLETE
    /// retention snapshot (record tuple, every receipt face on both venues,
    /// counts, custody, allowances, liability, FD cursor/accounted balance/all
    /// 24 buckets) byte-for-byte unchanged — the allocator never ran. The same
    /// record is then shown to stay VIABLE: an in-horizon cursor completes it
    /// exactly once, so the refusal witnesses coverage, not a stuck state. A
    /// refusal that instead COMPLETES is counted (not aborted on) so one run
    /// reports every naive-horizon-admittable probe.
    function _h7Reject(address g, uint256 listedAt, uint256 cursor, uint256 when, string memory why) private {
        h7RefusedProbes += 1;
        fd.setLastTokenTime(cursor);
        RetentionSnap memory s = _captureRetention(g, listedAt, true);
        h7CallsBefore = fd.checkpointCalls();
        vm.recordLogs();
        vm.prank(stranger);
        (bool ok, bytes memory ret) = address(lister).call(abi.encodeCall(CurveGaugeLister.checkpoint, (g)));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (ok) {
            // This is precisely the failure mode the unsafe raw-span horizon
            // produces: an out-of-coverage expiry attempt completes and
            // silently drops the allocator's uncovered tail. Count it and let
            // the driver's tail assertion name how many such probes existed,
            // instead of aborting on the first and hiding the rest.
            h7NaiveAdmitted += 1;
            return;
        }
        assertEq(
            keccak256(ret),
            keccak256(abi.encodeWithSelector(CurveGaugeLister.DistributorUnusable.selector)),
            "refusal is the named unusable-destination error"
        );
        assertEq(countEvents(logs, address(lister), T_ESCROW_EXPIRED), 0, "no expiry event on the refused attempt");
        assertEq(
            countEvents(logs, address(lister), T_ESCROW_CONFISCATED), 0, "no confiscation event on the refused attempt"
        );
        assertEq(
            countEvents(logs, address(lister), T_FEE_CHECKPOINT_RESULT), 0, "no accounting event on the refused attempt"
        );
        assertEq(countEvents(logs, address(lister), T_QUARTER_RELEASED), 0, "no release event on the refused attempt");
        _assertRetention(s, true, why);
        assertEq(fd.checkpointCalls(), h7CallsBefore, "the bounded allocator never ran for the refused attempt");
        _h7Allow(g, listedAt, when - 2 * WEEK, when, string(abi.encodePacked("in-horizon retry after ", why)));
    }

    /// @dev Independent interval-coverage oracle for the expiry trigger's
    /// weekly bookkeeping: the allocator apportions the whole forfeited delta
    /// across (cursor, now] in proportion to each week bucket's COVERAGE of
    /// that interval, truncating per bucket, within the bounded horizon.
    /// Expectations come from floor arithmetic over the week grid and this
    /// suite's own constants — never from the product guard or the fixture's
    /// loop — and are compared as DELTAS against the pre-attempt 24-bucket
    /// window, because every probe in this identity shares one destination.
    function _h7AssertAllocation(RetentionSnap memory base, uint256 cursor, uint256 when, string memory why)
        private
        view
    {
        uint256 duration = when - cursor;
        require(duration > 0, "allocation oracle needs a positive interval");
        assertEq(base.fdBucketFloor, (cursor / WEEK) * WEEK, "bucket window starts at the cursor floor");
        uint256 allocated;
        uint256 covered;
        uint256 pos = cursor;
        while (pos < when) {
            // The guard under witness only ever admits intervals the bounded
            // allocator loop covers; needing a 21st bucket is a test misuse.
            require(covered < 20, "probe interval exceeds the bounded allocator horizon");
            uint256 bucket = (pos / WEEK) * WEEK;
            uint256 upto = when < bucket + WEEK ? when : bucket + WEEK;
            uint256 share = (FEE * (upto - pos)) / duration;
            assertEq(
                fd.tokens_per_week(bucket) - base.fdBuckets[covered],
                share,
                string(abi.encodePacked("bucket credit equals coverage share: ", why))
            );
            allocated += share;
            covered += 1;
            pos = upto;
        }
        assertTrue(allocated <= FEE, "coverage shares never exceed the delta");
        assertTrue(FEE - allocated < covered, "unallocated remainder is per-bucket rounding dust only");
        // Every window bucket outside the interval — including the week after
        // `now` — is untouched.
        for (uint256 i = covered; i < 24; ++i) {
            assertEq(
                fd.tokens_per_week(base.fdBucketFloor + i * WEEK) - base.fdBuckets[i],
                0,
                string(abi.encodePacked("week outside the interval untouched: ", why))
            );
        }
    }

    /// @dev Post-completion replays are pure no-ops on both settlement entries
    /// (no second payment, no second terminal event).
    function _h7ReplayNoOp(address g) private {
        (uint256 r2, uint256 c2) = lister.checkpoint(g);
        assertEq(r2 + c2, 0, "replay checkpoint is a no-op");
        assertEq(lister.confiscate(g), 0, "replay confiscate is a no-op");
        assertEq(uint8(lister.getListing(g).status), uint8(CurveGaugeLister.Status.Expired), "stays Expired");
    }
}
