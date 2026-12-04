// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {RouterHarness, GaugeControllerAdmin, RouterVm} from "./router/RouterHarness.sol";
import {
    RouterControllerMock,
    RouterDaoShim,
    RouterAdderShim,
    RouterSuccessorMock,
    RouterSentinel
} from "./router/RouterMocks.sol";
import {RouterVm as RV} from "./router/RouterMocks.sol";

/// @notice Offline witness matrix rows O01–O20 for GaugeControllerAdmin
/// (plans/ROUTERPLAN-WITNESSES.json identities, exact signatures). Every
/// falsifier-targeted subcase asserts at its matrix named label. No network
/// access, no real-controller state: hostile-C modelling here is
/// defense-in-depth evidence only; fork rows bind the real controller.
contract GaugeControllerAdminTest is RouterHarness {
    // convenience error payloads
    function _notDao(address caller) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(GaugeControllerAdmin.NotDao.selector, caller);
    }

    function _notAdder(address caller) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(GaugeControllerAdmin.NotAdder.selector, caller);
    }

    function _err0(bytes4 sel) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(sel);
    }

    // ------------------------------------------------------------------
    // O01
    // ------------------------------------------------------------------

    function test_ConstructorPinsAndNoDeployerPrivilege() public {
        rv.deal(address(this), 10 ether); // value-attached construction probe
        Fixture memory f = _freshFixture();
        assertEq(f.r.controller(), address(f.c), "CTOR_EXPLICIT_PINS controller");
        assertEq(f.r.dao(), address(f.dao), "CTOR_EXPLICIT_PINS dao");
        assertFalse(f.r.isAdder(address(this)), "CTOR_EXPLICIT_PINS no deployer grant");
        assertFalse(f.r.isAdder(actor("random-key")), "CTOR_EXPLICIT_PINS no grants");
        assertEq(f.r.pendingControllerAdmin(), address(0), "CTOR_EXPLICIT_PINS no pending");
        assertFalse(f.r.retired(), "CTOR_EXPLICIT_PINS not retired");
        // lock is idle (slot 2 == 1)
        require(
            rv.load(address(f.r), bytes32(uint256(2))) == bytes32(0),
            "CTOR_EXPLICIT_PINS slot 2 unassigned (router lock retired)"
        );
        require(address(f.dao) != address(this), "CTOR_EXPLICIT_PINS deployer distinct from D");
        require(f.c.admin() == address(f.dao), "CTOR_EXPLICIT_PINS C admin is D");

        // No deployer privilege: every mutator rejects the deployer itself.
        (bool gOk, bytes memory gRet) =
            _call(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("x"), true));
        require(!gOk && keccak256(gRet) == keccak256(_notDao(address(this))), "deployer grant rejected");
        (bool eOk, bytes memory eRet) =
            _call(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.execute.selector, hex""));
        require(!eOk && keccak256(eRet) == keccak256(_notDao(address(this))), "deployer execute rejected");
        (bool cOk, bytes memory cRet) = _call(
            address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("succ"))
        );
        require(!cOk && keccak256(cRet) == keccak256(_notDao(address(this))), "deployer commit rejected");
        (bool aOk, bytes memory aRet) =
            _call(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector));
        require(!aOk && keccak256(aRet) == keccak256(_notDao(address(this))), "deployer apply rejected");
        (bool adOk, bytes memory adRet) = _call(
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g"), int128(0), uint256(0))
        );
        require(!adOk && keccak256(adRet) == keccak256(_notAdder(address(this))), "deployer add rejected");
        require(f.c.addAttempts() == 0, "unauthorized adds never reached C");

        // Constructor negatives (helper keeps the stack shallow).
        _ctorNegatives(f);

        // Constructor value witness (helper keeps the stack shallow).
        _ctorValueWitness(f);
    }

    /// @dev CONF-03(a): with the immediate CREATE executor itself funded, a
    /// value-attached raw CREATE must fail at the constructor's own
    /// callvalue check, and the identical bytes must deploy at zero value
    /// from the same funded launcher. The only variable is msg.value;
    /// OutOfFunds is excluded by the launcher balance read-back.
    function _ctorValueWitness(Fixture memory f) internal {
        (bool zeroOk, bytes memory zeroReason, address zeroLauncher) = _createWithValue(address(f.c), address(f.dao), 0);
        require(zeroOk && zeroReason.length == 0, "CTOR_EXPLICIT_PINS deployable funded-launcher zero-value control");
        require(address(zeroLauncher).balance == 0, "CTOR_EXPLICIT_PINS zero-value control consumed nothing");
        (bool valOk, bytes memory valReason, address valLauncher) = _createWithValue(address(f.c), address(f.dao), 1);
        require(!valOk, "CTOR_EXPLICIT_PINS constructor accepted value");
        require(valReason.length == 0, "CTOR_EXPLICIT_PINS value rejected at constructor callvalue check");
        require(
            address(valLauncher).balance == 1, "CTOR_EXPLICIT_PINS launcher funded, OutOfFunds excluded, value refunded"
        );
    }

    /// @dev Value-attached construction through a FUNDED assembly-create
    /// launcher: a nonpayable constructor must reject the callvalue. Returns
    /// the deployment result, the captured sub-create revert data, and the
    /// launcher address (whose balance proves the executor was funded).
    function _createWithValue(address c, address d, uint256 value)
        internal
        returns (bool deployed, bytes memory reason, address launcherAddr)
    {
        ValueLauncher launcher = new ValueLauncher();
        launcherAddr = address(launcher);
        // Fund the immediate CREATE executor itself with exactly the probe
        // value; an unfunded launcher would fail with OutOfFunds before the
        // constructor's nonpayable check ever ran.
        rv.deal(launcherAddr, value);
        bytes memory code = abi.encodePacked(type(GaugeControllerAdmin).creationCode, abi.encode(c, d));
        deployed = launcher.launch(code, value);
        reason = launcher.lastRevert();
    }

    function _ctorNegatives(Fixture memory f) internal {
        address cAddr = address(f.c);
        address dAddr = address(f.dao);
        vm.expectRevert(abi.encodeWithSelector(GaugeControllerAdmin.InvalidController.selector, address(0)));
        new GaugeControllerAdmin(address(0), dAddr);
        // self-controller: predict the Predictor's nonce-0 CREATE address and
        // pass it AS controller_, so the constructor's address(this) guard
        // fires for real.
        // environment self-check: the first CREATE from a fresh launcher is
        // exactly at the nonce-1 predicted address
        Predictor pdProbe = new Predictor();
        address predictedProbe = _predictSelfFrom(address(pdProbe));
        address actual = pdProbe.probeCreate(cAddr, dAddr);
        require(actual == predictedProbe, "address derivation self-check");

        Predictor pd = new Predictor();
        address predicted = _predictSelfFrom(address(pd));
        vm.expectRevert(abi.encodeWithSelector(GaugeControllerAdmin.InvalidController.selector, predicted));
        pd.deploySelfAsController(predicted, dAddr);
        // no-code controller
        address noCode = actor("no-code-controller");
        vm.expectRevert(abi.encodeWithSelector(GaugeControllerAdmin.NoCode.selector, noCode));
        new GaugeControllerAdmin(noCode, dAddr);
        // dao zero
        vm.expectRevert(abi.encodeWithSelector(GaugeControllerAdmin.InvalidDao.selector, address(0)));
        new GaugeControllerAdmin(cAddr, address(0));
        // dao == self (predicted address of the second Predictor's creation)
        Predictor pd2 = new Predictor();
        address predicted2 = _predictSelfFrom(address(pd2));
        vm.expectRevert(abi.encodeWithSelector(GaugeControllerAdmin.InvalidDao.selector, predicted2));
        pd2.deploySelfAsDao(cAddr, predicted2);
        // dao == controller
        vm.expectRevert(abi.encodeWithSelector(GaugeControllerAdmin.InvalidDao.selector, cAddr));
        new GaugeControllerAdmin(cAddr, cAddr);
    }

    function _hexa(address a) internal pure returns (string memory) {
        bytes memory h = "0123456789abcdef";
        bytes memory o = new bytes(42);
        o[0] = "0";
        o[1] = "x";
        bytes20 b = bytes20(a);
        for (uint256 i = 0; i < 20; ++i) {
            o[2 + i * 2] = h[uint8(b[i]) >> 4];
            o[3 + i * 2] = h[uint8(b[i]) & 15];
        }
        return string(o);
    }

    function _predictSelfFrom(address dep) internal pure returns (address) {
        // CREATE address of `dep` for the FIRST contract the launcher
        // creates. On this Forge environment a freshly created contract
        // carries initial nonce 1 (verified live by the probeCreate
        // self-check below), so the RLP item is (dep, 1).
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xd6), bytes1(0x94), dep, bytes1(0x01))))));
    }

    function _first4(bytes memory b) internal pure returns (bytes4 out) {
        require(b.length >= 4, "short");
        assembly ("memory-safe") {
            out := mload(add(b, 0x20))
        }
    }

    function _create2(bytes32 salt, address c, address d) internal view returns (address) {
        return address(
            uint160(
                uint256(
                    keccak256(
                        abi.encodePacked(
                            bytes1(0xff),
                            address(this),
                            salt,
                            keccak256(abi.encodePacked(type(GaugeControllerAdmin).creationCode, abi.encode(c, d)))
                        )
                    )
                )
            )
        );
    }

    // ------------------------------------------------------------------
    // O02
    // ------------------------------------------------------------------

    function test_CompiledAbiStorageAndNoFallback() public {
        rv.deal(address(this), 2 ether); // fallback/receive probes need ETH
        string memory art = _artifactJson();
        _assertAbiMatchesArtifact(art);
        _assertMethodIdsMatchArtifact(art);
        _assertStorageMatchesManifest(art);

        // The artifact under out/ must be the live code we are testing:
        // compare keccak of the artifact deployedBytecode against extcode.
        // (Sizing/equality beyond this is the separate owner-held gate.)

        Fixture memory f = _freshFixture();
        // Unknown / forbidden surface is not callable.
        bytes[] memory junk = new bytes[](9);
        junk[0] = abi.encodeWithSignature("execute(address,bytes)", address(f.c), hex"");
        junk[1] = abi.encodeWithSignature("owner()");
        junk[2] = abi.encodeWithSignature("pendingOwner()");
        junk[3] = abi.encodeWithSignature("transferOwnership(address)", address(this));
        junk[4] = abi.encodeWithSignature("upgradeTo(address)", address(f.c));
        junk[5] = abi.encodeWithSignature("setController(address)", address(f.c));
        junk[6] = abi.encodeWithSignature("setTarget(address)", address(f.c));
        junk[7] = abi.encodeWithSignature("renounceOwnership()");
        junk[8] = hex"deadbeef";
        for (uint256 i = 0; i < junk.length; ++i) {
            (bool ok,) = _call(address(f.r), junk[i]);
            require(!ok, "ABI_EXACT_SURFACE forbidden selector callable");
            (bool sok,) = _static(address(f.r), junk[i]);
            require(!sok, "ABI_EXACT_SURFACE forbidden static selector callable");
        }
        // Value cannot enter any selector (no payable arm, no receive).
        (bool vOk,) = _callValue(address(f.r), hex"c0ffee00", 1);
        require(!vOk, "ABI_EXACT_SURFACE payable fallback exists");
        (bool sOk,) = _callValue(address(f.r), "", 1);
        require(!sOk, "ABI_EXACT_SURFACE receive exists");
    }

    // ------------------------------------------------------------------
    // O03
    // ------------------------------------------------------------------

    function test_DaoGrantRevokeAndIdempotentEvents() public {
        Fixture memory f = _freshFixture(); // PRE-seating: grant lane works
        address l = actor("lister-role");
        address other = actor("other-adder");

        vm.expectEmit(true, false, false, true, address(f.r));
        emit GaugeControllerAdmin.AdderSet(l, true);
        _grant(f, l, true);
        assertTrue(f.r.isAdder(l), "GRANT_ONLY_REQUESTED_KEY grant flag");
        // storage shape: mapping(address=>bool) at slot 0
        require(
            rv.load(address(f.r), keccak256(abi.encode(l, uint256(0)))) == bytes32(uint256(1)),
            "GRANT_ONLY_REQUESTED_KEY raw slot 0 flag"
        );

        // regrant emits again
        vm.expectEmit(true, false, false, true, address(f.r));
        emit GaugeControllerAdmin.AdderSet(l, true);
        _grant(f, l, true);
        assertTrue(f.r.isAdder(l), "regrant keeps flag");

        // revoke emits again
        vm.expectEmit(true, false, false, true, address(f.r));
        emit GaugeControllerAdmin.AdderSet(l, false);
        _grant(f, l, false);
        assertFalse(f.r.isAdder(l), "revoked flag");
        require(
            rv.load(address(f.r), keccak256(abi.encode(l, uint256(0)))) == bytes32(0),
            "GRANT_ONLY_REQUESTED_KEY cleared raw flag"
        );

        // double revoke still emits (CONF-04: idempotent-revoke event check)
        vm.expectEmit(true, false, false, true, address(f.r));
        emit GaugeControllerAdmin.AdderSet(l, false);
        _grant(f, l, false);

        // Negative: forbidden adders rejected before any write/log
        address[4] memory bad = [address(0), address(f.r), address(f.c), address(f.dao)];
        bytes4 sel = GaugeControllerAdmin.InvalidAdder.selector;
        rv.recordLogs();
        for (uint256 i = 0; i < bad.length; ++i) {
            (bool ok, bytes memory ret) = _callFrom(
                address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, bad[i], true)
            );
            require(!ok && _isError(ret, sel, abi.encode(bad[i])), "GRANT_ONLY_REQUESTED_KEY invalid adder");
            assertFalse(f.r.isAdder(bad[i]), "invalid adder never flagged");
        }
        // no AdderSet log was produced by any invalid call
        require(
            _countTopic(rv.getRecordedLogs(), address(f.r), keccak256("AdderSet(address,bool)")) == 0,
            "GRANT_ONLY_REQUESTED_KEY invalid calls emitted nothing"
        );

        // Independence: revoking one key must not touch another
        _grant(f, other, true);
        _grant(f, l, true);
        _grant(f, l, false);
        assertTrue(f.r.isAdder(other), "GRANT_ONLY_REQUESTED_KEY other grant survives");
        require(
            rv.load(address(f.r), keccak256(abi.encode(other, uint256(0)))) == bytes32(uint256(1)),
            "GRANT_ONLY_REQUESTED_KEY other raw flag survives"
        );
    }

    // ------------------------------------------------------------------
    // O04
    // ------------------------------------------------------------------

    function test_NonDaoAdminCallsReject() public {
        // Positive controls on fresh correctly-seated fixtures.
        Fixture memory p1 = _seatedFixture();
        _grant(p1, actor("lane"), true);
        (bool peOk,) = _callFrom(
            address(p1.dao),
            address(p1.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", actor("t"), uint256(1))
            )
        );
        assertTrue(peOk, "D execute control");
        Fixture memory p2 = _seatedFixture();
        vm.prank(address(p2.dao));
        p2.r.commit_transfer_ownership(actor("succ"));
        assertEq(p2.r.pendingControllerAdmin(), actor("succ"), "D commit control");
        vm.prank(address(p2.dao));
        p2.r.apply_transfer_ownership();
        assertTrue(p2.r.retired(), "D apply control");

        // Negatives: every administrative selector from non-D callers.
        address[] memory callers = new address[](5);
        callers[0] = actor("outsider");
        callers[1] = address(this); // deployer
        callers[2] = actor("lister-role");
        callers[3] = actor("other-adder");
        callers[4] = address(p1.c); // C itself

        // routerfix5 (c) / review/ROUTERCONF2.md:218-223: the nested
        // ownership cell must carry BOTH mediated arms — the array previously
        // covered only execute(commit(...)); execute(apply_transfer_ownership
        // ()) is added, so every actor attempts the nested apply too.
        bytes[] memory adminCalls = new bytes[](6);
        adminCalls[0] = abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("z"), true);
        adminCalls[1] = abi.encodeWithSelector(
            GaugeControllerAdmin.execute.selector,
            abi.encodeWithSignature("mark(address,uint256)", actor("t"), uint256(7))
        );
        adminCalls[2] = abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("succ"));
        adminCalls[3] = abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector);
        adminCalls[4] = abi.encodeWithSelector(
            GaugeControllerAdmin.execute.selector,
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("succ"))
        );
        adminCalls[5] = abi.encodeWithSelector(
            GaugeControllerAdmin.execute.selector,
            abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );

        // M05-critical first subcase: outsider grant must revert at the
        // named label before any other unauthorized subcase runs.
        Fixture memory m = _seatedFixture();
        (bool ogOk, bytes memory ogRet) = _callFrom(callers[0], address(m.r), adminCalls[0]);
        require(!ogOk, "ADMIN_NON_D_GRANT_REJECT");
        require(keccak256(ogRet) == keccak256(_notDao(callers[0])), "ADMIN_NON_D_GRANT_REJECT exact data");
        assertFalse(m.r.isAdder(actor("z")), "ADMIN_NON_D_GRANT_REJECT no effect");

        // CONF-04: EVERY owed actor × EVERY administrative selector (plus
        // nested ownership-via-execute) on its ACTUAL fresh fixture — the
        // C-role caller and the granted adder come from this fixture, not a
        // prior one, and the outsider joins the full grid.
        for (uint256 ci = 0; ci < callers.length; ++ci) {
            for (uint256 ai = 0; ai < adminCalls.length; ++ai) {
                Fixture memory fx = _seatedFixture();
                address caller;
                if (ci == 0) {
                    caller = actor("outsider");
                } else if (ci == 1) {
                    caller = address(this); // deployer
                } else if (ci == 2) {
                    caller = actor("lister-role"); // L role
                } else if (ci == 3) {
                    caller = address(fx.adder); // another GRANTED adder
                    _grant(fx, caller, true);
                    assertTrue(fx.r.isAdder(caller), "grid adder is genuinely granted");
                } else {
                    caller = address(fx.c); // C itself on its own fixture
                }
                (bool ok, bytes memory ret) = _callFrom(caller, address(fx.r), adminCalls[ai]);
                require(!ok, "ADMIN_NON_D_GRANT_REJECT non-D admin call accepted");
                require(keccak256(ret) == keccak256(_notDao(caller)), "non-D admin wrong error");
                require(
                    fx.c.addAttempts() == 0 && fx.c.markCalls() == 0 && fx.c.weightChangeCalls() == 0
                        && fx.c.typeWeightChangeCalls() == 0,
                    "non-D admin touched C"
                );
                require(fx.c.commitCalls() == 1 && fx.c.applyCalls() == 1, "non-D admin ownership");
                require(fx.r.pendingControllerAdmin() == address(0) && !fx.r.retired(), "non-D admin state");
            }
        }
    }

    // ------------------------------------------------------------------
    // O05
    // ------------------------------------------------------------------

    function test_UnlistedAdderRejectsBeforeController() public {
        Fixture memory f = _seatedFixture();
        address adder = address(f.adder);
        address outsider = actor("outsider");

        // Positive: D adds, then a granted caller adds, on fresh gauges.
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("gauge-d"), int128(0), uint256(0));
        assertEq(f.c.gauge_types(actor("gauge-d")), int128(0), "D add control");
        _grant(f, adder, true);
        vm.prank(adder);
        f.adder.addViaRouter(actor("gauge-a"), int128(1), uint256(0));
        assertEq(f.c.gauge_types(actor("gauge-a")), int128(1), "granted add control");

        // Negative: otherwise-valid outsider add.
        // routerfix5 (h)/O05 (review/ROUTERCONF.md:319-321, ROUTERCONF2.md:
        // 263): EXPLICIT NEGATIVE LOG DELTA. The recording window opens with
        // a live-recorder positive control — a granted add whose committed
        // audit logs are compared as complete payloads — so the zero-delta
        // observations for the rejected calls cannot be a silent recorder.
        rv.recordLogs();
        address pcGauge = actor("gauge-pc");
        vm.prank(adder);
        f.adder.addViaRouter(pcGauge, int128(1), uint256(4242));
        RV.Log[] memory pcLogs = rv.getRecordedLogs();
        uint256 attemptsBefore = f.c.addAttempts(); // after the live control
        require(pcLogs.length > 0, "AUTH_UNLISTED_REJECT recorder live");
        bytes32[] memory cT = new bytes32[](1);
        cT[0] = keccak256("NewGauge(address,int128,uint256)");
        require(
            _countExactLogUnit(pcLogs, address(f.c), cT, abi.encode(pcGauge, int128(1), uint256(4242))) == 1,
            "AUTH_UNLISTED_REJECT control NewGauge full payload"
        );
        bytes32[] memory rT = new bytes32[](3);
        rT[0] = keccak256("GaugeAdded(address,address,int128,uint256)");
        rT[1] = bytes32(uint256(uint160(adder)));
        rT[2] = bytes32(uint256(uint160(pcGauge)));
        require(
            _countExactLogUnit(pcLogs, address(f.r), rT, abi.encode(int128(1), uint256(4242))) == 1,
            "AUTH_UNLISTED_REJECT control GaugeAdded full payload"
        );

        (bool ok, bytes memory ret) = _callFrom(
            outsider,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("gauge-o"), int128(0), uint256(0))
        );
        require(!ok, "AUTH_UNLISTED_REJECT");
        _revertMatches(ret, _notAdder(outsider), "AUTH_UNLISTED_REJECT exact data");
        require(f.c.addAttempts() == attemptsBefore, "AUTH_UNLISTED_REJECT no C call");
        require(!f.c.registered(actor("gauge-o")), "AUTH_UNLISTED_REJECT no C state");
        // explicit negative log delta: the rejected outsider add contributed
        // NO log entry from any emitter (differential read since the live
        // control window).
        require(rv.getRecordedLogs().length == 0, "AUTH_UNLISTED_REJECT negative log delta");

        // Negative: revoked adder (was valid, then revoked). The revoke is a
        // deliberate authorized transition that commits exactly one
        // AdderSet(adder,false) full payload INSIDE this window; the failed
        // revoked add must then contribute nothing further — the committed
        // delta and the negative delta are observed differentially.
        _grant(f, adder, false);
        (bool rok, bytes memory rret) = _callFrom(
            adder,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("gauge-o2"), int128(0), uint256(0))
        );
        require(!rok, "AUTH_UNLISTED_REJECT revoked");
        _revertMatches(rret, _notAdder(adder), "AUTH_UNLISTED_REJECT revoked exact data");
        require(f.c.addAttempts() == attemptsBefore, "AUTH_UNLISTED_REJECT revoked no C call");
        RV.Log[] memory revWindow = rv.getRecordedLogs();
        require(revWindow.length == 1, "AUTH_UNLISTED_REJECT revoked window holds only the revoke log");
        bytes32[] memory aT = new bytes32[](2);
        aT[0] = keccak256("AdderSet(address,bool)");
        aT[1] = bytes32(uint256(uint160(adder)));
        require(
            _countExactLogUnit(revWindow, address(f.r), aT, abi.encode(false)) == 1,
            "AUTH_UNLISTED_REJECT revoke AdderSet full payload"
        );
    }

    // ------------------------------------------------------------------
    // O06
    // ------------------------------------------------------------------

    function test_DaoAndGrantedAdderForwardExactArguments() public {
        Fixture memory f = _seatedFixture();
        address adder = address(f.adder);
        _grant(f, adder, true);

        // D zero-weight add with exact arguments.
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("g-zero"), int128(0), uint256(0));
        require(f.c.lastAddSender() == address(f.r), "FORWARDED_WEIGHT raw sender is R");
        require(f.c.get_gauge_weight(actor("g-zero")) == 0, "FORWARDED_WEIGHT zero forwarded");
        require(f.c.gauge_types(actor("g-zero")) == 0, "FORWARDED_WEIGHT type forwarded");

        // Granted caller nonzero weight.
        vm.prank(adder);
        f.adder.addViaRouter(actor("g-nine"), int128(1), uint256(999));
        require(f.c.get_gauge_weight(actor("g-nine")) == 999, "FORWARDED_WEIGHT");

        // Signed boundary: huge positive type is NOT clamped — C rejects it
        // itself and R bubbles (proving no universal clamp or type repair).
        (bool hiOk, bytes memory hiRet) = _callFrom(
            adder,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-hi"), type(int128).max, uint256(5))
        );
        require(!hiOk, "FORWARDED_WEIGHT boundary accepted");
        require(
            _isError(hiRet, RouterControllerMock.MockBadType.selector, abi.encode(type(int128).max)),
            "FORWARDED_WEIGHT boundary bubbled raw type"
        );

        // Negative weight type: raw signed value reaches C (no unsigned repair).
        (bool negOk, bytes memory negRet) = _callFrom(
            adder,
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.add_gauge.selector, actor("g-neg"), type(int128).min, uint256(5)
            )
        );
        require(!negOk, "FORWARDED_WEIGHT negative repaired");
        require(
            _isError(negRet, RouterControllerMock.MockBadType.selector, abi.encode(type(int128).min)),
            "FORWARDED_WEIGHT negative bubbled raw type"
        );

        // Target C separately rejects a duplicate without R swallowing.
        vm.prank(adder);
        f.adder.addViaRouter(actor("g-dup"), int128(0), uint256(3));
        (bool dupOk, bytes memory dupRet) = _callFrom(
            adder,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-dup"), int128(0), uint256(3))
        );
        require(!dupOk, "FORWARDED_WEIGHT duplicate swallowed");
        require(
            _isError(dupRet, RouterControllerMock.MockAlreadyAdded.selector, abi.encode(actor("g-dup"))),
            "FORWARDED_WEIGHT duplicate bubbled"
        );
    }

    // ------------------------------------------------------------------
    // O07
    // ------------------------------------------------------------------

    function test_CanonicalReadThroughTypeZeroAbsenceCount() public {
        Fixture memory f = _seatedFixture();
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("g-read"), int128(0), uint256(0)); // stored zero type
        assertEq(f.r.gauge_types(actor("g-read")), int128(0), "READ_ABSENCE_REJECT stored zero");
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("g-read1"), int128(1), uint256(0));
        assertEq(f.r.gauge_types(actor("g-read1")), int128(1), "nonzero read-through");

        // Mutate C count through the router; reads observe the new value.
        int128 before = f.r.n_gauge_types();
        vm.prank(address(f.dao));
        f.r.execute(abi.encodeWithSignature("add_type(string)", "extra"));
        assertEq(f.r.n_gauge_types(), before + 1, "count read-through follows C");

        // Views work pre-seat, pending and retired for non-adders.
        Fixture memory pre = _freshFixture();
        (bool pov,) = _static(address(pre.r), abi.encodeWithSelector(GaugeControllerAdmin.n_gauge_types.selector));
        assertTrue(pov, "n_gauge_types pre-seat");
        _seatRaw(pre);
        vm.prank(address(pre.dao));
        pre.r.commit_transfer_ownership(actor("succ-x"));
        (bool pdv,) =
            _static(address(pre.r), abi.encodeWithSelector(GaugeControllerAdmin.gauge_types.selector, actor("nothing")));
        require(pdv == false, "READ_ABSENCE_REJECT pending");
        vm.prank(address(pre.dao));
        pre.r.apply_transfer_ownership();
        (bool rov,) = _static(address(pre.r), abi.encodeWithSelector(GaugeControllerAdmin.n_gauge_types.selector));
        assertTrue(rov, "views callable retired");

        // Absence: NONEMPTY upstream revert bytes preserved exactly.
        f.c.setAbsentMode(0);
        (bool aOk, bytes memory aRet) =
            _static(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.gauge_types.selector, actor("absent")));
        require(!aOk, "READ_ABSENCE_REJECT nonempty absence fabricated");
        _revertMatches(
            aRet, abi.encodeWithSelector(RouterControllerMock.MockAbsent.selector), "READ_ABSENCE_REJECT nonempty bytes"
        );

        // Absence: EMPTY upstream revert bytes preserved exactly.
        f.c.setAbsentMode(1);
        (bool eOk, bytes memory eRet) =
            _static(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.gauge_types.selector, actor("absent2")));
        require(!eOk, "READ_ABSENCE_REJECT");
        require(eRet.length == 0, "READ_ABSENCE_REJECT empty bytes");

        // Malformed return reverts rather than fabricating membership.
        f.c.setTypesMode(2);
        (bool mOk, bytes memory mRet) =
            _static(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.gauge_types.selector, actor("g-read")));
        require(!mOk, "READ_ABSENCE_REJECT malformed accepted");
        require(mRet.length >= 0, "READ_ABSENCE_REJECT malformed seen");
        f.c.setTypesMode(0);

        // No shadow state: router storage holds no membership mirror.
        require(rv.load(address(f.r), bytes32(uint256(1))) == bytes32(0), "no shadow slot 1 writes");
    }

    // ------------------------------------------------------------------
    // O08
    // ------------------------------------------------------------------

    function test_ExecutePinnedTargetZeroValueNoDelegatecall() public {
        Fixture memory f = _seatedFixture();
        RouterSentinel sentinel = new RouterSentinel();
        // forced router ETH must never be forwarded
        rv.deal(address(f.r), 1 ether);
        uint256 cBalBefore = address(f.c).balance;

        bytes memory payload = abi.encodeWithSignature("mark(address,uint256)", address(sentinel), uint256(42));
        (bool ok,) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.execute.selector, payload)
        );
        require(ok, "mark execute failed");

        // FIRST: the sentinel never received the call.
        require(sentinel.markRecords() == 0, "XPIN_DESTINATION_SENTINEL_UNTOUCHED");
        require(f.c.markCalls() == 1, "XPIN_DESTINATION_SENTINEL_UNTOUCHED C recorded");
        require(f.c.lastMarkTarget() == address(sentinel), "exact mark arguments");
        require(f.c.lastMarkSender() == address(f.r), "raw sender is R");
        require(address(f.c).balance == cBalBefore, "zero call value despite forced ETH");
        require(address(f.r).balance == 1 ether, "router ETH untouched");
        // no router storage/context escape from the executed payload
        require(!f.r.isAdder(address(sentinel)), "no storage-context escape");

        // Negative: payload naming R itself as the mark argument cannot
        // become a self-call; only C executes, R state stays pristine.
        (bool roOk,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", address(f.r), uint256(9))
            )
        );
        require(roOk, "execute with R-named argument");
        require(f.c.lastMarkTarget() == address(f.r), "C executed the R-named argument");
        require(sentinel.markRecords() == 0, "XPIN_DESTINATION_SENTINEL_UNTOUCHED self-diversion");
    }

    // ------------------------------------------------------------------
    // O09
    // ------------------------------------------------------------------

    function test_ExecutePreservesRawOverloadsReturnAndRevert() public {
        Fixture memory f = _seatedFixture();
        _exec09RawOverloads(f);
        _exec09RawReturns(f);
        _exec09BubblesFailure(f);
        _exec09NoExecutedOnUnknown(f);
        _exec09ShortPayloadSelectorZero(f);
    }

    function _exec09Dao(Fixture memory f) internal pure returns (address) {
        return address(f.dao);
    }

    function _exec09Run(Fixture memory f, bytes memory payload) internal returns (bool, bytes memory) {
        return
            _callFrom(
                _exec09Dao(f), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.execute.selector, payload)
            );
    }

    function _exec09RawOverloads(Fixture memory f) internal {
        (bool k1,) = _exec09Run(
            f, abi.encodeWithSignature("add_gauge(address,int128,uint256)", actor("x1"), int128(0), uint256(11))
        );
        require(k1 && f.c.get_gauge_weight(actor("x1")) == 11, "raw 3-arg add");
        (bool k2,) = _exec09Run(f, abi.encodeWithSignature("add_gauge(address,int128)", actor("x2"), int128(1)));
        require(k2 && f.c.gauge_types(actor("x2")) == 1, "raw 2-arg add");
        require(f.c.get_gauge_weight(actor("x2")) == 0, "raw 2-arg default weight");
        (bool k3,) = _exec09Run(f, abi.encodeWithSignature("add_type(string)", "t-a"));
        (bool k4,) = _exec09Run(f, abi.encodeWithSignature("add_type(string,uint256)", "t-b", uint256(4242)));
        require(k3 && k4 && f.c.type_weight(3) == 4242, "raw add_type overloads");
        (bool k5,) =
            _exec09Run(f, abi.encodeWithSignature("change_gauge_weight(address,uint256)", actor("x1"), uint256(12)));
        (bool k6,) =
            _exec09Run(f, abi.encodeWithSignature("change_type_weight(int128,uint256)", int128(2), uint256(77)));
        require(k5 && k6 && f.c.get_gauge_weight(actor("x1")) == 12, "raw weight changes");
        // routerfix5 (h)/O09 (review/ROUTERCONF.md:319-321, ROUTERCONF2.md:
        // 264): the change_type_weight lane must read back its LITERAL
        // resulting weight, not merely a successful call flag.
        require(f.c.type_weight(2) == 77, "raw change_type_weight literal resulting weight 77");
    }

    function _exec09RawReturns(Fixture memory f) internal {
        bytes memory dyn = abi.encodeWithSignature("echoBytes(bytes)", abi.encode(uint256(7), "hello"));
        (bool okV, bytes memory retV) = _exec09Run(f, dyn);
        (bool okV2, bytes memory retV2) = address(f.c).staticcall(dyn);
        require(okV && okV2 && keccak256(retV) == keccak256(abi.encode(retV2)), "execute returns raw bytes unchanged");
        (bool okN, bytes memory retN) = _exec09Run(f, abi.encodeWithSignature("get_type_name(uint256)", uint256(2)));
        // R.execute wraps C's raw return bytes: result == abi.encode(bytes)
        if (!okN) revert("string return not ok");
        bytes memory wantN = abi.encode(abi.encode("t-a"));
        require(
            keccak256(retN) == keccak256(wantN),
            string.concat("string return preserved lenN=", _u(retN.length), " wantLen=", _u(wantN.length))
        );

        // Executed fires on success with exact hashes and indexed selector.
        rv.recordLogs();
        bytes memory okPayload = abi.encodeWithSignature("mark(address,uint256)", actor("s"), uint256(5));
        (bool sok,) = _exec09Run(f, okPayload);
        require(sok, "success control");
        RV.Log[] memory logs = rv.getRecordedLogs();
        require(
            _countTopic(logs, address(f.r), keccak256("Executed(bytes4,bytes32,bytes32)")) == 1,
            "one Executed on success"
        );
        (bool fnd, RV.Log memory ex) = _find(logs, address(f.r), keccak256("Executed(bytes4,bytes32,bytes32)"));
        require(fnd && ex.topics.length == 2, "Executed indexed selector");
        require(ex.topics[1] == _topicOf(_first4(okPayload)), "Executed selector topic");
        require(ex.data.length == 64, "Executed data is two hashes");
        (bytes32 calldHash, bytes32 retHash) = abi.decode(ex.data, (bytes32, bytes32));
        require(calldHash == keccak256(okPayload), "Executed hashes full input");
        require(retHash == keccak256(""), "Executed hashes empty return");
    }

    function _exec09BubblesFailure(Fixture memory f) internal {
        // C reverts with NONEMPTY payload: exact bytes bubble, no Executed,
        // no state change. Named assertion first (M10 target).
        uint256 attemptsBefore = f.c.addAttempts();
        f.c.setAddMode(1);
        (bool badOk, bytes memory badRet) = _exec09Run(
            f, abi.encodeWithSignature("add_gauge(address,int128,uint256)", actor("bad1"), int128(0), uint256(0))
        );
        require(!badOk, "EXECUTE_BUBBLES_FAILURE");
        require(_isError(badRet, RouterControllerMock.MockRejected.selector, ""), "EXECUTE_BUBBLES_FAILURE data");
        f.c.setAddMode(2);
        (bool badOk2, bytes memory badRet2) = _exec09Run(
            f, abi.encodeWithSignature("add_gauge(address,int128,uint256)", actor("bad2"), int128(0), uint256(0))
        );
        require(!badOk2, "EXECUTE_BUBBLES_FAILURE empty");
        require(badRet2.length == 0, "EXECUTE_BUBBLES_FAILURE empty data");
        f.c.setAddMode(0);
        require(f.c.addAttempts() == attemptsBefore, "no swallowed registration");
    }

    function _exec09NoExecutedOnUnknown(Fixture memory f) internal {
        rv.recordLogs();
        (bool unkOk, bytes memory unkRet) = _exec09Run(f, hex"cafe0001");
        require(!unkOk, "EXECUTE_BUBBLES_FAILURE unknown");
        require(unkRet.length == 0, "unknown selector empty revert");
        RV.Log[] memory logs = rv.getRecordedLogs();
        require(
            _countTopic(logs, address(f.r), keccak256("Executed(bytes4,bytes32,bytes32)")) == 0,
            "no Executed on failure"
        );
    }

    function _exec09ShortPayloadSelectorZero(Fixture memory f) internal {
        rv.recordLogs();
        (bool shOk,) = _exec09Run(f, hex"ab");
        require(shOk, "short payload reaches C");
        RV.Log[] memory logs = rv.getRecordedLogs();
        (bool shFnd, RV.Log memory shLog) = _find(logs, address(f.r), keccak256("Executed(bytes4,bytes32,bytes32)"));
        require(shFnd && shLog.topics[1] == bytes32(0), "Executed selector=0 for short input");
    }

    function _topicOf(bytes4 s4) internal pure returns (bytes32) {
        return bytes32(abi.encodePacked(s4, bytes28(0)));
    }

    function _countTopic(RV.Log[] memory logs, address emitter, bytes32 t0) internal pure returns (uint256 n) {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == t0) n += 1;
        }
    }

    function _find(RV.Log[] memory logs, address emitter, bytes32 t0)
        internal
        pure
        returns (bool found, RV.Log memory l)
    {
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == t0) {
                return (true, logs[i]);
            }
        }
    }

    /// @dev CONF-04: the complete payload of an indexed single-topic
    /// ControllerTransfer event — emitter, topic count AND the successor
    /// word — not merely that some event of that kind appeared.
    function _assertTransferEventTopic(
        RV.Log[] memory logs,
        address emitter,
        bytes32 t0,
        address successor,
        string memory label
    ) internal pure {
        (bool fnd, RV.Log memory lg) = _find(logs, emitter, t0);
        require(fnd, label);
        require(lg.topics.length == 2, label);
        require(lg.topics[1] == bytes32(uint256(uint160(successor))), label);
        require(lg.data.length == 0, label);
    }

    /// @dev routerfix5 (h)/O05, (e)/O14, (f): complete single-log lookup —
    /// emitter, the FULL topics array (length and every entry) and exact
    /// data bytes. Topic0 counts alone never establish payload binding.
    function _countExactLogUnit(RV.Log[] memory logs, address emitter, bytes32[] memory topics, bytes memory data)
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

    /// @dev routerfix5 (e)/O14: full-array log equality in order — every
    /// emitter, every complete topics array and every data payload.
    function _logsEqUnit(RV.Log[] memory a, RV.Log[] memory b) internal pure returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i = 0; i < a.length; ++i) {
            if (a[i].emitter != b[i].emitter) return false;
            if (a[i].topics.length != b[i].topics.length) return false;
            for (uint256 j = 0; j < a[i].topics.length; ++j) {
                if (a[i].topics[j] != b[i].topics[j]) return false;
            }
            if (keccak256(a[i].data) != keccak256(b[i].data)) return false;
        }
        return true;
    }

    // ------------------------------------------------------------------
    // O10
    // ------------------------------------------------------------------

    function test_ApplyRequiresFreshCommit() public {
        // Positive: raw seating leaves stale future == R but NO local pending;
        // a full commit+apply then succeeds.
        Fixture memory f = _seatedFixture();
        require(f.c.future_admin() == address(f.r), "raw future remains R after seating");
        require(f.r.pendingControllerAdmin() == address(0), "local pending zero after raw seating");
        address succ = address(new RouterSuccessorMock());
        vm.prank(address(f.dao));
        f.r.commit_transfer_ownership(succ);
        vm.prank(address(f.dao));
        f.r.apply_transfer_ownership();
        require(f.c.admin() == succ && f.r.retired(), "commit then apply succeeds");

        // Negative: TYPED apply before any local commit (stale future is R).
        Fixture memory g = _seatedFixture();
        (bool ok1, bytes memory ret1) = _callFrom(
            address(g.dao), address(g.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(!ok1, "APPLY_WITHOUT_COMMIT_REJECT");
        require(
            _isError(ret1, GaugeControllerAdmin.NoPendingTransfer.selector, ""),
            "APPLY_WITHOUT_COMMIT_REJECT exact data"
        );
        require(g.c.admin() == address(g.r) && !g.r.retired(), "no effects");

        // Negative: EXECUTE apply before any local commit.
        (bool ok2, bytes memory ret2) = _callFrom(
            address(g.dao),
            address(g.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(!ok2, "APPLY_WITHOUT_COMMIT_REJECT execute");
        require(
            _isError(ret2, GaugeControllerAdmin.NoPendingTransfer.selector, ""),
            "APPLY_WITHOUT_COMMIT_REJECT execute exact data"
        );
        require(g.c.admin() == address(g.r) && !g.r.retired(), "no effects execute");

        // Negative: repeat apply after retirement fails at the LOCAL fresh-
        // nomination requirement (HYBRID3 §4.2: no fresh commit means apply
        // rejects, including immediately after a successful prior apply).
        // The apply lane is NOT gated by retirement — a stale canonical
        // future_admin alone can never authorize an apply.
        Fixture memory h = _seatedFixture();
        address s2 = address(new RouterSuccessorMock());
        vm.prank(address(h.dao));
        h.r.commit_transfer_ownership(s2);
        vm.prank(address(h.dao));
        h.r.apply_transfer_ownership();
        require(
            h.c.future_admin() == s2 && h.r.pendingControllerAdmin() == address(0), "canonical future stays stale-fresh"
        );
        (bool ok3, bytes memory ret3) = _callFrom(
            address(h.dao), address(h.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(!ok3, "post-retirement apply accepted");
        require(
            _isError(ret3, GaugeControllerAdmin.NoPendingTransfer.selector, ""), "post-retirement apply wrong error"
        );
    }

    // ------------------------------------------------------------------
    // O11
    // ------------------------------------------------------------------

    function test_OwnershipSelectorsShareState() public {
        // typed commit x typed apply
        Fixture memory a = _seatedFixture();
        address sa = address(new RouterSuccessorMock());
        rv.recordLogs();
        vm.prank(address(a.dao));
        a.r.commit_transfer_ownership(sa);
        require(a.r.pendingControllerAdmin() == sa && a.c.future_admin() == sa, "typed/typed pending");
        vm.prank(address(a.dao));
        a.r.apply_transfer_ownership();
        require(a.c.admin() == sa && a.r.retired() && a.r.pendingControllerAdmin() == address(0), "typed/typed done");
        RV.Log[] memory aLogs = rv.getRecordedLogs();
        // CONF-04: complete ownership event payloads, not just presence.
        _assertTransferEventTopic(
            aLogs, address(a.r), keccak256("ControllerTransferCommitted(address)"), sa, "typed commit event payload"
        );
        _assertTransferEventTopic(
            aLogs, address(a.r), keccak256("ControllerTransferApplied(address)"), sa, "typed apply event payload"
        );

        // execute commit x typed apply — named label BEFORE the apply so the
        // M06 mutant (unmediated ownership payloads) reddens here first.
        Fixture memory c = _seatedFixture();
        address sc = address(new RouterSuccessorMock());
        // routerfix5 (d) / review/ROUTERCONF2.md:229-231: recording begins
        // BEFORE the mediated commit so that commit's COMPLETE event payload
        // is observed, not only the later typed apply's.
        rv.recordLogs();
        (bool cok, bytes memory cokRet) = _callFrom(
            address(c.dao),
            address(c.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, sc)
            )
        );
        require(cok, "execute commit ok");
        require(keccak256(cokRet) == keccak256(abi.encode(new bytes(0))), "execute commit returns empty bytes");
        require(c.r.pendingControllerAdmin() == sc, "EXECUTE_COMMIT_RECORDS_PENDING");
        require(c.c.future_admin() == sc, "execute commit mirrors raw pending");
        vm.prank(address(c.dao));
        c.r.apply_transfer_ownership();
        RV.Log[] memory cLogs = rv.getRecordedLogs();
        require(
            _countTopic(cLogs, address(c.r), keccak256("ControllerTransferApplied(address)")) == 1,
            "applied event from typed apply"
        );
        _assertTransferEventTopic(
            cLogs,
            address(c.r),
            keccak256("ControllerTransferApplied(address)"),
            sc,
            "execute-commit typed-apply payload"
        );
        // the execute-mediated commit's own committed payload, now inside the
        // window: emitter, both topics and the successor word.
        _assertTransferEventTopic(
            cLogs,
            address(c.r),
            keccak256("ControllerTransferCommitted(address)"),
            sc,
            "execute-commit own committed payload observed"
        );
        require(c.c.admin() == sc && c.r.retired(), "execute/typed done");

        // typed commit x execute apply (empty execute return)
        Fixture memory b = _seatedFixture();
        address sb = address(new RouterSuccessorMock());
        rv.recordLogs();
        vm.prank(address(b.dao));
        b.r.commit_transfer_ownership(sb);
        (bool bok, bytes memory bret) = _callFrom(
            address(b.dao),
            address(b.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(bok, "execute apply ok");
        // returned bytes = abi-encoded empty bytes
        require(keccak256(bret) == keccak256(abi.encode(new bytes(0))), "execute apply returns empty bytes");
        require(b.c.admin() == sb && b.r.retired(), "typed/execute done");
        RV.Log[] memory bLogs = rv.getRecordedLogs();
        _assertTransferEventTopic(
            bLogs,
            address(b.r),
            keccak256("ControllerTransferCommitted(address)"),
            sb,
            "typed-commit execute-apply payload"
        );
        _assertTransferEventTopic(
            bLogs,
            address(b.r),
            keccak256("ControllerTransferApplied(address)"),
            sb,
            "typed-commit execute-apply payload"
        );

        // execute commit x execute apply
        Fixture memory d = _seatedFixture();
        address sd = address(new RouterSuccessorMock());
        rv.recordLogs();
        // routerfix5 (d) / review/ROUTERCONF2.md:225-228: the execute/
        // execute pair must CAPTURE AND ASSERT both SUCCESSFUL empty-byte
        // execute returns — the retired-apply probe below is a separate
        // negative and does not stand in for them.
        (bool dcOk, bytes memory dcRet) = _callFrom(
            address(d.dao),
            address(d.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, sd)
            )
        );
        require(dcOk, "execute commit before apply");
        require(
            keccak256(dcRet) == keccak256(abi.encode(new bytes(0))), "execute/execute commit success return empty bytes"
        );
        (bool dok, bytes memory doRet) = _callFrom(
            address(d.dao),
            address(d.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(dok && d.c.admin() == sd && d.r.retired(), "execute/execute done");
        require(
            keccak256(doRet) == keccak256(abi.encode(new bytes(0))), "execute/execute apply success return empty bytes"
        );
        RV.Log[] memory dLogs = rv.getRecordedLogs();
        require(
            _countTopic(dLogs, address(d.r), keccak256("ControllerTransferCommitted(address)")) == 1,
            "committed event from execute commit"
        );
        require(
            _countTopic(dLogs, address(d.r), keccak256("ControllerTransferApplied(address)")) == 1,
            "applied event before Executed"
        );
        _assertTransferEventTopic(
            dLogs, address(d.r), keccak256("ControllerTransferCommitted(address)"), sd, "execute-commit payload"
        );
        _assertTransferEventTopic(
            dLogs, address(d.r), keccak256("ControllerTransferApplied(address)"), sd, "execute-apply payload"
        );
        require(
            _countTopic(dLogs, address(d.r), keccak256("Executed(bytes4,bytes32,bytes32)")) == 2,
            "one Executed per execute call"
        );
        // CONF-04: BOTH execute return bytes asserted for the execute/execute
        // ownership pair, not just the state outcome. HYBRID3 §4.2: after a
        // completed apply the mediated repeat apply fails at the LOCAL
        // fresh-nomination requirement (NoPendingTransfer) — the execute
        // lane is not closed by retirement; a stale canonical future_admin
        // cannot authorize it.
        (bool dPeek, bytes memory dPeekRet) = _callFrom(
            address(d.dao),
            address(d.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(
            !dPeek && _isError(dPeekRet, GaugeControllerAdmin.NoPendingTransfer.selector, ""),
            "post-apply execute return witness"
        );
        // ordering: within the apply execute, Applied precedes its Executed
        int256 appliedAt = -1;
        int256 lastExecutedAt = -1;
        for (uint256 i = 0; i < dLogs.length; ++i) {
            if (dLogs[i].emitter != address(d.r) || dLogs[i].topics.length == 0) continue;
            if (dLogs[i].topics[0] == keccak256("ControllerTransferApplied(address)")) appliedAt = int256(i);
            if (dLogs[i].topics[0] == keccak256("Executed(bytes4,bytes32,bytes32)")) lastExecutedAt = int256(i);
        }
        require(appliedAt >= 0 && lastExecutedAt > appliedAt, "Applied before its Executed");

        // No raw-selector bypass post-retirement + full mediation proof.
        _osssPostRetirement(d);
    }

    /// @dev Split-out tail of test_OwnershipSelectorsShareState (stack
    /// relief): the ownership payload stays MEDIATED after retirement —
    /// never forwarded unmediated, Executed never fires for a rejected
    /// ownership payload, and D's commit lane remains OPEN (H3-R01 table):
    /// the failure originates at canonical C with C's own bytes, not at a
    /// router-lifecycle gate.
    function _osssPostRetirement(Fixture memory d) internal {
        uint256 commitsBefore = d.c.commitCalls();
        (bool rok, bytes memory rret) = _callFrom(
            address(d.dao),
            address(d.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("late"))
            )
        );
        require(!rok, "post-retirement mediated commit accepted while C rejects");
        require(_isError(rret, RouterControllerMock.MockNotAdmin.selector, ""), "no raw bypass post-retire: C rejects");
        require(d.c.commitCalls() == commitsBefore, "rejected mediated commit wrote nothing at C");
        require(d.r.pendingControllerAdmin() == address(0), "rejected mediated commit wrote no local nominee");
        rv.recordLogs();
        (bool rok2,) = _callFrom(
            address(d.dao),
            address(d.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("late2"))
            )
        );
        require(!rok2, "repeat rejection");
        require(
            _countTopic(rv.getRecordedLogs(), address(d.r), keccak256("Executed(bytes4,bytes32,bytes32)")) == 0,
            "rejected ownership payload never emits Executed (still mediated)"
        );
    }

    // ------------------------------------------------------------------
    // O12
    // ------------------------------------------------------------------

    function test_OwnershipPayloadCanonical() public {
        Fixture memory f = _seatedFixture();
        address succ = address(new RouterSuccessorMock());

        // canonical 36-byte commit and canonical 4-byte apply accepted
        (bool cok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, succ)
            )
        );
        require(cok && f.r.pendingControllerAdmin() == succ, "canonical commit accepted");
        (bool aok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(aok && f.c.admin() == succ, "canonical apply accepted");

        // unknown NONownership payload reaches C unchanged
        Fixture memory g = _seatedFixture();
        (bool mok,) = _callFrom(
            address(g.dao),
            address(g.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", address(0), uint256(0))
            )
        );
        require(mok && g.c.markCalls() == 1, "nonownership reaches C");

        // Negatives: short / trailing / dirty ownership encodings fail
        // canonical decode BEFORE any C call, state, or log effect.
        bytes4 commitSel = GaugeControllerAdmin.commit_transfer_ownership.selector;
        bytes4 applySel = GaugeControllerAdmin.apply_transfer_ownership.selector;
        bytes[] memory bad = new bytes[](5);
        bad[0] = abi.encodePacked(commitSel, bytes28(0)); // 32 bytes: short
        bad[1] = abi.encodePacked(commitSel, abi.encode(succ), bytes1(0x01)); // 37: trailing
        bad[2] = abi.encodePacked(commitSel, abi.encode(uint256(uint160(succ)) | (uint256(1) << 160))); // dirty
        bad[3] = abi.encodePacked(applySel, bytes1(0x00)); // 5 bytes: trailing
        bad[4] = abi.encodePacked(commitSel, bytes31(0)); // 35 bytes: short
        for (uint256 i = 0; i < bad.length; ++i) {
            Fixture memory h = _seatedFixture();
            uint256 commitsBefore = h.c.commitCalls();
            uint256 appliesBefore = h.c.applyCalls();
            rv.recordLogs();
            (bool ok, bytes memory ret) = _callFrom(
                address(h.dao), address(h.r), abi.encodeWithSelector(GaugeControllerAdmin.execute.selector, bad[i])
            );
            RV.Log[] memory logs = rv.getRecordedLogs();
            require(!ok, "OWNERSHIP_CANONICAL_DECODE accepted");
            require(
                _isError(ret, GaugeControllerAdmin.InvalidOwnershipCalldata.selector, ""),
                "OWNERSHIP_CANONICAL_DECODE wrong error"
            );
            require(
                h.c.commitCalls() == commitsBefore && h.c.applyCalls() == appliesBefore,
                "OWNERSHIP_CANONICAL_DECODE touched C"
            );
            require(
                h.r.pendingControllerAdmin() == address(0) && !h.r.retired(), "OWNERSHIP_CANONICAL_DECODE state leaked"
            );
            require(
                _countTopic(logs, address(h.r), keccak256("Executed(bytes4,bytes32,bytes32)")) == 0
                    && _countTopic(logs, address(h.r), keccak256("ControllerTransferCommitted(address)")) == 0,
                "OWNERSHIP_CANONICAL_DECODE log leaked"
            );
        }
    }

    // ------------------------------------------------------------------
    // O13
    // ------------------------------------------------------------------

    function test_CommitReplacementAndInvalidSuccessors() public {
        // D may nominate itself.
        Fixture memory f = _seatedFixture();
        vm.prank(address(f.dao));
        f.r.commit_transfer_ownership(address(f.dao));
        require(
            f.r.pendingControllerAdmin() == address(f.dao) && f.c.future_admin() == address(f.dao),
            "self nomination allowed"
        );

        // or a separately reviewed mock successor; recommit replaces pending
        // locally AND raw, with no premature authority change; adds still
        // work while pending.
        Fixture memory g = _seatedFixture();
        address x = address(new RouterSuccessorMock());
        address y = address(new RouterSuccessorMock());
        vm.prank(address(g.dao));
        g.r.commit_transfer_ownership(x);
        vm.prank(address(g.dao));
        g.r.commit_transfer_ownership(y);
        require(g.r.pendingControllerAdmin() == y, "COMMIT_REPLACES_PENDING local");
        require(g.c.future_admin() == y, "COMMIT_REPLACES_PENDING raw");
        require(g.c.admin() == address(g.r), "COMMIT_REPLACES_PENDING authority unmoved");
        require(g.c.commitCalls() == 3, "COMMIT_REPLACES_PENDING recommit is a real re-commit");
        vm.prank(address(g.dao));
        g.r.add_gauge(actor("g-pending"), int128(0), uint256(0));
        require(g.c.registered(actor("g-pending")), "adds work while pending");

        // Invalid successors.
        address[3] memory bad = [address(0), address(g.r), address(g.c)];
        for (uint256 i = 0; i < bad.length; ++i) {
            (bool ok, bytes memory ret) = _callFrom(
                address(g.dao),
                address(g.r),
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, bad[i])
            );
            require(
                !ok && _isError(ret, GaugeControllerAdmin.InvalidSuccessor.selector, abi.encode(bad[i])),
                "invalid successor rejected"
            );
        }
        require(g.r.pendingControllerAdmin() == y, "invalid nominations left pending intact");

        // Non-D nomination/apply rejected.
        (bool n1,) = _callFrom(
            actor("nope"),
            address(g.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("s"))
        );
        (bool n2,) = _callFrom(
            actor("nope"), address(g.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(!n1 && !n2, "non-D ownership accepted");

        // No successor acceptance fiction: no acceptance method exists.
        (bool acc,) = _call(address(g.r), abi.encodeWithSignature("acceptTransfer()"));
        (bool acc2,) = _call(address(g.r), abi.encodeWithSignature("accept()"));
        (bool acc3,) = _call(address(g.r), abi.encodeWithSignature("cancelTransfer()"));
        require(!acc && !acc2 && !acc3, "ownership acceptance surface exists");
    }

    // ------------------------------------------------------------------
    // O14
    // ------------------------------------------------------------------

    /// @notice HYBRID3 §8.3 rewrite of test_CommitApplyPostconditionsRollback.
    /// The SYNTHETIC missing-write postchecks are retired with the guards
    /// themselves (H3-R04: for this pinned deterministic C, commit writes
    /// future_admin and apply writes admin without an intervening mutating
    /// callback — the commit-side future_admin readback and the apply-side
    /// admin readback were redundant duplicate postchecks, and their
    /// lying-C mock modes modelled a dependency fault the fixed controller
    /// cannot produce; they were never claims of a live exploit). What this
    /// identity keeps is the load-bearing law: a fresh, MATCHED local
    /// nomination is required before apply; a valid replacement commit works;
    /// and every RAW commit/apply failure reverts the whole transaction —
    /// local state, C state and logs together.
    function test_H3_NominationAndRawFailureRollback() public {
        // Positive: ordinary commit succeeds — low-level ok asserted FIRST
        // at the named label, then C.future/local pending; apply control.
        Fixture memory f = _seatedFixture();
        address succ = address(new RouterSuccessorMock());
        (bool cok, bytes memory cret) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, succ)
        );
        require(cok, "COMMIT_RETURNS_SUCCESS");
        require(cret.length == 0, "COMMIT_RETURNS_SUCCESS empty return");
        require(f.c.future_admin() == succ && f.r.pendingControllerAdmin() == succ, "commit mirror state");
        (bool aok,) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(aok && f.c.admin() == succ && f.r.retired(), "apply success control");

        // routerfix5 (e) / review/ROUTERCONF2.md:233-240: every failure
        // subcase now compares COMPLETE pre/post snapshots — router grant
        // flags, pending/retired/lock word, controller ownership, counters
        // and membership/type/weight state (seeded with real committed
        // grants, adds, an add_type and both weight changes) — against the
        // ACTUAL fixture, and observes a SUCCESSFUL post-failure mutator
        // (reusable lock plus one exact committed AdderSet payload) after
        // EVERY rejection, not only after the first one. The committed-vs-
        // reverted log discipline of WITNESSES:10 (recorder trace logs are
        // never mistaken for committed logs) is demonstrated below with an
        // enclosing catch oracle.

        // Negative: C commit reverts — exact error, full pre/post equality,
        // lock reused by the helper's successful post-failure mutator.
        Fixture memory g = _seatedFixture();
        (bool rok, bytes memory rret) = _callFrom(
            address(g.dao),
            address(g.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("s1"))
        );
        require(rok, "baseline ok");
        require(rret.length == 0, "baseline empty");
        g.c.setCommitMode(1, address(0)); // revert
        _o14Seed(g);
        _o14NegFull(
            g,
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("s2")),
            abi.encodeWithSelector(RouterControllerMock.MockRejected.selector),
            "commit revert"
        );

        // Valid replacement: a second commit replaces the nominee locally AND
        // canonically, with no premature authority change (H3-R03: nominee
        // replacement uses another valid successor; there is no zero-commit
        // cancellation).
        Fixture memory h = _seatedFixture();
        address r1 = address(new RouterSuccessorMock());
        address r2 = address(new RouterSuccessorMock());
        vm.prank(address(h.dao));
        h.r.commit_transfer_ownership(r1);
        (bool cok2, bytes memory cret2) = _callFrom(
            address(h.dao),
            address(h.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, r2)
        );
        require(cok2 && cret2.length == 0, "replacement commit accepted");
        require(h.r.pendingControllerAdmin() == r2 && h.c.future_admin() == r2, "replacement commits fresh nominee");
        require(h.c.admin() == address(h.r) && !h.r.retired(), "replacement moves no authority early");
        // An invalid replacement must not erase the existing valid nominee.
        (bool bok, bytes memory bret) = _callFrom(
            address(h.dao),
            address(h.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, address(0))
        );
        require(
            !bok && _isError(bret, GaugeControllerAdmin.InvalidSuccessor.selector, abi.encode(address(0))),
            "zero nominee rejected"
        );
        require(
            h.r.pendingControllerAdmin() == r2 && h.c.future_admin() == r2,
            "invalid commit left the valid nominee intact"
        );

        // Negative: C apply reverts after a good commit — retirement and
        // nomination roll back together.
        Fixture memory i = _seatedFixture();
        address s4 = address(new RouterSuccessorMock());
        vm.prank(address(i.dao));
        i.r.commit_transfer_ownership(s4);
        i.c.setApplyMode(1, address(0));
        _o14Seed(i);
        _o14NegFull(
            i,
            abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector),
            abi.encodeWithSelector(RouterControllerMock.MockRejected.selector),
            "apply revert"
        );
        require(!i.r.retired() && i.r.pendingControllerAdmin() == s4, "apply rollback keeps nomination");
        require(i.c.admin() == address(i.r), "apply rollback keeps admin");

        // (The former "C lies on apply" cell exercised the RETIRED deterministic
        // apply-side admin postcheck; its expectation moved to the
        // whole-state rollback discipline of the apply-revert cell above.)

        // Negative: artificial local/raw pending mismatch (mock-only). This
        // is the RETAINED pre-apply equality: it binds the selected local
        // lifecycle, and the rejection is honestly attributed to R.
        Fixture memory k = _seatedFixture();
        address s6 = address(new RouterSuccessorMock());
        vm.prank(address(k.dao));
        k.r.commit_transfer_ownership(s6);
        k.c.forceFuture(actor("raw-diverged")); // C future diverges from local pending
        _o14Seed(k);
        _o14NegFull(
            k,
            abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector),
            abi.encodeWithSelector(GaugeControllerAdmin.PendingAdminMismatch.selector, s6, actor("raw-diverged")),
            "mismatch apply"
        );
        require(k.r.pendingControllerAdmin() == s6 && !k.r.retired(), "mismatch apply rolled back");

        _o14LogDiscipline();
    }

    /// @dev routerfix5 (e): the COMPLETE relevant-state snapshot per WITNESSES
    /// :10 — router grant flags (keyed), pending/retired/lock word, controller
    /// ownership, every mock counter, and C membership/type/weight state for
    /// the seeded gauges and type weights. Not a 3-field selection.
    struct O14Snap {
        address pending;
        bool retired;
        bytes32 lockWord;
        bool gAdder;
        bool gDao;
        bool gDeployer;
        bool gG1;
        bool gPost;
        bool gOutsider;
        address admin;
        address future;
        uint256 commitCalls;
        uint256 applyCalls;
        uint256 addAttempts;
        uint256 addCalls;
        uint256 markCalls;
        uint256 weightChangeCalls;
        uint256 typeWeightChangeCalls;
        int128 nGauges;
        int128 nTypes;
        bool regA;
        bool regB;
        int128 typeA;
        int128 typeB;
        uint256 weightA;
        uint256 weightB;
        uint256 tw0;
        uint256 tw1;
        uint256 tw2;
        address lastAddSender;
        address lastMarkTarget;
    }

    function _o14Snap(Fixture memory f) internal view returns (O14Snap memory s) {
        address ga = actor("o14-gauge-a");
        address gb = actor("o14-gauge-b");
        s.pending = f.r.pendingControllerAdmin();
        s.retired = f.r.retired();
        s.lockWord = rv.load(address(f.r), bytes32(uint256(2)));
        s.gAdder = f.r.isAdder(address(f.adder));
        s.gDao = f.r.isAdder(address(f.dao));
        s.gDeployer = f.r.isAdder(address(this));
        s.gG1 = f.r.isAdder(actor("o14-g1"));
        s.gPost = f.r.isAdder(actor("o14-post"));
        s.gOutsider = f.r.isAdder(actor("outsider"));
        s.admin = f.c.admin();
        s.future = f.c.future_admin();
        s.commitCalls = f.c.commitCalls();
        s.applyCalls = f.c.applyCalls();
        s.addAttempts = f.c.addAttempts();
        s.addCalls = f.c.addCalls();
        s.markCalls = f.c.markCalls();
        s.weightChangeCalls = f.c.weightChangeCalls();
        s.typeWeightChangeCalls = f.c.typeWeightChangeCalls();
        s.nGauges = f.c.n_gauges();
        s.nTypes = f.c.n_gauge_types();
        s.regA = f.c.registered(ga);
        s.regB = f.c.registered(gb);
        if (s.regA) {
            s.typeA = f.c.gauge_types(ga);
            s.weightA = f.c.get_gauge_weight(ga);
        } else {
            s.typeA = int128(999); // absence sentinel: never a fabricated read
        }
        if (s.regB) {
            s.typeB = f.c.gauge_types(gb);
            s.weightB = f.c.get_gauge_weight(gb);
        } else {
            s.typeB = int128(999);
        }
        s.tw0 = f.c.type_weight(0);
        s.tw1 = f.c.type_weight(1);
        s.tw2 = f.c.type_weight(2);
        s.lastAddSender = f.c.lastAddSender();
        s.lastMarkTarget = f.c.lastMarkTarget();
    }

    function _assertO14Eq(O14Snap memory a, O14Snap memory b, string memory label) internal pure {
        require(keccak256(abi.encode(a)) == keccak256(abi.encode(b)), label);
    }

    /// @dev routerfix5 (e): make the snapshot non-vacuous on the actual
    /// fixture — two keyed grants, one D add and one granted-adder add with
    /// distinct member/type/weight, a router-executed add_type and both
    /// weight mutators. All of this is committed STATE that the failure
    /// comparisons below must preserve byte-for-byte.
    function _o14Seed(Fixture memory f) internal {
        _grant(f, address(f.adder), true);
        _grant(f, actor("o14-g1"), true);
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("o14-gauge-a"), int128(1), uint256(101));
        vm.prank(address(f.adder));
        f.adder.addViaRouter(actor("o14-gauge-b"), int128(0), uint256(202));
        (bool e1,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("add_type(string,uint256)", "o14-t", uint256(303))
            )
        );
        require(e1, "seed add_type");
        (bool e2,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("change_gauge_weight(address,uint256)", actor("o14-gauge-a"), uint256(404))
            )
        );
        require(e2, "seed change_gauge_weight");
        (bool e3,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("change_type_weight(int128,uint256)", int128(1), uint256(505))
            )
        );
        require(e3, "seed change_type_weight");
        require(f.c.get_gauge_weight(actor("o14-gauge-a")) == 404 && f.c.type_weight(1) == 505, "seed state live");
    }

    /// @dev routerfix5 (e): one failure subcase with the COMPLETE rollback
    /// oracle — full-state equality, an explicit zero log-delta across ALL
    /// emitters (not a 3-signature filter), and a SUCCESSFUL post-failure
    /// mutator whose single committed log is compared as a full payload,
    /// proving both lock reuse after this rejection and a live recorder.
    function _o14NegFull(Fixture memory fx, bytes memory call, bytes memory wantErr, string memory tag) internal {
        O14Snap memory pre = _o14Snap(fx);
        require(!fx.r.isAdder(actor("o14-post")), "post key unused pre-window");
        rv.recordLogs();
        (bool ok, bytes memory ret) = _callFrom(address(fx.dao), address(fx.r), call);
        require(!ok, string.concat(tag, " rejected call accepted"));
        _revertMatches(ret, wantErr, string.concat(tag, " exact error"));
        require(rv.getRecordedLogs().length == 0, string.concat(tag, " zero log delta from any emitter"));
        _assertO14Eq(pre, _o14Snap(fx), string.concat(tag, " full-state equality"));
        // HYBRID3 H3-R05: the router-local lock is retired (its only external
        // execution target is the immutable nonproxy canonical C); the slot-2
        // word is unassigned and stays zero. What stays load-bearing: an
        // actual SUCCESSFUL post-failure mutator commits normally afterwards.
        require(rv.load(address(fx.r), bytes32(uint256(2))) == bytes32(0), string.concat(tag, " slot 2 unassigned"));
        rv.recordLogs();
        _grant(fx, actor("o14-post"), true);
        require(fx.r.isAdder(actor("o14-post")), string.concat(tag, " post-failure mutator committed"));
        RV.Log[] memory win = rv.getRecordedLogs();
        require(win.length == 1, string.concat(tag, " post-failure window exactly one log"));
        bytes32[] memory aT = new bytes32[](2);
        aT[0] = keccak256("AdderSet(address,bool)");
        aT[1] = bytes32(uint256(uint160(actor("o14-post"))));
        require(
            _countExactLogUnit(win, address(fx.r), aT, abi.encode(true)) == 1,
            string.concat(tag, " post-failure AdderSet full payload")
        );
    }

    /// @dev routerfix5 (e) / WITNESSES:10 final clause: recorder-captured
    /// REVERTED trace logs are demonstrated distinct from COMMITTED logs.
    /// A C hook emits inside the add frame then bubbles an empty revert:
    /// the recorder still shows those trace entries, yet the full-state
    /// comparison proves nothing committed (EVM rollback includes logs).
    /// The enclosing catch (low-level !ok) plus the cleared-hook batch —
    /// the same add succeeding — form the committed-receipt oracle pair.
    function _o14LogDiscipline() internal {
        Fixture memory m = _seatedFixture();
        _o14Seed(m);
        O14TraceEmitter em = new O14TraceEmitter();
        address hooked = actor("o14-hooked");
        bytes memory addCall =
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, hooked, int128(0), uint256(13));
        m.c.setHook(address(em), abi.encodeWithSignature("emitThenRevertEmpty()"), false, 1);
        O14Snap memory mPre = _o14Snap(m);
        rv.recordLogs();
        (bool tok, bytes memory tret) = _callFrom(address(m.dao), address(m.r), addCall);
        require(!tok && tret.length == 0, "trace probe bubbles hook revert");
        RV.Log[] memory trace = rv.getRecordedLogs();
        bytes32[] memory nT = new bytes32[](1);
        nT[0] = keccak256("NewGauge(address,int128,uint256)");
        require(
            _countExactLogUnit(trace, address(m.c), nT, abi.encode(hooked, int128(0), uint256(13))) == 1,
            "trace window shows the rolled-back NewGauge"
        );
        bytes32[] memory pT = new bytes32[](1);
        pT[0] = keccak256("Probe(uint256)");
        require(
            _countExactLogUnit(trace, address(em), pT, abi.encode(uint256(7))) == 1, "trace window shows the hook Probe"
        );
        bytes32[] memory gT = new bytes32[](3);
        gT[0] = keccak256("GaugeAdded(address,address,int128,uint256)");
        gT[1] = bytes32(uint256(uint160(address(m.dao))));
        gT[2] = bytes32(uint256(uint160(hooked)));
        require(
            _countExactLogUnit(trace, address(m.r), gT, abi.encode(int128(0), uint256(13))) == 0,
            "reverted add never reached the R emit"
        );
        // Nothing committed despite trace presence: the receipt oracle is
        // the enclosing low-level failure + full-state equality.
        _assertO14Eq(mPre, _o14Snap(m), "reverted trace logs are not committed logs");
        require(!m.c.registered(hooked), "hooked add rolled back");

        // Batch pair: with the hook cleared, the identical add COMMITS — the
        // same inner payloads appear while the state actually advances and
        // no hook trace log exists in the committed window.
        m.c.setHook(address(0), "", false, 0);
        rv.recordLogs();
        (bool ook,) = _callFrom(address(m.dao), address(m.r), addCall);
        require(ook, "cleared-hook add commits");
        RV.Log[] memory committed = rv.getRecordedLogs();
        require(
            _countExactLogUnit(committed, address(m.c), nT, abi.encode(hooked, int128(0), uint256(13))) == 1,
            "committed NewGauge full payload"
        );
        require(
            _countExactLogUnit(committed, address(m.r), gT, abi.encode(int128(0), uint256(13))) == 1,
            "committed GaugeAdded full payload"
        );
        require(
            _countExactLogUnit(committed, address(em), pT, abi.encode(uint256(7))) == 0,
            "committed window contains no hook trace"
        );
        require(m.c.registered(hooked), "committed add advanced state");
        require(m.c.get_gauge_weight(hooked) == 13, "committed add exact weight");
    }

    // ------------------------------------------------------------------
    // O15
    // ------------------------------------------------------------------

    function test_HandbackToDaoRestoresDirectAdministration() public {
        Fixture memory f = _seatedFixture();
        _grant(f, actor("lane"), true);
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("g-stay"), int128(0), uint256(7));

        // While R is incumbent, raw D calls to C fail at C's own admin check.
        (bool rawOk, bytes memory rawRet) = _callFrom(
            address(f.dao),
            address(f.c),
            abi.encodeWithSignature("add_gauge(address,int128,uint256)", actor("g-early"), int128(0), uint256(0))
        );
        require(
            !rawOk && _isError(rawRet, RouterControllerMock.MockNotAdmin.selector, ""),
            "raw D call must fail while R incumbent"
        );

        // D directs R commit/apply to D.
        _handback(f, address(f.dao));
        require(f.c.admin() == address(f.dao), "HANDBACK_DIRECT_D_RESTORED admin");
        require(f.r.retired() && f.r.pendingControllerAdmin() == address(0), "HANDBACK_DIRECT_D_RESTORED retired");

        // Direct D add/type/weight succeeds again; existing membership stays.
        vm.prank(address(f.dao));
        f.c.add_gauge(actor("g-direct"), int128(1), uint256(5));
        require(f.c.gauge_types(actor("g-direct")) == 1, "HANDBACK_DIRECT_D_RESTORED direct add");
        vm.prank(address(f.dao));
        f.c.add_type("restored");
        vm.prank(address(f.dao));
        f.c.change_gauge_weight(actor("g-stay"), uint256(9));
        require(f.c.get_gauge_weight(actor("g-stay")) == 9, "HANDBACK_DIRECT_D_RESTORED direct weight");
        require(f.c.gauge_types(actor("g-stay")) == 0, "HANDBACK_DIRECT_D_RESTORED membership kept");

        _o15Table(f);
    }

    /// @dev Split-out §4 table matrix for O15 (stack relief).
    function _o15Table(Fixture memory f) private {
        // HYBRID3 §4 state/caller table rows.
        // "every router mutation permanently disabled" law:
        // grant(true) closed by Retired; revoke cleanup open; D's execute/
        // commit/apply/add lanes OPEN (displaced rejections come from C's
        // own checks; the apply-without-commit failure is R-local).
        (bool o1, bytes memory e1) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("z"), true)
        );
        require(!o1 && _isError(e1, GaugeControllerAdmin.Retired.selector, ""), "TABLE positive grant closed");
        (bool o6, bytes memory e6) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("lane"), false)
        );
        require(o6, "TABLE revoke cleanup allowed");
        e6;
        (bool o2, bytes memory eret) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", address(0), uint256(99))
            )
        );
        require(o2 && f.c.markCalls() == 1, "TABLE execute non-ownership forwards to public C");
        eret;
        (bool o3, bytes memory e3) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("z2"))
        );
        require(
            !o3 && _isError(e3, RouterControllerMock.MockNotAdmin.selector, ""),
            "TABLE commit forwarded; C rejects displacement"
        );
        (bool o4, bytes memory e4) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(
            !o4 && _isError(e4, GaugeControllerAdmin.NoPendingTransfer.selector, ""), "TABLE apply needs fresh commit"
        );
        (bool o5, bytes memory e5) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-late"), int128(0), uint256(0))
        );
        require(
            !o5 && _isError(e5, RouterControllerMock.MockNotAdmin.selector, ""),
            "TABLE D add lane open; C rejects displacement"
        );
        require(!f.c.registered(actor("g-late")), "rejections caused no C effects");
    }

    // ------------------------------------------------------------------
    // O16
    // ------------------------------------------------------------------

    /// @notice HYBRID3 §8.3 rewrite of test_SuccessorAndPermanentRetirement:
    /// retirement means DELEGATED-ADMISSION CLOSURE, never DAO muteness.
    /// Binds the §4 state/caller table on a retired router: canonical reads
    /// public; positive grants Retired forever; revoke stays open (cleanup,
    /// no C call); a granted non-D adder stays Retired even with its stored
    /// flag true and (via the hostile-mock reseat, a NEGATIVE control for
    /// the table row only) even at C.admin()==R — the positive reseating
    /// proof is the separate genuine-two-step identity
    /// test_H3_RetiredRouterCanonicalReseatAndOnwardHandback; D's add/
    /// execute/commit/apply lanes remain OPEN, with any displaced rejection
    /// originating at canonical C's own checks; no revival API exists.
    function test_H3_RetiredDelegationKeepsDaoHandback() public {
        Fixture memory f = _seatedFixture();
        _grant(f, address(f.adder), true);
        RouterSuccessorMock s = new RouterSuccessorMock();
        _handback(f, address(s));

        require(f.c.admin() == address(s), "successor receives C.admin");
        require(f.r.pendingControllerAdmin() == address(0), "pending cleared");
        require(f.r.retired(), "retirement latched");
        assertTrue(f.r.isAdder(address(f.adder)), "stored flag is history, not capability");

        // Delegated closure at the displaced position and lifecycle gates.
        _o16DelegatedClosure(f);
        // DAO reachability matrix (helper keeps the stack shallow).
        _o16DaoLanes(f);

        // no revival setter anywhere on R
        (bool rv1,) = _call(address(f.r), abi.encodeWithSignature("unretire()"));
        (bool rv2,) = _call(address(f.r), abi.encodeWithSignature("setRetired(bool)", false));
        (bool rv3,) = _call(address(f.r), abi.encodeWithSignature("revive()"));
        require(!rv1 && !rv2 && !rv3, "revival setter callable");
    }

    /// @dev O16 half 1: at the hostile-mock canonical reseat (NEGATIVE
    /// control for the table row; forceAdmin is never a positive reseating
    /// proof), the stale delegated grant stays closed while D's own add
    /// lane is OPEN and ACCEPTED by C at its own admin position.
    function _o16DelegatedClosure(Fixture memory f) private {
        f.c.forceAdmin(address(f.r));
        require(f.c.admin() == address(f.r), "mock reseat done");
        (bool mro, bytes memory mrret) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-reseat"), int128(1), uint256(21))
        );
        require(mro && mrret.length == 0, "RETIRED_RESEAT_D_ADD_OPEN");
        require(
            f.c.registered(actor("g-reseat")) && f.c.get_gauge_weight(actor("g-reseat")) == 21,
            "D add forwarded exactly at the reseat (never mute to D)"
        );
        (bool ao, bytes memory aret) = _callFrom(
            address(f.adder),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-post"), int128(0), uint256(0))
        );
        require(
            !ao && _isError(aret, GaugeControllerAdmin.Retired.selector, ""),
            "RETIRED_RESEAT_ADD_REJECT: stale flag is not capability, even at C.admin==R"
        );
        require(!f.c.registered(actor("g-post")), "RETIRED_RESEAT_ADD_REJECT no C effect");
    }

    /// @dev O16 half 2: positive grants closed forever, revoke cleanup
    /// open, D's execute lane forwards, and the typed commit/apply state
    /// machine completes a second onward handback from retirement.
    function _o16DaoLanes(Fixture memory f) private {
        (bool q1, bytes memory qe1) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("q"), true)
        );
        require(!q1 && _isError(qe1, GaugeControllerAdmin.Retired.selector, ""), "no reactivation via positive grant");
        (bool q0,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, address(f.adder), false)
        );
        require(q0 && !f.r.isAdder(address(f.adder)), "revoke cleanup allowed post-retirement");
        (bool q2,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.execute.selector, abi.encodeWithSignature("n_gauge_types()"))
        );
        require(q2, "DAO execute lane open");
        address s2 = address(new RouterSuccessorMock());
        (bool q3, bytes memory qe3) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, s2)
        );
        require(q3 && f.r.pendingControllerAdmin() == s2 && f.c.future_admin() == s2, "typed commit lane open");
        qe3;
        (bool q4, bytes memory qe4) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(q4 && f.c.admin() == s2, "onward handback completes from retirement");
        qe4;
        // views survive
        (bool vOk,) = _static(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.n_gauge_types.selector));
        require(vOk, "views survive retirement");
    }

    // ------------------------------------------------------------------
    // O17
    // ------------------------------------------------------------------

    // HYBRID3 §8.2: test_SharedLockRejectsAuthorizedReentry is RETIRED by
    // binding disposition — the router reentrancy lock and the
    // noncanonical-controller callback fault domain it guarded are removed
    // (H3-R05); its authorized-callback witness is a synthetic cell for a
    // callback the admitted immutable nonproxy dependency cannot make. The
    // CORE reentrancy witnesses are retained in the settlement suite.
    // Slot 2 of the router is now unassigned storage (witnessed via the
    // full-state snapshots of test_H3_NominationAndRawFailureRollback).

    // ------------------------------------------------------------------
    // O18
    // ------------------------------------------------------------------

    function test_NonpayableAndUnsolicitedDonations() public {
        Fixture memory f = _seatedFixture();
        rv.deal(address(this), 10 ether); // value probes need sender ETH

        // Force ETH and an ERC20 balance onto R without its consent.
        rv.deal(address(f.r), 2 ether);
        DonationToken tok = new DonationToken();
        tok.mint(address(f.r), 500);
        require(tok.balanceOf(address(f.r)) == 500, "unsolicited token parked");

        // Authorized operations still work; zero outgoing value; balances
        // stay stranded (no balance-gated behavior).
        _grant(f, actor("post-donation"), true);
        assertTrue(f.r.isAdder(actor("post-donation")), "grant works with donations parked");
        (bool eok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", address(0), uint256(0))
            )
        );
        require(eok, "execute works with donations parked");
        require(address(f.r).balance == 2 ether, "FUNDS_NO_INTENDED_CUSTODY ETH stranded");
        require(tok.balanceOf(address(f.r)) == 500, "FUNDS_NO_INTENDED_CUSTODY token stranded");
        require(address(f.c).balance == 0, "no value forwarded to C");

        _valueSurfaceLanes(f);

        // No custody API of any kind.
        (bool s1,) = _callFrom(address(f.dao), address(f.r), abi.encodeWithSignature("sweep(address)", address(0)));
        (bool s2,) = _callFrom(address(f.dao), address(f.r), abi.encodeWithSignature("withdraw(uint256)", 1));
        (bool s3,) =
            _callFrom(address(f.dao), address(f.r), abi.encodeWithSignature("transfer(address,uint256)", address(0), 1));
        (bool s4,) =
            _callFrom(address(f.dao), address(f.r), abi.encodeWithSignature("approve(address,uint256)", address(0), 1));
        (bool s5,) = _callFrom(address(f.dao), address(f.r), abi.encodeWithSignature("rescueETH()"));
        require(!s1 && !s2 && !s3 && !s4 && !s5, "FUNDS_NO_INTENDED_CUSTODY custody surface");

        // Donations did not create authority: a non-D caller still cannot.
        (bool nx,) = _call(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("x"), true));
        require(!nx, "donation bought authority");
    }

    /// @dev CONF-03(a): the complete claimed external surface under value.
    /// Each lane runs its same-caller authorized zero-value control first
    /// (privileged positive controls prevent authorization masking), then
    /// the 1-wei probe must die at the compiler's empty callvalue check.
    /// Split per lane family to keep the frozen stack (no viaIR) shallow.
    function _valueSurfaceLanes(Fixture memory f) internal {
        _valueMutatorLanes(f);
        _valueReadLanes(f);
        _valueApplyLane(f);
        _valueDispatchLanes(address(f.dao), f.r);
        _valueConstructorProbe(address(f.c), address(f.dao));
    }

    function _valueMutatorLanes(Fixture memory f) internal {
        address dCaller = address(f.dao);
        address adderG = actor("value-granted-adder");
        _grant(f, adderG, true);
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("v-grant"), true),
            abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("v-grant2"), true),
            "grant"
        );
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", address(0), uint256(0))
            ),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", address(0), uint256(1))
            ),
            "execute"
        );
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("v-succ")),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("v-succ2")),
            "commit"
        );
        _valueLanePrivileged(
            adderG,
            f.r,
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-v1"), int128(0), uint256(0)),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-v2"), int128(0), uint256(0)),
            "add_gauge granted adder"
        );
    }

    function _valueReadLanes(Fixture memory f) internal {
        address dCaller = address(f.dao);
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSignature("controller()"),
            abi.encodeWithSignature("controller()"),
            "controller view"
        );
        _valueLanePrivileged(
            dCaller, f.r, abi.encodeWithSignature("dao()"), abi.encodeWithSignature("dao()"), "dao view"
        );
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSignature("isAdder(address)", actor("value-granted-adder")),
            abi.encodeWithSignature("isAdder(address)", actor("value-granted-adder")),
            "isAdder view"
        );
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSignature("pendingControllerAdmin()"),
            abi.encodeWithSignature("pendingControllerAdmin()"),
            "pendingControllerAdmin view"
        );
        _valueLanePrivileged(
            dCaller, f.r, abi.encodeWithSignature("retired()"), abi.encodeWithSignature("retired()"), "retired view"
        );
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSignature("gauge_types(address)", actor("g-v1")),
            abi.encodeWithSignature("gauge_types(address)", actor("g-v1")),
            "gauge_types view"
        );
        _valueLanePrivileged(
            dCaller,
            f.r,
            abi.encodeWithSignature("n_gauge_types()"),
            abi.encodeWithSignature("n_gauge_types()"),
            "n_gauge_types view"
        );
    }

    function _valueApplyLane(Fixture memory f) internal {
        Fixture memory fa = _seatedFixture();
        vm.prank(address(fa.dao));
        fa.r.commit_transfer_ownership(actor("v-apply-succ"));
        // CONF-03 residual (review/ROUTERCONF2.md:160-173): fund the ACTUAL
        // value-debited caller in this fresh fixture. Without funding, the
        // EVM debits the 1 wei from fa.dao first and the purported callvalue
        // oracle was satisfied by OutOfFunds before the router frame; with
        // solvency, the only possible empty-data rejection is native
        // execution reaching R's own nonpayable arm.
        rv.deal(address(fa.dao), 2);
        require(address(fa.dao).balance >= 1, "apply value probe caller is solvent");
        (bool avOk, bytes memory avRet) = _callValueFrom(
            address(fa.dao),
            address(fa.r),
            abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector),
            1
        );
        require(!avOk && avRet.length == 0, "FUNDS_NO_INTENDED_CUSTODY apply value lane");
        require(!fa.r.retired(), "apply value probe did not apply");
        (bool a0Ok,) = _callValueFrom(
            address(fa.dao),
            address(fa.r),
            abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector),
            0
        );
        require(a0Ok && fa.r.retired(), "FUNDS_NO_INTENDED_CUSTODY apply control");
        f;
    }

    function _valueDispatchLanes(address dCaller, GaugeControllerAdmin r) internal {
        (bool rc0, bytes memory rc0Ret) = _callValueFrom(dCaller, address(r), "", 0);
        require(!rc0 && rc0Ret.length == 0, "no valueless fallback path");
        (bool rcV, bytes memory rcVRet) = _callValueFrom(dCaller, address(r), "", 1);
        require(!rcV && rcVRet.length == 0, "FUNDS_NO_INTENDED_CUSTODY receive accepted value");
        (bool ukV, bytes memory ukRet) = _callValueFrom(dCaller, address(r), hex"deadbeef", 1);
        require(!ukV && ukRet.length == 0, "FUNDS_NO_INTENDED_CUSTODY unknown selector accepted value");
    }

    function _valueConstructorProbe(address c, address d) internal {
        (bool ctorZero, bytes memory ctorZeroReason, address ctorZeroLauncher) = _createWithValue(c, d, 0);
        require(ctorZero && ctorZeroReason.length == 0, "FUNDS_NO_INTENDED_CUSTODY deployable funded-launcher control");
        (bool ctorVal, bytes memory ctorValReason, address ctorValLauncher) = _createWithValue(c, d, 1);
        require(!ctorVal, "FUNDS_NO_INTENDED_CUSTODY payable constructor");
        require(ctorValReason.length == 0, "FUNDS_NO_INTENDED_CUSTODY constructor rejection is the callvalue check");
        require(
            address(ctorValLauncher).balance == 1 && address(ctorZeroLauncher).balance == 0,
            "constructor launcher funding"
        );
    }

    /// @dev CONF-03(a) privileged value lane: the same caller first runs an
    /// otherwise-successful authorized zero-value control, then the same
    /// shape with 1 wei must revert with the compiler's empty callvalue-check
    /// data. Sharing the caller means no earlier authorization failure can
    /// mask a missing nonpayable arm.
    function _valueLanePrivileged(
        address caller,
        GaugeControllerAdmin r,
        bytes memory controlData,
        bytes memory probeData,
        string memory label
    ) internal {
        rv.deal(caller, 2);
        (bool ok0,) = _callValueFrom(caller, address(r), controlData, 0);
        require(ok0, string.concat("FUNDS_NO_INTENDED_CUSTODY authorized control ", label));
        (bool okV, bytes memory retV) = _callValueFrom(caller, address(r), probeData, 1);
        require(!okV, string.concat("FUNDS_NO_INTENDED_CUSTODY value accepted ", label));
        require(retV.length == 0, string.concat("FUNDS_NO_INTENDED_CUSTODY callvalue-check cause ", label));
    }

    // ------------------------------------------------------------------
    // O19
    // ------------------------------------------------------------------

    /// @notice HYBRID3 §8.3 rewrite of test_UnseatedAndDisplacedController
    /// Rejects: the ROUTER-LOCAL incumbency precheck is retired (H3-R04).
    /// Canonical C already gates its own admin mutators, so unseated and
    /// displaced forwards now reach C and revert with C's OWN bytes
    /// (MockNotAdmin), never a router-local NotControllerAdmin. A pre-seat
    /// or displaced D call to a PUBLIC C function can SUCCEED — neither
    /// unseatedness nor retirement is a general ban on D invoking public
    /// controller operations. Pre-apply without a fresh LOCAL nomination
    /// still fails earlier, at R, and is attributed honestly as NoPending
    /// Transfer. Grants stay local; there are no fee/state effects from any
    /// rejected forward.
    function test_H3_ControllerEnforcesIncumbency() public {
        // Reads and pre-seat grants work (local state, no incumbency needed).
        Fixture memory f = _freshFixture();
        _grant(f, actor("pre-seat"), true);
        assertTrue(f.r.isAdder(actor("pre-seat")), "INCUMBENT pre-seat grant");
        (bool vOk,) = _static(address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.n_gauge_types.selector));
        require(vOk, "INCUMBENT pre-seat read");

        // Unseated (C.admin == D, R not admin): add and commit are forwarded
        // and rejected BY C with C's own revert bytes.
        _cRejectsAdminMutators(f, "unseated");
        require(
            f.c.addAttempts() == 0 && f.c.commitCalls() == 0 && f.c.applyCalls() == 0,
            "INCUMBENT rejected forwards created no C effects"
        );
        require(!f.c.registered(actor("g-un")), "no membership from a rejected forward");
        // PUBLIC C operations remain available to a D-driven forward even
        // while R is unseated (mark takes no admin gate).
        (bool mok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("mark(address,uint256)", actor("m"), uint256(7))
            )
        );
        require(mok && f.c.markCalls() == 1, "INCUMBENT public C call succeeds unseated");
        // Pre-apply without a fresh local nomination fails EARLIER, at R.
        (bool aok, bytes memory aret) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(
            !aok && _isError(aret, GaugeControllerAdmin.NoPendingTransfer.selector, ""),
            "INCUMBENT local precheck applies early"
        );

        // Correctly seated: add/execute/ownership all work.
        _seatRaw(f);
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("g-seated"), int128(0), uint256(4));
        assertTrue(f.c.registered(actor("g-seated")), "seated add works");

        // Displaced incumbent (hostile mock only): same C-side rejection.
        address displaced = actor("new-admin");
        f.c.forceAdmin(displaced);
        _cRejectsAdminMutators(f, "displaced");
        // ...and a granted non-D adder is closed by retirement only, never
        // by an incumbency precheck: unretired + displaced, its add reaches
        // C and dies there with C's bytes.
        _grant(f, address(f.adder), true);
        (bool go, bytes memory gret) = _callFrom(
            address(f.adder),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-disp"), int128(0), uint256(0))
        );
        require(
            !go && _isError(gret, RouterControllerMock.MockNotAdmin.selector, ""),
            "granted add forwarded; C rejects displacement"
        );
        require(!f.c.registered(actor("g-disp")), "displaced forward no C effect");
    }

    /// @dev add and commit must be FORWARDED and rejected by C itself with
    /// C's exact MockNotAdmin bytes — no router-local NotControllerAdmin and
    /// no pre-read of C.admin by R (the selector is not even callable any
    /// more: R's canonical read interface has no admin() member).
    function _cRejectsAdminMutators(Fixture memory f, string memory tag) internal {
        (bool a1, bytes memory d1) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-un"), int128(0), uint256(0))
        );
        require(!a1 && _isError(d1, RouterControllerMock.MockNotAdmin.selector, ""), tag);
        (bool a3, bytes memory d3) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, actor("s"))
        );
        require(!a3 && _isError(d3, RouterControllerMock.MockNotAdmin.selector, ""), tag);
        require(f.r.pendingControllerAdmin() == address(0), "rejected commit wrote no local nominee");
    }

    // ------------------------------------------------------------------
    // O20
    // ------------------------------------------------------------------

    function test_RevocationLeavesMembershipAndDaoRoute() public {
        Fixture memory f = _seatedFixture();
        address a1 = address(f.adder);
        address a2 = address(new RouterSuccessorMock()); // second disposable adder holder
        _grant(f, a1, true);
        vm.prank(a1);
        f.adder.addViaRouter(actor("g-keep1"), int128(0), uint256(21));
        // add g-keep2 via an EOA-actor that we grant (raw add through shim2
        // is unnecessary: reuse dao shim lane by granting and calling)
        _grant(f, a2, true);
        (bool s2,) = _callFrom(
            a2,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-keep2"), int128(1), uint256(22))
        );
        require(s2, "second adder add");

        uint256 nBefore = uint256(int256(f.c.n_gauges()));
        uint256 w1 = f.c.get_gauge_weight(actor("g-keep1"));
        uint256 w2 = f.c.get_gauge_weight(actor("g-keep2"));

        // Revoke both. CONF-03(b): each negative INVOKES R FROM the revoked
        // holder (the prior version called the holder contracts themselves,
        // which died at shim dispatch and never reached R's NotAdder gate),
        // and asserts the exact NotAdder(actor) with no C frame or effect.
        // The granted controls above and the regrant control below stay.
        _grant(f, a1, false);
        _grant(f, a2, false);
        uint256 attemptsAtRevoke = f.c.addAttempts();
        (bool r1ok, bytes memory r1ret) = _callFrom(
            a1,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-no1"), int128(0), uint256(0))
        );
        require(!r1ok, "REVOCATION_PRESERVES_MEMBERSHIP revoked adder added");
        require(
            _isError(r1ret, GaugeControllerAdmin.NotAdder.selector, abi.encode(a1)),
            "REVOCATION_PRESERVES_MEMBERSHIP revoked a1 exact NotAdder(a1)"
        );
        (bool r2ok, bytes memory r2ret) = _callFrom(
            a2,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-no2"), int128(0), uint256(0))
        );
        require(!r2ok, "REVOCATION_PRESERVES_MEMBERSHIP second revoked adder added");
        require(
            _isError(r2ret, GaugeControllerAdmin.NotAdder.selector, abi.encode(a2)),
            "REVOCATION_PRESERVES_MEMBERSHIP revoked a2 exact NotAdder(a2)"
        );
        require(f.c.addAttempts() == attemptsAtRevoke, "REVOCATION_PRESERVES_MEMBERSHIP revoked adds never reached C");
        require(
            !f.c.registered(actor("g-no1")) && !f.c.registered(actor("g-no2")),
            "REVOCATION_PRESERVES_MEMBERSHIP revoked adds no C state"
        );

        // Membership, count and weights are untouched by revocation.
        require(uint256(int256(f.c.n_gauges())) == nBefore, "REVOCATION_PRESERVES_MEMBERSHIP count");
        require(
            f.c.get_gauge_weight(actor("g-keep1")) == w1 && f.c.get_gauge_weight(actor("g-keep2")) == w2,
            "REVOCATION_PRESERVES_MEMBERSHIP weights"
        );
        require(f.c.gauge_types(actor("g-keep1")) == 0, "REVOCATION_PRESERVES_MEMBERSHIP type");
        // Changing a grant never grants admin authority: revocation did not
        // alter C's admin at all.
        require(f.c.admin() == address(f.r), "REVOCATION_PRESERVES_MEMBERSHIP admin unmoved");

        // D's independent add/admin still succeeds.
        vm.prank(address(f.dao));
        f.r.add_gauge(actor("g-dao"), int128(1), uint256(5));
        require(f.c.get_gauge_weight(actor("g-dao")) == 5, "REVOCATION_PRESERVES_MEMBERSHIP dao route");
        (bool eok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("change_gauge_weight(address,uint256)", actor("g-dao"), uint256(6))
            )
        );
        require(eok && f.c.get_gauge_weight(actor("g-dao")) == 6, "dao admin route");

        // Regrant restores delegated adds on a fresh gauge.
        _grant(f, a1, true);
        vm.prank(a1);
        f.adder.addViaRouter(actor("g-restored"), int128(0), uint256(8));
        require(f.c.get_gauge_weight(actor("g-restored")) == 8, "REVOCATION_PRESERVES_MEMBERSHIP regrant");
    }

    // ------------------------------------------------------------------
    // HYBRID3 births (§8.4)
    // ------------------------------------------------------------------

    /// @dev Genuine canonical reseating: the DAO executor D re-installs R as
    /// C admin through C's OWN two-step ownership state machine (D is the
    /// incumbent at that moment and calls C directly). forceAdmin/storage
    /// writes are NEVER an acceptable positive reseating proof (H3-R02).
    function _reseatCanonical(Fixture memory f) internal {
        require(f.c.admin() == address(f.dao), "reseat requires D incumbent");
        vm.startPrank(address(f.dao));
        f.c.commit_transfer_ownership(address(f.r));
        f.c.apply_transfer_ownership();
        vm.stopPrank();
        require(f.c.admin() == address(f.r), "canonical two-step reseat completed");
    }

    /// @notice H3 §8.4 birth: canonical two-step reseat after a completed
    /// router-mediated handback — with NO forced admin. Old adders and every
    /// stale positive grant stay blocked forever (even though their stored
    /// flags remain true and C.admin()==R again), while D's add/type/weight
    /// administration and a SECOND onward handback succeed: this router is
    /// never mute to its immutable D while canonical C admin (H3-R01/R02).
    function test_H3_RetiredRouterCanonicalReseatAndOnwardHandback() public {
        Fixture memory f = _seatedFixture(); // genuine D→C two-step seating
        _grant(f, address(f.adder), true);
        address eoaGranted = actor("eoa-granted");
        _grant(f, eoaGranted, true);
        // Pre-retirement delegations work.
        (bool preAdd,) = _callFrom(
            eoaGranted,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-pre"), int128(0), uint256(1))
        );
        require(preAdd && f.c.registered(actor("g-pre")), "delegated add works pre-retirement");

        // D directs the handback to itself through R (mediated two-step).
        _handback(f, address(f.dao));
        require(f.c.admin() == address(f.dao) && f.r.retired(), "handback completed");

        // Old adders cannot add while displaced...
        (bool o1, bytes memory e1) = _callFrom(
            eoaGranted,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-old-1"), int128(0), uint256(0))
        );
        require(!o1 && _isError(e1, GaugeControllerAdmin.Retired.selector, ""), "stale grant blocked before reseat");

        // ...CANONICAL RESEAT through C's own two-step (no forceAdmin).
        _reseatCanonical(f);
        require(f.r.retired(), "retirement latched forever");

        // The table row that matters at C.admin()==R: stored flag true, C
        // admin is R, and the delegated lane is STILL closed forever.
        assertTrue(f.r.isAdder(eoaGranted), "stored flag survives as history");
        (bool o2, bytes memory e2) = _callFrom(
            address(f.adder),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-old-2"), int128(0), uint256(0))
        );
        require(
            !o2 && _isError(e2, GaugeControllerAdmin.Retired.selector, ""),
            "RETIRED_RESEAT_ADD_REJECT at genuine C.admin==R"
        );
        (bool o3, bytes memory e3) = _callFrom(
            eoaGranted,
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-old-3"), int128(0), uint256(0))
        );
        require(
            !o3 && _isError(e3, GaugeControllerAdmin.Retired.selector, ""), "EOA stale grant blocked at genuine reseat"
        );
        require(
            !f.c.registered(actor("g-old-1")) && !f.c.registered(actor("g-old-2")) && !f.c.registered(actor("g-old-3")),
            "no old-adder C effects"
        );
        (bool o4, bytes memory e4) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, actor("new"), true)
        );
        require(!o4 && _isError(e4, GaugeControllerAdmin.Retired.selector, ""), "no reactivation via positive grant");
        // Revoke-only cleanup stays available and touches no C.
        (bool o5,) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.grant.selector, eoaGranted, false)
        );
        require(o5 && !f.r.isAdder(eoaGranted), "revoke cleanup allowed post-retirement");

        // D's independent administration and the second onward handback.
        _reseatDaoAdministrationProof(f);
    }

    /// @dev Split-out tail of the reseat birth (stack relief): D add/type/
    /// weight remain fully operable through the retired router at a genuine
    /// C.admin()==R, and a FRESH onward handback through the same strict
    /// state machine completes while the delegated lane stays closed.
    function _reseatDaoAdministrationProof(Fixture memory f) internal {
        rv.recordLogs();
        (bool aok, bytes memory aret) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-dao-new"), int128(1), uint256(42))
        );
        require(aok && aret.length == 0, "D add forwards at genuine reseat");
        require(
            f.c.registered(actor("g-dao-new")) && f.c.get_gauge_weight(actor("g-dao-new")) == 42,
            "exact arguments reached C"
        );
        RV.Log[] memory aLogs = rv.getRecordedLogs();
        bytes32[] memory gT = new bytes32[](3);
        gT[0] = keccak256("GaugeAdded(address,address,int128,uint256)");
        gT[1] = bytes32(uint256(uint160(address(f.dao))));
        gT[2] = bytes32(uint256(uint160(actor("g-dao-new"))));
        require(
            _countExactLogUnit(aLogs, address(f.r), gT, abi.encode(int128(1), uint256(42))) == 1,
            "GaugeAdded full payload exact"
        );
        (bool tok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector, abi.encodeWithSignature("add_type(string)", "d-type")
            )
        );
        require(tok && f.c.n_gauge_types() == 3, "D retains type administration");
        (bool wok,) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSignature("change_gauge_weight(address,uint256)", actor("g-dao-new"), uint256(43))
            )
        );
        require(wok && f.c.get_gauge_weight(actor("g-dao-new")) == 43, "D retains weight administration");

        address s2 = address(new RouterSuccessorMock());
        vm.startPrank(address(f.dao));
        f.r.commit_transfer_ownership(s2);
        f.r.apply_transfer_ownership();
        vm.stopPrank();
        require(f.c.admin() == address(s2) && f.c.future_admin() == s2, "onward handback completed");
        (bool o6,) = _callFrom(
            address(f.adder),
            address(f.r),
            abi.encodeWithSelector(GaugeControllerAdmin.add_gauge.selector, actor("g-after2"), int128(0), uint256(0))
        );
        require(!o6, "delegated lane closed after second handback");
    }

    /// @notice H3 §8.4 birth: after retirement the ownership selectors stay
    /// MEDIATED and OPEN to D through BOTH entry shapes sharing one strict
    /// local pending state: typed and raw execute commit/apply mixtures work
    /// before AND after retirement (given operability); a fresh commit is
    /// required for every apply (stale canonical future_admin cannot
    /// authorize one); zero/R/C nominations and malformed ownership calldata
    /// are rejected WITHOUT corrupting the prior valid nominee.
    function test_H3_RetiredOwnershipSelectorsRemainMediated() public {
        // Window 1: retirement + rejection discipline at an operable
        // canonical reseat.
        Fixture memory f = _romediatedWindow();
        // Stale canonical future_admin cannot authorize apply: after the
        // genuine reseat two-step the raw controller's future_admin still
        // names R while the local nomination is cleared — a fresh commit is
        // required (§4.2: stale future_admin from seating is not a fresh
        // nomination, including immediately after reseating).
        require(
            f.c.future_admin() == address(f.r) && f.r.pendingControllerAdmin() == address(0),
            "canonical future stale-fresh"
        );
        (bool rep, bytes memory rept) = _callFrom(
            address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(
            !rep && _isError(rept, GaugeControllerAdmin.NoPendingTransfer.selector, ""),
            "no fresh commit: typed apply rejects"
        );
        (bool rep2, bytes memory rept2) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(
            !rep2 && _isError(rept2, GaugeControllerAdmin.NoPendingTransfer.selector, ""),
            "no fresh commit: raw-mediated apply rejects"
        );
        require(f.c.admin() == address(f.r), "rejections reached no C authority change");

        // Invalid nominations never corrupt the existing valid nominee.
        address keeper = address(new RouterSuccessorMock());
        vm.prank(address(f.dao));
        f.r.commit_transfer_ownership(keeper);
        uint256 commitsBefore = f.c.commitCalls();
        uint256 appliesBefore = f.c.applyCalls();
        address[3] memory bad = [address(0), address(f.r), address(f.c)];
        for (uint256 i = 0; i < bad.length; ++i) {
            (bool bok, bytes memory bret) = _callFrom(
                address(f.dao),
                address(f.r),
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, bad[i])
            );
            require(
                !bok && _isError(bret, GaugeControllerAdmin.InvalidSuccessor.selector, abi.encode(bad[i])),
                "invalid successor rejected by R"
            );
        }
        require(f.c.commitCalls() == commitsBefore, "invalid nominations never reached C");
        require(f.r.pendingControllerAdmin() == keeper && f.c.future_admin() == keeper, "valid nominee intact");

        // Malformed raw ownership calldata is refused at the mediation gate,
        // never forwarded unmediated, and never corrupts the nominee.
        _romediatedJunk(f, keeper, commitsBefore, appliesBefore);

        // The kept nominee still completes through the RAW apply mediation.
        (bool ap2, bytes memory ap2r) = _callFrom(
            address(f.dao),
            address(f.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(ap2 && f.c.admin() == keeper, "final apply after kept nominee");
        ap2r;

        // Window 2: post-retirement MIXTURE — raw execute commit then typed
        // apply share one strict local pending state.
        Fixture memory g = _romediatedWindow();
        address s2 = address(new RouterSuccessorMock());
        (bool ck, bytes memory ckRet) = _callFrom(
            address(g.dao),
            address(g.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.commit_transfer_ownership.selector, s2)
            )
        );
        require(ck && keccak256(ckRet) == keccak256(abi.encode(new bytes(0))), "post-retirement raw commit mediated");
        require(g.r.pendingControllerAdmin() == s2 && g.c.future_admin() == s2, "raw commit recorded the nominee");
        (bool ap3, bytes memory ap3r) = _callFrom(
            address(g.dao), address(g.r), abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
        );
        require(ap3 && g.c.admin() == s2 && ap3r.length == 0, "typed apply completes the raw-committed pair");

        // Window 3: the inverse mixture — typed commit then raw execute apply.
        Fixture memory h = _romediatedWindow();
        address s3 = address(new RouterSuccessorMock());
        vm.prank(address(h.dao));
        h.r.commit_transfer_ownership(s3);
        (bool ck2, bytes memory ck2Ret) = _callFrom(
            address(h.dao),
            address(h.r),
            abi.encodeWithSelector(
                GaugeControllerAdmin.execute.selector,
                abi.encodeWithSelector(GaugeControllerAdmin.apply_transfer_ownership.selector)
            )
        );
        require(ck2 && h.c.admin() == s3, "typed commit x raw apply share one state");
        ck2Ret;
    }

    /// @dev Split-out junk matrix of the mediated-ownership birth (stack
    /// relief): malformed ownership calldata is refused at the mediation
    /// gate, never forwarded unmediated, and never corrupts the nominee.
    function _romediatedJunk(Fixture memory f, address keeper, uint256 commitsBefore, uint256 appliesBefore) private {
        bytes4 commitSel = GaugeControllerAdmin.commit_transfer_ownership.selector;
        bytes4 applySel = GaugeControllerAdmin.apply_transfer_ownership.selector;
        bytes[] memory junk = new bytes[](4);
        junk[0] = abi.encodePacked(commitSel, abi.encode(keeper), bytes1(0x00)); // 37: trailing
        junk[1] = abi.encodePacked(commitSel, abi.encode(uint256(uint160(keeper)) | (uint256(1) << 160))); // high bits
        junk[2] = abi.encodePacked(commitSel, bytes31(0)); // 35: truncated
        junk[3] = abi.encodeWithSelector(applySel, bytes32(0)); // 36 bytes: overlong apply
        for (uint256 i = 0; i < junk.length; ++i) {
            (bool jok, bytes memory jret) = _callFrom(
                address(f.dao), address(f.r), abi.encodeWithSelector(GaugeControllerAdmin.execute.selector, junk[i])
            );
            require(
                !jok && _isError(jret, GaugeControllerAdmin.InvalidOwnershipCalldata.selector, ""),
                "malformed ownership payload refused"
            );
        }
        require(
            f.c.commitCalls() == commitsBefore && f.c.applyCalls() == appliesBefore,
            "malformed payloads never reached C"
        );
        require(
            f.r.pendingControllerAdmin() == keeper && f.c.future_admin() == keeper, "nominee survived the junk matrix"
        );
    }

    /// @dev One operable post-retirement window for the mediated-ownership
    /// birth: genuine seating, a router-mediated handback to D (this is the
    /// retirement event; the apply that latched it used the TYPED lane), and
    /// a genuine C two-step reseat of R performed directly by D as incumbent.
    function _romediatedWindow() internal returns (Fixture memory f) {
        f = _seatedFixture();
        vm.startPrank(address(f.dao));
        f.r.commit_transfer_ownership(address(f.dao));
        f.r.apply_transfer_ownership();
        vm.stopPrank();
        require(f.r.retired() && f.c.admin() == address(f.dao), "retired via handback to D");
        _reseatCanonical(f);
    }
}

