#!/usr/bin/env bash
# post-deploy-attest.sh — read-only RPC battery: deployed state == certified
# state. Part of the h3deploy package (scripts/deploy/README.md).
#
# Asserts, per docs/DEPLOYMENT-PINS.md (constructor+binding order, pins) and
# docs/OPERATIONS.md step 4/5 readbacks, against the CONNECTED node:
#   paused == true; owner == DAO org on all four contracts (lister, both
#   adapters; the router's owner-role readback is dao() == DAO org); each
#   adapter bound to exactly the deployed lister; platform config == 100%
#   Votium / 0% VoteMarket (votiumBps 10000) with BOTH adapter addresses
#   set; validator/FD/crvUSD/controller pins equal to scripts/deploy/pins.json;
#   cadence constants (WEEK, EPOCHS, BPS, EXPIRY 12 weeks), fee == 10000e18,
#   weekly tranche == 2500e18; router initial state (pendingControllerAdmin
#   zero, not retired, fixed C, exclusive D); FD liveness getters
#   (token == crvUSD, not killed) and crvUSD decimals 18; code present for
#   every pin.
#
# READ-ONLY: every check is eth_call/eth_getCode. No transaction, no
# broadcast, no state change. Human-readable PASS line per cell; nonzero
# exit on ANY mismatch (fail closed). Credential-bearing RPC URLs are never
# printed (scheme://host only).
#
# Environment:
#   MAINNET_RPC_URL (or RPC_URL)   endpoint; default publicnode
#   PINS_FILE                      default scripts/deploy/pins.json
#   DEPLOYED_FILE                  default scripts/deploy/deployed.json
#                                  (DeployV3 DEPLOY_RECEIPT_FILE output; may
#                                  be hand-created: keys lister,
#                                  votiumAdapter, voteMarketAdapter, router)
set -euo pipefail
cd "$(dirname "$0")/../.."

RPC="${MAINNET_RPC_URL:-${RPC_URL:-https://ethereum-rpc.publicnode.com}}"
PINS="${PINS_FILE:-scripts/deploy/pins.json}"
DEPLOYED="${DEPLOYED_FILE:-scripts/deploy/deployed.json}"

sanitize_url() { # $1: url -> scheme://host[:port]
    printf '%s' "$1" | sed -E -e 's#^([a-zA-Z][a-zA-Z0-9+.-]+)://([^/?#@]*@)?([^/?#]*).*$#\1://\3#'
}
RPC_SAFE="$(sanitize_url "$RPC")"

[ -f "$PINS" ] || { echo "FAIL pins file missing: $PINS"; exit 1; }
[ -f "$DEPLOYED" ] || { echo "FAIL deployed receipt missing: $DEPLOYED (run DeployV3 with DEPLOY_RECEIPT_FILE, or create it manually)"; exit 1; }

json_get() { # $1: file, $2: dotted key
    python3 - "$1" "$2" <<'PY'
import json,sys
d=json.load(open(sys.argv[1]))
for k in sys.argv[2].split('.'):
    d=d[k]
print(d)
PY
}

LISTER="$(json_get "$DEPLOYED" lister)"
A1="$(json_get "$DEPLOYED" votiumAdapter)"
A2="$(json_get "$DEPLOYED" voteMarketAdapter)"
ROUTER="$(json_get "$DEPLOYED" router)"
OWNER="$(json_get "$PINS" owner)"
CRVUSD="$(json_get "$PINS" crvUSD)"
FD="$(json_get "$PINS" feeDistributor)"
VALIDATOR="$(json_get "$PINS" trustedGaugeValidator)"
VOTIUM_INGRESS="$(json_get "$PINS" votiumIngress)"
CRM="$(json_get "$PINS" campaignRemoteManager)"
C_CANON="$(json_get "$PINS" canonicalController)"
BPS="$(json_get "$PINS" votiumBps)"

for a in "$LISTER" "$A1" "$A2" "$ROUTER"; do
    case "$a" in
        0x????????????????????????????????????????) ;;
        *) echo "FAIL deployed receipt address malformed (never silently corrected): $a"; exit 1 ;;
    esac
