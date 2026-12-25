#!/usr/bin/env python3
"""Rebind installed native runtimes to pulled tags during a development update.

The published package is unchanged. Only generated runtime configuration and
its container ownership snapshot are advanced under the Panel lifecycle lock.
"""

import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from deployment_toml import tomllib


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.PIPE).strip()


def atomic_write(path, payload):
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix=".native-refresh-", delete=False) as file:
        temporary = Path(file.name)
        try:
            os.fchmod(file.fileno(), path.stat().st_mode & 0o777 if path.exists() else 0o600)
            file.write(payload)
            file.flush()
            os.fsync(file.fileno())
        except BaseException:
            temporary.unlink(missing_ok=True)
            raise
    os.replace(temporary, path)
    directory = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


def inspect_image(address):
    image = json.loads(run("docker", "image", "inspect", address))[0]
    frozen_path = os.environ.get("MAGIC_UPDATE_OPERATION_FILE")
    if frozen_path:
        frozen = json.loads(Path(frozen_path).read_text())
        if frozen.get("images", {}).get(address) != image["Id"]:
            raise RuntimeError(f"native image differs from frozen update: {address}")
    repository = address.split("@", 1)[0]
    if ":" in repository.rsplit("/", 1)[-1]:
        repository = repository.rsplit(":", 1)[0]
    references = image.get("RepoDigests") or []
    for reference in references:
        name, separator, digest = reference.partition("@")
        if separator and name.removeprefix("docker.io/") == repository.removeprefix("docker.io/"):
            return digest, image["Id"]
    return image["Id"], image["Id"]


def inspect_container(name):
    try:
        return json.loads(run("docker", "container", "inspect", name))[0]
    except subprocess.CalledProcessError as error:
        detail = error.stderr if isinstance(error.stderr, str) else (error.stderr or b"").decode()
        if "No such" in detail:
            return None
        raise RuntimeError(f"native component inspection failed: {name}") from error


def replace_toml_digest(source, old, new):
    pattern = rb"(?m)^(imageDigest\s*=\s*['\"])([^'\"]+)(['\"]\s*)$"
    matches = list(re.finditer(pattern, source))
    if len(matches) != 1 or matches[0].group(2).decode() not in (old, new):
        raise RuntimeError("saved native application image digest is inconsistent")
    return re.sub(pattern, lambda m: m.group(1) + new.encode() + m.group(3), source)


def snapshot_digest(config, runtime, compose):
    return hashlib.sha256(config + b"\0" + runtime + b"\0" + compose).hexdigest()


def component_order(components):
    by_key = {value["key"]: value for value in components}
    if len(by_key) != len(components):
        raise RuntimeError("native component keys are duplicated")
    visited, visiting, ordered = set(), set(), []

    def visit(key):
        if key in visiting:
            raise RuntimeError("native component dependency cycle")
        if key in visited:
            return
        if key not in by_key:
            raise RuntimeError(f"native component dependency is missing: {key}")
        visiting.add(key)
        for dependency in by_key[key].get("dependsOn") or []:
            visit(dependency["componentRef"])
        visiting.remove(key)
        visited.add(key)
        ordered.append(by_key[key])

    for key in sorted(by_key):
        visit(key)
    return ordered


def component_service_name(native, project, key):
    return f"{project}-{key}"


def ready(name, require_health=False):
    for _ in range(60):
        container = inspect_container(name)
        if container is None:
            time.sleep(2)
            continue
        state = container["State"]
        if state.get("Running") and not state.get("Restarting"):
            health = state.get("Health")
            if require_health:
                if health is None:
                    raise RuntimeError(f"isolated native component requires a Docker HEALTHCHECK: {name}")
                status = health.get("Status")
                if status == "healthy":
                    return container
                if status == "unhealthy":
                    raise RuntimeError(f"isolated native component healthcheck reported unhealthy: {name}")
            elif not health or health.get("Status") == "healthy":
                return container
        time.sleep(2)
    raise RuntimeError(f"refreshed native component did not become ready: {name}")


