// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {MockListingController} from "../../contracts/mocks/MockListingController.sol";
import {CurveGaugeLister} from "../../contracts/CurveGaugeLister.sol";

/// @dev Call shape the validator/module fixtures read off a candidate gauge:
/// the registry-authenticated gauge's own LP association and its self-asserted
/// factory. `factory()` is the gauge's CLAIM, never the product's authority:
/// the fixtures authenticate it only via the reciprocal proofs below
/// (plans/TRUSTEDFACTORY-PLAN.md §2.1).
interface IFactoryGaugeLike {
    function lp_token() external view returns (address);
    function factory() external view returns (address);
}

/// @dev The module-side reciprocal proof entry point, mirroring the pinned
/// validator's module surface `validateGauge(address,address,uint8)`
/// (0x641e688f, plan §2) — a LOCAL FIXTURE MODEL, not the deployed module.
interface IModuleLike {
    function validateGauge(address gauge, address factory, uint8 method) external view returns (bool);
}

/// @title AlwaysTrueTrustedValidator
/// @notice Disclosed HEALTHY CHECKER STAND-IN for the retained baseline
/// fixtures (plans/TRUSTEDFACTORY-PLAN.md §6): a code-bearing validator whose
/// `validateGauge` returns canonical true unconditionally. Supplying it to the
/// migrated constructor sites proves parameterization and keeps every old
/// downstream obligation reachable on its original path. It is NOT evidence
/// that a live non-factory gauge passes trust verification, and dedicated new
/// tests claiming actual trust verification must not use it.
contract AlwaysTrueTrustedValidator {
    function validateGauge(address) external pure returns (bool) {
        return true;
    }
}

/// @title NoSelectorValidator
/// @notice Code-bearing validator WITHOUT `validateGauge` and without any
/// fallback: the top-level read fails at dispatch ("missing function" case).
contract NoSelectorValidator {
    function unrelated() external pure returns (uint256) {
        return 1;
    }
}

/// @title TrustedFactoryModel
/// @notice FIXTURE model of a Curve factory exposing the reciprocal lookups
/// the pinned module authenticates against (H3-A02): `get_gauge(token)` for
/// methods 1/2, `gauge_for_vault(vault)` for method 3 and
/// `is_valid_gauge(gauge)` for method 4, each with per-key fault injection
/// so fault-vs-zero distinctions are executable. The previously pruned
/// `gauge_for_vault`/`is_valid_gauge` arms are RESTORED (HYBRID3 §8.1.2):
/// the new family witnesses have real consumers for methods 3 and 4.
/// Fixture setters are unrestricted test setup, not production authority.
contract TrustedFactoryModel {
    error FactoryLookupFailed();

    mapping(address => address) private _gauges;
    mapping(address => bool) private _revertGetGauge;
    mapping(address => address) private _vaultGauges;
    mapping(address => bool) private _revertVaultLookup;
    mapping(address => bool) private _validGauges;
    mapping(address => bool) private _revertValidRead;
    bool private _validMalformed;

    function setGauge(address token, address gauge) external {
        _gauges[token] = gauge;
    }

    /// @notice Fault injection: make the DIRECT lookup on `token` revert
    /// (rather than return zero), so the no-fallback rule is executable.
    function setGetGaugeRevert(address token, bool enabled) external {
        _revertGetGauge[token] = enabled;
    }

    function get_gauge(address token) external view returns (address) {
        if (_revertGetGauge[token]) revert FactoryLookupFailed();
        return _gauges[token];
    }

    /// @notice Method-3 (VAULT) reciprocal arm: binds a lending vault to its
    /// gauge. Zero means "no gauge for this vault" (rejection), a reversion
    /// is a read fault the validator collapses to false.
    function setGaugeForVault(address vault, address gauge) external {
        _vaultGauges[vault] = gauge;
    }

    function setVaultLookupRevert(address vault, bool enabled) external {
        _revertVaultLookup[vault] = enabled;
    }

    function gauge_for_vault(address vault) external view returns (address) {
        if (_revertVaultLookup[vault]) revert FactoryLookupFailed();
        return _vaultGauges[vault];
    }

    /// @notice Method-4 (FACTORY_IS_VALID_GAUGE) attestation arm: the
    /// selected root factory's own attestation of the gauge. Malformed mode
    /// returns a 31-byte truncated word; the module must treat anything but
    /// canonical true as rejection.
    function setValidGauge(address gauge, bool valid) external {
        _validGauges[gauge] = valid;
    }

    function setValidReadRevert(address gauge, bool enabled) external {
        _revertValidRead[gauge] = enabled;
    }

    function setValidMalformed(bool enabled) external {
        _validMalformed = enabled;
    }

    function is_valid_gauge(address gauge) external view returns (bool) {
        if (_revertValidRead[gauge]) revert FactoryLookupFailed();
        if (_validMalformed) {
            uint256 value = _validGauges[gauge] ? 1 : 0;
            assembly {
                mstore(0, value)
                return(1, 31)
            }
        }
        return _validGauges[gauge];
    }
}

