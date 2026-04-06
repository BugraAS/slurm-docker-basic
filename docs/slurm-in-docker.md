# Running SLURM Inside Docker: A Minimal Setup

This document covers the non-obvious problems you will hit when running
`slurmctld`, `slurmd`, and `munge` inside Docker containers, and the reasoning
behind every workaround in this project. It assumes familiarity with SLURM's
architecture (controller/compute split, partitions, node registration) but not
necessarily with how its daemons interact with the Linux init system and kernel
interfaces they expect.

Versions tested: SLURM 22.05.9, Munge 0.5.13, Rocky Linux 9, Docker with
cgroup v2 host.

---

## Table of Contents

1. [Architecture Overview](#architecture-overview)
2. [Munge in Containers](#munge-in-containers)
3. [Cgroup v2: The Main Obstacle](#cgroup-v2-the-main-obstacle)
4. [The Entrypoint Pattern](#the-entrypoint-pattern)
5. [slurm.conf for Containers](#slurmconf-for-containers)
6. [Networking](#networking)
7. [Common Failure Modes](#common-failure-modes)

---

## Architecture Overview

The minimal viable SLURM cluster in Docker is two containers sharing a network:

```
 controller (slurmctld)          worker (slurmd)
 +-----------------------+       +-----------------------+
 | munge -> slurmctld -D |       | munge -> slurmd -D    |
 | /data/slurm.conf (ro) |       | /data/slurm.conf (ro) |
 | /data/munge.key  (ro) |       | /data/munge.key  (ro) |
 +-----------------------+       +-----------------------+
           |                               |
           +----------- slurm_net ---------+
```

Both containers run from the same image. The entrypoint starts `munged` first,
then `exec`s into whichever daemon is passed as the command (`slurmctld -D` or
`slurmd -D`). The `-D` flag keeps the daemon in the foreground so Docker can
track the process lifecycle (PID 1).

The `slurm.conf` and `munge.key` are bind-mounted read-only from a shared
`data/` directory. This avoids baking config into the image and guarantees both
sides see identical configuration, which SLURM requires — a mismatch in
`slurm.conf` between controller and compute causes silent registration
failures.

---

## Munge in Containers

Munge provides symmetric-key authentication between SLURM daemons. It is
simple in concept (shared secret, HMAC-signed credentials) but aggressively
paranoid about filesystem permissions, which creates problems in containers.

### The Permission Matrix

Munge checks ownership and modes on several directories at startup. Getting any
one wrong produces a different failure:

| Path              | Required Owner | Required Mode | What Breaks                                      |
| ----------------- | -------------- | ------------- | ------------------------------------------------ |
| `/etc/munge/`     | `munge:munge`  | 0700          | `munged` refuses to read the key                 |
| `/var/log/munge/` | `munge:munge`  | 0700          | `munged` refuses to start ("insecure logfile")   |
| `/var/lib/munge/` | `munge:munge`  | 0700          | `munged` refuses to start ("insecure" seed dir)  |
| `/var/run/munge/` | `munge:munge`  | 0755          | SLURM daemons get "Permission denied" on socket  |
| `munge.key`       | `munge:munge`  | 0400          | `munged` refuses to read the key                 |

The `/var/run/munge/` case is the non-obvious one: you might expect 0700 like
the others, but the munge socket inside this directory needs to be accessible
by the SLURM daemons (which run as `slurm` or `root`, not `munge`). Setting it
to 0700 makes the socket invisible to SLURM.

### Running as the `munge` User

Even with correct permissions, `munged` may refuse to start in a container if
run as root, because its ownership validation walks up the directory tree and
can be confused by the container's filesystem layering (overlayfs mounts, tmpfs
for `/var/run`, etc.).

The solution is to start `munged` as the `munge` user via `runuser`:

```bash
runuser -u munge -- /usr/sbin/munged
```

This way `munged`'s permission checks pass naturally — the process owner
matches the directory ownership — and no `--force` flag is needed. This is the
same approach used by the full `slurm-docker-cluster` project (which uses
`gosu` instead of `runuser`).

### Shared Key Distribution

The `munge.key` must be byte-identical on every node. In this setup it is
bind-mounted from the host and then copied into `/etc/munge/` at runtime
(because munge rejects keys on read-only filesystems or with wrong ownership).

Generate it once:

```bash
dd if=/dev/urandom of=data/munge.key bs=1024 count=1
```

Do not regenerate it per-container. Do not volume-mount it directly to
`/etc/munge/munge.key` — munge checks the ownership of the file itself, and
bind-mounted files inherit the host UID which may not map to the container's
`munge` user.

---

## Cgroup v2: The Main Obstacle

This is where most of the debugging time goes. SLURM uses cgroups to constrain
job resources (CPU, memory, devices). On bare metal with systemd, this works
transparently. In containers, almost nothing about the cgroup environment
matches what SLURM expects.

### What SLURM Expects

SLURM 22.05 on a cgroup v2 system assumes:

1. `/sys/fs/cgroup` is a cgroup2 filesystem
2. The path `/sys/fs/cgroup/system.slice/slurmstepd.scope/` exists (normally
   created by systemd when the `slurmstepd` service scope is activated)
3. It can create subdirectories under that scope for each job step
4. It can write its own PID into `cgroup.procs` files
5. The cgroup controllers (`cpuset`, `cpu`, `memory`, `pids`) are delegated
   down through the hierarchy via `cgroup.subtree_control`

In a container, **none of these are true by default**.

### The PID Namespace Problem

Docker runs each container in its own PID namespace. The main process is PID 1
inside the container, but some other PID (e.g. 48291) on the host. When SLURM
writes PID 1 to a `cgroup.procs` file:

- If the cgroup filesystem is the **host's** (bind-mounted `/sys/fs/cgroup`):
  the kernel rejects the write because PID 1 (the container's view) doesn't
  map to the same process the host's cgroup namespace sees. You get:
  ```
  write error: No such file or directory
  ```
  This error is misleading — the file exists, but the PID doesn't resolve in
  the host's PID namespace.

- If the cgroup filesystem is the **container's own** (Docker's default cgroup
  namespace): the `system.slice` directory doesn't exist because the container
  has a minimal cgroup root with no systemd-managed slices.

### The Solution: `cgroup: host` + Host Cgroup Mount

The working combination is:

```yaml
worker:
  privileged: true
  cgroup: host          # share the host's cgroup namespace
  cgroup_parent: system.slice
  volumes:
    - /sys/fs/cgroup:/sys/fs/cgroup:rw
```

This gives the container:

- **Visibility** into the host's full cgroup hierarchy (the bind mount)
- **Correct PID mapping** so writes to `cgroup.procs` resolve properly
  (`cgroup: host` means the container shares the host's cgroup namespace, so
  PID 1 inside the container maps correctly)
- **Placement** under `system.slice` where SLURM expects to find itself

The entrypoint then creates the missing scope directory:

```bash
mkdir -p /sys/fs/cgroup/system.slice/slurmstepd.scope
echo "+cpuset +cpu +io +memory +pids" > \
    /sys/fs/cgroup/system.slice/cgroup.subtree_control 2>/dev/null || true
echo "+cpuset +cpu +io +memory +pids" > \
    /sys/fs/cgroup/system.slice/slurmstepd.scope/cgroup.subtree_control 2>/dev/null || true
```

The `2>/dev/null || true` on the `subtree_control` writes is intentional — not
all controllers may be available (e.g. `io` on some systems), and SLURM can
function with a subset. The `mkdir` will succeed because the host's
`system.slice` already exists and the container has write access via
`privileged: true`.

### Why `privileged: true` Is Required

Without `privileged`, the container cannot:

- Write to cgroup control files (`cgroup.subtree_control`, `cgroup.procs`)
- Create directories under `/sys/fs/cgroup/system.slice/`
- Allow `slurmd` to manage job cgroups at runtime

There is no granular capability that replaces this for SLURM's cgroup usage.
`CAP_SYS_ADMIN` alone is insufficient because Docker's default seccomp and
AppArmor profiles still block cgroup filesystem writes.

### cgroup.conf

The SLURM `cgroup.conf` for containers needs these settings:

```
IgnoreSystemd=yes
CgroupAutomount=no
ConstrainCores=no
ConstrainDevices=no
ConstrainRAMSpace=no
ConstrainSwapSpace=no
```

- `IgnoreSystemd=yes` — SLURM normally asks systemd (via D-Bus) to create
  transient scopes for job steps. There is no systemd in the container, and
  even with `cgroup: host`, the host's systemd is not accessible from inside.
  This flag tells SLURM to manage the cgroup hierarchy directly.

- `CgroupAutomount=no` — Prevents SLURM from trying to mount the cgroup
  filesystem itself. It is already mounted (from the host bind mount). Letting
  SLURM attempt a mount will either fail or create a nested mount that shadows
  the host's hierarchy.

- `Constrain*=no` — Disables cgroup-based resource enforcement for CPU cores,
  devices, RAM, and swap. Without these, `slurmd` would attempt to enable
  cgroup controllers and log errors when they are not fully delegated from the
  host (e.g. `Controller cpuset is not enabled!`). Disabling them suppresses
  the errors and is the correct setting for a test cluster where OS-level
  enforcement is not needed. The controller still tracks resource allocations
  for scheduling — these flags only control whether the kernel enforces limits
  on running jobs.

### Cgroup Controller Warnings

If you see errors like `Controller cpuset is not enabled!` on startup, it means
the `Constrain*` options in `cgroup.conf` are not all set to `no`. The
entrypoint generates a `cgroup.conf` that explicitly disables all constraints,
which suppresses these warnings. See the [cgroup.conf](#cgroupconf) section
above for details on what this means for resource enforcement.

---

## The Entrypoint Pattern

Both containers use the same image and the same entrypoint. The daemon to run
is passed as the Docker `command`, and the entrypoint does shared setup before
`exec`ing into it.

```bash
exec "$@"
```

This replaces the shell with the daemon process, making it PID 1. This matters
because:

1. Docker sends `SIGTERM` to PID 1 on `docker stop` — the daemon receives it
   directly and can shut down gracefully (save state, flush logs)
2. Docker's health checks and restart policies monitor PID 1's exit code
3. If the shell stayed as PID 1, signals would not propagate to the daemon
   and `docker stop` would hang until the timeout

The conditional cgroup setup (`if [ "$1" = "slurmd" ]`) means only the worker
container creates the cgroup scope. The controller doesn't need cgroup access
since it only schedules work, it doesn't execute it.

---

## slurm.conf for Containers

Key configuration choices and their reasoning:

### Authentication Without a Database

```
AccountingStorageType=accounting_storage/none
JobCompType=jobcomp/none
JobAcctGatherType=jobacct_gather/none
```

This eliminates the dependency on `slurmdbd` and MySQL/MariaDB. Without these,
you lose `sacct` (job history), fair-share scheduling, and QOS — but the
cluster is fully functional for submitting and running jobs.

### Process Tracking

```
ProctrackType=proctrack/linuxproc
```

The alternative `proctrack/cgroup` requires fully functional cgroup delegation.
`linuxproc` uses `/proc` filesystem scanning instead, which works everywhere
but cannot track processes that double-fork or reparent to init. For a test
cluster this is the right tradeoff.

### Dynamic Node Registration

```
SlurmdParameters=config_overrides
MaxNodeCount=10
NodeSet=dynamic_nodes Feature=dynamic
PartitionName=debug Nodes=dynamic_nodes Default=YES MaxTime=INFINITE State=UP
```

With dynamic registration, you do not hardcode `NodeName=worker CPUs=4
RealMemory=15761` in the config. Instead, the worker self-registers at startup
with:

```
slurmd -D -Z -N worker --conf Feature=dynamic
```

- `-Z` — "dynamic node" mode, register with the controller on first contact
- `-N worker` — the name this node registers as
- `--conf Feature=dynamic` — tags the node with the `dynamic` feature so it
  matches the `NodeSet` definition

This means you can scale workers (change `docker compose up --scale worker=3`)
without editing `slurm.conf`. Each worker picks up its hostname automatically.
The `MaxNodeCount` sets an upper bound on how many dynamic nodes the controller
will accept.

### Hostname = Container Name

```yaml
hostname: controller   # in docker-compose.yml
SlurmctldHost=controller   # in slurm.conf
```

Docker Compose's internal DNS resolves container hostnames on the shared
network. The `SlurmctldHost` in `slurm.conf` must match the controller
container's hostname exactly. If they don't match, `slurmd` will resolve the
address but `slurmctld` will reject the connection because the hostname in the
RPC doesn't match its configured identity.

---

## Networking

Docker Compose creates a bridge network (`slurm_net`) with automatic DNS. Each
container can reach others by hostname. This is sufficient for SLURM because:

- `slurmd` connects **to** `slurmctld` (outbound from worker to controller)
- `slurmctld` connects **back to** `slurmd` for job launch (outbound from
  controller to worker)
- Munge credentials are validated locally (no network round-trip)

No ports need to be published to the host unless you want to submit jobs from
outside the Docker network. The default SLURM ports (6817 for `slurmctld`,
6818 for `slurmd`) are open between containers on the bridge network.

---

## Common Failure Modes

### `slurmd` exits immediately, restarts in a loop

**Check:** `docker compose logs worker`

Most likely cause: cgroup initialization failure. Verify that `cgroup: host`,
`cgroup_parent: system.slice`, and the `/sys/fs/cgroup` mount are all present
in `docker-compose.yml`, and that the entrypoint creates
`/sys/fs/cgroup/system.slice/slurmstepd.scope`.

### `slurmctld` starts but `sinfo` shows no nodes

**Check:** `docker compose logs worker | grep -i error`

The worker may have started but failed to register. Common causes:

- `slurm.conf` mismatch between containers (different bind-mount paths or
  stale cached config)
- DNS resolution failure (worker can't reach hostname `controller`)
- Munge key mismatch (different `munge.key` files or corruption during copy)

### `srun` hangs indefinitely

**Check:** `sinfo` — if the node state is `drain` or `down`, the worker
registered but was marked unavailable.

`scontrol update nodename=worker state=idle` to reset it. If it keeps
draining, check `slurmd` logs for the root cause (usually cgroup or
communication errors).

### `Munge encode failed: No such file or directory`

Munge socket is missing. Either `munged` didn't start (check its log output in
container logs) or `/var/run/munge` has wrong permissions (needs 0755, not
0700).

### Jobs run but resource limits don't apply

Expected if the cgroup controller warnings are present. Jobs execute via
`proctrack/linuxproc` which tracks processes but does not enforce CPU or memory
limits. To get enforcement, the host's cgroup hierarchy must delegate all
controllers down through `system.slice` and the container's scope.
