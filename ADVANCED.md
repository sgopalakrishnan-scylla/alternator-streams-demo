# Advanced Configuration — Alternator Authentication, Authorization & HTTPS

This guide covers two production-hardening steps for ScyllaDB Alternator:

1. **Authentication & Authorization** — creating roles, retrieving the salted secret key, granting permissions, and migrating from `warn` to `enforce` mode.
2. **HTTPS (TLS)** — generating certificates, enabling the encrypted Alternator port, and disabling unencrypted HTTP.

All commands assume a running 3-node cluster created by the demo script (`scylla-node1`, `scylla-node2`, `scylla-node3` on the `alternator-bridge` Docker network).

---

## Section 1 — Authentication & Authorization

### 1.1 How Alternator Authentication Works

Alternator reuses the standard AWS Signature Version 4 signing process, but instead of IAM, it maps credentials to ScyllaDB's CQL role system:

- The **Access Key ID** is the CQL role name.
- The **Secret Access Key** is the **salted hash** of the role's password, stored in `system.roles`.

When a DynamoDB API request arrives, Alternator extracts the Access Key ID from the `Authorization` header, looks up the corresponding role in `system.roles`, and validates the HMAC signature using the role's `salted_hash`. If the signature matches, the request is authenticated.

### 1.2 Prerequisites — Enable CQL Authentication

Before creating roles, ScyllaDB must be configured to use the `PasswordAuthenticator` and `CassandraAuthorizer`. In our Docker demo, add these flags to each node's `docker run` command:

```bash
docker run \
    --name scylla-node1 \
    ...
    scylladb/scylla:2026.2.0-rc1 \
    --authenticator=PasswordAuthenticator \
    --authorizer=CassandraAuthorizer \
    --alternator-port=8000 \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=false \
    --alternator-warn-authorization=true \
    --experimental-features=alternator-streams
```

Once `PasswordAuthenticator` is active, CQL connections require credentials. The default superuser is `cassandra` / `cassandra`.

### 1.3 Connect to CQL as Superuser

```bash
# Exec into node1 and open cqlsh with the default superuser
docker exec -it scylla-node1 cqlsh \
    -u cassandra \
    -p cassandra
```

### 1.4 Create a New Role for Alternator

```sql
-- Create a role with LOGIN permission and a password.
-- The role name becomes the AWS Access Key ID.
CREATE ROLE myapp_role
    WITH PASSWORD = 'MySecretPassword123!'
    AND LOGIN = true;
```

Verify the role was created:

```sql
SELECT role, can_login FROM system.roles;
```

Expected output:

```
 role        | can_login
-------------+-----------
  cassandra  |      True
  myapp_role |      True
```

### 1.5 Retrieve the Salted Hash (Secret Access Key)

The salted hash stored in `system.roles` is what the AWS SDK uses as the **Secret Access Key**:

```sql
SELECT salted_hash FROM system.roles WHERE role = 'myapp_role';
```

Example output:

```
 salted_hash
--------------------------------------------------------------
 $2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u
```

Copy this entire string — it is the Secret Access Key that the AWS CLI or boto3 must use.

### 1.6 Configure AWS CLI with the Role Credentials

```bash
# Set the role name as Access Key ID
export AWS_ACCESS_KEY_ID=myapp_role

# Set the salted_hash as Secret Access Key (the entire $2a$... string)
export AWS_SECRET_ACCESS_KEY='$2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u'

# Test connectivity
aws dynamodb list-tables \
    --endpoint-url http://<NODE_IP>:8000 \
    --region us-east-1
```

For boto3 in Python:

```python
import boto3

dynamodb = boto3.client(
    'dynamodb',
    endpoint_url='http://<NODE_IP>:8000',
    region_name='us-east-1',
    aws_access_key_id='myapp_role',
    aws_secret_access_key='$2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u',
)

print(dynamodb.list_tables())
```

### 1.7 Grant Permissions to the Role

Alternator tables are visible to CQL under a keyspace named `alternator_<table_name>`. For example, the Alternator table `my_test_table` appears as keyspace `alternator_my_test_table` with a table also named `my_test_table` inside it.

```sql
-- Connect as superuser
-- Grant full read and write access to a specific table
GRANT SELECT ON alternator_my_test_table.my_test_table TO myapp_role;
GRANT MODIFY ON alternator_my_test_table.my_test_table TO myapp_role;

-- Grant the ability to create new tables (CREATE on all keyspaces)
GRANT CREATE ON ALL KEYSPACES TO myapp_role;

-- Grant access to a Global Secondary Index (GSI) named "gsi_email"
GRANT SELECT ON alternator_my_test_table."my_test_table:gsi_email" TO myapp_role;

-- Grant access to the CDC stream log (if using Alternator Streams)
GRANT SELECT ON alternator_my_test_table."my_test_table:_stream" TO myapp_role;
```

