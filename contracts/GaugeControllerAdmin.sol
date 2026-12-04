// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title ICanonicalController
/// @notice Narrow local declaration of the fixed upstream GaugeController ABI
/// this router actually uses (H3 §4). Declared locally: the product has ZERO
/// import statements and no external Solidity dependency.
/// `add_gauge(address,int128,uint256)`, `gauge_types(address)` and
/// `n_gauge_types()` agree with the product dependency subset in
/// contracts/interfaces/IListingController.sol; the admin entries mirror the
/// real controller's two-step ownership mechanics that R mediates. The
/// router-local `admin()` read is retired with the redundant incumbency
/// precheck (H3-R04): canonical C gates its own admin mutators, so no
/// production consumer reads C.admin from R (witnesses observe incumbency
/// through their own canonical read interfaces).
interface ICanonicalController {
    function future_admin() external view returns (address);
    function commit_transfer_ownership(address successor) external;
    function apply_transfer_ownership() external;
    function add_gauge(address gauge, int128 gaugeType, uint256 weight) external;
    function gauge_types(address gauge) external view returns (int128);
    function n_gauge_types() external view returns (int128);
}

/// @title GaugeControllerAdmin
/// @notice Fixed-authority Curve DAO controller router (role R): an immutable
/// pinned canonical GaugeController C and an immutable Curve DAO executor D.
/// Only D grants/revokes adders, invokes generic controller execution, and
/// initiates or completes the two-step C-administration handback. Retirement
/// (a successful router-mediated handback apply) PERMANENTLY CLOSES DELEGATED
/// ADMISSION ONLY: it never silences D. After retirement D retains add/type/
/// weight administration, generic execution against C, and the same strict
/// typed/mediated commit/apply state machine, including a fresh onward
/// handback — this router can never be stranded as a mute admin while it is
/// canonical C admin (H3-R01). Revocation is permanent (no revival API);
/// `isAdder` reports the stored flag, not current effective capability.
/// R is never a funds holder: every call to C is an ordinary zero-value
/// CALL, nothing is payable, and there is no receive/fallback, deposit,
/// withdrawal, rescue or approval surface.
/// @dev Redundancy posture (H3-R04/R05): the router keeps no incumbency
/// precheck, no commit/apply outcome postchecks and no router-local
/// reentrancy lock — its only external execution target is the immutable,
/// nonproxy canonical C. It keeps fresh, matched, strictly validated
/// nominations and mediated ownership selectors. Normative specification:
/// the owner-held HYBRID3 specification (§4 table is binding); the
/// candidate-bound conformance evidence package is owner-held and producible
/// on demand; this header is a reference, not an independent authority.
contract GaugeControllerAdmin {
    // ------------------------------------------------------------------
    // Storage and construction (H3 §1.1.2)
    // ------------------------------------------------------------------

    /// @notice Immutable pinned canonical controller C. Embedded in the
    /// runtime code as an immutable; no storage slot; never changes.
    address public immutable controller;
    /// @notice Immutable explicit DAO executor D supplied at construction.
    /// Never derived from msg.sender/tx.origin; never changes.
    address public immutable dao;

    /// @notice Delegated adder flags. Slot 0; key location
    /// keccak256(abi.encode(key,uint256(0))). Only D writes them; a flag is
    /// history, not a promise of present capability after retirement:
    /// effective non-D addition requires `!retired && isAdder(a)` plus
    /// canonical C's own authorization of R (H3-R01).
    mapping(address => bool) public isAdder;
    /// @notice Local fresh-commit nomination required for apply (the raw
    /// controller's future_admin is stale after seating). Slot 1, offset 0.
    address public pendingControllerAdmin;
    /// @notice Permanent lifecycle latch: becomes true only on a successful
    /// handback apply and is never cleared. It closes the delegated add lane
    /// and positive grants; it never gates DAO execute, typed handback or
    /// DAO add. No revival API exists. Slot 1, offset 20.
    bool public retired;

    // ------------------------------------------------------------------
    // Errors (exact names/types; upstream reverts bubble unwrapped)
    // ------------------------------------------------------------------

    error InvalidController(address controller);
    error NoCode(address target);
    error InvalidDao(address dao);
    error NotDao(address caller);
    error NotAdder(address caller);
    error Retired();
    error InvalidAdder(address adder);
    error InvalidSuccessor(address successor);
    error NoPendingTransfer();
    error PendingAdminMismatch(address expected, address actual);
    error InvalidOwnershipCalldata();

    // ------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------

    event AdderSet(address indexed adder, bool enabled);
    event GaugeAdded(address indexed caller, address indexed gauge, int128 gaugeType, uint256 weight);
    /// @notice Generic-execute audit record. Hashes of the full input and
    /// returned byte arrays; NOT a governance approval, fee receipt or
    /// emissions event. The raw controller emits its own events.
    event Executed(bytes4 indexed selector, bytes32 calldataHash, bytes32 returndataHash);
    event ControllerTransferCommitted(address indexed successor);
    event ControllerTransferApplied(address indexed successor);

    // ------------------------------------------------------------------
    // Modifiers (authority first, then delegated-lane lifecycle)
    // ------------------------------------------------------------------

    modifier onlyDao() {
        if (msg.sender != dao) revert NotDao(msg.sender);
        _;
    }

    /// @dev add_gauge entry gate: D itself, or an address with a live grant
    /// while the delegated lane is open. AUTHORITY GATES PRECEDE LIFECYCLE
    /// CHECKS (H3-R01): an ungranted caller always reaches its NotAdder
    /// authority rejection first; a stored-true grant meets the Retired
    /// lifecycle gate only once its authority is established. After
    /// retirement a stored-true grant is inert: its add reverts Retired
    /// (effective non-D addition requires `!retired && isAdder(a)` plus
    /// canonical C's own authorization of R). Read-through functions are
    /// deliberately NOT gated.
    modifier onlyDaoOrAdder() {
        if (msg.sender != dao) {
            if (!isAdder[msg.sender]) revert NotAdder(msg.sender);
            if (retired) revert Retired();
        }
        _;
    }

    /// @notice Pin the immutable controller C and DAO D. Parameters are
    /// explicitly supplied, never derived; deployment precedes installation
    /// — no requirement that C.admin()==R here. No auto-grants, no token
    /// calls, no authority transfer.
    constructor(address controller_, address dao_) {
        if (controller_ == address(0) || controller_ == address(this)) revert InvalidController(controller_);
        if (controller_.code.length == 0) revert NoCode(controller_);
        if (dao_ == address(0) || dao_ == address(this) || dao_ == controller_) revert InvalidDao(dao_);
        controller = controller_;
        dao = dao_;
    }

    // ------------------------------------------------------------------
    // Delegated adder administration
    // ------------------------------------------------------------------

    /// @notice D-only grant/revoke of the raw-add capability. Usable before
    /// seating but after deployment. Writes the flag and emits AdderSet even
    /// when the value is unchanged; 0/R/C/D are rejected before any effect.
    /// @dev Lifecycle narrowing (H3-R01): an attempted POSITIVE grant after
    /// retirement reverts Retired with no effect; revocation remains allowed
    /// for cleanup (it performs no C call). Stale grants left set before a
    /// handback stay inert forever — reseating R as canonical C admin cannot
    /// revive them, and there is no `unretire`, reset, grant epoch or
    /// automatic revival.
    function grant(address adder, bool enabled) external onlyDao {
        if (enabled && retired) revert Retired();
        if (adder == address(0) || adder == address(this) || adder == controller || adder == dao) {
            revert InvalidAdder(adder);
        }
        isAdder[adder] = enabled;
        emit AdderSet(adder, enabled);
    }

    // ------------------------------------------------------------------
    // Lister-facing add path
    // ------------------------------------------------------------------

    /// @notice The only adder-gated entry: D, or a granted adder while the
    /// delegated lane is open, may drive the synchronous controller
    /// addition. No type/weight clamp, fee, validator, pool, pause, gauge-code
    /// or registry policy is added by R: arguments reach C exactly as
    /// supplied (a grant is the full raw-add capability, including any
    /// controller-valid initial weight). D retains independent addition/
    /// type/weight administration even after retirement; the canonical
    /// controller itself gates its admin mutators, so a non-incumbent R's
    /// forwarded call reverts with C's own bytes (H3-R04). R never
    /// fabricates the event: GaugeAdded is emitted only after C returns
    /// successfully.
    function add_gauge(address gauge, int128 gaugeType, uint256 weight) external onlyDaoOrAdder {
        ICanonicalController(controller).add_gauge(gauge, gaugeType, weight);
        emit GaugeAdded(msg.sender, gauge, gaugeType, weight);
    }

    // ------------------------------------------------------------------
    // Canonical read-through (public, lock-free, retire-proof)
    // ------------------------------------------------------------------

    /// @notice Typed STATICCALL read-through to C. Preserves a valid stored
    /// zero and the exact upstream revert bytes for absence; a malformed
    /// upstream return reverts and never fabricates membership.
    function gauge_types(address gauge) external view returns (int128) {
        return ICanonicalController(controller).gauge_types(gauge);
    }

    /// @notice Typed read-through of C's canonical exclusive type bound. No
    /// local cache or shadow registry.
    function n_gauge_types() external view returns (int128) {
        return ICanonicalController(controller).n_gauge_types();
    }

    // ------------------------------------------------------------------
    // Generic controller execution
    // ------------------------------------------------------------------

    /// @notice D-only arbitrary execution against the IMMUTABLE pinned C
    /// only: the ABI carries just `bytes` — no target, no value — and the
    /// sole CALL destination is C, never R. Ownership selectors are mediated
    /// into the SAME commit/apply state machine as the typed methods (no raw
    /// ownership escape); canonical encodings only. All other payloads reach
    /// C unchanged and keep C's exact return or failure bytes; an input
    /// shorter than four bytes uses selector=0 for Executed. Executed fires
    /// only on success. Available before AND after retirement: DAO control
    /// is never silenced (H3-R01 table).
    function execute(bytes calldata data) external onlyDao returns (bytes memory result) {
        bytes4 selector = data.length >= 4 ? bytes4(data[:4]) : bytes4(0);
        if (selector == ICanonicalController.commit_transfer_ownership.selector) {
            if (data.length != 36) revert InvalidOwnershipCalldata();
            uint256 word = abi.decode(data[4:], (uint256));
            if (word > type(uint160).max) revert InvalidOwnershipCalldata();
            _commit(address(uint160(word)));
            result = "";
        } else if (selector == ICanonicalController.apply_transfer_ownership.selector) {
            if (data.length != 4) revert InvalidOwnershipCalldata();
            _apply();
            result = "";
        } else {
            bool ok;
            (ok, result) = controller.call(data);
            if (!ok) {
                // Bubble C's failure bytes exactly, including an empty revert.
                assembly ("memory-safe") {
                    revert(add(result, 32), mload(result))
                }
            }
        }
        emit Executed(selector, keccak256(data), keccak256(result));
    }

    // ------------------------------------------------------------------
    // Typed two-step handback
    // ------------------------------------------------------------------

    /// @notice D-only nomination of the next C administrator. Transfers
    /// C-administration, never ownership of R (there is none to transfer).
    /// Strictly validated (H3-R03): zero, R itself and C itself are rejected
    /// mechanically; the canonical C would accept those nominations, so this
    /// is R's own protection, not an upstream duplicate. An invalid commit
    /// reverts without erasing or replacing an existing valid local or
    /// canonical nomination, and there is no zero-commit "cancellation"
    /// exception.
    function commit_transfer_ownership(address successor) external onlyDao {
        _commit(successor);
    }

    /// @notice D-only completion of the nominated handback. The INCUMBENT R
    /// calls C.apply (not the pending successor); success permanently closes
    /// the delegated add lane. The same strict state machine remains fully
    /// available after retirement for a fresh onward handback, including
    /// after R is canonically reseated (H3-R02).
    function apply_transfer_ownership() external onlyDao {
        _apply();
    }

    // ------------------------------------------------------------------
    // Internal shared routines (no second lock, no self-call)
    // ------------------------------------------------------------------

    /// @dev Shared commit for typed and mediated execute paths, identical
    /// before and after retirement. Validate the successor, then call C,
    /// then store the fresh local nomination and emit. Any raw failure rolls
    /// back BOTH local and C effects and logs (same transaction). No
    /// post-call `future_admin` readback: this exact deterministic pinned C
    /// writes the nomination without an intervening mutating callback, so
    /// the readback was a redundant postcheck (H3-R04); the successful
    /// transition is asserted independently by unit/fork governance
    /// witnesses.
    function _commit(address successor) private {
        if (successor == address(0) || successor == address(this) || successor == controller) {
            revert InvalidSuccessor(successor);
        }
        ICanonicalController(controller).commit_transfer_ownership(successor);
        pendingControllerAdmin = successor;
        emit ControllerTransferCommitted(successor);
    }

    /// @dev Shared apply for typed and mediated execute paths, identical
    /// before and after retirement. The local fresh nomination is required:
    /// C.future_admin is stale after seating and is NOT proof of a fresh
    /// commit. The retained PRE-apply check binds the selected local
    /// lifecycle: local pending must be nonzero AND equal to canonical
    /// future_admin. Clear local pending and latch retirement BEFORE the
    /// external apply so a reentrant view of the finalizing state sees
    /// Retired; emit only after C returns. Any revert rolls retirement,
    /// nomination, controller state and logs back together. No post-apply
    /// admin readback: the redundant deterministic apply-side postcheck is
    /// retired (H3-R04), and the successful admin transition is asserted
    /// independently by witnesses.
    function _apply() private {
        address successor = pendingControllerAdmin;
        if (successor == address(0)) revert NoPendingTransfer();
        address future = ICanonicalController(controller).future_admin();
        if (future != successor) revert PendingAdminMismatch(successor, future);
        pendingControllerAdmin = address(0);
        retired = true;
        ICanonicalController(controller).apply_transfer_ownership();
        emit ControllerTransferApplied(successor);
    }
}
