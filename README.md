# ScyllaDB Alternator 3-Node Streams Demo

A self-contained demo that spins up a **3-node ScyllaDB Alternator cluster** with
DynamoDB Streams enabled, bulk-inserts 500 records using the **official ScyllaDB
client-side load balancer**, and runs a **DynamoDB Streams consumer** — all
observable through a **live-updating web dashboard**.

---

## Architecture

```
┌──────────────────────────────────────────────────────────────────┐
│                    Docker network: alternator-bridge              │
│                                                                  │
│   ┌──────────┐   ┌──────────┐   ┌──────────┐                    │
│   │ scylla-  │   │ scylla-  │   │ scylla-  │  ScyllaDB cluster  │
│   │ node1    │   │ node2    │   │ node3    │  (Alternator:8000)  │
│   │ (seed)   │   │          │   │          │                     │
│   └────┬─────┘   └────┬─────┘   └────┬─────┘                    │
│        │              │              │                           │
│        └──────────┬───┴──────────────┘                           │
│                   │                                              │
│   ┌───────────────┴───────────────────────────────┐              │
│   │         alternator-consumer container          │              │
│   │                                               │              │
│   │  ┌──────────┐  ┌───────────┐  ┌───────────┐  │              │
│   │  │ inserter │  │ consumer  │  │ webserver  │  │              │
│   │  │ (LB →    │  │ (Streams  │  │ :8080      │  │              │
│   │  │  3 nodes)│  │  poller)  │  │ dashboard  │  │              │
│   │  └─────┬────┘  └─────┬────┘  └──────┬────┘  │              │
│   │        │              │              │       │              │
│   │        ▼              ▼              ▼       │              │
│   │   inserts.log    stream.log    HTML+AJAX     │              │
│   └───────────────────────────────────────────────┘              │
│                                                                  │
└──────────────────────────────────────────────────────────────────┘
                         │
                         ▼
               http://localhost:8080   ← You
```

## Prerequisites

- **Docker** (20.10+)
- **curl** (used for health-checks inside the script)
- ~2 GB of free RAM (3 × 512 MB for ScyllaDB + the consumer container)

No AWS account or credentials are needed — everything runs locally.

## Quick Start

```bash
chmod +x alternator-cluster.sh
./alternator-cluster.sh
```

Then open **http://localhost:8080** in your browser.

The dashboard auto-refreshes every 10 seconds and shows:

| Panel (top)     | **Stream Consumer** — events consumed from DynamoDB Streams |
|-----------------|-------------------------------------------------------------|
| Panel (bottom)  | **Insert Log** — records written via the load balancer      |

## What Happens

1. **Cluster boot** — Three ScyllaDB containers join a ring via the seed node.
   Each exposes Alternator on port 8000.

2. **Table creation** — `demo_stream_table` is created with
   `StreamEnabled=true, StreamViewType=NEW_AND_OLD_IMAGES`.

3. **Bulk inserts** — 500 records are inserted using the
   [ScyllaDB Alternator client-side load balancer](https://github.com/scylladb/alternator-load-balancing).
   Requests are distributed across all three nodes. Each record carries a
   nanosecond-precision UTC timestamp (`2025-05-30T14:23:01.123456789Z`).

4. **Streams consumer** — A separate process discovers all stream shards,
   opens `TRIM_HORIZON` iterators, and polls for new records every 3 seconds.
   Alternator streams have a ~10 s default delay, so events appear shortly
   after inserts complete.

5. **Dashboard** — A lightweight Python HTTP server reads both log files and
   serves them as JSON; the HTML page fetches `/api/data` every 10 seconds.

## Timestamps

Python's `datetime` module only provides microsecond precision. To meet the
nanosecond requirement, the inserter uses `time.time_ns()` (true nanosecond
monotonic clock) and formats it as an ISO-8601 string:

```
2025-05-30T14:23:01.123456789Z
                   └─── 9 fractional digits = nanoseconds
```

## Useful Commands

```bash
# Watch all container logs
docker logs -f alternator-consumer

# Cluster ring status
docker exec scylla-node1 nodetool status

# Query via the bridge network (exec into consumer container)
docker exec alternator-consumer python3 -c \
  "import boto3; c=boto3.client('dynamodb',endpoint_url='http://scylla-node1:8000',region_name='us-east-1',aws_access_key_id='x',aws_secret_access_key='x'); print(c.scan(TableName='demo_stream_table',Limit=5))"

# Check auth-warn log entries (dummy credentials trigger WARN logs)
docker logs scylla-node1 2>&1 | grep alternator_enforce_authorization

# Tear down everything
docker rm -f alternator-consumer scylla-node3 scylla-node2 scylla-node1
docker network rm alternator-bridge
```

## Alternator Authorization (Warn Mode)

All three nodes are started with:

```
--alternator-enforce-authorization=false
--alternator-warn-authorization=true
```

This allows every request through (no rejections) but logs a WARN-level
message and increments metrics for each would-be authentication or
authorization failure — useful for auditing before switching to full
enforcement in production.

## Configuration

Environment variables in `alternator-cluster.sh`:

| Variable       | Default | Description                          |
|----------------|---------|--------------------------------------|
| `RECORD_COUNT` | 500     | Number of records to insert          |
| `TABLE_NAME`   | `demo_stream_table` | Alternator table name     |
| `WEB_PORT`     | 8080    | Host port for the dashboard          |

## Known Alternator Streams Differences

- Shard count is **significantly larger** than typical DynamoDB.
- Events appear with a **~10 second delay** (configurable on the server).
- A single `PutItem` may surface as `REMOVE + MODIFY` instead of a single `INSERT`.

See [ScyllaDB Alternator compatibility](https://docs.scylladb.com/stable/alternator/compatibility.html)
for full details.
