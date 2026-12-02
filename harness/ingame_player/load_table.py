#!/usr/bin/env python3
"""Turn a measured music-interrupt trace into the test host's load table.

The input is a TSV with a header and one row per VBlank whose `lines` column
is the interrupt's busy time in scanlines. The output holds one byte per
VBlank for boot/ingame_host_ip.s (HOST_LOAD_TRACE).
"""
import argparse
import csv
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("trace", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    with args.trace.open(encoding="utf-8", newline="") as source:
        lines = [int(row["lines"]) for row in csv.DictReader(source, delimiter="\t")]
    if not lines:
        raise SystemExit(f"{args.trace}: no rows")
    if min(lines) < 0 or max(lines) > 180:
        raise SystemExit(f"{args.trace}: line counts must be within 0..180 "
                         "(the load starts at line 36 and must end before the blank)")
    args.output.write_bytes(bytes(lines))
    print(f"{args.output}: {len(lines)} VBlanks, mean {sum(lines) / len(lines):.1f}, "
          f"max {max(lines)} lines")


if __name__ == "__main__":
    main()
