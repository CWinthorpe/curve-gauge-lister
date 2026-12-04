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
        address g = listFreshAt(T0);
        uint256 listed = T0;
        vm.warp(listed + EXPIRY);
        uint256 coreBefore = token.balanceOf(address(lister));
        uint256 fdBefore = token.balanceOf(address(fd));
        uint256 escrowBefore = lister.totalEscrow();
        uint256 depositsBefore = votium.depositCount() + voteMarket.depositCount();

        // Poison matrix — every attempt reverts and the COMPLETE state is
        // unchanged (record, liability, custody, receipts, allowances, logs).
        _assertExpiryAttemptReverts(
            g,
            "public checkpoint disabled",
            true,
            false,
            false,
            false,
            coreBefore,
            fdBefore,
            escrowBefore,
            depositsBefore
        );
        _assertExpiryAttemptReverts(
            g, "strict cooldown", false, true, false, false, coreBefore, fdBefore, escrowBefore, depositsBefore
        );
        _assertExpiryAttemptReverts(
            g, "zero cursor", false, false, true, false, coreBefore, fdBefore, escrowBefore, depositsBefore
        );
        _assertExpiryAttemptReverts(
            g,
            "future cursor / checkpoint faults",
            false,
            false,
            false,
            true,
            coreBefore,
            fdBefore,
            escrowBefore,
            depositsBefore
        );

        // Missing checkpoint progress (no-op checkpoint) and cursor-only
        // false success are caught by the postconditions.
        fd.setCheckpointMode(1);
        _expectAtomicFail(g, coreBefore, fdBefore, escrowBefore, depositsBefore, "no-op checkpoint");
        fd.setCheckpointMode(2);
        _expectAtomicFail(g, coreBefore, fdBefore, escrowBefore, depositsBefore, "cursor-only checkpoint");
        fd.setCheckpointMode(0);

        // Short transfer: a taxed transfer that delivers less than debited
        // fails the two-sided custody check.
        token.setTransferBehavior(10, false, false); // 0.1% burn
        vm.expectRevert(CurveGaugeLister.ConfiscationDeltaMismatch.selector);
        lister.checkpoint(g);
        token.setTransferBehavior(0, false, false);
        _assertCompleteRetention(g, coreBefore, fdBefore, escrowBefore, depositsBefore, "short transfer");

        // Direct eligible retry terminalizes ONCE: fresh cursor, all faults
        // cleared, then success, then no-op replays.
        _fdSpace();
        vm.recordLogs();
        (uint256 r2, uint256 c2) = lister.checkpoint(g);
        Vm.Log[] memory okLogs = vm.getRecordedLogs();
        assertEq(r2, 0, "retry releases nothing");
        assertEq(c2, FEE, "retry forfeits the whole remainder");
        assertEq(token.balanceOf(address(fd)), fdBefore + FEE, "exact FD credit");
        assertEq(token.balanceOf(address(lister)), coreBefore - FEE, "exact core debit");
        assertEq(uint8(lister.getListing(g).status), uint8(CurveGaugeLister.Status.Expired), "terminal Expired");
        assertTrue(hasEventFrom(okLogs, address(lister), T_ESCROW_EXPIRED), "one EscrowExpired");
        assertEq(countEvents(okLogs, address(lister), T_ESCROW_EXPIRED), 1, "exactly one expiry event");
        assertTrue(hasEventFrom(okLogs, address(lister), T_FEE_CHECKPOINT_RESULT), "accounting success event");

        (uint256 r3, uint256 c3) = lister.checkpoint(g);
        assertEq(r3 + c3, 0, "replay no-op");
        assertEq(lister.confiscate(g), 0, "replay confiscate no-op");
        assertEq(token.balanceOf(address(fd)), fdBefore + FEE, "no double payment");
    }

    /// @dev One poisoned expiry-settlement attempt with COMPLETE retention
    /// assertions (record/liability/custody/receipts/allowances/logs).
    function _assertExpiryAttemptReverts(
        address g,
        string memory why,
        bool disablePublic,
        bool cooldown,
        bool zeroCursor,
        bool futureCursor,
        uint256 coreBefore,
        uint256 fdBefore,
        uint256 escrowBefore,
        uint256 depositsBefore
    ) private {
        if (disablePublic) fd.setCanCheckpoint(false);
        if (cooldown) fd.setLastTokenTime(block.timestamp);
        if (zeroCursor) fd.setLastTokenTime(0);
        if (futureCursor) fd.setLastTokenTime(block.timestamp + WEEK);
        _expectAtomicFail(g, coreBefore, fdBefore, escrowBefore, depositsBefore, why);
        if (disablePublic) fd.setCanCheckpoint(true);
        if (cooldown || zeroCursor || futureCursor) fd.setLastTokenTime(T0);
    }

    function _expectAtomicFail(
        address g,
        uint256 coreBefore,
        uint256 fdBefore,
        uint256 escrowBefore,
        uint256 depositsBefore,
        string memory why
    ) private {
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
        _assertCompleteRetention(g, coreBefore, fdBefore, escrowBefore, depositsBefore, why);
        ret;
    }

    function _assertCompleteRetention(
        address g,
        uint256 coreBefore,
        uint256 fdBefore,
        uint256 escrowBefore,
        uint256 depositsBefore,
        string memory why
    ) private {
        CurveGaugeLister.Listing memory rec = lister.getListing(g);
        assertEq(
            uint8(rec.status), uint8(CurveGaugeLister.Status.Active), "still Active: no completion without accounting"
        );
        assertEq(rec.listedAt, T0, "listedAt unchanged");
        assertEq(rec.expiryAt, T0 + EXPIRY, "expiryAt unchanged");
        assertEq(rec.remaining, FEE, "full remaining liability retained");
        assertEq(rec.confiscated, 0, "no partial confiscation");
        assertEq(lister.totalEscrow(), escrowBefore, "aggregate liability unchanged");
        assertEq(token.balanceOf(address(lister)), coreBefore, "core custody unchanged");
        assertEq(token.balanceOf(address(fd)), fdBefore, "FD custody unchanged");
        assertEq(votium.depositCount() + voteMarket.depositCount(), depositsBefore, "receipts unchanged");
        assertEq(token.allowance(address(lister), address(votium)), 0, "no residual votium allowance");
        assertEq(token.allowance(address(lister), address(voteMarket)), 0, "no residual votemarket allowance");
        why;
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
        uint256 c3 = lister.confiscate(gDao);
        // A no-receive contract settles through a plain external call.
        _fdSpace();
        (bool cok, bytes memory cret) = outsider.settle(address(lister), gContract);
        require(cok, "no-receive contract settled");
        (uint256 rC, uint256 ccC) = abi.decode(cret, (uint256, uint256));
        assertEq(rC, 0, "contract caller released nothing");
        assertEq(ccC, FEE, "contract caller forfeited");
        c3;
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
}
