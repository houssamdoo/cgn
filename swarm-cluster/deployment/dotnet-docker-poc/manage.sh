#!/usr/bin/env bash
#
# manage.sh - Deploy and operate the School app (.NET frontend + API + PostgreSQL)
# on Docker Swarm, one stack per environment (dev, preprod, prod...).
#
# Run './manage.sh help' for the full help.
#
set -uo pipefail

# ----------------------------------------------------------------------------
# Settings (override with environment variables)
# ----------------------------------------------------------------------------
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REGISTRY="${REGISTRY:-127.0.0.1:5000}"              # cluster registry (see registry/)
APP_SRC="${APP_SRC:-$HOME/dotnet-docker-poc}"         # application source code
GLUSTER_ROOT="${GLUSTER_ROOT:-/mnt/gluster}"          # shared storage mounted on every node
GLUSTER_DB_ROOT="${GLUSTER_DB_ROOT:-/mnt/gluster-db}" # GlusterFS volume for PostgreSQL data (db-workload profile)
GATEWAY_NODES="${GATEWAY_NODES:-swarm-01 swarm-02 swarm-03}"
GATEWAY_IP="${GATEWAY_IP:-10.10.10.211}"              # node used by 'traffic' (any gateway node)
HAPROXY_IMAGE="haproxy:3.4-alpine3.24"
APP_UID=1654                                          # 'app' user of the .NET runtime images

export REGISTRY

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
  c_info=$'\e[1;34m'; c_ok=$'\e[1;32m'; c_warn=$'\e[1;33m'; c_err=$'\e[1;31m'
  c_cmd=$'\e[1;36m'; c_dim=$'\e[2m'; c_off=$'\e[0m'
else
  c_info=""; c_ok=""; c_warn=""; c_err=""; c_cmd=""; c_dim=""; c_off=""
fi
info()    { echo "${c_info}[INFO]${c_off} $*"; }
ok()      { echo "${c_ok}[ OK ]${c_off} $*"; }
warn()    { echo "${c_warn}[WARN]${c_off} $*"; }
die()     { echo "${c_err}[FAIL]${c_off} $*" >&2; exit 1; }
section() { echo; echo "${c_info}=== $* ===${c_off}"; }

# Print a command like a shell prompt, then run it. Returns its exit code.
run() {
  echo "${c_cmd}\$ $*${c_off}"
  "$@"
}

# Same, for a command given as one string (pipes, redirections).
run_sh() {
  echo "${c_cmd}\$ $1${c_off}"
  bash -c "$1"
}

short_hash() { sha256sum "$1" | cut -c1-10; }

need() { command -v "$1" >/dev/null 2>&1 || die "'$1' is required but not installed."; }

