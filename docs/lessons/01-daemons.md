# Lesson 1: Build, Boot, and Observe the Daemons

**Goal:** Understand what processes make up a Slurm cluster and how they depend on each other.

**Estimated time:** 30-45 minutes

**Prerequisites:** You have used `sbatch` and `squeue` on TRUBA or another HPC cluster. You are comfortable running Docker commands. You do NOT need prior Slurm admin experience.

---

## 1. Environment Setup

Before we begin, you need a running cluster. If you have not set one up yet, follow these steps from the repository root:

```bash
# 1. Verify Docker and docker-buildx are installed
docker --version
# Docker version 28.x.x or similar

docker buildx version
# github.com/docker/buildx v0.21.x or similar
# If this fails, install docker-buildx:
#   Arch Linux: pacman -S docker-buildx
#   Ubuntu/Debian: apt install docker-buildx-plugin

# 2. Create your environment file from the example
cp .env.example .env

# 3. Build the Docker image (this compiles Slurm from source -- takes 5-10 minutes on first run)
make build

# 4. Start the cluster
make up
```

Wait about 30 seconds for all services to come up, then verify:

```bash
make status
```

You should see something like:

```
=== Containers ===
NAME              IMAGE                               ...  STATUS                    PORTS
mysql             mariadb:12                           ...  Up 2 minutes (healthy)
slurm-cpu-worker-1  slurm-docker-cluster:25.11.2      ...  Up 2 minutes (healthy)
slurm-cpu-worker-2  slurm-docker-cluster:25.11.2      ...  Up 2 minutes (healthy)
slurmctld         slurm-docker-cluster:25.11.2         ...  Up 2 minutes (healthy)
slurmdbd          slurm-docker-cluster:25.11.2         ...  Up 2 minutes (healthy)
slurmrestd        slurm-docker-cluster:25.11.2         ...  Up 2 minutes (healthy)

=== Cluster ===
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

If you see `idle` nodes in the cluster output, you are ready. If you see `Not ready`, wait another 20 seconds and try `make status` again.

---

## 2. What Is a Slurm Cluster? (The Admin Perspective)

As a TRUBA user, you interact with Slurm through `sbatch`, `squeue`, `scancel`, and maybe `srun`. From your perspective, you submit a job and it runs somewhere. But behind that simple interface, several cooperating processes (daemons) work together to make it happen.

As an admin, you need to understand **all** of these daemons: what they do, how they start, what happens when one fails, and how they communicate.

Here is the full picture:

```
                    +----------+
                    |  MariaDB |  (stores accounting data)
                    +----+-----+
                         |
                    +----+-----+
                    | slurmdbd |  (database daemon -- talks to MariaDB)
                    +----+-----+
                         |
                    +----+-----+
          +---------+ slurmctld |  (controller -- the brain)
          |         +----+-----+
          |              |
    +-----+------+  +----+-----+  +----+-----+
    | slurmrestd |  |  slurmd  |  |  slurmd  |   ...more workers
    +------------+  | (node c1)|  | (node c2)|
                    +----------+  +----------+
