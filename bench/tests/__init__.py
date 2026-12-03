import os
import sys

if sys.version_info < (3, 9):
    raise SystemExit(f"metacodes-bench: the test suites need Python >= 3.9, found {sys.version.split()[0]}")

os.environ.setdefault("METACODES_RELEASES_API", "")
