#!/usr/bin/env bash
# Nightly k3s backup: datastore (sqlite), TLS/token, and local-path PVC data.
# k3s is stopped for a few seconds so state.db is copied consistently;
# running containers keep running (KillMode=process).
# Optionally uploads the archive to an encrypted restic repository (S3-compatible,
# e.g. Cloudflare R2) and reports the result to a Gatus external endpoint (see README).
set -euo pipefail

BACKUP_DIR=${BACKUP_DIR:-/var/backups/k3s}
KEEP=${KEEP:-14}
BACKUP_REMOTE=${BACKUP_REMOTE:-}   # optional scp target, e.g. user@nas:/volume1/backups/k3s
GATUS_URL=${GATUS_URL:-https://gatus.beaners.club}       # optional: Gatus base URL
GATUS_ENDPOINT_KEY=${GATUS_ENDPOINT_KEY:-host_nightly-backup}  # <group>_<name>, lowercased, spaces -> '-'
RESTIC_REPOSITORY=${RESTIC_REPOSITORY:-}                 # optional: unset = no off-box upload
BACKUP_HEARTBEAT_TOKEN=${BACKUP_HEARTBEAT_TOKEN:-}       # optional: unset = no heartbeat
R2_MAX_BYTES=${R2_MAX_BYTES:-6000000000}                 # optional: alert when the restic repo exceeds this (~6 GB; R2 free tier is 10 GB)
R2_HARD_MAX_BYTES=${R2_HARD_MAX_BYTES:-9000000000}       # optional: rolling cap; oldest snapshots are dropped to stay under it
R2_HEADROOM_BYTES=${R2_HEADROOM_BYTES:-1000000000}       # optional: room kept free under the cap for tonight's upload
R2_MIN_SNAPSHOTS=${R2_MIN_SNAPSHOTS:-3}                  # optional: never roll below this many snapshots
[ -f /etc/default/k3s-backup ] && . /etc/default/k3s-backup

stamp=$(date -u +%Y%m%dT%H%M%SZ)
out="$BACKUP_DIR/k3s-$stamp.tar.zst"
mkdir -p "$BACKUP_DIR"

# Report to Gatus; never fails the backup. Retries because Gatus runs inside k3s,
# which may still be starting. The token goes to curl via stdin, not argv.
heartbeat() {
  [ -n "$BACKUP_HEARTBEAT_TOKEN" ] || return 0
  local ok=$1 err=${2:-}
  for _ in $(seq 1 30); do
    if printf 'header = "Authorization: Bearer %s"\n' "$BACKUP_HEARTBEAT_TOKEN" |
       curl -fsS -m 10 -K - -X POST -G --data-urlencode "success=$ok" --data-urlencode "error=$err" \
         -o /dev/null "$GATUS_URL/api/v1/endpoints/$GATUS_ENDPOINT_KEY/external" 2>/dev/null; then
      echo "heartbeat sent (success=$ok)"
      return 0
    fi
    sleep 10
  done
  echo "heartbeat not delivered (success=$ok)" >&2
  return 0
}

stopped=0
on_exit() {
  local rc=$?
  [ "$stopped" -eq 1 ] && systemctl start k3s
  [ "$rc" -ne 0 ] && heartbeat false "backup-failed-exit-$rc"
  return 0
}
trap on_exit EXIT
stopped=1
systemctl stop k3s

# state.db-wal/-shm exist only while sqlite has them open: k3s v1.36.7+ checkpoints and removes them on a
# clean stop, so naming them unconditionally made tar exit 2 ("Cannot stat") and failed every backup.
paths=(server/db/state.db)
for f in server/db/state.db-wal server/db/state.db-shm; do
  [ -e "/var/lib/rancher/k3s/$f" ] && paths+=("$f")
done
paths+=(server/token server/agent-token server/tls server/cred storage)

# exit 1 = files changed while reading (PVC data); acceptable. Anything else fails the backup, with
# tar's own message in the journal (no longer discarded).
rc=0
tar --zstd -cf "$out.partial" -C /var/lib/rancher/k3s "${paths[@]}" || rc=$?
if [ "$rc" -gt 1 ]; then
  echo "tar failed (exit $rc)" >&2
  exit "$rc"
fi

mv "$out.partial" "$out"
systemctl start k3s
stopped=0

[ -n "$BACKUP_REMOTE" ] && scp -q -o BatchMode=yes "$out" "$BACKUP_REMOTE/"

# retention
ls -1t "$BACKUP_DIR"/k3s-*.tar.zst | tail -n +$((KEEP + 1)) | xargs -r rm -f
echo "backup written: $out ($(du -h "$out" | cut -f1))"

# Off-box copy via restic. Enabled only when RESTIC_REPOSITORY is set; the
# credentials (RESTIC_PASSWORD, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
# AWS_DEFAULT_REGION) come from /etc/default/k3s-backup and are never logged.
# Failure does not fail the local backup but reports a failed heartbeat.
#
# The archive is streamed UNCOMPRESSED under one fixed name (k3s.tar): restic then dedupes the unchanged parts
# night to night and compresses the rest itself (repo format v2). Uploading the .tar.zst file stored every night in
# full (zstd output doesn't dedupe), and its changing file name put each snapshot in its own forget group, so
# --keep-daily/--keep-weekly never removed anything (65 snapshots, ~20 GB by 2026-12-07). --group-by host,tags
# keeps one retention group whatever the snapshot path is.
FORGET=(forget --tag k3s --group-by "host,tags" --keep-daily 14 --keep-weekly 4 --prune --quiet)

upload_offsite() {
  [ -n "$RESTIC_REPOSITORY" ] || return 0
  local attempt
  for attempt in 1 2 3; do
    if zstd -dcq "$out" | restic backup --stdin --stdin-filename k3s.tar --tag k3s --compression auto --quiet &&
       restic "${FORGET[@]}"; then
      echo "offsite upload ok"
      return 0
    fi
    echo "offsite upload attempt $attempt failed" >&2
    [ "$attempt" -lt 3 ] && sleep $((attempt * 60))
  done
  return 1
}

# Repository size in bytes on stdout, or nothing if unknown (stats or parsing failed; a warning is logged).
repo_bytes() {
  local json bytes
  if ! json=$(restic stats --mode raw-data --json 2>/dev/null); then
    echo "WARNING: restic stats failed; repository size unknown" >&2
    return 0
  fi
  bytes=$(printf '%s' "$json" | grep -o '"total_size":[0-9]*' | head -n1 | cut -d: -f2)
  if ! [[ "$bytes" =~ ^[0-9]+$ ]]; then
    echo "WARNING: could not parse restic stats output; repository size unknown" >&2
    return 0
  fi
  printf '%s' "$bytes"
}

# Rolling cap, checked BEFORE uploading. Normal retention runs first; if the repo is still above
# R2_HARD_MAX_BYTES - R2_HEADROOM_BYTES, the OLDEST snapshots are forgotten one at a time (prune after each) until
# tonight's upload fits, never going below R2_MIN_SNAPSHOTS. Only if it still doesn't fit (or the size can't be read)
# is nothing uploaded, with r2-over-hard-cap. Either way the bucket stays at or under the cap.
over_cap=0
rolled=0
oldest_snapshot() {
  restic snapshots --tag k3s --json 2>/dev/null | grep -o '"short_id":"[0-9a-f]*"' | head -n1 | cut -d'"' -f4
}
snapshot_count() {
  restic snapshots --tag k3s --json 2>/dev/null | grep -o '"short_id":"' | wc -l
}
make_room() {
  [ -n "$RESTIC_REPOSITORY" ] || return 0
  local target=$((R2_HARD_MAX_BYTES - R2_HEADROOM_BYTES)) bytes id
  bytes=$(repo_bytes)
  [ -n "$bytes" ] && [ "$bytes" -le "$target" ] && return 0
  restic "${FORGET[@]}" || true
  for _ in $(seq 1 100); do
    bytes=$(repo_bytes)
    [ -n "$bytes" ] || break
    [ "$bytes" -le "$target" ] && return 0
    [ "$(snapshot_count)" -gt "$R2_MIN_SNAPSHOTS" ] || break
    id=$(oldest_snapshot)
    [ -n "$id" ] || break
    echo "repository $((bytes / 1048576)) MiB > $((target / 1048576)) MiB: dropping oldest snapshot $id"
    restic forget --quiet "$id" && restic prune --quiet || break
    rolled=$((rolled + 1))
  done
  echo "no room under the cap (or size unknown): NOT uploading tonight" >&2
  over_cap=1
  return 0
}

# Soft limit, checked after the upload: sets size_high=1 when the repo exceeds R2_MAX_BYTES.
size_high=0
check_repo_size() {
  [ -n "$RESTIC_REPOSITORY" ] || return 0
  local bytes
  bytes=$(repo_bytes)
  [ -n "$bytes" ] || return 0
  echo "restic repository size: $((bytes / 1048576)) MiB (limit $((R2_MAX_BYTES / 1048576)) MiB, cap $((R2_HARD_MAX_BYTES / 1048576)) MiB), $(snapshot_count) snapshots"
  if [ "$bytes" -gt "$R2_MAX_BYTES" ]; then
    echo "repository size exceeds limit" >&2
    size_high=1
  fi
  return 0
}

export RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION
make_room
[ "$rolled" -gt 0 ] && echo "rolled off $rolled old snapshot(s) to stay under the cap"

# Exactly one heartbeat per run. Precedence: backup-failed (EXIT trap) > r2-over-hard-cap >
# offsite-upload-failed > r2-size-high. All of these still exit 0 except the first.
if [ "$over_cap" -eq 1 ]; then
  heartbeat false r2-over-hard-cap
elif upload_offsite; then
  check_repo_size
  if [ "$size_high" -eq 1 ]; then
    heartbeat false r2-size-high
  else
    heartbeat true
  fi
else
  echo "offsite upload FAILED; local backup is intact" >&2
  heartbeat false offsite-upload-failed
fi