# ----------------------------------------------------------------------------
# Environment loading
# ----------------------------------------------------------------------------
list_envs() { (cd "$ROOT/envs" && ls ./*.env 2>/dev/null | sed 's#^\./##; s#\.env$##' | tr '\n' ' '); }

load_env() {
  local env="${1:-}"
  [[ -n "$env" ]] || die "Missing environment. Available: $(list_envs)"
  local file="$ROOT/envs/${env}.env"
  [[ -f "$file" ]] || die "Unknown environment '$env' (no $file). Available: $(list_envs)"
  set -a
  # shellcheck disable=SC1090
  . "$file"
  set +a
  [[ -n "${STACK:-}" && -n "${DOMAIN:-}" && -n "${VERSION:-}" ]] || die "$file must define STACK, DOMAIN and VERSION."
}

compose_files() {
  echo "-c $ROOT/postgres/docker-compose.yaml -c $ROOT/backend/docker-compose.yaml -c $ROOT/frontend/docker-compose.yaml"
}

# Create a directory on GlusterFS (root-owned mount: uses sudo only if needed).
ensure_shared_dir() {
  local dir="$1" owner="${2:-}"
  if [[ -d "$dir" && ( -z "$owner" || "$(stat -c %u "$dir")" == "$owner" ) ]]; then
    ok "Shared directory ready: $dir"
    return
  fi
  mountpoint -q "$GLUSTER_ROOT" || die "$GLUSTER_ROOT is not mounted. Set up GlusterFS first (~/glusterfs-lab)."
  run sudo mkdir -p "$dir" || die "Cannot create $dir"
  [[ -z "$owner" ]] || run sudo chown "$owner:$owner" "$dir" || die "Cannot chown $dir"
  ok "Shared directory ready: $dir"
}

ensure_db_secret() {
  local dir="$ROOT/secrets/$STACK" file="$ROOT/secrets/$STACK/db_password.txt"
  if [[ -s "$file" ]]; then
    ok "DB password secret file exists: secrets/$STACK/db_password.txt"
  else
    mkdir -p "$dir" && chmod 700 "$dir"
    (umask 077; openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24 > "$file")
    ok "Generated a random DB password: secrets/$STACK/db_password.txt"
  fi
}

image_exists() {   # image_exists <repo> <tag>
  curl -sf -o /dev/null \
    -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.docker.distribution.manifest.list.v2+json' \
    "http://${REGISTRY}/v2/$1/manifests/$2"
}

# ============================================================================
# init: one-time cluster setup (node labels, registry, TLS cert, gateway)
# ============================================================================
cmd_init() {
  need docker; need openssl

  section "Node labels (gateway placement)"
  local n
  for n in $GATEWAY_NODES; do
    run docker node update --label-add apigateway=true "$n" >/dev/null && ok "$n labelled apigateway=true"
  done

  section "Registry on GlusterFS"
  ensure_shared_dir "$GLUSTER_ROOT/registry"
  run docker stack deploy --detach=false -c "$ROOT/registry/docker-compose.yaml" registry || die "Registry deploy failed."
  info "Waiting for the registry to answer on ${REGISTRY}"
  local i
  for i in $(seq 1 30); do curl -sf "http://${REGISTRY}/v2/" >/dev/null && break; sleep 2; done
  curl -sf "http://${REGISTRY}/v2/" >/dev/null || die "Registry not reachable at http://${REGISTRY}/v2/"
  ok "Registry is up: http://${REGISTRY}/v2/"

  section "TLS certificate (self-signed, *.domain.lan)"
  ensure_cert

  cmd_gateway
}

ensure_cert() {
  local dir="$ROOT/secrets/apigateway"
  mkdir -p "$dir" && chmod 700 "$dir"
  if [[ -s "$dir/cert.pem" ]]; then
    ok "Certificate exists: secrets/apigateway/cert.pem"
  else
    run openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
      -subj "/CN=*.domain.lan" \
      -addext "subjectAltName=DNS:*.domain.lan,DNS:domain.lan" \
      -keyout "$dir/key.pem" -out "$dir/crt.pem" 2>/dev/null || die "openssl failed"
    # HAProxy wants certificate + key in one file
    (umask 077; cat "$dir/crt.pem" "$dir/key.pem" > "$dir/cert.pem")
    rm -f "$dir/key.pem"
    ok "Generated secrets/apigateway/cert.pem (crt.pem = public part, to trust in a browser)"
  fi
  if [[ ! -s "$dir/stats_password.txt" ]]; then
    (umask 077; openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 16 > "$dir/stats_password.txt")
    ok "Generated the stats page password: secrets/apigateway/stats_password.txt"
  fi
}

# ============================================================================
# gateway: validate and (re)deploy HAProxy
# ============================================================================
cmd_gateway() {
  ensure_cert
  local cfg="$ROOT/apigateway/configs/haproxy.cfg" cert="$ROOT/secrets/apigateway/cert.pem"

  section "Validate haproxy.cfg"
  run docker run --rm --user root -e STATS_PASSWORD=check \
      -v "$cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" \
      -v "$cert:/run/secrets/cert.pem:ro" \
      "$HAPROXY_IMAGE" haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg \
    || die "haproxy.cfg is invalid: not deployed."

  section "Deploy the gateway"
  export HAPROXY_CFG_HASH TLS_CERT_HASH STATS_PASSWORD
  HAPROXY_CFG_HASH="$(short_hash "$cfg")"
  TLS_CERT_HASH="$(short_hash "$cert")"
  STATS_PASSWORD="$(cat "$ROOT/secrets/apigateway/stats_password.txt")"
  run docker stack deploy --detach=false -c "$ROOT/apigateway/docker-compose.yaml" apigateway \
    || die "Gateway deploy failed."
  ok "Gateway deployed (config apigateway_haproxy_${HAPROXY_CFG_HASH})"
  info "Stats page: http://${GATEWAY_IP}:8404  (user admin, password in secrets/apigateway/stats_password.txt)"
}

# ============================================================================
# build: build and push the images
# ============================================================================
cmd_build() {
  local version="${1:-}"
  [[ -n "$version" ]] || die "Usage: $0 build <version>   e.g. $0 build 1.0.0"
  [[ -d "$APP_SRC" ]] || die "Application source not found: $APP_SRC (set APP_SRC=...)"
  local svc ref
  for svc in backend frontend; do
    ref="${REGISTRY}/school/${svc}:${version}"
    section "Build ${svc} ${version}"
    run docker build \
      --label "org.opencontainers.image.version=${version}" \
      --label "org.opencontainers.image.created=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      -t "$ref" "$APP_SRC/$svc" || die "Build of $svc failed."
    run docker push "$ref" || die "Push of $ref failed (is the registry up? run '$0 init')."
    ok "Pushed $ref"
  done
}

# build-broken: a release that starts but never becomes healthy (rollback demo)
cmd_build_broken() {
  local version="${1:-}" base="${2:-}"
  [[ -n "$version" && -n "$base" ]] || die "Usage: $0 build-broken <new-version> <based-on-version>   e.g. $0 build-broken 9.9.9 1.0.0"
  image_exists school/backend "$base" || die "Base image school/backend:$base not in the registry."
  section "Build a BROKEN backend ${version}: a wrong connection string is baked in"
  local dir; dir="$(mktemp -d)"
  cat > "$dir/Dockerfile" <<EOF
FROM ${REGISTRY}/school/backend:${base}
USER root
# "Bug": a developer committed a connection string pointing to a host that does
# not exist. The app starts, but /health answers 503, so the task never gets healthy.
RUN echo '{"ConnectionStrings":{"Default":"Host=db-typo;Database=x;Username=x;Password=x;Timeout=2"}}' > /app/appsettings.json
USER \$APP_UID
EOF
  run cat "$dir/Dockerfile"
  run docker build -t "${REGISTRY}/school/backend:${version}" "$dir" || die "Build failed."
  rm -rf "$dir"
  run docker push "${REGISTRY}/school/backend:${version}" || die "Push failed."
  # the frontend of that release is fine: same image as the base version
  run docker tag "${REGISTRY}/school/frontend:${base}" "${REGISTRY}/school/frontend:${version}"
  run docker push "${REGISTRY}/school/frontend:${version}" || die "Push failed."
  ok "Broken release ${version} pushed. Deploy it with: $0 deploy <env> ${version}"
}

# ============================================================================
# deploy: create or update one environment's stack
# ============================================================================
cmd_deploy() {
  load_env "${1:-}"
  [[ -n "${2:-}" ]] && VERSION="$2" && export VERSION

  section "Deploy stack '${STACK}' (${DOMAIN}) version ${VERSION}"
  local svc
  for svc in backend frontend; do
    image_exists "school/$svc" "$VERSION" || die "Image ${REGISTRY}/school/$svc:$VERSION not found. Run: $0 build $VERSION"
  done
  ok "Images ${REGISTRY}/school/{backend,frontend}:${VERSION} found in the registry"

  ensure_db_secret
  ensure_shared_dir "$GLUSTER_ROOT/school/$STACK/dataprotection-keys" "$APP_UID"
  GLUSTER_ROOT="$GLUSTER_DB_ROOT" ensure_shared_dir "$GLUSTER_DB_ROOT/postgres/$STACK"

  export ENTRYPOINT_HASH PG_INIT_HASH
  ENTRYPOINT_HASH="$(short_hash "$ROOT/common/entrypoint.sh")"
  PG_INIT_HASH="$(short_hash "$ROOT/postgres/init/001_init.sql")"

  local detach="--detach=false"; [[ "${DETACH:-0}" == "1" ]] && detach="--detach=true"
  # shellcheck disable=SC2046
  run docker stack deploy $detach --prune --with-registry-auth $(compose_files) "$STACK" \
    || die "Deploy failed. Check: $0 status ${1}"

  # "docker stack deploy" exits 0 even when Swarm rolled an update back: check it.
  local state image failed=0
  for svc in backend frontend; do
    state="$(docker service inspect "${STACK}_${svc}" --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}{{end}}' 2>/dev/null)"
    image="$(docker service inspect "${STACK}_${svc}" --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' 2>/dev/null)"
    image="${image%%@*}"
    # A rollback state left over from an EARLIER release does not count if the
    # service now runs the version we asked for.
    [[ "${image##*:}" == "$VERSION" && "$state" != "paused" ]] && continue
    case "$state" in
      rollback_*) warn "${STACK}_${svc}: version ${VERSION} was ROLLED BACK by Swarm (state: ${state})"
                  run_sh "docker service inspect ${STACK}_${svc} --format '  now running: {{.Spec.TaskTemplate.ContainerSpec.Image}}' | sed 's/@sha256.*//'"
                  failed=1 ;;
      paused)     warn "${STACK}_${svc}: update PAUSED. Run: docker service ps ${STACK}_${svc}"; failed=1 ;;
    esac
  done
  if [[ $failed -eq 1 ]]; then
    warn "Services roll independently: some may now run ${VERSION}, others the previous version."
    warn "Look at the failed tasks:  docker service ps ${STACK}_backend --no-trunc | head"
    die "Release ${VERSION} NOT fully deployed to ${STACK}. Fix it, or redeploy the previous version."
  fi

  ok "Stack ${STACK} deployed: https://${DOMAIN}"
  grep -q "$DOMAIN" "$ROOT/apigateway/configs/haproxy.cfg" \
    || warn "${DOMAIN} is not routed in apigateway/configs/haproxy.cfg yet: add it, then run '$0 gateway'."
}