```

Every box in this diagram is a separate process, and in our Docker setup, most of them run in separate containers.

---

## 3. The Daemons, One by One

### 3.1 munged -- The Authentication Layer

**munged is NOT a Slurm daemon.** It is part of MUNGE (MUNGE Uid 'N' Gid Emporium), a separate open-source project. It provides cryptographic authentication so that Slurm daemons can verify each other's identity.

Every Slurm container in this cluster runs munged **inside** the container -- it is not a separate Docker service. When a container starts, the very first thing `docker-entrypoint.sh` does is:

```bash
echo "---> Starting the MUNGE Authentication service (munged) ..."
gosu munge /usr/sbin/munged
```

This happens before any Slurm daemon starts. All Slurm daemons in the same container then use the running munged process for authentication.

**Why does this matter?** If munged is not running, no Slurm daemon can authenticate messages. You will see errors like `munge: Error: Unable to connect to /run/munge/munge.socket.2`.

### 3.2 slurmdbd -- The Database Daemon

**What it does:** slurmdbd is the database daemon. It is the **only** Slurm component that talks to the database (MariaDB in our cluster). It stores:

- Job history (every job that has ever run)
- Accounting data (who used how many resources)
- User/account associations (who is allowed to use what)
- Fair-share usage data
- QOS definitions

**Important limitation:** Slurm's database daemon only supports MySQL/MariaDB as a backend. Not PostgreSQL, not MongoDB, not SQLite -- only MySQL/MariaDB. This is a hard constraint in the Slurm source code.

**In our cluster:** slurmdbd runs in its own container (`slurmdbd`) and listens on port 6819.

### 3.3 slurmctld -- The Controller (The Brain)

**What it does:** slurmctld is the central scheduler and controller. It:

- Receives job submissions (`sbatch`, `srun`)
- Decides which jobs run where (scheduling)
- Tracks the state of every node (up, down, idle, allocated)
- Enforces resource limits and partition policies
- Holds all of this state **in memory**

That last point is critical and we will revisit it in Section 6.

**In our cluster:** slurmctld runs in the `slurmctld` container, listening on port 6817.

### 3.4 slurmd -- The Worker Daemon

**What it does:** slurmd runs on every compute node. It:

- Waits for instructions from slurmctld
- Launches and monitors job steps
- Reports node status (resource availability, health) back to slurmctld
- Cleans up after jobs finish

**In our cluster:** Each CPU worker container runs one slurmd process. With the default configuration, you get two CPU workers: `c1` and `c2`. These register themselves dynamically using `slurmd -Z` (the `-Z` flag means "register yourself with the controller, don't require a static config entry").

### 3.5 slurmrestd -- The REST API

**What it does:** slurmrestd provides an HTTP/REST API to Slurm. It lets external tools (monitoring dashboards, web portals, CI/CD pipelines) interact with the cluster without needing Slurm command-line tools installed.

**In our cluster:** slurmrestd runs in its own container and listens on port 6820, using JWT (JSON Web Token) authentication.

---

## 4. Startup Order and Why It Matters

Slurm daemons have strict dependencies. If you start them in the wrong order, they fail or hang. The correct order is:

```
MariaDB  -->  slurmdbd  -->  slurmctld  -->  slurmd / slurmrestd
```

### 4.1 How Docker Compose Enforces This

Open `docker-compose.yml` and look at the `depends_on` chains:

```yaml
slurmdbd:
  depends_on:
    mysql:
      condition: service_healthy    # Wait until MariaDB passes healthcheck

slurmctld:
  depends_on:
    slurmdbd:
      condition: service_healthy    # Wait until slurmdbd passes healthcheck

slurmrestd:
  depends_on:
    slurmctld:
      condition: service_healthy    # Wait until slurmctld passes healthcheck

cpu-worker:
  depends_on:
    slurmctld:
      condition: service_healthy    # Wait until slurmctld passes healthcheck
```

Docker Compose will not start a service until its dependency passes its health check. Each service has a healthcheck defined (e.g., slurmctld uses `scontrol ping`).

### 4.2 How the Entrypoint Script Adds a Second Layer

Docker Compose `depends_on` only controls *container start order*. But the daemon inside might not be ready even though the container started. So `docker-entrypoint.sh` adds its own wait loops:

**slurmdbd waits for MySQL:**
```bash
until echo "SELECT 1" | mysql -h mysql -u${MYSQL_USER} -p${MYSQL_PASSWORD} 2>&1 > /dev/null
do
    echo "-- Waiting for database to become active ..."
    sleep 2
done
```

**slurmctld waits for slurmdbd:**
```bash
until 2>/dev/null >/dev/tcp/slurmdbd/6819
do
    echo "-- slurmdbd is not available.  Sleeping ..."
    sleep 2
done
```

**slurmd and slurmrestd wait for slurmctld:**
```bash
until 2>/dev/null >/dev/tcp/slurmctld/6817
do
    echo "-- slurmctld is not available.  Sleeping ..."
    sleep 2
done
```

This double-layer approach (Docker Compose healthcheck + entrypoint wait loop) ensures that daemons only start when their upstream dependency is truly ready.

---

## 5. Hands-On Exploration

Now let's look inside the running cluster. Run each command below and compare your output to the expected output shown.

### 5.1 Cluster Overview

```bash
make status
```

Expected output (exact node names may vary):

```
=== Containers ===
NAME                   IMAGE                            ...  STATUS                    PORTS
mysql                  mariadb:12                       ...  Up 5 minutes (healthy)
slurm-cpu-worker-1     slurm-docker-cluster:25.11.2     ...  Up 5 minutes (healthy)
slurm-cpu-worker-2     slurm-docker-cluster:25.11.2     ...  Up 5 minutes (healthy)
slurmctld              slurm-docker-cluster:25.11.2     ...  Up 5 minutes (healthy)
slurmdbd               slurm-docker-cluster:25.11.2     ...  Up 5 minutes (healthy)
slurmrestd             slurm-docker-cluster:25.11.2     ...  Up 5 minutes (healthy)

=== Cluster ===
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

Notice: 6 containers total, but only 2 compute nodes in the Slurm cluster. MariaDB, slurmdbd, slurmctld, and slurmrestd are infrastructure -- they do not run user jobs.

