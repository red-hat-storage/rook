#!/bin/bash
#
# Copyright 2026 The Rook Authors. All rights reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# DRBD Setup Script for Two-Node OpenShift Cluster, Safe to re-run( idempotent ).
# The script can skip successful steps & run only the required steps.
#
# Prerequisites:
#   - Nodes can pull ${DRBD_IMAGE} (cluster pull-secret must include that registry);
#   - ${DRBD_PORT}/tcp open between nodes.
#
set -euo pipefail

die() {
    echo "Error: $*" >&2
    echo "Please try re-running the script." >&2
    exit 1
}
msg() { echo "DRBD: $*"; }

# Wall-clock wait helpers: call _wait_begin immediately before a polling loop; on success call _wait_succeeded "message".
_wait_begin() { _WAIT_T0=$(date +%s); }

_wait_succeeded() {
    local d=$(( $(date +%s) - _WAIT_T0 ))
    if (( d < 60 )); then
        msg "$1 (in ${d}s)"
    elif (( d < 3600 )); then
        msg "$1 (in $((d / 60)) min $((d % 60))s)"
    else
        msg "$1 (in $((d / 60)) min)"
    fi
}

# TODO: bump default image tag when a new one is published.
DRBD_IMAGE="${DRBD_IMAGE:-quay.io/rhceph-dev/odf4-odf-drbd-rhel9:v5.0}" # ODF DRBD image (drbdadm + sources)
DRBD_VERSION="${DRBD_VERSION:-}"                                            # Resolved from DRBD_IMAGE (/drbd.version) unless set

DRBD_CONF_PATH="${DRBD_CONF_PATH:-/etc/drbd.conf}"               # Main file: include of ${DRBD_DIR_PATH}/*.res only
DRBD_DIR_PATH="${DRBD_DIR_PATH:-/etc/drbd.d}"                    # Per-resource .res files (actual DRBD definition)
DRBD_RESOURCE="${DRBD_RESOURCE:-r0}"                             # DRBD resource name (e.g. r0)
DRBD_DEVICE="${DRBD_DEVICE:-/dev/drbd0}"                         # DRBD block device path on nodes (e.g. /dev/drbd0)
DRBD_PORT="${DRBD_PORT:-7794}"                                   # DRBD replication TCP port (e.g. 7794)

AUTOSTART_DAEMONSET_NAME="${AUTOSTART_DAEMONSET_NAME:-drbd-autostart}" # DRBD auto-start DaemonSet name
AUTOSTART_DAEMONSET_NS="${AUTOSTART_DAEMONSET_NS:-openshift-kmm}"      # DRBD auto-start DaemonSet namespace

OUTPUT_CM_NAME="${OUTPUT_CM_NAME:-drbd-configure}"               # Name for the setup summary ConfigMap

# OpenShift namespace for DRBD summary ConfigMap, CephCluster, and floating mon (default OpenShift ODF).
ODF_NAMESPACE="${ODF_NAMESPACE:-openshift-storage}"

# Floating mon DRBD backing device size limits 10GiB–50GiB.
FLOATING_MON_MIN_BYTES=$((10 * 1024 * 1024 * 1024)) # 10GiB
FLOATING_MON_MAX_BYTES=$((50 * 1024 * 1024 * 1024)) # 50GiB

# install | upgrade | uninstall (set in parse_args; default install)
MODE=""

# Approximate wait ceilings in this script: KMM operator ~5m (60×5s); DRBD modules ~10m (60×10s);
# initial sync ~30m (60×30s); autostart DaemonSet ~5m (60×5s).

# User input: backing paths (e.g. /dev/sdb). -d = same on both nodes; else -d0 / -d1 per node.
BACKING_PATH=""
BACKING_PATH_NODE0=""
BACKING_PATH_NODE1=""
DISK_RESOLVED_NODE0=""
DISK_RESOLVED_NODE1=""

LIST_DEVICES_ONLY=0
SPAAS=true

# Node info (populated by detect_nodes)
NODE_0=""
NODE_1=""
NODE_0_IP=""
NODE_1_IP=""

PREVIOUS_DRBD_VERSION="" # prior DRBD_VERSION from drbd-configure ConfigMap
PREVIOUS_DRBD_IMAGE=""   # prior DRBD_UTILS_IMAGE from drbd-configure ConfigMap

#--- Functions ---#

usage() {
    cat <<USAGE
Usage examples:
  $0 -l | $0 -d <path> | $0 -d0 <path> -d1 <path> | $0 upgrade | $0 uninstall | $0 uninstall -d <path> | $0 help

Default Mode (install) —

Required (one of):
  -l                  List block devices on each node (NAME, PATH, SIZE, RO, ROTA, TYPE, FSTYPE, MOUNTPOINT).
  -d PATH             Backing block device, same path & size on both nodes (e.g. /dev/sdb).
  -d0 PATH -d1 PATH   Per-node backing paths (node order = sorted cluster node names).

Optional:
  --offline               Disable the online spatch service for install or upgrade.
  --drbd-conf-path PATH   Host path to drbd.conf (default ${DRBD_CONF_PATH})
  --drbd-dir-path PATH    Host dir for resource snippets (default ${DRBD_DIR_PATH})
  --drbd-resource NAME    Resource name in config (default ${DRBD_RESOURCE})
  --drbd-device PATH      Upper DRBD device (default ${DRBD_DEVICE})
  --drbd-port N           TCP replication port (default ${DRBD_PORT})

Backing paths are raw block device paths (e.g. /dev/sdb). Use the PATH column from -l.
Backing device requirements (checked on both nodes):
  - TYPE must be disk or part
  - Size must be the same on both nodes
  - Size must be 10GiB–50GiB (follow the documentation to create a partition of proper size if needed).
  - Must be SSD/NVMe (lsblk ROTA 0)
  - Must be writable (not read-only) and not already mounted
  - Must have no child devices (use an empty disk or a leaf partition of proper size)
  - If FSTYPE is already set, install asks for confirmation before proceeding

What install does: setup KMM operator, setup image registry operator,
build and load DRBD kmods, configure & sync DRBD, create the filesystem over the DRBD device,
setup the DRBD auto-start DaemonSet & create the success ConfigMap.

Upgrade Mode —

(no disk flags — DISK_BY_ID_NODE_0/1 are read from ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME})

What upgrade does: scale floating Ceph mon, remove autostart DaemonSet, drbdadm down,
delete and re-apply KMM Module + Dockerfile, wait for new kmods, drbdadm up, sync if needed,
recreate autostart DaemonSet, scale mon back.

Uninstall Mode —

Disks (optional; required when ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME} is missing):
  -d PATH             Backing block device, same path on both nodes (e.g. /dev/sdb).
  -d0 PATH -d1 PATH   Per-node backing paths (node order = sorted cluster node names).

When -d / -d0 -d1 are omitted, DISK_BY_ID_NODE_0/1 are read from ConfigMap
${ODF_NAMESPACE}/${OUTPUT_CM_NAME}. Pass disk flags to clean up a partial install that
failed before that ConfigMap was created (e.g. during DRBD sync).

Optional (same as install; useful if non-default paths were used):
  --drbd-conf-path, --drbd-dir-path, --drbd-resource, --drbd-device, --drbd-port

Prerequisite: delete the StorageCluster and CephCluster before running uninstall.

What uninstall does: remove autostart DaemonSet, drbdadm down, delete KMM Module + Dockerfile,
wipe backing disks (wipefs + head/tail 32MiB), remove host DRBD configs, delete the setup ConfigMap.

General:
  -h, --help   Show this text.

USAGE
}

_parse_install_options() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --offline)
                [[ "$MODE" == "install" ]] || die "uninstall does not support --offline"
                SPAAS=false
                shift
                ;;
            -d0)
                if [[ -z "${2:-}" ]]; then
                    die "-d0 requires a path (e.g. /dev/sdb)"
                fi
                BACKING_PATH_NODE0="$2"
                shift 2
                ;;
            -d1)
                if [[ -z "${2:-}" ]]; then
                    die "-d1 requires a path (e.g. /dev/sdb)"
                fi
                BACKING_PATH_NODE1="$2"
                shift 2
                ;;
            -d)
                if [[ -z "${2:-}" ]]; then
                    die "-d requires a path (e.g. /dev/sdb)"
                fi
                BACKING_PATH="$2"
                shift 2
                ;;
            -l)
                LIST_DEVICES_ONLY=1
                shift
                ;;
            --drbd-conf-path)
                if [[ -z "${2:-}" ]]; then
                    die "--drbd-conf-path requires an absolute path to drbd.conf"
                fi
                DRBD_CONF_PATH="$2"
                shift 2
                ;;
            --drbd-dir-path)
                if [[ -z "${2:-}" ]]; then
                    die "--drbd-dir-path requires an absolute directory path (e.g. /etc/drbd.d)"
                fi
                DRBD_DIR_PATH="$2"
                shift 2
                ;;
            --drbd-resource)
                if [[ -z "${2:-}" ]]; then
                    die "--drbd-resource requires a name"
                fi
                DRBD_RESOURCE="$2"
                shift 2
                ;;
            --drbd-device)
                if [[ -z "${2:-}" ]]; then
                    die "--drbd-device requires a path (e.g. /dev/drbd0)"
                fi
                DRBD_DEVICE="$2"
                shift 2
                ;;
            --drbd-port)
                if [[ -z "${2:-}" ]]; then
                    die "--drbd-port requires a TCP port number"
                fi
                DRBD_PORT="$2"
                shift 2
                ;;
            *)
                die "Unknown option: $1 (use -h)"
                ;;
        esac
    done
}

