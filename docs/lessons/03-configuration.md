# Lesson 3: Configuration Deep Dive

**Goal:** Understand what every key configuration directive does, how Slurm's config files are structured, and how to safely make changes.

**Estimated time:** 45-60 minutes

**Prerequisites:** Complete [Lessons 1-2](01-daemons.md). Your cluster should be running (`make status` shows healthy containers and idle nodes).

---

## 1. Overview: Slurm's Configuration Files

Slurm uses several configuration files, all located in `/etc/slurm/` on every node. Here is what our cluster uses:

| File              | Purpose                            | Required? |
|-------------------|------------------------------------|-----------|
| `slurm.conf`     | Main configuration (scheduler, nodes, partitions) | Yes |
| `slurmdbd.conf`  | Database daemon configuration      | Yes (if using slurmdbd) |
| `cgroup.conf`    | Linux cgroup resource enforcement  | Yes (if using cgroup plugin) |
| `gres.conf`      | Generic resource definitions (GPUs)| Only with GPUs |
| `job_submit.lua`  | Lua job submission hook           | Only if JobSubmitPlugins=lua |

In our repository, these live in two places:

```
config/
  25.11/
    slurm.conf            <-- Version-specific (Slurm 25.11.x)
  25.05/
    slurm.conf            <-- Version-specific (Slurm 25.05.x)
  common/
    slurmdbd.conf         <-- Shared across versions
    cgroup.conf           <-- Shared across versions
    gres.conf             <-- Shared across versions
    job_submit.lua        <-- Shared across versions
```

The version-specific directories exist because `slurm.conf` directives sometimes change between releases. Right now, the 25.11 and 25.05 configs are nearly identical, but as Slurm evolves, they will diverge. The `common/` files are things that rarely change between versions.

During `docker build`, the Dockerfile copies the correct version's `slurm.conf` and all common configs into `/etc/slurm/` inside the image.

---

## 2. slurm.conf -- The Main Configuration File

This is the most important file. Let's go through every active (uncommented) directive, grouped by section. Run this to see the full file as the cluster sees it:

```bash
docker exec slurmctld cat /etc/slurm/slurm.conf
```

### 2.1 Identity and Core Settings

```conf
ClusterName=linux
```
The name of this cluster. Used in accounting databases to distinguish between multiple clusters sharing the same slurmdbd. On TRUBA, this might be `truba` or `truba-prod`.

```conf
SlurmctldHost=slurmctld
```
Hostname of the machine running slurmctld. Every node resolves this name to find the controller. In Docker, this is the container hostname.

```conf
SlurmUser=slurm
```
The Unix user that slurmctld and slurmdbd run as. This is a non-root service account. You can verify:

```bash
docker exec slurmctld ps aux | grep slurmctld
```

```
slurm       48  0.3  0.1  ...  /usr/sbin/slurmctld -i -Dvvv
```

```conf
GresTypes=gpu
```
Declares which Generic Resource (GRES) types exist in this cluster. Even though our CPU-only setup does not use GPUs, declaring the type means Slurm will accept GPU-related job requests and configurations. Actual GPU resources are defined in `gres.conf` and registered by GPU workers.

```conf
JobSubmitPlugins=lua
```
Tells slurmctld to run a Lua script (`job_submit.lua`) every time a job is submitted. This hook can modify, validate, or reject jobs before they enter the queue. We will examine the Lua script in Section 7.

```conf
ProctrackType=proctrack/linuxproc
```
How Slurm tracks which processes belong to a job. `linuxproc` uses the Linux `/proc` filesystem's process tree (parent-child relationships). The alternative `proctrack/cgroup` uses Linux cgroups, which is more robust but requires cgroup v2 support (tricky in Docker).

```conf
ReturnToService=1
```
When a node goes DOWN (e.g., it crashed and was unreachable), what happens when it comes back? With `ReturnToService=1`, if the node re-registers with a valid configuration, Slurm automatically marks it IDLE again. Without this, an admin would have to manually run `scontrol update NodeName=c1 State=IDLE` for every recovered node.

```conf
SlurmdParameters=config_overrides
```
Allows slurmd to override certain node configuration parameters (like CPU count, memory) with what the node actually detects. This is essential for dynamic registration: the worker discovers its own hardware and reports it, rather than relying on static definitions in `slurm.conf`.

