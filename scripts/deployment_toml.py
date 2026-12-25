"""Shared TOML reader and host Python preflight for deployment scripts."""
from pathlib import Path
import shlex
import sys

if sys.version_info < (3, 9):
    raise SystemExit("deployment requires Python 3.9 or newer; install it and select it as python3")

try:
    import tomllib
except ModuleNotFoundError as error:
    if error.name != "tomllib":
        raise
    try:
        import tomli as tomllib
    except ModuleNotFoundError as error:
        if error.name != "tomli":
            raise
        requirements = Path(__file__).with_name("requirements.txt")
        raise SystemExit(
            "deployment TOML reader is unavailable; Python 3.9/3.10 requires tomli. "
            "Install it before initialization/update:\n"
            f"{shlex.quote(sys.executable)} -m pip install -r {shlex.quote(str(requirements))}"
        ) from None
