// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @notice Core-facing gauge liveness getter used at admission and as the
/// pre-expiry settlement kill oracle. No storage. The core has no LP-token
/// prerequisite: root-gauge and lending-vault families are authenticated by
/// the pinned validator's factory-led reciprocal proof, and family-specific
/// LP/factory probes (lp_token, minter, get_gauge, gauge_for_vault,
/// is_valid_gauge) belong to the validator proof and the test interfaces,
/// NOT to a new core prerequisite. Do not call `lp_token` on every admitted
/// gauge. Root/child cross-chain handling is out of scope: direct
/// registration of an arbitrary L2 child address is not admitted on chain 1.
interface ICurveGauge {
    /// @notice Reject a gauge already disabled at admission. Before the
    /// twelve-week deadline this same getter is the ONLY settlement kill
    /// oracle: observed true forfeits the unspent remainder to the fixed
    /// crvUSD FeeDistributor; controller weight is never consulted and
    /// emissions are never the kill signal. At/after the deadline the
    /// expiry trigger dispatches without any gauge read (the named
    /// exception), so an unavailable gauge ABI cannot veto forfeiture (see
    /// the core `checkpoint`/`confiscate`/`releasable` dispatch and
    /// docs/CURVE-PROPOSAL.md "Kill and confiscation").
    function is_killed() external view returns (bool);
}