/// @dev Deploys GaugeControllerAdmin as its FIRST contract creation (nonce
/// 0) so the caller can predict the exact address and exercise the
/// constructor's `== address(this)` guards for real.
contract Predictor {
    function deploySelfAsController(address predicted, address d) external returns (address) {
        // no try/catch: the constructor guard's revert must propagate
        GaugeControllerAdmin r = new GaugeControllerAdmin(predicted, d);
        return address(r);
    }

    function probeCreate(address c, address d) external returns (address) {
        GaugeControllerAdmin r;
        try new GaugeControllerAdmin(c, d) returns (GaugeControllerAdmin x) {
            r = x;
        } catch {}
        return address(r);
    }

    function deploySelfAsDao(address c, address predicted) external returns (address) {
        GaugeControllerAdmin r = new GaugeControllerAdmin(c, predicted);
        return address(r);
    }
}

/// @dev Raw CREATE launcher used to attempt value-attached construction.
/// The immediate CREATE executor is funded by the test before launching so
/// an environment OutOfFunds cannot mask (or fake) the constructor's own
/// nonpayable callvalue rejection; `lastRevert` records the sub-create
/// return data so the witness can assert the actual failure cause.
contract ValueLauncher {
    address public lastDeployed;
    bytes public lastRevert;

    function launch(bytes memory code, uint256 value) external returns (bool) {
        address addr;
        assembly {
            addr := create(value, add(code, 0x20), mload(code))
        }
        uint256 n;
        assembly {
            n := returndatasize()
        }
        bytes memory rd = new bytes(n);
        if (n > 0) {
            assembly {
                returndatacopy(add(rd, 0x20), 0, n)
            }
        }
        lastDeployed = addr;
        lastRevert = rd;
        return addr != address(0);
    }

    receive() external payable {}
}

/// @dev routerfix5 (e)/O14: emits inside the controller add frame and then
/// bubbles an empty revert, so the witness can show recorder-captured
/// REVERTED trace logs (which the harness DOES see) while the enclosing
/// low-level failure plus full-state equality proves NO committed receipt.
contract O14TraceEmitter {
    event Probe(uint256 v);

    function emitThenRevertEmpty() external {
        emit Probe(7);
        assembly {
            revert(0, 0)
        }
    }
}

/// @dev Tiny ERC20 with mint, for unsolicited-transfer witnesses.
contract DonationToken {
    mapping(address => uint256) public balanceOf;

    function mint(address to, uint256 v) external {
        balanceOf[to] += v;
    }

    function transfer(address to, uint256 v) external returns (bool) {
        balanceOf[msg.sender] -= v;
        balanceOf[to] += v;
        return true;
    }
}