# ============================================================================
# scale / rollback / logs / remove
# ============================================================================
check_service() {
  case "$1" in frontend|backend) ;; postgres) die "postgres is stateful: it stays at 1 replica." ;;
    *) die "Service must be 'frontend' or 'backend'." ;; esac
}

cmd_scale() {
  load_env "${1:-}"; local svc="${2:-}" n="${3:-}"
  check_service "$svc"
  [[ "$n" =~ ^[0-9]+$ ]] || die "Usage: $0 scale <env> <frontend|backend> <replicas>"
  run docker service scale --detach=false "${STACK}_${svc}=${n}" || die "Scale failed."
  warn "The next '$0 deploy ${1}' resets replicas to the value in envs/${1}.env: change it there to keep it."
}

cmd_rollback() {
  load_env "${1:-}"; local svc="${2:-}"
  check_service "$svc"
  run docker service rollback --detach=false "${STACK}_${svc}" || die "Rollback failed."
  run_sh "docker service inspect ${STACK}_${svc} --format 'Now running: {{.Spec.TaskTemplate.ContainerSpec.Image}}' | sed 's/@sha256.*//'"
}

cmd_logs() {
  load_env "${1:-}"; local svc="${2:-}"
  [[ -n "$svc" ]] || die "Usage: $0 logs <env> <frontend|backend|postgres>"
  run docker service logs --raw --tail 50 --follow "${STACK}_${svc}"
}

