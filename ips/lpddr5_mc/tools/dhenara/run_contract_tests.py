"""Run named LPDDR5 reference contract tests using the public DV sources."""

import sys
import unittest
from pathlib import Path

if __name__ == "__main__":
    dv = Path(__file__).resolve().parents[2] / "dv"
    sys.path[:0] = [str(dv), str(dv / "tests")]
    unittest.main(module=None)
