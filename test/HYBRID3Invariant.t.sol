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

/// @title HYBRID3InvariantTest
/// @notice The born multi-listing conservation fuzz of plans/HYBRID3-SPEC.md
/// §8.4: one independent model replays an operation stream over admission,
/// release, kill, expiry, failure/retry, config, pause and ownership; after
/// EVERY operation the full ledger must satisfy per-record monetary
/// equalities, the aggregate custody equality (totalEscrow equals the sum of
/// Active remainders and never exceeds actual core token custody net of
/// donations), exact destination totals and receipt faces, and zero
/// contract allowances. No Unlisted paid record is ever accepted, and
/// terminal replays must be state-free no-ops.
/// @dev Stream law (conformance-residual closure): operation selection and
/// argument/actor selection are DECOUPLED — each round draws the operation
/// from one PRNG stream and every argument, actor and sub-mode from an
/// independent second stream, so no operation residue can pin its arguments
/// (e.g. admission splits, pause targets and wrong-owner conditions are each
/// independently reachable). Two slots of the gauge estate are reserved for
/// the per-case completion sweep below, so EVERY case additionally admits
/// records under the 10000 and 2500 snapshots, exercises both pause states
/// plus the wrong-owner pause and configuration conditions, and runs the
/// full ownership transfer/acceptance transition space. Random rounds still
/// include admissions, both settle entries, kill toggles, warps,
/// reconfigurations, pause flips, donations and ownership operations with
/// independently drawn arguments.
contract HYBRID3InvariantTest is TestBase {
    uint256 internal constant FEE = 10_000e18;
    uint256 internal constant QUARTER = 2_500e18;
    uint256 internal constant WEEK = 604800;
    uint256 internal constant EXPIRY = 7_257_600;
    uint256 internal constant T0 = 1794441600; // Thursday
    uint256 internal constant N = 6;
    /// @dev Random-stream admission is capped below N; the remaining slots
    /// are reserved so the completion sweep can force-admit every intended
    /// snapshot in EVERY case.
    uint256 internal constant RANDOM_ADMIT_CAP = 4;
    /// @dev Independent argument stream: drawn as _rng(seed, round + OFFSET).
    uint256 internal constant ARG_STREAM_OFFSET = 1000;

    MockERC20 internal token;
    MockFeeDistributor internal fd;
    MockListingController internal controller;
    MockIncentivePlatform internal votium;
    MockIncentivePlatform internal voteMarket;
    CurveGaugeLister internal lister;

    address internal ownerNow;
    address internal controllerDao;
    address internal fdAdmin;
    address internal payer;
    address internal stranger;

    // Independent model (never read back from the implementation):
    address[N] internal gauges;
    bool[N] internal listed;
    uint256[N] internal listedAt;
    uint8[N] internal releasedCount;
    uint8[N] internal status; // mirrors Status: 0..5
    bool[N] internal killedFlag;
    uint16[N] internal bpsSnap;
    uint256 internal donationTotal;
    uint256 internal nextGauge;
    // Ownership model: the current owner and the pending nominee move ONLY
    // through the modelled two-step transitions below.
    address internal curOwner;
    address internal pendingOwner;

    function _rng(uint256 seed, uint256 round) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, round)));
    }

    function setUp() public {
        ownerNow = actor("daoMultisig");
        controllerDao = actor("controllerDao");
        fdAdmin = actor("fdAdmin");
        payer = actor("payer");
        stranger = actor("stranger");
        token = new MockERC20(18);
        controller = new MockListingController(controllerDao, int128(2));
        vm.warp(T0);
        fd = new MockFeeDistributor(address(token), fdAdmin, T0);
        votium = new MockIncentivePlatform(address(token));
        voteMarket = new MockIncentivePlatform(address(token));
        vm.chainId(1);
        lister = new CurveGaugeLister(
            ownerNow,
            address(token),
            address(controller),
            address(fd),
            CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), 5000),
            address(new AlwaysTrueTrustedValidator())
        );
        curOwner = ownerNow;
        pendingOwner = address(0);
        vm.prank(controllerDao);
        controller.setLister(address(lister));
        votium.setLister(address(lister));
        voteMarket.setLister(address(lister));
        vm.prank(curOwner);
        lister.setPaused(false);
        token.mint(payer, 1000 * FEE);
        vm.startPrank(payer);
        token.approve(address(lister), type(uint256).max);
        vm.stopPrank();
    }

    function testFuzz_H3_ListingConservation(uint256 seed) public {
        uint16[3] memory splits = [uint16(5000), uint16(10_000), uint16(2500)];
        for (uint256 round = 0; round < 30; ++round) {
            // Decoupled streams: `r` selects the OPERATION, `q` selects
            // every argument, actor and sub-mode of that operation.
            uint256 r = _rng(seed, round);
            uint256 q = _rng(seed, round + ARG_STREAM_OFFSET);
            uint256 op = r % 9;
            if (op == 0 && nextGauge < RANDOM_ADMIT_CAP) {
                _admit(q, splits);
            } else if (op == 1 || op == 2) {
                _settleAny(q, op == 1);
            } else if (op == 3) {
                _killToggle(q);
            } else if (op == 4) {
                vm.warp(block.timestamp + q % (20 * WEEK));
            } else if (op == 5) {
                _reconfigure(q, splits);
            } else if (op == 6) {
                _pauseFlip(q);
            } else if (op == 7) {
                _donate(q);
            } else {
                _ownership(q);
            }
            _checkLedger(round);
        }
        // Per-case completion sweep: every transition class required by
        // §8.4 executes deterministically in EVERY case, so the model's
        // coverage does not depend on random residue luck.
        _completionSweep(splits);
        // Terminal replay sweep: settling every already-terminal record
        // again must be a pure no-op everywhere.
        for (uint256 i = 0; i < nextGauge; ++i) {
            if (!listed[i] || status[i] == 1) continue; // Active handled above
            _replayTerminal(i);
        }
        _checkLedger(999);
    }

    function _admit(uint256 q, uint16[3] memory splits) private {
        bool paused = lister.paused();
        address g = address(new MockGauge(address(new MockERC20(18))));
        // Independently drawn snapshot: all three intended splits are
        // reachable for admitted records (the operation residue no longer
        // pins the argument).
        uint16 bps = splits[q % 3];
        vm.prank(curOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), bps));
        uint256 payerBefore = token.balanceOf(payer);
        uint256 escrowBefore = lister.totalEscrow();
        uint256 idx = nextGauge++;
        gauges[idx] = g;
        if (paused) {
            vm.prank(payer);
            vm.expectRevert(CurveGaugeLister.ListingsPaused.selector);
            lister.listGauge(g);
            require(lister.totalEscrow() == escrowBefore, "paused admission moved liability");
            return;
        }
        vm.prank(payer);
        lister.listGauge(g);
        listed[idx] = true;
        listedAt[idx] = block.timestamp;
        status[idx] = 1; // Active
        releasedCount[idx] = 0;
        bpsSnap[idx] = bps;
        require(token.balanceOf(payer) == payerBefore - FEE, "admission fee exact");
        require(lister.totalEscrow() == escrowBefore + FEE, "admission liability exact");
        require(controller.gauge_types(g) == 0, "admission canonical type 0");
        require(controller.get_gauge_weight(g) == 0, "admission raw weight zero");
        // No Unlisted paid record is ever accepted: every successful paid
        // call leaves an Active record below; this assert pins the success.
        CurveGaugeLister.Listing memory rec = lister.getListing(g);
        require(uint8(rec.status) == 1 && rec.deposited == FEE, "no unlisted paid acceptance");
    }

    function _settleAny(uint256 r, bool viaCheckpoint) private {
        if (nextGauge == 0) return;
        uint256 i = r % nextGauge;
        address g = gauges[i];
        if (!listed[i]) return;
        // Model the dispatch law independently.
        if (status[i] != 1) {
            // terminal replay through the normal op stream as well
            _replayTerminal(i);
            return;
        }
        bool expired = block.timestamp >= listedAt[i] + EXPIRY;
        if (expired) {
            uint256 remaining = FEE - uint256(releasedCount[i]) * QUARTER;
            bool fdOk = !_fdBlocked();
            uint256 fdBefore = token.balanceOf(address(fd));
            if (!fdOk) {
                _attemptExpectRevert(g, viaCheckpoint);
                // failed attempt: NOTHING moves; record stays Active with
                // full remaining liability (retryable).
                CurveGaugeLister.Listing memory rec = lister.getListing(g);
                require(
                    uint8(rec.status) == 1 && rec.remaining == remaining && rec.confiscated == 0,
                    "failed expiry attempt kept the record intact"
                );
                require(token.balanceOf(address(fd)) == fdBefore, "failed attempt paid nothing");
                return;
            }
            uint256 seized = _doSettle(g, viaCheckpoint);
            require(seized == remaining, "expiry forfeit exact");
            require(token.balanceOf(address(fd)) == fdBefore + remaining, "expiry FD credit exact");
            status[i] = 5; // Expired
            return;
        }
        if (killedFlag[i]) {
            uint256 remaining = FEE - uint256(releasedCount[i]) * QUARTER;
            uint256 fdBefore = token.balanceOf(address(fd));
            if (_fdBlocked()) {
                _attemptExpectRevert(g, viaCheckpoint);
                require(token.balanceOf(address(fd)) == fdBefore, "failed kill paid nothing");
                return;
            }
            uint256 seized = _doSettle(g, viaCheckpoint);
            require(seized == remaining, "kill forfeit exact");
            require(token.balanceOf(address(fd)) == fdBefore + remaining, "kill FD credit exact");
            status[i] = 3; // Confiscated
            return;
        }
        // Live, unexpired: `confiscate` releases NOTHING (returns 0); only
        // the `checkpoint` entry releases matured unpaid quarters.
        if (!viaCheckpoint) {
            require(_doSettle(g, false) == 0, "confiscate on live gauge releases nothing");
            return;
        }
        _settleRelease(i, g, viaCheckpoint);
    }

    /// @dev Split-out release branch of the settle model (stack relief).
    function _settleRelease(uint256 i, address g, bool viaCheckpoint) private {
        uint256 anchor = (listedAt[i] / WEEK) * WEEK;
        uint256 elapsed = (block.timestamp - anchor) / WEEK;
        if (elapsed > 4) elapsed = 4;
        uint256 released = uint256(releasedCount[i]);
        uint256 due = elapsed > released ? elapsed - released : 0;
        if (due == 0) {
            require(_doSettle(g, viaCheckpoint) == 0, "no-due settle moves nothing");
            return;
        }
        uint256 total = due * QUARTER;
        uint256 toV = (total * uint256(bpsSnap[i])) / 10_000;
        uint256 coreBefore = token.balanceOf(address(lister));
        uint256 vBefore = token.balanceOf(address(votium));
        uint256 mBefore = token.balanceOf(address(voteMarket));
        require(_doSettle(g, viaCheckpoint) == total, "release amount exact");
        require(token.balanceOf(address(lister)) == coreBefore - total, "core debit exact");
        require(token.balanceOf(address(votium)) == vBefore + toV, "votium total exact");
        require(token.balanceOf(address(voteMarket)) == mBefore + total - toV, "votemarket total exact");
        releasedCount[i] = uint8(released + due);
        if (released + due == 4) status[i] = 2; // Exhausted
        // Receipt faces: every funded quarter recorded at its scheduled key.
        _receiptFaces(i, anchor);
    }

    /// @dev Split-out receipt-face sweep (stack relief): complete
    /// getDeposit triples per scheduled key per venue, face values from the
    /// frozen split, zero-share sides never recorded.
    function _receiptFaces(uint256 i, uint256 anchor) private view {
        address g = gauges[i];
        uint8 funded = releasedCount[i];
        uint256 wantV = (QUARTER * uint256(bpsSnap[i])) / 10_000;
        for (uint256 k = 1; k <= uint256(funded); ++k) {
            (uint256 va,, bytes32 vr) = votium.getDeposit(g, anchor + k * WEEK);
            (uint256 ma,, bytes32 mr) = voteMarket.getDeposit(g, anchor + k * WEEK);
            if (wantV > 0) {
                require(va == wantV && vr != bytes32(0), "votium receipt face");
            } else {
                require(va == 0 && vr == bytes32(0), "zero-share votium never recorded");
            }
            if (QUARTER - wantV > 0) {
                require(ma == QUARTER - wantV && mr != bytes32(0), "votemarket receipt face");
            } else {
                require(ma == 0 && mr == bytes32(0), "zero-share votemarket never recorded");
            }
        }
    }

    function _doSettle(address g, bool viaCheckpoint) private returns (uint256) {
        vm.prank(stranger);
        if (viaCheckpoint) {
            (uint256 releasedNow, uint256 confiscatedNow) = lister.checkpoint(g);
            return releasedNow + confiscatedNow;
        }
        return lister.confiscate(g);
    }

    function _attemptExpectRevert(address g, bool viaCheckpoint) private {
        vm.prank(stranger);
        vm.expectRevert();
        if (viaCheckpoint) {
            lister.checkpoint(g);
        } else {
            lister.confiscate(g);
        }
    }

    /// @dev Oracle-side model of the mock FD's public eligibility and
    /// coverage gates (fixture ground truth, not product state).
    function _fdBlocked() private view returns (bool) {
        if (fd.is_killed()) return true;
        uint256 t = fd.last_token_time();
        if (t == 0 || t > block.timestamp) return true;
        if (block.timestamp - ((t / WEEK) * WEEK) > 20 * WEEK) return true;
        return block.timestamp <= t + 86_400; // ordinary public cooldown
    }

    function _replayTerminal(uint256 i) private {
        address g = gauges[i];
        uint256 coreBefore = token.balanceOf(address(lister));
        uint256 fdBefore = token.balanceOf(address(fd));
        uint256 escrowBefore = lister.totalEscrow();
        vm.prank(stranger);
        (uint256 r1, uint256 c1) = lister.checkpoint(g);
        vm.prank(stranger);
        uint256 c2 = lister.confiscate(g);
        require(r1 + c1 + c2 == 0, "terminal replay not a no-op");
        require(
            token.balanceOf(address(lister)) == coreBefore && token.balanceOf(address(fd)) == fdBefore,
            "terminal replay moved money"
        );
        require(lister.totalEscrow() == escrowBefore, "terminal replay moved liability");
    }

    function _killToggle(uint256 r) private {
        if (nextGauge == 0) return;
        uint256 i = (r >> 8) % nextGauge;
        if (!listed[i]) return;
        bool target = (r >> 3) % 3 == 0; // mostly live, sometimes killed
        MockGauge(gauges[i]).setKilled(target);
        killedFlag[i] = target;
    }

    /// @dev Random-stream configuration operation with an independently
    /// drawn actor: the wrong-owner condition (q % 8 == 0) is reachable for
    /// this operation because the argument stream is decoupled from the
    /// operation residue.
    function _reconfigure(uint256 q, uint16[3] memory splits) private {
        uint16 bps = splits[q % 3];
        if (q % 8 == 0) {
            // wrong-owner attempt: model unchanged
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotOwner.selector);
            lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), bps));
            return;
        }
        vm.prank(curOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), bps));
    }

    /// @dev Random-stream pause operation with an independently drawn actor
    /// and target: the wrong-owner condition (q % 4 == 0) and BOTH pause
    /// values (q % 8 < 2) are reachable here.
    function _pauseFlip(uint256 q) private {
        if (q % 4 == 0) {
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotOwner.selector);
            lister.setPaused(true);
            return;
        }
        bool target = q % 8 < 2;
        vm.prank(curOwner);
        lister.setPaused(target);
        require(lister.paused() == target, "pause flip applied");
    }

    /// @dev Random-stream ownership operation with an independently drawn
    /// sub-mode: positive transfer+accept, wrong-owner attempts, abandoned
    /// nominations with wrong-pending rejection, and acceptance of a live
    /// nomination are all reachable.
    function _ownership(uint256 q) private {
        uint256 mode = q % 4;
        if (mode == 0) {
            address next = q % 2 == 0 ? actor("ownerAltA") : actor("ownerAltB");
            vm.prank(curOwner);
            lister.transferOwnership(next);
            vm.prank(next);
            lister.acceptOwnership();
            curOwner = next;
            pendingOwner = address(0);
        } else if (mode == 1) {
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotOwner.selector);
            lister.transferOwnership(actor("ownerAltC"));
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotPendingOwner.selector);
            lister.acceptOwnership();
        } else if (mode == 2) {
            address next = actor("ownerAltD");
            vm.prank(curOwner);
            lister.transferOwnership(next);
            pendingOwner = next;
            // a non-pending caller cannot complete the live nomination
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotPendingOwner.selector);
            lister.acceptOwnership();
        } else {
            if (pendingOwner != address(0)) {
                vm.prank(pendingOwner);
                lister.acceptOwnership();
                curOwner = pendingOwner;
                pendingOwner = address(0);
            } else {
                vm.prank(stranger);
                vm.expectRevert(CurveGaugeLister.NotPendingOwner.selector);
                lister.acceptOwnership();
            }
        }
    }

    function _donate(uint256 r) private {
        uint256 amount = 1 + r % 999;
        address donor = actor("donor");
        token.mint(donor, amount);
        vm.prank(donor);
        token.transfer(address(lister), amount);
        donationTotal += amount;
    }

    /// @dev Deterministic per-case completion sweep. Every transition class
    /// the §8.4 model must cover executes in EVERY case: both pause states
    /// and the wrong-owner pause condition; the wrong-owner configuration
    /// condition; admitted records under BOTH the 10000 and 2500 snapshots
    /// (their estate slots are reserved); and the whole ownership
    /// transfer/acceptance space including wrong-owner and wrong-pending
    /// rejections. Ledger conservation is rechecked after every step.
    function _completionSweep(uint16[3] memory splits) private {
        // 1. Both pause states plus the wrong-owner condition, using the
        //    CURRENT modelled owner (ownership may have moved above).
        bool wasPaused = lister.paused();
        vm.prank(stranger);
        vm.expectRevert(CurveGaugeLister.NotOwner.selector);
        lister.setPaused(true);
        require(lister.paused() == wasPaused, "wrong-owner pause rejected");
        vm.prank(curOwner);
        lister.setPaused(true);
        require(lister.paused(), "paused true reached");
        vm.prank(stranger);
        vm.expectRevert(CurveGaugeLister.NotOwner.selector);
        lister.setPaused(false);
        require(lister.paused(), "wrong-owner unpause rejected");
        vm.prank(curOwner);
        lister.setPaused(false);
        require(!lister.paused(), "paused false reached");
        _checkLedger(900);

        // 2. Wrong-owner configuration condition, then a positive config
        //    from the current owner.
        vm.prank(stranger);
        vm.expectRevert(CurveGaugeLister.NotOwner.selector);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), splits[0]));
        vm.prank(curOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), splits[0]));
        _checkLedger(901);

        // 3. Force-admit the reserved estate slots under the two intended
        //    snapshots the random stream could historically never reach.
        _admitWithSplit(splits[1]);
        _admitWithSplit(splits[2]);
        _checkLedger(902);

        // 4. Ownership transitions: wrong-owner attempt, nomination with
        //    wrong-pending rejection, then acceptance by the pending owner.
        vm.prank(stranger);
        vm.expectRevert(CurveGaugeLister.NotOwner.selector);
        lister.transferOwnership(actor("sweepThief"));
        address sweepNext = actor("sweepNext");
        vm.prank(curOwner);
        lister.transferOwnership(sweepNext);
        pendingOwner = sweepNext;
        vm.prank(stranger);
        vm.expectRevert(CurveGaugeLister.NotPendingOwner.selector);
        lister.acceptOwnership();
        vm.prank(sweepNext);
        lister.acceptOwnership();
        curOwner = sweepNext;
        pendingOwner = address(0);
        _checkLedger(903);
    }

    /// @dev Admission of one fresh gauge under a forced snapshot from the
    /// CURRENT owner (configuration set first so the frozen snapshot is the
    /// forced split), with the full per-admission monetary/type checks.
    function _admitWithSplit(uint16 bps) private {
        address g = address(new MockGauge(address(new MockERC20(18))));
        vm.prank(curOwner);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), bps));
        uint256 payerBefore = token.balanceOf(payer);
        uint256 escrowBefore = lister.totalEscrow();
        uint256 idx = nextGauge++;
        gauges[idx] = g;
        vm.prank(payer);
        lister.listGauge(g);
        listed[idx] = true;
        listedAt[idx] = block.timestamp;
        status[idx] = 1;
        releasedCount[idx] = 0;
        bpsSnap[idx] = bps;
        require(token.balanceOf(payer) == payerBefore - FEE, "sweep admission fee exact");
        require(lister.totalEscrow() == escrowBefore + FEE, "sweep admission liability exact");
        require(controller.gauge_types(g) == 0, "sweep admission canonical type 0");
        require(controller.get_gauge_weight(g) == 0, "sweep admission raw weight zero");
        CurveGaugeLister.Listing memory rec = lister.getListing(g);
        require(uint8(rec.status) == 1 && rec.deposited == FEE, "sweep no unlisted paid acceptance");
        require(rec.votiumBps == bps, "sweep snapshot frozen to forced split");
    }

    /// @dev The full conservation sweep after every operation.
    function _checkLedger(uint256 round) private {
        uint256 activeSum = 0;
        for (uint256 i = 0; i < nextGauge; ++i) {
            if (!listed[i]) continue;
            CurveGaugeLister.Listing memory rec = lister.getListing(gauges[i]);
            require(uint8(rec.status) != 0, "no unlisted paid record accepted");
            require(rec.deposited == FEE, "deposited constant");
            require(rec.released == uint256(rec.epochsReleased) * QUARTER, "released per funded count");
            if (uint8(rec.status) == 1) {
                // Active: remaining is the full unspent balance, even past
                // the clock while unsettled.
                require(rec.remaining == FEE - rec.released, "active remaining");
                require(rec.confiscated == 0, "active never confiscated");
                activeSum += rec.remaining;
            } else {
                require(rec.remaining == 0, "terminal remaining zero");
                if (uint8(rec.status) == 3 || uint8(rec.status) == 5) {
                    require(rec.confiscated == FEE - rec.released, "forfeit ledger");
                } else if (uint8(rec.status) == 2) {
                    require(rec.confiscated == 0 && rec.released == FEE, "exhausted ledger");
                }
            }
            // Model agreement (status drift would be a product bug).
            require(uint8(rec.status) == status[i], "model status agrees");
            require(rec.epochsReleased == releasedCount[i], "model counter agrees");
            require(rec.listedAt == listedAt[i], "anchor never moved");
            require(rec.expiryAt == listedAt[i] + EXPIRY, "expiry anchor never moved");
            // Membership permanence and type law.
            require(controller.gauge_types(gauges[i]) == 0, "type 0 permanent");
        }
        require(lister.totalEscrow() == activeSum, "aggregate liability equals Active remainders");
        uint256 core = token.balanceOf(address(lister));
        require(core >= lister.totalEscrow(), "custody never below liability");
        require(core == activeSum + donationTotal, "custody is liability plus donations only");
        // Zero contract allowances everywhere after every operation.
        require(token.allowance(address(lister), address(votium)) == 0, "lister->votium allowance zero");
        require(token.allowance(address(lister), address(voteMarket)) == 0, "lister->votemarket allowance zero");
        require(token.allowance(address(lister), address(fd)) == 0, "lister->fd allowance zero");
        require(token.allowance(address(votium), address(lister)) == 0, "votium never approved");
        require(token.allowance(address(voteMarket), address(lister)) == 0, "votemarket never approved");
        // The CURRENT modelled owner never approves; ownership transitions
        // above move this check with the actual owner.
        require(token.allowance(curOwner, address(lister)) == 0, "owner never approved");
        require(lister.owner() == curOwner, "model owner matches product");
        require(lister.pendingOwner() == pendingOwner, "model pending owner matches product");
        round;
    }
}