cmd_remove() {
  load_env "${1:-}"
  run docker stack rm "$STACK"
  info "The PostgreSQL data is kept in ${GLUSTER_DB_ROOT}/postgres/${STACK}. To delete it too (after the stack is gone):"
  echo "    sudo rm -rf ${GLUSTER_DB_ROOT}/postgres/${STACK}"
}

# ============================================================================
# status
# ============================================================================
cmd_status() {
  if [[ -z "${1:-}" ]]; then
    section "Stacks";   run docker stack ls
    section "Gateway";  run docker service ps apigateway_haproxy --filter desired-state=running \
                          --format 'table {{.Node}}\t{{.CurrentState}}\t{{.Error}}'
    section "Registry"; run_sh "curl -s http://${REGISTRY}/v2/_catalog"
    echo; info "Details of one environment: $0 status <env>   ($(list_envs))"
    return
  fi
  load_env "$1"
  section "Services of stack ${STACK} (${DOMAIN})"
  run docker stack services "$STACK" --format 'table {{.Name}}\t{{.Replicas}}\t{{.Image}}'
  section "Running tasks"
  run docker stack ps "$STACK" --filter desired-state=running \
    --format 'table {{.Name}}\t{{.Node}}\t{{.CurrentState}}\t{{.Error}}'
  section "Update state"
  local svc
  for svc in frontend backend; do
    run_sh "docker service inspect ${STACK}_${svc} --format '{{.Spec.Name}}: {{if .UpdateStatus}}{{.UpdateStatus.State}} - {{.UpdateStatus.Message}}{{else}}no update yet{{end}}'"
  done
  section "Through the gateway"
  run_sh "curl -sk -o /dev/null -w 'HTTP %{http_code} in %{time_total}s\n' --resolve ${DOMAIN}:443:${GATEWAY_IP} https://${DOMAIN}/health"
}

