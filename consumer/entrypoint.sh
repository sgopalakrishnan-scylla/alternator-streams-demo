#!/usr/bin/env bash
# =============================================================================
#  Entrypoint for the consumer container.
#  Starts three background processes:
#    1. Web server   – serves the dashboard on :8080
#    2. Inserter     – creates the table & inserts records via Alternator LB
#    3. Consumer     – polls DynamoDB Streams and writes to stream.log
# =============================================================================

set -euo pipefail

echo "╔════════════════════════════════════════════════════╗"
echo "║  ScyllaDB Alternator Streams — Consumer Container  ║"
echo "╚════════════════════════════════════════════════════╝"
echo ""
echo "  SCYLLA_SEED   = ${SCYLLA_SEED:-scylla-node1}"
echo "  SCYLLA_NODES  = ${SCYLLA_NODES:-scylla-node1}"
echo "  TABLE_NAME    = ${TABLE_NAME:-demo_stream_table}"
echo "  RECORD_COUNT  = ${RECORD_COUNT:-500}"
echo ""

mkdir -p /app/data

# ── 1. Web server (always runs) ──────────────────────────────────────────────
python3 /app/webserver.py &
WEB_PID=$!
echo "[entrypoint] webserver  PID=${WEB_PID}"

# Give the web server a moment to bind
sleep 1

# ── 2. Inserter (creates table, inserts records, then idles) ─────────────────
python3 /app/inserter.py &
INSERT_PID=$!
echo "[entrypoint] inserter   PID=${INSERT_PID}"

# ── 3. Streams consumer (starts polling immediately; waits for table inside) ──
python3 /app/consumer.py &
CONSUMER_PID=$!
echo "[entrypoint] consumer   PID=${CONSUMER_PID}"

echo ""
echo "[entrypoint] All processes launched. Dashboard → http://0.0.0.0:8080"
echo ""

# ── Wait for any child to exit; restart if it crashes ─────────────────────────
wait -n || true

echo "[entrypoint] A child process exited. Keeping container alive …"
# Keep container running so the user can still browse the dashboard
tail -f /dev/null