def probe_component(component, service):
    probe = component.get("readiness")
    if not probe:
        return
    if component.get("networkScope") == "appInternal" or probe.get("type") == "containerHealth":
        return
    ports = {value.get("key"): value.get("port") for value in component.get("ports") or []}
    port = ports.get(probe.get("portRef"))
    retries = probe.get("retries")
    timeout = probe.get("timeoutSeconds")
    if not isinstance(port, int) or not 1 <= port <= 65535 or not isinstance(retries, int) or retries < 1 or not isinstance(timeout, int) or timeout < 1:
        raise RuntimeError(f"native readiness declaration is invalid: {service}")
    if probe.get("type") == "http":
        path = probe.get("path")
        if not isinstance(path, str) or not path.startswith("/"):
            raise RuntimeError(f"native HTTP readiness path is invalid: {service}")
        command = ["docker", "exec", "magicpanel", "wget", "-q", "-T", str(timeout), "-O", "/dev/null",
                   f"http://{service}:{port}{path}"]
    elif probe.get("type") == "tcp":
        command = ["docker", "exec", "magicpanel", "nc", "-z", "-w", str(timeout), service, str(port)]
    else:
        raise RuntimeError(f"native readiness type is invalid: {service}")
    for attempt in range(retries):
        result = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                timeout=timeout + 5, check=False)
        if result.returncode == 0:
            return
        if attempt + 1 < retries:
            time.sleep(1)
    raise RuntimeError(f"refreshed native component readiness failed: {service}")


def deployment_refresh_state(runtime_root, application, application_uuid, deployment):
    """Use Installer's owned execution receipt, never infer admission from files."""
    directory = runtime_root / "deployments" / application
    record_path = directory / "record.json"
    for path in (directory.parent, directory, record_path):
        if path.is_symlink() or not path.exists():
            raise RuntimeError(f"native deployment receipt is missing or redirected: {path}")
    record = json.loads(record_path.read_bytes())
    if (not isinstance(record, dict) or record.get("apiVersion") != "magic.deployment-record/v1"
        or record.get("applicationUUID") != application_uuid
        or record.get("applicationName") != application):
        raise RuntimeError("native deployment receipt belongs to another installation")
    for field in ("releaseDigest", "deploymentRevisionDigest", "authorizationCatalogDigest"):
        if not deployment.get(field) or record.get(field) != deployment[field]:
            raise RuntimeError(f"native deployment receipt binding is inconsistent: {field}")
    status, phase = record.get("status"), record.get("phase")
    phases = {"ready": {"complete", "lifecycle-activate"}, "disabled": {"lifecycle-disable"},
              "aborted": {"lifecycle-abort"}, "uninstalled": {"lifecycle-uninstall"}}
    if (status not in (*phases, "pending", "failed")
        or not isinstance(phase, str) or not phase.strip()
        or status in phases and phase not in phases[status]):
        raise RuntimeError("native deployment receipt has an invalid lifecycle state")
    return status, phase