/// @title GaugeValidationModuleModel
/// @notice FIXTURE model of the four GaugeValidationModuleV1 reciprocal
/// proofs (H3-A02): (1) DIRECT_LP, (2) DIRECT_OR_POOL_LP with the strict
/// successful-zero-only minter fallback, (3) VAULT (nonzero reported
/// LP/vault plus the reciprocal `gauge_for_vault` binding) and (4)
/// FACTORY_IS_VALID_GAUGE (canonical-true factory attestation, with NO
/// lp_token()/child_gauge()/pool/L2 dependency). The pruned method 3/4 arms
/// are RESTORED (HYBRID3 §8.1.2). A failed/malformed method-2 first lookup
/// NEVER permits fallback; underlying read faults propagate to the
/// validator's collapse-to-false catch.
contract GaugeValidationModuleModel {
    function validateGauge(address gauge, address factory, uint8 method) external view returns (bool) {
        if (method == 1 || method == 2) {
            // The LP read is family-specific: only methods 1/2 touch it. A
            // reverting LP read propagates to the validator catch (never a
            // silent false-positive path).
            address lp = IFactoryGaugeLike(gauge).lp_token();
            if (lp == address(0)) return false; // LP-only methods require a nonzero reported LP
            if (method == 1) {
                // DIRECT_LP: the factory's reverse association must equal the
                // candidate. A lookup fault propagates to the validator catch.
                return TrustedFactoryModel(factory).get_gauge(lp) == gauge;
            }
            // DIRECT_OR_POOL_LP: a successful NONZERO first response must
            // equal the candidate; ONLY a successful ZERO response permits
            // lp.minter() -> pool -> factory.get_gauge(pool).
            (bool ok, bytes memory data) = factory.staticcall(abi.encodeCall(TrustedFactoryModel.get_gauge, (lp)));
            if (!ok || data.length != 32) {
                return false; // failed/malformed first read: no fallback
            }
            uint256 direct = abi.decode(data, (uint256));
            if (direct != 0) {
                return direct == uint256(uint160(gauge));
            }
            (bool okM, bytes memory dataM) = lp.staticcall(abi.encodeWithSignature("minter()"));
            if (!okM || dataM.length != 32) {
                return false;
            }
            uint256 pool = abi.decode(dataM, (uint256));
            (bool okP, bytes memory dataP) =
                factory.staticcall(abi.encodeCall(TrustedFactoryModel.get_gauge, (address(uint160(pool)))));
            if (!okP || dataP.length != 32) {
                return false;
            }
            return abi.decode(dataP, (uint256)) == uint256(uint160(gauge));
        }
        if (method == 3) {
            // VAULT: nonzero gauge.lp_token()->vault, then the reciprocal
            // gauge_for_vault(vault)==gauge. This binds the lending vault to
            // its gauge; it does not authenticate a MetaRegistry pool or
            // reconstruct its AMM's coins.
            address vault = IFactoryGaugeLike(gauge).lp_token();
            if (vault == address(0)) return false;
            return TrustedFactoryModel(factory).gauge_for_vault(vault) == gauge;
        }
        if (method == 4) {
            // FACTORY_IS_VALID_GAUGE: the selected root factory's attestation
            // scope only. NO lp_token()/child_gauge()/pool/L2 code dependency:
            // the candidate needs no LP ABI at all on this route. Anything
            // but canonical true (false, malformed, fault) rejects.
            (bool ok, bytes memory data) =
                factory.staticcall(abi.encodeCall(TrustedFactoryModel.is_valid_gauge, (gauge)));
            if (!ok || data.length != 32) {
                return false;
            }
            return abi.decode(data, (uint256)) == 1;
        }
        // Any other method (including 0 = disabled) resolves to false.
        return false;
    }
}

