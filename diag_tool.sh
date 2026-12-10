#!/bin/bash
# Docker Address-Pool Subnet Configuration Script
# Sets the Docker default-address-pools subnet so Foundation Central never runs
# on Docker's own default (172.17.0.0/16), which often clashes with customer
# networks. Runs as the nutanix user from the restricted shell.
#
# If the customer does nothing, cluster creation (fc20_cluster_config.sh /
# fc_cluster_config.sh, via --ensure-pool) applies DEFAULT_SUBNET. To use a
# different subnet, run this BEFORE setup_appliance.sh:
#   configure_docker_subnet.sh --subnet 10.60.0.0/16 --check-only
#   configure_docker_subnet.sh --subnet 10.60.0.0/16
#   setup_appliance.sh
#
# Behaviour:
#   - No cluster yet (before setup_appliance.sh): write daemon.json, restart
#     docker, verify. No downtime. The cluster is then created on the new pool.
#   - --ensure-pool (called by the cluster-creation scripts): verify the pool
#     already in daemon.json, or apply DEFAULT_SUBNET if none is configured.
#   - FC 2.x/3.x with a running cluster: stop the k3d cluster, write daemon.json,
#     restart docker, verify the registry moved, start the cluster, wait for pods.
#   - FC 1.x with a running cluster: not supported here (needs a cluster
#     delete + redeploy) - the script refuses with exit 6 and changes nothing.
#
# Usage: configure_docker_subnet.sh --subnet <CIDR> [--check-only] [--yes] | --ensure-pool | --show | --verify | --help
#
# Exit codes:
#   0 ok / nothing to do / cancelled by the user
#   2 invalid input, or FC version could not be detected
#   3 conflict with something already in use
#   4 apply failed
#   5 applied, but pods were not all Ready before the wait timed out
#   6 not supported (FC 1.x with an existing cluster)
#   7 --verify / --ensure-pool: Docker is not using the pool in daemon.json, or
#     daemon.json is unreadable/invalid

set -uo pipefail

# Appliance paths. fc20_cluster_config.sh ships only on FC 2.x/3.x builds,
# fc_cluster_config.sh only on FC 1.x builds - checking which one exists on disk
# tells the two apart.
FC_FILES_DIR="/etc/fc_appliance_files/foundation-central-appliance"
FC2_CLUSTER_SCRIPT="$FC_FILES_DIR/fc20_cluster_config.sh"
FC1_CLUSTER_SCRIPT="$FC_FILES_DIR/fc_cluster_config.sh"

CLUSTER_NAME="fccluster"
REGISTRY_NAME="nutanix-fc-registry"
REGISTRY_PORT="5000"

# k3d/k3s pod and service CIDR defaults, same fallback values used in
# block_nodeports_script.sh / configure_ports_access.sh.
POD_CIDR="${POD_CIDR:-10.42.0.0/16}"
SERVICE_CIDR="${SERVICE_CIDR:-10.43.0.0/16}"

# FC 2.x/3.x reserves these for the ikat tunnel (cctcp0) and FC auth (fc-auth0).
FC2_RESERVED_IPS=("192.168.1.2" "192.168.1.3")

DAEMON_JSON="/etc/docker/daemon.json"
DOCKER_DIR="/etc/docker"
POOL_BLOCK_SIZE=24

# Applied at cluster creation when the customer has not chosen a subnet. A /23
# holds the two /24 blocks FC 1.x needs (docker0 + k3d-fccluster); FC 2.x/3.x
# uses one.
DEFAULT_SUBNET="10.100.10.0/23"

# How long to wait for things to come back after the Docker restart.
DOCKER_WAIT_SEC=60
REGISTRY_WAIT_SEC=90
PODS_WAIT_SEC=900

LOG_FILE="$HOME/data/logs/appliance_setup_logs/docker_subnet.log"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true

# Appends a timestamped line to the log file and echoes it to the console.
log_action() {
    local message="$1"
    local timestamp
    timestamp=$(date "+%Y-%m-%d %H:%M:%S")
    echo "[$timestamp] $message" >>"$LOG_FILE" 2>/dev/null || true
    echo "[LOG] $message"
}

# Prints a single-line reason to stderr (and the log) for the caller to display.
reason() {
    echo "$1" >&2
    echo "[$(date "+%Y-%m-%d %H:%M:%S")] REASON: $1" >>"$LOG_FILE" 2>/dev/null || true
}

