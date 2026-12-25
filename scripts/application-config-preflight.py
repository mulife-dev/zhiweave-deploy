#!/usr/bin/env python3
"""Validate generated application ownership before a platform update mutates services."""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import tempfile
from deployment_toml import tomllib


def validate(root, writable=False):
    base = root / "apps/config"
    if not base.exists():
        if base.is_symlink():
            raise ValueError("application config root is redirected")
        return
    for path in (root / "apps", base):
        if path.is_symlink() or not path.is_dir():
            raise ValueError(f"application config root is redirected: {path}")
    for namespace in base.iterdir():
        if namespace.is_symlink() or not namespace.is_dir():
            raise ValueError(f"invalid generated namespace directory: {namespace}")
        for instance in namespace.iterdir():
            if instance.is_symlink() or not instance.is_dir():
                raise ValueError(f"invalid generated instance directory: {instance}")
            for application in instance.iterdir():
                if application.is_symlink() or not application.is_dir():
                    raise ValueError(f"invalid generated application directory: {application}")
                config = application / "application.toml"
                if config.is_symlink() or not config.is_file():
                    raise ValueError(f"generated application configuration is missing or redirected: {config}")
                value = tomllib.loads(config.read_text())
                identity, deployment = value.get("applicationInfo", {}), value.get("deployment", {})
                if (not re.fullmatch(r"[A-Za-z0-9_-]+", identity.get("uuid", ""))
                    or identity.get("name") != application.name
                    or deployment.get("namespace") != namespace.name
                    or deployment.get("deploymentId") != instance.name):
                    raise ValueError(f"generated application configuration ownership is inconsistent: {config}")
                # The update consumes these generated artifacts later. Check
                # redirection before any core service has been recreated.
                for category in ("compose", "runtime"):
                    parent = root / "apps" / category
                    parts = [parent, parent / namespace.name, parent / namespace.name / instance.name]
                    if category == "compose":
                        parts += [parts[-1] / application.name, parts[-1] / application.name / "docker-compose.yaml"]
                    for path in parts:
                        if path.is_symlink():
                            raise ValueError(f"generated application artifact is redirected: {path}")
                marker = application / "native-runtime.json"
                if marker.exists() and not marker.is_symlink():
                    native = json.loads(marker.read_text())
                    if native.get("apiVersion") != "magic.native-runtime/v1" or not isinstance(native.get("components"), list) or not native["components"]:
                        raise ValueError(f"generated native runtime declaration is invalid: {marker}")
                for filename in ("application.toml", "native-runtime.json"):
                    path = application / filename
                    if path.is_symlink() or path.exists() and not stat.S_ISREG(path.stat().st_mode):
                        raise ValueError(f"generated application artifact is redirected or not regular: {path}")
                    if writable and path.exists() and not os.access(path, os.W_OK):
                        raise ValueError(f"generated application artifact is not writable: {path}")
                if writable:
                    # sed -i and atomic refresh replace files through their parent.
                    # Probe a finite generated directory, never a data or secret root.
                    with tempfile.NamedTemporaryFile(prefix=".update-preflight-", dir=application):
                        pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("root", type=Path)
    parser.add_argument("--writable", action="store_true")
    args = parser.parse_args()
    try:
        validate(args.root, args.writable)
    except (OSError, ValueError) as error:
        raise SystemExit(f"application config update preflight failed: {error}")
