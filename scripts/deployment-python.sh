#!/bin/sh

# Check the host interpreter and TOML backend before deployment side effects.
deployment_require_python() {
  command -v python3 >/dev/null 2>&1 || { echo 'python3 (3.9 or newer) is required for deployment' >&2; return 1; }
  python3 -B "$1/scripts/deployment_toml.py"
}
