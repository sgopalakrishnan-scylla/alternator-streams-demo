#!/usr/bin/env bash
# =============================================================================
#  ScyllaDB Alternator 3-Node Cluster + Streams Consumer Demo
#  ─────────────────────────────────────────────────────────────
#  • Pulls the latest ScyllaDB Docker image
#  • Creates a bridge network "alternator-bridge"
#  • Boots a 3-node Alternator cluster (port 8000 each)
#  • Builds & starts a "consumer" container that:
#       – Inserts 500 records via the Alternator client-side load balancer
#       – Simultaneously logs each insert to a file with nanosecond timestamps
#       – Polls DynamoDB Streams and writes consumed events to a separate file
#       – Serves a self-refreshing web dashboard on http://localhost:8080
# =============================================================================

set -euo pipefail

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[ OK ]${RESET}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
section() { echo -e "\n${BOLD}${CYAN}══════════════════════════════════════════════════════════════${RESET}"
            echo -e "${BOLD}${CYAN}  $*${RESET}"
            echo -e "${BOLD}${CYAN}══════════════════════════════════════════════════════════════${RESET}"; }

# ── OS Detection ─────────────────────────────────────────────────────────────
# Detects the host OS and sets flags that control networking behaviour.
#
# Key issue: on macOS (and Windows with Docker Desktop), the Docker VM
# isolates bridge networks — the host CANNOT reach container bridge IPs
# like 172.18.0.x directly.  On native Linux the host CAN.
#
# Flags set:
#   HOST_OS                   – "linux" | "macos" | "wsl-desktop" | "wsl-native" | "windows"
#   HOST_CAN_REACH_BRIDGE     – "true" if the host can curl bridge IPs
#   NEEDS_PORT_FORWARD        – "true" if we must -p forward a port for host CLI access
#   DOCKER_GID_FLAG           – extra docker-run flag needed on some Linux setups
# ─────────────────────────────────────────────────────────────────────────────
detect_os() {
    HOST_OS="unknown"
    HOST_CAN_REACH_BRIDGE="true"
    NEEDS_PORT_FORWARD="false"
    DOCKER_GID_FLAG=""

    case "$(uname -s)" in
        Darwin)
            HOST_OS="macos"
            HOST_CAN_REACH_BRIDGE="false"
            NEEDS_PORT_FORWARD="true"
            ;;
        Linux)
            HOST_OS="linux"
            # WSL with Docker Desktop shares the Desktop VM — bridge IPs unreachable
            if grep -qi microsoft /proc/version 2>/dev/null; then
                if docker info 2>/dev/null | grep -qi "docker desktop"; then
                    HOST_OS="wsl-desktop"
                    HOST_CAN_REACH_BRIDGE="false"
                    NEEDS_PORT_FORWARD="true"
                else
                    HOST_OS="wsl-native"
                    # Native Docker in WSL — bridge IPs reachable
                fi
            fi
            ;;
        MINGW*|MSYS*|CYGWIN*)
            HOST_OS="windows"
            HOST_CAN_REACH_BRIDGE="false"
            NEEDS_PORT_FORWARD="true"
            ;;
    esac

    echo ""
    echo -e "${BOLD}${CYAN}  ── Platform Detection ──${RESET}"
    info "Host OS            : ${HOST_OS} ($(uname -s) $(uname -m))"
    info "Docker             : $(docker --version 2>/dev/null | head -1 || echo 'not found')"

    if [[ "$HOST_CAN_REACH_BRIDGE" == "true" ]]; then
        success "Bridge IPs reachable from host"
        info "  AWS CLI examples will use bridge IPs directly (e.g. 172.x.x.x:8000)"
    else
        warn "Bridge IPs NOT reachable from host (Docker Desktop VM)"
        warn "  Port ${ALT_PORT} on node1 will be forwarded → localhost:${ALT_PORT}"
        info "  AWS CLI examples will use http://localhost:${ALT_PORT}"
    fi
    echo ""
}

