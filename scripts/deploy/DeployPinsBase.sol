// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

/// @title DeployPinsBase
/// @notice Shared pin loading for the h3deploy package (scripts/deploy/).
/// Constructor arguments for the deployment batch come from exactly one
/// file: scripts/deploy/pins.json (or PINS_FILE / the explicit path passed
/// to loadPins). Values are transcribed from docs/DEPLOYMENT-PINS.md and
/// every pin is re-verified LIVE over the RPC before any deploy path
/// proceeds (code exists / non-null getters — see DeployV3._verifyPins).
/// @dev Executor-owned minimal cheatcode surface, mirroring the repo
/// convention in test/TestBase.sol: no forge-std, no network dependency.
/// The `router` field is the literal string "UNSELECTED" until the
/// separately reviewed, separately packaged router deployment (see
/// DeployRouterR.s.sol and the cited clauses in scripts/deploy/README.md);
/// no probe addresses are ever placed in pins.json.

/// @dev Minimal local Foundry cheatcode declarations used by the deploy
/// scripts (same dispatcher address as the test suites use).
interface VmDeploy {
    function readFile(string calldata path) external view returns (string memory);
    function writeFile(string calldata path, string calldata data) external;
    function parseJson(string calldata json, string calldata key) external view returns (string memory);
    function parseJsonAddress(string calldata json, string calldata key) external view returns (address);
    function parseJsonUint(string calldata json, string calldata key) external view returns (uint256);
    function parseJsonBool(string calldata json, string calldata key) external view returns (bool);
    function envOr(string calldata name, string calldata defaultValue) external view returns (string memory);
    function setEnv(string calldata name, string calldata value) external;
    function toString(address value) external view returns (string memory);
    function toString(uint256 value) external view returns (string memory);
    function broadcast() external;
    function startPrank(address caller) external;
    function stopPrank() external;
}

/// @dev Read surface of the supplied router product (contracts/
/// GaugeControllerAdmin.sol) used for pin re-verification and readback.
interface IRouterReads {
    function controller() external view returns (address);
    function dao() external view returns (address);
    function pendingControllerAdmin() external view returns (address);
    function retired() external view returns (bool);
}

/// @dev Read surface of the canonical raw GaugeController C (Vyper
/// `admin`/`future_admin` public getters) for the router pre-seat posture.
interface ICanonicalControllerReads {
    function admin() external view returns (address);
    function future_admin() external view returns (address);
}

/// @dev ERC20 probe beyond the production IERC20Minimal subset: allowance
/// witness for the no-fee-pull-at-construction check.
interface ITokenProbe {
    function decimals() external view returns (uint8);
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
}

abstract contract DeployPinsBase {
    VmDeploy internal constant vm = VmDeploy(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    /// @dev Sentinel kept verbatim in pins.json for unselected values, per
    /// docs/DEPLOYMENT-PINS.md: "every value not yet chosen stays explicitly
    /// UNSELECTED (no probe addresses)".
    string internal constant UNSELECTED = "UNSELECTED";

    struct Pins {
        uint256 chain;
        address owner; // CurveDAO Aragon executor D: lister owner, adapter owner, router dao
        address crvUSD;
        address feeDistributor;
        address validator;
        address votiumIngress;
        address campaignRemoteManager;
        address votemarketRemote; // destination-chain address; never L1-code-checked (pins doc)
        address canonicalController; // raw C: cross-check anchor for router.controller()
        address router; // the ONLY authorized controller_ value for a fresh lister
        bool routerSelected; // false while pins "router" == "UNSELECTED"
        uint16 votiumBps;
    }

    string internal constant PINS_DEFAULT_PATH = "scripts/deploy/pins.json";

    /// @notice Last pins loaded by this script instance (review surface).
    Pins public pins;
    bool internal pinsLoaded;

    function _pinsPath() internal view returns (string memory) {
        string memory overridePath = vm.envOr("PINS_FILE", "");
        if (bytes(overridePath).length > 0) return overridePath;
        return PINS_DEFAULT_PATH;
    }

    /// @dev Parse the single pins file into the Pins struct. Fail-closed on
    /// malformed addresses: parseJsonAddress reverts rather than guessing.
    function loadPins() public returns (Pins memory p) {
        return _loadPinsFrom(_pinsPath());
    }

    /// @dev Path-parameterized loader (the conformance test drives this
    /// directly; operator paths keep using PINS_FILE via loadPins()).
    function _loadPinsFrom(string memory path) internal returns (Pins memory p) {
        string memory json = vm.readFile(path);
        p.chain = vm.parseJsonUint(json, ".chain");
        p.owner = vm.parseJsonAddress(json, ".owner");
        p.crvUSD = vm.parseJsonAddress(json, ".crvUSD");
        p.feeDistributor = vm.parseJsonAddress(json, ".feeDistributor");
        p.validator = vm.parseJsonAddress(json, ".trustedGaugeValidator");
        p.votiumIngress = vm.parseJsonAddress(json, ".votiumIngress");
        p.campaignRemoteManager = vm.parseJsonAddress(json, ".campaignRemoteManager");
        p.votemarketRemote = vm.parseJsonAddress(json, ".votemarketRemote");
        p.canonicalController = vm.parseJsonAddress(json, ".canonicalController");
        p.routerSelected = vm.parseJsonBool(json, ".routerSelected");
        if (p.routerSelected) {
            // Two-key confirmation: the operator must BOTH flip
            // routerSelected and fill the reviewed R address (a stale
            // "UNSELECTED" sentinel reverts here — fail closed, no probe
            // addresses).
            p.router = vm.parseJsonAddress(json, ".router");
        } else {
            // vm.parseJson returns the value ABI-encoded; decode the raw
            // string and require the documented sentinel.
            string memory routerField = abi.decode(bytes(vm.parseJson(json, ".router")), (string));
            require(
                keccak256(bytes(routerField)) == keccak256(bytes(UNSELECTED)),
                "h3deploy: pins drift - router field is not the UNSELECTED sentinel while routerSelected is false"
            );
        }
        uint256 bps = vm.parseJsonUint(json, ".votiumBps");
        require(bps <= 10_000, "h3deploy: pins votiumBps exceeds BPS");
        p.votiumBps = uint16(bps);
        pins = p;
        pinsLoaded = true;
    }

    /// @dev Chain gate shared by both scripts: pins are chain-1 product
    /// configuration; the lister constructor enforces this independently.
    function _requireChain(Pins memory p) internal view {
        require(p.chain == 1, "h3deploy: pins must select chain 1");
        require(block.chainid == p.chain, "h3deploy: connected chain != pins chain");
    }
}