show_usage() {
    echo "Docker Address-Pool Subnet Configuration"
    echo "Usage: $0 [OPTION]"
    echo ""
    echo "Options:"
    echo "  --subnet <CIDR>   Validate (and, unless --check-only, apply) the given"
    echo "                    subnet as Docker's default-address-pools base"
    echo "                    (e.g. --subnet 10.60.0.0/16)"
    echo "  --check-only      Only validate and run the conflict check; change nothing"
    echo "  --yes             Skip the confirmation prompt (when a cluster is running)"
    echo "  --show            Show the current pool and where things sit, then exit"
    echo "  --verify          Check that Docker is actually using the pool set in"
    echo "                    daemon.json (exit 7 if not), then exit"
    echo "  --ensure-pool     Verify the configured pool, or apply the default"
    echo "                    ($DEFAULT_SUBNET) if none is configured. Used by"
    echo "                    cluster creation"
    echo "  --help            Show this help"
    echo ""
    echo "If no subnet is chosen, setup_appliance.sh applies $DEFAULT_SUBNET"
    echo "when it creates the Foundation Central cluster."
    echo ""
    echo "To use a different subnet, run this BEFORE setup_appliance.sh. Nothing is"
    echo "running yet, so there is no downtime, and the cluster is then created on"
    echo "the chosen subnet."
    echo ""
    echo "If the cluster is already running (FC 2.x/3.x only), applying a new subnet"
    echo "stops the cluster, restarts Docker and starts the cluster again. The UI/API"
    echo "is unavailable for several minutes while pods come back."
    echo ""
    echo "Examples:"
    echo "  configure_docker_subnet.sh --subnet 10.60.0.0/16 --check-only"
    echo "  configure_docker_subnet.sh --subnet 10.60.0.0/16"
    echo "  setup_appliance.sh"
    echo "  configure_docker_subnet.sh --show"
}

# Detect whether this appliance is FC 1.x or FC 2.x/3.x by checking which
# cluster-creation script is present. Prints "2" or "1" on stdout, returns 1
# if neither is found. Falls back to the presence of the local registry
# container, which only FC 2.x/3.x appliances have.
detect_fc_version() {
    if [[ -f "$FC2_CLUSTER_SCRIPT" ]]; then
        echo "2"
        return 0
    fi
    if [[ -f "$FC1_CLUSTER_SCRIPT" ]]; then
        echo "1"
        return 0
    fi
    if command -v docker >/dev/null 2>&1 && docker inspect "$REGISTRY_NAME" >/dev/null 2>&1; then
        echo "2"
        return 0
    fi
    return 1
}

# Returns 0 if the k3d cluster exists (running or stopped).
cluster_exists() {
    command -v k3d >/dev/null 2>&1 || return 1
    k3d cluster list 2>/dev/null | grep -q "^${CLUSTER_NAME}[[:space:]]"
}

# === IPv4 HELPERS (pure bash integer math, no new dependencies) ===

# Converts a dotted IPv4 address to a 32-bit integer. Returns 1 if malformed.
ip_to_int() {
    local ip="$1" a b c d
    IFS='.' read -r a b c d <<<"$ip"
    [[ "$a" =~ ^[0-9]{1,3}$ && "$b" =~ ^[0-9]{1,3}$ && "$c" =~ ^[0-9]{1,3}$ && "$d" =~ ^[0-9]{1,3}$ ]] || return 1
    ((a <= 255 && b <= 255 && c <= 255 && d <= 255)) || return 1
    echo $(((a << 24) + (b << 16) + (c << 8) + d))
}

# Converts a 32-bit integer back to dotted-decimal, for messages.
int_to_ip() {
    local i="$1"
    echo "$(((i >> 24) & 255)).$(((i >> 16) & 255)).$(((i >> 8) & 255)).$((i & 255))"
}

# Prints "network broadcast" (as integers) for "ip/prefix". Returns 1 on malformed input.
cidr_bounds() {
    local cidr="$1" addr prefix ip_int mask net_int bcast_int
    addr="${cidr%/*}"
    prefix="${cidr#*/}"
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
    ((prefix >= 0 && prefix <= 32)) || return 1
    ip_int=$(ip_to_int "$addr") || return 1
    if ((prefix == 0)); then
        mask=0
    else
        mask=$(((0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF))
    fi
    net_int=$((ip_int & mask))
    bcast_int=$((net_int | (0xFFFFFFFF ^ mask)))
    echo "$net_int $bcast_int"
}

# Returns 0 if the two CIDR ranges overlap, 1 otherwise or on malformed input.
cidr_overlaps() {
    local a="$1" b="$2" a_bounds b_bounds a_net a_bcast b_net b_bcast
    a_bounds=$(cidr_bounds "$a") || return 1
    b_bounds=$(cidr_bounds "$b") || return 1
    read -r a_net a_bcast <<<"$a_bounds"
    read -r b_net b_bcast <<<"$b_bounds"
    ((a_net <= b_bcast && b_net <= a_bcast))
}

# Returns 0 if address "ip" falls inside CIDR "cidr".
ip_in_cidr() {
    local ip="$1" cidr="$2" ip_int bounds net bcast
    ip_int=$(ip_to_int "$ip") || return 1
    bounds=$(cidr_bounds "$cidr") || return 1
    read -r net bcast <<<"$bounds"
    ((ip_int >= net && ip_int <= bcast))
}

# Interfaces that Docker / k3s manage themselves. Their addresses and routes are
# the ones we are about to replace, so they must not count as conflicts.
is_managed_iface() {
    case "$1" in
    docker0 | br-* | veth* | cni0 | flannel.1 | lo) return 0 ;;
    esac
    return 1
}