detect_os

# ── Config ────────────────────────────────────────────────────────────────────
NETWORK="alternator-bridge"
SCYLLA_IMAGE="scylladb/scylla:2026.2.0-rc1"
NODE1="scylla-node1"
NODE2="scylla-node2"
NODE3="scylla-node3"
CONSUMER="alternator-consumer"
ALT_PORT=8000
WEB_PORT=8080
TABLE_NAME="demo_stream_table"
RECORD_COUNT=500

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# =============================================================================
section "Minimum Requirements"
# =============================================================================
echo -e "${BOLD}${CYAN}"
cat << 'REQBANNER'
  ┌──────────────────────────────────────────────────────────────────┐
  │                                                                  │
  │   CLUSTER ONLY  (3-node Alternator)                              │
  │   ─────────────────────────────────                              │
  │     CPU      : 4 cores  (3 × --smp 1  + Docker overhead)        │
  │     RAM      : 2 GB min (3 × 512 MB + Docker runtime)           │
  │     Disk     : ~1.5 GB  (ScyllaDB image + container layers)     │
  │     Docker   : 20.10+  with at least 2.5 GB allocated           │
  │     Network  : Bridge driver (default)                           │
  │                                                                  │
  │   FULL STREAMS DEMO  (cluster + consumer container)              │
  │   ──────────────────────────────────────────────                  │
  │     CPU      : 4 cores  (cluster + consumer Python processes)    │
  │     RAM      : 2.5 GB min (cluster + consumer ~256 MB)          │
  │     Disk     : ~2 GB   (ScyllaDB + Python image + log data)     │
  │     Docker   : 20.10+  with at least 3 GB allocated             │
  │     Network  : Bridge driver + port 8080 free for dashboard     │
  │     Browser  : Any modern browser for the live dashboard         │
  │                                                                  │
  │   macOS / Docker Desktop users:                                  │
  │     Increase Docker Desktop memory to at least 3 GB via          │
  │     Settings → Resources → Memory.  The default 2 GB may        │
  │     cause nodes to be OOM-killed silently.                       │
  │                                                                  │
  └──────────────────────────────────────────────────────────────────┘
REQBANNER
echo -e "${RESET}"

# ── Pre-flight checks ────────────────────────────────────────────────────────
DOCKER_OK="true"

if ! command -v docker &>/dev/null; then
    echo -e "  ${RED}✗ Docker not found in PATH${RESET}"
    DOCKER_OK="false"
else
    echo -e "  ${GREEN}✓ Docker: $(docker --version 2>/dev/null | head -1)${RESET}"
fi

if ! docker info &>/dev/null; then
    echo -e "  ${RED}✗ Docker daemon not running or permission denied${RESET}"
    DOCKER_OK="false"
else
    echo -e "  ${GREEN}✓ Docker daemon is running${RESET}"
    # Report available memory
    DOCKER_MEM=$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo "0")
    if [[ -n "$DOCKER_MEM" ]] && [[ "$DOCKER_MEM" != "0" ]]; then
        DOCKER_MEM_GB=$(awk "BEGIN { printf \"%.1f\", ${DOCKER_MEM} / 1073741824 }")
        echo -e "  ${CYAN}ℹ Docker total memory: ${DOCKER_MEM_GB} GB${RESET}"
        if awk "BEGIN { exit (${DOCKER_MEM} < 2684354560) ? 0 : 1 }"; then
            echo -e "  ${YELLOW}⚠ Less than 2.5 GB — the cluster may struggle${RESET}"
            if [[ "$HOST_OS" == "macos" ]] || [[ "$HOST_OS" == "wsl-desktop" ]]; then
                echo -e "  ${YELLOW}  → Docker Desktop → Settings → Resources → increase Memory${RESET}"
            fi
        fi
    fi
fi

if ! curl --version &>/dev/null; then
    echo -e "  ${YELLOW}⚠ curl not found — health checks will rely on docker exec only${RESET}"
