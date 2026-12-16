#!/usr/bin/env bash
#
# setup-glusterfs.sh - Build a 3-node replicated GlusterFS volume to use as
# shared storage for a Docker Swarm lab cluster.
#
# Run './setup-glusterfs.sh help' for the full help.
#
# Usage (run as root / with sudo):
#   sudo ./setup-glusterfs.sh prepare   # on EVERY node : packages, /etc/hosts, brick disk
#   sudo ./setup-glusterfs.sh cluster   # on ONE node   : peer probe, create + start volume
#   sudo ./setup-glusterfs.sh mount     # on EVERY node : mount the volume at $MOUNT_POINT
#   sudo ./setup-glusterfs.sh status    # on any node   : show peers, volume, heal and mount
#
# Every step can be run again safely: it skips what is already done.
# Override any setting below with environment variables, e.g.:
#   sudo DISK=/dev/sdc ./setup-glusterfs.sh prepare

set -euo pipefail

# ----------------------------------------------------------------------------
# Configuration
# ----------------------------------------------------------------------------
NODES=(${NODES:-swarm-01 swarm-02 swarm-03})
IPS=(${IPS:-10.10.10.211 10.10.10.212 10.10.10.213})

DISK="${DISK:-/dev/sdb}"                          # empty disk used as the brick (WILL BE FORMATTED)
BRICK_MOUNT="${BRICK_MOUNT:-/data/glusterfs/brick1}" # where the brick disk is mounted
VOLUME="${VOLUME:-gv0}"                           # GlusterFS volume name
BRICK_DIR="${BRICK_MOUNT}/${VOLUME}"              # brick directory inside the disk
MOUNT_POINT="${MOUNT_POINT:-/mnt/gluster}"        # where the shared volume is mounted
FORCE="${FORCE:-0}"                               # FORCE=1 formats a disk that already has data

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
c_info=$'\e[1;34m'; c_ok=$'\e[1;32m'; c_warn=$'\e[1;33m'; c_err=$'\e[1;31m'; c_off=$'\e[0m'
info() { echo "${c_info}[INFO]${c_off} $*"; }
ok()   { echo "${c_ok}[ OK ]${c_off} $*"; }
warn() { echo "${c_warn}[WARN]${c_off} $*"; }
die()  { echo "${c_err}[FAIL]${c_off} $*" >&2; exit 1; }

require_root() {
  [[ $EUID -eq 0 ]] || die "Run this script as root: sudo $0 $*"
}

