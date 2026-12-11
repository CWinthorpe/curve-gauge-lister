// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {GaugeControllerAdmin} from "../../contracts/GaugeControllerAdmin.sol";
import {DeployPinsBase, ICanonicalControllerReads, IRouterReads} from "./DeployPinsBase.sol";

/// @title DeployRouterR — separately packaged router (role R) deployment
/// @notice The h3deploy package ships R OUTSIDE the lister/adapter batch.
/// Cited authority: docs/DEPLOYMENT-PINS.md §Production controller
/// composition — "The router is candidate product, not a deployment claim",
/// "R's implementation is provided at this commit; its production address
/// selection, deployment, independent review and actual grants remain
/// OPEN", "Deployment operator identity, deploy nonce/salt, R address,
/// adapter owners' binding transactions ... stay OPEN obligations; supplying
/// them is separately authorized work, not this document", and "This
/// documentation specifies the separate dependency but authorizes no router
/// implementation or broadcast." docs/OPERATIONS.md step 4 sequences R
/// before L: "After R's implementation and installation package are reviewed
/// and approved, deploy/verify R with fixed C target and exclusive D
/// control before constructing L with controller_=R."
/// @dev Pre-seat rehearsal requirement (docs/OPERATIONS.md "Router-control
/// response" / "Complete pre-apply rehearsal"): before ANY seating vote
/// becomes executable, the exact install script, both lister lanes, the
/// independent D route, revocation, the R→C commit/apply handback to D,
/// canonical reseating of the retired router and a fresh onward handback
/// must be rehearsed on an isolated fork with the SELECTED production
/// deployment bytecode, including the interrupted-between-steps rollback
/// and nominee replacement; then the fork is discarded. This script encodes
/// that obligation as an explicit operator confirmation gate: `run()`
/// refuses unless ROUTER_PRESEAT_REHEARSAL_CONFIRMED=true, which the
/// operator may set only after the rehearsal package exists. It never
/// seats, grants, commits or applies anything on C: seating is the
/// incumbent D's two-step governance action, separately authorized.
/// @dev Selected-(C,D) predeployment duties (OPERATIONS "Router-control
/// response"): the approved operator creates R with constructor
/// (controller_, dao_) equal to the pinned C and D; the address is
/// recomputed from the actual sender/nonce; creation and runtime bytes are
/// re-verified INCLUDING embedded immutables (getter readbacks plus the two
/// 20-byte literals located in the runtime); `docs/ABI.md` layout is
/// checked; pendingControllerAdmin()==0, retired()==false, no grants beyond
/// the approved set. There is no D-originated factory creation for R.

contract DeployRouterR is DeployPinsBase {
    event Step(uint256 indexed seq, string what, address at);
    event Note(string line);
    /// @notice Informational readback of C's future_admin: apply does not
    /// clear that slot, so a stale nomination is not proof of a pending
    /// transfer (DEPLOYMENT-PINS verified live baseline); a non-D value
    /// must be reset by D via commit_transfer_ownership(D) (pre-seat
    /// rollback reset) before any seating vote.
    event FutureAdminReadback(address futureAdmin);

    uint256 public stepSeq;
    address public lastRouter;

    /// @notice Read-only re-verification of the router's own pins: chain,
    /// C code + incumbent-D administration, D nonzero and distinct.
    function check() external {
        Pins memory p = loadPins();
        _verifyC(p);
        emit Note("h3deploy router check: canonical C posture verified; R remains UNSELECTED until deployed here");
    }

    /// @notice Path-parameterized variant of `check()`.
    function checkFrom(string memory path) external {
        Pins memory p = _loadPinsFrom(path);
        _verifyC(p);
    }

    /// @notice Broadcast-capable entry (later, separately authorized):
    /// deploys R with the pinned (C, D), gated on the pre-seat rehearsal
    /// confirmation.
    function run() public {
        Pins memory p = loadPins();
        _verifyC(p);
        _deployR(p);
    }

    /// @notice Path-parameterized variant of `run()`.
    function runFrom(string memory path) external {
        Pins memory p = _loadPinsFrom(path);
        _verifyC(p);
        _deployR(p);
    }

    function _deployR(Pins memory p) internal {
        require(
            keccak256(bytes(vm.envOr("ROUTER_PRESEAT_REHEARSAL_CONFIRMED", "false"))) == keccak256(bytes("true")),
            "h3deploy: HOLD - complete the OPERATIONS Complete pre-apply rehearsal on the selected production bytecode first, then set ROUTER_PRESEAT_REHEARSAL_CONFIRMED=true"
        );
        require(!p.routerSelected, "h3deploy: router already selected in pins - this package deploys R exactly once");

        vm.broadcast();
        GaugeControllerAdmin r = new GaugeControllerAdmin(p.canonicalController, p.owner);
        lastRouter = address(r);
        stepSeq = 1;
        _step("deploy_router", address(r));

        // Initial-state readbacks (DEPLOYMENT-PINS verification bindings).
        IRouterReads rr = IRouterReads(address(r));
        require(rr.controller() == p.canonicalController, "h3deploy: router controller readback");
        require(rr.dao() == p.owner, "h3deploy: router dao readback");
        require(rr.pendingControllerAdmin() == address(0), "h3deploy: router pending admin nonzero");
        require(!rr.retired(), "h3deploy: router retired at deployment");
        _step("readback_router_initial_state", address(r));

        string memory receiptPath = vm.envOr("ROUTER_RECEIPT_FILE", "");
        if (bytes(receiptPath).length > 0) {
            vm.writeFile(
                receiptPath,
                string(
                    abi.encodePacked(
                        "{\n",
                        '  "router": "',
                        vm.toString(address(r)),
                        '",\n',
                        '  "controller": "',
                        vm.toString(p.canonicalController),
                        '",\n',
                        '  "dao": "',
                        vm.toString(p.owner),
                        '",\n',
                        '  "constructorArgs": "',
                        _hex(abi.encode(p.canonicalController, p.owner)),
                        '"\n',
                        "}"
                    )
                )
            );
            emit Note("h3deploy: router receipt written");
        }
    }

    function _verifyC(Pins memory p) internal {
        _requireChain(p);
        require(p.canonicalController != address(0), "h3deploy: pins canonicalController zero");
        require(p.owner != address(0), "h3deploy: pins owner zero");
        require(p.canonicalController != p.owner, "h3deploy: C == D is invalid");
        require(p.canonicalController.code.length > 0, "h3deploy: pin no code canonicalController C");
        // Incumbent administration at the connected block: seating R is
        // D's two-step action from this posture (DEPLOYMENT-PINS W2).
        require(
            ICanonicalControllerReads(p.canonicalController).admin() == p.owner,
            "h3deploy: C admin is not the incumbent DAO org"
        );
        emit FutureAdminReadback(ICanonicalControllerReads(p.canonicalController).future_admin());
    }

    function _step(string memory what, address at) internal {
        emit Step(stepSeq, what, at);
        stepSeq += 1;
    }

    function _hex(bytes memory data) internal pure returns (string memory out) {
        bytes16 alphabet = "0123456789abcdef";
        bytes memory buf = new bytes(2 + data.length * 2);
        buf[0] = "0";
        buf[1] = "x";
        for (uint256 i = 0; i < data.length; i++) {
            buf[2 + i * 2] = alphabet[uint8(data[i]) >> 4];
            buf[3 + i * 2] = alphabet[uint8(data[i]) & 0x0f];
        }
        out = string(buf);
    }
}
