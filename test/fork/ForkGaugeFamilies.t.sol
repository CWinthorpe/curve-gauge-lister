// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {
    ForkFixture,
    FVm,
    IErc20Venue,
    IControllerVenue,
    IGaugeVenue,
    IVotiumVenue,
    ICrmmVenue,
    ILaPosteVenue,
    ITokenFactoryVenue,
    IProxyVenue,
    VenueIncentive
} from "./ForkFixture.sol";
import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";
import {VotiumAdapter} from "../../contracts/adapters/VotiumAdapter.sol";
import {VoteMarketAdapter} from "../../contracts/adapters/VoteMarketAdapter.sol";
import {GaugeControllerAdmin} from "../../contracts/GaugeControllerAdmin.sol";

/// @dev Pinned live identity surfaces for the reused root/vault candidates
/// (read-only observations; declared as TEST interfaces — the product core
/// has no LP/factory import; family probes live here per §1.1.3).
interface IRootFactoryVenue {
    function is_valid_gauge(address gauge) external view returns (bool);
    function owner() external view returns (address);
}

interface ILlamaLendFactoryVenue {
    function gauge_for_vault(address vault) external view returns (address);
    function admin() external view returns (address);
}

interface IFactoryPolicyVenue {
    function policyForFactory(address factory) external view returns (address module, uint8 method);
}

interface IValidatorVenue {
    function validateGauge(address gauge) external view returns (bool);
}

interface IFdEligibilityVenue {
    function last_token_time() external view returns (uint256);
    function token_last_balance() external view returns (uint256);
    function tokens_per_week(uint256) external view returns (uint256);
}

/// @dev Root-factory kill authority proxy surface. The stable-to-weth root
/// factory's owner() resolves at the pin to this CONTRACT proxy (not an EOA),
/// whose actual authorized kill route is `set_killed(address,bool)`, gated
/// by `ownership_admin()` / `emergency_admin()` (conformance ruling §1.3;
/// live-readbacks at receipts/root-proxy-role-readbacks.json).
interface IRootKillProxyVenue {
    function set_killed(address gauge, bool killed) external;
    function ownership_admin() external view returns (address);
    function emergency_admin() external view returns (address);
}