parse_args() {
    if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
        usage
        exit 0
    fi

    if [[ $# -eq 0 ]]; then
        MODE="install"
    elif [[ "$1" == "help" ]]; then
        usage
        exit 0
    elif [[ "$1" == "upgrade" ]]; then
        MODE="upgrade"
        shift
        if [[ $# -eq 0 ]]; then
            :
        elif [[ $# -eq 1 && "$1" == "--offline" ]]; then
            SPAAS=false
        elif [[ "$1" == "-h" || "$1" == "--help" ]]; then
            usage
            exit 0
        else
            die "upgrade accepts only --offline (got '$1'). See: $0 upgrade -h"
        fi
    elif [[ "$1" == "uninstall" ]]; then
        MODE="uninstall"
        shift
        _parse_install_options "$@"
    elif [[ "$1" == "install" ]]; then
        MODE="install"
        shift
        _parse_install_options "$@"
    else
        MODE="install"
        _parse_install_options "$@"
    fi

    if [[ "$LIST_DEVICES_ONLY" -eq 1 ]]; then
        if [[ "$MODE" == "upgrade" || "$MODE" == "uninstall" ]]; then
            die "${MODE} does not support -l (use: $0 -l for device discovery)"
        fi
        return 0
    fi

    if [[ "$MODE" == "upgrade" ]]; then
        if [[ -n "$BACKING_PATH" || -n "$BACKING_PATH_NODE0" || -n "$BACKING_PATH_NODE1" ]]; then
            die "upgrade does not use -d/-d0/-d1; use ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME} (from default setup). Run: $0 upgrade"
        fi
        return 0
    fi

    if [[ -n "$BACKING_PATH" && ( -n "$BACKING_PATH_NODE0" || -n "$BACKING_PATH_NODE1" ) ]]; then
        die "Use either -d or both -d0 and -d1 (node0/node1 paths), not both"
    fi
    if [[ -n "$BACKING_PATH_NODE0" || -n "$BACKING_PATH_NODE1" ]]; then
        if [[ -z "$BACKING_PATH_NODE0" || -z "$BACKING_PATH_NODE1" ]]; then
            die "Both -d0 and -d1 are required when using per-node paths"
        fi
    fi

    # uninstall: disks optional when ConfigMap exists; install: disks required
    if [[ "$MODE" == "uninstall" ]]; then
        return 0
    fi
    if [[ -z "$BACKING_PATH" && -z "$BACKING_PATH_NODE0" ]]; then
        die "Specify backing path(s): -d, or -d0 and -d1, or -l to list devices (see -h)"
    fi
}

# OpenShift login, two-node cluster, and TNF control-plane topology (DualReplica).
check_prerequisites() {
    if ! oc whoami &>/dev/null; then
        die "not logged into OpenShift (oc whoami)"
    fi

    local node_count topology
    node_count=$(oc get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [[ "$node_count" -ne 2 ]]; then
        die "expected 2 nodes for TNF, found $node_count"
    fi

    if ! topology=$(oc get infrastructure cluster -o jsonpath='{.status.controlPlaneTopology}' 2>/dev/null); then
        topology=""
    fi
    if [[ -z "$topology" ]]; then
        die "could not read infrastructure CR"
    fi
    if [[ "$topology" != "DualReplica" ]]; then
        die "expected status.controlPlaneTopology DualReplica (two-node control plane), got '${topology}'"
    fi
}

# Resolve the two cluster node names (sorted ascending) and each node's InternalIP for DRBD endpoints.
detect_nodes() {
    local nodes_sorted

    nodes_sorted=$(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)
    NODE_0=$(printf '%s\n' "$nodes_sorted" | head -n 1)
    NODE_1=$(printf '%s\n' "$nodes_sorted" | head -n 2 | tail -n 1)
    if [[ -z "$NODE_0" || -z "$NODE_1" ]]; then
        die "could not resolve two node names"
    fi

    NODE_0_IP=$(oc get node "$NODE_0" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
    NODE_1_IP=$(oc get node "$NODE_1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')
    if [[ -z "$NODE_0_IP" || -z "$NODE_1_IP" ]]; then
        die "could not read InternalIP (NODE_0=$NODE_0 NODE_1=$NODE_1)"
    fi
}

# Read DRBD kernel source version from /drbd.version in DRBD_IMAGE (unless DRBD_VERSION is set).
resolve_drbd_version() {
    if [[ -n "$DRBD_VERSION" ]]; then
        return 0
    fi

    local version
    # Pull quietly first; podman run otherwise prints pull progress to stdout and pollutes cat output.
    version=$(oc debug -q "node/$NODE_0" -- chroot /host bash -c "
        podman pull -q --authfile /var/lib/kubelet/config.json '${DRBD_IMAGE}' >/dev/null 2>&1 &&
        podman run --rm --authfile /var/lib/kubelet/config.json '${DRBD_IMAGE}' cat /drbd.version
    " 2>/dev/null | tr -d '\r\n' || true)
    if [[ ! "$version" =~ ^[0-9]+(\.[0-9]+)+([+-][A-Za-z0-9.-]+)?$ ]]; then
        die "could not read DRBD version from ${DRBD_IMAGE} (/drbd.version on node ${NODE_0}); set DRBD_VERSION or ensure nodes can pull the image"
    fi
    DRBD_VERSION="$version"
    msg "Resolved DRBD_VERSION ${DRBD_VERSION} from ${DRBD_IMAGE}"
}

# list block devices on both nodes with lsblk
list_devices() {
    echo "=== Block devices (node0=$NODE_0, node1=$NODE_1) ==="
    echo "Use the PATH column (e.g. -d /dev/sdb or -d0 / -d1 per-node paths)."
    echo ""
    for n in "$NODE_0" "$NODE_1"; do
        echo "--- $n ---"
        if ! oc --request-timeout=120s debug -q "node/$n" -- chroot /host lsblk -o NAME,PATH,SIZE,RO,ROTA,TYPE,FSTYPE,MOUNTPOINT; then
            echo "  Could not list block devices on $n (oc debug failed). Check cluster access, then re-run: $0 -l" >&2
        fi
        echo ""
    done
    echo "Same path on both nodes: -d <path>"
    echo "Different paths (same size): -d0 <path0> -d1 <path1>"
    echo ""
    echo "Backing device requirements (checked on both nodes):"
    echo "  - TYPE must be disk or part"
    echo "  - Size must be the same on both nodes"
    echo "  - Size must be 10GiB–50GiB (follow the documentation to create a partition of proper size if needed)"
    echo "  - Must be SSD/NVMe (lsblk ROTA 0)"
    echo "  - Must be writable (not read-only) and not mounted"
    echo "  - Must have no child devices (use an empty disk or a leaf partition of proper size)"
    echo "  - If FSTYPE is already set, install asks for confirmation before proceeding"
}

# Map user device path -> stable disk by-id symlink for DRBD config on that node.
# Multiple by-id names can resolve to the same canonical device; sort|head -1 picks one deterministically.
resolve_disk_path_on_node() {
    local node="$1" device_path="$2"
    oc debug -q "node/$node" -- chroot /host env "DRBD_BLOCK_DEV=${device_path}" bash -c '
if ! CANON=$(readlink -f "$DRBD_BLOCK_DEV" 2>/dev/null); then
  CANON="$DRBD_BLOCK_DEV"
fi
for id in /dev/disk/by-id/*; do
  if [[ ! -e "$id" ]]; then
    continue
  fi
  if [[ "$(readlink -f "$id" 2>/dev/null)" == "$CANON" ]]; then echo "$id"; fi
done | sort -u | head -n 1
' 2>/dev/null | tail -n 1
}

# Validate and load DRBD configure ConfigMap
validate_and_load_drbd_configure_cm() {
    msg "Validating ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME}..."
    if ! oc get configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" &>/dev/null; then
        die "ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME} not found. Run install mode first: $0 install -d <path>"
    fi

    msg "Loading DRBD configure ConfigMap..."
    DISK_RESOLVED_NODE0=$(oc get configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" \
        -o jsonpath='{.data.DISK_BY_ID_NODE_0}' | tr -d '\r\n') \
        || die "failed reading DISK_BY_ID_NODE_0 from ConfigMap ${OUTPUT_CM_NAME}. Try after re-running the install: $0 install -d <path>"
    DISK_RESOLVED_NODE1=$(oc get configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" \
        -o jsonpath='{.data.DISK_BY_ID_NODE_1}' | tr -d '\r\n') \
        || die "failed reading DISK_BY_ID_NODE_1 from ConfigMap ${OUTPUT_CM_NAME}. Try after re-running the install: $0 install -d <path>"
    if [[ -z "$DISK_RESOLVED_NODE0" || -z "$DISK_RESOLVED_NODE1" ]]; then
        die "ConfigMap ${OUTPUT_CM_NAME}: missing DISK_BY_ID_NODE_0 or DISK_BY_ID_NODE_1. Try after re-running the install: $0 install -d <path>"
    fi

    PREVIOUS_DRBD_VERSION=$(oc get configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" \
        -o jsonpath='{.data.DRBD_VERSION}' 2>/dev/null | tr -d '\r\n' || true)
    PREVIOUS_DRBD_IMAGE=$(oc get configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" \
        -o jsonpath='{.data.DRBD_UTILS_IMAGE}' 2>/dev/null | tr -d '\r\n' || true)
    if [[ -n "$PREVIOUS_DRBD_IMAGE" ]]; then
        DRBD_IMAGE="$PREVIOUS_DRBD_IMAGE"
    fi
}

# Prefer ConfigMap when present; otherwise require -d / -d0 -d1 for partial-install cleanup.
load_uninstall_disks() {
    if oc get configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" &>/dev/null; then
        validate_and_load_drbd_configure_cm
    elif [[ -n "$BACKING_PATH" || -n "$BACKING_PATH_NODE0" ]]; then
        resolve_disk
    else
        die "ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME} not found. Pass backing paths to uninstall a partial install: $0 uninstall -d <path> (or -d0/-d1)"
    fi
}

print_uninstall_plan() {
    echo ""
    msg "Uninstall plan"
    local _lw=18
    printf '  %-*s %s\n' "$_lw" "Mode:" "uninstall (remove DRBD; wipe backing disks)"
    printf '  %-*s %s\n' "$_lw" "Disk wipe:" "wipefs + head/tail 32MiB"
    printf '  %-*s %s\n' "$_lw" "Nodes:" "$NODE_0 ($NODE_0_IP), $NODE_1 ($NODE_1_IP)"
    printf '  %-*s %s: %s\n' "$_lw" "DRBD Disks by id:" "$NODE_0" "$DISK_RESOLVED_NODE0"
    printf '  %-*s %s: %s\n' "$_lw" "" "$NODE_1" "$DISK_RESOLVED_NODE1"
    printf '  %-*s %s\n' "$_lw" "DRBD_VERSION:" "${PREVIOUS_DRBD_VERSION:-unknown}"
    printf '  %-*s %s\n' "$_lw" "DRBD_IMAGE:" "${PREVIOUS_DRBD_IMAGE:-$DRBD_IMAGE}"
    echo ""
}

print_config() {
    echo ""
    msg "Target configuration"
    local _lw=18
    if [[ "$MODE" == "upgrade" ]]; then
        printf '  %-*s %s\n' "$_lw" "Mode:" "upgrade (KMM kmod refresh; preserve DRBD metadata)"
    else
        printf '  %-*s %s\n' "$_lw" "Mode:" "install (KMM + DRBD resource + success ConfigMap)"
    fi
    printf '  %-*s %s\n' "$_lw" "Nodes:" "$NODE_0 ($NODE_0_IP), $NODE_1 ($NODE_1_IP)"
    printf '  %-*s %s: %s\n' "$_lw" "DRBD disks by id:" "$NODE_0" "$DISK_RESOLVED_NODE0"
    printf '  %-*s %s: %s\n' "$_lw" "" "$NODE_1" "$DISK_RESOLVED_NODE1"
    printf '  %-*s %s\n' "$_lw" "DRBD Config path:" "$DRBD_CONF_PATH"
    printf '  %-*s %s\n' "$_lw" "DRBD Dir path:" "$DRBD_DIR_PATH"
    printf '  %-*s %s\n' "$_lw" "DRBD Resource:" "$DRBD_RESOURCE"
    printf '  %-*s %s\n' "$_lw" "DRBD Device:" "$DRBD_DEVICE"
    printf '  %-*s %s\n' "$_lw" "DRBD Port:" "$DRBD_PORT"
    printf '  %-*s %s\n' "$_lw" "DRBD_IMAGE:" "$DRBD_IMAGE"
    printf '  %-*s %s\n' "$_lw" "DRBD_VERSION:" "$DRBD_VERSION"
    echo ""
}


# lsblk for a device and its children (SIZE in bytes via -b).
_lsblk_device_tree() {
    local node="$1" device_path="$2"
    oc debug -q "node/$node" -- chroot /host lsblk -Pnb -o NAME,SIZE,RO,ROTA,TYPE,FSTYPE,MOUNTPOINT "$device_path" 2>/dev/null
}

_lsblk_field() {
    local line="$1" key="$2"
    if [[ "$line" =~ ${key}=\"([^\"]*)\" ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    fi
}

_bytes_as_gib() {
    printf '%dGiB' $(( $1 / 1024 / 1024 / 1024 ))
}

_read_yn_consent() {
    local prompt="$1" answer
    read -r -p "$prompt" answer
    case "$answer" in
        [yY]) return 0 ;;
        *) return 1 ;;
    esac
}

# validate the backing device paths (install requirements: type, size, SSD, mount, etc.).
validate_disk() {
    local p0 p1 tree0 tree1 dev0 dev1 size0 size1 bytes0 bytes1
    local ro0 rota0 ro1 rota1 type0 type1 fstype0 fstype1 mount0 mount1

    if [[ -n "$BACKING_PATH" ]]; then
        p0="$BACKING_PATH"
        p1="$BACKING_PATH"
    else
        p0="$BACKING_PATH_NODE0"
        p1="$BACKING_PATH_NODE1"
    fi

    msg "Checking backing device paths..."
    tree0=$(_lsblk_device_tree "$NODE_0" "$p0")
    tree1=$(_lsblk_device_tree "$NODE_1" "$p1")
    dev0=$(printf '%s\n' "$tree0" | head -1)
    dev1=$(printf '%s\n' "$tree1" | head -1)
    if [[ -z "$dev0" ]]; then
        die "device path $p0 not found on $NODE_0"
    fi
    if [[ -z "$dev1" ]]; then
        die "device path $p1 not found on $NODE_1"
    fi

    bytes0=$(_lsblk_field "$dev0" SIZE)
    bytes1=$(_lsblk_field "$dev1" SIZE)
    size0=$(_bytes_as_gib "$bytes0")
    size1=$(_bytes_as_gib "$bytes1")
    ro0=$(_lsblk_field "$dev0" RO)
    rota0=$(_lsblk_field "$dev0" ROTA)
    ro1=$(_lsblk_field "$dev1" RO)
    rota1=$(_lsblk_field "$dev1" ROTA)
    type0=$(_lsblk_field "$dev0" TYPE)
    type1=$(_lsblk_field "$dev1" TYPE)
    fstype0=$(_lsblk_field "$dev0" FSTYPE)
    fstype1=$(_lsblk_field "$dev1" FSTYPE)
    mount0=$(_lsblk_field "$dev0" MOUNTPOINT)
    mount1=$(_lsblk_field "$dev1" MOUNTPOINT)

    if [[ -z "$bytes0" || ! "$bytes0" =~ ^[0-9]+$ ]]; then
        die "could not read size of $p0 on $NODE_0"
    fi
    if [[ -z "$bytes1" || ! "$bytes1" =~ ^[0-9]+$ ]]; then
        die "could not read size of $p1 on $NODE_1"
    fi
    # Device type must be disk or partition
    if [[ "$type0" != "disk" && "$type0" != "part" ]]; then
        die "device path $p0 on $NODE_0 must be a disk or partition (lsblk TYPE=disk|part), got TYPE=${type0:-?}"
    fi
    if [[ "$type1" != "disk" && "$type1" != "part" ]]; then
        die "device path $p1 on $NODE_1 must be a disk or partition (lsblk TYPE=disk|part), got TYPE=${type1:-?}"
    fi
    # Device must not have child devices (e.g. partitions)
    if [[ "$tree0" == *$'\n'* ]]; then
        die "device path $p0 on $NODE_0 has child partition(s); provide a disk or partition with no children"
    fi
    if [[ "$tree1" == *$'\n'* ]]; then
        die "device path $p1 on $NODE_1 has child partition(s); provide a disk or partition with no children"
    fi
    # Device must not be read-only
    if [[ "$ro0" != "0" ]]; then
        die "device path $p0 on $NODE_0 is read-only"
    fi
    if [[ "$ro1" != "0" ]]; then
        die "device path $p1 on $NODE_1 is read-only"
    fi
    # Device must not be mounted
    if [[ -n "$mount0" ]]; then
        die "device path $p0 on $NODE_0 is mounted at ${mount0}"
    fi
    if [[ -n "$mount1" ]]; then
        die "device path $p1 on $NODE_1 is mounted at ${mount1}"
    fi
    # Device must be non-rotational (SSD/NVMe)
    if [[ "$rota0" != "0" ]]; then
        die "device path $p0 on $NODE_0 must be non-rotational (SSD/NVMe; lsblk ROTA 0), not rotational HDD (ROTA=${rota0:-?})"
    fi
    if [[ "$rota1" != "0" ]]; then
        die "device path $p1 on $NODE_1 must be non-rotational (SSD/NVMe; lsblk ROTA 0), not rotational HDD (ROTA=${rota1:-?})"
    fi
    # Device sizes must match
    if [[ "$bytes0" != "$bytes1" ]]; then
        die "backing device path size mismatch: $NODE_0 $size0 vs $NODE_1 $size1"
    fi
    # Size must be 10GiB–50GiB
    if (( bytes0 < FLOATING_MON_MIN_BYTES )); then
        die "backing device $p0 is too small (${size0}); a disk or partition of 10GiB-50GiB is required for floating mon DRBD setup"
    fi
    if (( bytes0 > FLOATING_MON_MAX_BYTES )); then
        echo "Error: backing device size ${size0} exceeds 50G; provide a disk or partition of 10GiB-50GiB" >&2
        echo "To create a 10GiB partition, on each node run:" >&2
        echo '  echo -e "g\nn\n\n\n+10G\nw" | fdisk <parent-disk-path>' >&2
        die "re-run with the created partition path (e.g. /dev/sdb1)"
    fi
    # Confirm wipe if the path has a filesystem
    if [[ -n "$fstype0" ]]; then
        echo ""
        echo "WARNING: device path $p0 on $NODE_0 already has ${fstype0} filesystem."
        echo "During DRBD setup this device will be wiped and any data on it will be lost."
        if ! _read_yn_consent "Type y to continue, n to abort: "; then
            die "aborted by user; device path $p0 on $NODE_0 has an existing filesystem"
        fi
    fi
    if [[ -n "$fstype1" ]]; then
        echo ""
        echo "WARNING: device path $p1 on $NODE_1 already has ${fstype1} filesystem."
        echo "During DRBD setup this device will be wiped and any data on it will be lost."
        if ! _read_yn_consent "Type y to continue, n to abort: "; then
            die "aborted by user; device path $p1 on $NODE_1 has an existing filesystem"
        fi
    fi

    echo "  $NODE_0: $p0  $size0"
    echo "  $NODE_1: $p1  $size1"
    msg "Backing device paths OK."
}

# Resolve backing paths to /dev/disk/by-id on both nodes (sets DISK_RESOLVED_NODE0/1).
resolve_disk() {
    local p0 p1

    if [[ -n "$BACKING_PATH" ]]; then
        p0="$BACKING_PATH"
        p1="$BACKING_PATH"
    else
        p0="$BACKING_PATH_NODE0"
        p1="$BACKING_PATH_NODE1"
    fi

    msg "Resolving device paths to /dev/disk/by-id for DRBD config"
    DISK_RESOLVED_NODE0=$(resolve_disk_path_on_node "$NODE_0" "$p0")
    DISK_RESOLVED_NODE1=$(resolve_disk_path_on_node "$NODE_1" "$p1")
    if [[ -z "$DISK_RESOLVED_NODE0" ]]; then
        die "no /dev/disk/by-id symlink for device path $p0 on $NODE_0"
    fi
    if [[ -z "$DISK_RESOLVED_NODE1" ]]; then
        die "no /dev/disk/by-id symlink for device path $p1 on $NODE_1"
    fi
    echo "  $NODE_0: $p0  ->  $DISK_RESOLVED_NODE0"
    echo "  $NODE_1: $p1  ->  $DISK_RESOLVED_NODE1"
}

# install the KMM (Kernel Module Management) operator
setup_kmm_operator() {
    if oc get csv -n openshift-kmm 2>/dev/null | grep -q Succeeded; then
        msg "KMM (Kernel Module Management) operator is already installed."
        return 0
    fi

    msg "Installing KMM (Kernel Module Management) operator..."
    oc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-kmm
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: kernel-module-management
  namespace: openshift-kmm
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: kernel-module-management
  namespace: openshift-kmm
spec:
  channel: stable
  installPlanApproval: Automatic
  name: kernel-module-management
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

    # Poll until a ClusterServiceVersion in openshift-kmm reaches Phase Succeeded, e.g. a line like:
    #   kernel-module-management.vX.Y.Z   kube-apiserver   Succeeded
    msg "Waiting for KMM operator to become ready (up to 5 min)..."
    _wait_begin
    local i
    for i in $(seq 1 60); do
        if oc get csv -n openshift-kmm 2>/dev/null | grep -q Succeeded; then
            _wait_succeeded "KMM operator is ready"
            return 0
        fi
        if [[ "$i" -eq 60 ]]; then
            die "KMM operator not ready after 5 minutes"
        fi
        sleep 5
    done
}

# check if the image registry operator is ready
# Yes when:
# - managementState is Managed
# - Available is True
# - readyReplicas > 0
image_registry_operator_available() {
    local status_line management_state available_status ready_replicas
    if ! status_line=$(oc get configs.imageregistry.operator.openshift.io cluster -o jsonpath='{.spec.managementState}{"\t"}{.status.conditions[?(@.type=="Available")].status}{"\t"}{.status.readyReplicas}' 2>/dev/null); then
        status_line=""
    fi
    IFS=$'\t' read -r management_state available_status ready_replicas <<<"$status_line"
    if [[ "$management_state" != "Managed" ]]; then
        return 1
    fi
    if [[ "$available_status" != "True" ]]; then
        return 1
    fi
    if [[ -z "$ready_replicas" || ! "$ready_replicas" =~ ^[0-9]+$ || "$ready_replicas" -le 0 ]]; then
        return 1
    fi
    return 0
}

patch_image_registry_to_emptydir() {
    local patch_yaml
    patch_yaml=$(cat <<'PATCH'
spec:
  managementState: Managed
  storage:
    emptyDir: {}
PATCH
)
    if ! oc patch configs.imageregistry.operator.openshift.io cluster --type merge --patch "$patch_yaml" >/dev/null; then
        die "failed to patch image registry config"
    fi
}

# If the image registry operator is not already available, configure it with emptyDir storage.
setup_image_registry_operator() {
    if image_registry_operator_available; then
        msg "Image registry operator is already ready."
        return 0
    fi
    msg "Configuring in-cluster image registry with emptyDir storage."
    patch_image_registry_to_emptydir
    wait_until_image_registry_operator_available
}

# Wait until image_registry_operator_available: after patching emptyDir the operator reconciles and
# registry pods roll out; we need Managed + Available=True + readyReplicas>0 before KMM can push
# the module image to the internal registry.
wait_until_image_registry_operator_available() {
    local i
    msg "Waiting for image registry operator to become ready (up to 15 min)..."
    _wait_begin
    for i in $(seq 1 180); do
        if image_registry_operator_available; then
            _wait_succeeded "Image registry operator is ready"
            return 0
        fi
        if [[ "$i" -eq 180 ]]; then
            die "timeout: image registry operator not ready after 15 minutes (expect Managed, Available=True, status.readyReplicas>0; check: oc get configs.imageregistry.operator.openshift.io cluster -o yaml; oc get pods -n openshift-image-registry)"
        fi
        if [[ $((i % 12)) -eq 0 ]]; then
            msg "Still waiting for image registry operator ($((i * 5))s elapsed)..."
        fi
        sleep 5
    done
}

# True when openshift-kmm has a builder-dockercfg-* Secret with usable pull/push credentials.
kmm_builder_dockercfg_ready() {
    local sec b64
    sec=$(oc get secrets -n openshift-kmm --no-headers 2>/dev/null | awk '/^builder-dockercfg-/ {print $1; exit}')
    if [[ -z "$sec" ]]; then
        return 1
    fi
    if ! b64=$(oc get secret "$sec" -n openshift-kmm -o jsonpath='{.data.\.dockercfg}' 2>/dev/null); then
        b64=""
    fi
    if [[ -z "$b64" ]]; then
        if ! b64=$(oc get secret "$sec" -n openshift-kmm -o jsonpath='{.data.\.dockerconfigjson}' 2>/dev/null); then
            b64=""
        fi
    fi
    # Secret can exist before data is populated; real dockercfg/dockerconfigjson base64 is usually >>80 chars.
    if [[ ${#b64} -lt 80 ]]; then
        return 1
    fi
    return 0
}

# Wait for ServiceAccount builder and dockercfg Secret only when missing (KMM image build needs them).
kmm_image_build_waits() {
    local i
    if oc get sa builder -n openshift-kmm &>/dev/null; then
        msg "ServiceAccount builder already present in openshift-kmm."
    else
        msg "Waiting for ServiceAccount builder in openshift-kmm (up to 3 min)..."
        _wait_begin
        for i in $(seq 1 36); do
            if oc get sa builder -n openshift-kmm &>/dev/null; then
                _wait_succeeded "ServiceAccount builder is present in openshift-kmm"
                break
            fi
            if [[ "$i" -eq 36 ]]; then
                die "timeout: builder ServiceAccount missing in openshift-kmm"
            fi
            sleep 5
        done
    fi

    if kmm_builder_dockercfg_ready; then
        msg "Builder dockercfg Secret already populated."
    else
        msg "Waiting for builder dockercfg Secret with populated registry credentials (up to 5 min)..."
        _wait_begin
        for i in $(seq 1 60); do
            if kmm_builder_dockercfg_ready; then
                _wait_succeeded "Builder dockercfg Secret is populated"
                return 0
            fi
            if [[ "$i" -eq 60 ]]; then
                die "timeout: builder dockercfg not populated in openshift-kmm"
            fi
            sleep 5
        done
    fi
}

# Lowercase DRBD_VERSION with dots/pluses turned into dashes for a distinct in-registry kmod image tag per release.
drbd_kmod_image_tag_version_fragment() {
    printf '%s' "$DRBD_VERSION" | tr '[:upper:]' '[:lower:]' | tr '.+' '--'
}

# Build the KMM Dockerfile body (DRBD_VERSION / DRBD_IMAGE substituted).
render_drbd_kmm_dockerfile() {
    local kmm_dockerfile
    kmm_dockerfile=$(cat <<'DOCKERFILE_TEMPLATE'
    ARG DTK_AUTO
    ARG KERNEL_FULL_VERSION
    ARG DRBD_VERSION=__DRBD_VERSION__

    FROM __DRBD_IMAGE__ AS drbd-src

    FROM ${DTK_AUTO} AS builder
    ARG KERNEL_FULL_VERSION
    ARG DRBD_VERSION

    WORKDIR /tmp/drbd_build

    COPY --from=drbd-src /drbd-${DRBD_VERSION}.tar.gz .
    RUN tar -xvzf drbd-${DRBD_VERSION}.tar.gz

    WORKDIR /tmp/drbd_build/drbd-${DRBD_VERSION}
    RUN make KVER=${KERNEL_FULL_VERSION} SPAAS=__SPAAS__ -j$(nproc)
    RUN mkdir -p /install/lib/modules/${KERNEL_FULL_VERSION}/extra
    RUN cp drbd/build-current/drbd.ko drbd/build-current/drbd_transport_tcp.ko /install/lib/modules/${KERNEL_FULL_VERSION}/extra/
    RUN depmod -b /install ${KERNEL_FULL_VERSION}
    FROM registry.redhat.io/ubi9/ubi-minimal
    ARG KERNEL_FULL_VERSION
    COPY --from=builder /install/lib/modules/ /opt/lib/modules/
DOCKERFILE_TEMPLATE
)
    kmm_dockerfile="${kmm_dockerfile//__DRBD_VERSION__/${DRBD_VERSION}}"
    kmm_dockerfile="${kmm_dockerfile//__DRBD_IMAGE__/${DRBD_IMAGE}}"
    kmm_dockerfile="${kmm_dockerfile//__SPAAS__/${SPAAS}}"
    printf '%s\n' "$kmm_dockerfile"
}

# Create the KMM Module CR and dockerfile ConfigMap to build and load DRBD kernel modules on the nodes.
create_drbd_module() {
    if oc get module drbd-kmod -n openshift-kmm &>/dev/null; then
        msg "KMM Module drbd-kmod already exists."
        return 0
    fi

    local kmm_dockerfile drbd_tag_frag
    kmm_dockerfile=$(render_drbd_kmm_dockerfile)
    drbd_tag_frag=$(drbd_kmod_image_tag_version_fragment)

    msg "Creating KMM Module drbd-kmod"

    oc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: drbd-kmod-dockerfile
  namespace: openshift-kmm
data:
  dockerfile: |
$(printf '%s\n' "$kmm_dockerfile" | awk '{print "    " $0}')
EOF

    # Include DRBD version in the image tag so old images for the same kernel version are not reused from cache during rebuild.
    oc apply -f - >/dev/null <<EOF
apiVersion: kmm.sigs.x-k8s.io/v1beta1
kind: Module
metadata:
  name: drbd-kmod
  namespace: openshift-kmm
spec:
  moduleLoader:
    container:
      modprobe:
        moduleName: drbd_transport_tcp
        dirName: /opt
      kernelMappings:
        - regexp: '^.*\.x86_64$'
          containerImage: "image-registry.openshift-image-registry.svc:5000/openshift-kmm/drbd_compat_kmod:\${KERNEL_FULL_VERSION}-drbd-${drbd_tag_frag}"
          build:
            dockerfileConfigMap:
              name: drbd-kmod-dockerfile
  selector: {}
EOF
    msg "KMM Module and ConfigMap applied."
}

# Remove KMM objects so the next apply triggers a rebuild (upgrade path).
delete_drbd_kmm_module_resources() {
    msg "Deleting KMM Module drbd-kmod and Dockerfile ConfigMap"
    oc delete module drbd-kmod -n openshift-kmm --ignore-not-found >/dev/null
    oc delete configmap drbd-kmod-dockerfile -n openshift-kmm --ignore-not-found >/dev/null
}

# check if the DRBD kernel modules are loaded on the node
node_has_drbd_kmods() {
    local node="$1"
    local out
    if ! out=$(oc debug -q "node/$node" -- chroot /host cat /proc/modules 2>/dev/null); then
        return 1
    fi
    if ! echo "$out" | grep -qE '^drbd[[:space:]]'; then
        return 1
    fi
    if ! echo "$out" | grep -qE '^drbd_transport_tcp[[:space:]]'; then
        return 1
    fi
    return 0
}

# wait for the DRBD kernel modules to load on both nodes
wait_for_modules() {
    if node_has_drbd_kmods "$NODE_0" && node_has_drbd_kmods "$NODE_1"; then
        msg "DRBD kernel modules are already loaded on both nodes."
        return 0
    fi

    # Success: /proc/modules on each node contains drbd and drbd_transport_tcp lines (see node_has_drbd_kmods).
    msg "Waiting for DRBD kernel modules to load on both nodes (up to 10 min)..."
    _wait_begin
    local i
    for i in $(seq 1 60); do
        if node_has_drbd_kmods "$NODE_0" && node_has_drbd_kmods "$NODE_1"; then
            _wait_succeeded "DRBD kernel modules are loaded on both nodes"
            return 0
        fi
        if [[ "$i" -eq 60 ]]; then
            die "DRBD modules failed to load after 10 minutes. Check: oc get module,pods -n openshift-kmm; oc debug -q node/${NODE_0} -- chroot /host cat /proc/modules | grep -E '^drbd|drbd_transport'"
        fi
        sleep 10
    done
}

# Validate loaded /sys/module/drbd/version against DRBD_VERSION on both nodes.
validate_drbd_module_version() {
    local v0 v1
    v0=$(oc debug -q "node/$NODE_0" -- chroot /host cat /sys/module/drbd/version 2>/dev/null | tr -d '[:space:]' || true)
    v1=$(oc debug -q "node/$NODE_1" -- chroot /host cat /sys/module/drbd/version 2>/dev/null | tr -d '[:space:]' || true)
    if [[ "$v0" != "$DRBD_VERSION" || "$v1" != "$DRBD_VERSION" ]]; then
        die "loaded DRBD kmod version mismatch after module load: expected ${DRBD_VERSION}, got ${NODE_0}='${v0}' ${NODE_1}='${v1}'."
    fi
    msg "Loaded DRBD kmod version matches target version (${DRBD_VERSION}) on both nodes."
}

# Run drbdadm on a node via podman using the DRBD image; mounts host drbd.conf and drbd.d.
# pass kubelet's auth file so authenticated registries can be pulled.
drbdctl() {
    local node="$1"
    shift
    if ! oc debug -q "node/$node" -- chroot /host \
        podman run --rm --privileged \
        --authfile /var/lib/kubelet/config.json \
        -v /dev:/dev \
        -v "${DRBD_CONF_PATH}:${DRBD_CONF_PATH}" \
        -v "${DRBD_DIR_PATH}:${DRBD_DIR_PATH}" \
        --hostname "$node" \
        --net host \
        "${DRBD_IMAGE}" \
        drbdadm -c "${DRBD_CONF_PATH}" "$@"; then
        echo "DRBD command failed on node $node: drbdadm $*" >&2
        return 1
    fi
}

# True when the node has a role (Primary/Secondary) for the DRBD resource.
drbd_node_has_role() {
    local node="$1" role
    role=$(drbdctl "$node" role "${DRBD_RESOURCE}" 2>/dev/null || true)
    [[ "$role" == "Primary" || "$role" == "Secondary" || "$role" == Primary/* || "$role" == Secondary/* ]]
}

# True when both nodes show a role (Primary/Secondary) for the DRBD resource.
drbd_resource_up_on_both_nodes() {
    local node
    for node in "$NODE_0" "$NODE_1"; do
        if ! drbd_node_has_role "$node"; then
            return 1
        fi
    done
    return 0
}

# configure the DRBD resource on both nodes
configure_drbd() {
    if drbd_resource_up_on_both_nodes; then
        msg "DRBD resource is already up on both nodes"
        return 0
    fi

    msg "Configuring DRBD resource \"${DRBD_RESOURCE}\" on ${NODE_0} and ${NODE_1}."
    local DRBD_RES_BODY DRBD_RES_B64 DRBD_MAIN_B64
    DRBD_RES_BODY="global { usage-count no; }
common {
    net { protocol C; after-sb-0pri discard-zero-changes; after-sb-1pri discard-secondary; }
    disk { on-io-error pass_on; }
    options { on-no-data-accessible suspend-io; }
}
resource ${DRBD_RESOURCE} {
    on ${NODE_0} {
        device ${DRBD_DEVICE};
        disk ${DISK_RESOLVED_NODE0};
        address ${NODE_0_IP}:${DRBD_PORT};
        node-id 0;
        meta-disk internal;
    }
    on ${NODE_1} {
        device ${DRBD_DEVICE};
        disk ${DISK_RESOLVED_NODE1};
        address ${NODE_1_IP}:${DRBD_PORT};
        node-id 1;
        meta-disk internal;
    }
}"

    DRBD_RES_B64=$(printf '%s' "$DRBD_RES_BODY" | base64 | tr -d '\n')
    DRBD_MAIN_B64=$(printf '%s' "include \"${DRBD_DIR_PATH}/*.res\";" | base64 | tr -d '\n')

    local node res_path
    res_path="${DRBD_DIR_PATH}/${DRBD_RESOURCE}.res"

    # Write DRBD config files on both hosts before any drbdadm mutate
    for node in "$NODE_0" "$NODE_1"; do
        msg "Node ${node}: writing DRBD config files to the host..."
        if ! oc debug -q "node/$node" -- chroot /host bash -c "
            mkdir -p \"$(dirname "${DRBD_CONF_PATH}")\" '${DRBD_DIR_PATH}' /var/lib/drbd
            echo '${DRBD_RES_B64}' | base64 -d > '${res_path}'
            echo '${DRBD_MAIN_B64}' | base64 -d > '${DRBD_CONF_PATH}'
        "; then
            die "failed to write DRBD config on $node"
        fi
    done

    # Upgrade: metadata already exists
    for node in "$NODE_0" "$NODE_1"; do
        if drbd_node_has_role "$node"; then
            continue
        fi
        if [[ "$MODE" == "upgrade" ]]; then
            msg "Node ${node}: drbdadm up"
            if ! drbdctl "$node" up "${DRBD_RESOURCE}"; then
                die "drbdadm up failed on $node"
            fi
        else
            msg "Node ${node}: drbdadm create-md"
            if ! drbdctl "$node" create-md "${DRBD_RESOURCE}" --force; then
                die "drbdadm create-md failed on $node"
            fi
            msg "Node ${node}: drbdadm up"
            if ! drbdctl "$node" up "${DRBD_RESOURCE}"; then
                msg "Node ${node}: drbdadm up failed; retrying after drbdadm down..."
                drbdctl "$node" down "${DRBD_RESOURCE}" 2>/dev/null || true
                if ! drbdctl "$node" up "${DRBD_RESOURCE}"; then
                    die "drbdadm up failed on $node"
                fi
            fi
        fi
    done

    # Running adjust on both nodes reapplies .res to the running resource
    for node in "$NODE_0" "$NODE_1"; do
        if drbd_node_has_role "$node"; then
            msg "Node ${node}: drbdadm adjust"
            if ! drbdctl "$node" adjust "${DRBD_RESOURCE}"; then
                die "drbdadm adjust failed on $node"
            fi
        fi
    done
    msg "DRBD resource is configured and the replication link is up."
}

# check if the DRBD resource is fully replicated on both nodes
drbd_resource_fully_replicated() {
    local n status_out
    for n in "$NODE_0" "$NODE_1"; do
        if ! status_out=$(drbdctl "$n" status "${DRBD_RESOURCE}" 2>&1); then
            return 1
        fi
        if ! echo "$status_out" | grep -q "disk:UpToDate"; then
            return 1
        fi
        if ! echo "$status_out" | grep -q "peer-disk:UpToDate"; then
            return 1
        fi
    done
    return 0
}

# Check status of replication each 30s and wait for it to complete.
sync_drbd() {
    # Transient Primary on first sorted node for sync; then demote to Secondary on both nodes.
    local PRIMARY_NODE="$NODE_0"
    DRBD_PROMOTED_MASTER0_THIS_RUN=0

    if drbd_resource_fully_replicated; then
        msg "DRBD data is already fully replicated (UpToDate on both nodes); skipping primary/sync wait."
        return 0
    fi

    msg "Promoting $PRIMARY_NODE to Primary to run initial replication..."
    if ! drbdctl "$PRIMARY_NODE" primary --force "$DRBD_RESOURCE"; then
        die "drbdadm primary failed on $PRIMARY_NODE"
    fi
    DRBD_PROMOTED_MASTER0_THIS_RUN=1

    # Poll drbdadm status on the transient primary until peer-disk:UpToDate (full sync). Example
    # fragment while syncing: lines with disk:/peer-disk: and possibly done:12.34% for progress.
    msg "Waiting for full DRBD sync (up to 30 min; progress every 30s when available)..."
    _wait_begin
    local i STATUS PROGRESS
    for i in $(seq 1 60); do
        STATUS=$(drbdctl "$PRIMARY_NODE" status "$DRBD_RESOURCE" 2>/dev/null)
        if echo "$STATUS" | grep -q "peer-disk:UpToDate"; then
            _wait_succeeded "Initial replication finished; both nodes report UpToDate"
            return 0
        fi
        PROGRESS=$(echo "$STATUS" | grep -o 'done:[0-9.]*' | head -1 | cut -d: -f2)
        if [[ -n "$PROGRESS" ]]; then
            msg "Replication progress: ${PROGRESS}%"
        fi
        if [[ "$i" -eq 60 ]]; then
            die "DRBD sync timed out after 30m. Status: $STATUS"
        fi
        sleep 30
    done
}

# create the filesystem over the DRBD device
create_filesystem_over_drbd() {
    local PRIMARY_NODE="$NODE_0"
    local fstype
    if ! fstype=$(oc debug -q "node/$PRIMARY_NODE" -- chroot /host blkid -s TYPE -o value "${DRBD_DEVICE}" 2>/dev/null | tr -d ' \n'); then
        fstype=""
    fi
    if [[ "$fstype" == "xfs" ]]; then
        msg "${DRBD_DEVICE} already has XFS; skipping mkfs (re-run safe)."
        return 0
    fi

    msg "Formatting ${DRBD_DEVICE} with XFS (mkfs.xfs -f; overwrites any existing signature)..."
    oc debug -q "node/$PRIMARY_NODE" -- chroot /host sudo mkfs.xfs -f "${DRBD_DEVICE}"
    msg "XFS created on ${DRBD_DEVICE}."
}

# Demote the transient primary used for initial sync back to Secondary.
make_both_node_secondary() {
    if [[ "${DRBD_PROMOTED_MASTER0_THIS_RUN:-0}" -ne 1 ]]; then
        return 0
    fi

    local PRIMARY_NODE="$NODE_0"
    local i ROLE

    ROLE=$(drbdctl "$PRIMARY_NODE" role "${DRBD_RESOURCE}" 2>/dev/null | cut -d/ -f1)
    if [[ "$ROLE" == "Secondary" ]]; then
        return 0
    fi

    msg "Demoting $PRIMARY_NODE to Secondary."
    if ! drbdctl "$PRIMARY_NODE" secondary "$DRBD_RESOURCE"; then
        die "drbdadm secondary failed on $PRIMARY_NODE"
    fi

    msg "Waiting for $PRIMARY_NODE to report Secondary role (up to 40s)..."
    _wait_begin
    for i in $(seq 1 20); do
        ROLE=$(drbdctl "$PRIMARY_NODE" role "${DRBD_RESOURCE}" 2>/dev/null | cut -d/ -f1)
        if [[ "$ROLE" == "Secondary" ]]; then
            _wait_succeeded "$PRIMARY_NODE is now Secondary"
            return 0
        fi
        sleep 2
    done
    die "Node $PRIMARY_NODE did not become Secondary"
}

# setup the DRBD auto-start DaemonSet to keep the DRBD resource up on both nodes
setup_drbd_autostart() {
    if oc get daemonset "${AUTOSTART_DAEMONSET_NAME}" -n "${AUTOSTART_DAEMONSET_NS}" &>/dev/null; then
        msg "DRBD auto-start DaemonSet already exists."
        return 0
    fi

    msg "Creating DRBD auto-start DaemonSet in namespace ${AUTOSTART_DAEMONSET_NS}..."
    oc create namespace "${AUTOSTART_DAEMONSET_NS}" --dry-run=client -o yaml | oc apply -f - >/dev/null 2>&1
    oc create serviceaccount drbd-autostart -n "${AUTOSTART_DAEMONSET_NS}" --dry-run=client -o yaml | oc apply -f - >/dev/null 2>&1
    oc adm policy add-scc-to-user privileged -z drbd-autostart -n "${AUTOSTART_DAEMONSET_NS}" >/dev/null

    oc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: drbd-autostart-script
  namespace: ${AUTOSTART_DAEMONSET_NS}
data:
  start.sh: |
    #!/bin/bash
    while true; do
        if drbdadm -c "${DRBD_CONF_PATH}" status ${DRBD_RESOURCE} &>/dev/null; then
            echo "DRBD resource ${DRBD_RESOURCE} is already up"
        else
            echo "Starting DRBD resource ${DRBD_RESOURCE}..."
            if ! drbdadm -c "${DRBD_CONF_PATH}" up ${DRBD_RESOURCE}; then
                echo "Warning: drbdadm up failed, will retry"
            fi
        fi
        if ! drbdadm -c "${DRBD_CONF_PATH}" status ${DRBD_RESOURCE}; then
            :
        fi
        sleep 60
    done
EOF

    oc apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: ${AUTOSTART_DAEMONSET_NAME}
  namespace: ${AUTOSTART_DAEMONSET_NS}
  labels:
    app: ${AUTOSTART_DAEMONSET_NAME}
spec:
  selector:
    matchLabels:
      app: ${AUTOSTART_DAEMONSET_NAME}
  template:
    metadata:
      labels:
        app: ${AUTOSTART_DAEMONSET_NAME}
    spec:
      serviceAccountName: drbd-autostart
      hostNetwork: true
      hostPID: true
      containers:
      - name: drbd-starter
        image: ${DRBD_IMAGE}
        command: ["/bin/bash", "/scripts/start.sh"]
        securityContext:
          privileged: true
          capabilities:
            add:
            - SYS_ADMIN
            - SYS_MODULE
            - NET_ADMIN
        volumeMounts:
        - name: scripts
          mountPath: /scripts
          readOnly: true
        - name: drbd-conf
          mountPath: ${DRBD_CONF_PATH}
        - name: drbd-dir
          mountPath: ${DRBD_DIR_PATH}
        - name: dev
          mountPath: /dev
        resources:
          requests:
            cpu: 10m
            memory: 32Mi
          limits:
            cpu: 100m
            memory: 64Mi
      volumes:
      - name: scripts
        configMap:
          name: drbd-autostart-script
          defaultMode: 0755
      - name: drbd-conf
        hostPath:
          path: ${DRBD_CONF_PATH}
          type: File
      - name: drbd-dir
        hostPath:
          path: ${DRBD_DIR_PATH}
          type: Directory
      - name: dev
        hostPath:
          path: /dev
          type: Directory
      tolerations:
      - operator: Exists
        effect: NoSchedule
      - operator: Exists
        effect: NoExecute
EOF

    msg "Waiting for DRBD auto-start DaemonSet pods on both nodes (up to 5 min)..."
    _wait_begin
    local i READY_COUNT
    for i in $(seq 1 60); do
        if ! READY_COUNT=$(oc get daemonset "${AUTOSTART_DAEMONSET_NAME}" -n "${AUTOSTART_DAEMONSET_NS}" -o jsonpath='{.status.numberReady}' 2>/dev/null); then
            READY_COUNT=0
        fi
        if [[ -z "$READY_COUNT" ]]; then
            READY_COUNT=0
        fi
        READY_COUNT=$((0 + READY_COUNT))
        if [[ "$READY_COUNT" -eq 2 ]]; then
            _wait_succeeded "DRBD auto-start DaemonSet is running on both nodes"
            return 0
        fi
        if [[ "$i" -eq 60 ]]; then
            die "DaemonSet not ready (oc get ds,pods -n ${AUTOSTART_DAEMONSET_NS})"
        fi
        sleep 5
    done
}

# Label on the floating mon Deployment so the Rook operator does not reconcile it while scaled down for DRBD upgrade.
FLOATING_MON_NO_RECONCILE_LABEL_KEY="${FLOATING_MON_NO_RECONCILE_LABEL_KEY:-ceph.rook.io/do-not-reconcile}"
FLOATING_MON_NO_RECONCILE_LABEL_VALUE="${FLOATING_MON_NO_RECONCILE_LABEL_VALUE:-true}"

# Return deployment name rook-ceph-mon-<floatingMon> or empty if not applicable.
floating_mon_deployment_name() {
    local name
    name=$(oc get cephcluster -n "${ODF_NAMESPACE}" -o jsonpath='{.items[0].spec.mon.floatingMon.name}' 2>/dev/null || true)
    if [[ -z "$name" ]]; then
        echo ""
        return 1
    fi
    echo "rook-ceph-mon-${name}"
}

# Fail fast if StorageCluster or CephCluster still exists (uninstall prerequisite).
ensure_uninstall_prerequisites() {
    msg "Checking StorageCluster and CephCluster are absent before uninstall..."

    if oc get storagecluster -n "${ODF_NAMESPACE}" --no-headers 2>/dev/null | grep -q .; then
        die "StorageCluster still exists in ${ODF_NAMESPACE}. Delete it before running uninstall"
    fi
    if oc get cephcluster -n "${ODF_NAMESPACE}" --no-headers 2>/dev/null | grep -q .; then
        die "CephCluster still exists in ${ODF_NAMESPACE}. Delete it before running uninstall"
    fi

    msg "No StorageCluster or CephCluster found; proceeding with uninstall."
}

# Scale the floating mon deployment to the given number of replicas.
# Before scale to 0: set ceph.rook.io/do-not-reconcile=true on the Deployment so Rook does not fight the scale.
# Before scale up (replicas > 0): remove that label, then scale.
scale_floating_mon_deployment() {
    local replicas="$1" dep ready_replicas
    dep=$(floating_mon_deployment_name || true)
    if [[ -z "$dep" ]]; then
        msg "No CephCluster floating mon in ${ODF_NAMESPACE}; skipping mon deployment scale."
        return 0
    fi
    if ! oc get deployment "$dep" -n "${ODF_NAMESPACE}" &>/dev/null; then
        msg "Deployment ${ODF_NAMESPACE}/${dep} not found; skipping mon scale."
        return 0
    fi
    if [[ "${replicas}" -eq 0 ]]; then
        msg "Labeling deployment ${ODF_NAMESPACE}/${dep} ${FLOATING_MON_NO_RECONCILE_LABEL_KEY}=${FLOATING_MON_NO_RECONCILE_LABEL_VALUE} (do not reconcile)..."
        oc label deployment "$dep" -n "${ODF_NAMESPACE}" \
            "${FLOATING_MON_NO_RECONCILE_LABEL_KEY}=${FLOATING_MON_NO_RECONCILE_LABEL_VALUE}" --overwrite
    else
        msg "Removing label ${FLOATING_MON_NO_RECONCILE_LABEL_KEY} from deployment ${ODF_NAMESPACE}/${dep}..."
        oc label deployment "$dep" -n "${ODF_NAMESPACE}" "${FLOATING_MON_NO_RECONCILE_LABEL_KEY}-" 2>/dev/null || true
    fi
    msg "Scaling deployment ${ODF_NAMESPACE}/${dep} to ${replicas} replicas..."
    oc scale deployment "$dep" -n "${ODF_NAMESPACE}" --replicas="${replicas}"

    _wait_begin
    if [[ "${replicas}" -eq 0 ]]; then
        local i
        for i in $(seq 1 24); do
            ready_replicas=$(oc get deployment "$dep" -n "${ODF_NAMESPACE}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
            if [[ -z "${ready_replicas}" || "${ready_replicas}" == "0" ]]; then
                _wait_succeeded "Deployment ${dep} reached 0 replicas"
                return 0
            fi
            if [[ "$i" -eq 24 ]]; then
                die "timeout waiting for deployment ${ODF_NAMESPACE}/${dep} to reach 0 replicas"
            fi
            sleep 5
        done
    else
        if ! oc wait deployment/"$dep" -n "${ODF_NAMESPACE}" \
            --for=jsonpath="{.status.readyReplicas}=${replicas}" --timeout=120s; then
            die "timeout waiting for deployment ${ODF_NAMESPACE}/${dep} to reach ${replicas} ready replicas"
        fi
        _wait_succeeded "Deployment ${dep} reached ${replicas} ready replicas"
    fi
}

# Delete the DRBD auto-start DaemonSet.
delete_drbd_autostart_daemonset() {
    if ! oc get daemonset "${AUTOSTART_DAEMONSET_NAME}" -n "${AUTOSTART_DAEMONSET_NS}" &>/dev/null; then
        return 0
    fi
    msg "Deleting DaemonSet ${AUTOSTART_DAEMONSET_NS}/${AUTOSTART_DAEMONSET_NAME}..."
    oc delete daemonset "${AUTOSTART_DAEMONSET_NAME}" -n "${AUTOSTART_DAEMONSET_NS}" --ignore-not-found >/dev/null
}

# Demote and down the DRBD resource on both nodes.
drbd_demote_and_down_all() {
    local node role
    msg "Stopping DRBD resource on both nodes"
    for node in "$NODE_0" "$NODE_1"; do
        role=$(drbdctl "$node" role "${DRBD_RESOURCE}" 2>/dev/null | cut -d/ -f1 | tr -d '[:space:]' || true)
        if [[ "$role" == "Primary" ]]; then
            msg "Node ${node}: demoting Primary before drbdadm down..."
            if ! drbdctl "$node" secondary "${DRBD_RESOURCE}"; then
                die "drbdadm secondary failed on ${node}"
            fi
        fi
        msg "Node ${node}: drbdadm down ${DRBD_RESOURCE}..."
        if ! drbdctl "$node" down "${DRBD_RESOURCE}"; then
            die "drbdadm down failed on ${node}"
        fi
    done
}

# Wipe backing devices on both nodes so reinstall does not see leftover DRBD/FS data.
# wipefs clears fs signatures; head/tail dd clears FS remnants and DRBD internal MD.
wipe_drbd_backing_devices() {
    local node disk
    # Head: GPT/MBR, FS superblock (XFS), disk labels — 10–16MiB is enough; 32MiB is a safe margin.
    local head_mib=32
    # Tail: DRBD internal MD (+ GPT backup). For <=50GiB / 2 peers MD is less than 4–5MiB; 32MiB is a safe margin.
    local tail_mib=32
    msg "Wiping backing devices on both nodes"
    for node in "$NODE_0" "$NODE_1"; do
        if [[ "$node" == "$NODE_0" ]]; then
            disk="$DISK_RESOLVED_NODE0"
        else
            disk="$DISK_RESOLVED_NODE1"
        fi
        msg "Node ${node}: wipefs ${disk}..."
        if ! oc debug -q "node/$node" -- chroot /host wipefs --all "${disk}"; then
            die "wipefs failed on ${node} for ${disk}"
        fi
        msg "Node ${node}: wiping ${disk} (first ${head_mib}MiB + last ${tail_mib}MiB)..."
        if ! oc debug -q "node/$node" -- chroot /host bash -c "
            set -e
            dd if=/dev/zero of='${disk}' bs=1M count=${head_mib} conv=fsync status=none
            dd if=/dev/zero of='${disk}' bs=1M count=${tail_mib} seek=\$(( \$(blockdev --getsize64 '${disk}') / 1048576 - ${tail_mib} )) conv=fsync status=none
        "; then
            die "wipe failed on ${node} for ${disk}"
        fi
    done
}

# Remove host-side DRBD configurations written during install/upgrade.
delete_host_drbd_config() {
    local node res_path="${DRBD_DIR_PATH}/${DRBD_RESOURCE}.res"
    msg "Removing DRBD configs from both nodes"
    for node in "$NODE_0" "$NODE_1"; do
        msg "Node ${node}: removing ${DRBD_CONF_PATH}, ${res_path}, ${DRBD_DIR_PATH}, /var/lib/drbd..."
        oc debug -q "node/$node" -- chroot /host bash -c "
            rm -f '${DRBD_CONF_PATH}' '${res_path}'
            rm -rf '${DRBD_DIR_PATH}' /var/lib/drbd
        " || true
    done
}

# Delete the setup summary ConfigMap.
delete_drbd_configure_configmap() {
    msg "Deleting ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME}..."
    oc delete configmap "${OUTPUT_CM_NAME}" -n "${ODF_NAMESPACE}" --ignore-not-found >/dev/null
}

# create the success ConfigMap to save the setup summary for further consumption.
create_success_configmap() {
    msg "Saving setup summary to ConfigMap ${ODF_NAMESPACE}/${OUTPUT_CM_NAME}"
    if ! oc create namespace "${ODF_NAMESPACE}" --dry-run=client -o yaml | oc apply -f - >/dev/null 2>&1; then
        :
    fi

    local bd0 bd1
    if [[ -n "$BACKING_PATH" ]]; then
        bd0="$BACKING_PATH"
        bd1="$BACKING_PATH"
    else
        bd0="$BACKING_PATH_NODE0"
        bd1="$BACKING_PATH_NODE1"
    fi

    oc apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ${OUTPUT_CM_NAME}
  namespace: ${ODF_NAMESPACE}
  labels:
    app.kubernetes.io/name: drbd-setup
    app.kubernetes.io/component: storage
data:
  NODE_0_NAME: "${NODE_0}"
  NODE_1_NAME: "${NODE_1}"
  NODE_0_IP: "${NODE_0_IP}"
  NODE_1_IP: "${NODE_1_IP}"
  BLOCK_DEVICE_PATH_NODE_0: "${bd0}"
  BLOCK_DEVICE_PATH_NODE_1: "${bd1}"
  DISK_BY_ID_NODE_0: "${DISK_RESOLVED_NODE0}"
  DISK_BY_ID_NODE_1: "${DISK_RESOLVED_NODE1}"
  DRBD_CONF_PATH: "${DRBD_CONF_PATH}"
  DRBD_DIR_PATH: "${DRBD_DIR_PATH}"
  DRBD_DEVICE_NAME: "${DRBD_DEVICE}"
  DRBD_RESOURCE_NAME: "${DRBD_RESOURCE}"
  DRBD_PORT: "${DRBD_PORT}"
  DRBD_UTILS_IMAGE: "${DRBD_IMAGE}"
  DRBD_VERSION: "${DRBD_VERSION}"
  SETUP_TIMESTAMP: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
EOF
}

print_success() {
    echo ""
    if [[ "$MODE" == "upgrade" ]]; then
        echo "  --> DRBD version upgraded from ${PREVIOUS_DRBD_VERSION} to ${DRBD_VERSION} successfully <--"
    elif [[ "$MODE" == "uninstall" ]]; then
        if [[ -n "$PREVIOUS_DRBD_VERSION" ]]; then
            echo "  --> DRBD version ${PREVIOUS_DRBD_VERSION} uninstalled; backing devices wiped on both nodes <--"
        else
            echo "  --> DRBD uninstalled; backing devices wiped on both nodes <--"
        fi
        echo ""
        return
    else
        echo "  --> DRBD version ${DRBD_VERSION} installed successfully <--"
    fi
    echo ""
    echo "Check DRBD status on ${NODE_0} (repeat with ${NODE_1}):"
    echo "  oc debug -q node/${NODE_0} -- chroot /host podman run --rm --privileged \\"
    echo "    --authfile /var/lib/kubelet/config.json \\"
    echo "    -v /dev:/dev -v ${DRBD_CONF_PATH}:${DRBD_CONF_PATH} -v ${DRBD_DIR_PATH}:${DRBD_DIR_PATH} \\"
    echo "    --hostname ${NODE_0} --net host ${DRBD_IMAGE} drbdadm -c ${DRBD_CONF_PATH} status ${DRBD_RESOURCE}"
    echo ""
}

run_install() {
    resolve_drbd_version # read /drbd.version from DRBD_IMAGE unless DRBD_VERSION is set
    validate_disk # validate install requirements for backing paths
    resolve_disk # resolve paths to /dev/disk/by-id
    print_config # print the configuration
    setup_kmm_operator # setup the KMM operator
    setup_image_registry_operator # setup the image registry operator
    kmm_image_build_waits # wait for the ServiceAccount builder and the builder dockercfg Secret to be populated
    create_drbd_module # create the KMM Module CR and dockerfile ConfigMap to build and load DRBD kernel modules on the nodes
    wait_for_modules # wait for the DRBD kernel modules to load on both nodes
    validate_drbd_module_version # compare /sys/module/drbd/version to DRBD_VERSION
    configure_drbd # configure the DRBD resource on both nodes
    sync_drbd # sync the DRBD resource on both nodes
    create_filesystem_over_drbd # create the filesystem over the DRBD device
    make_both_node_secondary # make both nodes secondary
    setup_drbd_autostart # setup the DRBD auto-start DaemonSet to keep the DRBD resource up on both nodes
    create_success_configmap # create the success ConfigMap to save the setup summary for further consumption
    print_success # print the success message
}

run_upgrade() {
    validate_and_load_drbd_configure_cm # validate output ConfigMap presence
    resolve_drbd_version # read /drbd.version from DRBD_IMAGE unless DRBD_VERSION is set
    print_config # print the configuration
    setup_kmm_operator # setup the KMM operator
    setup_image_registry_operator # setup the image registry operator
    kmm_image_build_waits # wait for the ServiceAccount builder and the builder dockercfg Secret to be populated
    delete_drbd_autostart_daemonset # delete the DRBD auto-start DaemonSet
    scale_floating_mon_deployment 0 # scale the floating mon deployment down to 0 replicas
    drbd_demote_and_down_all # demote and down the DRBD resource on both nodes
    delete_drbd_kmm_module_resources # delete the KMM Module and Dockerfile ConfigMap
    create_drbd_module # create the KMM Module CR and dockerfile ConfigMap to build and load DRBD kernel modules on the nodes
    wait_for_modules # wait for the DRBD kernel modules to load on both nodes
    validate_drbd_module_version # compare /sys/module/drbd/version to DRBD_VERSION
    configure_drbd # configure the DRBD resource on both nodes
    sync_drbd # sync the DRBD resource on both nodes
    create_filesystem_over_drbd # create the filesystem over the DRBD device
    make_both_node_secondary # make both nodes secondary
    scale_floating_mon_deployment 1 # restore the floating mon deployment
    setup_drbd_autostart # setup the DRBD auto-start DaemonSet to keep the DRBD resource up on both nodes
    create_success_configmap # create the success ConfigMap to save the setup summary for further consumption
    print_success # print the success message
}

run_uninstall() {
    load_uninstall_disks # ConfigMap when present; else -d/-d0/-d1 for partial-install cleanup
    print_uninstall_plan # show disks and version that will be removed
    ensure_uninstall_prerequisites # require StorageCluster and CephCluster deleted before uninstall
    delete_drbd_autostart_daemonset # delete the DRBD auto-start DaemonSet
    drbd_demote_and_down_all # demote and down the DRBD resource on both nodes
    delete_drbd_kmm_module_resources # delete the KMM Module and Dockerfile ConfigMap
    wipe_drbd_backing_devices # zero backing devices on both nodes
    delete_host_drbd_config # remove host-side DRBD configs
    delete_drbd_configure_configmap # delete the setup summary ConfigMap
    print_success # print the success message
}

main() {
    parse_args "$@"
    check_prerequisites # check if the prerequisites are met
    detect_nodes # detect the nodes in the cluster

    if [[ "$LIST_DEVICES_ONLY" -eq 1 ]]; then
        list_devices # list the block devices on the nodes
        exit 0
    fi

    if [[ "$MODE" == "upgrade" ]]; then
        run_upgrade
    elif [[ "$MODE" == "uninstall" ]]; then
        run_uninstall
    else
        run_install
    fi
}

main "$@"