To revoke access:

```sql
REVOKE MODIFY ON alternator_my_test_table.my_test_table FROM myapp_role;
```

View all grants for a role:

```sql
LIST ALL PERMISSIONS OF myapp_role;
```

### 1.8 Create a Read-Only Role

```sql
CREATE ROLE readonly_role
    WITH PASSWORD = 'ReadOnlyPass456!'
    AND LOGIN = true;

-- Allow reading from a specific table only
GRANT SELECT ON alternator_my_test_table.my_test_table TO readonly_role;

-- Retrieve its secret key
SELECT salted_hash FROM system.roles WHERE role = 'readonly_role';
```

### 1.9 Create a Superuser Role for Administration

```sql
CREATE ROLE admin_role
    WITH PASSWORD = 'AdminPass789!'
    AND LOGIN = true
    AND SUPERUSER = true;

-- Superusers bypass all authorization checks
SELECT salted_hash FROM system.roles WHERE role = 'admin_role';
```

### 1.10 Migrate from Warn to Enforce Mode

This is the critical production cutover. The recommended sequence:

**Step 1 — Start in warn mode (current demo default)**

```
--alternator-enforce-authorization=false
--alternator-warn-authorization=true
```

In this mode, all requests succeed, but requests that would have failed authentication or authorization are logged as WARN-level messages. Monitor these logs to identify misconfigured clients:

```bash
docker logs scylla-node1 2>&1 | grep "alternator_enforce_authorization"
```

Each warning includes the role name and the operation that would have been denied, allowing you to fix permissions before enforcement.

**Step 2 — Verify all clients are using valid credentials**

Check that no WARN messages appear for legitimate application traffic. Every client must:
- Use a valid role name as the Access Key ID
- Use the exact `salted_hash` from `system.roles` as the Secret Access Key
- Have the necessary GRANT permissions for the tables they access

**Step 3 — Enable enforce mode on each node (rolling restart)**

Update each node's configuration one at a time. In Docker, this means stopping and restarting each node with the new flags:

```bash
# Stop node3 (non-seed first)
docker stop scylla-node3

# Restart with enforce enabled
docker run \
    --name scylla-node3-enforced \
    --hostname scylla-node3 \
    --network alternator-bridge \
    -d \
    scylladb/scylla:2026.2.0-rc1 \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --seeds scylla-node1 \
    --alternator-port=8000 \
    --alternator-write-isolation=always \
    --authenticator=PasswordAuthenticator \
    --authorizer=CassandraAuthorizer \
    --alternator-enforce-authorization=true \
    --alternator-warn-authorization=false \
    --experimental-features=alternator-streams
```

Repeat for node2, then finally node1 (the seed).

**Step 4 — Verify enforcement**

Test that unauthenticated requests are now rejected:

```bash
# This should FAIL with AccessDeniedException
export AWS_ACCESS_KEY_ID=dummy
export AWS_SECRET_ACCESS_KEY=dummy
aws dynamodb list-tables \
    --endpoint-url http://<NODE_IP>:8000 \
    --region us-east-1
```

Expected error:

```
An error occurred (AccessDeniedException) when calling the ListTables operation:
User dummy doesn't exist - authentication failed
```

Test that authenticated requests succeed:

```bash
export AWS_ACCESS_KEY_ID=myapp_role
export AWS_SECRET_ACCESS_KEY='$2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u'
aws dynamodb list-tables \
    --endpoint-url http://<NODE_IP>:8000 \
    --region us-east-1
```

**Step 5 — Change the default superuser password**

```sql
ALTER ROLE cassandra WITH PASSWORD = 'new_strong_password_here';
```

---

## Section 2 — HTTPS (TLS) Setup

### 2.1 Overview

By default, Alternator listens on an unencrypted HTTP port (8000). For production, you should:

1. Enable HTTPS on a dedicated port using `--alternator-https-port`
2. Disable the unencrypted HTTP port by removing `--alternator-port`
3. Provide a valid TLS certificate and private key

ScyllaDB reads the certificate from `/etc/scylla/scylla.crt` and the key from `/etc/scylla/scylla.key` inside the container.

### 2.2 Generate a Self-Signed Certificate (Demo / Development)

Run this on the host machine to create a certificate authority and node certificates:

```bash
mkdir -p certs && cd certs

# Generate a private CA key and certificate
openssl genrsa -out ca.key 4096
openssl req -new -x509 -days 365 -key ca.key \
    -out ca.crt \
    -subj "/CN=ScyllaDB Alternator Demo CA"

# Generate a server key and CSR with SANs for all node hostnames
openssl genrsa -out scylla.key 2048
openssl req -new -key scylla.key \
    -out scylla.csr \
    -subj "/CN=scylla-node1"

# Create a SAN config for all 3 nodes
cat > san.cnf << 'EOF'
[req]
distinguished_name = req_dn
[req_dn]
[v3_req]
subjectAltName = @alt_names
[alt_names]
DNS.1 = scylla-node1
DNS.2 = scylla-node2
DNS.3 = scylla-node3
DNS.4 = localhost
IP.1 = 127.0.0.1
EOF

# Sign the server certificate with the CA
openssl x509 -req -days 365 \
    -in scylla.csr \
    -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out scylla.crt \
    -extensions v3_req \
    -extfile san.cnf

# Verify the certificate
openssl x509 -in scylla.crt -text -noout | grep -A1 "Subject Alternative Name"
```

This produces:
- `ca.crt` — CA certificate (clients need this to verify the server)
- `scylla.crt` — Server certificate (contains SANs for all nodes)
- `scylla.key` — Server private key

### 2.3 Start Nodes with HTTPS Only (Disable HTTP)

Mount the certificates into each container and use `--alternator-https-port` instead of `--alternator-port`:

```bash
# Node 1 (seed) — HTTPS only on port 8443, no HTTP
docker run \
    --name scylla-node1 \
    --hostname scylla-node1 \
    --network alternator-bridge \
    -v $(pwd)/certs/scylla.crt:/etc/scylla/scylla.crt:ro \
    -v $(pwd)/certs/scylla.key:/etc/scylla/scylla.key:ro \
    -d \
    scylladb/scylla:2026.2.0-rc1 \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --developer-mode 1 \
    --seeds scylla-node1 \
    --alternator-https-port=8443 \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=true \
    --experimental-features=alternator-streams
```

Note the key differences from the demo script:
- `--alternator-https-port=8443` replaces `--alternator-port=8000`
- No `--alternator-port` flag at all — HTTP is disabled
- Certificate and key files are mounted as read-only volumes
- Port 8443 is the conventional HTTPS port for Alternator

Repeat for node2 and node3 with the same certificate volumes (the SAN covers all hostnames).

```bash
# Node 2
docker run \
    --name scylla-node2 \
    --hostname scylla-node2 \
    --network alternator-bridge \
    -v $(pwd)/certs/scylla.crt:/etc/scylla/scylla.crt:ro \
    -v $(pwd)/certs/scylla.key:/etc/scylla/scylla.key:ro \
    -d \
    scylladb/scylla:2026.2.0-rc1 \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --developer-mode 1 \
    --seeds scylla-node1 \
    --alternator-https-port=8443 \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=true \
    --experimental-features=alternator-streams

# Node 3
docker run \
    --name scylla-node3 \
    --hostname scylla-node3 \
    --network alternator-bridge \
    -v $(pwd)/certs/scylla.crt:/etc/scylla/scylla.crt:ro \
    -v $(pwd)/certs/scylla.key:/etc/scylla/scylla.key:ro \
    -d \
    scylladb/scylla:2026.2.0-rc1 \
    --smp 1 \
    --memory 512M \
    --overprovisioned 1 \
    --developer-mode 1 \
    --seeds scylla-node1 \
    --alternator-https-port=8443 \
    --alternator-write-isolation=always \
    --alternator-enforce-authorization=true \
    --experimental-features=alternator-streams
```

### 2.4 Verify HTTPS is Working

```bash
# From the host or another container on the bridge network
curl --cacert certs/ca.crt https://scylla-node1:8443/

# Or skip verification for a quick test
curl -k https://scylla-node1:8443/
```

Verify HTTP is disabled:

```bash
# This should fail to connect (port 8000 is not open)
curl http://scylla-node1:8000/
# Expected: curl: (7) Failed to connect to scylla-node1 port 8000
```

### 2.5 AWS CLI with HTTPS

For self-signed certificates, the AWS CLI needs the CA certificate:

```bash
export AWS_ACCESS_KEY_ID=myapp_role
export AWS_SECRET_ACCESS_KEY='$2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u'

# Point to the HTTPS endpoint with the CA bundle
export AWS_CA_BUNDLE=./certs/ca.crt

aws dynamodb list-tables \
    --endpoint-url https://scylla-node1:8443 \
    --region us-east-1

aws dynamodb create-table \
    --endpoint-url https://scylla-node1:8443 \
    --region us-east-1 \
    --table-name secure_table \
    --attribute-definitions \
        AttributeName=pk,AttributeType=S \
    --key-schema \
        AttributeName=pk,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST
```

Alternatively, disable SSL verification (not recommended for production):

```bash
aws dynamodb list-tables \
    --endpoint-url https://scylla-node1:8443 \
    --region us-east-1 \
    --no-verify-ssl
```