```conf
MaxNodeCount=100
```
Upper limit on dynamic node registrations. Since we use `slurmd -Z` for dynamic registration, this caps how many workers can join the cluster. 100 is plenty for a development cluster.

```conf
TaskPlugin=task/affinity
```
Controls how job tasks are distributed across CPUs. `task/affinity` enables CPU affinity binding -- Slurm can pin tasks to specific CPU cores to prevent migration, which improves performance for CPU-bound workloads.

### 2.2 Timers

```conf
InactiveLimit=0
```
How many seconds before an interactive session (srun) is killed due to inactivity. 0 means never -- inactive sessions persist forever. On production clusters, you would set this to something like 3600 (1 hour) to reclaim abandoned interactive allocations.

```conf
KillWait=30
```
When a job hits its time limit, Slurm sends SIGTERM first, then waits this many seconds before sending SIGKILL. This gives jobs 30 seconds to clean up (save checkpoints, flush output) before being forcefully terminated.

```conf
MinJobAge=300
```
How long (in seconds) completed jobs remain in slurmctld's in-memory job list. After 300 seconds (5 minutes), completed jobs disappear from `squeue`. They still exist in the accounting database (accessible via `sacct`), but slurmctld no longer tracks them in memory.

```conf
SlurmctldTimeout=120
```
If the backup controller (we do not have one) does not hear from the primary slurmctld for 120 seconds, it takes over. Even without a backup, this value is used for internal timing.

```conf
SlurmdTimeout=300
```
If slurmctld does not hear from a slurmd for 300 seconds (5 minutes), it marks that node as DOWN. This is the "heartbeat" timeout. On a flaky network, you might increase this to avoid false DOWN events.

```conf
Waittime=0
```
Seconds to wait after the first task of a step completes before killing the remaining tasks. 0 means do not wait -- all tasks run independently until they finish or hit the time limit.

### 2.3 Scheduling

```conf
SchedulerType=sched/backfill
```
The scheduling algorithm. `backfill` is what almost every production cluster uses. It works like this:

1. Sort jobs by priority
2. Try to start the highest-priority job. If it cannot start now (not enough resources), calculate *when* it can start and **reserve** those resources.
3. Look at lower-priority jobs. If any of them can start NOW and finish BEFORE the reserved resources are needed, start them. This "fills in the gaps."

This is much better than simple FIFO scheduling, where low-priority jobs would be stuck behind a large high-priority job even if resources are available right now.

```conf
SelectType=select/cons_tres
```
The resource selection algorithm. `cons_tres` means "consumable trackable resources." It tracks individual CPUs, memory, and GRES (like GPUs) as consumable resources. This allows multiple jobs to share a node -- e.g., a 4-CPU node can run two 2-CPU jobs simultaneously. The alternative `select/linear` allocates entire nodes, which wastes resources on clusters with large nodes.

### 2.4 Job Priority

All priority directives are commented out:

```conf
#PriorityType=priority/multifactor
#PriorityDecayHalfLife=
#PriorityWeightAge=
#PriorityWeightFairshare=
#PriorityWeightJobSize=
#PriorityWeightPartition=
#PriorityWeightQOS=
```

When everything is commented out, Slurm uses the default: `priority/basic`, which is simple FIFO (first in, first out). Jobs are scheduled in the order they were submitted.

On TRUBA, you likely experienced `priority/multifactor`, where your job's priority was calculated from factors like wait time, fair-share usage, job size, and QOS. This is what production clusters use.

### 2.5 Logging and Accounting

```conf
AccountingStorageHost=slurmdbd
AccountingStorageType=accounting_storage/slurmdbd
```
Tells slurmctld to send accounting data to `slurmdbd` (the Slurm database daemon). The alternative is `accounting_storage/none`, which discards all accounting data -- you would lose `sacct`, fair-share, and usage tracking.

```conf
JobCompLoc=/var/log/slurm/jobcomp.log
JobCompType=jobcomp/filetxt
```
**Job completion logging** -- where a summary of every completed job is written. `jobcomp/filetxt` writes to a plain text file. You can look at it:

```bash
docker exec slurmctld cat /var/log/slurm/jobcomp.log
```

Expected output (one line per completed job):

```
JobId=2 UserId=root(0) GroupId=root(0) Name=wrap JobState=COMPLETED Partition=cpu TimeLimit=UNLIMITED StartTime=... EndTime=... NodeList=c1 NodeCnt=1 ProcCnt=... ...
```