else
    echo -e "  ${GREEN}✓ curl available${RESET}"
fi

echo ""

if [[ "$DOCKER_OK" == "false" ]]; then
    echo -e "${RED}  Docker is required. Please install it and try again.${RESET}"
    echo -e "${RED}  https://docs.docker.com/get-docker/${RESET}"
    exit 1
fi

info "Continuing in 5 seconds … (Ctrl+C to abort)"
for i in 5 4 3 2 1; do
    printf "\r  ${CYAN}%d …${RESET}  " "$i"
    sleep 1
done
printf "\r          \r"

# =============================================================================
section "ScyllaDB Alternator Demo — Choose a Mode"
# =============================================================================
echo -e "${BOLD}${CYAN}"
cat << 'MENU'
  ┌────────────────────────────────────────────────────────────┐
  │                                                            │
  │   1)  Cluster Only                                         │
  │       Start a 3-node Alternator cluster.                   │
  │       Use AWS CLI against the cluster directly.            │
  │       No streams, no consumer container.                   │
  │                                                            │
  │   2)  Full Streams Demo                                    │
  │       Start a 3-node cluster + consumer container.         │
  │       Bulk insert 500 records via client-side LB.          │
  │       DynamoDB Streams consumer + live web dashboard.      │
  │                                                            │
  └────────────────────────────────────────────────────────────┘
MENU
echo -e "${RESET}"

while true; do
    read -rp "$(echo -e "${CYAN}Enter choice [1 or 2]:${RESET} ")" DEMO_MODE
    case "$DEMO_MODE" in
        1) DEMO_MODE="cluster"; break ;;
        2) DEMO_MODE="streams"; break ;;
        *) echo -e "${YELLOW}  Please enter 1 or 2.${RESET}" ;;
    esac
done

echo ""
if [[ "$DEMO_MODE" == "cluster" ]]; then
    info "Mode: Cluster Only"
else
    info "Mode: Full Streams Demo"
fi

# ── Cleanup helper ────────────────────────────────────────────────────────────
cleanup() {
    warn "Tearing down previous demo artefacts (if any) …"
    for c in "$CONSUMER" "$NODE3" "$NODE2" "$NODE1"; do
        docker rm -f "$c" 2>/dev/null || true
    done
    docker network rm "$NETWORK" 2>/dev/null || true
}

wait_for_cql() {
    # Stage 1: wait for the CQL native transport (ScyllaDB starts this first)
    local name=$1 max=90 i=0
    info "  ⏳ Waiting for ${name} CQL transport …"
    until docker exec "$name" cqlsh -e "SELECT key FROM system.local" >/dev/null 2>&1; do
        i=$((i+1))
        if [[ $i -ge $max ]]; then
            echo -e "\n${RED}[ERR]  ${name} CQL did not start in ${max}s${RESET}"
            echo "       Logs: docker logs ${name}"
            exit 1
        fi
        printf '.'
        sleep 1
    done
    echo ""
    success "  ${name} CQL is up"
}

wait_for_alternator() {
    # Stage 2: wait for Alternator to bind on ALT_PORT.
    # Probes via the container's HOSTNAME through Docker bridge DNS —
    # NOT localhost — to prove the port is reachable over the bridge.
    local name=$1 max=${2:-120} i=0
    info "  ⏳ Waiting for ${name} Alternator on port ${ALT_PORT} (bridge-routed, timeout ${max}s) …"
    until docker exec "$name" bash -c "echo > /dev/tcp/${name}/${ALT_PORT}" 2>/dev/null; do
        i=$((i+1))
        if [[ $i -ge $max ]]; then
            echo -e "\n${RED}[ERR]  ${name} Alternator port ${ALT_PORT} not reachable via bridge after ${max}s${RESET}"
            echo "       Logs: docker logs ${name}"
            exit 1
        fi
        printf '.'
        sleep 1
    done
    echo ""
    success "  ${name} Alternator port ${ALT_PORT} is OPEN (verified via bridge DNS → ${name})"
}