### 5.2 Look Inside a Container

```bash
docker exec slurmctld ps aux
```

Expected output:

```
USER       PID %CPU %MEM    VSZ   RSS TTY      STAT START   TIME COMMAND
munge        1  0.0  0.0  ...    ...  ?        Ssl  ...     ...  /usr/sbin/munged
slurm       48  0.3  0.1  ...    ...  ?        Sl   ...     ...  /usr/sbin/slurmctld -i -Dvvv
root        92  0.0  0.0  ...    ...  ?        Rs+  ...     ...  ps aux
```

**Key observation:** Two long-running processes inside the slurmctld container:
1. `munged` (PID 1, runs as user `munge`) -- the authentication daemon
2. `slurmctld` (runs as user `slurm`) -- the controller daemon

This is a common pattern in Docker-based Slurm: each container runs munged plus one Slurm daemon.

### 5.3 Look at Boot Messages

```bash
docker logs slurmdbd 2>&1 | head -20
```

Expected output:

```
---> Starting the MUNGE Authentication service (munged) ...
---> Starting the Slurm Database Daemon (slurmdbd) ...
-- Database is now active ...
slurmdbd: debug2: ...
slurmdbd: debug:  ...
```

Notice the sequence: MUNGE first, then the wait-for-MySQL loop (which passed immediately here), then slurmdbd starts.

Try the same for slurmctld:

```bash
docker logs slurmctld 2>&1 | head -20
```

```
---> Starting the MUNGE Authentication service (munged) ...
---> Waiting for slurmdbd to become active before starting slurmctld ...
-- slurmdbd is now active ...
---> Starting the Slurm Controller Daemon (slurmctld) ...
slurmctld: ...
```

And for a worker:

```bash
docker logs slurm-cpu-worker-1 2>&1 | head -20
```

```
---> Starting the MUNGE Authentication service (munged) ...
---> Waiting for slurmctld to become active before starting dynamic slurmd...
-- slurmctld is now active ...
---> Dynamic CPU worker registering as: c1
---> Starting slurmd in dynamic registration mode (-Z)...
slurmd: ...
```

### 5.4 Verify the Cluster Works

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

```bash
docker exec slurmctld scontrol ping
```

```
Slurmctld(primary) at slurmctld is UP
```

```bash
docker exec slurmctld scontrol show nodes
```

```
NodeName=c1 Arch=x86_64 CoresPerSocket=... CPUAlloc=0 CPUEfctv=... CPUTot=...
   ...
   State=IDLE ...
   ...
NodeName=c2 Arch=x86_64 CoresPerSocket=... CPUAlloc=0 CPUEfctv=... CPUTot=...
   ...
   State=IDLE ...
```

This shows the detailed state of each compute node as the controller sees it.

### 5.5 Submit a Test Job

Let's submit a quick job to make sure everything works end-to-end:

```bash
docker exec slurmctld bash -c "cd /data && sbatch --wrap='echo Hello from \$(hostname)' && sleep 3 && cat slurm-*.out 2>/dev/null | tail -5"
```

Expected output:

```
Submitted batch job 2
Hello from c1
```

The job was submitted, scheduled by slurmctld, sent to a worker (c1 or c2), executed by slurmd, and the output was written to `/data/slurm-2.out`.

---

## 6. Experiment: What Happens When slurmdbd Goes Down?

This is the most important lesson in this section. It reveals a critical architectural property of Slurm.

### Step 1: Confirm the cluster is healthy

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

### Step 2: Stop slurmdbd

```bash
docker compose stop slurmdbd
```

```
[+] Stopping 1/1
 ✔ Container slurmdbd  Stopped
```

### Step 3: Can you still submit jobs?

```bash
docker exec slurmctld bash -c "cd /data && sbatch --wrap='echo DB is down but I still work' && sleep 3 && squeue"
```

Expected output:

```
Submitted batch job 3
             JOBID PARTITION     NAME     USER ST       TIME  NODES NODELIST(REASON)
```

**Yes, jobs still run!** The job was submitted, scheduled, and executed, even though the database daemon is completely stopped.

**Why?** Because slurmctld holds all scheduling state **in memory**. It does not need slurmdbd to make scheduling decisions. The database is only needed for:

- Recording job history (accounting)
- Looking up fair-share usage
- Enforcing account-based limits (if configured)
- Running `sacct` or `sacctmgr` commands

### Step 4: Try an accounting command

```bash
docker exec slurmctld sacct
```

Expected output:

```
slurm_persist_conn_open_without_init: failed to open persistent connection to host:slurmdbd:6819
sacct: error: Problem talking to the database: Connection refused
```

