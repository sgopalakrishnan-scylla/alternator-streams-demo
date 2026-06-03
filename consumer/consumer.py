#!/usr/bin/env python3
"""
DynamoDB Streams consumer for ScyllaDB Alternator.

Polls every shard of the demo table's stream and appends consumed
records to /app/data/stream.log.

NOTE — Alternator streams differ from DynamoDB in two key ways:
  • The number of shards is significantly larger.
  • There is a ~10-second delay (default) before events appear.
This consumer handles both by iterating all shards in a loop.
"""

import json
import os
import sys
import time
import traceback
from datetime import datetime, timezone

import boto3

# ── Ensure dummy AWS credentials exist ────────────────────────────────────────
os.environ.setdefault("AWS_ACCESS_KEY_ID", "dummy")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "dummy")
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")

# ── Environment ───────────────────────────────────────────────────────────────
SEED       = os.environ.get("SCYLLA_SEED", "scylla-node1")
PORT       = int(os.environ.get("ALT_PORT", "8000"))
TABLE_NAME = os.environ.get("TABLE_NAME", "demo_stream_table")
STREAM_LOG = "/app/data/stream.log"
POLL_INTERVAL = 3          # seconds between poll cycles
MAX_RUNTIME   = 600        # stop after 10 minutes

ENDPOINT = f"http://{SEED}:{PORT}"


# ── Helpers ───────────────────────────────────────────────────────────────────
def ts_now():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def get_stream_arn(ddb_client):
    """Wait until the table exists & has a stream ARN."""
    print("[consumer] Waiting for table & stream ARN …", flush=True)
    for _ in range(120):
        try:
            desc = ddb_client.describe_table(TableName=TABLE_NAME)
            arn = desc["Table"].get("LatestStreamArn")
            if arn:
                print(f"[consumer] StreamArn = {arn}", flush=True)
                return arn
        except Exception:
            pass
        time.sleep(1)
    print("[consumer] Could not obtain StreamArn.", flush=True)
    sys.exit(1)


def get_all_shards(streams_client, stream_arn):
    """Paginate through DescribeStream to collect every shard."""
    shards = []
    last_shard = None
    while True:
        kwargs = {"StreamArn": stream_arn, "Limit": 100}
        if last_shard:
            kwargs["ExclusiveStartShardId"] = last_shard
        resp = streams_client.describe_stream(**kwargs)
        desc = resp["StreamDescription"]
        new_shards = desc.get("Shards", [])
        shards.extend(new_shards)
        last_shard = desc.get("LastEvaluatedShardId")
        if not last_shard:
            break
    return shards


# ── Main consumer loop ────────────────────────────────────────────────────────
def main():
    ddb = boto3.client(
        "dynamodb",
        endpoint_url=ENDPOINT,
        region_name="us-east-1",
        aws_access_key_id="dummy",
        aws_secret_access_key="dummy",
    )

    streams = boto3.client(
        "dynamodbstreams",
        endpoint_url=ENDPOINT,
        region_name="us-east-1",
        aws_access_key_id="dummy",
        aws_secret_access_key="dummy",
    )

    stream_arn = get_stream_arn(ddb)

    # Initialise header for the log
    with open(STREAM_LOG, "w") as f:
        f.write("consumed_at|event_type|pk|sk|seq|payload\n")

    # Build iterators — use TRIM_HORIZON to catch everything from the start
    shards = get_all_shards(streams, stream_arn)
    print(f"[consumer] Found {len(shards)} shard(s). Starting poll loop …", flush=True)

    shard_iterators = {}  # shard_id → iterator
    for s in shards:
        sid = s["ShardId"]
        try:
            resp = streams.get_shard_iterator(
                StreamArn=stream_arn,
                ShardId=sid,
                ShardIteratorType="TRIM_HORIZON",
            )
            shard_iterators[sid] = resp["ShardIterator"]
        except Exception as exc:
            print(f"[consumer] Skipping shard {sid}: {exc}", flush=True)

    total_consumed = 0
    start = time.time()

    while time.time() - start < MAX_RUNTIME:
        new_events = 0

        # Re-discover shards periodically (new ones may appear)
        if int(time.time() - start) % 30 == 0:
            try:
                fresh = get_all_shards(streams, stream_arn)
                for s in fresh:
                    sid = s["ShardId"]
                    if sid not in shard_iterators:
                        try:
                            resp = streams.get_shard_iterator(
                                StreamArn=stream_arn,
                                ShardId=sid,
                                ShardIteratorType="TRIM_HORIZON",
                            )
                            shard_iterators[sid] = resp["ShardIterator"]
                        except Exception:
                            pass
            except Exception:
                pass

        dead_shards = []

        for sid, iterator in list(shard_iterators.items()):
            if iterator is None:
                dead_shards.append(sid)
                continue
            try:
                resp = streams.get_records(ShardIterator=iterator, Limit=100)
            except Exception as exc:
                # Iterator may have expired; mark for re-init
                dead_shards.append(sid)
                continue

            records = resp.get("Records", [])
            next_iter = resp.get("NextShardIterator")

            if next_iter:
                shard_iterators[sid] = next_iter
            else:
                dead_shards.append(sid)

            if records:
                with open(STREAM_LOG, "a") as f:
                    for rec in records:
                        event_type = rec.get("eventName", "?")

                        # Extract key fields from the NewImage (or Keys)
                        img = rec.get("dynamodb", {}).get("NewImage", {})
                        keys = rec.get("dynamodb", {}).get("Keys", {})

                        pk  = (img.get("pk") or keys.get("pk", {})).get("S", "?")
                        sk  = (img.get("sk") or keys.get("sk", {})).get("S", "?")
                        seq = img.get("seq", {}).get("N", "?")
                        payload = img.get("payload", {}).get("S", "?")

                        line = f"{ts_now()}|{event_type}|{pk}|{sk}|{seq}|{payload}\n"
                        f.write(line)
                        f.flush()
                        new_events += 1

        # Remove dead/closed shards
        for sid in dead_shards:
            shard_iterators.pop(sid, None)

        total_consumed += new_events
        if new_events:
            print(f"[consumer]   +{new_events} events  (total: {total_consumed})", flush=True)

        time.sleep(POLL_INTERVAL)

    print(f"[consumer] Finished. Total events consumed: {total_consumed}", flush=True)
    # Keep alive so container doesn't exit
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        err = traceback.format_exc()
        print(f"[consumer] FATAL:\n{err}", file=sys.stderr, flush=True)
        # Write error to stream log so dashboard shows it
        with open(STREAM_LOG, "a") as f:
            f.write(f"CONSUMER ERROR: {err}\n")
        while True:
            time.sleep(3600)