wait_for_node() {
    local name=$1
    local alt_timeout=${2:-120}
    wait_for_cql "$name"
    wait_for_alternator "$name" "$alt_timeout"
}

# ── Bridge-IP helper ─────────────────────────────────────────────────────────
# Returns the container's IP address on the alternator-bridge network.
get_bridge_ip() {
    local name=$1
    docker inspect -f "{{(index .NetworkSettings.Networks \"${NETWORK}\").IPAddress}}" "$name"
}

# ── /etc/hosts injection helper ──────────────────────────────────────────────
# Appends a hostname→IP mapping into a running container's /etc/hosts.
# Docker user-defined bridge DNS already resolves container names, but
# explicit /etc/hosts entries guarantee resolution even if the embedded
# DNS is slow or the container runtime strips entries on restart.
inject_host_entry() {
    local target_container=$1  # container whose /etc/hosts we modify
    local hostname=$2
    local ip=$3
    docker exec -u root "$target_container" bash -c \
        "grep -q '${ip}.*${hostname}' /etc/hosts 2>/dev/null || echo '${ip}  ${hostname}' >> /etc/hosts"
    info "    /etc/hosts in ${target_container}: ${ip}  ${hostname}"
}

# =============================================================================
section "STEP 0 – Cleanup"
# =============================================================================
cleanup

# =============================================================================
section "STEP 1 – Pull latest ScyllaDB image"
# =============================================================================
info "docker pull ${SCYLLA_IMAGE}"
docker pull "$SCYLLA_IMAGE"
success "Image pulled."

# =============================================================================
section "STEP 2 – Create bridge network: ${NETWORK}"
# =============================================================================
docker network create --driver bridge "$NETWORK"
success "Network '${NETWORK}' created."

# =============================================================================
section "STEP 3 – Start 3-node Alternator cluster"
# =============================================================================

# ── Node 1 (seed) ────────────────────────────────────────────────────────────
info "Starting ${NODE1} (seed) …"

# On macOS / Docker Desktop, bridge IPs are unreachable from the host.
# Forward port 8000 on node1 so the user can run AWS CLI from their terminal.
PORT_FWD_FLAG=""
if [[ "$NEEDS_PORT_FORWARD" == "true" ]]; then
    PORT_FWD_FLAG="-p ${ALT_PORT}:${ALT_PORT}"
    info "  macOS/Docker Desktop detected → forwarding :${ALT_PORT} to localhost"
fi

docker run \
    --name "$NODE1" \
    --hostname "$NODE1" \
    --network "$NETWORK" \
    ${PORT_FWD_FLAG} \
    -d \
    "$SCYLLA_IMAGE" \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --developer-mode 1 \
    --seeds "$NODE1" \
    --alternator-port="$ALT_PORT" \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=false \
    --alternator-warn-authorization=true \
    --experimental-features=alternator-streams

# Node1 is the seed and the first to boot — give it 150s for Alternator
wait_for_node "$NODE1" 150

NODE1_IP=$(get_bridge_ip "$NODE1")
success "  ${NODE1} bridge IP = ${NODE1_IP}"

# ── Node 2 ────────────────────────────────────────────────────────────────────
info "Starting ${NODE2} …"
docker run \
    --name "$NODE2" \
    --hostname "$NODE2" \
    --network "$NETWORK" \
    --add-host="${NODE1}:${NODE1_IP}" \
    -d \
    "$SCYLLA_IMAGE" \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --developer-mode 1 \
    --seeds "$NODE1" \
    --alternator-port="$ALT_PORT" \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=false \
    --alternator-warn-authorization=true \
    --experimental-features=alternator-streams

wait_for_node "$NODE2" 120

NODE2_IP=$(get_bridge_ip "$NODE2")
success "  ${NODE2} bridge IP = ${NODE2_IP}"

