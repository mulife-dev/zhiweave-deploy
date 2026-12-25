#!/bin/sh

# One process lock for lifecycle entrypoints. The descriptor is inherited by
# nested initialize/start calls and the lock lives outside reset/snapshot roots.
deployment_lock_lifecycle() {
  lifecycle_root=$1
  lifecycle_lock="$lifecycle_root/services/.lifecycle.lock"
  command -v flock >/dev/null 2>&1 || { echo 'flock is required' >&2; return 1; }
  [ -d "$lifecycle_root/services" ] && [ ! -L "$lifecycle_root/services" ] && [ ! -L "$lifecycle_lock" ] || {
    echo 'lifecycle lock location is unavailable or redirected' >&2; return 1;
  }
  if [ "$(readlink "/proc/$$/fd/9" 2>/dev/null || true)" != "$lifecycle_lock" ]; then
    lifecycle_umask=$(umask)
    umask 077
    exec 9>>"$lifecycle_lock"
    umask "$lifecycle_umask"
  fi
  flock -n 9 || { echo 'another lifecycle command is executing in this deployment' >&2; return 1; }
}