### 2.6 boto3 with HTTPS

```python
import boto3
from botocore.config import Config

# Option A: provide the CA certificate (recommended)
dynamodb = boto3.client(
    'dynamodb',
    endpoint_url='https://scylla-node1:8443',
    region_name='us-east-1',
    aws_access_key_id='myapp_role',
    aws_secret_access_key='$2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u',
    verify='./certs/ca.crt',
)

# Option B: skip verification (development only)
dynamodb = boto3.client(
    'dynamodb',
    endpoint_url='https://scylla-node1:8443',
    region_name='us-east-1',
    aws_access_key_id='myapp_role',
    aws_secret_access_key='$2a$10$F5pRau9mKg5abP.DsuPQl.8rQpEoNm3OV91mKjb9vdKPUPejIPq/u',
    verify=False,
)

print(dynamodb.list_tables())
```

### 2.7 Transition from HTTP to HTTPS (Zero Downtime)

For a live cluster that is currently on HTTP (port 8000), you can run both ports temporarily during the migration:

**Step 1 — Enable both HTTP and HTTPS on each node (rolling restart)**

```
--alternator-port=8000 \
--alternator-https-port=8443 \
```

Mount the certificates on each node during this restart. Both ports are now active.

**Step 2 — Migrate all clients to HTTPS**

Update every application's `endpoint_url` from `http://<node>:8000` to `https://<node>:8443`. Monitor that no traffic remains on port 8000:

```bash
# Check Alternator metrics for HTTP vs HTTPS requests
docker exec scylla-node1 curl -s http://localhost:10000/metrics | \
    grep alternator
```

**Step 3 — Disable HTTP (rolling restart)**

Remove `--alternator-port=8000` from each node, leaving only:

```
--alternator-https-port=8443 \
```

Port 8000 is now closed. All traffic is encrypted.

### 2.8 Using Production Certificates (Let's Encrypt / CA-Signed)

For production, replace the self-signed certificate with a CA-signed one:

```bash
# Mount your production cert and key
-v /path/to/fullchain.pem:/etc/scylla/scylla.crt:ro
-v /path/to/privkey.pem:/etc/scylla/scylla.key:ro
```

When using a public CA, clients do not need `AWS_CA_BUNDLE` or `verify=` overrides — the system's trust store will validate the certificate automatically.

### 2.9 Per-Node Certificates

If each node needs its own certificate (e.g., with node-specific SANs or different IP addresses), generate a separate cert/key pair for each node and mount them individually:

```bash
# Node 1
-v $(pwd)/certs/node1.crt:/etc/scylla/scylla.crt:ro
-v $(pwd)/certs/node1.key:/etc/scylla/scylla.key:ro

# Node 2
-v $(pwd)/certs/node2.crt:/etc/scylla/scylla.crt:ro
-v $(pwd)/certs/node2.key:/etc/scylla/scylla.key:ro

# Node 3
-v $(pwd)/certs/node3.crt:/etc/scylla/scylla.crt:ro
-v $(pwd)/certs/node3.key:/etc/scylla/scylla.key:ro
```

---

## Quick Reference — Configuration Flags

| Flag | Purpose | Values |
|---|---|---|
| `--authenticator` | CQL authentication backend | `AllowAllAuthenticator` (default), `PasswordAuthenticator` |
| `--authorizer` | CQL authorization backend | `AllowAllAuthorizer` (default), `CassandraAuthorizer` |
| `--alternator-enforce-authorization` | Reject requests that fail auth | `true` / `false` (default) |
| `--alternator-warn-authorization` | Log auth failures as WARN without rejecting | `true` / `false` (default) |
| `--alternator-port` | Unencrypted HTTP listen port | port number (e.g. `8000`) |
| `--alternator-https-port` | Encrypted HTTPS listen port | port number (e.g. `8443`) |
| `--alternator-write-isolation` | Write consistency model | `always`, `forbid_rmw`, `only_rmw_uses_lwt`, `unsafe_rmw` |
| `--experimental-features` | Enable experimental features | `alternator-streams` (for CDC/Streams) |

## Further Reading

- [ScyllaDB Alternator Compatibility](https://docs.scylladb.com/manual/stable/alternator/compatibility.html) — full auth/authz documentation
- [Alternator Getting Started](https://docs.scylladb.com/manual/stable/alternator/getting-started.html) — Docker setup, HTTPS, basic operations
- [Alternator Client-Side Load Balancing](https://github.com/scylladb/alternator-load-balancing) — distribute requests across all nodes
- [ScyllaDB Security Guide](https://docs.scylladb.com/manual/stable/operating-scylla/security/) — encryption in transit, RBAC, auditing
