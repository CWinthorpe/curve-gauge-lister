#!/usr/bin/env bash
# bytecode-parity.sh — fail-closed bytecode parity gate for the h3deploy package.
#
# Compares build artifacts from a fresh `forge build --json` with the pinned
# solc against the audited receipt hashes recorded in
# scripts/deploy/release-receipts.json, and additionally against
# ~/audits-work/hybrid3gate/receipts/manifest.json when that external
# receipts directory exists on the host (its absence is disclosed, never
# silently treated as a pass beyond the in-repo receipt).
#
# Checks, in order (any failure exits nonzero with the diff printed):
#   1. clean pinned-solc artifact build (FOUNDRY_PROFILE=default; isolated
#      out/cache so this never disturbs the committed out/ or a running
#      battery);
#   2. compiler settings actually recorded in artifact metadata: solc
#      0.8.30+commit.73712a01, optimizer enabled / 200 runs, evm paris,
#      viaIR false, no linked libraries (release policy per foundry.toml and
#      docs/DEPLOYMENT-PINS.md verification bindings);
#   3. contracts/ source-tree blob equality: git tree hash of HEAD:contracts
#      vs the audited tree, and `git diff` of contracts/ vs the accepted
#      candidate commit must be empty;
#   4. per-file sha256 of every tracked contracts/ file vs the receipt;
#   5. keccak256 of creation and deployed bytecode for each production
#      artifact vs the receipt, with byte lengths and the router size
#      ceilings (runtime <= 24576; initcode + two address arguments <=
#      49152);
#   6. conf3 manifest anchors recorded in the receipt are echoed for the
#      reviewer (candidate commit, root tree, tracked-tree sha256).
set -euo pipefail
cd "$(dirname "$0")/../.."

RECEIPT="scripts/deploy/release-receipts.json"
[ -f "$RECEIPT" ] || { echo "bytecode-parity: missing $RECEIPT" >&2; exit 1; }

SCRATCH="${TMPDIR:-/tmp}/h3deploy-parity-$$"
mkdir -p "$SCRATCH/out" "$SCRATCH/cache"
export FOUNDRY_OUT="$SCRATCH/out" FOUNDRY_CACHE_PATH="$SCRATCH/cache" FOUNDRY_PROFILE=default
trap 'rm -rf "$SCRATCH"' EXIT

echo "bytecode-parity: building with pinned solc via forge build --json (isolated out/cache)"
if ! forge build --json >"$SCRATCH/build.json" 2>"$SCRATCH/build.err"; then
    echo "bytecode-parity: BUILD FAILED" >&2
    sed -n '1,40p' "$SCRATCH/build.err" >&2
    exit 1
fi

python3 - "$SCRATCH/build.json" "$RECEIPT" <<'PY'
import hashlib, json, os, subprocess, sys

build_path, receipt_path = sys.argv[1], sys.argv[2]
b = json.load(open(build_path))
# forge build --json mixes compiler WARNINGS into "errors"; only real errors
# (or a nonzero build exit, checked by the caller) fail the gate.
real_errors = [e for e in (b.get("errors") or []) if str(e.get("severity", "")).lower() == "error"]
if real_errors:
    print("bytecode-parity: build reported errors:", file=sys.stderr)
    for e in real_errors[:5]:
        print("  " + str(e.get("formattedMessage", e)), file=sys.stderr)
    sys.exit(1)

rec = json.load(open(receipt_path))
failures = []

def fail(msg):
    failures.append(msg)

def artifact(file_, name):
    """Return (metadata_dict, creation_hex, deployed_hex) for a production
    artifact from `forge build --json`, tolerating both the build-info-style
    nesting (contract.evm.bytecode) and flat artifact shapes."""
    for key, names in b["contracts"].items():
        if key.endswith(file_) and name in names:
            entries = names[name]
            e = entries[0] if isinstance(entries, list) else entries
            if isinstance(e, dict) and "contract" in e:
                c = e["contract"]
            else:
                c = e
            meta = c.get("metadata") or e.get("metadata") or {}
            if isinstance(meta, str):
                meta = json.loads(meta)
            src = c.get("evm") if isinstance(c.get("evm"), dict) else c
            cb = norm((src.get("bytecode") or {}).get("object", "0x"))
            db = norm((src.get("deployedBytecode") or {}).get("object", "0x"))
            return meta, cb, db
    fail(f"missing artifact {file_}:{name} in forge build --json output")
    return None, "0x", "0x"

def norm(obj):
    """forge build --json objects may omit the 0x prefix; canonicalize."""
    if not obj.startswith("0x"):
        obj = "0x" + obj
    return obj

def keccak(obj):
    r = subprocess.run(["cast", "keccak", obj], capture_output=True, text=True)
    if r.returncode != 0:
        fail(f"keccak tool failure for {obj[:18]}...: {r.stderr.strip()}")
        return None
    return r.stdout.strip()

print(f"bytecode-parity: conf3 anchors — candidate {rec['candidate_commit']}, root tree "
      f"{rec['conf3_anchors']['root_git_tree_sha']}, tracked-tree sha256 "
      f"{rec['conf3_anchors']['tracked_tree_sha256']} (receipt: {rec['conf3_anchors']['log']})")

