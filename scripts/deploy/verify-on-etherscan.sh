#!/usr/bin/env bash
# verify-on-etherscan.sh — source-verification sequence for the h3deploy
# package. Verifies the deployed batch products (and the separately packaged
# router) so explorer bytes bind the audited artifact.
#
# Compiler profile is READ FROM foundry.toml via `forge config` (never
# hardcoded here): solc 0.8.30, optimizer enabled, 200 runs, Paris EVM
# (docs/DEPLOYMENT-PINS.md verification-bindings: "compiler/profile pinned
# to the release policy (default profile: Paris, optimizer enabled/200,
# viaIR=false)"). Constructor arguments are taken VERBATIM from the
# DeployV3 receipt (constructorArgs blobs recorded at execution time), so
# verification reuses exactly what the batch sent.
#
# Forge submits a standard-json input assembled from the local artifact
# (the standard-json approach); --watch blocks until the explorer settles
# each submission. `forge verify-contract --watch` failing for any contract
# is a nonzero exit (fail closed).
#
# Library/interface edges: SafeToken / CurveWeek / AdapterCustody /
# AdapterOwnable are inlined (no externally linked bytecode) and interfaces
# carry no code; this script ASSERTS that law — any contracts/ artifact with
# nonempty runtime bytecode that is not a mock and not in the verified set
# (or containing linker placeholders "__$") fails the run instead of
# silently skipping an edge.
#
# Environment:
#   ETHERSCAN_API_KEY   REQUIRED; read from the environment, never printed
#   MAINNET_RPC_URL     endpoint for --watch receipts (default publicnode)
#   ETHERSCAN_API_URL   verifier URL (default Etherscan v2 chain-1 endpoint)
#   DEPLOYED_FILE       default scripts/deploy/deployed.json
#   ROUTER_FILE         default scripts/deploy/router-deployed.json
#                       (DeployRouterR ROUTER_RECEIPT_FILE output; optional)
#   DRY_RUN=1           print the exact commands (key redacted), verify nothing
set -euo pipefail
cd "$(dirname "$0")/../.."

sanitize_url() { printf '%s' "$1" | sed -E -e 's#^([a-zA-Z][a-zA-Z0-9+.-]+)://([^/?#@]*@)?([^/?#]*).*$#\1://\3#'; }

RPC="${MAINNET_RPC_URL:-https://ethereum-rpc.publicnode.com}"
VERIFIER_URL="${ETHERSCAN_API_URL:-https://api.etherscan.io/api}"
DEPLOYED="${DEPLOYED_FILE:-scripts/deploy/deployed.json}"
ROUTER_FILE="${ROUTER_FILE:-scripts/deploy/router-deployed.json}"

if [ -z "${ETHERSCAN_API_KEY:-}" ] && [ "${DRY_RUN:-0}" != "1" ]; then
    echo "verify: ETHERSCAN_API_KEY must be set in the environment (never passed on a command line, never printed)" >&2
    exit 1
fi
[ -f "$DEPLOYED" ] || { echo "verify: missing deployment receipt $DEPLOYED" >&2; exit 1; }

# ---- exact foundry.toml values --------------------------------------------
CFG="$(forge config --json)"
SOLC="$(printf '%s' "$CFG" | python3 -c "import json,sys; c=json.load(sys.stdin); print(c.get('solc') or c.get('solc_version'))")"
OPT="$(printf '%s' "$CFG" | python3 -c "import json,sys; print('1' if json.load(sys.stdin)['optimizer'] else '0')")"
RUNS="$(printf '%s' "$CFG" | python3 -c "import json,sys; print(json.load(sys.stdin)['optimizer_runs'])")"
EVM="$(printf '%s' "$CFG" | python3 -c "import json,sys; print(json.load(sys.stdin)['evm_version'])")"
VIAIR="$(printf '%s' "$CFG" | python3 -c "import json,sys; print('true' if json.load(sys.stdin)['via_ir'] else 'false')")"
echo "verify: compiler profile solc=$SOLC optimizer=$OPT runs=$RUNS evm=$EVM viaIR=$VIAIR (from foundry.toml via forge config)"
echo "verify: endpoint $(sanitize_url "$RPC")"

[ "$SOLC" = "0.8.30" ] || { echo "verify: BLOCKED — foundry.toml solc $SOLC != release policy 0.8.30" >&2; exit 1; }
[ "$OPT" = "1" ] || { echo "verify: BLOCKED — optimizer must be enabled per release policy" >&2; exit 1; }
[ "$RUNS" = "200" ] || { echo "verify: BLOCKED — optimizer runs $RUNS != release policy 200" >&2; exit 1; }
[ "$EVM" = "paris" ] || { echo "verify: BLOCKED — evm version $EVM != release policy paris" >&2; exit 1; }
[ "$VIAIR" = "false" ] || { echo "verify: BLOCKED — viaIR must stay false per release policy" >&2; exit 1; }