done

echo "post-deploy attest: chain 1 endpoint ${RPC_SAFE}"
echo "post-deploy attest: lister=$LISTER votium=$A1 votemarket=$A2 router=$ROUTER owner=$OWNER"

FAILS=0
CELLS=0

call() { # $1: to, $2: sig (+ trailing calldata args)
    local to="$1" sig="$2"; shift 2
    # Strip cast's human-readable "[shortcut]" suffix on numeric returns.
    cast call --rpc-url "$RPC" "$to" "$sig" "$@" | sed -E 's/ \[.*\]$//; s/[[:space:]]+$//'
}

check() { # $1: cell label, $2: got, $3: want
    local label="$1" got="$2" want="$3"
    CELLS=$((CELLS+1))
    got_l="$(printf '%s' "$got" | tr 'A-F' 'a-f')"
    want_l="$(printf '%s' "$want" | tr 'A-F' 'a-f')"
    if [ "$got_l" = "$want_l" ]; then
        echo "PASS $label"
    else
        echo "FAIL $label (got '$got', want '$want')"
        FAILS=$((FAILS+1))
    fi
}

check_code() { # $1: label, $2: address
    CELLS=$((CELLS+1))
    local code
    code="$(cast codesize --rpc-url "$RPC" "$2")"
    if [ "$code" != "0" ]; then
        echo "PASS $1 (code present at $2)"
    else
        echo "FAIL $1 (no code at $2)"
        FAILS=$((FAILS+1))
    fi
}

# Observation identity (recorded, not a pinned-block assertion: this battery
# runs after broadcast; pre-activation re-reads use the operator-selected
# fixed block per DEPLOYMENT-PINS 'Re-verification procedure').
CHAIN="$(cast chain-id --rpc-url "$RPC")"
check "chain id == 1" "$CHAIN" "1"
BN="$(cast block-number --rpc-url "$RPC")"
echo "INFO observation block $BN"

# --- Paused-at-construction and owner posture -----------------------------
check "lister paused" "$(call "$LISTER" 'paused()(bool)')" "true"
check "lister owner == DAO org" "$(call "$LISTER" 'owner()(address)')" "$OWNER"
check "votium adapter owner == DAO org" "$(call "$A1" 'owner()(address)')" "$OWNER"
check "votemarket adapter owner == DAO org" "$(call "$A2" 'owner()(address)')" "$OWNER"
check "router dao == DAO org" "$(call "$ROUTER" 'dao()(address)')" "$OWNER"

# --- Adapters bound to exactly the deployed lister -------------------------
check "votium adapter bound to lister" "$(call "$A1" 'lister()(address)')" "$LISTER"
check "votemarket adapter bound to lister" "$(call "$A2" 'lister()(address)')" "$LISTER"
check "votium adapter rewardToken == crvUSD" "$(call "$A1" 'rewardToken()(address)')" "$CRVUSD"
check "votemarket adapter rewardToken == crvUSD" "$(call "$A2" 'rewardToken()(address)')" "$CRVUSD"

# --- Platform config: 100% Votium / 0% VoteMarket, both addresses set -----
CFG="$(call "$LISTER" 'getPlatformConfig()(address,address,uint16)')"
# --raw tuple rendering varies; parse defensively.
CFG_V="$(printf '%s' "$CFG" | python3 -c "import sys,re; m=re.findall(r'0x[0-9a-fA-F]{40}', sys.stdin.read()); print(m[0] if m else '')")"
CFG_M="$(printf '%s' "$CFG" | python3 -c "import sys,re; m=re.findall(r'0x[0-9a-fA-F]{40}', sys.stdin.read()); print(m[1] if len(m)>1 else '')")"
CFG_B="$(printf '%s' "$CFG" | python3 -c "import sys,re; s=sys.stdin.read(); m=re.findall(r'(?:^|[\s\[,])(\d+)(?:[\s\],]|$)', s); print(m[-1] if m else '')")"
check "platform config votium == deployed VotiumAdapter" "$CFG_V" "$A1"
check "platform config voteMarket == deployed VoteMarketAdapter" "$CFG_M" "$A2"
check "platform config votiumBps == 10000 (launch 100/0)" "$CFG_B" "10000"
[ "$BPS" = "10000" ] || { echo "FAIL pins votiumBps drifted from launch posture ($BPS)"; FAILS=$((FAILS+1)); }