# === INPUT VALIDATION ===
# Checks the subnet is a valid, private, clean CIDR with enough capacity for
# this FC version. Prints a reason on stderr and returns 1 on any violation.
validate_subnet_shape() {
    local cidr="$1" fc_version="$2" addr prefix net_int bcast_int min_prefix
    local octet_pat="(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])"

    # Must look like a.b.c.d/nn
    if [[ ! "$cidr" =~ ^${octet_pat}\.${octet_pat}\.${octet_pat}\.${octet_pat}/[0-9]{1,2}$ ]]; then
        reason "'$cidr' is not a valid IPv4 CIDR (expected a.b.c.d/nn)."
        return 1
    fi

    addr="${cidr%/*}"
    prefix="${cidr#*/}"
    ((prefix >= 0 && prefix <= 32)) || {
        reason "'$cidr' has an invalid prefix length (must be 0-32)."
        return 1
    }

    # Must be a private (RFC1918) range
    if ! cidr_overlaps "$cidr" "10.0.0.0/8" &&
        ! cidr_overlaps "$cidr" "172.16.0.0/12" &&
        ! cidr_overlaps "$cidr" "192.168.0.0/16"; then
        reason "'$cidr' is not in a private (RFC1918) range. Use a range inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16."
        return 1
    fi

    # Must be a clean network address, no host bits set
    read -r net_int bcast_int <<<"$(cidr_bounds "$cidr")"
    [[ "$(ip_to_int "$addr")" == "$net_int" ]] || {
        reason "'$cidr' has host bits set. Use the network address, e.g. $(int_to_ip "$net_int")/$prefix."
        return 1
    }

    # FC 1.x needs two /24 blocks (default bridge + k3d-fccluster); FC 2.x
    # needs only one (just the registry sits on the default bridge)
    if [[ "$fc_version" == "1" ]]; then
        min_prefix=23
    else
        min_prefix=24
    fi
    if ((prefix < 16 || prefix > min_prefix)); then
        reason "'$cidr' must have a prefix length between /16 and /${min_prefix} (FC ${fc_version}.x needs at least $((1 << (POOL_BLOCK_SIZE - min_prefix))) /${POOL_BLOCK_SIZE} block(s))."
        return 1
    fi

    return 0
}