# ============================================================================
# traffic: continuous requests through the gateway (zero-downtime proof)
# ============================================================================
cmd_traffic() {
  load_env "${1:-}"
  local ip="${2:-$GATEWAY_IP}" interval="${TRAFFIC_INTERVAL:-0.2}"
  local url="https://${DOMAIN}/" tmp hdr; tmp="$(mktemp)"; hdr="$(mktemp)"
  local total=0 errors=0 start; start=$(date +%s)
  declare -A per_version=()

  summary() {
    local dur=$(( $(date +%s) - start ))
    echo
    section "Summary (${dur}s)"
    echo "requests: ${total}   errors: ${errors}   success: $(awk -v t="$total" -v e="$errors" 'BEGIN{printf "%.2f", t ? 100*(t-e)/t : 0}')%"
    local v; for v in "${!per_version[@]}"; do echo "  backend version ${v}: ${per_version[$v]} responses"; done
    rm -f "$tmp" "$hdr"; exit 0
  }
  trap summary INT TERM

  echo "${c_cmd}\$ curl -sk --resolve ${DOMAIN}:443:${ip} ${url}   (every ${interval}s, ${DURATION:+for ${DURATION}s, }Ctrl-C to stop)${c_off}"
  printf '%s\n' "${c_dim}time      HTTP  latency  gateway-slot   frontend-container  backend-version  backend-container${c_off}"
  while true; do
    local res code t slot fe ver be status
    res="$(curl -sk -m 5 -D "$hdr" -o "$tmp" -w '%{http_code} %{time_total}' --resolve "${DOMAIN}:443:${ip}" "$url" 2>/dev/null)"
    code="${res%% *}"; t="${res##* }"
    slot="$(tr -d '\r' < "$hdr" | awk -F': ' 'tolower($1)=="x-served-by"{print $2}' | tail -1)"
    fe="$(grep -aoP 'conteneur <code>\K[^<]+' "$tmp" 2>/dev/null | head -1)"
    ver="$(grep -aoP '<span>Version</span><b>\K[^<]+' "$tmp" 2>/dev/null | head -1)"
    be="$(grep -aoP '<span>Conteneur</span><code>\K[^<]+' "$tmp" 2>/dev/null | head -1)"
    total=$((total + 1))
    if [[ "$code" == "200" ]] && ! grep -aq 'class="alert error"\|badge down' "$tmp"; then
      status="${c_ok}$(printf '%-5s' "$code")${c_off}"
      per_version[${ver:-?}]=$(( ${per_version[${ver:-?}]:-0} + 1 ))
    else
      errors=$((errors + 1))
      [[ "$code" == "200" ]] && code="200*"   # page served, but the backend was unreachable
      status="${c_err}$(printf '%-5s' "${code:-ERR}")${c_off}"
    fi
    printf '%s  %s %6.3fs  %-13s  %-18s  %-15s  %s\n' \
      "$(date +%T)" "$status" "${t:-0}" "${slot:--}" "${fe:--}" "${ver:--}" "${be:--}"
    if [[ -n "${DURATION:-}" ]] && (( $(date +%s) - start >= DURATION )); then summary; fi
    sleep "$interval"
  done
}

