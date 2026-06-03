#!/usr/bin/env python3
"""
Inserts records into a ScyllaDB Alternator table using the official
client-side load balancer (alternator_lb).  Each record carries a
nanosecond-precision UTC timestamp.  Every insert is simultaneously
appended to /app/data/inserts.log so it can be compared against the
stream-consumer output.
"""

import json
import os
import sys
import time
import traceback
import uuid
from datetime import datetime, timezone

import boto3
import requests

# ── Ensure dummy AWS credentials exist (Alternator ignores them but boto3 needs them) ─
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

STATUS_FILE = "/app/data/inserter_status.log"

# ── Environment ───────────────────────────────────────────────────────────────
SEED          = os.environ.get("SCYLLA_SEED", "scylla-node1")
NODES_CSV     = os.environ.get("SCYLLA_NODES", SEED)
PORT          = int(os.environ.get("ALT_PORT", "8000"))
TABLE_NAME    = os.environ.get("TABLE_NAME", "demo_stream_table")
RECORD_COUNT  = int(os.environ.get("RECORD_COUNT", "500"))
INSERT_LOG    = "/app/data/inserts.log"

NODES = [n.strip() for n in NODES_CSV.split(",") if n.strip()]


# ── Nanosecond-precision UTC timestamp ────────────────────────────────────────
def utc_now_ns() -> str:
    """
    Return a UTC timestamp string precise to nanoseconds.
    Python's datetime only goes to microseconds, so we build
    the fractional part from time.time_ns().
    Format: 2025-05-30T14:23:01.123456789Z
    """
    ns = time.time_ns()
    secs = ns // 1_000_000_000
    nano_frac = ns % 1_000_000_000
    dt = datetime.fromtimestamp(secs, tz=timezone.utc)
    return dt.strftime("%Y-%m-%dT%H:%M:%S") + f".{nano_frac:09d}Z"


# ── Wait for the Alternator cluster to be reachable ───────────────────────────
def wait_for_cluster(timeout=120):
    print(f"[inserter] Waiting for Alternator on {SEED}:{PORT} …", flush=True)
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            r = requests.get(f"http://{SEED}:{PORT}/", timeout=2)
            if r.status_code == 200:
                print("[inserter] Cluster reachable.", flush=True)
                return
        except Exception:
            pass
        time.sleep(1)
    print("[inserter] ERROR – cluster not reachable", flush=True)
    sys.exit(1)


# ── Client-side load-balanced DynamoDB client ─────────────────────────────────
def make_lb_client():
    """
    Try the official ScyllaDB alternator_lb library first.
    Falls back to manual round-robin if the download failed at image build.
    """
    try:
        from alternator_lb import AlternatorLB, Config
        lb = AlternatorLB(Config(nodes=NODES, port=PORT))
        client = lb.new_boto3_dynamodb_client()
        print(f"[inserter] Using AlternatorLB across {NODES}", flush=True)
        return client
    except Exception as exc:
        print(f"[inserter] alternator_lb unavailable ({exc}), falling back to manual round-robin", flush=True)

    # Fallback: simple round-robin wrapper ─────────────────────────────────────
    class RRClient:
        """Thin shim that round-robins put_item across nodes."""
        def __init__(self, nodes, port):
            self._clients = [
                boto3.client(
                    "dynamodb",
                    endpoint_url=f"http://{n}:{port}",
                    region_name="us-east-1",
                    aws_access_key_id="dummy",
                    aws_secret_access_key="dummy",
                )
                for n in nodes
            ]
            self._idx = 0

        def _next(self):
            c = self._clients[self._idx % len(self._clients)]
            self._idx += 1
            return c

        def create_table(self, **kw):
            return self._clients[0].create_table(**kw)

        def describe_table(self, **kw):
            return self._clients[0].describe_table(**kw)

        def put_item(self, **kw):
            return self._next().put_item(**kw)

    return RRClient(NODES, PORT)