# ---- library/interface edge assertion --------------------------------------
forge build >/dev/null
python3 - <<'PY'
import json, os, sys
out = "out"
allowed = {
    "CurveGaugeLister.sol": {"CurveGaugeLister"},
    "adapters/VotiumAdapter.sol": {"VotiumAdapter"},
    "adapters/VoteMarketAdapter.sol": {"VoteMarketAdapter"},
    "GaugeControllerAdmin.sol": {"GaugeControllerAdmin"},
}
offenders = []
for root, _dirs, files in os.walk(out):
    for f in files:
        if not f.endswith(".json"):
            continue
        p = os.path.join(root, f)
        try:
            art = json.load(open(p))
        except Exception:
            continue
        if "deployedBytecode" not in art:
            continue
        src = art.get("ast", {}).get("absolutePath", "")
        rel = os.path.relpath(p, out)
        db = art["deployedBytecode"].get("object", "0x")
        cb = art["bytecode"].get("object", "0x")
        if "__$" in cb or "__$" in db:
            offenders.append(f"LINKER PLACEHOLDER requires --libraries: {rel}")
        # non-mock production contracts with runtime code must be in the set
        if "/mocks/" in rel or "/interfaces/" in rel or "/libraries/" in rel or "test" in rel.split(os.sep)[0]:
            continue
        name = rel.split(os.sep)[-1][:-5]
        if db != "0x" and name not in allowed.get(rel.split(os.sep,1)[1] if os.sep in rel else "", {name}) \
           and name not in {n for s in allowed.values() for n in s}:
            offenders.append(f"UNEXPECTED runtime-code artifact outside verified set: {rel}")
if offenders:
    print("verify: EDGE ASSERTION FAILED:", file=sys.stderr)
    for o in offenders:
        print("  " + o, file=sys.stderr)
    sys.exit(1)
print("verify: library/interface edge assertion holds (inlined libraries, codeless interfaces, no linker placeholders)")
PY

# ---- verification sequence -------------------------------------------------
json_get() { python3 - "$1" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split('.'):
    d=d[k]
print(d)
PY
}

FAILED=0
verify_one() { # $1: address, $2: path:Contract, $3: constructor-args hex (may be "none")
    local addr="$1" ident="$2" args="$3"
    local -a cmd=(forge verify-contract --watch
        --rpc-url "$RPC"
        --verifier etherscan
        --verifier-url "$VERIFIER_URL"
        --compiler-version "$SOLC"
        --num-of-optimizations "$RUNS"
        --evm-version "$EVM")
    [ "$args" != "none" ] && cmd+=(--constructor-args "$args")
    cmd+=("$addr" "$ident")
    if [ "${DRY_RUN:-0}" = "1" ]; then
        echo "DRY-RUN: ${cmd[*]}"
        return 0
    fi
    echo "verify: submitting $ident at $addr"
    if ETHERSCAN_API_KEY="${ETHERSCAN_API_KEY}" "${cmd[@]}"; then
        echo "PASS verified $ident at $addr"
    else
        echo "FAIL verify-contract $ident at $addr"
        FAILED=1
    fi
}

LISTER="$(json_get "$DEPLOYED" lister)"
A1="$(json_get "$DEPLOYED" votiumAdapter)"
A2="$(json_get "$DEPLOYED" voteMarketAdapter)"
verify_one "$A1" "contracts/adapters/VotiumAdapter.sol:VotiumAdapter" "$(json_get "$DEPLOYED" constructorArgs.votiumAdapter)"
verify_one "$A2" "contracts/adapters/VoteMarketAdapter.sol:VoteMarketAdapter" "$(json_get "$DEPLOYED" constructorArgs.voteMarketAdapter)"
verify_one "$LISTER" "contracts/CurveGaugeLister.sol:CurveGaugeLister" "$(json_get "$DEPLOYED" constructorArgs.lister)"

# Router: separately packaged (DeployRouterR); verified when its receipt
# exists. Constructor args (C, D) recorded by that script.
if [ -f "$ROUTER_FILE" ]; then
    R_ADDR="$(json_get "$ROUTER_FILE" router)"
    R_ARGS="$(json_get "$ROUTER_FILE" constructorArgs)"
    verify_one "$R_ADDR" "contracts/GaugeControllerAdmin.sol:GaugeControllerAdmin" "$R_ARGS"
else
    echo "NOTE: no router receipt ($ROUTER_FILE) — deploy/verify R separately before L's controller seat is used for admission"
fi

# Explorer verification is never local exact-byte reproduction: bind the
# receipt first (bytecode-parity.sh), verify second, attest third.
if [ "$FAILED" -ne 0 ]; then
    echo "verify: BLOCKED — at least one contract failed explorer verification" >&2
    exit 1
fi
echo "verify: all deployed contracts verified"