check_config() {
  [[ ${#NODES[@]} -eq ${#IPS[@]} ]] || die "NODES and IPS must have the same number of entries."
  [[ ${#NODES[@]} -ge 3 ]] || warn "Fewer than 3 nodes: replica 3 and quorum will not work as described."
}

# ----------------------------------------------------------------------------
# prepare: run on every node
# ----------------------------------------------------------------------------
setup_hosts() {
  info "Adding cluster nodes to /etc/hosts"
  local i me; me="$(hostname)"

  # Ubuntu maps the node's own name to 127.0.1.1. GlusterFS must see its own
  # name on the real IP, otherwise peers and bricks get registered on loopback.
  if grep -qE "^127\.0\.1\.1[[:space:]]+.*\b${me}\b" /etc/hosts; then
    cp -a /etc/hosts "/etc/hosts.bak.$(date +%Y%m%d%H%M%S)"
    sed -i -E "s/^(127\.0\.1\.1[[:space:]]+.*\b${me}\b.*)$/# \1   # disabled by setup-glusterfs.sh/" /etc/hosts
    ok "  commented out the 127.0.1.1 ${me} line (backup saved next to /etc/hosts)"
  fi

  # GlusterFS names a peer by REVERSE lookup of its IP, and /etc/hosts returns
  # the FIRST line that has that IP. If another name (e.g. "10.10.10.211 app.lan")
  # comes first, peers get the wrong name and volume creation fails. So the
  # cluster block is (re)written right after the "127.0.0.1 localhost" line.
  local begin="# BEGIN glusterfs-lab nodes" end="# END glusterfs-lab nodes"
  local block="${begin}"$'\n'
  for i in "${!NODES[@]}"; do block+="${IPS[$i]} ${NODES[$i]}"$'\n'; done
  block+="${end}"

  local tmp; tmp="$(mktemp)"
  # Drop the old block and any plain "IP NAME" lines for our nodes...
  awk -v b="$begin" -v e="$end" -v pairs="$(for i in "${!NODES[@]}"; do printf '%s %s;' "${IPS[$i]}" "${NODES[$i]}"; done)" '
    BEGIN { n = split(pairs, p, ";"); for (k = 1; k <= n; k++) if (p[k] != "") drop[p[k]] = 1 }
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    skip { next }
    NF == 2 && (($1 " " $2) in drop) { next }
    { print }
  ' /etc/hosts > "$tmp"
  # ...then insert the block right after the 127.0.0.1 line (or at the top).
  awk -v blk="$block" '
    !done && /^127\.0\.0\.1[[:space:]]/ { print; print blk; done = 1; next }
    { print }
    END { if (!done) print blk }
  ' "$tmp" > "${tmp}.new"

  if cmp -s "${tmp}.new" /etc/hosts; then
    ok "  cluster nodes already at the top of /etc/hosts"
  else
    cp -a /etc/hosts "/etc/hosts.bak.$(date +%Y%m%d%H%M%S)"
    cat "${tmp}.new" > /etc/hosts
    ok "  wrote ${NODES[*]} right after localhost (backup saved next to /etc/hosts)"
  fi
  rm -f "$tmp" "${tmp}.new"

  # Verify forward and reverse resolution, as GlusterFS will see it.
  local name ip fwd rev bad=0
  for i in "${!NODES[@]}"; do
    name="${NODES[$i]}" ip="${IPS[$i]}"
    fwd="$(getent ahostsv4 "$name" | awk 'NR==1{print $1}')"
    rev="$(getent hosts "$ip" | awk 'NR==1{print $2}')"
    if [[ "$fwd" == "$ip" && "$rev" == "$name" ]]; then
      ok "  ${name} -> ${ip} -> ${rev}"
    else
      warn "  ${name} -> ${fwd:-?} -> ${rev:-?}  (expected ${ip} and ${name})"
      bad=1
    fi
  done
  [[ $bad -eq 0 ]] || die "Name resolution is wrong. Fix /etc/hosts (or DNS) before going on."
}

install_packages() {
  if command -v glusterd >/dev/null 2>&1; then
    ok "glusterfs-server already installed ($(glusterd --version | head -1))"
  else
    info "Installing glusterfs-server and xfsprogs"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq glusterfs-server xfsprogs
  fi
  systemctl enable --now glusterd
  systemctl is-active --quiet glusterd || die "glusterd is not running (journalctl -u glusterd)"
  ok "glusterd is running"
}

prepare_brick() {
  [[ -b "$DISK" ]] || die "Disk $DISK does not exist. Check with 'lsblk' and set DISK=/dev/xxx."

  # Already mounted where we want it? Nothing to do.
  if [[ "$(findmnt -n -o SOURCE --mountpoint "$BRICK_MOUNT" 2>/dev/null)" == "$(readlink -f "$DISK")" ]]; then
    ok "Brick disk $DISK already mounted on $BRICK_MOUNT"
  else
    # Safety: refuse to wipe a disk that is in use or holds data.
    if findmnt -n -S "$DISK" >/dev/null 2>&1; then
      die "$DISK is mounted somewhere else ($(findmnt -n -o TARGET -S "$DISK")). Aborting."
    fi
    if lsblk -n -o NAME "$DISK" | tail -n +2 | grep -q .; then
      die "$DISK has partitions. Refusing to format. Check 'lsblk $DISK'."
    fi

    local fstype
    fstype="$(blkid -o value -s TYPE "$DISK" 2>/dev/null || true)"
    if [[ -n "$fstype" && "$fstype" != "xfs" && "$FORCE" != "1" ]]; then
      die "$DISK already contains a '$fstype' filesystem. Re-run with FORCE=1 to erase it."
    fi

    if [[ "$fstype" == "xfs" && "$FORCE" != "1" ]]; then
      warn "$DISK is already XFS: reusing it without formatting (FORCE=1 to reformat)"
    else
      info "Formatting $DISK as XFS (inode size 512, as GlusterFS recommends)"
      mkfs.xfs -f -i size=512 -L gbrick "$DISK" >/dev/null
    fi

    mkdir -p "$BRICK_MOUNT"
    local uuid
    uuid="$(blkid -o value -s UUID "$DISK")"
    if ! grep -q "$uuid" /etc/fstab; then
      echo "UUID=${uuid} ${BRICK_MOUNT} xfs defaults,noatime 0 0" >> /etc/fstab
      ok "Added brick to /etc/fstab (UUID=${uuid})"
    fi
    systemctl daemon-reload
    mount "$BRICK_MOUNT"
    ok "Mounted $DISK on $BRICK_MOUNT"
  fi

  mkdir -p "$BRICK_DIR"
  ok "Brick directory ready: $BRICK_DIR"
}

cmd_prepare() {
  check_config
  setup_hosts
  install_packages
  prepare_brick
  echo
  ok "Node $(hostname) is prepared."
  info "Next: run 'prepare' on the other nodes, then 'cluster' on ONE node."
}

# ----------------------------------------------------------------------------
# cluster: run on ONE node, after 'prepare' was run everywhere
# ----------------------------------------------------------------------------
connected_peers() {
  gluster peer status 2>/dev/null | grep -c "Peer in Cluster (Connected)" || true
}

cmd_cluster() {
  check_config
  command -v gluster >/dev/null || die "GlusterFS is not installed. Run 'prepare' first."

  local me; me="$(hostname)"
  local node
  for node in "${NODES[@]}"; do
    [[ "$node" == "$me" ]] && continue
    info "Probing peer $node"
    gluster peer probe "$node" || die "Cannot probe $node. Is glusterd running there, and are ports 24007-24008 open?"
  done

  local expected=$(( ${#NODES[@]} - 1 ))
  info "Waiting for $expected peer(s) to be connected"
  local tries=0
  until [[ "$(connected_peers)" -ge "$expected" ]]; do
    (( tries++ >= 30 )) && { gluster peer status; die "Peers did not connect within 60 s."; }
    sleep 2
  done
  ok "All peers connected"

  # Note: peers may list THIS node by IP instead of name. That is harmless; to
  # get the name, run 'gluster peer probe <this-node>' once from another node.
  gluster pool list

  if gluster volume info "$VOLUME" >/dev/null 2>&1; then
    ok "Volume $VOLUME already exists"
  else
    local bricks=()
    for node in "${NODES[@]}"; do bricks+=("${node}:${BRICK_DIR}"); done
    info "Creating volume $VOLUME (replica ${#NODES[@]}) with bricks: ${bricks[*]}"
    gluster --mode=script volume create "$VOLUME" replica "${#NODES[@]}" transport tcp "${bricks[@]}"
  fi

  if gluster volume info "$VOLUME" | grep -q "^Status: Started"; then
    ok "Volume $VOLUME already started"
  else
    gluster --mode=script volume start "$VOLUME"
    ok "Volume $VOLUME started"
  fi

  # Lab-friendly tuning: fail over faster than the 42 s default when a node dies.
  gluster volume set "$VOLUME" network.ping-timeout 10 >/dev/null
  ok "network.ping-timeout set to 10 s (faster failover for demos)"

  echo
  gluster volume info "$VOLUME"
  echo
  info "Next: run 'mount' on every node."
}

# ----------------------------------------------------------------------------
# mount: run on every node
# ----------------------------------------------------------------------------
cmd_mount() {
  check_config
  mkdir -p "$MOUNT_POINT"

  local backups; backups="$(IFS=:; echo "${NODES[*]}")"
  local entry="localhost:/${VOLUME} ${MOUNT_POINT} glusterfs defaults,_netdev,backup-volfile-servers=${backups},x-systemd.requires=glusterd.service 0 0"

  if grep -qE "^[^#]*[[:space:]]${MOUNT_POINT}[[:space:]]+glusterfs" /etc/fstab; then
    ok "fstab already has a glusterfs entry for $MOUNT_POINT"
  else
    echo "$entry" >> /etc/fstab
    ok "Added $MOUNT_POINT to /etc/fstab"
  fi
  systemctl daemon-reload

  if mountpoint -q "$MOUNT_POINT"; then
    ok "$MOUNT_POINT already mounted"
  else
    mount "$MOUNT_POINT"
    ok "Mounted $VOLUME on $MOUNT_POINT"
  fi
  df -h "$MOUNT_POINT"
}

# ----------------------------------------------------------------------------
# status: run on any node
# ----------------------------------------------------------------------------
# Print a section title and the exact command (like a shell prompt), then run it.
show() {
  local title="$1" cmd="$2" rc=0
  echo
  echo "${c_info}=== ${title} ===${c_off}"
  echo "${c_ok}\$ ${cmd}${c_off}"
  eval "$cmd" || rc=$?
  [[ $rc -eq 0 ]] || echo "${c_warn}(command exited with code ${rc})${c_off}"
}

cmd_status() {
  show "Peers"       "gluster pool list"
  show "Volume"      "gluster volume info ${VOLUME}"
  show "Bricks"      "gluster volume status ${VOLUME}"
  show "Heal"        "gluster volume heal ${VOLUME} info summary"
  show "Split-brain" "gluster volume heal ${VOLUME} info split-brain"
  show "Quorum"      "gluster volume get ${VOLUME} all | grep -E 'quorum-(type|count)'"
  show "Mount"       "findmnt ${MOUNT_POINT}"
  show "Capacity"    "df -h ${MOUNT_POINT}"
  show "Brick disk"  "df -h ${BRICK_MOUNT}"
}

# ----------------------------------------------------------------------------
usage() {
  local prog; prog="$(basename "$0")"
  cat <<EOF
Usage: sudo ./${prog} <command> [--help]
       ./${prog} help [command]

Build a 3-node replicated GlusterFS volume as shared storage for Docker Swarm.

Commands:
  prepare   On EVERY node : add nodes to /etc/hosts, install glusterfs-server,
                            format and mount the brick disk
  cluster   On ONE node   : peer-probe the other nodes, create and start the volume
  mount     On EVERY node : mount the volume and add it to /etc/fstab
  status    On any node   : show peers, volume, bricks, heal state and mount
  help      Show this help, or details for one command: help <command>

Order:
  1. prepare  (${NODES[*]})
  2. cluster  (${NODES[0]} only)
  3. mount    (${NODES[*]})

Settings (set as environment variables; current value shown):
  NODES        "${NODES[*]}"
  IPS          "${IPS[*]}"
  DISK         ${DISK}   (WILL BE FORMATTED by 'prepare')
  BRICK_MOUNT  ${BRICK_MOUNT}
  VOLUME       ${VOLUME}
  MOUNT_POINT  ${MOUNT_POINT}
  FORCE        ${FORCE}   (1 = format DISK even if it already has a filesystem)

Examples:
  sudo ./${prog} prepare
  sudo DISK=/dev/sdc ./${prog} prepare
  sudo FORCE=1 ./${prog} prepare
  sudo VOLUME=lab MOUNT_POINT=/srv/shared ./${prog} cluster
  sudo ./${prog} status

Every command is safe to run again: steps already done are skipped.
See README.md for the full guide and the HA demos.
EOF
}

command_help() {
  case "$1" in
    prepare) cat <<EOF
prepare: run on EVERY node, as root.

  1. Adds ${NODES[*]} to /etc/hosts and comments out the
     "127.0.1.1 <hostname>" line (backup saved as /etc/hosts.bak.<date>).
  2. Installs glusterfs-server and xfsprogs, then starts glusterd.
  3. Formats ${DISK} as XFS. Refuses if the disk has partitions, is mounted
     elsewhere, or holds a non-XFS filesystem (unless FORCE=1). An existing
     XFS filesystem is reused without formatting (unless FORCE=1).
  4. Mounts it on ${BRICK_MOUNT} through /etc/fstab (by UUID).
  5. Creates the brick directory ${BRICK_DIR}.

  Uses: NODES, IPS, DISK, BRICK_MOUNT, VOLUME, FORCE
EOF
    ;;
    cluster) cat <<EOF
cluster: run on ONE node, as root, after 'prepare' on all nodes.

  1. Peer-probes every other node in NODES and waits (up to 60 s) for them
     to be connected. Needs TCP 24007-24008 open between the nodes.
  2. Creates volume '${VOLUME}' as replica ${#NODES[@]}, one brick per node
     (<node>:${BRICK_DIR}). Skipped if it already exists.
  3. Starts the volume.
  4. Sets network.ping-timeout to 10 s for faster failover in demos.

  Uses: NODES, BRICK_MOUNT, VOLUME
EOF
    ;;
    mount) cat <<EOF
mount: run on EVERY node, as root, after 'cluster'.

  1. Creates ${MOUNT_POINT}.
  2. Adds to /etc/fstab:
     localhost:/${VOLUME} ${MOUNT_POINT} glusterfs defaults,_netdev,backup-volfile-servers=...,x-systemd.requires=glusterd.service 0 0
  3. Mounts it and shows its size.

  Uses: NODES, VOLUME, MOUNT_POINT
EOF
    ;;
    status) cat <<EOF
status: run on any node, as root. Changes nothing.

  Runs these read-only commands and prints each one before its output:
    gluster pool list
    gluster volume info ${VOLUME}
    gluster volume status ${VOLUME}
    gluster volume heal ${VOLUME} info summary
    gluster volume heal ${VOLUME} info split-brain
    gluster volume get ${VOLUME} all | grep quorum
    findmnt ${MOUNT_POINT}
    df -h ${MOUNT_POINT}
    df -h ${BRICK_MOUNT}

  Uses: VOLUME, MOUNT_POINT
EOF
    ;;
    help) usage ;;
    *) die "Unknown command '$1'. Run '$(basename "$0") help'." ;;
  esac
}

main() {
  local cmd="${1:-}"
  case "$cmd" in
    ""|help|-h|--help)
      if [[ -n "${2:-}" ]]; then command_help "$2"; else usage; fi
      exit 0 ;;
    prepare|cluster|mount|status)
      if [[ "${2:-}" == "-h" || "${2:-}" == "--help" ]]; then command_help "$cmd"; exit 0; fi ;;
    *)
      echo "${c_err}[FAIL]${c_off} Unknown command '$cmd'." >&2
      echo "Run '$(basename "$0") help' for usage." >&2
      exit 1 ;;
  esac

  require_root "$cmd"
  case "$cmd" in
    prepare) cmd_prepare ;;
    cluster) cmd_cluster ;;
    mount)   cmd_mount ;;
    status)  cmd_status ;;
  esac
}

main "$@"