The alternative `jobcomp/elasticsearch` sends this data to Elasticsearch for querying and visualization. Our cluster supports this when you set `ELASTICSEARCH_HOST` in `.env`.

```conf
JobAcctGatherFrequency=30
```
How often (in seconds) Slurm samples resource usage (CPU, memory, I/O) for running jobs. Every 30 seconds, slurmd checks each running job's resource consumption and records it. This data feeds into `sacct --format=MaxRSS,AveCPU,...` reports.

```conf
SlurmctldDebug=info
SlurmctldLogFile=/var/log/slurm/slurmctld.log
SlurmdDebug=info
SlurmdLogFile=/var/log/slurm/slurmd.log
```
Log verbosity and location. `info` is the default production level. Other options: `quiet`, `error`, `verbose`, `debug`, `debug2`, `debug3`, `debug4`, `debug5`. The `-Dvvv` flag in our entrypoint adds extra verbosity to stderr (visible via `docker logs`).

### 2.6 Authentication

```conf
AuthType=auth/munge
```
The primary authentication mechanism. MUNGE provides cryptographic credentials using a shared key. All nodes must share the same munge key (in Docker, this is done via the `etc_munge` shared volume).

```conf
AuthAltTypes=auth/jwt
AuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key
```
A secondary (alternative) authentication type. JWT (JSON Web Tokens) is used by slurmrestd for REST API authentication. The JWT key is auto-generated on first cluster boot (by slurmdbd's entrypoint).

### 2.7 Partitions and Node Sets

```conf
NodeSet=cpu_nodes Feature=cpu
PartitionName=cpu Nodes=cpu_nodes Default=YES MaxTime=INFINITE State=UP

NodeSet=gpu_nodes Feature=gpu
PartitionName=gpu Nodes=gpu_nodes Default=NO MaxTime=INFINITE State=UP
```

This is how Slurm organizes compute resources. Let's break it down:

**NodeSet** defines a named group of nodes based on a feature tag. `NodeSet=cpu_nodes Feature=cpu` means "the group `cpu_nodes` consists of all nodes that registered with `Feature=cpu`."

When CPU workers start, `docker-entrypoint.sh` runs:
```bash
exec /usr/sbin/slurmd -Z -Dvvv --conf "Feature=cpu"
```

That `Feature=cpu` tag is what links worker containers to the `cpu_nodes` NodeSet.

**PartitionName** defines a partition (what TRUBA calls a "queue"). `PartitionName=cpu Nodes=cpu_nodes Default=YES` means:
- The partition is named `cpu`
- It uses nodes from the `cpu_nodes` NodeSet
- It is the default partition (jobs without `-p` go here)
- `MaxTime=INFINITE` -- no walltime limit
- `State=UP` -- the partition is available

You can verify this:

```bash
docker exec slurmctld scontrol show partition
```

```
PartitionName=cpu
   AllowGroups=ALL AllowAccounts=ALL AllowQos=ALL
   AllocNodes=ALL Default=YES QoS=N/A
   DefaultTime=NONE DisableRootJobs=NO ExclusiveUser=NO ...
   MaxNodes=UNLIMITED MaxTime=UNLIMITED MinNodes=0 ...
   Nodes=c1,c2
   State=UP ...
   ...

PartitionName=gpu
   ...
   Default=NO ...
   Nodes=
   State=UP ...
```

Notice the `cpu` partition has `Nodes=c1,c2` (our two CPU workers), while the `gpu` partition has `Nodes=` (empty, because we are not running GPU workers).

---

## 3. Understanding Slurm's Plugin System

You have seen directives like `ProctrackType=proctrack/linuxproc` and `SchedulerType=sched/backfill`. The `category/implementation` format is fundamental to Slurm's architecture.

### 3.1 How Plugins Work

Slurm is designed around a plugin system. Almost every subsystem is an interchangeable module:

```
category/implementation
   |          |
   |          +--- The specific backend (what code runs)
   |
   +--- The plugin type (what interface it implements)
```

Plugins are compiled as shared libraries (`.so` files) and live in `/usr/lib64/slurm/`. You can list them:

```bash
docker exec slurmctld ls /usr/lib64/slurm/ | head -20
```

Expected output (abbreviated):

```
accounting_storage_mysql.so
accounting_storage_none.so
accounting_storage_slurmdbd.so
auth_jwt.so
auth_munge.so
auth_none.so
jobcomp_elasticsearch.so
jobcomp_filetxt.so
jobcomp_none.so
...
```

### 3.2 Plugin Categories Used in Our Cluster

Here is a reference of all plugin-style directives in our configuration and what alternatives exist:

| Directive | Our Setting | What It Does | Alternatives |
|-----------|------------|--------------|--------------|
| `AuthType` | `auth/munge` | Inter-daemon authentication | `auth/none` (no auth -- testing only!) |
| `AuthAltTypes` | `auth/jwt` | Secondary auth for REST API | (none) |
| `ProctrackType` | `proctrack/linuxproc` | Track job processes | `proctrack/cgroup` (more robust, needs cgroup v2) |
| `SchedulerType` | `sched/backfill` | Job scheduling algorithm | `sched/builtin` (strict FIFO, no backfill) |
| `SelectType` | `select/cons_tres` | Resource selection | `select/linear` (whole-node allocation) |
| `AccountingStorageType` | `accounting_storage/slurmdbd` | Where accounting data goes | `accounting_storage/none` (discard), `accounting_storage/mysql` (direct, no slurmdbd) |
| `JobCompType` | `jobcomp/filetxt` | Job completion logging | `jobcomp/elasticsearch`, `jobcomp/none` |
| `TaskPlugin` | `task/affinity` | CPU task binding | `task/cgroup` (uses cgroups for isolation) |
| `StorageType` (slurmdbd.conf) | `accounting_storage/mysql` | slurmdbd's database backend | (MySQL/MariaDB is the only supported option) |

### 3.3 Why This Matters

When you read Slurm documentation or mailing lists, you will constantly see references in this `type/backend` format. Understanding that these are swappable plugins helps you:

1. **Read config files** -- you immediately know what `jobcomp/elasticsearch` means even if you have never seen it before.
2. **Plan upgrades** -- when Slurm deprecates a plugin (e.g., `select/cons_res` was replaced by `select/cons_tres`), you know exactly which line to change.
3. **Debug issues** -- if you see `error: Couldn't find the specified plugin name for accounting_storage/slurmdbd`, you know Slurm cannot find the `.so` file.

---

## 4. slurmdbd.conf -- Database Daemon Configuration

View the file as the container sees it:

```bash
docker exec slurmdbd cat /etc/slurm/slurmdbd.conf
```

Expected output:

```conf
AuthType=auth/munge
DbdAddr=slurmdbd
DbdHost=slurmdbd
SlurmUser=slurm
DebugLevel=4
LogFile=/var/log/slurm/slurmdbd.log
PidFile=/var/run/slurm/slurmdbd.pid
StorageType=accounting_storage/mysql
StorageHost=mysql
StorageUser=slurm
StoragePass=password
StorageLoc=slurm_acct_db
AuthAltTypes=auth/jwt
AuthAltParameters=jwt_key=/etc/slurm/jwt_hs256.key
```

### 4.1 Key Directives

```conf
DbdAddr=slurmdbd
DbdHost=slurmdbd
```
The address and hostname where slurmdbd listens. Other daemons use `AccountingStorageHost=slurmdbd` in `slurm.conf` to find it.

```conf
StorageType=accounting_storage/mysql
StorageHost=mysql
StorageUser=slurm
StoragePass=password
StorageLoc=slurm_acct_db
```
The database connection. slurmdbd connects to the MariaDB container (`mysql`), authenticates as user `slurm` with password `password`, and uses the `slurm_acct_db` database.

```conf
DebugLevel=4
```
slurmdbd uses numeric debug levels instead of named ones. Level 4 is equivalent to `debug` (fairly verbose). On production, you would use 2 or 3.

### 4.2 CRITICAL GOTCHA: envsubst Variable Substitution

Look at the **source file** in the repository (`config/common/slurmdbd.conf`):

```conf
StorageUser=${MYSQL_USER}
StoragePass=${MYSQL_PASSWORD}
```

But inside the running container, you saw:

```conf
StorageUser=slurm
StoragePass=password
```

These are **not** Slurm variables. Slurm does not support `${...}` syntax in its config files. Instead, `docker-entrypoint.sh` runs `envsubst` at startup to replace them with actual values from Docker environment variables:

```bash
envsubst < /etc/slurm/slurmdbd.conf > /etc/slurm/slurmdbd.conf.tmp
mv /etc/slurm/slurmdbd.conf.tmp /etc/slurm/slurmdbd.conf
```

**Why this matters:** If you edit `slurmdbd.conf` inside a running container and write `StoragePass=${MYSQL_PASSWORD}`, Slurm will try to use the literal string `${MYSQL_PASSWORD}` as the password. The `envsubst` substitution only happens once, at container startup. You must write the actual values when editing inside a running container.

### 4.3 PrivateData (Commented Out)

```conf
#PrivateData=accounts,users,usage,jobs
```

If enabled, this restricts who can see what via `sacct`, `sacctmgr`, and `squeue`. For example, `PrivateData=jobs` means users can only see their own jobs in `squeue`, not everyone's. On multi-tenant production clusters like TRUBA, this is typically enabled.

---

## 5. cgroup.conf -- Resource Enforcement

```bash
docker exec slurmctld cat /etc/slurm/cgroup.conf
```

```conf
ConstrainCores=no
ConstrainDevices=no
ConstrainRAMSpace=no
ConstrainSwapSpace=no
IgnoreSystemd=yes
IgnoreSystemdOnFailure=yes
```

### What These Do

| Directive | Meaning | Why It's `no` Here |
|-----------|---------|-------------------|
| `ConstrainCores` | Use cgroups to enforce CPU core limits per job | Docker already manages cgroups; nested cgroup enforcement is unreliable |
| `ConstrainDevices` | Use cgroups to restrict device access (GPUs) | Same reason -- Docker handles device isolation |
| `ConstrainRAMSpace` | Kill jobs exceeding memory limits via cgroup OOM | Docker's own OOM killer handles this |
| `ConstrainSwapSpace` | Limit swap usage per job via cgroups | Same as above |
| `IgnoreSystemd` | Do not use systemd for cgroup management | Docker containers do not run systemd |
| `IgnoreSystemdOnFailure` | Do not fail if systemd is unavailable | Safety net for the above |

**On a real cluster** (bare-metal or VMs), you would enable all the `Constrain*` options. They are the mechanism that prevents a user's job from consuming more resources than allocated. In our Docker environment, the containers themselves provide the isolation boundary, so Slurm's cgroup enforcement is unnecessary and would conflict with Docker's own cgroup management.

---

## 6. gres.conf -- GPU Resource Definitions

```bash
docker exec slurmctld cat /etc/slurm/gres.conf
```

```conf
AutoDetect=nvml
Name=gpu Type=nvidia
```

### What These Do

```conf
AutoDetect=nvml
```
Tells Slurm to use NVIDIA's NVML (NVIDIA Management Library) to automatically detect GPU hardware. When a GPU worker starts, slurmd queries NVML to discover how many GPUs are present and their properties.

```conf
Name=gpu Type=nvidia
```
Defines a GRES named `gpu` with type `nvidia`. This matches the `GresTypes=gpu` in `slurm.conf`. When GPU workers register with `--conf "Gres=gpu:nvidia:N"`, the type name `nvidia` must match what is defined here.

This file is only relevant when GPU workers are running. Without `GPU_ENABLE=true` in `.env`, no GPU workers start, and this file is effectively unused (but harmless).

---

## 7. job_submit.lua -- The Submission Hook

```bash
docker exec slurmctld cat /etc/slurm/job_submit.lua
```

```lua
function slurm_job_submit(job_desc, part_list, submit_uid)
  return slurm.SUCCESS
end

function slurm_job_modify(job_desc, job_rec, part_list, modify_uid)
  return slurm.SUCCESS
end
```

This is a pass-through: every job submission and modification is accepted without changes. The two functions are:

- **`slurm_job_submit`** -- Called when a user runs `sbatch` or `srun`. Can inspect and modify the job description, or reject it.
- **`slurm_job_modify`** -- Called when a user runs `scontrol update job`. Can approve or reject modifications.

### What a Production Hook Looks Like

On a real cluster, this script would enforce policies. Here is an example showing common patterns:

```lua
function slurm_job_submit(job_desc, part_list, submit_uid)

  -- Reject jobs without a time limit (prevents infinite jobs)
  if job_desc.time_limit == slurm.NO_VAL then
    slurm.log_info("job_submit: rejecting job from uid %d -- no time limit set", submit_uid)
    slurm.log_user("ERROR: You must specify a time limit (--time). Example: --time=01:00:00")
    return slurm.ESLURM_INVALID_TIME_LIMIT
  end

  -- Set default memory if not specified (prevents OOM surprises)
  if job_desc.min_mem_per_node == slurm.NO_VAL and
     job_desc.min_mem_per_cpu == slurm.NO_VAL then
    job_desc.min_mem_per_cpu = 2048   -- 2 GB default
  end

  -- Enforce job name (helps admins identify jobs)
  if job_desc.name == nil or job_desc.name == "wrap" then
    slurm.log_user("WARNING: No meaningful job name set. Consider using --job-name=...")
  end

  return slurm.SUCCESS
end

function slurm_job_modify(job_desc, job_rec, part_list, modify_uid)
  return slurm.SUCCESS
end
```

This is purely illustrative -- do not apply it to this cluster unless you want to test it (which you could, using the methods in Section 9).

---

## 8. How Configuration Files Flow Into Containers

Understanding how configs get from the repository into a running container helps you know where to edit and what persists.

### The Build-Time Path

```
config/25.11/slurm.conf          --[Dockerfile COPY]--> /etc/slurm/slurm.conf (in image)
config/common/slurmdbd.conf       --[Dockerfile COPY]--> /etc/slurm/slurmdbd.conf (in image)
config/common/cgroup.conf         --[Dockerfile COPY]--> /etc/slurm/cgroup.conf (in image)
config/common/gres.conf           --[Dockerfile COPY]--> /etc/slurm/gres.conf (in image)
config/common/job_submit.lua      --[Dockerfile COPY]--> /etc/slurm/job_submit.lua (in image)
```

### The Runtime Path

At container startup, `docker-compose.yml` mounts a shared Docker volume:

```yaml
volumes:
  - etc_slurm:/etc/slurm
```

The first container to start (slurmdbd) populates this volume from the image. All other containers mount the same volume, so they all see the same `/etc/slurm/`.

**This means:** Editing `/etc/slurm/slurm.conf` inside ANY container changes it for ALL containers (after they re-read it). The `etc_slurm` volume is shared.

---

## 9. Experiment: Two Methods of Applying Config Changes

There are two ways to change Slurm configuration in this cluster. Each has trade-offs.

### Method 1: In-Container Edit + scontrol reconfigure

This is the fast, ephemeral approach. Good for testing.

**Step 1:** Check the current value of a setting:

```bash
docker exec slurmctld scontrol show config | grep SchedulerTimeSlice
```

Expected output:

```
SchedulerTimeSlice      = 30
```

(This is the default value even though it is commented out in our config.)

**Step 2:** Enable and change it:

```bash
docker exec slurmctld bash -c "sed -i 's/^#SchedulerTimeSlice=30/SchedulerTimeSlice=15/' /etc/slurm/slurm.conf"
```

**Step 3:** Tell Slurm to re-read the configuration:

```bash
docker exec slurmctld scontrol reconfigure
```

```
(no output means success)
```

**Step 4:** Verify:

```bash
docker exec slurmctld scontrol show config | grep SchedulerTimeSlice
```

```
SchedulerTimeSlice      = 15
```

The change took effect immediately, without restarting any containers. All daemons re-read the config file when they receive the `reconfigure` signal.

**Caveat:** This change lives only in the Docker volume. If you run `make clean` (which removes volumes), it is gone. It is also not reflected in your repository's `config/25.11/slurm.conf`.

**Step 5:** Revert the change:

```bash
docker exec slurmctld bash -c "sed -i 's/^SchedulerTimeSlice=15/#SchedulerTimeSlice=30/' /etc/slurm/slurm.conf"
docker exec slurmctld scontrol reconfigure
docker exec slurmctld scontrol show config | grep SchedulerTimeSlice
```

```
SchedulerTimeSlice      = 30
```

### Method 2: Host Edit + make update-slurm

This is the persistent approach. Changes survive `make clean` because they live in your repository.

**Step 1:** Edit the file on your host machine (not inside a container):

Open `config/25.11/slurm.conf` in your editor and change:
```
#SchedulerTimeSlice=30
```
to:
```
SchedulerTimeSlice=15
```

**Step 2:** Push the change to running containers:

```bash
make update-slurm FILES="slurm.conf"
```

This copies the file from your repository into the running containers and restarts the affected services. You will see output indicating containers being recreated.

**Step 3:** Verify after containers settle (wait ~30 seconds):

```bash
docker exec slurmctld scontrol show config | grep SchedulerTimeSlice
```

```
SchedulerTimeSlice      = 15
```

**Step 4:** Revert by editing the file back and running `make update-slurm FILES="slurm.conf"` again.

### Comparison

| | Method 1: In-Container | Method 2: Host Edit |
|---|---|---|
| **Speed** | Instant (seconds) | Slow (container restart, ~30s) |
| **Persistence** | Lost on `make clean` | Survives in repository |
| **Restart required?** | No -- `scontrol reconfigure` is live | Yes -- containers restart |
| **Good for** | Testing, experimenting | Permanent changes |
| **Risk** | Forgetting to persist the change | Brief downtime during restart |
| **Version control** | No -- change is only in Docker volume | Yes -- change is in git |

**Rule of thumb:** Use Method 1 to experiment. Once you find the right setting, apply it permanently using Method 2.

---

## 10. Bonus: Inspecting the Running Configuration

Slurm provides several commands to inspect configuration at runtime. These are invaluable for debugging.

### See ALL active configuration

```bash
docker exec slurmctld scontrol show config
```

This outputs every directive and its current value (including defaults for things you did not explicitly set). It is very long. To search for something specific:

```bash
docker exec slurmctld scontrol show config | grep -i "priority"
```

```
PriorityDecayHalfLife   = 7-00:00:00
PriorityCalcPeriod      = 00:05:00
PriorityFavorSmall      = No
PriorityFlags           = (null)
PriorityMaxAge          = 7-00:00:00
PriorityParameters      = (null)
PrioritySiteFactorParameters = (null)
PrioritySiteFactorPlugin = (null)
PriorityType            = priority/basic
PriorityUsageResetPeriod = NONE
PriorityWeightAge       = 0
PriorityWeightAssoc     = 0
PriorityWeightFairShare = 0
PriorityWeightJobSize   = 0
PriorityWeightPartition = 0
PriorityWeightQOS       = 0
PriorityWeightTRES      = (null)
```

Notice `PriorityType = priority/basic` -- confirming that with everything commented out, Slurm defaults to FIFO scheduling.

### See partition details

```bash
docker exec slurmctld scontrol show partition cpu
```

```
PartitionName=cpu
   AllowGroups=ALL AllowAccounts=ALL AllowQos=ALL
   AllocNodes=ALL Default=YES QoS=N/A
   DefaultTime=NONE DisableRootJobs=NO ExclusiveUser=NO ...
   MaxNodes=UNLIMITED MaxTime=UNLIMITED MinNodes=0 ...
   Nodes=c1,c2
   ...
   State=UP TotalCPUs=... TotalNodes=2 ...
```

### See node details

```bash
docker exec slurmctld scontrol show node c1
```

```
NodeName=c1 Arch=x86_64 CoresPerSocket=... CPUAlloc=0 CPUEfctv=... CPUTot=...
   ...
   Features=cpu
   ...
   OS=Linux ...
   RealMemory=... AllocMem=0 FreeMem=... Sockets=... Boards=1
   State=IDLE ...
   ...
```

Notice `Features=cpu` -- this is the feature tag that was set by `slurmd -Z --conf "Feature=cpu"` during worker registration, and it is what links this node to the `cpu_nodes` NodeSet.

---

## 11. Key Takeaways

1. **slurm.conf is the most important file.** It controls scheduling, authentication, resource selection, partitions, and logging. Every active directive serves a purpose.

2. **Slurm is plugin-based.** The `type/backend` naming convention (e.g., `sched/backfill`, `auth/munge`, `select/cons_tres`) appears everywhere. Plugins are `.so` files in `/usr/lib64/slurm/`.

3. **slurmdbd.conf has an envsubst gotcha.** The `${MYSQL_USER}` and `${MYSQL_PASSWORD}` variables are resolved at container startup by `envsubst`, not by Slurm. If you edit slurmdbd.conf inside a running container, write literal values, not variable references.

4. **cgroup constraints are off in Docker** because Docker already manages cgroups. On bare-metal clusters, enable them for proper resource enforcement.

5. **job_submit.lua is a powerful policy hook.** Our default is a pass-through, but production clusters use it to enforce time limits, set defaults, and validate jobs.

6. **Two methods for config changes:** In-container edit + `scontrol reconfigure` (fast, ephemeral) vs. host edit + `make update-slurm` (persistent, requires restart). Use the first for testing, the second for keeping changes.

7. **`scontrol show config`** is your best friend for debugging. It shows every active setting, including defaults you never explicitly configured.

---

**Previous lesson:** [02-authentication.md](02-authentication.md) -- Authentication — MUNGE and JWT
