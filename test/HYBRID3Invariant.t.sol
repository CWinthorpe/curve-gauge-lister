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
contract HYBRID3InvariantTest is TestBase {
    uint256 internal constant FEE = 10_000e18;
    uint256 internal constant QUARTER = 2_500e18;
    uint256 internal constant WEEK = 604800;
    uint256 internal constant EXPIRY = 7_257_600;
    uint256 internal constant T0 = 1794441600; // Thursday
    uint256 internal constant N = 6;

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
        vm.prank(controllerDao);
        controller.setLister(address(lister));
        votium.setLister(address(lister));
        voteMarket.setLister(address(lister));
        vm.prank(ownerNow);
        lister.setPaused(false);
        token.mint(payer, 1000 * FEE);
        vm.startPrank(payer);
        token.approve(address(lister), type(uint256).max);
        vm.stopPrank();
    }

    function testFuzz_H3_ListingConservation(uint256 seed) public {
        uint16[3] memory splits = [uint16(5000), uint16(10_000), uint16(2500)];
        for (uint256 round = 0; round < 30; ++round) {
            uint256 r = _rng(seed, round);
            uint256 op = r % 8;
            if (op == 0 && nextGauge < N) {
                _admit(r);
            } else if (op == 1 || op == 2) {
                _settleAny(r, op == 1);
            } else if (op == 3) {
                _killToggle(r);
            } else if (op == 4) {
                vm.warp(block.timestamp + r % (20 * WEEK));
            } else if (op == 5) {
                _reconfigure(r, splits);
            } else if (op == 6) {
                _pauseFlip(r);
            } else {
                _donate(r);
            }
            _checkLedger(round);
        }
        // Terminal replay sweep: settling every already-terminal record
        // again must be a pure no-op everywhere.
        for (uint256 i = 0; i < nextGauge; ++i) {
            if (!listed[i] || status[i] == 1) continue; // Active handled above
            _replayTerminal(i);
        }
        _checkLedger(999);
    }

    function _admit(uint256 r) private {
        bool paused = lister.paused();
        address g = address(new MockGauge(address(new MockERC20(18))));
        uint16 bps = uint16(r % 2 == 0 ? 5000 : (r % 4 == 0 ? 10_000 : 2500));
        vm.prank(ownerNow);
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

    function _reconfigure(uint256 r, uint16[3] memory splits) private {
        uint16 bps = splits[r % 3];
        if (r % 16 == 0) {
            // wrong-owner attempt: model unchanged
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotOwner.selector);
            lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), bps));
            return;
        }
        vm.prank(ownerNow);
        lister.setPlatformConfig(CurveGaugeLister.PlatformConfig(address(votium), address(voteMarket), bps));
    }

    function _pauseFlip(uint256 r) private {
        if (r % 4 == 0) {
            vm.prank(stranger);
            vm.expectRevert(CurveGaugeLister.NotOwner.selector);
            lister.setPaused(true);
            return;
        }
        vm.prank(ownerNow);
        lister.setPaused(r % 8 < 2);
    }

    function _donate(uint256 r) private {
        uint256 amount = 1 + r % 999;
        address donor = actor("donor");
        token.mint(donor, amount);
        vm.prank(donor);
        token.transfer(address(lister), amount);
        donationTotal += amount;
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
        require(token.allowance(ownerNow, address(lister)) == 0, "owner never approved");
        round;
    }
}
