#!/usr/bin/env python3
"""Cold, same-host deployment snapshots. No service stop/start or database writer."""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
from datetime import datetime, timezone

ROOTS = (
    'services/.env', 'services/images.lock.json', 'services/config',
    'services/compose', 'services/platform', 'services/oem',
    'services/runtime', 'services/data', 'services/secret',
    'apps/config', 'apps/compose', 'apps/runtime', 'apps/data',
    'apps/releases', 'apps/deployments',
)
FORMAT = 'magic.platform-snapshot/v1'


class SnapshotError(ValueError):
    pass


def owned_path(name):
    return any(name == root or name.startswith(root + '/') for root in ROOTS)


def check_stopped(root):
    # Inspect mounts, not names: installed native components have unique names.
    ids = subprocess.run(['docker', 'ps', '-aq'], check=True, text=True, capture_output=True).stdout.split()
    if not ids:
        return
    containers = json.loads(subprocess.run(['docker', 'inspect', *ids], check=True, text=True, capture_output=True).stdout)
    for container in containers:
        state = container.get('State', {})
        if not (state.get('Running') or state.get('Restarting') or state.get('Paused')):
            continue
        for mount in container.get('Mounts', []):
            source = Path(mount.get('Source', '/')).resolve()
            if source == root or root in source.parents or source in root.parents:
                raise SnapshotError('deployment has active containers; run stop.sh and verify all workloads are stopped first')


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def backup(root, output):
    root = root.resolve()
    output = output.resolve()
    if output == root or root in output.parents:
        raise SnapshotError('snapshot output must be outside the deployment directory')
    if not (root / 'services/.env').is_file():
        raise SnapshotError('deployment is not initialized')
    if output.exists() or Path(str(output) + '.json').exists():
        raise SnapshotError('snapshot output or manifest already exists')
    check_stopped(root)
    paths = []
    selected = []
    for name in ROOTS:
        source = root / name
        if source.is_symlink():
            raise SnapshotError('snapshot roots must not be symbolic links')
        if not source.exists():
            continue
        selected.append(name)
        paths.append(source)
        if source.is_dir():
            paths.extend(sorted(source.rglob('*')))
    for path in paths:
        if not (stat.S_ISDIR(path.lstat().st_mode) or stat.S_ISREG(path.lstat().st_mode)):
            raise SnapshotError('snapshot contains a link or special file; materialize regular deployment files before backup')
    output.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.platform-snapshot-', dir=output.parent)
    os.close(fd)
    temporary = Path(temporary)
    before = {path: (path.stat().st_ino, path.stat().st_size, path.stat().st_mtime_ns) for path in paths}
    published = False
    manifest = {'apiVersion': FORMAT, 'createdAt': datetime.now(timezone.utc).isoformat(),
                'deploymentRoot': str(root), 'roots': selected, 'files': []}
    try:
        with tarfile.open(temporary, 'w:gz', dereference=True) as archive:
            for source in paths:
                info = archive.gettarinfo(str(source), arcname=source.relative_to(root).as_posix())
                if info.isfile():
                    with source.open('rb') as stream:
                        archive.addfile(info, stream)
                else:
                    archive.addfile(info)
                manifest['files'].append(info.name)
        # Detect workload restarts during the copy rather than publishing a
        # snapshot that may span two database states. Maintenance must prevent
        # starting services or writing deployment files throughout this command.
        check_stopped(root)
        for source, expected in before.items():
            current = source.stat()
            if (current.st_ino, current.st_size, current.st_mtime_ns) != expected:
                raise SnapshotError('deployment files changed during snapshot; keep maintenance mode throughout backup')
        manifest['sha256'] = sha256(temporary)
        os.chmod(temporary, 0o600)
        # Exclusive publication: never silently replace an existing snapshot.
        os.link(temporary, output)
        published = True
        metadata = Path(str(output) + '.json')
        with metadata.open('x') as stream:
            os.chmod(metadata, 0o600)
            json.dump(manifest, stream, indent=2)
            stream.write('\n')
        published = False
        print('Cold snapshot created; store the archive and manifest securely together.')
    finally:
        if published:
            output.unlink(missing_ok=True)
        temporary.unlink(missing_ok=True)


