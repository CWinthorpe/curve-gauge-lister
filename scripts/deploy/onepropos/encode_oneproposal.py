#!/usr/bin/env python3
"""h3oneprop — seating-proposal CallsScript encoder/verifier.

Reads the recorded decoded fields from oneproposal.json (same directory),
INDEPENDENTLY reconstructs every selector (keccak256 of the canonical
signature — the same values `cast sig` produced at authoring time, listed
in EXPECTED_SELECTORS), every per-action calldata, every Agent-wrapped
outer calldata and the full CallsScript bytes, then verifies the built
script hash against the recorded one and prints the script hash.

Any mismatch between the recorded bytes and the reconstruction exits
nonzero. Pure stdlib; deterministic; no network access.

Usage: python3 scripts/deploy/onepropos/encode_oneproposal.py
"""
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from keccak256 import keccak256, keccak_selector

HERE = os.path.dirname(os.path.abspath(__file__))
JSON_PATH = os.path.join(HERE, "oneproposal.json")

# Selectors as computed by `cast sig` (Forge 1.7.1) at authoring time.
# The encoder re-derives them from the canonical signatures below with its
# own keccak implementation and requires three-way agreement:
# recorded JSON field == cast-sig constant == re-derived keccak.
EXPECTED_SELECTORS = {
    "commit_transfer_ownership(address)": "0x6b441a40",
    "apply_transfer_ownership()": "0x6a1c05ae",
    "grant(address,bool)": "0x7fd10102",
    "setLister(address)": "0x6ad6d45b",
    "setPaused(bool)": "0x16c38b3c",
    "execute(address,uint256,bytes)": "0xb61d27f6",
}

AGENT_EXECUTE_SELECTOR = EXPECTED_SELECTORS["execute(address,uint256,bytes)"]
SCRIPT_SPEC_ID = "00000001"


class Fail(Exception):
    pass


def _req(cond, msg):
    if not cond:
        raise Fail(msg)


def _addr_bytes(a, field):
    _req(isinstance(a, str) and len(a) == 42 and a.startswith("0x"),
         "%s: address must be 0x + 40 hex chars" % field)
    try:
        return bytes.fromhex(a[2:])
    except ValueError:
        raise Fail("%s: not hex" % field)


def encode_arg(arg, field):
    t, v = arg["type"], arg["value"]
    if t == "address":
        return _addr_bytes(v, field + ".value").rjust(32, b"\x00")
    if t == "bool":
        _req(v in (True, False), field + ": bool must be true/false")
        return (1 if v else 0).to_bytes(32, "big")
    if t == "uint256":
        _req(isinstance(v, str) and v.isdigit(), field + ": uint256 as decimal string")
        return int(v).to_bytes(32, "big")
    raise Fail(field + ": unsupported type %r (encoder is static-args only)" % t)


def build():
    with open(JSON_PATH) as f:
        doc = json.load(f)

    actions = doc["actions"]
    _req([a["step"] for a in actions] == [1, 2, 3, 4, 5, 6],
         "actions must be exactly the six ordered steps 1..6")

    # transport pins
    tr = doc["transport"]
    d_addr = doc["addresses"]["D"]
    _req(tr["agentExecuteSelector"] == AGENT_EXECUTE_SELECTOR,
         "transport.agentExecuteSelector != cast sig execute(address,uint256,bytes)")
    _req(tr["callsScriptSpecId"] == "0x" + SCRIPT_SPEC_ID, "callsScriptSpecId")

    script = bytes.fromhex(SCRIPT_SPEC_ID)
    lines = []
    for a in actions:
        field = "action[%d]" % a["step"]
        # selector three-way agreement
        derived = keccak_selector(a["signature"])
        _req(a["selector"] == derived,
             "%s: recorded selector %s != keccak256(signature) %s"
             % (field, a["selector"], derived))
        _req(EXPECTED_SELECTORS[a["signature"]] == derived,
             "%s: cast sig constant disagrees with keccak re-derivation" % field)
        # calldata reconstruction from decoded args
        inner = bytes.fromhex(a["selector"][2:])
        for i, arg in enumerate(a["args"]):
            inner += encode_arg(arg, "%s.args[%d]" % (field, i))
        _req(a["calldata"] == "0x" + inner.hex(),
             "%s: recorded calldata != reconstructed calldata" % field)
        # agent-wrapped outer calldata: execute(target, value=0, inner)
        target = _addr_bytes(a["target"], field + ".target")
        _req(a["value"] == "0", field + ": value must be the literal zero")
        outer = bytes.fromhex(AGENT_EXECUTE_SELECTOR[2:])
        outer += target.rjust(32, b"\x00")
        outer += (0).to_bytes(32, "big")
        outer += (3 * 32).to_bytes(32, "big")
        outer += len(inner).to_bytes(32, "big")
        outer += inner + b"\x00" * ((32 - len(inner) % 32) % 32)
        wrapped = _addr_bytes(a["agentWrapped"]["scriptTarget"], field + ".agentWrapped.scriptTarget")
        _req(wrapped == _addr_bytes(d_addr, "addresses.D"),
             "%s: script action must target the recorded Agent D" % field)
        _req(a["agentWrapped"]["outerCalldata"] == "0x" + outer.hex(),
             "%s: recorded outerCalldata != reconstruction" % field)
        script += _addr_bytes(d_addr, "addresses.D") + len(outer).to_bytes(4, "big") + outer
        lines.append("  %d  %-58s target=%s value=0 calldata=%s"
                     % (a["step"], a["name"], a["target"], a["calldata"]))

    built_hex = "0x" + script.hex()
    _req(doc["callsScript"]["script"] == built_hex,
         "callsScript.script != reconstructed CallsScript bytes")
    built_hash = "0x" + keccak256(script).hex()
    _req(doc["callsScript"]["scriptHash"] == built_hash,
         "callsScript.scriptHash != keccak256(reconstructed script)")

    print("h3oneprop seating CallsScript (six ordered agent-wrapped tuples):")
    print("\n".join(lines))
    print("script bytes (%d): %s" % (len(script), built_hex))
    print("script hash: %s" % built_hash)
    return built_hash


if __name__ == "__main__":
    try:
        build()
    except Fail as e:
        print("ENCODE-FAIL:", e, file=sys.stderr)
        sys.exit(1)
