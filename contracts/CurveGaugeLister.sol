// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {IERC20Minimal} from "./interfaces/IERC20Minimal.sol";
import {IListingController} from "./interfaces/IListingController.sol";
import {ICurveGauge} from "./interfaces/ICurveGauge.sol";
import {IFeeDistributor} from "./interfaces/IFeeDistributor.sol";
import {IIncentivePlatform} from "./interfaces/IIncentivePlatform.sol";
import {ITrustedGaugeValidator} from "./interfaces/ITrustedGaugeValidator.sol";
import {SafeToken} from "./libraries/SafeToken.sol";
import {CurveWeek} from "./libraries/CurveWeek.sol";

/// @title CurveGaugeLister
/// @notice Fee-gated gauge lister with four-epoch bribe escrow, a fixed
/// twelve-week expiry of unreleased paid escrow, and two permissionless
/// forfeiture triggers (observed pre-expiry gauge kill, and deadline) to the
/// fixed crvUSD FeeDistributor. Chain-1 only; starts paused; paid admission
/// requires the constructor-pinned trusted gauge validator to return
/// canonical true for the exact gauge. Every lister admission selects
/// controller type 0; root-gauge and lending-vault gauges are admitted on
/// their actual factory policy (validator-led reciprocal proof), NOT through
/// a MetaRegistry prerequisite — the core has no registry import, call or
/// configuration dependency.
/// @dev The candidate-bound release evidence package — normative plan, ABI
/// manifest, witness inventory and gate receipts, including the dependency
/// proofs — is held by the project owner and producible on demand; "H3-"
/// markers in this file name binding requirements of that owner-held
/// specification. Neither a historical comment nor a generated interface
/// reference is an independent release authority.
contract CurveGaugeLister {
    // ---------------------------------------------------------------------
    // Types (H3 core record)
    // ---------------------------------------------------------------------

    enum Status {
        Unlisted,
        Active,
        Exhausted,
        Confiscated,
        DaoExempt,
        Expired
    }

    struct PlatformConfig {
        address votium;
        address voteMarket;
        uint16 votiumBps;
    }

    /// @dev Public materialization of one listing (§1.2 read contract).
    /// Mapping key is gauge, not pool: no pool, LP, admission-registry or
    /// variable-type metadata exists. `payer = msg.sender` for paid
    /// admission (including an owner-paid call), `address(0)` for the
    /// DAO-free lane. `listedAt` is the ACTUAL admission block.timestamp;
    /// `listingEpoch`, `expiryAt`, `gaugeType` and every monetary display
    /// cell are derived, never independently stored. `epochsReleased` counts
    /// successfully funded quarters, not elapsed wall time. Both forfeiture
    /// terminals (`Confiscated`, `Expired`) have zero remaining liability and
    /// differ only in the authorized trigger/event.
    struct Listing {
        address payer;
        int128 gaugeType;
        uint256 listedAt;
        uint256 listingEpoch;
        uint256 expiryAt;
        Status status;
        uint8 epochsReleased;
        uint256 deposited;
        uint256 remaining;
        uint256 released;
        uint256 confiscated;
        address votium;
        address voteMarket;
        uint16 votiumBps;
    }

    // ---------------------------------------------------------------------
    // Constants
    // ---------------------------------------------------------------------

    /// @notice Seconds in one Curve week (Thursday 00:00 UTC boundaries).
    uint256 public constant WEEK = CurveWeek.WEEK;
    /// @notice Exact paid admission fee in crvUSD base units: the fixed
    /// tranche identity — exactly `QUARTER * EPOCHS`, so the fee cannot
    /// silently drift from the drip schedule. The literal economics
    /// (10,000e18 total, 2,500e18 per tranche, four tranches) keep their
    /// independent witnesses in the offline suite (H3-M01).
    uint256 public constant FEE = QUARTER * EPOCHS;
    /// @notice Gross tranche released per matured epoch.
    uint256 public constant QUARTER = 2_500e18;
    /// @notice Number of drip epochs.
    uint256 public constant EPOCHS = 4;
    /// @notice Basis-point denominator for the platform split.
    uint256 public constant BPS = 10_000;
    /// @notice Raw controller weight stamped at paid admission: zero. A new
    /// unvoted gauge is live while its explicit killed flag is false;
    /// controller weight is an emissions fact, never a kill signal.
    uint256 public constant INITIAL_WEIGHT = 0;
    /// @notice Fixed 12-week expiry of unreleased paid escrow, measured from
    /// the ACTUAL successful listing timestamp (H3-X01): 7,257,600 seconds.
    /// A listing one second before a Thursday boundary still has a FULL
    /// twelve weeks to its expiry even though its first ordinary quarter
    /// matures one second later. Nothing (release, retry, pause, config
    /// change, kill/unkill, router action or keeper call) extends or resets
    /// this anchor or the maturity anchor.
    uint256 public constant EXPIRY = 12 weeks;
    /// @notice The single controller type every lister admission selects,
    /// paid and DAO-free, for all supported gauge families (H3-A04). Root
    /// geography and a legacy factory's former registry type do not change
    /// it. Independent DAO/router administration remains unrestricted by
    /// this lister policy; no future-emissions-equality claim is made.
    int128 public constant LISTING_GAUGE_TYPE = 0;

    /// @dev Named boundary of the FeeDistributor accounting proof: the real
    /// deployed allocator (`CurveFeeDistribution.vy` `_checkpoint_token`)
    /// apportions the accumulated fee-token delta across at most 20
    /// whole-week iterations starting at the cursor's week floor, so a
    /// cursor older than 20 weeks would have its omitted tail discarded
    /// (verified against the selected allocator's source and, at release,
    /// re-read at its runtime per docs/DEPLOYMENT-PINS.md). This constant is
    /// that COVERAGE horizon: `block.timestamp <= epochStart(t) +
    /// FD_ACCOUNTING_HORIZON_WEEKS * WEEK` (equality permitted). It is
    /// private forfeiture logic, not a public constant or getter, and it is
    /// distinct from the allocator's separate PUBLIC-ELIGIBILITY cooldown
    /// (`can_checkpoint_token` and strictly `now > t + 86400` for a non-admin
    /// caller such as this contract) — neither requirement implies the other.
    uint256 private constant FD_ACCOUNTING_HORIZON_WEEKS = 20;

    // ---------------------------------------------------------------------
    // Storage
    // ---------------------------------------------------------------------

    /// @notice Immutable fee token; never configurable after construction.
    address public immutable crvUSD;
    /// @notice Immutable controller abstraction (GaugeAdder adapter boundary).
    address public immutable controller;
    /// @notice Immutable forfeiture destination for BOTH triggers.
    address public immutable feeDistributor;
    /// @notice Immutable pinned trusted gauge validator: the ONLY paid core
    /// policy call is `validateGauge(gauge)` on this address, with the exact
    /// candidate gauge (H3-A01). No setter, no default, no per-listing
    /// override, no configuration-tuple extension. Code presence at
    /// construction is a wiring guard, NOT proof of correct ABI, ownership,
    /// policy or authenticity; operators must supply the verified pin
    /// explicitly and reverify it. The lister does not hardcode factory or
    /// module policy, and this immutable pointer does not make upstream
    /// validator policy immutable (H3-A03).
    address public immutable trustedGaugeValidator;

    address public owner;
    address public pendingOwner;
    bool public paused;

    PlatformConfig private _platformConfig;

    /// @dev The only newly stored listing facts are `listedAt` (actual
    /// admission timestamp, never its floor) and the frozen lane fields.
    /// Everything else in §1.2 is derived.
    struct StoredListing {
        address payer;
        uint256 listedAt;
        Status status;
        uint8 epochsReleased;
        address votium;
        address voteMarket;
        uint16 votiumBps;
    }

    mapping(address => StoredListing) private _listings;

    /// @notice Reserved liability: sum of `remaining` over all paid listings.
    uint256 public totalEscrow;

    /// @dev Private reentrancy-lock word, initialized unlocked. The CORE
    /// lock is mandatory because the core touches configurable
    /// adapters/token/venue boundaries (H3-R05).
    uint256 private _lockState = 1;

    // ---------------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------------

    event GaugeListed(
        address indexed gauge,
        address indexed payer,
        int128 gaugeType,
        uint256 listedAt,
        uint256 listingEpoch,
        uint256 expiryAt,
        uint256 fee,
        bool daoExempt
    );
    event PlatformDeposit(
        address indexed gauge,
        address indexed platform,
        uint256 indexed scheduledEpoch,
        uint256 executionEpoch,
        uint256 amount,
        bytes32 receipt
    );
    event QuarterReleased(address indexed gauge, uint256 indexed scheduledEpoch, uint256 amount, uint256 remaining);
    event EscrowConfiscated(address indexed gauge, address indexed feeDistributor, uint256 amount, uint256 receiptWeek);
    event EscrowExpired(address indexed gauge, address indexed feeDistributor, uint256 amount, uint256 receiptWeek);
    event FeeCheckpointResult(bool success);
    event PauseSet(bool paused);
    event PlatformConfigSet(address votium, address voteMarket, uint16 votiumBps);
    event OwnershipTransferStarted(address indexed owner, address indexed pendingOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    // ---------------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------------

    error ZeroOwner();
    error ZeroTarget();
    error NoCode(address target);
    error NotOwner();
    error NotPendingOwner();
    error ListingsPaused();
    error Reentrancy();
    error BadPlatformConfig();
    error UnknownGauge(address gauge);
    error AlreadyListed(address gauge);
    error ControllerRegistryOccupied(address gauge);
    error GaugeKilledAtAdmission();
    error BadGaugeType();
    error FeeDeltaMismatch();
    error MembershipFailed();
    error PlatformDeltaMismatch(address platform);
    error PlatformReceiptMissing(address platform);
    error PlatformNotReady(address platform);
    error DistributorUnusable();
    error ConfiscationDeltaMismatch();
    /// @notice Fee token decimal read is not 18 (decimals-only construction
    /// check; the former admission-config error name is retired).
    error BadTokenDecimals();
    /// @notice Construction outside chain 1: the first constructor check;
    /// venue semantics are mainnet-keyed.
    error WrongChain();
    /// @notice Trusted-factory admission (H3-A01): the pinned validator's
    /// call SUCCEEDED with exactly 32 bytes containing canonical zero for
    /// this gauge. Includes underlying factory/module faults that the real
    /// validator itself collapses to false. Selector 0x6c706dca.
    error UntrustedGauge(address gauge);
    /// @notice Trusted-factory read fault (H3-A01): the top-level call
    /// failed, the response length is not exactly 32 bytes, or the decoded
    /// uint256 word exceeds 1. Checker error data is normalized here, never
    /// bubbled as the specified error. Selector 0x7835e9b7.
    error TrustedGaugeCheckFailed(address gauge);

    modifier lock() {
        if (_lockState != 1) revert Reentrancy();
        _lockState = 2;
        _;
        _lockState = 1;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ---------------------------------------------------------------------
    // Construction
    // ---------------------------------------------------------------------

    /// @notice Set the DAO owner and immutable settlement dependencies plus
    /// the pinned trusted gauge validator; validate all configuration before
    /// enabling paid admission. The core starts paused: owner-authenticated
    /// adapter bindings, controller authorization and deployment checks must
    /// complete before unpausing.
    /// @dev Require chain 1 FIRST (`WrongChain`); nonzero owner; code at
    /// token/controller/distributor/validator (`NoCode` covers zero and EOA
    /// inputs); token decimals exactly 18 (`BadTokenDecimals`);
    /// `feeDistributor.token() == crvUSD_`; distributor not killed; valid
    /// platform config. No address may be supplied by a lister. No fee
    /// transfer or platform approval occurs in construction. No
    /// `validateGauge` call is made at construction: there is no candidate
    /// gauge yet, and the validator code check is wiring validation only,
    /// never pin authentication. The constructor performs no fee
    /// pull/approval (H3-M06).
    constructor(
        address owner_,
        address crvUSD_,
        address controller_,
        address feeDistributor_,
        PlatformConfig memory platforms_,
        address trustedGaugeValidator_
    ) {
        if (block.chainid != 1) revert WrongChain();
        if (owner_ == address(0)) revert ZeroOwner();
        if (crvUSD_.code.length == 0) revert NoCode(crvUSD_);
        if (controller_.code.length == 0) revert NoCode(controller_);
        if (feeDistributor_.code.length == 0) revert NoCode(feeDistributor_);
        if (trustedGaugeValidator_.code.length == 0) revert NoCode(trustedGaugeValidator_);
        if (IERC20Minimal(crvUSD_).decimals() != 18) revert BadTokenDecimals();

        if (IFeeDistributor(feeDistributor_).token() != crvUSD_) revert DistributorUnusable();
        if (IFeeDistributor(feeDistributor_).is_killed()) revert DistributorUnusable();

        crvUSD = crvUSD_;
        controller = controller_;
        feeDistributor = feeDistributor_;
        trustedGaugeValidator = trustedGaugeValidator_;
        owner = owner_;
        paused = true;

        _validatePlatforms(platforms_, crvUSD_);
        _platformConfig = platforms_;
    }

    function _validatePlatforms(PlatformConfig memory cfg, address token) private view {
        if (cfg.votiumBps > BPS) revert BadPlatformConfig();
        // Under a mixed split the two legs of one quarter arrive at the
        // shared address as two same-key (gauge, scheduledEpoch) calls; the
        // concrete rejecting case is VoteMarket's duplicate-key guard (its
        // witness rejects the second key before funding), so a frozen mixed
        // listing under one shared endpoint could never fully release. The
        // rule forbids aliasing the two PRODUCT venue roles onto one
        // endpoint; it is not a universal adapter rule — Votium's live-round
        // witness separately expects multiple same-gauge entries in one
        // round, which is not permission to merge the venue roles. When both
        // shares are positive the endpoints must differ. 0/10000
        // single-share configs keep the zero address allowed for the
        // never-called side. Call predicates come from the one computed
        // split: an interior basis-point leg is positive exactly when its
        // share amount is nonzero (H3-V02).
        (uint256 votiumAmount, uint256 voteMarketAmount) = _quarterSplit(cfg.votiumBps);
        if (votiumAmount > 0 && voteMarketAmount > 0 && cfg.votium == cfg.voteMarket) {
            revert BadPlatformConfig();
        }
        // A zero-share destination may be the zero address and is never
        // read, called or approved (H3-V02).
        if (votiumAmount > 0) _validatePlatformTarget(cfg.votium, token);
        if (voteMarketAmount > 0) _validatePlatformTarget(cfg.voteMarket, token);
    }

    function _validatePlatformTarget(address platform, address token) private view {
        if (platform == address(0) || platform == address(this) || platform == token) {
            revert BadPlatformConfig();
        }
        if (platform.code.length == 0) revert BadPlatformConfig();
        if (IIncentivePlatform(platform).rewardToken() != token) revert BadPlatformConfig();
    }

    /// @dev Paid-admission readiness (sequence step (d)): refuse paid
    /// admission against unbound or incorrectly bound adapters. Every
    /// positive-share endpoint of the exact memory configuration about to be
    /// snapshotted into the listing must already be irrevocably BOUND to
    /// THIS lister (the adapter's write-once `setLister` result — see the
    /// venue guarantee lifetime matrix in docs/OPERATIONS.md). A zero-share
    /// endpoint is never read or called. Constructor/`setPlatformConfig`
    /// validation stays code/token/split-only: construction works before
    /// binding and staging unbound future endpoints remains permitted; the
    /// binding check is enforced on every paid admission, including after
    /// configuration changes.
    function _requireAdaptersBound(PlatformConfig memory cfg) private view {
        (uint256 votiumAmount, uint256 voteMarketAmount) = _quarterSplit(cfg.votiumBps);
        if (votiumAmount > 0) _requireAdapterBound(cfg.votium);
        if (voteMarketAmount > 0) _requireAdapterBound(cfg.voteMarket);
    }

    /// @dev A decoded different bound lister — including zero — reverts
    /// PlatformNotReady (binding diagnostic; name retained). A missing,
    /// reverting or malformed `lister()` getter propagates as a hard failure;
    /// it is never caught to continue.
    function _requireAdapterBound(address platform) private view {
        if (IIncentivePlatform(platform).lister() != address(this)) revert PlatformNotReady(platform);
    }

    /// @dev Trusted-factory admission (H3-A01): the single top-level read of
    /// the constructor-pinned validator for THIS candidate gauge, the exact
    /// gauge address. Only a successful staticcall returning exactly 32
    /// bytes containing integer 1 accepts. Canonical zero is
    /// `UntrustedGauge`; a failed staticcall, a response length other than
    /// exactly 32, or a word above 1 is normalized to
    /// `TrustedGaugeCheckFailed` without bubbling checker error data.
    /// Malformed bool cannot escape via an unintended ABI decoder: the
    /// decode happens as uint256 AFTER the length guard. There is no
    /// fallback acceptance, cached true, soft warning, try/catch
    /// continuation, caller-based exception, factory-parameter substitution
    /// or owner bypass. This is checked for EACH new paid admission only —
    /// never at settlement and never retroactively; an already-admitted
    /// listing is never revalidated (H3-A03).
    function _requireTrustedGauge(address gauge) private view {
        (bool ok, bytes memory data) =
            trustedGaugeValidator.staticcall(abi.encodeCall(ITrustedGaugeValidator.validateGauge, (gauge)));
        if (!ok) revert TrustedGaugeCheckFailed(gauge);
        if (data.length != 32) revert TrustedGaugeCheckFailed(gauge);
        uint256 verdict = abi.decode(data, (uint256));
        if (verdict == 0) revert UntrustedGauge(gauge);
        if (verdict > 1) revert TrustedGaugeCheckFailed(gauge);
    }

    // ---------------------------------------------------------------------
    // Business entry points
    // ---------------------------------------------------------------------

    /// @notice Admit a validator-authenticated gauge by its GAUGE address on
    /// chain 1: require the constructor-pinned trusted gauge validator to
    /// accept this exact gauge, pull the exact fee, and call
    /// `controller.add_gauge(gauge, 0, INITIAL_WEIGHT)` immediately and
    /// atomically (H3-A04).
    /// @dev Anyone, including owner, may use this paid path with no
    /// validator/fee exemption for an owner-paid call (H3-M07); require not
    /// paused. Admission order is the binding sequence: (a) lock, pause
    /// gate, gauge presence and uniqueness, canonical membership precheck;
    /// (b) the exact paid validator call; (c) admission kill flag readable
    /// and false plus valid controller type 0; (d) current-platform
    /// validation and adapter binding; then (e) all money/record/controller
    /// effects atomically. On ANY failure revert fee, controller addition,
    /// local listing, liability and events together (H3-M02). Do not read
    /// weight or require it to be nonzero. Do not call a bribe platform or
    /// FeeDistributor here. Independent MetaRegistry recognition is
    /// deliberately retired, NOT reproduced by the validator; no caller
    /// pool/LP/index/handler/class metadata exists or is accepted.
    function listGauge(address gauge) external lock {
        if (paused) revert ListingsPaused();
        _beginAdmission(gauge);
        _requireTrustedGauge(gauge);
        _requireAdmissionLiveAndTyped(gauge);
        PlatformConfig memory plat = _platformConfig;
        _validatePlatforms(plat, crvUSD);
        _requireAdaptersBound(plat);

        StoredListing storage rec = _writeAdmittedRecord(gauge);
        // Paid-lane-specific assignments: the actual payer, Active status,
        // and the frozen platform snapshot.
        rec.payer = msg.sender;
        rec.status = Status.Active;
        rec.votium = plat.votium;
        rec.voteMarket = plat.voteMarket;
        rec.votiumBps = plat.votiumBps;
        totalEscrow += FEE;

        uint256 balBefore = IERC20Minimal(crvUSD).balanceOf(address(this));
        SafeToken.safeTransferFrom(crvUSD, msg.sender, address(this), FEE);
        if (IERC20Minimal(crvUSD).balanceOf(address(this)) != balBefore + FEE) revert FeeDeltaMismatch();

        _seatMembership(gauge, INITIAL_WEIGHT);

        emit GaugeListed(
            gauge,
            msg.sender,
            LISTING_GAUGE_TYPE,
            rec.listedAt,
            epochStart(rec.listedAt),
            rec.listedAt + EXPIRY,
            FEE,
            false
        );
    }

    /// @notice DAO-owner-only addition with no fee: gauge presence,
    /// permanent duplicate protections, false usable kill flag, valid type 0
    /// and the same synchronous typed-membership postcheck.
    /// @dev Allowed while paused. Skips the validator, fees, platform reads
    /// and escrow entirely. Call `add_gauge(gauge, 0, initialWeight)`
    /// immediately with the supplied initial weight. Store `DaoExempt` with
    /// zero payer and zero deposited/remaining/released/confiscated/
    /// epochsReleased/platform snapshots; the record never expires and never
    /// acquires liability. Never require a token balance/allowance or call a
    /// platform for this path. This is an express broadening from the
    /// registry-constrained free lane; it does not restrict the DAO
    /// executor's separate direct router route — a DAO wishing to add a
    /// different controller type uses the router's own add, not a hidden
    /// lister override.
    function listGaugeNoEscrow(address gauge, uint256 initialWeight) external lock {
        if (msg.sender != owner) revert NotOwner();
        _beginAdmission(gauge);
        _requireAdmissionLiveAndTyped(gauge);

        StoredListing storage rec = _writeAdmittedRecord(gauge);
        // DAO-lane-specific assignment: DaoExempt status. The zero payer and
        // the zero monetary/platform snapshot are the fresh record's
        // defaults — this lane stamps no fee, escrow or venue endpoints.
        rec.status = Status.DaoExempt;

        _seatMembership(gauge, initialWeight);

        emit GaugeListed(gauge, address(0), LISTING_GAUGE_TYPE, rec.listedAt, epochStart(rec.listedAt), 0, 0, true);
    }

    /// @notice Anyone may settle this gauge — payer, stranger, DAO, or a
    /// non-ETH-receiving contract (H3-X02): neither payer, owner, keeper
    /// designation, msg.value, router incumbency, adder grant, validator
    /// availability, venue readiness nor an incentive/reporter bond is
    /// required.
    /// @dev Dispatch order under the core lock (§2.2):
    /// 1. Unknown reverts; any non-Active state (including Expired) returns
    ///    `(0,0)` with NO gauge/validator/controller/venue/FD read or token
    ///    movement.
    /// 2. Active and at/after `expiryAt`: the common safe FD forfeiture
    ///    routine with the Expired reason/event. No gauge kill read and no
    ///    venue call is necessary or permitted on this branch — this is the
    ///    named exception to the pre-expiry unconditional flag read; an
    ///    unavailable gauge ABI, as well as a dead venue, cannot veto the
    ///    independent expiry path (H3-X03).
    /// 3. Active and before `expiryAt`: read the actual gauge kill flag
    ///    BEFORE due arithmetic or no-due returns. True forfeits; a failed
    ///    or ABI-unusable flag read reverts — it is not false and not a kill.
    /// 4. Live and unexpired: release all matured unpaid quarters in
    ///    chronological order, at most four total over the listing, using
    ///    main's per-quarter observation semantics. Works while paused.
    function checkpoint(address gauge) external lock returns (uint256 releasedNow, uint256 confiscatedNow) {
        StoredListing storage rec = _listings[gauge];
        Status st = rec.status;
        if (st == Status.Unlisted) revert UnknownGauge(gauge);
        if (st != Status.Active) return (0, 0);

        // Branch 2: deadline dispatch BEFORE any flag read. Kill priority is
        // preserved pre-expiry only; at/after expiry both killed and live
        // listings share the all-FD destination, so expiry is a sufficient
        // independent trigger and the diagnostic reason is Expired.
        if (block.timestamp >= rec.listedAt + EXPIRY) {
            confiscatedNow = _forfeit(gauge, true);
            return (0, confiscatedNow);
        }

        // Branch 3: pre-expiry authoritative gauge-flag read first. Never
        // infer kill from controller weight, a caller-supplied flag or a
        // local kill-intent mapping. A read/ABI failure reverts and preserves
        // escrow; there is no controller read on the settlement path.
        if (_gaugeKilled(gauge)) {
            confiscatedNow = _forfeit(gauge, false);
            return (0, confiscatedNow);
        }

        uint256 due = _maturedUnpaid(epochStart(rec.listedAt), rec.epochsReleased);

        for (uint256 i = 0; i < due; ++i) {
            // The kill-observation unit is the QUARTER, not the leg
            // (CX-QUARTER). Iteration zero reuses the authoritative initial
            // flag observation made above (only local epoch arithmetic ran in
            // between); every later tranche rereads immediately before its
            // outbound calls because a kill may have landed after the
            // earlier tranche funded. Within one quarter the two
            // positive-share legs commit as a unit:
            // `_settleMaturedQuarter`/`_routeQuarter` perform no flag read
            // between the legs, so a flag change observed at all is observed
            // at the NEXT quarter boundary. True observed after an earlier
            // quarter in the transaction confiscates the remainder and stops
            // the loop; a read failure rolls back the entire checkpoint
            // (H3-M04).
            if (i != 0 && _gaugeKilled(gauge)) {
                confiscatedNow = _forfeit(gauge, false);
                break;
            }
            _settleMaturedQuarter(gauge, rec);
            releasedNow += QUARTER;
        }
    }

    /// @dev One complete quarter transition in the effect/routing/event/
    /// status order: bump the funded counter and reserve, route the matured
    /// tranche's split using the record's frozen snapshot, emit the quarter
    /// release with the post-effect Active-only remainder, then move to
    /// Exhausted at four funded quarters. The quarter's two venue legs
    /// commit as one unit — the kill flag is observed per quarter, never per
    /// leg (CX-QUARTER). Called only from the `checkpoint` loop, which owns
    /// the quarter-boundary observation points; the whole call keeps
    /// all-due atomicity under the outer lock.
    function _settleMaturedQuarter(address gauge, StoredListing storage rec) private {
        uint256 scheduledEpoch = epochStart(rec.listedAt) + (uint256(rec.epochsReleased) + 1) * WEEK;

        // Checks-effects-interactions for this quarter.
        rec.epochsReleased += 1;
        totalEscrow -= QUARTER;

        _routeQuarter(gauge, rec, scheduledEpoch);

        emit QuarterReleased(gauge, scheduledEpoch, QUARTER, _remaining(rec));

        if (rec.epochsReleased == EPOCHS) {
            // Four funded quarters terminal; remaining is exactly 0.
            rec.status = Status.Exhausted;
        }
    }

    /// @notice Anyone may execute forfeiture between epochs, even in the
    /// listing epoch — and, on the deadline branch, at/after expiry against
    /// a live gauge.
    /// @dev Same dispatch priorities as `checkpoint` (§2.2): at/after the
    /// deadline the common safe FD routine runs with the Expired reason and
    /// no flag read; before the deadline, an observed-true kill forfeits and
    /// a failed/ABI-unusable flag read reverts; a live, unexpired gauge
    /// returns zero without releasing incentives. Terminal states return 0;
    /// unknown gauge reverts. It is not a DAO kill command. The return is
    /// the total forfeited-to-FD amount under either trigger.
    function confiscate(address gauge) external lock returns (uint256 amount) {
        StoredListing storage rec = _listings[gauge];
        Status st = rec.status;
        if (st == Status.Unlisted) revert UnknownGauge(gauge);
        if (st != Status.Active) return 0;

        if (block.timestamp >= rec.listedAt + EXPIRY) {
            return _forfeit(gauge, true);
        }
        if (_gaugeKilled(gauge)) {
            amount = _forfeit(gauge, false);
        }
    }

    /// @notice Permissionless best-effort retry of the FeeDistributor token
    /// checkpoint. For the approved ordinary public-caller configuration,
    /// canonical zero-delta housekeeping is the direct `checkpoint_token()`
    /// maintenance on the FeeDistributor itself (its own caller/cooldown
    /// rules apply); this wrapper is retained convenience, not settlement
    /// evidence.
    /// @dev Transfers no escrow and claims for no voter. Catch a checkpoint
    /// revert, emit its failure indication, return false; success returns
    /// true. A standalone true means only that the upstream call returned —
    /// the evidence for successful escrow accounting is `EscrowConfiscated`
    /// or `EscrowExpired`, committed by `_forfeit` exclusively after
    /// exact-custody and the mandatory in-transaction accounting postchecks
    /// succeed. No pause gate. Failed atomic forfeiture is retryable LOCAL
    /// escrow, NOT deferred allocation of money already transferred
    /// (H3-F03).
    function checkpointFees() external lock returns (bool checkpointed) {
        return _tryCheckpointToken();
    }

    // ---------------------------------------------------------------------
    // Owner entry points
    // ---------------------------------------------------------------------

    /// @notice Pause/unpause ONLY `listGauge`; keep DAO-free listing, releases
    /// and forfeiture available. Emit even for a deliberate repeated setting.
    function setPaused(bool paused_) external onlyOwner lock {
        paused = paused_;
        emit PauseSet(paused_);
    }

    /// @notice Validate/store future-listing Votium/VoteMarket addresses and
    /// split; no transfer, arbitrary calldata execution, or existing-listing
    /// mutation. Old records keep their frozen endpoints and split; new
    /// configuration cannot redirect old escrow or reset its clocks (H3-M05).
    function setPlatformConfig(PlatformConfig calldata config) external onlyOwner lock {
        _validatePlatforms(config, crvUSD);
        _platformConfig = config;
        emit PlatformConfigSet(config.votium, config.voteMarket, config.votiumBps);
    }

    /// @notice Propose a nonzero new DAO owner; set/replace pendingOwner, not
    /// owner. Owner control stays two-step with no renounce (H3-M07).
    function transferOwnership(address newOwner) external onlyOwner lock {
        if (newOwner == address(0)) revert ZeroOwner();
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    /// @notice Only pendingOwner may accept; update owner and clear pendingOwner.
    /// @dev No renounce-ownership method.
    function acceptOwnership() external lock {
        if (msg.sender != pendingOwner) revert NotPendingOwner();
        address previous = owner;
        owner = msg.sender;
        pendingOwner = address(0);
        emit OwnershipTransferred(previous, msg.sender);
    }

    // ---------------------------------------------------------------------
    // Read surface (§1.2)
    // ---------------------------------------------------------------------

    /// @notice Return the complete record; unknown returns the all-zero
    /// Unlisted record without external reads.
    /// @dev Single documented materialization point of the public tuple:
    /// every derived cell comes from the stored `listedAt`/`epochsReleased`
    /// and the shared amount helpers below. Field order and the §1.2
    /// semantics are binding: paid facts (`payer`, `listedAt`,
    /// `listingEpoch`, `expiryAt`, `gaugeType` 0) never change; DAO-free
    /// records show zero payer, zero `expiryAt` and zero monetary/platform
    /// fields; `remaining` is Active-only (full liability is retained even
    /// while time-expired but not yet settled); `confiscated` is nonzero
    /// only in `Confiscated` or `Expired` — no transfer or accounting
    /// success is inferred merely from the clock. Custody can include
    /// donations: neither balance nor a matured-due figure may be
    /// substituted for these amounts.
    function getListing(address gauge) external view returns (Listing memory) {
        Listing memory result;
        StoredListing storage rec = _listings[gauge];
        Status st = rec.status;
        if (st == Status.Unlisted) return result;
        result.payer = rec.payer;
        result.gaugeType = LISTING_GAUGE_TYPE;
        result.listedAt = rec.listedAt;
        result.listingEpoch = epochStart(rec.listedAt);
        result.status = st;
        result.epochsReleased = rec.epochsReleased;
        if (st == Status.DaoExempt) {
            // Never expires, never acquires liability, no venue endpoints.
            return result;
        }
        result.expiryAt = rec.listedAt + EXPIRY;
        result.deposited = FEE;
        result.released = _releasedAmount(rec.epochsReleased);
        result.remaining = _remaining(rec);
        if (st == Status.Confiscated || st == Status.Expired) {
            result.confiscated = FEE - result.released;
        }
        result.votium = rec.votium;
        result.voteMarket = rec.voteMarket;
        result.votiumBps = rec.votiumBps;
        return result;
    }

    /// @dev Single-source gross amount already funded for a record's funded
    /// quarter count: shared by the Active-only remainder and the public
    /// display above. A matured-due count is a different quantity (see
    /// `_maturedUnpaid`) and never substitutes for it.
    function _releasedAmount(uint8 epochsReleased) private pure returns (uint256) {
        return QUARTER * uint256(epochsReleased);
    }

    function _remaining(StoredListing storage rec) private view returns (uint256) {
        return rec.status == Status.Active ? FEE - _releasedAmount(rec.epochsReleased) : 0;
    }

    /// @notice Return future-listing defaults, not a historical gauge's
    /// frozen snapshot.
    function getPlatformConfig() external view returns (PlatformConfig memory) {
        return _platformConfig;
    }

    /// @notice For a paid record return capped elapsed Thursday-maturity
    /// epochs, including paid terminal records; return 0 for Unlisted or
    /// DaoExempt. Does not claim that a matured tranche was funded. It is
    /// not the expiry clock.
    function epochsElapsed(address gauge) external view returns (uint256) {
        StoredListing storage rec = _listings[gauge];
        Status st = rec.status;
        if (st == Status.Unlisted || st == Status.DaoExempt) return 0;
        return _cappedElapsed(epochStart(rec.listedAt));
    }

    /// @notice Return gross matured-but-unpaid amount only for unexpired
    /// Active/flag-false gauges; otherwise 0, WITHOUT external calls for
    /// Unknown/terminal or an expired Active record. For unexpired Active it
    /// reads the flag and returns zero if killed; required read faults
    /// propagate (they are not treated as kills). This is a release quote,
    /// NOT an FD readiness or guaranteed-success quote (H3-X02).
    function releasable(address gauge) external view returns (uint256) {
        StoredListing storage rec = _listings[gauge];
        Status st = rec.status;
        if (st != Status.Active) return 0;
        if (block.timestamp >= rec.listedAt + EXPIRY) return 0;
        if (_gaugeKilled(gauge)) return 0;
        return QUARTER * _maturedUnpaid(epochStart(rec.listedAt), rec.epochsReleased);
    }

    /// @notice Floor a Unix timestamp to its Thursday-aligned Curve week.
    /// @dev Delegates to the single production floor convention
    /// (`CurveWeek.floorWeek`); public ABI shape unchanged.
    function epochStart(uint256 timestamp) public pure returns (uint256) {
        return CurveWeek.floorWeek(timestamp);
    }

    // ---------------------------------------------------------------------
    // Internal routines
    // ---------------------------------------------------------------------

    /// @dev Elapsed capped Thursday-maturity count from the record's floored
    /// listing anchor. Precondition (chain-1 record invariant): the anchor is
    /// derived from `epochStart(block.timestamp)` captured when the paid
    /// record was admitted, so it is never later than the block timestamp of
    /// any later settlement read, and elapsed counts are computed only from
    /// admitted paid records — never from caller-supplied or future anchors.
    /// Equality already yields zero, so no separate floor or early-return is
    /// needed; the subtraction cannot underflow under this documented
    /// precondition. The cap is retained.
    function _cappedElapsed(uint256 listingEpoch) private view returns (uint256) {
        uint256 elapsed = (block.timestamp - listingEpoch) / WEEK;
        return elapsed > EPOCHS ? EPOCHS : elapsed;
    }

    /// @dev Single source of the matured-unpaid quarter count: capped
    /// elapsed weeks minus successfully funded quarters, never below zero.
    /// Shared by `checkpoint`'s loop bound and `releasable`'s gross quote so
    /// the external quote and all-due execution stay in agreement while
    /// keeping their distinct purposes (due count vs monetary remaining).
    function _maturedUnpaid(uint256 listingEpoch, uint8 epochsReleased) private view returns (uint256) {
        uint256 elapsed = _cappedElapsed(listingEpoch);
        return elapsed > uint256(epochsReleased) ? elapsed - uint256(epochsReleased) : 0;
    }

    /// @dev Admission sequence steps (a) + (c) shared by both lanes:
    /// nonzero/code-bearing gauge; permanent local uniqueness by gauge,
    /// forever; canonical-membership precheck using the successful
    /// `gauge_types` => occupied convention (the absent-gauge revert is NOT
    /// itself a health/authentication certificate — successful add plus the
    /// postcondition and pinned controller proof remain required);
    /// admission kill flag must be readable and false (a failed read
    /// reverts; authentication is not evidence of liveness); and the
    /// controller must expose a valid type 0. No fee, liability,
    /// transfer or controller-add effect happens before these finish.
    function _beginAdmission(address gauge) private view {
        if (gauge == address(0)) revert ZeroTarget();
        if (gauge.code.length == 0) revert NoCode(gauge);
        if (_listings[gauge].status != Status.Unlisted) revert AlreadyListed(gauge);
        // A successful gauge_types result means already registered
        // elsewhere. The expected absent-gauge revert permits continuing;
        // the subsequent add_gauge and membership postcondition are the
        // health proof.
        try IListingController(controller).gauge_types(gauge) returns (int128) {
            revert ControllerRegistryOccupied(gauge);
        } catch {}
    }

    /// @dev Admission step (c): usable-false kill flag and valid type 0 for
    /// both lanes. `n_gauge_types()` must be positive or type 0 cannot
    /// exist; no derived-type fallback is permitted.
    function _requireAdmissionLiveAndTyped(address gauge) private view {
        if (ICurveGauge(gauge).is_killed()) revert GaugeKilledAtAdmission();
        if (IListingController(controller).n_gauge_types() <= 0) revert BadGaugeType();
    }

    /// @dev Shared admitted-record assignments for both listing lanes:
    /// exactly the actual admission timestamp write of a freshly admitted
    /// record (`listedAt` — stored fact; floor/expiry are derived at
    /// display). The admission gates are NOT merged into the callers'
    /// lane-specific sections: owner/pause checks stay in the respective
    /// entry points and all lane-specific fields stay at the call sites.
    function _writeAdmittedRecord(address gauge) private returns (StoredListing storage rec) {
        rec = _listings[gauge];
        rec.listedAt = block.timestamp;
    }

    /// @dev Shared immediate typed-membership work for both listing lanes:
    /// the caller-authorized `add_gauge` at the fixed lister type 0 with
    /// this lane's initial weight (paid: `INITIAL_WEIGHT` zero; DAO:
    /// owner-supplied), then the SAME-transaction membership postcheck that
    /// is the health proof. The postcheck is identical, and a failed or
    /// mismatched membership reverts the whole call — no failed controller
    /// call is ever treated as a queued/successful addition.
    function _seatMembership(address gauge, uint256 initialWeight) private {
        IListingController(controller).add_gauge(gauge, LISTING_GAUGE_TYPE, initialWeight);
        if (IListingController(controller).gauge_types(gauge) != LISTING_GAUGE_TYPE) revert MembershipFailed();
    }

    /// @dev Kill oracle: killed-for-forfeiture := `is_killed() == true`,
    /// ONLY. Shared by every pre-expiry settlement read point (checkpoint
    /// initial, per-tranche reread, confiscate, releasable) and the
    /// admission liveness gate. A read/ABI failure bubbles up and reverts;
    /// it is neither a kill nor permission to release. The flag is NOT read
    /// on the at/after-deadline expiry branch (named exception, §2.2),
    /// while every pre-expiry settlement read above revalidates it live for
    /// the already-admitted listing. Admission-only validation (never
    /// rechecked at settlement) belongs to the trusted gauge validator
    /// (H3-A03), not to the kill flag.
    function _gaugeKilled(address gauge) private view returns (bool) {
        return ICurveGauge(gauge).is_killed();
    }

    /// @dev One computed split of one gross QUARTER: Votium takes the
    /// basis-point floor, VoteMarket the remainder. The same amounts are the
    /// single source of truth for which destinations are read or called —
    /// zero share means never read, never called, never approved — at
    /// prospective configuration validation, admission binding-readiness and
    /// frozen-record routing (H3-V02). The current constants make every
    /// interior basis-point leg positive, so amount-derived predicates match
    /// the historical bps predicates; split-bound validation stays first at
    /// both validation sites.
    function _quarterSplit(uint16 votiumBps) private pure returns (uint256 votiumAmount, uint256 voteMarketAmount) {
        votiumAmount = (QUARTER * uint256(votiumBps)) / BPS;
        voteMarketAmount = QUARTER - votiumAmount; // remainder to VoteMarket
    }

    /// @dev Route one matured quarter's gross split using this gauge's
    /// immutable snapshot. Every failure reverts the entire checkpoint
    /// (H3-M04).
    function _routeQuarter(address gauge, StoredListing storage rec, uint256 scheduledEpoch) private {
        (uint256 votiumAmount, uint256 voteMarketAmount) = _quarterSplit(rec.votiumBps);
        // Zero-amount destinations are skipped altogether (never called).
        if (votiumAmount > 0) _fundPlatform(gauge, rec.votium, scheduledEpoch, votiumAmount);
        if (voteMarketAmount > 0) _fundPlatform(gauge, rec.voteMarket, scheduledEpoch, voteMarketAmount);
    }

    /// @dev force-approve only that amount, deposit, require nonzero receipt
    /// and exact lister balance decrease, clear allowance to zero, then emit
    /// PlatformDeposit.
    function _fundPlatform(address gauge, address platform, uint256 scheduledEpoch, uint256 amount) private {
        uint256 balBefore = IERC20Minimal(crvUSD).balanceOf(address(this));
        SafeToken.forceApprove(crvUSD, platform, amount);
        bytes32 receipt = IIncentivePlatform(platform).deposit(gauge, scheduledEpoch, amount);
        if (receipt == bytes32(0)) revert PlatformReceiptMissing(platform);
        uint256 balAfter = IERC20Minimal(crvUSD).balanceOf(address(this));
        // Directional exact-delta check (CX-ADAPTER): direction first via
        // the shared outbound-delta predicate, then the exact debit amount,
        // so an opposite-direction observation surfaces through the named
        // error instead of an arithmetic Panic.
        if (!_exactOutboundDelta(balBefore, balAfter, amount)) revert PlatformDeltaMismatch(platform);
        SafeToken.forceApprove(crvUSD, platform, 0);
        emit PlatformDeposit(gauge, platform, scheduledEpoch, epochStart(block.timestamp), amount, receipt);
    }

    /// @dev Shared direction-first outbound-delta predicate for the two
    /// core debit checks (CX-ADAPTER, used by `_fundPlatform` and
    /// `_forfeit`): an observation moving the balance UP fails before any
    /// subtraction, and only an exact `-amount` delta passes. It is
    /// deliberately NOT equated to the inbound-credit comparison (which
    /// stays in addition form at the FeeDistributor boundary) nor to a
    /// baseline-equality check; each custody boundary keeps its own exact,
    /// named comparison and its own error.
    function _exactOutboundDelta(uint256 before_, uint256 after_, uint256 amount) private pure returns (bool) {
        if (after_ > before_) return false;
        return before_ - after_ == amount;
    }

    /// @dev Common safe FeeDistributor forfeiture routine, shared by BOTH
    /// triggers (`isExpiry` selects only the reason, terminal status and
    /// event; §6.1): `checkpoint`/`confiscate` have just dispatched either
    /// (Active, at/after deadline) or (Active, observed-true kill).
    /// POLICY: revert the entire forfeiture if safe accounting cannot
    /// complete in this transaction — retaining escrow is preferable to
    /// committing an unrecoverable allocation omission; a later best-effort
    /// retry cannot restore an already consumed delta. There is no
    /// skip-during-cooldown branch, no transfer-before-allocation terminal
    /// record, no pending-FD bucket, and no later retry that completes an
    /// already-committed transfer. A failed attempt leaves the record
    /// Active with original timestamps, full liability and no terminal
    /// event; the record nevertheless stays ineligible for venues after its
    /// deadline (H3-X04).
    function _forfeit(address gauge, bool isExpiry) private returns (uint256 amount) {
        StoredListing storage rec = _listings[gauge];
        address fd = feeDistributor;
        // Step 1: fixed FeeDistributor must remain a usable destination. An
        // unusable immutable FD CAN block completion indefinitely (H3-X04).
        if (fd.code.length == 0) revert DistributorUnusable();
        if (IFeeDistributor(fd).token() != crvUSD) revert DistributorUnusable();
        if (IFeeDistributor(fd).is_killed()) revert DistributorUnusable();

        // Step 2: the real allocation cursor must be FRESH, read BEFORE any
        // terminal effect or transfer: nonzero, not in the future, and
        // within the named coverage horizon `FD_ACCOUNTING_HORIZON_WEEKS`,
        // measured from the cursor's week floor — equivalently
        // now <= H = epochStart(t) + FD_ACCOUNTING_HORIZON_WEEKS * WEEK (the
        // first partial week consumes one of the allocator's bounded loop
        // iterations; `now == H` is permitted, `H + 1` is rejected). The
        // subtraction cannot underflow in this short-circuit order. The
        // bound mirrors the selected allocator's source loop
        // (docs/DEPLOYMENT-PINS.md re-verification records the runtime
        // bytes; the fixture model is contracts/mocks/
        // MockFeeDistributor.sol `_doCheckpointToken`). The caller rule
        // stays separate: as an ordinary non-admin caller the lister
        // additionally needs the allocator's public-checkpoint eligibility
        // (strict cooldown), which is availability, not coverage. Listing
        // age and FD cursor age are independent (H3-F02). This bound is
        // private forfeiture logic, not a public constant or getter.
        uint256 t = IFeeDistributor(fd).last_token_time();
        if (t == 0) revert DistributorUnusable();
        if (t > block.timestamp) revert DistributorUnusable();
        if (block.timestamp - epochStart(t) > FD_ACCOUNTING_HORIZON_WEEKS * WEEK) revert DistributorUnusable();

        // Step 3: effects before token interaction. The exact forfeitable
        // remainder is derived from the funded-quarter count directly,
        // independent of the status filter used by the public display
        // (CX-AMOUNT): both callers gate on Active before entering
        // `_forfeit`, so this equals the Active-only `_remaining`
        // observation here while the custody amount no longer routes
        // through the display's status predicate. Status/liability order is
        // unchanged, the terminal no-op guards stay at the call sites, and
        // the public Active-only `remaining` display is untouched.
        amount = FEE - _releasedAmount(rec.epochsReleased);
        uint256 receiptWeek = epochStart(block.timestamp);
        rec.status = isExpiry ? Status.Expired : Status.Confiscated;
        totalEscrow -= amount;

        // Step 4: exact direct transfer with two-sided delta verification.
        // The debit side uses the shared direction-first predicate (an
        // opposite-direction observation must surface through the named
        // error, never an arithmetic Panic); the credit side stays in
        // addition form — the two boundaries are deliberately not equated
        // (CX-ADAPTER). Never `FD.burn` from pooled core custody or
        // approval as a substitute for the transfer.
        uint256 listerBefore = IERC20Minimal(crvUSD).balanceOf(address(this));
        uint256 fdBefore = IERC20Minimal(crvUSD).balanceOf(fd);
        SafeToken.safeTransfer(crvUSD, fd, amount);
        uint256 listerAfter = IERC20Minimal(crvUSD).balanceOf(address(this));
        if (!_exactOutboundDelta(listerBefore, listerAfter, amount)) {
            revert ConfiscationDeltaMismatch();
        }
        uint256 fdAfter = IERC20Minimal(crvUSD).balanceOf(fd);
        if (fdAfter != fdBefore + amount) revert ConfiscationDeltaMismatch();

        // Step 5: mandatory atomic accounting in the SAME transaction: call
        // checkpoint_token directly, WITHOUT a swallowed revert and with no
        // pre-transfer checkpoint, then require the cursor at now and the
        // accounted balance equal to the distributor's actual custody;
        // otherwise DistributorUnusable. Read/decode failures also revert
        // the whole transaction. No false result is ever committed.
        IFeeDistributor(fd).checkpoint_token();
        if (IFeeDistributor(fd).last_token_time() != block.timestamp) revert DistributorUnusable();
        if (IFeeDistributor(fd).token_last_balance() != IERC20Minimal(crvUSD).balanceOf(fd)) {
            revert DistributorUnusable();
        }

        // Step 6: custody and accounting-success events, in this order.
        // Exactly one of `EscrowConfiscated`/`EscrowExpired` is the
        // completion signal for its trigger's escrow accounting (CX-MAINT):
        // it commits only after exact custody and both mandatory
        // postchecks. `receiptWeek` labels receipt/execution, not a promise
        // that every unit is credited to that one bucket or claimed by
        // voters. The accompanying `FeeCheckpointResult(true)` is retained
        // compatibility telemetry on the forfeiture path — the same event
        // name carries the separate, weaker best-effort maintenance meaning
        // when the standalone `checkpointFees()` wrapper emits it.
        if (isExpiry) {
            emit EscrowExpired(gauge, fd, amount, receiptWeek);
        } else {
            emit EscrowConfiscated(gauge, fd, amount, receiptWeek);
        }
        emit FeeCheckpointResult(true);
    }

    /// @dev Best-effort `checkpoint_token()` for the STANDALONE
    /// `checkpointFees()` maintenance path only (`_forfeit` performs
    /// mandatory accounting itself and never calls this helper). Canonical
    /// ordinary zero-delta maintenance is the direct FeeDistributor
    /// `checkpoint_token()` call; this wrapper is retained convenience.
    /// Catch a revert WITHOUT reverting anything else; emit its outcome. A
    /// standalone FeeCheckpointResult(true) means the upstream call
    /// returned, NOT that arbitrary stale pre-existing fees were fully
    /// allocated and NOT escrow-accounting success (that evidence is
    /// `EscrowConfiscated`/`EscrowExpired` from `_forfeit`).
    function _tryCheckpointToken() private returns (bool ok) {
        try IFeeDistributor(feeDistributor).checkpoint_token() {
            emit FeeCheckpointResult(true);
            ok = true;
        } catch {
            emit FeeCheckpointResult(false);
        }
    }
}
