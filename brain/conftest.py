"""Root conftest.py for brain test suite.

Adds the brain/ directory to sys.path so that the `evals` package
(brain/evals/) is importable from test files without being installed.
The `echo_brain` package is already importable via the editable install
(pip install -e .), but `evals` is a test-support package, not installed.
"""
import sys
from pathlib import Path

# brain/ directory (parent of this file)
_BRAIN_DIR = Path(__file__).parent
if str(_BRAIN_DIR) not in sys.path:
    sys.path.insert(0, str(_BRAIN_DIR))
