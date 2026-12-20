"""Run three fresh processes per block. A1 and A2 are the same binary."""
import csv
from pathlib import Path
import subprocess
import sys

a, b, ac, bc, cpu = sys.argv[1:]
out = csv.writer(sys.stdout, lineterminator="\n")
out.writerow("mode block order arm length input_bytes warmup runs ns thread_gc_bytes collections cpp_calls cpp_bytes checksum".split())
for mode, binaries, repeats in (("timing", (a, b), 9), ("new", (ac, bc), 3)):
    modes = ["A1", "B", "A2"]
    for block in range(repeats):
        order = modes[block % 3:] + modes[:block % 3]
        for position, arm in enumerate(order):
            exe = str(Path(binaries[arm == "B"]).resolve())
            result = subprocess.run(["taskset", "-c", cpu, exe], check=True, capture_output=True, text=True)
            data = list(csv.reader(result.stdout.splitlines()))
            if [r[0] for r in data] != ["0", "1", "4", "32", "256", "2048"]:
                raise RuntimeError(result.stdout)
            for row in data:
                out.writerow([mode, block, position, arm, *row])
        sys.stdout.flush()