This fails because `sacct` needs to query slurmdbd, which is down.

### Step 5: Bring slurmdbd back

```bash
docker compose start slurmdbd
```

```
[+] Starting 1/1
 ✔ Container slurmdbd  Started
```

Wait about 10 seconds for it to reconnect, then:

```bash
docker exec slurmctld sacct --format=JobID,JobName,State,ExitCode --starttime=today
```

Expected output:

```
JobID           JobName      State ExitCode
------------ ---------- ---------- --------
2                  wrap  COMPLETED      0:0
2.batch           batch  COMPLETED      0:0
3                  wrap  COMPLETED      0:0
3.batch           batch  COMPLETED      0:0
```

Notice that **even the job submitted while slurmdbd was down** appears in the accounting database. slurmctld buffers accounting messages and replays them when slurmdbd reconnects. No data was lost.

### Discussion: Is This a Security Problem?

No. When slurmdbd is down, slurmctld still enforces all its in-memory access controls (partitions, user permissions, resource limits). What you lose:

- **AccountingStorageEnforce checks** -- if you have configured rules like "user X can only use 1000 CPU-hours per month," those checks might not update correctly while slurmdbd is offline.
- **Fair-share recalculation** -- priority based on historical usage will use stale data.
- **sacctmgr changes** -- you cannot add/remove accounts or users while slurmdbd is down.
- **sacct queries** -- you cannot look up job history.

The alternative design -- halt all scheduling when the database is unavailable -- would be catastrophic on a production cluster. Imagine 10,000 running jobs being killed because the database had a 5-minute hiccup. Slurm's design of "keep scheduling, buffer accounting" is intentional.

Admins can tune how strict the coupling is using the `AccountingStorageEnforce` directive in `slurm.conf`. For example, setting `AccountingStorageEnforce=associations,limits` would make slurmctld reject jobs for unknown accounts, but scheduling for known accounts would still continue even if slurmdbd is temporarily down.

---

## 7. Container Naming

You may have noticed an inconsistency in container names:

| Service      | Container Name          | Why?                                  |
|-------------|------------------------|---------------------------------------|
| mysql       | `mysql`                | Explicit `container_name` in compose  |
| slurmdbd    | `slurmdbd`             | Explicit `container_name` in compose  |
| slurmctld   | `slurmctld`            | Explicit `container_name` in compose  |
| slurmrestd  | `slurmrestd`           | Explicit `container_name` in compose  |
| cpu-worker  | `slurm-cpu-worker-1`   | Docker Compose auto-generated         |
| cpu-worker  | `slurm-cpu-worker-2`   | Docker Compose auto-generated         |

The infrastructure services (mysql, slurmdbd, slurmctld, slurmrestd) have fixed names because there is exactly one of each, and other services need to find them by hostname.

Worker containers use Docker Compose's auto-generated naming: `{project}-{service}-{replica}`. The project name comes from `COMPOSE_PROJECT_NAME=slurm` in `.env`. This is why workers are named `slurm-cpu-worker-1`, `slurm-cpu-worker-2`, etc.

Inside Slurm, these workers register with short names (`c1`, `c2`) derived from the replica number. So when you use Slurm commands, you refer to `c1`; when you use Docker commands, you refer to `slurm-cpu-worker-1`.

```bash
# Slurm knows them as c1, c2:
docker exec slurmctld sinfo -N

# Docker knows them as slurm-cpu-worker-1, slurm-cpu-worker-2:
docker compose ps cpu-worker
```

---

## 8. Key Takeaways

1. **A Slurm cluster has four daemons:** slurmdbd (database), slurmctld (controller), slurmd (worker), and slurmrestd (REST API). Plus munged for authentication, which runs inside every container.

2. **Startup order matters:** MySQL -> slurmdbd -> slurmctld -> slurmd/slurmrestd. Both Docker Compose healthchecks and entrypoint wait-loops enforce this.

3. **slurmctld is the brain** and holds all scheduling state in memory. The database (slurmdbd) is for accounting and history, not for scheduling.

4. **slurmdbd going down does not stop the cluster.** Jobs keep running, new jobs can be submitted. Only accounting queries fail. Accounting data is buffered and replayed when the database reconnects.

5. **munged is not a Slurm daemon.** It is a MUNGE authentication service that runs inside every Slurm container and must start before any Slurm daemon.

6. **Workers self-register dynamically** using `slurmd -Z`. They are not statically listed in `slurm.conf`. The controller allows up to `MaxNodeCount=100` dynamic registrations.

---

**Next lesson:** [02-authentication.md](02-authentication.md) -- How Slurm daemons prove identity to each other using MUNGE and JWT.