# ── Create the table with Streams ─────────────────────────────────────────────
def create_table(client):
    print(f"[inserter] Creating table '{TABLE_NAME}' with DynamoDB Streams …", flush=True)
    try:
        client.create_table(
            TableName=TABLE_NAME,
            AttributeDefinitions=[
                {"AttributeName": "pk", "AttributeType": "S"},
                {"AttributeName": "sk", "AttributeType": "S"},
            ],
            KeySchema=[
                {"AttributeName": "pk", "KeyType": "HASH"},
                {"AttributeName": "sk", "KeyType": "RANGE"},
            ],
            BillingMode="PAY_PER_REQUEST",
            StreamSpecification={
                "StreamEnabled": True,
                "StreamViewType": "NEW_AND_OLD_IMAGES",
            },
        )
    except Exception as e:
        if "ResourceInUseException" in str(type(e).__name__):
            print(f"[inserter] Table already exists, continuing.", flush=True)
        else:
            raise

    # Wait until the table is ACTIVE
    for _ in range(30):
        desc = client.describe_table(TableName=TABLE_NAME)
        status = desc["Table"]["TableStatus"]
        if status == "ACTIVE":
            arn = desc["Table"].get("LatestStreamArn", "N/A")
            print(f"[inserter] Table ACTIVE  |  StreamArn = {arn}", flush=True)
            return arn
        time.sleep(1)
    print("[inserter] Table did not become ACTIVE in time.", flush=True)
    sys.exit(1)


# ── Insert records ────────────────────────────────────────────────────────────
def insert_records(client):
    print(f"[inserter] Inserting {RECORD_COUNT} records …", flush=True)
    with open(INSERT_LOG, "w") as log:
        log.write("seq|pk|sk|timestamp_ns|payload\n")
        log.flush()
        for i in range(1, RECORD_COUNT + 1):
            ts = utc_now_ns()
            pk = f"sensor-{(i % 10):02d}"          # 10 logical partitions
            sk = f"{ts}#{uuid.uuid4().hex[:8]}"     # unique sort key
            payload = f"measurement-{i}"

            item = {
                "pk":      {"S": pk},
                "sk":      {"S": sk},
                "ts":      {"S": ts},
                "seq":     {"N": str(i)},
                "payload": {"S": payload},
            }

            client.put_item(TableName=TABLE_NAME, Item=item)

            # Log in the same order as the insert
            line = f"{i}|{pk}|{sk}|{ts}|{payload}\n"
            log.write(line)
            log.flush()

            if i % 50 == 0:
                print(f"[inserter]   … {i}/{RECORD_COUNT}", flush=True)

    print(f"[inserter] ✓ All {RECORD_COUNT} records inserted. Log → {INSERT_LOG}", flush=True)


# ── Main ──────────────────────────────────────────────────────────────────────
def write_status(msg):
    """Write a status/error message to a file the dashboard can display."""
    with open(STATUS_FILE, "a") as f:
        ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        f.write(f"{ts}  {msg}\n")
        f.flush()
    print(f"[inserter] {msg}", flush=True)

if __name__ == "__main__":
    try:
        write_status("Starting up …")
        write_status(f"SEED={SEED}  NODES={NODES}  PORT={PORT}  TABLE={TABLE_NAME}")
        write_status(f"AWS_ACCESS_KEY_ID={os.environ.get('AWS_ACCESS_KEY_ID','(unset)')}")

        wait_for_cluster()
        write_status("Cluster reachable — creating client")

        client = make_lb_client()
        write_status(f"Client type: {type(client).__name__}")

        # Smoke-test: try a simple list_tables to verify connectivity
        try:
            if hasattr(client, "list_tables"):
                resp = client.list_tables()
                write_status(f"list_tables OK → {resp.get('TableNames', [])}")
            else:
                write_status("Client has no list_tables (RRClient) — will test via create_table")
        except Exception as e:
            write_status(f"list_tables smoke-test failed: {e}")

        stream_arn = create_table(client)
        write_status(f"Table ready — StreamArn={stream_arn}")

        time.sleep(2)       # let Streams initialise
        insert_records(client)
        write_status(f"All {RECORD_COUNT} records inserted successfully.")

    except Exception:
        err = traceback.format_exc()
        write_status(f"FATAL ERROR:\n{err}")
        print(f"[inserter] FATAL:\n{err}", file=sys.stderr, flush=True)

    # Keep the process alive so the container stays up
    print("[inserter] Idling.", flush=True)
    while True:
        time.sleep(3600)