/// @title ForkGaugeFamiliesScenarios
/// @notice RESTATEMENT of the two §3.5 fork identities from
/// R/test/fork/Mainnet.t.sol (external/wavey-redesign, commit e469003,
/// test_rootGauge_listSettleKill / test_vaultGauge_listSettleKill and their
/// shared _listSettleKill helper at lines 206-243). ONLY the real
/// root/vault COVERAGE is reused: the exact pinned candidate/factory
/// identities. HYBRID3's clock (four Thursday maturities + actual+12-week
/// expiry), the funded Votium/VoteMarket adapters with exact checks, funded
/// receipts and cleared approvals, and the SAME-transaction safe-FD
/// completion promise are the new oracle — the fork's payment-relative
/// weekly maturity, direct-venue ingress and deferred-accounting success
/// definition are NOT imported, and no claim is copied from R's file.
abstract contract ForkGaugeFamiliesScenarios is ForkFixture {
    // ---------------- §3.5 exact reused identities ----------------
    address internal constant ROOT_GAUGE = 0x4eD2ea51f31e226567D63cf009051E6e81c0aF97;
    address internal constant ROOT_FACTORY = 0xabC000d88f23Bb45525E447528DBF656A9D55bf5;
    address internal constant VAULT_GAUGE = 0x173c8B67823a4F7d80cB4D2B4ef375c2137d70cd;
    address internal constant LLAMALEND_FACTORY = 0xeA6876DDE9e3467564acBeE1Ed5bac88783205E0;
    address internal constant GAUGE_VALIDATOR_MODULE = 0x999902533033Cc63c8128C501e307477932B742E;
    /// @dev Recovered earlier vault-LP observation. It is RE-READ live below
    /// and bound to the actual gauge response; this constant only documents
    /// what the earlier leg saw (never fabricated to satisfy an old shape).
    address internal constant RECOVERED_VAULT_LP = 0x878fC567D55fFc9c3f4ef45296b1b129bca06fe0;

    // ---------------- §3.5(5) real kill authority (bound live) -----------
    /// @dev Fixed-pin resolution of ROOT_FACTORY.owner(): the root gauge kill
    /// route is IRootKillProxyVenue(0x017dB2B9...).set_killed(gauge,true)
    /// authorized by ownership_admin/emergency_admin.
    address internal constant ROOT_KILL_PROXY = 0x017dB2B92233018973902858B31269Ed071E1D39;
    /// @dev Fixed-pin resolution of LLAMALEND_FACTORY.admin(): the vault
    /// gauge kill route is IProxyVenue(0xeDA020b0...).set_killed(gauge)
    /// authorized by dao/emergency_dao.
    address internal constant VAULT_KILL_PROXY = 0xeDA020b067872717901916a3B8C724C21f6080d1;

    uint8 internal constant ROOT_POLICY_METHOD = 4;
    uint8 internal constant VAULT_POLICY_METHOD = 3;

    // 6500/3500 witness split (reproduces the fork's both-real-venues
    // ingress cell, NOT the recommended 100/0 launch posture).
    uint16 internal constant WITNESS_BPS = 6500;
    uint256 internal constant WITNESS_VOTIUM_GROSS = (QUARTER * WITNESS_BPS) / 10_000; // 1625e18
    uint256 internal constant WITNESS_VM_GROSS = QUARTER - WITNESS_VOTIUM_GROSS; // 875e18
    uint256 internal constant WITNESS_VOTIUM_FEE = (WITNESS_VOTIUM_GROSS * VOTIUM_PLATFORM_FEE) / VOTIUM_DENOMINATOR;

    // ------------------------------------------------------------------
    // shared scenario body (the reused _listSettleKill counterpart —
    // a helper, NOT a third named test)
    // ------------------------------------------------------------------

    function _listSettleKill(address gauge, address expectedFactory, uint8 expectedMethod) internal {
        _assertActorsDistinct();
        RouterKit memory k = _famAdmit(gauge, expectedFactory, expectedMethod);
        _famFundQuarter(k, gauge);
        _famKillAndForfeit(k, gauge, expectedFactory, expectedMethod);
    }

    /// @dev Phases (1)-(3): policy binding, absence proof, kit deployment
    /// and funded ordinary-payer admission with failure controls.
    function _famAdmit(address gauge, address expectedFactory, uint8 expectedMethod)
        internal
        returns (RouterKit memory k)
    {
        // (2) Bind policy + reciprocal predicate from REAL deployed state.
        (address module, uint8 method) = IFactoryPolicyVenue(TRUSTED_VALIDATOR).policyForFactory(expectedFactory);
        assertEq(module, GAUGE_VALIDATOR_MODULE, "module policy is the pinned GaugeValidationModuleV1");
        assertEq(uint256(method), uint256(expectedMethod), "policy method for this family");
        assertEq(IGaugeVenue(gauge).factory(), expectedFactory, "gauge names its real factory");
        if (expectedMethod == ROOT_POLICY_METHOD) {
            // Method 4: root factory attestation is the whole scope; the
            // core performs NO lp_token call on the root path (the product
            // interface no longer declares lp_token; this witness exercises
            // admission of a root gauge whose LP association is irrelevant).
            assertTrue(IRootFactoryVenue(expectedFactory).is_valid_gauge(gauge), "root attestation live true");
        } else {
            // Method 3: bind the ACTUAL lending vault behind the gauge.
            address vault = IGaugeVenue(gauge).lp_token();
            assertTrue(vault != address(0) && vault.code.length > 0, "vault reported nonzero with code");
            assertEq(vault, RECOVERED_VAULT_LP, "live vault re-read matches the recovered observation");
            assertEq(
                ILlamaLendFactoryVenue(expectedFactory).gauge_for_vault(vault), gauge, "reciprocal gauge_for_vault"
            );
        }
        assertTrue(IValidatorVenue(TRUSTED_VALIDATOR).validateGauge(gauge), "live validator predicate true");
        assertFalse(IGaugeVenue(gauge).is_killed(), "candidate live flag false");
        try IControllerVenue(CONTROLLER).gauge_types(gauge) returns (int128 preTy) {
            preTy;
            assertTrue(false, "candidate must be absent from the controller before admission");
        } catch (bytes memory ret) {
            assertEq(uint256(ret.length), 0, "absence is the controller's empty revert");
        }

        // Candidate composition: the actual candidate lister/router/adapters
        // against the real pinned dependencies.
        k = _deployKit();
        assertTrue(!k.lister.paused(), "paid admission active");

        // (3) Funded ordinary payer lists: canonical type 0, raw weight 0,
        // exact fee, full record/aggregate liability, no collateral
        // controller changes.
        uint256 nBefore = uint256(int256(IControllerVenue(CONTROLLER).n_gauges()));
        int128 typesBefore = IControllerVenue(CONTROLLER).n_gauge_types();
        uint256 otherWeightBefore = IControllerVenue(CONTROLLER).get_gauge_weight(GAUGE_PRIMARY);
        fvm.recordLogs();
        fvm.prank(payer());
        k.lister.listGauge(gauge);
        FVm.Log[] memory logs = fvm.getRecordedLogs();
        assertEq(uint256(int256(IControllerVenue(CONTROLLER).n_gauges())), nBefore + 1, "one membership added");
        _assertI128Eq(
            IControllerVenue(CONTROLLER).gauge_types(gauge), int128(0), "canonical type 0 (fixed lister policy)"
        );
        assertEq(IControllerVenue(CONTROLLER).get_gauge_weight(gauge), 0, "paid raw weight zero");
        assertEq(IErc20Venue(CRVUSD).balanceOf(payer()), 0, "exact 10000e18 fee debited");
        assertEq(IErc20Venue(CRVUSD).balanceOf(address(k.lister)), FEE, "full escrow custody");
        assertEq(k.lister.totalEscrow(), FEE, "aggregate liability full");
        CurveGaugeLister.Listing memory rec = k.lister.getListing(gauge);
        assertEq(uint256(rec.status), uint256(CurveGaugeLister.Status.Active), "Active record");
        assertEq(rec.payer, payer(), "payer is the actual caller");
        assertEq(rec.listedAt, FORK_TIMESTAMP, "listedAt is the actual listing timestamp");
        assertEq(rec.listingEpoch, LISTING_EPOCH, "floored maturity anchor");
        assertEq(rec.expiryAt, FORK_TIMESTAMP + 12 * WEEK, "expiry = actual + 12 weeks");
        assertEq(uint256(rec.votiumBps), WITNESS_BPS, "witness split frozen");
        _assertI128Eq(IControllerVenue(CONTROLLER).n_gauge_types(), typesBefore, "no collateral type change");
        assertEq(
            IControllerVenue(CONTROLLER).get_gauge_weight(GAUGE_PRIMARY),
            otherWeightBefore,
            "no collateral weight change"
        );
        assertEq(_countLogs(logs, address(k.lister), T_GAUGE_LISTED), 1, "one GaugeListed");

        // Failure controls on otherwise-viable fixtures with approved
        // funds (never an earlier unrelated failure): immediate re-admission
        // duplicates on both lanes, and an untrusted address is refused.
        fvm.prank(payer());
        try k.lister.listGauge(gauge) {
            assertTrue(false, "duplicate paid admission accepted");
        } catch (bytes memory r1) {
            _assertBytesEq(r1, _listerErr(CurveGaugeLister.AlreadyListed.selector, abi.encode(gauge)), "duplicate paid");
        }
        fvm.prank(DAO);
        try k.lister.listGaugeNoEscrow(gauge, 5) {
            assertTrue(false, "duplicate free admission accepted");
        } catch (bytes memory r2) {
            _assertBytesEq(r2, _listerErr(CurveGaugeLister.AlreadyListed.selector, abi.encode(gauge)), "duplicate free");
        }
        fvm.prank(payer());
        try k.lister.listGauge(expectedFactory) {
            assertTrue(false, "factory-address candidate accepted");
        } catch (bytes memory r3) {
            // The factory itself is not a gauge: the real validator answers
            // canonical false for it.
            _assertBytesEq(
                r3,
                _listerErr(CurveGaugeLister.UntrustedGauge.selector, abi.encode(expectedFactory)),
                "factory is not a gauge"
            );
        }
        assertEq(uint256(int256(IControllerVenue(CONTROLLER).n_gauges())), nBefore + 1, "controls registered nothing");

        assertEq(uint256(int256(IControllerVenue(CONTROLLER).n_gauges())), nBefore + 1, "controls registered nothing");
    }

    /// @dev Phase (4): first actual Thursday maturity funds one gross quarter
    /// through BOTH real venues under the separately configured 6500/3500
    /// witness split.
    function _famFundQuarter(RouterKit memory k, address gauge) internal {
        fvm.warp(_maturity(0));
        assertEq(IVotiumVenue(VOTIUM).activeRound(), _maturityRound(0), "real round at first maturity");
        uint256 votiumVenueBefore = IErc20Venue(CRVUSD).balanceOf(VOTIUM);
        uint256 feeAddrBefore = IErc20Venue(CRVUSD).balanceOf(IVotiumVenue(VOTIUM).feeAddress());
        uint256 crmBefore = IErc20Venue(CRVUSD).balanceOf(CRM);
        uint256 tfBefore = IErc20Venue(CRVUSD).balanceOf(TOKEN_FACTORY);
        uint256 nonceBefore = ILaPosteVenue(LA_POSTE).sentNonces(VM_DEST_CHAIN_ID);
        uint256 lenBefore = IVotiumVenue(VOTIUM).incentivesLength(_maturityRound(0), gauge);

        fvm.recordLogs();
        (uint256 releasedNow, uint256 confiscatedNow) = _keeperCheckpointVia(k, gauge);
        FVm.Log[] memory releaseLogs = fvm.getRecordedLogs();
        assertEq(releasedNow, QUARTER, "one gross quarter released");
        assertEq(confiscatedNow, 0, "nothing forfeited pre-expiry live");
        assertEq(_countLogs(releaseLogs, address(k.lister), T_QUARTER_RELEASED), 1, "one QuarterReleased");
        assertEq(_countLogs(releaseLogs, address(k.lister), T_PLATFORM_DEPOSIT), 2, "two PlatformDeposits (split)");

        // Actual Votium net plus fee, actual bridge TokenFactory custody.
        assertEq(
            IErc20Venue(CRVUSD).balanceOf(VOTIUM) - votiumVenueBefore,
            WITNESS_VOTIUM_GROSS - WITNESS_VOTIUM_FEE,
            "Votium received net of the actual fee"
        );
        assertEq(
            IErc20Venue(CRVUSD).balanceOf(IVotiumVenue(VOTIUM).feeAddress()) - feeAddrBefore,
            WITNESS_VOTIUM_FEE,
            "fee recipient received the actual fee"
        );
        assertEq(IErc20Venue(CRVUSD).balanceOf(CRM) - crmBefore, 0, "CRM holds nothing after forwarding");
        assertEq(IErc20Venue(CRVUSD).balanceOf(TOKEN_FACTORY) - tfBefore, WITNESS_VM_GROSS, "bridge custody locked");
        assertEq(ILaPosteVenue(LA_POSTE).sentNonces(VM_DEST_CHAIN_ID), nonceBefore + 1, "one bridge message");
        // L1 ingress is NOT destination delivery: the TokenFactory custody is
        // an L1 bridge observation; no L2 claim is made.
        assertEq(IVotiumVenue(VOTIUM).incentivesLength(_maturityRound(0), gauge), lenBefore + 1, "one votium incentive");
        _famVotiumProof(k, gauge, releaseLogs, lenBefore);
        _famFundEdges(k, gauge, releaseLogs, nonceBefore);
    }

    /// @dev Split-out Votium proof of phase (4) (stack relief): FULL adapter
    /// event tuple (nothing discarded) plus the ACTUAL venue-side incentive
    /// for THIS gauge — gauge-bound campaign parameters per §3.5(4).
    function _famVotiumProof(RouterKit memory k, address gauge, FVm.Log[] memory releaseLogs, uint256 lenBefore)
        internal
    {
        (address vdGauge, uint256 vdScheduled, uint256 vdRound, uint256 vdAmount, bytes32 vdReceipt) =
            _lastVotiumDeposit(releaseLogs, k.va, gauge);
        assertEq(vdGauge, gauge, "votium deposit event gauge binding");
        assertEq(vdScheduled, _maturity(0), "votium deposit event scheduled epoch");
        assertEq(vdRound, _maturityRound(0), "votium deposit round");
        assertEq(vdAmount, WITNESS_VOTIUM_GROSS, "votium leg gross face");
        assertTrue(vdReceipt != bytes32(0), "votium receipt nonzero");
        // The entry appended at index lenBefore must carry the net face,
        // the bound adapter as depositor and the default
        // no-cap/no-exclusion/no-distribution shape.
        VenueIncentive memory inc = IVotiumVenue(VOTIUM).viewIncentive(_maturityRound(0), gauge, lenBefore);
        assertEq(inc.token, CRVUSD, "live incentive token is crvUSD");
        assertEq(inc.amount, WITNESS_VOTIUM_GROSS - WITNESS_VOTIUM_FEE, "live incentive net face");
        assertEq(inc.maxPerVote, 0, "live incentive maxPerVote default");
        assertEq(inc.distributed, 0, "live incentive undistributed");
        assertEq(inc.recycled, 0, "live incentive unrecycled");
        assertEq(inc.depositor, address(k.va), "live incentive depositor is the bound Votium adapter");
        assertEq(inc.excluded.length, 0, "live incentive carries no exclusions");
    }

    /// @dev Phase (4) tail (stack relief): adapter baselines, all four
    /// spending edges cleared, the keyed campaign record, and the REAL
    /// gauge-bound CRM campaign/message parameters decoded from the actual
    /// LaPoste MessageSent for THIS family call (§3.5(4): correct
    /// gauge/scheduledEpoch/round and campaign parameters, ingress
    /// receipts — the primary-gauge fixture helpers are parameterized by
    /// the family candidate, never borrowed unbound).
    function _famFundEdges(RouterKit memory k, address gauge, FVm.Log[] memory releaseLogs, uint256 nonceBefore)
        internal
    {
        // Adapter baselines zero and ALL FOUR spending edges cleared.
        assertEq(IErc20Venue(CRVUSD).balanceOf(address(k.va)), 0, "votium adapter at baseline");
        assertEq(IErc20Venue(CRVUSD).balanceOf(address(k.vma)), 0, "votemarket adapter at baseline");
        assertEq(IErc20Venue(CRVUSD).allowance(address(k.lister), address(k.va)), 0, "edge 1 zero");
        assertEq(IErc20Venue(CRVUSD).allowance(address(k.lister), address(k.vma)), 0, "edge 2 zero");
        assertEq(IErc20Venue(CRVUSD).allowance(address(k.va), VOTIUM), 0, "edge 3 zero");
        assertEq(IErc20Venue(CRVUSD).allowance(address(k.vma), CRM), 0, "edge 4 zero");

        // Adapter-side keyed campaign record.
        (uint256 mAmt, uint256 mExec, bytes32 mRcpt) = k.vma.getDeposit(gauge, _maturity(0));
        assertEq(mAmt, WITNESS_VM_GROSS, "votemarket leg gross face");
        assertEq(mExec, LISTING_EPOCH + WEEK, "votemarket execution week label");
        assertTrue(mRcpt != bytes32(0), "ingress receipt nonzero");
        assertEq(k.vma.depositCount(), 1, "one campaign deposit record");

        _famMessageProof(k, gauge, releaseLogs, nonceBefore);

        // Remaining liability exactly 7500e18.
        assertEq(k.lister.getListing(gauge).remaining, 7500e18, "remaining 7500e18");
        assertEq(k.lister.totalEscrow(), 7500e18, "aggregate liability 7500e18");
    }

    /// @dev Split-out LaPoste/CRM proof (stack relief): the message decoded
    /// from the actual batch, then the CRM campaign payload fully bound to
    /// THIS family gauge and this run's adapter.
    function _famMessageProof(RouterKit memory k, address gauge, FVm.Log[] memory releaseLogs, uint256 nonceBefore)
        internal
        view
    {
        // LaPoste message: full extraction, then the CRM campaign payload
        // decoded and bound to THIS family gauge (the retained primary-gauge
        // helper hard-codes GAUGE_PRIMARY and cannot be borrowed as-is).
        (bytes32 nonceTopic, bytes32 senderTopic, address msgTo, LpMessage memory message) =
            _requireMessageSent(releaseLogs);
        assertEq(uint256(nonceTopic), nonceBefore + 1, "message nonce topic");
        assertEq(address(uint160(uint256(senderTopic))), CRM, "indexed sender = CRM");
        assertEq(msgTo, CRM, "log to = CRM");
        assertEq(message.destinationChainId, VM_DEST_CHAIN_ID, "message destination chain");
        assertEq(message.to, CRM, "message to = CRM");
        assertEq(message.sender, CRM, "message sender = CRM (LaPoste msg.sender)");
        assertEq(message.nonce, nonceBefore + 1, "message nonce");
        assertEq(message.tokens.length, 1, "one token leg");
        assertEq(message.tokens[0].tokenAddress, CRVUSD, "locked token = crvUSD");
        assertEq(message.tokens[0].amount, WITNESS_VM_GROSS, "locked amount");
        assertEq(message.tokenMetadata.length, 1, "one metadata leg");
        (string memory nm, string memory sy, uint8 dec) = ITokenFactoryVenue(TOKEN_FACTORY).getTokenMetadata(CRVUSD);
        _assertStringEq(message.tokenMetadata[0].name, nm, "real tokenFactory metadata name");
        _assertStringEq(message.tokenMetadata[0].symbol, sy, "real tokenFactory metadata symbol");
        assertEq(uint256(message.tokenMetadata[0].decimals), uint256(dec), "real tokenFactory metadata decimals");
        assertEq(uint256(dec), 18, "crvUSD metadata decimals");

        CrmPayload memory payload = abi.decode(message.payload, (CrmPayload));
        assertEq(uint256(payload.actionType), 0, "action CREATE_CAMPAIGN");
        assertEq(payload.sender, address(k.vma), "payload sender = this run's adapter");
        assertEq(payload.votemarket, VM_DESTINATION, "payload destination platform");

        ICrmmVenue.CampaignParams memory p = abi.decode(payload.parameters, (ICrmmVenue.CampaignParams));
        assertEq(p.chainId, FORK_CHAIN_ID, "campaign params source chain 1");
        assertEq(p.gauge, gauge, "campaign params gauge bound to the family candidate");
        assertEq(p.manager, address(k.vma), "campaign params manager = this run's adapter");
        assertEq(p.rewardToken, CRVUSD, "campaign params reward token");
        assertEq(uint256(p.numberOfPeriods), 2, "campaign params two periods");
        assertEq(p.maxRewardPerVote, k.vma.maxRewardPerVote(), "configured positive cap");
        assertEq(p.totalRewardAmount, WITNESS_VM_GROSS, "campaign gross");
        assertEq(p.addresses.length, 0, "empty exclusion addresses");
        assertEq(p.hook, address(0), "zero hook");
        assertFalse(p.isWhitelist, "no whitelist campaign");
        assertEq(_countLogs(releaseLogs, CRM, T_CAMPAIGN_PAYLOAD_SENT), 1, "real CampaignCreationPayloadSent");
    }

    /// @dev Phases (5)-(6): resolve the REAL kill authority — the factory's
    /// owner()/admin() resolve to CONTRACT proxies whose intervening
    /// governance roles are bound live and traversed via the ACTUAL
    /// authorized call route (§3.5 requirement 5). Payer AND an ordinary
    /// outsider must fail behaviorally on both the direct gauge route and
    /// the proxy route (exact access-denial bytes, flag stays false). The
    /// authorized kill impersonates a resolved role holder and is DISCLOSED
    /// as a fork scenario, not proof that production governance executed
    /// it. Then permissionlessly forfeit the remainder with same-tx FD
    /// accounting plus retained earlier receipts.
    function _famKillAndForfeit(RouterKit memory k, address gauge, address expectedFactory, uint8 expectedMethod)
        internal
    {
        bool isRoot = expectedMethod == ROOT_POLICY_METHOD;
        address authority =
            isRoot ? IRootFactoryVenue(expectedFactory).owner() : ILlamaLendFactoryVenue(expectedFactory).admin();
        assertEq(
            authority,
            isRoot ? ROOT_KILL_PROXY : VAULT_KILL_PROXY,
            "kill authority resolves to the pinned proxy identity"
        );
        assertTrue(authority.code.length > 0, "kill authority is a contract proxy, not a terminal EOA role");

        // Bind the intervening proxy roles from the proxy's OWN getters at
        // the pin (the ruling's family-kill-authority observation: the
        // factory role is never a terminal authority).
        address governanceRole;
        address emergencyRole;
        if (isRoot) {
            governanceRole = IRootKillProxyVenue(authority).ownership_admin();
            emergencyRole = IRootKillProxyVenue(authority).emergency_admin();
            assertEq(governanceRole, DAO, "root proxy ownership_admin is the pinned DAO");
            assertEq(emergencyRole, EMERGENCY_DAO, "root proxy emergency_admin is the pinned Emergency Agent");
        } else {
            governanceRole = IProxyVenue(authority).dao();
            emergencyRole = IProxyVenue(authority).emergency_dao();
            assertEq(governanceRole, DAO, "vault proxy dao is the pinned DAO");
            assertEq(emergencyRole, EMERGENCY_DAO, "vault proxy emergency_dao is the pinned Emergency Agent");
        }
        assertTrue(governanceRole != payer() && governanceRole != strangerAddr(), "governance role distinct from lanes");
        assertTrue(emergencyRole != payer() && emergencyRole != strangerAddr(), "emergency role distinct from lanes");
        assertTrue(authority != governanceRole && authority != emergencyRole, "proxy is not its own role holder");

        // The tautological `kr.length >= 0` oracle is retired: every
        // negative below must fail BEHAVIORALLY — the call reverts, the
        // proxy route surfaces its exact access-denial bytes, and the live
        // kill flag stays false after every attempt.
        bytes memory wantDeny = isRoot
            ? abi.encodeWithSignature("Error(string)", "Access denied")
            : abi.encodeWithSignature("Error(string)", "Unauthorized");
        _probeDirectKillRejected(payer(), gauge, "payer direct gauge kill");
        _probeDirectKillRejected(strangerAddr(), gauge, "ordinary outsider direct gauge kill");
        _probeProxyKillRejected(payer(), gauge, authority, isRoot, wantDeny, "payer proxy kill");
        _probeProxyKillRejected(strangerAddr(), gauge, authority, isRoot, wantDeny, "ordinary outsider proxy kill");
        assertFalse(IGaugeVenue(gauge).is_killed(), "still live after all unauthorized attempts");

        // (6) Kill via the actual authorized proxy route by the resolved
        // governance role holder (DISCLOSED fork scenario: an impersonated
        // authorized sender, not proof production governance executed it).
        fvm.prank(governanceRole);
        if (isRoot) {
            IRootKillProxyVenue(authority).set_killed(gauge, true);
        } else {
            IProxyVenue(authority).set_killed(gauge);
        }
        assertTrue(IGaugeVenue(gauge).is_killed(), "authorized kill observed through the real proxy route");
        _famForfeit(k, gauge);
    }

    /// @dev One behavioral direct-gauge kill negative: the call must revert
    /// and the flag must stay false afterwards.
    function _probeDirectKillRejected(address from, address gauge, string memory label) internal {
        fvm.prank(from);
        try IGaugeVenue(gauge).set_killed(true) {
            assertTrue(false, string.concat(label, ": unauthorized direct gauge kill must revert"));
        } catch (bytes memory) {
            // reverted — the load-bearing check is the flag below
        }
        assertFalse(IGaugeVenue(gauge).is_killed(), string.concat(label, ": flag stays false"));
    }

    /// @dev One behavioral proxy-route kill negative: the call must revert
    /// with the proxy's EXACT access-denial bytes and the flag must stay
    /// false afterwards.
    function _probeProxyKillRejected(
        address from,
        address gauge,
        address authority,
        bool isRoot,
        bytes memory wantDeny,
        string memory label
    ) internal {
        bytes memory callData = isRoot
            ? abi.encodeCall(IRootKillProxyVenue.set_killed, (gauge, true))
            : abi.encodeCall(IProxyVenue.set_killed, (gauge));
        fvm.prank(from);
        (bool ok, bytes memory ret) = authority.call(callData);
        require(!ok, string.concat(label, ": unauthorized proxy kill must revert"));
        assertEq(keccak256(ret), keccak256(wantDeny), string.concat(label, ": exact access-denial bytes"));
        assertFalse(IGaugeVenue(gauge).is_killed(), string.concat(label, ": flag stays false"));
    }

    /// @dev Phase (6) body (stack relief): kill via the resolved authorized
    /// route is already applied; permissionlessly forfeit the remaining
    /// 7500e18 with SAME-transaction core debit, FD credit, cursor and
    /// accounted-balance advance, bucket allocation, terminal record,
    /// retained earlier receipts and repeat no-op.
    function _famForfeit(RouterKit memory k, address gauge) internal {
        // With ordinary FD eligibility and coverage genuinely satisfied,
        // permissionlessly forfeit the remaining 7500e18.
        _ensureFdEligibleForSeizure();

        uint256 coreBefore = IErc20Venue(CRVUSD).balanceOf(address(k.lister));
        uint256 fdBefore = IErc20Venue(CRVUSD).balanceOf(FEEDIST);
        IFdEligibilityVenue fdC = IFdEligibilityVenue(FEEDIST);
        uint256 cursorBefore = fdC.last_token_time();
        uint256 wFrom = (cursorBefore / WEEK) * WEEK;
        uint256 bucketSumBefore = _bucketWindowSum(fdC, wFrom);
        fvm.recordLogs();
        (uint256 relT, uint256 confT) = _keeperCheckpointVia(k, gauge);
        FVm.Log[] memory killLogs = fvm.getRecordedLogs();
        assertEq(relT, 0, "kill releases nothing");
        assertEq(confT, 7500e18, "whole unspent remainder forfeited");
        // SAME-TRANSACTION exactness: debit, credit, cursor and accounted
        // balance all completed inside this call.
        assertEq(coreBefore - IErc20Venue(CRVUSD).balanceOf(address(k.lister)), 7500e18, "exact core debit");
        assertEq(IErc20Venue(CRVUSD).balanceOf(FEEDIST) - fdBefore, 7500e18, "exact FD credit");
        assertEq(fdC.last_token_time(), block.timestamp, "cursor advanced in-tx");
        assertEq(fdC.token_last_balance(), IErc20Venue(CRVUSD).balanceOf(FEEDIST), "accounted == custody in-tx");
        // Allocator truncates per bucket: credit equals the seized amount up
        // to sub-unit-per-bucket dust, never over.
        uint256 credit = _bucketWindowSum(fdC, wFrom) - bucketSumBefore;
        assertTrue(credit <= 7500e18 && 7500e18 - credit < 22, "bucket allocation matches the seizure");
        assertEq(_countLogs(killLogs, address(k.lister), T_ESCROW_CONFISCATED), 1, "EscrowConfiscated event");
        assertEq(_countLogs(killLogs, address(k.lister), T_FEE_CHECKPOINT_RESULT), 1, "accounting success event");
        _famForfeitVerify(k, gauge, fdBefore);
    }

    /// @dev Terminal record, retained receipts and repeat no-op (stack
    /// relief): nothing beyond this transaction's settlement may move.
    function _famForfeitVerify(RouterKit memory k, address gauge, uint256 fdBefore) internal {
        CurveGaugeLister.Listing memory fin = k.lister.getListing(gauge);
        assertEq(uint256(fin.status), uint256(CurveGaugeLister.Status.Confiscated), "terminal Confiscated");
        assertEq(fin.confiscated, 7500e18, "confiscated ledger");
        assertEq(fin.released, QUARTER, "spent quarter preserved");
        assertEq(fin.remaining, 0, "liability cleared");
        assertEq(k.lister.totalEscrow(), 0, "aggregate liability cleared");
        assertEq(IVotiumVenue(VOTIUM).incentivesLength(_maturityRound(0), gauge), 1, "earlier votium entry retained");
        assertEq(k.vma.depositCount(), 1, "earlier campaign receipt retained");

        fvm.recordLogs();
        (uint256 rr, uint256 rc) = _keeperCheckpointVia(k, gauge);
        assertEq(rr + rc, 0, "terminal no-op");
        assertEq(_countLogs(fvm.getRecordedLogs(), address(k.lister), T_ESCROW_CONFISCATED), 0, "no repeat event");
        assertEq(IErc20Venue(CRVUSD).balanceOf(FEEDIST) - fdBefore, 7500e18, "no later-tx accounting credit");
    }

    function _bucketWindowSum(IFdEligibilityVenue fdC, uint256 wFrom) internal view returns (uint256 sum) {
        for (uint256 i = 0; i < 22; ++i) {
            sum += fdC.tokens_per_week(wFrom + i * WEEK);
        }
    }

    // ------------------------------------------------------------------
    // the two reused §3.5 identities
    // ------------------------------------------------------------------

    function test_rootGauge_listSettleKill() public {
        _freshFork();
        _listSettleKill(ROOT_GAUGE, ROOT_FACTORY, ROOT_POLICY_METHOD);
    }

    function test_vaultGauge_listSettleKill() public {
        _freshFork();
        _listSettleKill(VAULT_GAUGE, LLAMALEND_FACTORY, VAULT_POLICY_METHOD);
    }

    // ------------------------------------------------------------------
    // kit helpers
    // ------------------------------------------------------------------

    struct RouterKit {
        CurveGaugeLister lister;
        VotiumAdapter va;
        VoteMarketAdapter vma;
        GaugeControllerAdmin router;
    }

    /// @dev Production composition for the family witnesses: the candidate's
    /// ACTUAL lister behind the candidate's ACTUAL router (GaugeController-
    /// admin role R) against canonical C, with the real funded adapters —
    /// no mock venue, no etched membership, no impersonation of L/R as EOAs
    /// for authorization (§3.5 requirement 1).
    function _deployKit() internal returns (RouterKit memory k) {
        k.va = new VotiumAdapter(CRVUSD, DAO, VOTIUM);
        k.vma = new VoteMarketAdapter(CRVUSD, DAO, CRM, VM_DESTINATION);
        k.router = new GaugeControllerAdmin(CONTROLLER, DAO);
        _assertValidatorPinAtFork();
        k.lister = new CurveGaugeLister(
            DAO,
            CRVUSD,
            address(k.router),
            FEEDIST,
            CurveGaugeLister.PlatformConfig(address(k.va), address(k.vma), WITNESS_BPS),
            TRUSTED_VALIDATOR
        );
        fvm.startPrank(DAO);
        k.va.setLister(address(k.lister));
        k.vma.setLister(address(k.lister));
        fvm.stopPrank();
        // Install R as canonical C admin through C's own two-step (D drives
        // both legs), then grant the lister the add capability.
        fvm.startPrank(DAO);
        IControllerVenue(CONTROLLER).commit_transfer_ownership(address(k.router));
        IControllerVenue(CONTROLLER).apply_transfer_ownership();
        fvm.stopPrank();
        assertEq(IControllerVenue(CONTROLLER).admin(), address(k.router), "router installed as C admin");
        fvm.prank(DAO);
        k.router.grant(address(k.lister), true);
        assertTrue(k.router.isAdder(address(k.lister)), "lister granted on R");
        _fundPayer(payer(), 1);
        fvm.prank(payer());
        IErc20Venue(CRVUSD).approve(address(k.lister), FEE);
        _topUpVmRaw(address(k.vma), FIXTURE_ETH_FLOAT);
        fvm.prank(DAO);
        k.lister.setPaused(false);
        assertTrue(!k.lister.paused(), "paid admission active");
    }

    function _topUpVmRaw(address vma, uint256 amount) internal {
        fvm.deal(donor(), amount * 2);
        fvm.prank(donor());
        (bool ok,) = payable(vma).call{value: amount}("");
        assertTrue(ok, "float top-up");
    }

    /// @dev Ensure the ordinary public FD path is eligible and covered for
    /// the mandatory in-transaction accounting: the real cursor must be at
    /// least one full day behind now (strict cooldown) and inside the
    /// coverage horizon. If the live cursor is too fresh, advance the clock
    /// past it (forward warp only; still far below the listing deadline).
    function _ensureFdEligibleForSeizure() internal {
        IFdEligibilityVenue fdC = IFdEligibilityVenue(FEEDIST);
        uint256 t = fdC.last_token_time();
        if (block.timestamp <= t + 86_400) {
            fvm.warp(t + 86_401);
        }
        // Coverage horizon against the cursor's week floor.
        uint256 floorT = (t / WEEK) * WEEK;
        require(block.timestamp - floorT <= 20 * WEEK, "FD coverage horizon live at this pin");
    }

    function strangerAddr() internal pure returns (address) {
        return actor("families-stranger");
    }

    function _keeperCheckpointVia(RouterKit memory k, address gauge) internal returns (uint256, uint256) {
        fvm.prank(keeper());
        return k.lister.checkpoint(gauge);
    }

    /// @dev Newest adapter-domain VotiumDeposit for this gauge: full-tuple
    /// event proof (the adapter keeps no storage records; the event IS the
    /// receipt evidence). The product event is
    /// VotiumDeposit(gauge indexed, scheduledEpoch indexed, round indexed,
    /// amount, receipt).
    function _lastVotiumDeposit(FVm.Log[] memory logs, VotiumAdapter va, address gauge)
        internal
        pure
        returns (address g, uint256 scheduledEpoch, uint256 round, uint256 amount, bytes32 receipt)
    {
        bool seen;
        for (uint256 i = 0; i < logs.length; ++i) {
            if (logs[i].emitter != address(va) || logs[i].topics.length != 4) continue;
            if (logs[i].topics[0] != T_VOTIUM_DEPOSIT) continue;
            g = address(uint160(uint256(logs[i].topics[1])));
            if (g != gauge) continue;
            scheduledEpoch = uint256(logs[i].topics[2]);
            round = uint256(logs[i].topics[3]);
            (amount, receipt) = abi.decode(logs[i].data, (uint256, bytes32));
            seen = true;
        }
        require(seen, "votium deposit event observed");
        require(g == gauge, "votium deposit gauge binding");
    }

    function _listerErr(bytes4 sel, bytes memory args) internal pure returns (bytes memory) {
        return abi.encodePacked(sel, args);
    }
}