# Cross-inject: node1 learns about node2, node2 already knows node1 via --add-host
inject_host_entry "$NODE1" "$NODE2" "$NODE2_IP"

# ── Node 3 ────────────────────────────────────────────────────────────────────
info "Starting ${NODE3} …"
docker run \
    --name "$NODE3" \
    --hostname "$NODE3" \
    --network "$NETWORK" \
    --add-host="${NODE1}:${NODE1_IP}" \
    --add-host="${NODE2}:${NODE2_IP}" \
    -d \
    "$SCYLLA_IMAGE" \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --developer-mode 1 \
    --seeds "$NODE1" \
    --alternator-port="$ALT_PORT" \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=false \
    --alternator-warn-authorization=true \
    --experimental-features=alternator-streams

wait_for_node "$NODE3" 120

NODE3_IP=$(get_bridge_ip "$NODE3")
success "  ${NODE3} bridge IP = ${NODE3_IP}"

# Cross-inject: node1 and node2 learn about node3
inject_host_entry "$NODE1" "$NODE3" "$NODE3_IP"
inject_host_entry "$NODE2" "$NODE3" "$NODE3_IP"

# ── Verify /etc/hosts on all nodes ───────────────────────────────────────────
info "Verifying /etc/hosts entries across the cluster …"
for node in "$NODE1" "$NODE2" "$NODE3"; do
    echo -e "  ${CYAN}${node}:${RESET}"
    docker exec "$node" grep -E "scylla-node" /etc/hosts | sed 's/^/    /'
done

# ── Cross-node bridge connectivity test ──────────────────────────────────────
info "Testing cross-node Alternator reachability over the bridge …"
docker exec "$NODE2" bash -c "echo > /dev/tcp/${NODE1}/${ALT_PORT}" 2>/dev/null \
    && success "  ${NODE2} → ${NODE1}:${ALT_PORT} ✓" \
    || warn "  ${NODE2} → ${NODE1}:${ALT_PORT} FAILED"
docker exec "$NODE3" bash -c "echo > /dev/tcp/${NODE1}/${ALT_PORT}" 2>/dev/null \
    && success "  ${NODE3} → ${NODE1}:${ALT_PORT} ✓" \
    || warn "  ${NODE3} → ${NODE1}:${ALT_PORT} FAILED"
docker exec "$NODE1" bash -c "echo > /dev/tcp/${NODE3}/${ALT_PORT}" 2>/dev/null \
    && success "  ${NODE1} → ${NODE3}:${ALT_PORT} ✓" \
    || warn "  ${NODE1} → ${NODE3}:${ALT_PORT} FAILED"

info "Verifying cluster membership …"
sleep 5
docker exec "$NODE1" nodetool status
success "3-node Alternator cluster is UP (bridge network only, no host port forwarding)."

# =============================================================================
#  MODE-SPECIFIC STEPS
# =============================================================================

if [[ "$DEMO_MODE" == "streams" ]]; then

    # =========================================================================
    section "STEP 4 – Build consumer container"
    # =========================================================================
    info "Building consumer image from ${SCRIPT_DIR}/consumer …"
    docker build -t alternator-consumer-img "${SCRIPT_DIR}/consumer"
    success "Consumer image built."

    # =========================================================================
    section "STEP 5 – Launch consumer container"
    # =========================================================================
    info "Starting consumer: inserts → ${TABLE_NAME}, streams consumer, web UI on :${WEB_PORT}"
    docker run \
        --name "$CONSUMER" \
        --hostname "$CONSUMER" \
        --network "$NETWORK" \
        --add-host="${NODE1}:${NODE1_IP}" \
        --add-host="${NODE2}:${NODE2_IP}" \
        --add-host="${NODE3}:${NODE3_IP}" \
        -p "${WEB_PORT}:8080" \
        -e SCYLLA_SEED="$NODE1" \
        -e SCYLLA_NODES="${NODE1},${NODE2},${NODE3}" \
        -e ALT_PORT="$ALT_PORT" \
        -e TABLE_NAME="$TABLE_NAME" \
        -e RECORD_COUNT="$RECORD_COUNT" \
        -e AWS_ACCESS_KEY_ID="dummy" \
        -e AWS_SECRET_ACCESS_KEY="dummy" \
        -e AWS_DEFAULT_REGION="us-east-1" \
        -d \
        alternator-consumer-img

    success "Consumer container started."

    # Inject consumer's IP back into all ScyllaDB nodes (full mesh)
    CONSUMER_IP=$(get_bridge_ip "$CONSUMER")
    inject_host_entry "$NODE1" "$CONSUMER" "$CONSUMER_IP"
    inject_host_entry "$NODE2" "$CONSUMER" "$CONSUMER_IP"
    inject_host_entry "$NODE3" "$CONSUMER" "$CONSUMER_IP"
    info "Verifying consumer /etc/hosts …"
    docker exec "$CONSUMER" grep -E "scylla-node" /etc/hosts | sed 's/^/    /'