/// @title ConfigurableTrustedValidator
/// @notice FIXTURE model of the pinned GaugeValidator core (plan §2.1: gauge
/// code -> gauge.factory() -> nonzero factory policy -> module reciprocal
/// proof). Internal dependency faults collapse to false; the top-level fault
/// menu below is used ONLY to exercise the product's read-fault normalization
/// (plan §3.3/§5.1 CheckerReadFaultsFailClosed) and is disclosed as fault
/// injection, never as a happy path. NOT the deployed validator: live factory
/// semantics are certified by the fork identities.
contract ConfigurableTrustedValidator {
    error CheckerFault();
    error UnexpectedArgument();

    enum TopFault {
        None,
        Revert,
        Empty,
        OneByte,
        ThirtyOneByte,
        TrueWithTail, // 64 bytes: canonical true word plus tail
        Word2, // noncanonical bool word
        MaxUint // word = 2**256 - 1
    }

    struct Policy {
        address module;
        uint8 method;
    }

    mapping(address => Policy) private _policies;
    TopFault private _fault;
    bool private _rejectAll;
    bool private _gateArmed;
    address private _gateArg;

    /// @notice Unrestricted fixture wiring: the policy configured for a
    /// factory the candidate gauges claim.
    function setPolicy(address factory, address module, uint8 method) external {
        _policies[factory] = Policy(module, method);
    }

    function setTopFault(TopFault fault_) external {
        _fault = fault_;
    }

    /// @notice Canonical-false mode (external dependency "returns false"
    /// case, including underlying faults the real validator collapses).
    function setRejectAll(bool enabled) external {
        _rejectAll = enabled;
    }

    /// @notice Argument gate: when armed, validateGauge accepts EXACTLY
    /// `onlyArg` and reverts on every other argument, so the witness can pin
    /// the single argument the product passes (plan §5.1 exact-target cells).
    function setArgumentGate(bool enabled, address onlyArg) external {
        _gateArmed = enabled;
        _gateArg = onlyArg;
    }

    function validateGauge(address gauge) external view returns (bool) {
        TopFault fault = _fault;
        if (fault == TopFault.Revert) revert CheckerFault();
        if (fault == TopFault.Empty) {
            assembly {
                return(0, 0)
            }
        }
        if (fault == TopFault.OneByte) {
            assembly {
                mstore(0, 1)
                return(0, 1)
            }
        }
        if (fault == TopFault.ThirtyOneByte) {
            assembly {
                mstore(0, 1)
                return(1, 31)
            }
        }
        if (fault == TopFault.TrueWithTail) {
            assembly {
                mstore(0, 1)
                mstore(32, 0xB00B)
                return(0, 64)
            }
        }
        if (fault == TopFault.Word2) {
            assembly {
                mstore(0, 2)
                return(0, 32)
            }
        }
        if (fault == TopFault.MaxUint) {
            assembly {
                mstore(0, not(0))
                return(0, 32)
            }
        }
        if (_gateArmed && gauge != _gateArg) revert UnexpectedArgument();
        if (_rejectAll) {
            return false;
        }
        if (gauge.code.length == 0) {
            return false; // zero/absent candidate has no factory to authenticate
        }
        address claimedFactory;
        try IFactoryGaugeLike(gauge).factory() returns (address f) {
            claimedFactory = f;
        } catch {
            return false; // unusable factory claim collapses to false
        }
        if (claimedFactory == address(0)) {
            return false; // zero factory: rejected
        }
        Policy memory p = _policies[claimedFactory];
        if (p.module == address(0) || p.method == 0 || p.method > 4) {
            return false; // no configured policy / disabled / unsupported method
        }
        try IModuleLike(p.module).validateGauge(gauge, claimedFactory, p.method) returns (bool verdict) {
            return verdict;
        } catch {
            return false; // underlying proof fault collapses to false, like the real validator
        }
    }
}

/// @title PreAdmissionObservingValidator
/// @notice Test-only ORDERING witness (S04; complete-observation form per
/// CX-TRUST): while answering the admission `validateGauge` read, it
/// directly OBSERVES the candidate's COMPLETE public `getListing` record and
/// the core's aggregate liability on the armed core. Status and aggregate
/// alone do not distinguish other already-written fields, so the witness
/// compares the whole-listing keccak against the armed expectation and
/// separately observes `totalEscrow`; acceptance is canonical true only while
/// BOTH match the armed world. Post-revert snapshot equality alone does not
/// prove the read preceded the writes; a mutant that moves the trust read
/// after the StoredListing/totalEscrow writes makes the honest call observe
/// post-write state (a record hash or liability that matches only the
/// complementary world), return canonical false and revert UntrustedGauge.
/// Any argument other than the armed gauge reverts, pinning the exact call
/// argument. Runs inside the core's staticcall frame: it observes only and
/// writes nothing. Disclosed fixture control, never a product dependency.
contract PreAdmissionObservingValidator {
    error UnexpectedArgument();

    CurveGaugeLister private _core;
    address private _gauge;
    bytes32 private _expectedListingHash;
    uint256 private _expectedEscrow;
    bool private _armed;

    /// @notice Arm the mid-read observation: the candidate gauge, the core
    /// to observe, the keccak of the COMPLETE expected `getListing`
    /// observation AT READ TIME (all-zero Unlisted record for the honest
    /// pre-write world; the full written record for the complementary
    /// post-write world — faithfully represented, never read back from the
    /// implementation being tested), and the totalEscrow value that must
    /// still hold AT READ TIME (0 before any paid admission; a
    /// mutant-visible value is armed by the adversarial control cell).
    function arm(address core_, address gauge_, bytes32 expectedListingHash_, uint256 expectedEscrow_) external {
        _core = CurveGaugeLister(core_);
        _gauge = gauge_;
        _expectedListingHash = expectedListingHash_;
        _expectedEscrow = expectedEscrow_;
        _armed = true;
    }

    function validateGauge(address gauge) external view returns (bool) {
        require(_armed, "not armed");
        if (gauge != _gauge) revert UnexpectedArgument();
        // Complete candidate record comparison (CX-TRUST): any already-
        // written field — not just status — makes the hash differ.
        if (keccak256(abi.encode(_core.getListing(gauge))) != _expectedListingHash) {
            return false; // a listing write already preceded the trust read
        }
        // Aggregate liability observed SEPARATELY from the record.
        if (_core.totalEscrow() != _expectedEscrow) {
            return false; // an escrow write already preceded the trust read
        }
        return true;
    }
}

