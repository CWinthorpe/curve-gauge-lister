// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {ForkFixture, FVm, IErc20Venue, IControllerVenue, IGaugeVenue} from "./ForkFixture.sol";
import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";

interface IFdLive {
    function last_token_time() external view returns (uint256);
    function token_last_balance() external view returns (uint256);
    function tokens_per_week(uint256) external view returns (uint256);
}

/// @title ForkGaugeFamilies runner bindings live in fork/; this abstract
/// scenario holds the FOURTH §8.4 fork birth: the live-gauge expiry leg
/// against the REAL FeeDistributor.
abstract contract ForkExpirySpec is ForkFixture {
    /// @dev §8.4 birth: `test_Fork_H3_LiveExpiryAtomicAccountingAndRetry()`
    /// — actual listedAt boundary; a LIVE, never-killed gauge loses its
    /// whole unspent fee through the deadline branch (the new exposure: a
    /// valid gauge CAN forfeit without any kill); the real FeeDistributor's
    /// strict public-checkpoint cooldown rejects the first attempt with
    /// COMPLETE retention (record, liability, custody, cursor, receipts and
    /// logs all unchanged — no terminal event, no completion); after the
    /// cooldown a fresh, coverage-qualified DIRECT retry terminalizes once
    /// with SAME-TRANSACTION exact core debit, FD credit, cursor advance,
    /// accounted-balance equality and bucket allocation. No later checkpoint
    /// is credited to this success, and the kill flag is never consulted on
    /// the deadline branch.
    function test_Fork_H3_LiveExpiryAtomicAccountingAndRetry() public {
        _freshFork();
        _assertActorsDistinct();
        require(!_isRegistered(GAUGE_PRIMARY), "primary candidate free at this fork");
        assertFalse(IGaugeVenue(GAUGE_PRIMARY).is_killed(), "candidate live");

        Trio memory t = _deployTrio(5000);
        _seat(t.lister);
        _fundPayer(payer(), 1);
        _approveFee(t);
        _activatePaidAdmission(t);
        fvm.prank(payer());
        t.lister.listGauge(GAUGE_PRIMARY);

        CurveGaugeLister.Listing memory rec = t.lister.getListing(GAUGE_PRIMARY);
        assertEq(rec.listedAt, FORK_TIMESTAMP, "actual listedAt pinned");
        assertEq(rec.expiryAt, FORK_TIMESTAMP + 7_257_600, "expiry = actual + 12 weeks exactly");

        // Drive the shared FD cursor to NOW so the ordinary public path is
        // cooldown-INELIGIBLE at the deadline attempt: the best-effort
        // maintenance call advances the real cursor (its own eligibility
        // applies), and the subsequent forfeiture attempt must therefore
        // FAIL atomically — proving eligibility is checked inside the
        // settlement, not assumed.
        fvm.warp(rec.expiryAt - 1);
        assertEq(lister_releasable(t), 4 * QUARTER, "unexpired boundary still quotes releases");
        // One second later the SAME record is past deadline: no release
        // quote, no external read, full liability retained.
        fvm.warp(rec.expiryAt);
        assertEq(lister_releasable(t), 0, "at deadline: release quote is zero");
        assertEq(uint256(t.lister.getListing(GAUGE_PRIMARY).status), 1, "clock alone is not terminal");
        IFdLive fdC = IFdLive(FEEDIST);
        // Refresh the cursor to just behind now so the public checkpoint is
        // inside its strict 24h ineligibility window for the NEXT call.
        uint256 t0 = fdC.last_token_time();
        if (block.timestamp > t0 + 86_400) {
            // Eligible now: perform the best-effort zero-delta maintenance,
            // making the immediate forfeiture attempt cooldown-blocked.
            assertTrue(_keeperCheckpointFees(t), "keeper maintenance advanced the cursor");
        }
        uint256 cursor = fdC.last_token_time();
        require(block.timestamp <= cursor + 86_400, "FD cooldown genuinely armed at the deadline");

        uint256 coreBefore = IErc20Venue(CRVUSD).balanceOf(address(t.lister));
        uint256 fdCustodyBefore = IErc20Venue(CRVUSD).balanceOf(FEEDIST);
        uint256 accountedBefore = fdC.token_last_balance();
        uint256 escrowBefore = t.lister.totalEscrow();
        uint256 vDepositsBefore = t.vma.depositCount();
        fvm.recordLogs();
        (bool blockedOk,) = _probeKeeperCheckpoint(t, GAUGE_PRIMARY);
        require(!blockedOk, "cooldown-blocked expiry attempt must revert");
        FVm.Log[] memory failLogs = fvm.getRecordedLogs();
        // COMPLETE retention: nothing committed anywhere.
        assertEq(
            uint256(t.lister.getListing(GAUGE_PRIMARY).status),
            uint256(CurveGaugeLister.Status.Active),
            "failed attempt leaves the record Active"
        );
        assertEq(t.lister.getListing(GAUGE_PRIMARY).remaining, FEE, "full liability retained");
        assertEq(t.lister.totalEscrow(), escrowBefore, "aggregate liability unchanged");
        assertEq(IErc20Venue(CRVUSD).balanceOf(address(t.lister)), coreBefore, "core custody unchanged");
        assertEq(IErc20Venue(CRVUSD).balanceOf(FEEDIST), fdCustodyBefore, "FD received nothing");
        assertEq(fdC.last_token_time(), cursor, "cursor untouched by the failed attempt");
        assertEq(fdC.token_last_balance(), accountedBefore, "accounted balance untouched");
        assertEq(t.vma.depositCount(), vDepositsBefore, "no venue movement on the deadline branch");
        assertEq(_countLogs(failLogs, address(t.lister), T_ESCROW_EXPIRED), 0, "no expiry event on failure");
        assertEq(_countLogs(failLogs, address(t.lister), T_ESCROW_CONFISCATED), 0, "no confiscation event on failure");
        assertEq(_countLogs(failLogs, address(t.lister), T_FEE_CHECKPOINT_RESULT), 0, "no accounting event on failure");

        // Fresh, coverage-qualified DIRECT retry after the strict cooldown.
        _hxEAtomicRetry(t, cursor);
        _hxETerminalReplay(t, fdCustodyBefore);
    }

    /// @dev Split-out retry of the expiry birth (stack relief): the eligible
    /// direct retry must complete transfer AND accounting inside its own
    /// transaction, with exact custody, cursor, accounted-balance and bucket
    /// movement.
    function _hxEAtomicRetry(Trio memory t, uint256 cursor) private {
        uint256 coreBefore = IErc20Venue(CRVUSD).balanceOf(address(t.lister));
        uint256 fdCustodyBefore = IErc20Venue(CRVUSD).balanceOf(FEEDIST);
        IFdLive fdC = IFdLive(FEEDIST);
        fvm.warp(cursor + 86_401);
        uint256 bucketStart = (cursor / WEEK) * WEEK;
        uint256 bucketSumBefore = _bucketSum(fdC, bucketStart);
        fvm.recordLogs();
        (bool ok, bytes memory ret) = _probeKeeperCheckpoint(t, GAUGE_PRIMARY);
        require(ok, "eligible direct retry must succeed");
        (uint256 releasedNow, uint256 confiscatedNow) = abi.decode(ret, (uint256, uint256));
        FVm.Log[] memory okLogs = fvm.getRecordedLogs();
        assertEq(releasedNow, 0, "the expiry branch releases nothing");
        assertEq(confiscatedNow, FEE, "whole unspent fee forfeited to the FD");
        // SAME-TRANSACTION exactness (H3-F01): the retry's own transaction
        // committed transfer + accounting together; nothing is left for a
        // later checkpoint to "complete".
        assertEq(coreBefore - IErc20Venue(CRVUSD).balanceOf(address(t.lister)), FEE, "exact core debit");
        assertEq(IErc20Venue(CRVUSD).balanceOf(FEEDIST) - fdCustodyBefore, FEE, "exact FD credit");
        assertEq(fdC.last_token_time(), block.timestamp, "cursor advanced within the settlement tx");
        assertEq(fdC.token_last_balance(), IErc20Venue(CRVUSD).balanceOf(FEEDIST), "accounted equals custody in-tx");
        // Real allocator truncates per bucket: the credit equals the fee up
        // to strictly-below-one-unit-per-touched-bucket dust, never over.
        uint256 bucketCredit = _bucketSum(fdC, bucketStart) - bucketSumBefore;
        assertTrue(bucketCredit <= FEE && FEE - bucketCredit < 22, "bucket allocation credits the fee");
        assertEq(_countLogs(okLogs, address(t.lister), T_ESCROW_EXPIRED), 1, "one EscrowExpired");
        assertEq(_countLogs(okLogs, address(t.lister), T_ESCROW_CONFISCATED), 0, "kill reason not used");
        assertEq(_countLogs(okLogs, address(t.lister), T_FEE_CHECKPOINT_RESULT), 1, "accounting success event");
    }

    /// @dev Split-out terminal replay of the expiry birth.
    function _hxETerminalReplay(Trio memory t, uint256 fdCustodyBefore) private {
        IFdLive fdC = IFdLive(FEEDIST);
        // Terminal record + events.
        CurveGaugeLister.Listing memory fin = t.lister.getListing(GAUGE_PRIMARY);
        assertEq(uint256(fin.status), uint256(CurveGaugeLister.Status.Expired), "Expired terminal");
        assertEq(fin.confiscated, FEE, "confiscated ledger");
        assertEq(fin.remaining, 0, "liability cleared");
        assertEq(t.lister.totalEscrow(), 0, "aggregate liability cleared");
        assertFalse(IGaugeVenue(GAUGE_PRIMARY).is_killed(), "the forfeited gauge was never killed");

        // Repeat calls are pure no-ops with no reads and no further events.
        fvm.recordLogs();
        (bool ok2, bytes memory ret2) = _probeKeeperCheckpoint(t, GAUGE_PRIMARY);
        require(ok2, "terminal replay returns");
        (uint256 r2, uint256 c2) = abi.decode(ret2, (uint256, uint256));
        assertEq(r2 + c2, 0, "terminal replay no-op");
        assertEq(_countLogs(fvm.getRecordedLogs(), address(t.lister), T_ESCROW_EXPIRED), 0, "no repeat event");
        assertEq(IErc20Venue(CRVUSD).balanceOf(FEEDIST), fdCustodyBefore + FEE, "no later-tx payment");
    }

    function lister_releasable(Trio memory t) internal view returns (uint256) {
        return t.lister.releasable(GAUGE_PRIMARY);
    }

    function _isRegistered(address g) internal view returns (bool) {
        (bool ok,) = CONTROLLER.staticcall(abi.encodeWithSelector(IControllerVenue.gauge_types.selector, g));
        return ok;
    }

    function _bucketSum(IFdLive fdC, uint256 bucketStart) internal view returns (uint256 sum) {
        for (uint256 i = 0; i < 22; ++i) {
            sum += fdC.tokens_per_week(bucketStart + i * WEEK);
        }
    }

    function _probeKeeperCheckpoint(Trio memory t, address gauge) internal returns (bool ok, bytes memory ret) {
        fvm.prank(keeper());
        (ok, ret) = address(t.lister).call(abi.encodeWithSelector(CurveGaugeLister.checkpoint.selector, gauge));
    }
}