fi  # end streams mode

# =============================================================================
section "READY"
# =============================================================================

# ── Mode-specific banner ─────────────────────────────────────────────────────
echo -e "${BOLD}${GREEN}"
if [[ "$DEMO_MODE" == "cluster" ]]; then
    if [[ "$HOST_CAN_REACH_BRIDGE" == "true" ]]; then
cat << EOF
  ┌────────────────────────────────────────────────────────────┐
  │                                                            │
  │   ScyllaDB Alternator 3-Node Cluster  (${HOST_OS})
  │                                                            │
  │   Bridge network: alternator-bridge                        │
  │     • ${NODE1}  (seed)    ${NODE1_IP}:${ALT_PORT}
  │     • ${NODE2}            ${NODE2_IP}:${ALT_PORT}
  │     • ${NODE3}            ${NODE3_IP}:${ALT_PORT}
  │     Auth: warn mode · /etc/hosts: cross-injected           │
  │                                                            │
  └────────────────────────────────────────────────────────────┘
EOF
    else
cat << EOF
  ┌────────────────────────────────────────────────────────────┐
  │                                                            │
  │   ScyllaDB Alternator 3-Node Cluster  (${HOST_OS})
  │                                                            │
  │   Bridge network: alternator-bridge                        │
  │     • ${NODE1}  (seed)    → localhost:${ALT_PORT}
  │     • ${NODE2}            (bridge only)
  │     • ${NODE3}            (bridge only)
  │     Auth: warn mode · /etc/hosts: cross-injected           │
  │     Port forward: node1 :${ALT_PORT} → localhost:${ALT_PORT}
  │                                                            │
  └────────────────────────────────────────────────────────────┘
EOF
    fi
else
    if [[ "$HOST_CAN_REACH_BRIDGE" == "true" ]]; then
cat << EOF
  ┌────────────────────────────────────────────────────────────┐
  │                                                            │
  │   ScyllaDB Alternator Streams Demo  (${HOST_OS})
  │                                                            │
  │   Bridge network: alternator-bridge                        │
  │     • ${NODE1}  (seed)    ${NODE1_IP}:${ALT_PORT}
  │     • ${NODE2}            ${NODE2_IP}:${ALT_PORT}
  │     • ${NODE3}            ${NODE3_IP}:${ALT_PORT}
  │     Auth: warn mode · /etc/hosts: cross-injected           │
  │                                                            │
  │   Consumer: ${RECORD_COUNT} records via LB · Streams · Dashboard
  │   Dashboard: http://localhost:${WEB_PORT}
  │                                                            │
  └────────────────────────────────────────────────────────────┘
EOF
    else