/// @title FactoryClaimGauge
/// @notice Gauge fixture that self-asserts a factory (the plan §2.1 claim the
/// validator must authenticate, never trust). `factoryReadReverts` models the
/// legacy gauge with no usable `factory()`.
contract FactoryClaimGauge {
    error FactoryReadFault();

    address public lp_token;
    bool public is_killed;
    address private _factory;
    bool private _factoryReadReverts;

    constructor(address lp_, address factory_) {
        lp_token = lp_;
        _factory = factory_;
    }

    function factory() external view returns (address) {
        if (_factoryReadReverts) revert FactoryReadFault();
        return _factory;
    }

    function setKilled(bool killed) external {
        is_killed = killed;
    }

    function setFactory(address factory_) external {
        _factory = factory_;
    }

    function setFactoryReadReverts(bool enabled) external {
        _factoryReadReverts = enabled;
    }
}

/// @title LegacyLpToken
/// @notice Distinct-LP fixture: its OWN token contract, separate from the
/// pool, carrying `minter() -> pool` for the method-2 fallback route
/// (H3-A02). Keeps the two-crypto legacy shape from relabeling the LP as
/// the pool.
contract LegacyLpToken {
    address public minter;

    constructor(address minter_) {
        minter = minter_;
    }
    // CX-MOCK-PRUNE: the unused `setMinter` fixture setter was removed after
    // confirming no retained witness in the bound inventory calls it; the
    // constructor-established minter keeps the two-crypto legacy shape.
}

/// @title RootAttestationGauge
/// @notice Method-4 (root family) gauge fixture: exposes ONLY `factory()`,
/// `is_killed()` and the fixture setters. It deliberately has NO
/// `lp_token()`, `child_gauge()`, pool or L2 ABI at all, so the pinned
/// validator's FACTORY_IS_VALID_GAUGE route and the lister core are both
/// proven free of any LP accessor requirement on the root path (H3-A02
/// method 4): a core that still called `lp_token` on every admitted gauge
/// would hit a missing selector here, not pass silently.
contract RootAttestationGauge {
    error FactoryReadFault();

    bool public is_killed;
    address private _factory;
    bool private _factoryReadReverts;

    constructor(address factory_) {
        _factory = factory_;
    }

    function factory() external view returns (address) {
        if (_factoryReadReverts) revert FactoryReadFault();
        return _factory;
    }

    function setKilled(bool killed) external {
        is_killed = killed;
    }

    function setFactory(address factory_) external {
        _factory = factory_;
    }

    function setFactoryReadReverts(bool enabled) external {
        _factoryReadReverts = enabled;
    }
}

/// @title PoisonAddController
/// @notice Test-local controller whose `add_gauge` reverts with a DISTINCT
/// sentinel while every other routine (membership, weights, reads) stays
/// honest — the independent effect-path poison for the plan §5.1 snapshot
/// contract's ordering cells.
contract PoisonAddController is MockListingController {
    error PoisonedAdd();

    bool private _poisonAdd;

    constructor(address dao_, int128 gaugeTypeCount_) MockListingController(dao_, gaugeTypeCount_) {}

    function setPoisonAdd(bool enabled) external {
        _poisonAdd = enabled;
    }

    function add_gauge(address gauge, int128 gaugeType, uint256 weight) public override {
        if (_poisonAdd) revert PoisonedAdd();
        super.add_gauge(gauge, gaugeType, weight);
    }
}