def refresh(root, manifest):
    application = manifest.parent.name
    deployment_id = manifest.parent.parent.name
    namespace = manifest.parent.parent.parent.name
    if not all(re.fullmatch(r"[A-Za-z0-9_-]+", value) for value in (namespace, deployment_id, application)):
        raise RuntimeError(f"invalid native runtime path: {manifest}")
    runtime_root = root / "apps/runtime" / namespace / deployment_id
    config_path = manifest.parent / "application.toml"
    compose_path = root / "apps/compose" / namespace / deployment_id / application / "docker-compose.yaml"
    snapshot_path = runtime_root / "packaged-lifecycle.json"
    journal_path = runtime_root / "native-refresh.json"
    for path in (manifest.parent, manifest.parent.parent, manifest.parent.parent.parent,
                 compose_path.parent, compose_path.parent.parent, runtime_root.parent):
        if path.is_symlink():
            raise RuntimeError(f"native runtime owner is redirected: {path}")
    for path in (manifest, config_path, compose_path, runtime_root):
        if path.is_symlink() or not path.exists():
            raise RuntimeError(f"native runtime artifact is missing or redirected: {path}")
    lock_path = runtime_root / "panel-control.lock"
    if lock_path.is_symlink():
        raise RuntimeError("native lifecycle lock is redirected")
    with lock_path.open("a+b") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError(f"native installation is busy: {namespace}/{deployment_id}") from error
        old_config = config_path.read_bytes()
        old_runtime = manifest.read_bytes()
        compose = compose_path.read_bytes()
        native = json.loads(old_runtime)
        config = tomllib.loads(old_config.decode())
        application_uuid = config.get("applicationInfo", {}).get("uuid", "")
        if (not re.fullmatch(r"[A-Za-z0-9_-]+", application_uuid)
            or config.get("applicationInfo", {}).get("name") != application
            or config.get("deployment", {}).get("namespace") != namespace
            or config.get("deployment", {}).get("deploymentId") != deployment_id):
            raise RuntimeError("native runtime instance ownership is inconsistent")
        journal = None
        if journal_path.exists():
            if journal_path.is_symlink():
                raise RuntimeError("native refresh journal is redirected")
            journal = json.loads(journal_path.read_bytes())
            if journal.get("namespace") != namespace or journal.get("applicationUUID") != application_uuid or journal.get("deploymentId") != deployment_id:
                raise RuntimeError("native refresh journal belongs to another installation")
        components = native.get("components")
        if native.get("apiVersion") != "magic.native-runtime/v1" or not isinstance(components, list) or not components:
            raise RuntimeError(f"invalid native runtime manifest: {manifest}")
        ordered = component_order(components)
        status, phase = deployment_refresh_state(runtime_root, application, application_uuid, config["deployment"])
        if status not in ("ready", "disabled") and journal is not None:
            raise RuntimeError("native refresh journal conflicts with deployment state; lifecycle recovery is required")
        if status in ("pending", "failed"):
            # A partial deployment belongs to the deployment coordinator's
            # retry/cancel flow. Development image refresh must not finish it,
            # change its configuration, or create its missing components.
            print(f"Skipped native runtime update: {namespace}/{deployment_id}/{application} "
                  f"(deployment {status} at {phase}; use deployment task recovery)")
            return
        project = "native-" + hashlib.sha256((namespace + "\0" + application_uuid).encode()).hexdigest()[:12]
        if status in ("aborted", "uninstalled"):
            for component in components:
                key = component.get("key", "")
                if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", key):
                    raise RuntimeError(f"native component key is invalid: {key}")
                if inspect_container(component_service_name(native, project, key)) is not None:
                    raise RuntimeError(f"{status} native runtime still has containers: {namespace}/{deployment_id}: {key}")
            return
        container_states = {}
        changes = {}
        absent = []
        for component in components:
            key = component.get("key", "")
            image = component.get("image", "")
            if not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", key) or not image:
                raise RuntimeError(f"native component image reference is invalid: {key}")
            service = component_service_name(native, project, key)
            container = inspect_container(service)
            if container is None:
                absent.append(key)
                continue
            labels = container["Config"].get("Labels") or {}
            expected_compose = f"/var/app/application-runtime/compose/{namespace}/{deployment_id}/{application}/docker-compose.yaml"
            if (labels.get("com.docker.compose.project") != project
                or labels.get("com.docker.compose.service") != service
                or labels.get("com.docker.compose.project.config_files") != expected_compose
                or labels.get("com.docker.compose.project.working_dir") != expected_compose.rsplit("/", 1)[0]
                or container["Name"] != "/" + service
                or container["Config"].get("Image") != image):
                raise RuntimeError(f"native container ownership is inconsistent: {service}")
            digest, image_id = inspect_image(image)
            container_states[key] = (service, container, digest, image_id)
            if container["Image"] != image_id or component.get("imageDigest") != digest:
                changes[key] = digest
        if absent:
            raise RuntimeError(f"native installation has missing components: {namespace}/{deployment_id}: {absent}")
        if not changes and journal is None:
            return
        if len(changes) != len(components):
            # A multi-component installation is advanced as one unit.
            changes = {component["key"]: container_states[component["key"]][2] for component in components}
        running = {key: value[1]["State"].get("Running", False) for key, value in container_states.items()}
        if journal is None and len(set(running.values())) != 1:
            raise RuntimeError(f"native components have mixed lifecycle states: {namespace}/{deployment_id}")
        if journal is not None and not isinstance(journal.get("wasRunning"), bool):
            raise RuntimeError("native refresh journal has no prior lifecycle state")
        desired_running = journal["wasRunning"] if journal else all(running.values())
        native_copy = json.loads(old_runtime)
        for component in native_copy["components"]:
            component["imageDigest"] = changes[component["key"]]
        new_runtime = json.dumps(native_copy, separators=(",", ":"), ensure_ascii=False).encode()
        primary = native_copy["components"][0]
        old_primary = components[0].get("imageDigest")
        new_config = replace_toml_digest(old_config, old_primary, primary["imageDigest"])
        old_hash = snapshot_digest(old_config, old_runtime, compose)
        new_hash = snapshot_digest(new_config, new_runtime, compose)
        if journal is not None and journal.get("newHash") != new_hash:
            raise RuntimeError("native refresh journal target changed; recovery is required")
        if snapshot_path.exists():
            if snapshot_path.is_symlink():
                raise RuntimeError("native lifecycle snapshot is redirected")
            snapshot = json.loads(snapshot_path.read_bytes())
            if (snapshot.get("Namespace") != namespace or snapshot.get("ApplicationUUID") != application_uuid
                or snapshot.get("ApplicationName") != application or snapshot.get("ConfigDigest") not in
                (old_hash, new_hash, journal.get("oldHash") if journal else "")):
                raise RuntimeError("native lifecycle snapshot is inconsistent")
            if snapshot.get("DesiredState") == "uninstalled":
                raise RuntimeError("uninstalled native runtime still has containers")
            if snapshot.get("DesiredState") == "disabled" and desired_running:
                raise RuntimeError("disabled native runtime has running components")
            previous = {value["Key"]: value for value in snapshot.get("Components", [])}
            for key, (_, container, _, _) in container_states.items():
                value = previous.get(key)
                if (value and value.get("ContainerID") and
                    (value["ContainerID"] != container["Id"] or value["ImageID"] != container["Image"]) and
                    not (journal and container["Image"] == container_states[key][3])):
                    raise RuntimeError(f"native component receipt is inconsistent: {key}")
        else:
            snapshot = None
        if journal is None:
            atomic_write(journal_path, json.dumps({"namespace": namespace,
                "applicationUUID": application_uuid, "deploymentId": deployment_id, "oldHash": old_hash,
                "newHash": new_hash, "wasRunning": desired_running}, separators=(",", ":")).encode())
        atomic_write(config_path, new_config)
        atomic_write(manifest, new_runtime)
        # Run Compose from Panel so its persisted config_files label retains
        # the container path used by Runner's ownership checks.
        command = ["docker", "exec", "magicpanel", "docker", "compose", "-p", project, "-f",
                   f"/var/app/application-runtime/compose/{namespace}/{deployment_id}/{application}/docker-compose.yaml",
                   "up", "-d", "--pull", "never", "--no-build", "--no-deps", "--force-recreate"]
        recreate = any(value[1]["Image"] != value[3] for value in container_states.values()) or (
            desired_running and not all(running.values()))
        updated = {}
        if recreate:
            for component in ordered:
                key = component["key"]
                service = container_states[key][0]
                require_health = (component.get("networkScope") == "appInternal") or (
                    (component.get("readiness") or {}).get("type") == "containerHealth"
                )
                subprocess.run(command + ([] if desired_running else ["--no-start"]) + [service], check=True)
                updated[key] = ready(service, require_health=require_health) if desired_running else inspect_container(service)
                if desired_running:
                    probe_component(component, service)
        for component in ordered:
            key = component["key"]
            service = container_states[key][0]
            require_health = (component.get("networkScope") == "appInternal") or (
                (component.get("readiness") or {}).get("type") == "containerHealth"
            )
            container = updated.get(key) or (ready(service, require_health=require_health) if desired_running else inspect_container(service))
            if container["Image"] != container_states[key][3]:
                raise RuntimeError(f"native component is not running the refreshed image: {service}")
            updated[key] = container
        if not desired_running:
            for component in reversed(ordered):
                container = updated[component["key"]]
                if container["State"].get("Running"):
                    subprocess.run(["docker", "stop", container["Id"]], check=True)
        if snapshot is not None:
            snapshot["ConfigDigest"] = new_hash
            previous = {value["Key"]: value for value in snapshot.get("Components", [])}
            result = []
            for component in components:
                key = component["key"]
                value = previous.get(key, {"Key": key})
                value["ContainerID"] = updated[key]["Id"]
                value["ImageID"] = updated[key]["Image"]
                policy = updated[key]["HostConfig"]["RestartPolicy"]
                value["RestartPolicy"] = policy.get("Name") or "no"
                result.append(value)
            snapshot["Components"] = result
            atomic_write(snapshot_path, json.dumps(snapshot, separators=(",", ":")).encode())
        journal_path.unlink()
        print(f"Refreshed native runtime: {namespace}/{deployment_id}/{application}")


def main():
    if len(sys.argv) != 2:
        raise RuntimeError("usage: native-runtime-refresh.py DEPLOYMENT_ROOT")
    root = Path(sys.argv[1]).resolve()
    for manifest in sorted((root / "apps/config").glob("*/*/*/native-runtime.json")):
        refresh(root, manifest)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, RuntimeError) as error:
        print(f"native development refresh failed: {error}", file=sys.stderr)
        sys.exit(1)