cat << EOF
  ┌────────────────────────────────────────────────────────────┐
  │                                                            │
  │   ScyllaDB Alternator Streams Demo  (${HOST_OS})
  │                                                            │
  │   Bridge network: alternator-bridge                        │
  │     • ${NODE1}  (seed)    → localhost:${ALT_PORT}
  │     • ${NODE2}            (bridge only)
  │     • ${NODE3}            (bridge only)
  │     Auth: warn mode · /etc/hosts: cross-injected           │
  │     Port forward: node1 :${ALT_PORT} → localhost:${ALT_PORT}
  │                                                            │
  │   Consumer: ${RECORD_COUNT} records via LB · Streams · Dashboard
  │   Dashboard: http://localhost:${WEB_PORT}
  │                                                            │
  └────────────────────────────────────────────────────────────┘
EOF
    fi
fi
echo -e "${RESET}"

# ── AWS CLI Examples (printed in BOTH modes) ─────────────────────────────────
echo -e "${BOLD}${CYAN}┌──────────────────────────────────────────────────────────────────────────────┐${RESET}"
echo -e "${BOLD}${CYAN}│  AWS CLI Examples                                                            │${RESET}"
echo -e "${BOLD}${CYAN}└──────────────────────────────────────────────────────────────────────────────┘${RESET}"
echo ""

if [[ "$HOST_CAN_REACH_BRIDGE" == "true" ]]; then
    EP="http://${NODE1_IP}:${ALT_PORT}"
    echo -e "${YELLOW}  # Cluster nodes reachable via bridge IPs (Linux — direct access):${RESET}"
    echo -e "  #   ${NODE1}  →  ${GREEN}http://${NODE1_IP}:${ALT_PORT}${RESET}"
    echo -e "  #   ${NODE2}  →  ${GREEN}http://${NODE2_IP}:${ALT_PORT}${RESET}"
    echo -e "  #   ${NODE3}  →  ${GREEN}http://${NODE3_IP}:${ALT_PORT}${RESET}"
    echo -e "  #"
    echo -e "  #   Pick any node as --endpoint-url. Examples below use node1."
else
    EP="http://localhost:${ALT_PORT}"
    echo -e "${YELLOW}  # macOS / Docker Desktop — bridge IPs not reachable from host.${RESET}"
    echo -e "${YELLOW}  # Node1 is forwarded to localhost:${ALT_PORT}:${RESET}"
    echo -e "  #   ${NODE1}  →  ${GREEN}http://localhost:${ALT_PORT}${RESET}  (port-forwarded)"
    echo -e "  #   ${NODE2}  →  bridge only (${NODE2_IP}:${ALT_PORT})"
    echo -e "  #   ${NODE3}  →  bridge only (${NODE3_IP}:${ALT_PORT})"
    echo -e "  #"
    echo -e "  #   All examples below use localhost:${ALT_PORT} (routes to node1)."
fi

echo -e "  #"
echo -e "  #   For production, use the Alternator client-side load balancer"
echo -e "  #   to distribute requests across all nodes automatically:"
echo -e "  #   ${CYAN}https://github.com/scylladb/alternator-load-balancing${RESET}"
echo ""
echo -e "${YELLOW}  # Set dummy credentials (Alternator auth is in warn mode):${RESET}"
echo "  export AWS_ACCESS_KEY_ID=dummy"
echo "  export AWS_SECRET_ACCESS_KEY=dummy"
echo ""

echo -e "${BOLD}  ── Create a table ──${RESET}"
echo -e "${GREEN}  aws dynamodb create-table \\\\${RESET}"
echo -e "      --endpoint-url ${EP} \\\\${RESET}"
echo -e "      --region us-east-1 \\\\${RESET}"
echo -e "      --table-name my_test_table \\\\${RESET}"
echo -e "      --attribute-definitions \\\\${RESET}"
echo -e "          AttributeName=pk,AttributeType=S \\\\${RESET}"
echo -e "          AttributeName=sk,AttributeType=S \\\\${RESET}"
echo -e "      --key-schema \\\\${RESET}"
echo -e "          AttributeName=pk,KeyType=HASH \\\\${RESET}"
echo -e "          AttributeName=sk,KeyType=RANGE \\\\${RESET}"
echo -e "      --billing-mode PAY_PER_REQUEST"
echo ""

