# Lesson 2: Authentication — MUNGE and JWT

**Goal:** Understand how Slurm daemons prove identity to each other, the cryptographic mechanism behind MUNGE, and how JWT provides an alternative for external access.

**Estimated time:** 45-60 minutes

**Prerequisites:** Complete [Lesson 1](01-daemons.md). Your cluster should be running (`make status` shows healthy containers and idle nodes).

---

## 1. The Trust Problem

In Lesson 1, you learned that a Slurm cluster is a set of cooperating daemons: slurmctld (the controller), slurmd (on every worker), slurmdbd (the database daemon), and slurmrestd (the REST API). They communicate over TCP, sending each other instructions like "run job 42 as user alice on node c1" or "node c2 is now idle."

But TCP alone provides no proof of identity. If slurmd on node c1 receives a message saying "run this job as root," how does it know the message came from slurmctld and not from an attacker on the network?

This is the **authentication problem**: every message between Slurm daemons must carry proof of who sent it.

Slurm solves this with two mechanisms:

1. **MUNGE** — for all internal cluster communication (daemon-to-daemon and client commands like `sbatch`, `squeue`). Uses a shared symmetric key and HMAC-SHA-256.
2. **JWT (JSON Web Tokens)** — for external access via the REST API. Also uses HMAC-SHA-256, but with a different key and protocol.

Both use the same underlying cryptographic primitive (HMAC-SHA-256), but they solve different trust problems. The rest of this lesson explains how.

---

## 2. MUNGE — The Internal Authentication Layer

### 2.1 What MUNGE Is

MUNGE (MUNGE Uid 'N' Gid Emporium) is a **separate open-source project** — it is not part of Slurm. Slurm simply uses it as its authentication backend.

MUNGE has three components:

| Component | What it is |
|---|---|
| `munged` | The daemon process. Runs on every node, listens on a Unix socket. Creates and validates credentials. |
| `munge` | CLI tool. Asks the local munged to create a credential. |
| `unmunge` | CLI tool. Asks the local munged to decode and validate a credential. |

The core idea: every node in the cluster runs its own `munged` process, and all of them share a single secret key (`/etc/munge/munge.key`). This shared key is the basis of trust — if you have the key, you are a trusted member of the cluster.

### 2.2 The Credential Lifecycle

When one Slurm daemon sends a message to another, here is exactly what happens:

```
  slurmctld container                    network                   worker container
  ─────────────────                    ─────────                   ────────────────
  slurmctld process                                                slurmd process
       │                                                                │
  1.   │ connect to local                                               │
       │ munged via Unix socket                                         │
       ▼                                                                │
  2.  munged                                                            │
       │ • looks up sender's UID/GID from OS                            │
       │ • creates credential:                                          │
       │   [UID | GID | timestamp | payload]                            │
       │ • computes HMAC-SHA-256 over                                   │
       │   the credential using munge.key                               │
       │ • returns signed credential                                    │
  3.   ▼                                                                │
  slurmctld attaches credential                                         │
  to the message header                                                 │
       │                                                                │
  4.   └──────────────── TCP ──────────────────────────────────────►    │
                                                                   5.  slurmd receives message,
                                                                       extracts credential
                                                                        │
                                                                   6.   ▼
                                                                      munged (local)
                                                                        │ • verifies HMAC using
                                                                        │   same munge.key
                                                                        │ • checks timestamp
                                                                        │   (default: 300s window)
                                                                        │ • checks replay cache
                                                                        │   (reject if seen before)
                                                                        │ • returns decoded UID/GID
                                                                   7.   ▼
                                                                      slurmd now knows:
                                                                      "this message is from
                                                                       UID=990 (slurm) on
                                                                       host slurmctld"
                                                                        │
                                                                   8.  slurmd checks: is this
                                                                       UID authorized for this
                                                                       action? If yes → execute.
```

Key points:

- **MUNGE is not a proxy or tunnel.** It only stamps credentials (steps 2-3) and verifies them (step 6). The actual message data travels directly between daemons over TCP.
- **munged never leaves the host.** Each side talks to its own local munged via a Unix socket (`/run/munge/munge.socket.2`). No munged-to-munged communication exists.
- **The shared key is the only link.** The two munged processes never talk to each other. They produce the same HMAC output because they hold the same key.

### 2.3 The Mathematics of HMAC

The HMAC in step 2 above is the heart of MUNGE. Let's look at exactly what it computes.

#### Why Not Just Hash?

A naive approach would be to concatenate the key and the message and hash them:

```
naive_mac = SHA-256(key || message)
```

This is insecure. SHA-256 uses the **Merkle–Damgård construction**, which processes input in 64-byte blocks and maintains an internal state. The final hash output *is* that internal state. This means that if you know `SHA-256(x)`, you can compute `SHA-256(x || padding || suffix)` **without knowing `x`** — you simply initialize the hash function with the known output as its starting state and continue hashing.

This is called a **length extension attack**. An attacker who intercepts a valid `SHA-256(key || message)` could compute `SHA-256(key || message || padding || attacker_data)` — a valid MAC for a different (extended) message — without ever knowing the key.

#### The HMAC Construction (RFC 2104)

HMAC prevents this with a double-hash structure using two derived keys:

```
HMAC(K, m) = H( (K' ⊕ opad) ‖ H( (K' ⊕ ipad) ‖ m ) )
```

Where:

