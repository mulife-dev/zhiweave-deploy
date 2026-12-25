#!/bin/sh

# Project only log policy settings from versioned inputs into fixed-service
# runtime configs; database bindings, identity and secret references stay intact.
deployment_materialize_log_retention() {
  python3 -B - "$1" "$2" <<'PY'
import os
from pathlib import Path
import re
import sys
import tempfile

source_root, runtime_root = map(Path, sys.argv[1:])
plans = []
for service, section in (("base", "logging.operationLog"), ("cas", "logging.securityAudit")):
    source = source_root / service / "application.toml"
    target = runtime_root / service / "application.toml"
    if source.is_symlink() or target.is_symlink() or not source.is_file() or not target.is_file():
        raise SystemExit(f"log retention config source/target is unavailable: {service}")
    pattern = re.compile(r"^\[" + re.escape(section) + r"\][ \t]*(?:#.*)?\n.*?(?=^\[|\Z)", re.MULTILINE | re.DOTALL)
    blocks = list(pattern.finditer(source.read_text()))
    if len(blocks) != 1:
        raise SystemExit(f"log retention config requires one [{section}] source section")
    original = target.read_text()
    if len(list(pattern.finditer(original))) > 1:
        raise SystemExit(f"log retention runtime contains duplicate [{section}] sections")
    updated = pattern.sub("", original).rstrip() + "\n\n" + blocks[0].group(0).rstrip() + "\n"
    plans.append((target, updated))

# Read and validate both inputs before replacing either target.
for target, updated in plans:
    descriptor, temporary = tempfile.mkstemp(prefix=".log-retention-", dir=target.parent)
    try:
        with os.fdopen(descriptor, "w") as stream:
            stream.write(updated)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, target.stat().st_mode & 0o777)
        os.replace(temporary, target)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
PY
}

# Seed the shared policy only once. Web changes take precedence on every update.
deployment_prepare_log_retention() {
  python3 -B - "$1" "$2" "$ROOT/scripts" <<'PY'
import json
import os
from pathlib import Path
import sys
import tempfile
sys.path.insert(0, sys.argv.pop())
from deployment_toml import tomllib

source_root, directory = map(Path, sys.argv[1:])
if directory.is_symlink():
    raise SystemExit("system settings directory must not be a symlink")
directory.mkdir(mode=0o755, parents=True, exist_ok=True)
target = directory / "log-retention.json"
if target.is_symlink():
    raise SystemExit("log retention policy must not be a symlink")
if target.exists():
    if not target.is_file():
        raise SystemExit("log retention policy is not a regular file")
    sys.exit(0)
policies = {}
limits = {"retentionDays": (0,36500), "cleanupIntervalSeconds": (1,86400), "cleanupBatchSize": (1,5000), "cleanupMaxBatches": (1,100)}
for service, key in (("base", "operationLog"), ("cas", "securityAudit")):
    source = tomllib.loads((source_root / service / "application.toml").read_text())["logging"][key]
    policy = {field: source[field] for field in limits}
    for field, (minimum, maximum) in limits.items():
        if type(policy[field]) is not int or not minimum <= policy[field] <= maximum:
            raise SystemExit(f"invalid {key}.{field} retention default")
    policies[key] = policy
value = {"resourceVersion": 0, "policies": policies, "updatedBy": "", "updateTime": 0}
fd, temporary = tempfile.mkstemp(prefix=".retention-", dir=directory)
try:
    with os.fdopen(fd,"w") as stream:
        json.dump(value,stream)
        stream.flush()
        os.fsync(stream.fileno())
    os.chmod(temporary,0o644)
    # No overwrite if a concurrent initializer or Panel already saved a policy.
    try:
        os.link(temporary,target)
    except FileExistsError:
        pass
    fd = os.open(directory,os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)
finally:
    os.unlink(temporary)
PY
}