echo -e "${BOLD}  ── Put an item ──${RESET}"
echo -e "${GREEN}  aws dynamodb put-item \\\\${RESET}"
echo -e "      --endpoint-url ${EP} \\\\${RESET}"
echo -e "      --region us-east-1 \\\\${RESET}"
echo -e "      --table-name my_test_table \\\\${RESET}"
echo -e "      --item '{\"pk\":{\"S\":\"user-001\"},\"sk\":{\"S\":\"2025-01-01\"},\"name\":{\"S\":\"Alice\"}}'"
echo ""

echo -e "${BOLD}  ── Get an item ──${RESET}"
echo -e "${GREEN}  aws dynamodb get-item \\\\${RESET}"
echo -e "      --endpoint-url ${EP} \\\\${RESET}"
echo -e "      --region us-east-1 \\\\${RESET}"
echo -e "      --table-name my_test_table \\\\${RESET}"
echo -e "      --key '{\"pk\":{\"S\":\"user-001\"},\"sk\":{\"S\":\"2025-01-01\"}}'"
echo ""

echo -e "${BOLD}  ── Scan the table ──${RESET}"
echo -e "${GREEN}  aws dynamodb scan \\\\${RESET}"
echo -e "      --endpoint-url ${EP} \\\\${RESET}"
echo -e "      --region us-east-1 \\\\${RESET}"
echo -e "      --table-name my_test_table \\\\${RESET}"
echo -e "      --output table"
echo ""

echo -e "${BOLD}  ── List tables ──${RESET}"
echo -e "${GREEN}  aws dynamodb list-tables \\\\${RESET}"
echo -e "      --endpoint-url ${EP} \\\\${RESET}"
echo -e "      --region us-east-1"
echo ""

echo -e "${BOLD}  ── Delete a table ──${RESET}"
echo -e "${GREEN}  aws dynamodb delete-table \\\\${RESET}"
echo -e "      --endpoint-url ${EP} \\\\${RESET}"
echo -e "      --region us-east-1 \\\\${RESET}"
echo -e "      --table-name my_test_table"
echo ""

if [[ "$HOST_CAN_REACH_BRIDGE" == "true" ]]; then
    echo -e "${BOLD}  ── Target a different node (e.g. node2) ──${RESET}"
    echo -e "${GREEN}  aws dynamodb list-tables \\\\${RESET}"
    echo -e "      --endpoint-url http://${NODE2_IP}:${ALT_PORT} \\\\${RESET}"
    echo -e "      --region us-east-1"
    echo ""
fi

echo -e "${CYAN}──────────────────────────────────────────────────────────────────────────────${RESET}"
echo ""

# ── Useful commands ──────────────────────────────────────────────────────────
echo -e "${CYAN}Useful commands:${RESET}"
echo "  docker exec ${NODE1} nodetool status  # cluster ring status"
echo ""
echo -e "${CYAN}Inspect /etc/hosts on any container:${RESET}"
echo "  docker exec ${NODE1} cat /etc/hosts"
echo ""

if [[ "$DEMO_MODE" == "streams" ]]; then
    echo -e "${CYAN}Streams demo:${RESET}"
    echo "  docker logs -f ${CONSUMER}            # watch insert + consumer logs"
    echo "  docker exec ${CONSUMER} cat /etc/hosts"
    echo ""
fi

echo -e "${CYAN}Check auth-warn log entries:${RESET}"
echo "  docker logs ${NODE1} 2>&1 | grep alternator_enforce_authorization"
echo ""

echo -e "${CYAN}To tear down everything:${RESET}"
if [[ "$DEMO_MODE" == "streams" ]]; then
    echo "  docker rm -f ${CONSUMER} ${NODE3} ${NODE2} ${NODE1}"
else
    echo "  docker rm -f ${NODE3} ${NODE2} ${NODE1}"
fi
echo "  docker network rm ${NETWORK}"