def verify(archive_path, root=None):
    manifest = json.loads(Path(str(archive_path) + '.json').read_text())
    if manifest.get('apiVersion') != FORMAT or manifest.get('sha256') != sha256(archive_path):
        raise SnapshotError('snapshot format or checksum is invalid')
    if root is not None and manifest.get('deploymentRoot') != str(root.resolve()):
        raise SnapshotError('snapshot belongs to a different deployment root; portable migration is not supported')
    roots = manifest.get('roots', [])
    if not roots or len(set(roots)) != len(roots) or any(name not in ROOTS for name in roots):
        raise SnapshotError('snapshot root manifest is invalid')
    with tarfile.open(archive_path, 'r:gz') as archive:
        members = archive.getmembers()
        names = []
        for entry in members:
            path = PurePosixPath(entry.name)
            if path.is_absolute() or '..' in path.parts or str(path) != entry.name or not owned_path(entry.name):
                raise SnapshotError('snapshot contains an invalid deployment path')
            if not any(entry.name == name or entry.name.startswith(name + '/') for name in roots):
                raise SnapshotError('snapshot file is outside its declared roots')
            if not (entry.isfile() or entry.isdir()) or entry.mode & 0o7000:
                raise SnapshotError('snapshot contains unsupported links, special files or privilege bits')
            names.append(entry.name)
        if len(set(names)) != len(names) or names != manifest.get('files'):
            raise SnapshotError('snapshot file manifest does not match archive entries')
    return manifest


def restore(root, archive_path, replace=False):
    root = root.resolve()
    manifest = verify(archive_path, root)
    check_stopped(root)
    for name in manifest['roots']:
        target = root / name
        if any(parent.is_symlink() for parent in [target, *target.parents]):
            raise SnapshotError('restore targets must not traverse symbolic links')
        if target.exists() and not replace:
            raise SnapshotError('restore target exists; inspect backup and use --replace to preserve and replace the stopped state')
    # Stage entirely before touching the target. Keep displaced state for
    # recovery if a later path swap fails; never recursively delete it.
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
    displaced = root / ('.recovery-old-' + stamp)
    stage = Path(tempfile.mkdtemp(prefix='.platform-restore-', dir=root.parent))
    swaps = []
    remove_stage = True
    try:
        with tarfile.open(archive_path, 'r:gz') as archive:
            archive.extractall(stage, filter='data')
        # Restore recorded numeric owners for stopped DB/secret bind mounts.
        # This is intentionally a host-admin operation; fail before publication
        # if the operator cannot restore ownership.
        with tarfile.open(archive_path, 'r:gz') as archive:
            for entry in reversed(archive.getmembers()):
                target = stage / entry.name
                os.chown(target, entry.uid, entry.gid)
                os.chmod(target, entry.mode)
        check_stopped(root)
        for name in manifest['roots']:
            target = root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            saved = None
            if target.exists():
                saved = displaced / name
                saved.parent.mkdir(parents=True, exist_ok=True)
                os.replace(target, saved)
            swaps.append((name, saved))
            os.replace(stage / name, target)
        print('Stopped state restored. Previous state is preserved when replaced; run preflight and reconcile runtime identities before start.sh.')
    except Exception:
        try:
            for name, saved in reversed(swaps):
                target = root / name
                staged = stage / name
                if target.exists() and not staged.exists():
                    staged.parent.mkdir(parents=True, exist_ok=True)
                    os.replace(target, staged)
                if saved is not None and saved.exists():
                    os.replace(saved, target)
        except OSError:
            remove_stage = False
            raise SnapshotError('restore and rollback failed; retain the staging directory and recovery-old state for manual recovery')
        raise
    finally:
        if remove_stage:
            shutil.rmtree(stage)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    if sys.version_info < (3, 12):
        parser.error('Python 3.12 or later is required')
    sub = parser.add_subparsers(dest='command', required=True)
    create = sub.add_parser('backup')
    create.add_argument('--root', type=Path, required=True)
    create.add_argument('--output', type=Path, required=True)
    check = sub.add_parser('verify')
    check.add_argument('--archive', type=Path, required=True)
    recovery = sub.add_parser('restore')
    recovery.add_argument('--root', type=Path, required=True)
    recovery.add_argument('--archive', type=Path, required=True)
    recovery.add_argument('--replace', action='store_true')
    args = parser.parse_args()
    os.umask(0o077)
    try:
        if args.command == 'backup':
            backup(args.root, args.output)
        elif args.command == 'restore':
            restore(args.root, args.archive, args.replace)
        else:
            verify(args.archive)
            print('Snapshot checksum and deployment paths verified.')
    except SnapshotError as error:
        print(str(error), file=sys.stderr)
        return 1
    except (ValueError, OSError, tarfile.TarError, subprocess.SubprocessError):
        # Docker stderr and file contents may contain private configuration.
        # Provide a stable failure without echoing arbitrary tool output.
        print('Snapshot operation failed: verify stopped workloads, same-host root, archive integrity, filesystem permissions and target replacement policy.', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
