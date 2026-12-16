#!/bin/sh
# =============================================================================
#  Swarm entrypoint wrapper for the .NET services (mounted as a Swarm config).
#  The application images are not modified. This wrapper adds two things:
#
#  1. Docker secrets -> environment variables
#     The app reads DB_PASSWORD from the environment, never from a file. Every
#     secret mounted under /run/secrets/<NAME> is exported as $NAME, so the
#     password never appears in "docker service inspect" or in the compose file.
#
#  2. Graceful drain on SIGTERM (zero-downtime)
#     When Swarm stops a task (rolling update, scale down, node drain), it first
#     removes it from service discovery (DNS / VIP), then sends SIGTERM. We keep
#     serving for DRAIN_SECONDS so the gateway and the other services stop
#     sending new requests, THEN we forward SIGTERM to .NET, which finishes the
#     requests in progress and exits. Same idea as a Kubernetes "preStop: sleep".
# =============================================================================

log() { echo "[entrypoint] $*" >&2; }

# --- 1. secrets -> env ---------------------------------------------------------
for f in /run/secrets/*; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  case "$name" in *[!A-Za-z0-9_]*) log "skipping secret '$name' (not a valid variable name)"; continue ;; esac
  export "$name=$(cat "$f")"
  log "loaded secret $name"
done

# --- 2. start the app, then wait ----------------------------------------------
DRAIN_SECONDS="${DRAIN_SECONDS:-5}"
TERMINATING=""

on_term() {
  TERMINATING=1
  log "SIGTERM received: still serving for ${DRAIN_SECONDS}s while load balancers drop this task"
  sleep "$DRAIN_SECONDS"
  log "stopping the application gracefully"
  kill -TERM "$child" 2>/dev/null
}
trap on_term TERM INT

"$@" &
child=$!
log "started '$*' (pid $child)"

wait "$child"; rc=$?
# A trapped signal interrupts "wait": wait again for the real exit code.
if [ -n "$TERMINATING" ]; then wait "$child"; rc=$?; fi
log "application exited with code $rc"
exit "$rc"
