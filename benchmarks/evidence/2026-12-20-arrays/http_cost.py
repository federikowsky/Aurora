"""Checked loopback HTTP; arguments: indexed-server linear-server wrk output-directory."""
import csv
import os
from pathlib import Path
import re
import subprocess
import sys

here = Path(__file__).resolve()
sys.path.insert(0, str(here.parents[3] / "tests/integration"))
from http_middleware_probe import server

base, change, wrk, dest = map(lambda v: Path(v).resolve(), sys.argv[1:])
dest.mkdir(exist_ok=True, parents=True)
cpus = os.sched_getaffinity(0)
with (dest / "socket.csv").open("w") as out:
    table = csv.writer(out, lineterminator="\n")
    table.writerow("block position arm workload phase duration_us requests checked wrong connect read write status timeout p50_us p95_us p99_us p999_us".split())
    arms = ["A1", "B", "A2"]
    workloads = ["get", "1", "4", "1024"]
    for block in range(5):
        for position, arm in enumerate(arms[block%3:] + arms[:block%3]):
            # Only the single worker's server inherits CPU 4. wrk gets CPUs 2,3.
            os.sched_setaffinity(0, {4})
            try:
                with server(str(change if arm == "B" else base), 1) as port:
                    os.sched_setaffinity(0, cpus)
                    shift = block % len(workloads)
                    for work in workloads[shift:] + workloads[:shift]:
                        path = "/ok" if work == "get" else "/typed-readings"
                        for phase, duration in (("warm", "1s"), ("measure", "2s")):
                            cmd = ["taskset", "-c", "2,3", str(wrk), "-t2", "-c16",
                                   "-d"+duration, "--latency", "-s", str(here.with_name("verify.lua")),
                                   f"http://127.0.0.1:{port}"+path, "--", work]
                            run = subprocess.run(cmd, text=True, capture_output=True, timeout=15)
                            raw = run.stdout + run.stderr
                            (dest / f"{block}-{arm}-{work}-{phase}.log").write_text(raw)
                            match = re.search(r"^ROW (.*)$", raw, re.M)
                            if run.returncode or not match: raise RuntimeError(raw)
                            row = [int(x) for x in match.group(1).split()]
                            table.writerow([block, position, arm, work, phase, *row])
                            out.flush()
                            if len(row) != 13 or row[1] == 0 or row[1] != row[2] or any(row[3:9]):
                                raise RuntimeError(f"Ineligible HTTP result: {row}")
            finally:
                os.sched_setaffinity(0, cpus)
