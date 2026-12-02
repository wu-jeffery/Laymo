"""Print the tightest reported setup path across groups for each finished block."""
from pathlib import Path
import re
import sys

for directory in sys.argv[1:]:
    for report in sorted(Path(directory).glob("*/*.rep")):
        paths = []
        for path in report.read_text().split("  Startpoint: ")[1:]:
            slack = re.search(r"^  slack \(\w+\)\s+(-?[\d.]+)", path, re.M)
            endpoint = re.search(r"^  Endpoint: (\S+)", path, re.M)
            if slack and endpoint:
                paths.append((float(slack[1]), path.split()[0], endpoint[1]))
        if paths:
            margin, start, end = min(paths)
            print(f"{report.parent.parent.name}/{report.parent.name}: {margin:+.2f} ns  {start} -> {end}")