# --- Core pins -------------------------------------------------------------
check "lister crvUSD pin" "$(call "$LISTER" 'crvUSD()(address)')" "$CRVUSD"
check "lister controller == router R" "$(call "$LISTER" 'controller()(address)')" "$ROUTER"
check "lister feeDistributor pin" "$(call "$LISTER" 'feeDistributor()(address)')" "$FD"
check "lister trustedGaugeValidator pin" "$(call "$LISTER" 'trustedGaugeValidator()(address)')" "$VALIDATOR"

# --- Cadence / economic constants -----------------------------------------
check "lister FEE == 10000e18" "$(call "$LISTER" 'FEE()(uint256)')" "10000000000000000000000"
check "lister QUARTER == 2500e18" "$(call "$LISTER" 'QUARTER()(uint256)')" "2500000000000000000000"
check "lister EPOCHS == 4" "$(call "$LISTER" 'EPOCHS()(uint256)')" "4"
check "lister BPS == 10000" "$(call "$LISTER" 'BPS()(uint256)')" "10000"
check "lister WEEK == 604800" "$(call "$LISTER" 'WEEK()(uint256)')" "604800"
check "lister EXPIRY == 12 weeks (7257600)" "$(call "$LISTER" 'EXPIRY()(uint256)')" "7257600"
check "lister LISTING_GAUGE_TYPE == 0" "$(call "$LISTER" 'LISTING_GAUGE_TYPE()(int128)')" "0"

# --- Router initial state (separately packaged R) --------------------------
check "router controller == canonical C" "$(call "$ROUTER" 'controller()(address)')" "$C_CANON"
check "router pendingControllerAdmin == 0" "$(call "$ROUTER" 'pendingControllerAdmin()(address)')" "0x0000000000000000000000000000000000000000"
check "router retired == false" "$(call "$ROUTER" 'retired()(bool)')" "false"

# --- Dependency liveness getters -------------------------------------------
check "crvUSD decimals == 18" "$(call "$CRVUSD" 'decimals()(uint8)')" "18"
check "FD token == crvUSD" "$(call "$FD" 'token()(address)')" "$CRVUSD"
check "FD not killed" "$(call "$FD" 'is_killed()(bool)')" "false"

# --- Code exists on every pin ------------------------------------------------
check_code "code exists crvUSD" "$CRVUSD"
check_code "code exists feeDistributor" "$FD"
check_code "code exists trustedGaugeValidator" "$VALIDATOR"
check_code "code exists votium ingress" "$VOTIUM_INGRESS"
check_code "code exists campaignRemoteManager" "$CRM"
check_code "code exists canonical controller C" "$C_CANON"
check_code "code exists router R" "$ROUTER"
check_code "code exists lister" "$LISTER"
check_code "code exists votium adapter" "$A1"
check_code "code exists votemarket adapter" "$A2"

# The VoteMarket remote destination is verified on chain 42161, never by an
# L1 code lookup (DEPLOYMENT-PINS); recorded here as an informational cell.
VM_REMOTE="$(json_get "$PINS" votemarketRemote)"
CELLS=$((CELLS+1))
if [ "$VM_REMOTE" != "0x0000000000000000000000000000000000000000" ]; then
    echo "PASS votemarket remote destination pinned (nonzero; chain-42161 verification is a separate operator obligation)"
else
    echo "FAIL votemarket remote destination zero in pins"
    FAILS=$((FAILS+1))
fi

echo "post-deploy attest: $CELLS cells, $FAILS failures"
if [ "$FAILS" -ne 0 ]; then
    echo "post-deploy attest: BLOCKED — deployed state does not equal certified state; do NOT unpause"
    exit 1
fi
echo "post-deploy attest: ALL CELLS PASS — deployed state equals certified state (still paused)"
