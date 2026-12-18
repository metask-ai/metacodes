import importlib.util
import os
import sys

SUPPORT = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "apps", "cli", "tui-rs", "tests", "support")
if SUPPORT not in sys.path:
    sys.path.insert(0, SUPPORT)
_spec = importlib.util.spec_from_file_location(__name__, os.path.join(SUPPORT, "screen.py"))
_model = importlib.util.module_from_spec(_spec)
sys.modules[__name__] = _model
_spec.loader.exec_module(_model)
