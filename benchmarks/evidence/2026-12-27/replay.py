"""Build one D source against one Aurora checkout, retaining the pinned consumer graph."""
import argparse
import json
from pathlib import Path
import shutil
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("product", type=Path)
parser.add_argument("source", type=Path)
parser.add_argument("output", type=Path)
args = parser.parse_args()
product, source, output = (p.resolve() for p in (args.product, args.source, args.output))
recipe = product / "benchmarks/evidence/2026-12-20-placement/replay"
output.mkdir(parents=True, exist_ok=False)
manifest = json.loads((recipe / "dub.json").read_text())
manifest["dependencies"]["aurora"]["path"] = str(product)
(output / "dub.json").write_text(json.dumps(manifest, indent=2) + "\n")
shutil.copyfile(recipe / "dub.selections.json", output / "dub.selections.json")
shutil.copyfile(source, output / "server.d")
args_dub = ["--compiler=ldc2", "--build=release"]
with (output / "graph.json").open("w") as desc:
    subprocess.run(["dub", "describe", *args_dub], cwd=output, check=True, stdout=desc)
subprocess.run(["dub", "build", *args_dub], cwd=output, check=True)