# ---- (2) compiler settings recorded in the artifacts ------------------------
settings = rec["compiler"]
for name, spec in rec["production_artifacts"].items():
    meta, cb, db = artifact(spec["file"], name)
    if meta is None:
        continue
    st = (meta or {}).get("settings", {})
    opt = st.get("optimizer", {})
    for field, got, want in [
        ("solc", meta.get("compiler", {}).get("version"), settings["solc"]),
        ("evmVersion", st.get("evmVersion"), settings["evm_version"]),
        ("optimizer.enabled", opt.get("enabled"), settings["optimizer_enabled"]),
        ("optimizer.runs", opt.get("runs"), settings["optimizer_runs"]),
        ("viaIR", st.get("viaIR", False), settings["via_ir"]),
        ("libraries", st.get("libraries", {}), settings["libraries"]),
    ]:
        if got != want:
            fail(f"{name}: compiler setting {field} = {got!r}, expected {want!r}")
    if "__$" in cb or "__$" in db:
        fail(f"{name}: unresolved linker placeholder (libraries must stay inlined)")
    got_c, got_r = keccak(cb), keccak(db)
    if got_c is not None and got_c != spec["creation_bytecode_keccak"]:
        fail(f"{name}: creation bytecode keccak {got_c} != audited {spec['creation_bytecode_keccak']}"
             f" (len {len(cb)//2-1} vs {spec['creation_bytes']})")
    if got_r is not None and got_r != spec["runtime_bytecode_keccak"]:
        fail(f"{name}: runtime bytecode keccak {got_r} != audited {spec['runtime_bytecode_keccak']}"
             f" (len {len(db)//2-1} vs {spec['runtime_bytes']})")
    if len(cb) // 2 - 1 != spec["creation_bytes"]:
        fail(f"{name}: creation length {len(cb)//2-1} != receipt {spec['creation_bytes']}")
    if len(db) // 2 - 1 != spec["runtime_bytes"]:
        fail(f"{name}: runtime length {len(db)//2-1} != receipt {spec['runtime_bytes']}")
    if name == "GaugeControllerAdmin":
        rb = len(db) // 2 - 1
        if rb > rec["runtime_size_ceilings"]["GaugeControllerAdmin_runtime_bytes_max"]:
            fail(f"GaugeControllerAdmin: runtime {rb} exceeds ceiling 24576")
        if len(cb) // 2 - 1 + 64 > rec["runtime_size_ceilings"]["GaugeControllerAdmin_initcode_with_two_address_args_max"]:
            fail(f"GaugeControllerAdmin: initcode+two address args exceeds ceiling 49152")

# ---- (3) contracts/ blob equality vs the audited candidate ------------------
head_tree = subprocess.run(["git", "rev-parse", "HEAD:contracts"],
                           capture_output=True, text=True).stdout.strip()
if head_tree != rec["contracts_tree_sha"]:
    fail(f"HEAD:contracts tree {head_tree} != audited {rec['contracts_tree_sha']}")
    d = subprocess.run(["git", "diff", "--stat", rec["candidate_commit"], "HEAD", "--", "contracts/"],
                       capture_output=True, text=True)
    print(d.stdout, file=sys.stderr)

candidate = rec["candidate_commit"]
present = subprocess.run(["git", "cat-file", "-e", candidate], capture_output=True)
if present.returncode != 0:
    fail(f"audited candidate commit {candidate} not present in this clone")
else:
    dfiles = subprocess.run(["git", "diff", "--name-only", candidate, "HEAD", "--", "contracts/"],
                            capture_output=True, text=True).stdout.split()
    if dfiles:
        fail(f"contracts/ blobs differ from audited candidate {candidate[:12]}: {dfiles}")
        d = subprocess.run(["git", "diff", candidate, "HEAD", "--", "contracts/"],
                           capture_output=True, text=True)
        print("\n".join(d.stdout.splitlines()[:120]), file=sys.stderr)

# ---- (4) per-file sha256 -----------------------------------------------------
tracked = subprocess.run(["git", "ls-files", "contracts"], capture_output=True,
                         text=True).stdout.split()
recorded = rec["contracts_file_sha256"]
if set(tracked) != set(recorded):
    fail("contracts/ file set differs from receipt: new="
         f"{sorted(set(tracked)-set(recorded))} missing={sorted(set(recorded)-set(tracked))}")
for f in tracked:
    if f not in recorded:
        continue
    blob = subprocess.run(["git", "show", f"HEAD:{f}"], capture_output=True).stdout
    got = hashlib.sha256(blob).hexdigest()
    if got != recorded[f]:
        fail(f"contracts file hash mismatch {f}: {got} != receipt {recorded[f]}")

# ---- (5) external receipts directory (audited off-tree record) --------------
ext = rec.get("external_receipts_dir", "")
if ext and os.path.isdir(ext):
    manifest = os.path.join(ext, "manifest.json")
    if os.path.isfile(manifest):
        doc = json.load(open(manifest))
        for name, spec in rec["production_artifacts"].items():
            e = doc.get(name, {})
            for field, want in (("creation", spec["creation_bytecode_keccak"]),
                                ("runtime", spec["runtime_bytecode_keccak"])):
                got = e.get(field + "_bytecode_keccak")
                if got is not None and got != want:
                    fail(f"{name}: external receipts {field} keccak {got} != in-repo receipt {want}")
        print(f"bytecode-parity: external receipts compared against {manifest}")
    else:
        fail(f"external receipts directory {ext} exists but has no manifest.json — refusing to guess"
             " the audited receipt schema (fail closed)")
else:
    print(f"bytecode-parity: NOTE external receipts dir {ext} absent on this host;"
          " enforcing against the in-repo audited receipt (contracts/ blob-equal to the"
          " accepted candidate)", file=sys.stderr)

if failures:
    print("bytecode-parity: FAIL", file=sys.stderr)
    for m in failures:
        print("  - " + m, file=sys.stderr)
    sys.exit(1)
print("bytecode-parity: PASS — build artifacts match the audited receipt; "
      "contracts/ blob-equal to accepted candidate " + candidate[:12])
PY