| Symbol | Meaning |
|---|---|
| `H` | The underlying hash function (SHA-256 in MUNGE's case) |
| `K` | The original secret key (`munge.key`) |
| `K'` | The key, adjusted to the hash function's **block size** (64 bytes for SHA-256). If `K` is longer than 64 bytes, it is first hashed: `K' = H(K)`. If shorter, it is zero-padded to 64 bytes. |
| `⊕` | Bitwise XOR |
| `‖` | Concatenation |
| `ipad` | The byte `0x36` repeated 64 times (the "inner padding") |
| `opad` | The byte `0x5c` repeated 64 times (the "outer padding") |
| `m` | The message being authenticated |

Reading the formula from the inside out:

1. **Inner hash:** `H( (K' ⊕ ipad) ‖ m )` — XOR the adjusted key with `ipad`, concatenate with the message, and hash. This produces a 32-byte digest that depends on both the key and the message.

2. **Outer hash:** `H( (K' ⊕ opad) ‖ inner_hash )` — XOR the adjusted key with `opad`, concatenate with the inner hash output, and hash again.

#### Why This Defeats Length Extension

The length extension attack works because you can continue hashing from a known internal state. With HMAC:

- An attacker who sees the HMAC output could try to extend the **outer** hash. But to do that, they would need to set the hash function's initial state to `H(K' ⊕ opad ‖ ...)`, which requires knowing `K' ⊕ opad` — which requires knowing `K'` (the key).
- The inner hash output is never exposed directly — the attacker only sees the outer hash of it. Even if they could extend the inner hash, the result would not match what the outer hash expects.

The two different derived keys (`K' ⊕ ipad` for inner, `K' ⊕ opad` for outer) ensure that the inner and outer hash computations are cryptographically independent.

#### Security Properties

HMAC-SHA-256 guarantees:

- **Authenticity:** Only someone who possesses `K` can produce a valid HMAC for a given message. If the HMAC verifies, the message came from a key-holder.
- **Integrity:** Any modification to the message — even a single bit flip — changes the HMAC. A valid HMAC proves the message has not been tampered with.
- **Unforgeability:** Seeing valid HMAC(K, m₁) gives an attacker no useful information for computing HMAC(K, m₂) for any m₂ ≠ m₁.

HMAC-SHA-256 does **not** provide:

- **Confidentiality:** The message is not encrypted. Anyone who intercepts the network traffic can read the Slurm RPC payload. HMAC only signs it.
- **Non-repudiation:** Since the key is symmetric (shared by all nodes), any node holding the key could have produced the HMAC. You cannot prove which specific node sent a message — only that it was sent by *some* node with the key. (This is unlike asymmetric signatures like RSA or Ed25519, where only the private key holder can sign.)

#### MUNGE's Specific Parameters

MUNGE defaults to:

- **MAC algorithm:** HMAC-SHA-256
- **Key size:** The key generated by `/sbin/create-munge-key` is random bytes from `/dev/urandom`. Since MUNGE's key is longer than SHA-256's 64-byte block size, HMAC first hashes it down to 32 bytes (`K' = SHA-256(K)`), then zero-pads to 64 bytes.
- **Cipher:** None by default (credentials are signed but not encrypted). MUNGE *can* encrypt credentials (AES-128, etc.), but Slurm does not enable this.

### 2.4 What MUNGE Does NOT Do

Three common misconceptions:

**"MUNGE encrypts Slurm communication."** No. By default, MUNGE signs credentials but does not encrypt them, and it does not touch the message body at all. Slurm RPC data (job scripts, environment variables, scheduling decisions) travels over TCP in the clear. If you need encryption, you would layer TLS on top of Slurm (which is a separate configuration, not covered here).

**"MUNGE is like Kerberos."** No. Kerberos uses a centralized Key Distribution Center (KDC) that issues time-limited tickets. Clients authenticate to the KDC, get a ticket, and present it to services. MUNGE has no central server — every node runs its own independent `munged`, and they never communicate with each other. The only shared element is the key file. This makes MUNGE simpler to deploy but means there is no central place to revoke a single node's access (you would have to change the key on all nodes).

**"MUNGE handles authorization."** No. MUNGE answers the question "who sent this message?" (authentication). It does not answer "is this user allowed to do this?" (authorization). After MUNGE decodes the credential and returns the sender's UID/GID, Slurm's own logic decides whether that UID is permitted to perform the requested action (submit a job, drain a node, etc.).

### 2.5 Every RPC Goes Through MUNGE

Every single interaction between Slurm components uses MUNGE authentication:

| Communication | Direction | Uses MUNGE? |
|---|---|---|
| `slurmctld` ↔ `slurmd` | Job launch, node status | Yes |
| `slurmctld` ↔ `slurmdbd` | Accounting writes/reads | Yes |
| `sbatch` / `srun` → `slurmctld` | Job submission | Yes |
| `squeue` / `sinfo` → `slurmctld` | Read-only queries | Yes |
| `sacct` → `slurmdbd` | Accounting queries | Yes |
| `srun` → `slurmd` | Interactive job I/O | Yes |
| `slurmd` → `slurmd` | Multi-node job step fan-out | Yes |
| HTTP client → `slurmrestd` | REST API calls | **No — uses JWT** |

Notice that even **read-only** commands like `sinfo` and `squeue` require a MUNGE credential. There is no "anonymous" mode for Slurm's internal protocol. If `munged` is not running on a host, no Slurm command will work from that host — you will see an error like:

```
munge: Error: Unable to connect to /run/munge/munge.socket.2
```

The only exception is the external-facing leg of `slurmrestd`. HTTP clients authenticate with JWT tokens (covered in the next section). But internally, when `slurmrestd` forwards a request to `slurmctld`, it uses MUNGE:

```
HTTP client ──JWT──► slurmrestd ──MUNGE──► slurmctld
```

---

## 3. JWT — The Alternative Authentication

### 3.1 Why JWT Exists in Slurm

MUNGE requires a running `munged` process with access to the shared key. This means MUNGE only works on machines that are **members of the cluster** — the key must be physically present on the host.

External systems — monitoring dashboards, CI/CD pipelines, web portals, custom scripts running on your laptop — cannot (and should not) have the munge key. They need a different way to authenticate.

JWT (JSON Web Tokens) solves this. A token is generated inside the cluster, handed to the external client, and the client presents it with each HTTP request. No daemon needed on the client side — just an HTTP header.

### 3.2 How Slurm Uses JWT

Since you are already familiar with JWT, here is the Slurm-specific usage:

- **Signing key:** `/etc/slurm/jwt_hs256.key` — a 32-byte (256-bit) key, also using HMAC-SHA-256 as the signing algorithm. This is a different key from `munge.key`.
- **Key generation:** The `docker-entrypoint.sh` script generates this key on first boot of slurmdbd: `dd if=/dev/random of=/etc/slurm/jwt_hs256.key bs=32 count=1`. It is shared across slurmdbd, slurmctld, and slurmrestd via the `etc_slurm` Docker volume.
- **Token generation:** `scontrol token lifespan=<seconds>` — run inside the cluster (on slurmctld).
- **Token payload:** Three claims — `iat` (issued at), `exp` (expiration), `sun` (Slurm username — not the standard JWT `sub` claim).
- **Validation:** slurmrestd validates the HMAC signature in-process using the shared key. No external daemon involved.

### 3.3 MUNGE vs JWT — A Structural Comparison

Both mechanisms use HMAC-SHA-256, but they solve fundamentally different trust problems:

| Property | MUNGE | JWT |
|---|---|---|
| **Shared secret** | `munge.key` (128 bytes) | `jwt_hs256.key` (32 bytes) |
| **Signing algorithm** | HMAC-SHA-256 | HMAC-SHA-256 |
| **Where credential is created** | Local `munged` daemon via Unix socket | `slurmctld` via `scontrol token` |
| **Where credential is verified** | Local `munged` daemon via Unix socket | `slurmrestd` (in-process, no daemon) |
| **Credential lifetime** | 300 seconds (default, configurable) | Configurable at generation time |
| **Replay protection** | Yes (`munged` keeps a replay cache) | No (stateless — same token reusable until expiry) |
| **Identity source** | OS-level UID/GID lookup by `munged` | Username embedded in token payload (`sun` claim) |
| **Requires daemon on client?** | Yes (`munged` must be running) | No (just an HTTP header) |
| **Transport** | Attached to Slurm RPC messages over TCP | HTTP `X-SLURM-USER-TOKEN` header |
| **Use case** | All internal cluster communication | External REST API access |

### 3.4 The Key Insight

The fundamental difference is what "trust" means:

- **MUNGE** answers: *"Is this message from a process running as user X on a host that holds the cluster key?"* Trust is tied to **host membership** — if the HMAC verifies, the sender has the munge key, which means they are (or should be) a legitimate cluster node.

- **JWT** answers: *"Does this bearer possess a token that was signed with the signing key?"* Trust is tied to **token possession** — anyone with a valid token can authenticate, regardless of where they are.

This also explains why MUNGE has replay protection and JWT does not. MUNGE credentials are **single-use proofs of a live action** — "I, slurmctld, am telling you right now to run this job." Replaying that credential should fail because it is not a new action. JWT tokens are **reusable bearer tokens for a session** — "I have permission to access the API for the next hour." Using the same token multiple times within its lifetime is expected behavior.

---

## 4. How MUNGE Works in This Docker Cluster

Now that you understand the theory, let's trace exactly how it is implemented in this repository.

### 4.1 Key Generation at Build Time

In the `Dockerfile` (line 199), during the runtime image build:

```dockerfile
RUN set -x \
    && ... \
    && /sbin/create-munge-key \
    && ...
```

`create-munge-key` is a utility that ships with the `munge` package. It reads random bytes from `/dev/urandom` and writes them to `/etc/munge/munge.key` with ownership `munge:munge` and permissions `0400` (read-only by the munge user).

This happens **once** during `docker build`. The key is baked into the Docker image.

### 4.2 Key Distribution via Shared Volume

In `docker-compose.yml`, a named Docker volume is defined:

```yaml
volumes:
  etc_munge:
```

Every Slurm container mounts this volume at `/etc/munge`:

```yaml
slurmdbd:
  volumes:
    - etc_munge:/etc/munge

slurmctld:
  volumes:
    - etc_munge:/etc/munge:z

cpu-worker:
  volumes:
    - etc_munge:/etc/munge

gpu-worker:
  volumes:
    - etc_munge:/etc/munge

slurmrestd:
  volumes:
    - etc_munge:/etc/munge
```

The first container to start (`slurmdbd`, since it only depends on MySQL) populates the volume with the contents of `/etc/munge` from the image — which includes `munge.key`. Every subsequent container mounts the same volume and sees the same key.

This is the Docker equivalent of copying `/etc/munge/munge.key` to every node in a bare-metal cluster (which you would do with Ansible, Puppet, or just `scp`).

### 4.3 munged Startup in the Entrypoint

In `docker-entrypoint.sh`, lines 31-32, **before** any daemon-specific logic:

```bash
echo "---> Starting the MUNGE Authentication service (munged) ..."
gosu munge /usr/sbin/munged
```

This runs unconditionally — regardless of whether the container will become slurmdbd, slurmctld, slurmd, or slurmrestd:

- **`gosu munge`** drops privileges to the `munge` user. `munged` refuses to run as root.
- **`/usr/sbin/munged`** forks into the background (no `-F` flag) and creates the Unix socket at `/run/munge/munge.socket.2`.
- All subsequent Slurm daemons in the same container use this socket for authentication.

### 4.4 Docker vs Production

In a production bare-metal cluster (like TRUBA), the same concepts apply but the mechanisms differ:

| Aspect | This Docker cluster | Production bare-metal |
|---|---|---|
| **Key generation** | `create-munge-key` in Dockerfile | `create-munge-key` on the head node |
| **Key distribution** | Shared Docker volume (`etc_munge`) | `scp`, Ansible, Puppet, or shared NFS |
| **munged startup** | Entrypoint script (runs as PID 1) | systemd (`systemctl start munge`) |
| **Key rotation** | Rebuild image, recreate volume | Copy new key to all nodes, restart munged on each |
| **Multi-host** | N/A (single Docker host) | Must ensure every node has the identical key file |

The Docker approach is simpler because all containers run on the same host and share a volume. In production, distributing and protecting the key across potentially thousands of nodes is one of the admin's responsibilities.

---

## 5. Hands-On Exercises

### 5.1 Inspect the MUNGE Key

Let's start by looking at the key that makes everything work:

```bash
docker exec slurmctld ls -la /etc/munge/
```

Expected output:

```
total 8
drwx------ 2 munge munge 4096 ...  .
drwxr-xr-x 1 root  root  4096 ...  ..
-r-------- 1 munge munge  128 ...  munge.key
```

Notice the permissions: the directory is `0700` (only munge user can enter), and the key file is `0400` (only munge user can read). No other user on the system can read the key.

Look at the raw key bytes:

```bash
docker exec slurmctld xxd /etc/munge/munge.key | head -5
```

Expected output (your bytes will differ):

```
00000000: a1b2 c3d4 e5f6 0718 2930 4152 6374 8596  ........)0ARct..
00000010: b7c8 d9ea fb0c 1d2e 3f40 5162 7384 95a6  ........?@Qbs...
00000020: c7d8 e9fa 0b1c 2d3e 4f50 6172 8394 a5b6  ......->OPar....
00000030: d7e8 f90a 1b2c 3d4e 5f60 7182 93a4 b5c6  .....,=N_`q.....
00000040: e7f8 091a 2b3c 4d5e 6f70 8192 a3b4 c5d6  ....+<M^op......
```

Now verify that every container sees the same key (because they share the `etc_munge` volume):

```bash
docker exec slurmctld md5sum /etc/munge/munge.key
docker exec slurm-cpu-worker-1 md5sum /etc/munge/munge.key
```

Expected: both lines show the **same** hash. If they differ, the shared volume is not working — and MUNGE authentication between these containers would fail.

### 5.2 Create and Decode a MUNGE Credential

Use the `munge` CLI tool to create a credential:

```bash
docker exec slurmctld munge -n
```

Expected output (a long base64-encoded string):

```
MUNGE:AwQFAABuG4a...(long string)...==:
```

The `-n` flag means "null payload" — create a credential with no attached data. The output is the complete credential: header, encoded identity, timestamp, and HMAC signature, all base64-encoded.

Now create one and immediately decode it:

```bash
docker exec slurmctld bash -c "munge -n | unmunge"
```

Expected output:

```
STATUS:           Success (0)
ENCODE_HOST:      slurmctld (172.x.x.x)
ENCODE_TIME:      2026-03-28 12:00:00 +0000 (1743163200)
DECODE_TIME:      2026-03-28 12:00:00 +0000 (1743163200)
TTL:              300
CIPHER:           none (1)
MAC:              sha256 (5)
ZIP:              none (0)
UID:              slurm (990)
GID:              slurm (990)
LENGTH:           0
```

Key fields to understand:

| Field | Meaning |
|---|---|
| `STATUS` | Whether the credential was valid |
| `ENCODE_HOST` | The hostname where the credential was created |
| `ENCODE_TIME` / `DECODE_TIME` | When the credential was created and decoded |
| `TTL` | Time-to-live in seconds (default 300 = 5 minutes) |
| `CIPHER` | Encryption cipher — `none` means the credential is signed but not encrypted |
| `MAC` | The MAC algorithm — `sha256` confirms HMAC-SHA-256 |
| `UID` / `GID` | The identity of the user who created the credential — `slurm (990)` |
| `LENGTH` | Payload length — 0 because we used `-n` (null payload) |

Run the same command twice and compare the output:

```bash
docker exec slurmctld munge -n
docker exec slurmctld munge -n
```

The two credentials are **completely different** even though they encode the same identity. This is because each credential includes a unique timestamp and random components. This is important — it means credentials cannot be predicted.

### 5.3 Cross-Container Credential Validation

Create a credential on slurmctld and validate it on a worker node:

```bash
docker exec slurmctld munge -n > /tmp/munge_cred.txt
docker exec -i slurm-cpu-worker-1 unmunge < /tmp/munge_cred.txt
```

Expected output:

```
STATUS:           Success (0)
ENCODE_HOST:      slurmctld (172.x.x.x)
...
UID:              slurm (990)
GID:              slurm (990)
```

This proves that the shared key works across containers: a credential created by `munged` on slurmctld was successfully validated by `munged` on cpu-worker-1. In a real cluster, this is how slurmd on a compute node verifies that a job launch request really came from slurmctld.

### 5.4 Tamper with a Credential

This exercise demonstrates HMAC's integrity guarantee:

```bash
docker exec slurmctld munge -n > /tmp/munge_cred.txt
```

Now tamper with the credential by changing one character in the middle:

```bash
sed -i 's/A/B/' /tmp/munge_cred.txt
```

Try to decode the tampered credential:

```bash
docker exec -i slurmctld unmunge < /tmp/munge_cred.txt
```

Expected output:

```
STATUS:           Invalid credential (17)
```

Even a single-character change invalidates the entire credential. This is the integrity property of HMAC — any modification to the signed data causes the HMAC to no longer match.

### 5.5 Kill munged and Watch Slurm Break

First, confirm the cluster is healthy:

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

Now kill the munged process inside the slurmctld container:

```bash
docker exec slurmctld pkill munged
```

Try a Slurm command:

```bash
docker exec slurmctld sinfo
```

Expected output:

```
slurm_load_partitions: Unable to contact slurm controller (connect failure)
```

Even `sinfo` — a simple read-only query — fails because it cannot create a MUNGE credential to authenticate its request to slurmctld. No munged = no Slurm.

Bring munged back:

```bash
docker exec slurmctld gosu munge /usr/sbin/munged
```

Verify recovery:

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

Everything works again. In production, if `munged` crashes on a node, **all Slurm operations on that node stop** until `munged` is restarted. This is why monitoring munged health is important for cluster admins.

### 5.6 Replay Protection

MUNGE's replay cache prevents an attacker from capturing a credential and reusing it:

```bash
docker exec slurmctld munge -n > /tmp/munge_cred.txt
```

Decode it (first use — should succeed):

```bash
docker exec -i slurmctld unmunge < /tmp/munge_cred.txt
```

```
STATUS:           Success (0)
...
```

Decode the **same credential** again:

```bash
docker exec -i slurmctld unmunge < /tmp/munge_cred.txt
```

```
STATUS:           Replayed credential (15)
```

The second decode fails because `munged` remembers that it has already seen this exact credential. It keeps a cache of recently decoded credentials (within the TTL window) and rejects duplicates. This prevents replay attacks — an attacker who captures a valid "run job as root" credential from the network cannot simply send it again.

### 5.7 JWT Contrast Exercise

Generate a JWT token inside the cluster:

```bash
docker exec slurmctld scontrol token lifespan=60
```

Expected output:

```
SLURM_JWT=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJleHA...
```

Unlike MUNGE credentials, JWT tokens are human-inspectable. Split the token on `.` and base64-decode the header and payload:

```bash
docker exec slurmctld bash -c "scontrol token lifespan=60 | cut -d= -f2- | cut -d. -f1 | base64 -d 2>/dev/null; echo"
docker exec slurmctld bash -c "scontrol token lifespan=60 | cut -d= -f2- | cut -d. -f2 | base64 -d 2>/dev/null; echo"
```

Expected output (approximately):

```
{"alg":"HS256","typ":"JWT"}
{"exp":1743163260,"iat":1743163200,"sun":"root"}
```

Key contrast with MUNGE:

| Property | MUNGE credential | JWT token |
|---|---|---|
| **Readable?** | No — opaque binary, needs `unmunge` to decode | Yes — base64-encoded JSON, human-readable |
| **Identity** | Determined by OS (munged looks up UID/GID) | Self-declared in payload (`sun` claim), verified by signature |
| **Reusable?** | No — replay cache rejects reuse | Yes — valid until expiration |
| **Requires daemon?** | Yes (munged on both ends) | No (just the signing key) |

---

## 6. Key Takeaways

1. **MUNGE provides authentication, not encryption.** Slurm messages are signed (proving who sent them) but not encrypted (anyone on the network can read the contents). MUNGE only answers "who sent this?" — not "can anyone else see this?"

2. **HMAC-SHA-256 is the core primitive.** Both MUNGE and JWT use it. The double-hash construction `H((K'⊕opad) ‖ H((K'⊕ipad) ‖ m))` prevents length extension attacks that would break a naive `H(key ‖ message)` approach.

3. **The munge key is the single point of trust.** If it leaks, an attacker can forge credentials for any user from any host. Protect it like a root private key. In this Docker cluster, it lives in a shared volume; in production, distribute it securely and restrict file permissions.

4. **Every Slurm RPC is MUNGE-authenticated.** Including read-only commands like `sinfo`. No running `munged` on a host means no Slurm operations from that host.

5. **JWT serves a different trust model.** MUNGE proves host membership + OS identity (you must have the key on the host and be the user the OS says you are). JWT proves token possession (anyone with a valid token can authenticate). MUNGE has replay protection; JWT tokens are stateless and reusable.

6. **In Docker, a shared volume distributes the key.** In production, you would use Ansible, Puppet, `scp`, or a secrets management system. The key must be identical on every node, clocks must be synchronized, and `munged` must be running everywhere.

---

**Previous lesson:** [01-daemons.md](01-daemons.md) — Build, Boot, and Observe the Daemons

**Next lesson:** [03-configuration.md](03-configuration.md) — A deep dive into every configuration file, what each directive does, and how to make changes safely.
