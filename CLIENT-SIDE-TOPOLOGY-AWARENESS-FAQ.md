# Alternator Client-Side Load Balancing — Topology Awareness FAQ

A comprehensive FAQ for understanding, configuring, and troubleshooting the
ScyllaDB Alternator client-side load balancer across all supported language stacks.

**Monorepo (legacy):** https://github.com/scylladb/alternator-load-balancing
**License:** Apache 2.0

> **Note on repository migration:** The libraries are being moved from the monorepo
> into dedicated per-language repositories (see [Repository Migration](#repository-migration)
> below). During the transition, some libraries exist in both locations.

---

## Table of Contents

- [General Concepts](#general-concepts)
- [Supported Stacks, Versions & Repositories](#supported-stacks-versions--repositories)
- [Repository Migration](#repository-migration)
- [Official Releases](#official-releases)
- [Node Discovery & the /localnodes API](#node-discovery--the-localnodes-api)
- [Topology Changes — Scaling Out & In](#topology-changes--scaling-out--in)
- [Zone / Rack Awareness](#zone--rack-awareness)
- [Client Configuration & Best Practices](#client-configuration--best-practices)
- [Error Detection, Causes & Solutions](#error-detection-causes--solutions)
- [AWS-Specific Caveats](#aws-specific-caveats)
- [Server-Side Alternatives](#server-side-alternatives)

---

## General Concepts

### Q: Why does Alternator need a client-side load balancer at all?

DynamoDB presents itself to applications as a single endpoint (e.g.,
`http://dynamodb.us-east-1.amazonaws.com`). The AWS SDK is built around this
assumption — one URL, one connection target. ScyllaDB Alternator is a distributed
cluster with many nodes, each capable of handling any request. Without load
balancing, all traffic goes to whichever single node the application's
`endpoint_url` points at, wasting the capacity of every other node.

The client-side load balancer solves this by transparently distributing requests
across all live Alternator nodes while keeping the application code unchanged —
you still use standard AWS SDK calls (`put_item`, `get_item`, `scan`, etc.).

### Q: How is this different from CQL driver topology awareness?

CQL drivers (like the ScyllaDB Python Driver or Java Driver) are inherently
cluster-aware — they discover nodes via the CQL protocol, maintain a connection
pool to each node, and can even be shard-aware (routing requests to the specific
CPU core that owns a partition). The DynamoDB HTTP API has none of this built in.
The Alternator load balancer bridges this gap by adding automatic node discovery
and request distribution on top of the standard AWS SDK.

### Q: Does the load balancer replace the AWS SDK?

No. The load balancer is a thin layer that sits between your application and the
AWS SDK. Your application continues to use `boto3` (Python), the AWS SDK for Java,
the AWS SDK for Go, etc. The load balancer hooks into the SDK's HTTP transport or
endpoint resolution to redirect requests to different nodes on each call.

---

## Supported Stacks, Versions & Repositories

### Q: Which languages and SDKs are supported?

As of mid-2025, the official libraries support **seven programming languages**:

| Language      | AWS SDK                    | Monorepo Directory      | Dedicated Repo                                              | Status          |
|---------------|----------------------------|-------------------------|-------------------------------------------------------------|-----------------|
| **C++**       | AWS SDK for C++            | `cpp/`                  | —                                                           | Available       |
| **C# .NET**   | AWS SDK for .NET           | `csharp/`               | `scylladb/alternator-client-csharp`                         | Available       |
| **Go**        | AWS SDK for Go v2          | `go/` (v2)             | **`scylladb/alternator-client-golang`** (moved here)        | **Recommended** |
| **Go**        | AWS SDK for Go v1          | `go/` (v1)             | —                                                           | Maintained      |
| **Java**      | AWS SDK for Java v1 & v2   | `java/`                 | `scylladb/alternator-client-java`                           | Available       |
| **JavaScript**| AWS SDK for JavaScript     | `javascript/`           | —                                                           | Available       |
| **Python**    | boto3                      | `python/`               | `scylladb/alternator-client-python`                         | Available       |
| **Rust**      | AWS SDK for Rust           | —                       | `scylladb/alternator-client-rust`                           | Planned         |

### Q: Which library should I use for a new project?

- **Python** → `alternator_lb.py` from the monorepo or the dedicated Python repo
- **Go** → **`scylladb/alternator-client-golang`** — this is the new canonical home for Go
- **Java** → The Java library from the monorepo `java/` directory or the dedicated Java repo
- **C# .NET** → `csharp/` directory or the dedicated C# repo
- **Node.js** → `javascript/` directory in the monorepo
- **C++** → `cpp/` directory in the monorepo
- **Rust** → Repo created but library not yet available

If none of these fit your stack, you can implement your own by periodically
calling the `/localnodes` endpoint and rotating through the returned IPs.

---

## Repository Migration

### Q: Are the libraries moving out of the monorepo?

Yes. The Go library has already moved to its own repository. Other languages have
empty or early-stage repos created. The plan is to move all libraries out of the
monorepo over time:

| Repository                                    | Status                                      |
|-----------------------------------------------|---------------------------------------------|
| `scylladb/alternator-load-balancing`          | **Monorepo (legacy)** — still has all code  |
| `scylladb/alternator-client-golang`           | **Active** — Go library lives here now      |
| `scylladb/alternator-client-python`           | Created — migration in progress             |
| `scylladb/alternator-client-java`             | Created — migration in progress             |
| `scylladb/alternator-client-csharp`           | Created — migration in progress             |
| `scylladb/alternator-client-rust`             | Created — new library (not yet available)   |

### Q: Which repository should I clone today?

- **Go** → `https://github.com/scylladb/alternator-client-golang`
- **All others** → `https://github.com/scylladb/alternator-load-balancing` (monorepo)

Watch the dedicated repos for your language — once code moves there, the monorepo
copy will become stale.

---

## Official Releases

### Q: Are there official versioned releases?

Very few libraries have formal releases. Some users have been pulling arbitrary
commits from the monorepo. The notable exceptions:

| Library | Best Version | Published To           | Notes                                    |
|---------|-------------|------------------------|------------------------------------------|
| **Java**| **1.0.4**   | Maven Central          | Use this version for production           |
| **Go**  | **1.0.1**   | GitHub Releases        | Published in the new `alternator-client-golang` repo |
| Python  | —           | Download from repo     | No versioned releases; pin to a commit    |
| C# .NET | —           | Download from repo     | No versioned releases                     |
| Node.js | —           | Download from repo     | No versioned releases                     |
| C++     | —           | Download from repo     | No versioned releases                     |

**Best practice:** If no official release exists for your language, pin your
dependency to a specific Git commit hash rather than tracking `master`/`main`.

---

## Node Discovery & the /localnodes API

### Q: How does the load balancer discover nodes?

Every Alternator node exposes a special HTTP endpoint: `GET /localnodes`.
This is not part of the DynamoDB API — it is an Alternator-specific extension.

```bash
$ curl http://172.18.0.2:8000/localnodes
["172.18.0.2","172.18.0.3","172.18.0.4"]
```

The response is a JSON array of IP addresses of all live nodes in the same
data center as the node receiving the request. The load balancer calls this
endpoint periodically to maintain an up-to-date list of nodes.

### Q: What is the discovery flow?

1. **Initialization** — you provide one or more "seed" node addresses.
2. **First contact** — the library sends `GET /localnodes` to a seed node.
3. **Node list** — the response contains all live nodes in the DC.
4. **Background refresh** — a background thread/goroutine periodically re-fetches
   `/localnodes` to detect new or departed nodes.
5. **Request routing** — each DynamoDB API call is sent to the next node in the
   rotation (round-robin by default, or rack-aware if configured).

### Q: How often is the node list refreshed?

This is configurable per library:

| Library   | Default Refresh Interval | How to Configure                                        |
|-----------|--------------------------|--------------------------------------------------------|
| Go v2     | 1 second                 | `alternatorNodes.Start(ctx, 1*time.Second)`            |
| Python    | Configurable in `Config` | `Config(nodes=[...], port=8000)` — see source          |
| Java      | Configurable             | Set via builder pattern — see Java README              |
| Node.js   | Configurable             | Set in constructor options                             |

### Q: Does /localnodes require authentication?

No. The `/localnodes` endpoint is unauthenticated even when
`alternator_enforce_authorization` is enabled. This is by design — the load
balancer needs to discover nodes before it can authenticate any DynamoDB request.

### Q: What about multi-datacenter clusters?

`/localnodes` returns only the nodes in the **same data center** as the node you
contact. This is intentional — load balancers should route traffic within a single
DC, just as DynamoDB has separate endpoints per AWS region. If your application
needs to fail over to another DC, configure a separate load balancer instance
with seed nodes from that DC.

### Q: Which ScyllaDB versions support the /localnodes topology features?

The `/localnodes` endpoint has existed since early Alternator versions, but
reliable topology change detection (accurate reporting of joining/leaving nodes)
requires fixes from specific ScyllaDB releases:

| ScyllaDB Version   | Topology Support                              |
|--------------------|-----------------------------------------------|
| **2024.1.13+**     | Fixes for accurate `/localnodes` responses    |
| **2024.2.1+**      | Fixes for accurate `/localnodes` responses    |
| **All 2025.1+**    | Full support                                  |
| **2026.1+**        | Full support                                  |

If you are on an older version, `/localnodes` may return stale or incorrect
node lists during topology changes. Upgrade to the minimum versions above.

---

## Topology Changes — Scaling Out & In

### Q: What happens when a new node joins the cluster?

1. The new node bootstraps and joins the ring via gossip.
2. Once the new node is alive and healthy, it appears in the `/localnodes`
   response from any existing node.
3. On the next refresh cycle (e.g., 1 second later), the load balancer picks up
   the new node and starts routing requests to it.
4. No application restart or configuration change is needed.

### Q: What happens when a node leaves the cluster (decommission)?

1. The departing node is removed from the ring.
2. It disappears from the `/localnodes` response.
3. On the next refresh cycle, the load balancer removes it from its internal
   list and stops sending requests to it.
4. Any in-flight request to the departing node may fail — the application should
   have retry logic to handle this (see Error Detection below).

### Q: What happens when a node crashes unexpectedly?

1. The crashed node stops responding to requests.
2. Gossip detects the failure and marks the node as dead.
3. `/localnodes` stops including the dead node.
4. On the next refresh, the load balancer drops it from the list.
5. Between the crash and the next refresh, requests routed to the dead node
   will fail with a connection error. The AWS SDK's built-in retry logic will
   retry these on a different node (if configured correctly).

### Q: Is there a risk of routing to a node that is still joining?

Yes. There is a known issue
([scylladb#19694](https://github.com/scylladb/scylladb/issues/19694)) where
`/localnodes` can return nodes that are alive in gossip but still bootstrapping
and not yet serving writes. This can cause temporary write failures during
scale-out events. Mitigations:

- Upgrade to ScyllaDB 2024.1.13+, 2024.2.1+, or any 2025.1+ release
- Use `always_use_lwt` write isolation
- Implement application-level retries with exponential backoff

---

## Zone / Rack Awareness

### Q: What is zone/rack awareness?

By default, the load balancer distributes requests round-robin across **all**
nodes in the data center. With zone/rack awareness enabled, it **prefers nodes
in the same availability zone (rack)** as the client. This provides:

- **Lower latencies** — requests stay within the same AZ
- **Lower network costs** — cross-AZ traffic on AWS is billed; same-AZ is free

Real-world impact: Yieldmo deployed zone-aware routing on 2025-04-28 and saw
their inter-AZ network costs drop by approximately **50%**.

### Q: Which languages support zone/rack awareness?

| Language   | Zone Awareness | Notes                                    |
|------------|----------------|------------------------------------------|
| **Go**     | Yes            | Full support with scope configuration    |
| **Java**   | Yes            | Full support via `AlternatorRequestHandler` |
| **Python** | Yes            | Supported                                |
| C++        | Not yet        |                                          |
| C# .NET    | Not yet        |                                          |
| Node.js    | Not yet        |                                          |

### Q: How do I configure zone awareness in Go?

```go
import (
    "github.com/scylladb/alternator-client-golang/helper"
    rt "github.com/scylladb/alternator-client-golang/routing"
)

h, err := helper.NewHelper(
    knownNodes,
    helper.WithPort(httpPort),
    helper.WithRoutingScope(
        rt.NewRackScope("datacenter1", "rack1",
            rt.NewDCScope("datacenter1",
                rt.NewClusterScope(),
            ),
        ),
    ),
)
```

The `RoutingScope` defines a fallback chain:
1. **RackScope** — prefer nodes in `rack1` of `datacenter1` (same AZ)
2. **DCScope** — fall back to any node in `datacenter1` if `rack1` has no live nodes
3. **ClusterScope** — last resort: any node in the entire cluster

### Q: How do I configure zone awareness in Java?

```java
AlternatorRequestHandler handler = new AlternatorRequestHandler(
    uri,
    "AWS_US_EAST_1",    // datacenter name
    "us-east-1a"        // rack / availability zone
);
```

The handler will prefer nodes in `us-east-1a`, falling back to other nodes in
`AWS_US_EAST_1` if needed.

### Q: How does the library know which rack a remote node is in?

The `/localnodes` endpoint is being enhanced to return rack information alongside
IP addresses (see [scylladb#12147](https://github.com/scylladb/scylladb/issues/12147)).
The load balancer compares each node's rack with the client's configured rack and
prioritizes same-rack nodes.

---

## Client Configuration & Best Practices

### Q: What is the minimum configuration needed?

**Python:**
```python
from alternator_lb import AlternatorLB, Config

lb = AlternatorLB(Config(nodes=["10.0.0.1"], port=8000))
dynamodb = lb.new_boto3_dynamodb_client()
dynamodb.put_item(TableName="my_table", Item={...})
```

**Go (new repo — alternator-client-golang):**
```go
import "github.com/scylladb/alternator-client-golang/helper"

h, err := helper.NewHelper(
    []string{"10.0.0.1"},
    helper.WithPort(8000),
)
// Use h to create a DynamoDB client
```

**Java (SDK v1):**
```java
AlternatorLiveNodes liveNodes = new AlternatorLiveNodes(
    URI.create("http://10.0.0.1:8000"));
liveNodes.start(Duration.ofSeconds(1));
AmazonDynamoDB client = liveNodes.newDynamoDBClient();
```

### Q: How many seed nodes should I provide?

At least **one**, but **two or more** is recommended for resilience. If you
provide a single seed and that seed is down when the application starts, the
library cannot discover any nodes. With multiple seeds, the library tries each
until one responds:

```python
lb = AlternatorLB(Config(
    nodes=["10.0.0.1", "10.0.0.2", "10.0.0.3"],
    port=8000,
))
```

### Q: What retry configuration should I use?

**Python (boto3):**
```python
from botocore.config import Config as BotoConfig

boto_config = BotoConfig(
    retries={'max_attempts': 5, 'mode': 'adaptive'},
    connect_timeout=5,
    read_timeout=10,
)
dynamodb = lb.new_boto3_dynamodb_client(config=boto_config)
```

**Go:**
```go
cfg := nodes.Config("key", "alternator", "secret")
cfg.RetryMaxAttempts = 5
cfg.RetryMode = aws.RetryModeAdaptive
```

### Q: Best practices checklist

1. **Provide 2+ seed nodes** — never rely on a single seed for production.
2. **Set the refresh interval to 1–5 seconds** — fast enough to detect changes,
   low enough overhead.
3. **Enable SDK retries with adaptive backoff** — handles transient failures
   during topology changes.
4. **Set reasonable timeouts** — connect timeout 5s, read timeout 10–30s.
5. **Use HTTPS in production** — encrypt traffic with TLS certificates.
6. **Run ScyllaDB 2024.1.13+, 2024.2.1+, or 2025.1+** — required for
   reliable `/localnodes` during topology changes.
7. **Enable zone/rack awareness** if running multi-AZ — reduces latency and
   network costs (up to 50% savings observed at Yieldmo).
8. **Pin your library version** — use official releases (Java 1.0.4, Go 1.0.1)
   or pin to a specific commit hash.
9. **Test failover** — kill a node in staging and verify the load balancer
   routes around it within one refresh interval.
10. **Log which node each request went to** — helps debug uneven load or
    routing to unhealthy nodes.

---

## Error Detection, Causes & Solutions

### Q: "Connection refused" errors intermittently

**Cause:** The load balancer is routing requests to a node that just went down,
but the next `/localnodes` refresh hasn't happened yet.

**Solution:**
- Reduce the refresh interval (e.g., from 5s to 1s)
- Enable AWS SDK retries (`max_attempts=5, mode=adaptive`)
- The retry will go to a different node on the next attempt

### Q: "Connection timed out" on a node that appears in /localnodes

**Cause:** The node is alive in gossip but overwhelmed (compaction, repair,
streaming during bootstrap), or a firewall/security group blocks the port.

**Solution:**
- Check `nodetool status` — look for UJ (Up/Joining) or UN (Up/Normal)
- Check port is open: `docker exec <node> bash -c "echo > /dev/tcp/localhost/8000"`
- Check ScyllaDB logs: `docker logs <node> 2>&1 | tail -50`
- If the issue is during bootstrap: upgrade to ScyllaDB 2024.1.13+

### Q: "AccessDeniedException: User dummy doesn't exist"

**Cause:** `alternator_enforce_authorization` is enabled but the application is
using dummy/invalid credentials.

**Solution:**
- Create a proper CQL role and use its `salted_hash` as the secret key
  (see `ADVANCED.md` Section 1)
- Or switch back to `--alternator-enforce-authorization=false
  --alternator-warn-authorization=true` while setting up credentials

### Q: I added a 4th node but the load balancer isn't sending traffic to it

**Cause (likely):**
- The new node is still bootstrapping (UJ state)
- OR the new node is in a different data center
- OR you're on a ScyllaDB version older than 2024.1.13

**Diagnosis:**
```bash
curl http://<existing_node>:8000/localnodes
docker exec scylla-node1 nodetool status
```

**Solution:**
- Wait for the new node to reach UN (Up/Normal)
- If it's in a different DC, point a separate load balancer at that DC
- Upgrade ScyllaDB if on an older version

### Q: Requests are unevenly distributed across nodes

**Cause:** The load balancer uses round-robin at the request level. If some
requests are much heavier (large scans vs. small gets), the byte-level load
will be uneven.

**Solution:**
- This is expected behavior — balancing is per-request, not per-byte
- For workload isolation, use ScyllaDB's Workload Prioritization feature

### Q: "/localnodes returns joining nodes" — writes fail during scale-out

**Cause:** Known issue
([scylladb#19694](https://github.com/scylladb/scylladb/issues/19694)). A node
still streaming data appears in `/localnodes`.

**Solution:**
- Upgrade to ScyllaDB 2024.1.13+, 2024.2.1+, or 2025.1+
- Increase client retries and timeouts during planned scale-out
- Use `always_use_lwt` write isolation for correctness

### Q: "SSL: CERTIFICATE_VERIFY_FAILED" when using HTTPS

**Cause:** The client doesn't trust the server's certificate.

**Solution:**
```python
dynamodb = boto3.client('dynamodb',
    endpoint_url='https://node:8443',
    verify='./certs/ca.crt',
    ...
)
```
Or for AWS CLI: `export AWS_CA_BUNDLE=./certs/ca.crt`

### Q: Stale nodes after a network partition

**Cause:** During a partition, `/localnodes` on the reachable side still includes
unreachable nodes until gossip marks them dead (~30 seconds).

**Solution:**
- Set aggressive connect timeouts (3s) so requests to unreachable nodes fail fast
- Enable retries so the SDK retries on a reachable node
- After the partition heals, `/localnodes` self-corrects

### Q: Application starts before the cluster is ready

**Solution:** Add a startup health check loop:
```python
import time, requests

def wait_for_cluster(seed, port, timeout=120):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            r = requests.get(f"http://{seed}:{port}/localnodes", timeout=2)
            if r.status_code == 200 and len(r.json()) > 0:
                return r.json()
        except Exception:
            pass
        time.sleep(1)
    raise RuntimeError("Cluster not reachable")
```

---

## AWS-Specific Caveats

### Q: Can I use AWS availability zone names directly for rack awareness?

**No — not across AWS accounts.** AWS availability zone **names** (like
`us-east-1a`) are **not globally consistent**. The physical zone that `us-east-1a`
maps to in Account A may be different from what `us-east-1a` maps to in Account B.
AWS randomizes the mapping per account to distribute load.

When your application and ScyllaDB cluster run in **different AWS accounts**, you
must use the **Zone ID** (e.g., `use1-az1`) instead of the zone name. The Zone ID
is globally consistent across all accounts.

### Q: How do I find the Zone ID?

```bash
# AWS CLI — returns the Zone ID for each AZ
aws ec2 describe-availability-zones \
    --region us-east-1 \
    --query 'AvailabilityZones[*].{Name:ZoneName,ZoneId:ZoneId}' \
    --output table
```

Example output:

```
-------------------------------------
|    DescribeAvailabilityZones       |
+--------------+--------------------+
|    Name      |     ZoneId         |
+--------------+--------------------+
| us-east-1a   | use1-az1           |
| us-east-1b   | use1-az2           |
| us-east-1c   | use1-az4           |
+--------------+--------------------+
```

Use the `ZoneId` value (not `Name`) when configuring rack awareness in the load
balancer, if the application and cluster are on different accounts.

See: [AWS documentation — Availability Zone IDs for your AWS resources](https://docs.aws.amazon.com/ram/latest/userguide/working-with-az-ids.html)

### Q: Does this matter for single-account setups?

No. If your application and ScyllaDB cluster are in the **same AWS account**,
the zone names are consistent and you can use them directly (e.g., `us-east-1a`).

---

## Server-Side Alternatives

### Q: Can I use a server-side load balancer instead?

Yes. If you cannot modify the client application:

| Approach                   | Pros                                       | Cons                                           |
|----------------------------|--------------------------------------------|-------------------------------------------------|
| **HAProxy / Nginx**        | No client changes; health checks built in  | Extra hop; single point of failure unless HA'd  |
| **DNS round-robin**        | No client changes; simple                  | Slow failover (DNS TTL); no health checks       |
| **AWS NLB / ALB**          | Managed; health checks; HA                 | Cloud-only; added latency and cost              |
| **Client-side LB library** | No extra infra; fastest; topology-aware     | Requires library integration per language        |

The client-side library is recommended because it eliminates the extra network
hop, has no single point of failure, and reacts to topology changes within seconds.

### Q: Can I use HAProxy with /localnodes for dynamic backends?

Yes — a script can periodically poll `/localnodes` and regenerate the HAProxy
backend config:

```bash
#!/bin/bash
while true; do
    NODES=$(curl -s http://seed-node:8000/localnodes | jq -r '.[]')
    echo "backend alternator" > /tmp/haproxy-backends.cfg
    i=0
    for node in $NODES; do
        echo "    server node$i $node:8000 check inter 5s" >> /tmp/haproxy-backends.cfg
        i=$((i+1))
    done
    diff -q /tmp/haproxy-backends.cfg /etc/haproxy/backends.cfg || {
        cp /tmp/haproxy-backends.cfg /etc/haproxy/backends.cfg
        systemctl reload haproxy
    }
    sleep 10
done
```

---

## Further Reading

- **Monorepo:** https://github.com/scylladb/alternator-load-balancing
- **Go library (new repo):** https://github.com/scylladb/alternator-client-golang
- **Blog post:** [Load Balancing in ScyllaDB Alternator](https://www.scylladb.com/2021/04/13/load-balancing-in-scylla-alternator/)
- **Alternator-specific APIs (/localnodes):** https://docs.scylladb.com/manual/stable/alternator/new-apis.html
- **Rack-aware LB issue:** https://github.com/scylladb/alternator-load-balancing/issues/31
- **Joining nodes issue:** https://github.com/scylladb/scylladb/issues/19694
- **Server-side /localnodes improvements:** https://github.com/scylladb/scylladb/issues/12147
- **ScyllaDB Tablets & Elasticity:** https://www.scylladb.com/product/technology/elasticity/
- **AWS AZ IDs:** https://docs.aws.amazon.com/ram/latest/userguide/working-with-az-ids.html