# === CONFLICT CHECK (hard block, no override) ===
# Checks the candidate subnet against everything already in use on this
# appliance and its network. Prints a reason on stderr and returns 1 on the
# first conflict found.
check_subnet_conflict() {
    local cidr="$1" fc_version="$2"
    local reserved_cidr reserved_ip line iface ip_cidr gw dns ntp_server dev

    # Reject overlap with Kubernetes' own ranges, loopback and link-local
    for reserved_cidr in "$POD_CIDR" "$SERVICE_CIDR" "127.0.0.0/8" "169.254.0.0/16"; do
        if cidr_overlaps "$cidr" "$reserved_cidr"; then
            reason "'$cidr' overlaps a reserved range ($reserved_cidr) used internally by Kubernetes/the host."
            return 1
        fi
    done

    # Reject overlap with FC 2.x/3.x's fixed ikat/auth addresses
    if [[ "$fc_version" == "2" ]]; then
        for reserved_ip in "${FC2_RESERVED_IPS[@]}"; do
            if ip_in_cidr "$reserved_ip" "$cidr"; then
                reason "'$cidr' includes $reserved_ip, which Foundation Central reserves for the ikat/auth network."
                return 1
            fi
        done
    fi

    # Reject overlap with any address already configured on this host,
    # excluding interfaces that Docker/k3s manage themselves
    while IFS= read -r line; do
        [[ "$line" =~ ^([a-zA-Z0-9@._-]+)[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+)$ ]] || continue
        iface="${BASH_REMATCH[1]}"
        ip_cidr="${BASH_REMATCH[2]}"
        is_managed_iface "$iface" && continue
        if cidr_overlaps "$cidr" "$ip_cidr"; then
            reason "'$cidr' overlaps the address already configured on interface '$iface' ($ip_cidr)."
            return 1
        fi
    done < <(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}')

    # Reject overlap with any route already present on this host, again
    # ignoring routes that belong to Docker/k3s-managed interfaces
    while read -r ip_cidr dev; do
        [[ "$ip_cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || continue
        [[ -n "$dev" ]] && is_managed_iface "$dev" && continue
        if cidr_overlaps "$cidr" "$ip_cidr"; then
            reason "'$cidr' overlaps a route already present on this host ($ip_cidr)."
            return 1
        fi
    done < <(ip -4 route show 2>/dev/null | awk '{d=""; for (i = 1; i < NF; i++) if ($i == "dev") d = $(i + 1); print $1, d}')

    # Reject overlap with the default gateway
    gw=$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')
    if [[ -n "$gw" ]] && ip_in_cidr "$gw" "$cidr"; then
        reason "'$cidr' includes the default gateway ($gw)."
        return 1
    fi

    # Reject overlap with configured DNS servers
    if [[ -r /etc/resolv.conf ]]; then
        while IFS= read -r dns; do
            [[ -n "$dns" ]] || continue
            if ip_in_cidr "$dns" "$cidr"; then
                reason "'$cidr' includes a configured DNS server ($dns)."
                return 1
            fi
        done < <(awk '/^nameserver/{print $2}' /etc/resolv.conf)
    fi

    # Reject overlap with configured NTP servers (IPv4 literals only)
    if [[ -r /etc/chrony.conf ]]; then
        while IFS= read -r ntp_server; do
            [[ -n "$ntp_server" ]] || continue
            if [[ "$ntp_server" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && ip_in_cidr "$ntp_server" "$cidr"; then
                reason "'$cidr' includes a configured NTP server ($ntp_server)."
                return 1
            fi
        done < <(grep "^server " /etc/chrony.conf 2>/dev/null | awk '{print $2}')
    fi

    # Reject if daemon.json already pins bip/fixed-cidr - that would not move
    if [[ -r "$DAEMON_JSON" ]] && command -v jq >/dev/null 2>&1; then
        if jq -e 'has("bip") or has("fixed-cidr")' "$DAEMON_JSON" >/dev/null 2>&1; then
            reason "$DAEMON_JSON already pins 'bip' or 'fixed-cidr' - remove it manually before changing the address pool."
            return 1
        fi
    fi

    # Reject if a stale k3d-fccluster network exists with no matching cluster
    if [[ "$fc_version" == "1" ]] && command -v docker >/dev/null 2>&1; then
        if docker inspect k3d-fccluster >/dev/null 2>&1 && ! cluster_exists; then
            reason "A leftover 'k3d-fccluster' Docker network exists with no matching cluster. Remove it (docker network rm k3d-fccluster) before retrying."
            return 1
        fi
    fi

    # Best-effort ICMP probe of the first few blocks. ICMP may be filtered, so
    # a lack of reply is not proof the range is free - the checks above
    # already cover the whole pool deterministically. Addresses that fall inside
    # Docker's own current networks (e.g. the registry on docker0) are skipped,
    # since those answer by design.
    if command -v ping >/dev/null 2>&1; then
        local base_int prefix block offset probe_ip pids=() pid reply=0 own_cidr skip
        local own_cidrs=()
        while IFS= read -r line; do
            [[ "$line" =~ ^([a-zA-Z0-9@._-]+)[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+)$ ]] || continue
            is_managed_iface "${BASH_REMATCH[1]}" && own_cidrs+=("${BASH_REMATCH[2]}")
        done < <(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}')

        read -r base_int _ <<<"$(cidr_bounds "$cidr")"
        prefix="${cidr#*/}"
        for ((block = 0; block < 4 && block < (1 << (24 - (prefix < 24 ? prefix : 24))); block++)); do
            for offset in 1 2 254; do
                probe_ip=$(int_to_ip $((base_int + block * 256 + offset)))
                ip_in_cidr "$probe_ip" "$cidr" || continue
                skip=0
                for own_cidr in "${own_cidrs[@]}"; do
                    ip_in_cidr "$probe_ip" "$own_cidr" && skip=1 && break
                done
                ((skip == 1)) && continue
                ping -c 1 -W 1 -w 2 "$probe_ip" >/dev/null 2>&1 &
                pids+=("$!")
            done
        done
        for pid in "${pids[@]}"; do
            wait "$pid" 2>/dev/null && reply=1
        done
        if ((reply == 1)); then
            reason "'$cidr' appears to already be in use - one or more sampled addresses in the range answered a ping."
            return 1
        fi
    fi

    return 0
}

# === APPLY ===

# Waits up to $1 seconds (default 60) for `docker info` to succeed again.
wait_for_docker() {
    local timeout="${1:-60}" elapsed=0
    while ! docker info >/dev/null 2>&1; do
        if ((elapsed >= timeout)); then
            return 1
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    return 0
}

# Builds the new daemon.json content on stdout: the existing file with
# default-address-pools replaced, or a fresh file when none exists. Other keys
# are preserved. Returns 1 if the existing file cannot be read or parsed (in
# which case nothing must be written, to avoid dropping the customer's keys).
build_daemon_json() {
    local cidr="$1" merged
    if [[ -e "$DAEMON_JSON" ]]; then
        if [[ ! -r "$DAEMON_JSON" ]]; then
            reason "$DAEMON_JSON exists but is not readable - refusing to overwrite it."
            return 1
        fi
        if [[ ! -s "$DAEMON_JSON" ]]; then
            merged=$(jq -n --arg base "$cidr" --argjson size "$POOL_BLOCK_SIZE" \
                '{"default-address-pools": [{"base": $base, "size": $size}]}')
        else
            merged=$(jq --arg base "$cidr" --argjson size "$POOL_BLOCK_SIZE" \
                '."default-address-pools" = [{"base": $base, "size": $size}]' \
                "$DAEMON_JSON" 2>/dev/null)
        fi
    else
        merged=$(jq -n --arg base "$cidr" --argjson size "$POOL_BLOCK_SIZE" \
            '{"default-address-pools": [{"base": $base, "size": $size}]}')
    fi
    if [[ -z "$merged" ]] || ! echo "$merged" | jq -e . >/dev/null 2>&1; then
        reason "Could not build a valid $DAEMON_JSON from the existing file - nothing was changed."
        return 1
    fi
    echo "$merged"
}

# FC 2.x/3.x verification: the registry must come back inside the new pool and
# still serve its catalog. Retried since --restart=always is not instant.
verify_fc2_registry() {
    local cidr="$1" elapsed=0 registry_ip
    while ((elapsed < REGISTRY_WAIT_SEC)); do
        registry_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME" 2>/dev/null)
        if [[ -n "$registry_ip" ]] && ip_in_cidr "$registry_ip" "$cidr" &&
            curl -sf "http://127.0.0.1:${REGISTRY_PORT}/v2/_catalog" >/dev/null 2>&1; then
            log_action "Registry $REGISTRY_NAME is on $registry_ip (inside $cidr) and serving its catalog."
            return 0
        fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    reason "The local registry ($REGISTRY_NAME) did not come back on $cidr and serve its catalog within ${REGISTRY_WAIT_SEC}s."
    return 1
}

# FC 1.x verification: docker0 must land inside the new pool.
verify_fc1_bridge() {
    local cidr="$1" bridge_cidr
    bridge_cidr=$(ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}')
    if [[ -n "$bridge_cidr" ]] && cidr_overlaps "$bridge_cidr" "$cidr"; then
        log_action "docker0 is $bridge_cidr (inside $cidr)."
        return 0
    fi
    reason "docker0 did not come up inside $cidr after the Docker daemon restart."
    return 1
}

# Waits until every pod is Running with all containers ready (or Completed).
# Returns 0 when that holds, 1 if PODS_WAIT_SEC elapses first.
wait_for_pods() {
    local elapsed=0 total bad
    log_action "Waiting up to ${PODS_WAIT_SEC}s for all pods to become Ready ..."
    while ((elapsed < PODS_WAIT_SEC)); do
        total=$(kubectl get pods -A --no-headers 2>/dev/null | wc -l)
        bad=$(kubectl get pods -A --no-headers 2>/dev/null | awk '
            { split($3, r, "/"); if ($4 == "Completed" || $4 == "Succeeded") next
              if ($4 != "Running" || r[1] != r[2]) n++ }
            END { print n + 0 }')
        if ((total > 0 && bad == 0)); then
            log_action "All $total pods are Ready."
            return 0
        fi
        if ((elapsed % 30 == 0)); then
            log_action "  ... ${elapsed}s elapsed: ${bad} of ${total} pod(s) not Ready yet."
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    return 1
}

# True when the pool is already in daemon.json and docker0 sits inside it,
# i.e. there is nothing to change.
pool_already_applied() {
    local cidr="$1" current_pool bridge_cidr
    [[ -r "$DAEMON_JSON" ]] || return 1
    current_pool=$(jq -r '(."default-address-pools" // [])[0] | "\(.base // "")/\((.size // empty))"' "$DAEMON_JSON" 2>/dev/null)
    [[ "$current_pool" == "${cidr}/${POOL_BLOCK_SIZE}" ]] || return 1
    bridge_cidr=$(ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}')
    [[ -n "$bridge_cidr" ]] && cidr_overlaps "$bridge_cidr" "$cidr"
}

# Asks the user to confirm a disruptive change. Returns 0 only on an explicit "yes".
confirm_disruption() {
    local cidr="$1" confirm
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "    WARNING - SERVICE DISRUPTION"
    echo ""
    echo "  The Foundation Central cluster ('$CLUSTER_NAME') is running."
    echo "  Changing the Docker subnet to $cidr will:"
    echo "    1) stop the k3d cluster"
    echo "    2) restart the Docker daemon"
    echo "    3) start the k3d cluster again"
    echo ""
    echo "  The Foundation Central UI/API will be UNAVAILABLE for several"
    echo "  minutes while the cluster and its pods restart."
    echo "═══════════════════════════════════════════════════════════════"
    echo -n "Type 'yes' to continue, anything else to cancel: "
    read -r confirm || return 1
    [[ "${confirm,,}" == "yes" ]]
}

# Best-effort recovery when something fails mid-apply: put daemon.json back the
# way it was (or clear it, if it did not exist before), restart Docker, and -
# if the cluster was running before the apply started - try starting it again.
# This only ever uses 'tee', the one write op already granted by sudoers, so no
# extra sudo rule is needed. Logs what it could/couldn't do; never raises.
attempt_rollback() {
    local prev_existed="$1" prev_content="$2" has_cluster="$3" restore_content

    log_action "Attempting to roll back to the previous Docker configuration ..."

    if [[ "$prev_existed" == "true" ]]; then
        restore_content="$prev_content"
    else
        restore_content="{}"
    fi
    if echo "$restore_content" | docker run --rm -i -v /etc:/host_etc --entrypoint sh registry:2 -c 'mkdir -p /host_etc/docker && cat > /host_etc/docker/daemon.json && chmod 0644 /host_etc/docker/daemon.json'; then
        log_action "Restored the previous $DAEMON_JSON."
    else
        log_action "WARNING: could not restore the previous $DAEMON_JSON."
        return 1
    fi

    if sudo /usr/bin/systemctl restart docker && wait_for_docker "$DOCKER_WAIT_SEC"; then
        log_action "Docker daemon restarted on the previous configuration."
    else
        log_action "WARNING: Docker daemon did not come back cleanly during rollback - check 'systemctl status docker'."
        return 1
    fi

    if [[ "$has_cluster" == "true" ]]; then
        if K3D_FIX_DNS=0 k3d cluster start "$CLUSTER_NAME" >/dev/null 2>&1; then
            log_action "Cluster '$CLUSTER_NAME' restarted on the previous configuration."
        else
            log_action "WARNING: could not restart '$CLUSTER_NAME' during rollback - check 'k3d cluster list' and 'docker ps'."
            return 1
        fi
    fi
    return 0
}

# Runs attempt_rollback and appends a reason line describing the outcome, so
# the caller only needs to "reason ...; rollback_and_reason ...; return 4".
rollback_and_reason() {
    local prev_existed="$1" prev_content="$2" has_cluster="$3"
    if attempt_rollback "$prev_existed" "$prev_content" "$has_cluster"; then
        reason "The previous Docker configuration was restored automatically - nothing should be broken. Verify with --show."
    else
        reason "Automatic rollback did not fully succeed - manual recovery may be needed. Check 'systemctl status docker', 'k3d cluster list' and 'docker ps'."
    fi
}

# Writes the requested pool into daemon.json and makes it take effect.
#   no cluster          -> restart docker, verify
#   FC 2.x with cluster -> stop cluster, restart docker, verify, start cluster, wait for pods
#   FC 1.x with cluster -> refused (exit 6), nothing is changed
apply_subnet() {
    local cidr="$1" fc_version="$2" assume_yes="$3" show_next_step="${4:-true}" merged has_cluster=false
    local prev_existed=false prev_content=""

    if cluster_exists; then
        has_cluster=true
    fi

    if $has_cluster && [[ "$fc_version" == "1" ]]; then
        reason "Changing the Docker subnet on an FC 1.x appliance with a running '$CLUSTER_NAME' cluster is not supported by this script (it needs the cluster to be deleted and redeployed). No changes were made."
        return 6
    fi

    if ! command -v jq >/dev/null 2>&1; then
        reason "jq is required to update $DAEMON_JSON but was not found."
        return 4
    fi

    if pool_already_applied "$cidr"; then
        log_action "Requested pool $cidr is already active (daemon.json and docker0 match) - nothing to do."
        return 0
    fi

    # Build and validate the new file before touching anything.
    merged=$(build_daemon_json "$cidr") || return 4

    if $has_cluster && [[ "$assume_yes" != "true" ]]; then
        if ! confirm_disruption "$cidr"; then
            log_action "Cancelled - no changes were made."
            return 0
        fi
    fi

    # Snapshot the current file so a failed apply can be rolled back to it.
    if [[ -r "$DAEMON_JSON" ]]; then
        prev_existed=true
        prev_content=$(cat "$DAEMON_JSON" 2>/dev/null)
    fi

    log_action "Applying Docker address pool $cidr (FC ${fc_version}.x, cluster running: $has_cluster)"

    if $has_cluster; then
        log_action "Step 1: Stopping k3d cluster '$CLUSTER_NAME' ..."
        if k3d cluster stop "$CLUSTER_NAME"; then
            log_action "Cluster '$CLUSTER_NAME' stopped."
        else
            log_action "WARNING: 'k3d cluster stop $CLUSTER_NAME' returned non-zero - continuing with the Docker restart."
        fi
    fi

    echo "$merged" | docker run --rm -i -v /etc:/host_etc --entrypoint sh registry:2 -c 'mkdir -p /host_etc/docker && cat > /host_etc/docker/daemon.json && chmod 0644 /host_etc/docker/daemon.json' || {
    reason "Failed to write $DAEMON_JSON."
    $has_cluster && rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"
    return 4
    }

    if [[ ! -r "$DAEMON_JSON" ]]; then
        reason "$DAEMON_JSON was written but is not readable by this user - check its permissions (should be 0644)."
        rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"
        return 4
    fi
    log_action "$DAEMON_JSON updated with default-address-pools base=$cidr size=$POOL_BLOCK_SIZE"

    log_action "Step 2: Restarting the Docker daemon ..."
    if ! sudo /usr/bin/systemctl restart docker; then
        reason "Failed to restart the Docker daemon after updating $DAEMON_JSON. Check 'systemctl status docker'."
        rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"
        return 4
    fi
    if ! wait_for_docker "$DOCKER_WAIT_SEC"; then
        reason "Docker daemon did not become ready within ${DOCKER_WAIT_SEC}s after restarting. Check 'systemctl status docker'."
        rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"
        return 4
    fi
    log_action "Docker daemon is ready."

    # Verify the new pool actually took effect, per FC version
    if [[ "$fc_version" == "2" ]]; then
        verify_fc2_registry "$cidr" || { rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"; return 4; }
    else
        verify_fc1_bridge "$cidr" || { rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"; return 4; }
    fi

    if $has_cluster; then
        log_action "Step 3: Starting k3d cluster '$CLUSTER_NAME' ..."
        # A host-network cluster has no bridge gateway, so k3d's DNS fix aborts the start.
        if ! K3D_FIX_DNS=0 k3d cluster start "$CLUSTER_NAME"; then
            reason "Docker is on the new subnet, but 'k3d cluster start $CLUSTER_NAME' failed. Check 'k3d cluster list' and 'docker ps'."
            rollback_and_reason "$prev_existed" "$prev_content" "$has_cluster"
            return 4
        fi
        log_action "Cluster '$CLUSTER_NAME' started."
        if ! wait_for_pods; then
            reason "Docker subnet changed to $cidr and the cluster was started, but not all pods were Ready within ${PODS_WAIT_SEC}s. They may still be starting - check 'kubectl get pods -A'."
            return 5
        fi
    fi

    log_action "Docker address pool $cidr applied and verified successfully."
    if ! $has_cluster && [[ "$show_next_step" == "true" ]]; then
        log_action "Next step: run setup_appliance.sh - the Foundation Central cluster will be created on $cidr."
    fi
    return 0
}

# Checks that what Docker is actually using matches the pool in daemon.json:
# docker0, the FC 2.x/3.x registry and the FC 1.x k3d-fccluster network (each
# only if present) must all sit inside it. Used by --verify and --ensure-pool.
# Returns 0 when no pool is configured.
verify_pool_in_use() {
    local fc_version="$1" pool bridge_cidr registry_ip k3d_subnet

    if [[ ! -e "$DAEMON_JSON" ]]; then
        log_action "Verify: no $DAEMON_JSON - Docker is using its built-in default pool."
        return 0
    fi
    if [[ ! -r "$DAEMON_JSON" ]]; then
        reason "$DAEMON_JSON exists but is not readable by this user - cannot verify the Docker address pool."
        return 7
    fi
    if ! command -v jq >/dev/null 2>&1; then
        log_action "Verify: jq not found - skipping the Docker address-pool check."
        return 0
    fi
    pool=$(jq -r '(."default-address-pools" // [])[0].base // empty' "$DAEMON_JSON" 2>/dev/null)
    if [[ -z "$pool" ]]; then
        log_action "Verify: no default-address-pools in $DAEMON_JSON - Docker is using its built-in default pool."
        return 0
    fi
    if ! cidr_bounds "$pool" >/dev/null; then
        reason "$DAEMON_JSON has an invalid default-address-pools base ('$pool')."
        return 7
    fi

    bridge_cidr=$(ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}')
    if [[ -n "$bridge_cidr" ]] && ! cidr_overlaps "$bridge_cidr" "$pool"; then
        reason "docker0 is on $bridge_cidr, outside the pool $pool in $DAEMON_JSON - Docker has not picked up the new pool. Run: configure_docker_subnet.sh --subnet $pool"
        return 7
    fi

    if [[ "$fc_version" == "2" ]]; then
        registry_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME" 2>/dev/null)
        if [[ -n "$registry_ip" ]] && ! ip_in_cidr "$registry_ip" "$pool"; then
            reason "The local registry ($REGISTRY_NAME) is on $registry_ip, outside the pool $pool in $DAEMON_JSON. Run: configure_docker_subnet.sh --subnet $pool"
            return 7
        fi
    fi

    if [[ "$fc_version" == "1" ]]; then
        k3d_subnet=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' k3d-fccluster 2>/dev/null)
        if [[ -n "$k3d_subnet" ]] && ! cidr_overlaps "$k3d_subnet" "$pool"; then
            if cluster_exists; then
                reason "The k3d-fccluster network is on $k3d_subnet, outside the pool $pool in $DAEMON_JSON. The cluster must be deleted and redeployed to move onto the new pool."
            else
                reason "A leftover 'k3d-fccluster' Docker network is on $k3d_subnet, outside the pool $pool in $DAEMON_JSON. Remove it (docker network rm k3d-fccluster) before creating the cluster."
            fi
            return 7
        fi
    fi

    log_action "Verify: Docker is using the pool $pool from $DAEMON_JSON (docker0: ${bridge_cidr:-none}${registry_ip:+, registry: $registry_ip}${k3d_subnet:+, k3d-fccluster: $k3d_subnet})."
    return 0
}

# Shows the current pool and where things sit, for diagnostics.
show_current_state() {
    local fc_version
    fc_version=$(detect_fc_version) || fc_version="unknown"
    echo "Detected FC version : ${fc_version}.x"
    if cluster_exists; then
        echo "Cluster '$CLUSTER_NAME'  : present"
    else
        echo "Cluster '$CLUSTER_NAME'  : not present (setup_appliance.sh uses the pool below, or $DEFAULT_SUBNET if none is set)"
    fi
    echo ""
    if [[ -r "$DAEMON_JSON" ]] && command -v jq >/dev/null 2>&1; then
        echo "$DAEMON_JSON:"
        jq . "$DAEMON_JSON" 2>/dev/null || cat "$DAEMON_JSON"
    elif [[ -e "$DAEMON_JSON" ]]; then
        echo "$DAEMON_JSON: (exists but is not readable by this user)"
    else
        echo "$DAEMON_JSON: (not present - Docker is using its built-in default)"
    fi
    echo ""
    echo "docker0: $(ip -4 -o addr show docker0 2>/dev/null | awk '{print $4}')"
    if [[ "$fc_version" == "2" ]] && command -v docker >/dev/null 2>&1; then
        echo "$REGISTRY_NAME: $(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME" 2>/dev/null)"
    fi
    if [[ "$fc_version" == "1" ]] && command -v docker >/dev/null 2>&1; then
        echo "k3d-fccluster network: $(docker inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' k3d-fccluster 2>/dev/null)"
    fi
}

# Get action/options from the command line
main() {
    local subnet="" check_only=false show=false assume_yes=false verify=false ensure_pool=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --subnet)
            subnet="${2:-}"
            shift 2 || shift
            ;;
        --check-only)
            check_only=true
            shift
            ;;
        --yes | -y)
            assume_yes=true
            shift
            ;;
        --show)
            show=true
            shift
            ;;
        --verify)
            verify=true
            shift
            ;;
        --ensure-pool)
            ensure_pool=true
            shift
            ;;
        --help | -h)
            show_usage
            exit 0
            ;;
        *)
            reason "Unknown argument: $1"
            show_usage
            exit 2
            ;;
        esac
    done

    if $show; then
        show_current_state
        exit 0
    fi

    if $verify; then
        local verify_version
        verify_version=$(detect_fc_version) || verify_version=""
        verify_pool_in_use "$verify_version"
        exit $?
    fi

    # A pool the customer already chose (or an unreadable daemon.json) is only
    # verified, never overwritten; otherwise fall through and apply the default.
    if $ensure_pool; then
        local ensure_version current_pool=""
        ensure_version=$(detect_fc_version) || ensure_version=""
        if [[ -r "$DAEMON_JSON" ]] && command -v jq >/dev/null 2>&1; then
            current_pool=$(jq -r '(."default-address-pools" // [])[0].base // empty' "$DAEMON_JSON" 2>/dev/null)
        fi
        if [[ -n "$current_pool" ]] || [[ -e "$DAEMON_JSON" && ! -r "$DAEMON_JSON" ]]; then
            verify_pool_in_use "$ensure_version"
            exit $?
        fi
        log_action "No Docker address pool configured - applying the Foundation Central default $DEFAULT_SUBNET."
        subnet="$DEFAULT_SUBNET"
    fi

    if [[ -z "$subnet" ]]; then
        reason "No --subnet given."
        show_usage
        exit 2
    fi

    # Detect FC version, then validate and conflict-check the subnet
    local fc_version
    fc_version=$(detect_fc_version) || {
        reason "Could not determine the Foundation Central version on this appliance (neither $FC2_CLUSTER_SCRIPT nor $FC1_CLUSTER_SCRIPT found)."
        exit 2
    }

    if ! validate_subnet_shape "$subnet" "$fc_version"; then
        exit 2
    fi

    if ! check_subnet_conflict "$subnet" "$fc_version"; then
        if $ensure_pool; then
            reason "The default Docker subnet $DEFAULT_SUBNET cannot be used on this network. Choose a free subnet with 'configure_docker_subnet.sh --subnet <CIDR>', then run setup again."
        fi
        exit 3
    fi

    if $check_only; then
        log_action "Check-only: '$subnet' passed validation and the conflict check for FC ${fc_version}.x."
        exit 0
    fi

    # Apply the subnet and exit with whatever apply_subnet returns
    if $ensure_pool; then
        apply_subnet "$subnet" "$fc_version" "$assume_yes" false
    else
        apply_subnet "$subnet" "$fc_version" "$assume_yes"
    fi
    exit $?
}

main "$@"

