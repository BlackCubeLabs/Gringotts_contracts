#!/usr/bin/env python3
"""Build and export the public interfaces, or verify checked-in copies with --check."""
from pathlib import Path
import argparse
import json
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--check", action="store_true")
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
subprocess.run(["forge", "build", "--skip", "test", "--quiet"], cwd=root, check=True)
(root / "abi").mkdir(exist_ok=True)
for name in ("PriceOracle", "LendingPool", "MockUSDC"):
    artifact = root / "out" / f"{name}.sol" / f"{name}.json"
    abi = json.loads(artifact.read_text())["abi"]
    output = root / "abi" / f"{name}.json"
    if args.check:
        if json.loads(output.read_text()) != abi:
            raise SystemExit(f"ABI mismatch in {output}")
    else:
        output.write_text(json.dumps(abi, indent=2) + "\n")
print("Checked contract interfaces" if args.check else "Updated contract interfaces")