# ============================================================================
# prune: delete configs/secrets that no service uses anymore
# ============================================================================
cmd_prune() {
  section "Unused configs and secrets"
  info "Swarm refuses to delete objects still in use, so this only removes old versions."
  local kind id name
  for kind in config secret; do
    while read -r id name; do
      [[ -n "$id" ]] || continue
      if docker "$kind" rm "$id" >/dev/null 2>&1; then ok "removed $kind $name"; else echo "${c_dim}  kept $kind $name (in use)${c_off}"; fi
    done < <(docker "$kind" ls --format '{{.ID}} {{.Name}}')
  done
}

# ============================================================================
# help
# ============================================================================
usage() {
  local p; p="$(basename "$0")"
  cat <<EOF
Usage: ./${p} <command> [arguments]

Deploy and operate the School app (.NET Razor frontend + .NET API + PostgreSQL)
on Docker Swarm. One stack per environment, all behind one HAProxy gateway:
  https://dev.domain.lan  https://preprod.domain.lan  https://prod.domain.lan

Setup (once)
  init                          Label gateway nodes, deploy the registry (on GlusterFS),
                                generate the TLS certificate, deploy the gateway
  gateway                       Validate and redeploy HAProxy (after editing haproxy.cfg)

Release
  build <version>               Build backend + frontend from APP_SRC and push them
  build-broken <ver> <base>     Push a release that never gets healthy (rollback demo)

Environments   (<env> = $(list_envs))
  deploy <env> [version]        Create/update the stack (rolling update, zero downtime)
  scale <env> <svc> <n>         Scale frontend or backend to n replicas
  rollback <env> <svc>          Go back to the previous version of a service
  status [env]                  Show stacks, or one environment in detail
  traffic <env> [ip]            Send requests in a loop through the gateway and count errors
  logs <env> <svc>              Follow the logs of frontend, backend or postgres
  remove <env>                  Remove the stack (the database volume is kept)
  prune                         Delete configs/secrets no longer used

Settings (environment variables, current value)
  REGISTRY       ${REGISTRY}
  APP_SRC        ${APP_SRC}
  GLUSTER_ROOT   ${GLUSTER_ROOT}
  GLUSTER_DB_ROOT ${GLUSTER_DB_ROOT}
  GATEWAY_NODES  ${GATEWAY_NODES}
  GATEWAY_IP     ${GATEWAY_IP}
  DETACH         ${DETACH:-0}   (1 = don't wait for the deploy to finish)
  DURATION       ${DURATION:-}   (traffic: stop after N seconds and print the summary)
  TRAFFIC_INTERVAL ${TRAFFIC_INTERVAL:-0.2}   (traffic: seconds between requests)

Typical session
  ./${p} init
  ./${p} build 1.0.0 && ./${p} build 1.1.0
  ./${p} deploy dev && ./${p} deploy prod
  ./${p} traffic prod                 # terminal 1
  ./${p} deploy prod 1.1.0            # terminal 2: rolling update, 0 errors in terminal 1
  ./${p} scale prod frontend 6        # scale up, then back down
EOF
}

main() {
  local cmd="${1:-help}"; shift || true
  case "$cmd" in
    init)          cmd_init "$@" ;;
    gateway)       cmd_gateway "$@" ;;
    build)         cmd_build "$@" ;;
    build-broken)  cmd_build_broken "$@" ;;
    deploy)        cmd_deploy "$@" ;;
    scale)         cmd_scale "$@" ;;
    rollback)      cmd_rollback "$@" ;;
    status)        cmd_status "$@" ;;
    traffic)       cmd_traffic "$@" ;;
    logs)          cmd_logs "$@" ;;
    remove)        cmd_remove "$@" ;;
    prune)         cmd_prune "$@" ;;
    help|-h|--help) usage ;;
    *) echo "${c_err}[FAIL]${c_off} Unknown command '$cmd'." >&2; echo "Run './$(basename "$0") help'." >&2; exit 1 ;;
  esac
}

main "$@"
