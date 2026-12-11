#!/usr/bin/env bash
# e2e-rehearsal-local.sh — DEVELOPMENT-ONLY exercise of the h3deploy package
# against a local anvil (chain id 1). NOT part of any release gate; committed
# so operators can see the exact command shapes the README documents. It
# deploys mocks to stand in for crvUSD/FD/validator/venues/C (anvil state,
# throwaway), runs DeployV3.rehearse() with DEPLOY_RECEIPT_FILE, then
# post-deploy-attest.sh and verify-on-etherscan.sh in DRY_RUN mode. Nothing
# here touches mainnet. Requires: anvil on $RPC (default 127.0.0.1:18545).
set -euo pipefail
cd "$(dirname "$0")/../.."

RPC="${ANVIL_RPC_URL:-http://127.0.0.1:18545}"
# Keep all cheatcode-visible files under foundry's granted fs_permissions
# roots (cache/ is read-write and gitignored); /tmp paths are NOT readable
# by vm.readFile under this profile.
WORK="cache/h3deploy-e2e-$$"
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

# anvil default key #0 is the funded deployer
export DEPLOYER_PK="${DEPLOYER_PK:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}"
DEPLOYER="$(cast wallet address --private-key "$DEPLOYER_PK")"

mk() { # forge create helper: $1 contract path:name, rest ctor args
    local path="$1" name="$2"; shift 2
    forge create "$path:$name" --rpc-url "$RPC" --private-key "$DEPLOYER_PK" \
        --broadcast --json "$@" 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin)['deployedTo'])"
}

echo "e2e: deploying stand-in dependency fixtures on anvil via $RPC"
TOKEN=$(mk contracts/mocks/MockERC20.sol MockERC20 --constructor-args 18)
FD=$(mk contracts/mocks/MockFeeDistributor.sol MockFeeDistributor --constructor-args "$TOKEN" "$DEPLOYER" 1794512471)
INGRESS=$(mk contracts/mocks/MockVotiumV2.sol MockVotiumV2 --constructor-args "[$TOKEN]")
CRM=$(mk contracts/mocks/MockCampaignRemoteManager.sol MockCampaignRemoteManager --constructor-args 1000000000 "[0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9]")
CTRL=$(mk contracts/mocks/MockListingController.sol MockListingController --constructor-args "$DEPLOYER" 13)
VAL=$(mk contracts/mocks/MockPool.sol MockPool)

cat >"$WORK/pins.json" <<JSON
{
  "chain": 1,
  "owner": "$DEPLOYER",
  "crvUSD": "$TOKEN",
  "feeDistributor": "$FD",
  "trustedGaugeValidator": "$VAL",
  "votiumIngress": "$INGRESS",
  "campaignRemoteManager": "$CRM",
  "votemarketRemote": "0x8c2c5A295450DDFf4CB360cA73FCCC12243D14D9",
  "canonicalController": "$CTRL",
  "router": "UNSELECTED",
  "routerSelected": false,
  "votiumBps": 10000
}
JSON

# Deploy the separately packaged router first (its own rehearsal gate is
# simulated here by the env flag; the real gate is the OPERATIONS pre-apply
# rehearsal), then select it in pins so the lister batch can proceed.
ROUTER=$(forge create contracts/GaugeControllerAdmin.sol:GaugeControllerAdmin \
    --rpc-url "$RPC" --private-key "$DEPLOYER_PK" --broadcast --json \
    --constructor-args "$CTRL" "$DEPLOYER" 2>/dev/null \
    | python3 -c "import json,sys; print(json.load(sys.stdin)['deployedTo'])")
python3 - "$WORK/pins.json" "$ROUTER" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
d["router"]=sys.argv[2]; d["routerSelected"]=True
json.dump(d,open(p,"w"),indent=1)
PY
echo "e2e: router (stand-in) at $ROUTER selected in pins"

echo "e2e: forge script DeployV3.runFrom() against anvil"
# Local-only broadcast (throwaway chain). The mainnet dry-run is the SAME
# command minus --broadcast; keep it that way when rehearsing for real.
DEPLOY_RECEIPT_FILE="$WORK/deployed.json" PINS_FILE="$WORK/pins.json" \
forge script scripts/deploy/DeployV3.s.sol:DeployV3 --rpc-url "$RPC" --private-key "$DEPLOYER_PK" \
    --broadcast --slow --sig "runFrom(string)" "$WORK/pins.json" >/dev/null 2>&1
# With owner == the anvil deployer, the OWNER-path bind is genuine EOA
# signing (tx.origin == pins.owner), mirroring an EOA-owned deployment.
[ -f "$WORK/deployed.json" ] || { echo "e2e: receipt missing"; exit 1; }
cat "$WORK/deployed.json"

echo "e2e: post-deploy-attest.sh against the anvil deployment"
MAINNET_RPC_URL="$RPC" DEPLOYED_FILE="$WORK/deployed.json" PINS_FILE="$WORK/pins.json" \
    bash scripts/deploy/post-deploy-attest.sh

echo "e2e: verify-on-etherscan.sh (DRY_RUN)"
DRY_RUN=1 MAINNET_RPC_URL="$RPC" DEPLOYED_FILE="$WORK/deployed.json" ROUTER_FILE=/nonexistent \
    bash scripts/deploy/verify-on-etherscan.sh

echo "e2e: negative control — attest must fail closed when paused flips"
# anvil-only forced unpause via the owner key is impossible without a state
# edit; instead point attest at a bogus lister address to prove fail-closed.
python3 - "$WORK/deployed.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["lister"]="0x0000000000000000000000000000000000000042"
json.dump(d,open(p+".bad","w"))
PY
if MAINNET_RPC_URL="$RPC" DEPLOYED_FILE="$WORK/deployed.json.bad" PINS_FILE="$WORK/pins.json" \
    bash scripts/deploy/post-deploy-attest.sh >/dev/null 2>&1; then
    echo "e2e: NEGATIVE CONTROL FAILED — attest passed on bogus state"; exit 1
fi
echo "e2e: negative control PASS — attest exited nonzero on bogus deployed state"
echo "e2e: ALL LOCAL REHEARSAL STEPS OK"
