# Lesson 4: Resource Management and Node Lifecycle

**Goal:** Understand how Slurm tracks resources (CPUs, memory, GRES) and manages node state. Learn to inspect, drain, resume, and scale nodes.

**Estimated time:** 30-45 minutes

**Prerequisites:** Complete [Lessons 1-3](01-daemons.md). Your cluster should be running with 2 CPU workers (`make status` shows `c1,c2` in `idle` state).

---

## 1. How Slurm Thinks About Resources

On TRUBA, you request resources with `--ntasks`, `--cpus-per-task`, `--mem`, `--gres=gpu:1`, and Slurm somehow finds a node that has them. As an admin, you need to understand the other side: how Slurm **tracks** what each node has, what is allocated, and what remains available.

Slurm tracks these resources per node:

| Resource | What it means | How it is reported |
|----------|--------------|-------------------|
| CPUs | Logical processors (sockets x cores x threads) | CPUTot in `scontrol show node` |
| Memory (RealMemory) | RAM available for jobs (in MB) | RealMemory in `scontrol show node` |
| Tmp Disk | Local scratch space (in MB) | TmpDisk in `scontrol show node` |
| GRES | Generic Resources -- GPUs, FPGAs, licenses, etc. | Gres in `scontrol show node` |
| TRES | Trackable Resources -- a superset used for accounting | CfgTRES in `scontrol show node` |

The scheduler (`select/cons_tres` in our config) uses these values to decide which jobs fit on which nodes. It will not schedule a job requesting 8 CPUs on a node that only has 4.

---

## 2. Exploring Cluster State with sinfo

The `sinfo` command gives you a quick overview of your cluster. Run it:

```bash
docker exec slurmctld sinfo
```

Expected output:

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
gpu          up   infinite      0    n/a
```

Each column means:

| Column | Meaning |
|--------|---------|
| PARTITION | Logical group of nodes (like a queue). The `*` means it is the default partition. |
| AVAIL | `up` means the partition accepts jobs. `down` or `drain` means it does not. |
| TIMELIMIT | Maximum wall time for jobs in this partition. `infinite` means no limit. |
| NODES | How many nodes are in this state within this partition. |
| STATE | Current node state (more on this in Section 5). |
| NODELIST | Compact list of node names. |

The `gpu` partition shows `0 nodes` and `n/a` because no GPU workers are running. The partition exists in the config, but nobody has registered for it.

Now get a per-node detailed view:

```bash
docker exec slurmctld sinfo -N -l
```

Expected output:

```
Thu Mar 26 10:15:00 2026
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c2             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
```

Here is what the new columns mean:

| Column | Meaning |
|--------|---------|
| CPUS | Total logical CPUs on this node. |
| S:C:T | Sockets:Cores:Threads. `1:4:1` means 1 socket, 4 cores, 1 thread per core. |
| MEMORY | Available RAM in MB. `15884` means roughly 15.5 GB. |
| TMP_DISK | Local scratch disk in MB. `0` means none declared. |
| WEIGHT | Scheduling preference (lower = preferred). Default is 1. |
| AVAIL_FE | Available Features. `cpu` is the feature tag our workers registered with. |
| REASON | Why a node is not available. `none` means everything is fine. |

**About S:C:T (Sockets:Cores:Threads):** This describes the CPU topology. Slurm uses it for CPU affinity -- binding a job's processes to specific cores to avoid cache thrashing. `1:4:1` means a single-socket machine with 4 physical cores and no hyperthreading. On a real server, you might see `2:16:2` (2 sockets, 16 cores each, hyperthreading enabled = 64 logical CPUs). Your numbers will reflect your Docker host's CPU count.

> **Note:** The exact CPU count and memory values depend on your Docker host hardware. You may see different numbers than this example. That is completely normal.

---

## 3. Detailed Node Information

For the full picture of a single node, use `scontrol show node`:

```bash
docker exec slurmctld scontrol show node c1
```

Expected output (abbreviated and annotated):

```
NodeName=c1 Arch=x86_64 CoresPerSocket=4
   CPUAlloc=0 CPUEfctv=4 CPUTot=4 CPULoad=0.25
   AvailableFeatures=cpu
   ActiveFeatures=cpu
   Gres=(null)
   NodeAddr=c1 NodeHostName=c1 Version=25.11
   OS=Linux 6.19.9-arch1-1 #1 SMP PREEMPT_DYNAMIC ...
   RealMemory=15884 AllocMem=0 FreeMem=12500 Sockets=1 Boards=1
   State=IDLE+DYNAMIC_NORM ThreadsPerCore=1 TmpDisk=0 Weight=1 Owner=Unknown
   BootTime=2026-03-26T10:00:00 SlurmdStartTime=2026-03-26T10:00:05
   LastBusyTime=2026-03-26T10:00:05
   CfgTRES=cpu=4,mem=15884M,billing=4
   AllocTRES=
   ...
```

Let's break down every important field:

### CPU Fields

| Field | Meaning |
|-------|---------|
| CPUTot=4 | Total logical CPUs on this node. |
| CPUAlloc=0 | CPUs currently allocated to running jobs. |
| CPUEfctv=4 | Effective CPUs (may differ from total if some are reserved). |
| CPULoad=0.25 | System load average. Not used for scheduling, only for display. |
| CoresPerSocket=4 | Physical cores per CPU socket. |
| ThreadsPerCore=1 | Threads per core. 1 means no hyperthreading. |
| Sockets=1 | Number of CPU sockets. |

### Memory Fields

| Field | Meaning |
|-------|---------|
| RealMemory=15884 | Total memory available for jobs, in MB. |
| AllocMem=0 | Memory currently allocated to jobs, in MB. |
| FreeMem=12500 | Free memory as reported by the OS (informational, not used for scheduling). |

**Key distinction:** Slurm schedules based on **RealMemory** and **AllocMem**, not FreeMem. Even if the OS reports plenty of free memory, Slurm will refuse to schedule a job if AllocMem + requested memory > RealMemory.

### State Fields

| Field | Meaning |
|-------|---------|
| State=IDLE+DYNAMIC_NORM | Two-part state. `IDLE` means no jobs are running. `DYNAMIC_NORM` means this node registered itself dynamically using `slurmd -Z`. |
| BootTime | When the node's OS last started. |
| SlurmdStartTime | When slurmd last connected to the controller. |
| LastBusyTime | When the node last had an allocated job. |

### Feature and GRES Fields

| Field | Meaning |
|-------|---------|
| AvailableFeatures=cpu | Features this node advertised during registration. Set by `--conf "Feature=cpu"` in docker-entrypoint.sh. |
| ActiveFeatures=cpu | Features currently active (usually same as available). |
| Gres=(null) | Generic Resources. `(null)` means none -- this is a CPU-only node. GPU workers would show `gpu:nvidia:1`. |

### TRES Fields

| Field | Meaning |
|-------|---------|
| CfgTRES=cpu=4,mem=15884M,billing=4 | Configured Trackable Resources. This is what the scheduler uses. `billing=4` means this node "costs" 4 billing units (used for fairshare accounting). |
| AllocTRES= | Currently allocated TRES. Empty means nothing is allocated. |

---

## 4. Partition Information

Partitions are logical groups of nodes. They are the admin-side equivalent of what users think of as "queues." Run:

```bash
docker exec slurmctld scontrol show partition cpu
```

Expected output:

```
PartitionName=cpu
   AllowGroups=ALL AllowAccounts=ALL AllowQos=ALL
   AllocNodes=ALL Default=YES QoS=N/A
   DefaultTime=NONE DisableRootJobs=NO ExclusiveUser=NO GraceTime=0 Hidden=NO
   MaxNodes=UNLIMITED MaxTime=UNLIMITED MinNodes=0 LLN=NO MaxCPUsPerNode=UNLIMITED MaxCPUsPerSocket=UNLIMITED
   Nodes=cpu_nodes
   PriorityJobFactor=1 PriorityTier=1 RootOnly=NO ReqResv=NO OverSubscribe=NO
   OverTimeLimit=NONE PreemptMode=OFF
   State=UP TotalCPUs=8 TotalNodes=2
   SelectTypeParameters=(null)
   ...
```

Key fields:

| Field | Meaning |
|-------|---------|
| Default=YES | This is the default partition. Jobs that do not specify `--partition` go here. |
| MaxTime=UNLIMITED | No maximum wall time enforced. In production, you would set this (e.g., `MaxTime=7-00:00:00` for 7 days). |
| Nodes=cpu_nodes | This partition uses the `cpu_nodes` NodeSet. A NodeSet is defined in slurm.conf as `NodeSet=cpu_nodes Feature=cpu` -- meaning any node with the `cpu` feature automatically joins this partition. |
| TotalCPUs=8 | Sum of all CPUs across all nodes in this partition (2 nodes x 4 CPUs = 8). |
| TotalNodes=2 | Number of nodes currently in this partition. |
| OverSubscribe=NO | Each CPU can be allocated to only one job at a time. |

Now check the GPU partition:

```bash
docker exec slurmctld scontrol show partition gpu
```

```
PartitionName=gpu
   ...
   Default=NO
   Nodes=gpu_nodes
   State=UP TotalCPUs=0 TotalNodes=0
   ...
```

It shows `TotalCPUs=0 TotalNodes=0` because no GPU workers have registered. The partition is **defined** but **empty**. When you start GPU workers (with `GPU_ENABLE=true`), they register with `Feature=gpu`, the `gpu_nodes` NodeSet matches them, and they appear in this partition automatically.

---

## 5. Node States -- The Complete Reference

This is one of the most important things to understand as an admin. When something goes wrong, the node state tells you what happened.

| State | Meaning | How it happens | How to fix |
|-------|---------|----------------|------------|
| `idle` | Available, no jobs running | Default state when no work is assigned | Nothing to fix |
| `alloc` | Fully allocated -- all CPUs are in use | Jobs using all CPUs on the node | Wait for jobs to finish, or cancel them |
| `mixed` | Partially allocated -- some CPUs busy, some free | A job is using some but not all CPUs | Normal operation; more jobs can be scheduled |
| `drain` | Admin has disabled the node; no jobs running | Admin ran `scontrol update State=drain` | `scontrol update State=resume` |
| `draining` | Admin disabled node, but jobs are still finishing | Drain was requested while jobs were running | Wait for jobs to finish, then it becomes `drained` |
| `drained` | Admin disabled node; all jobs have finished | Follows `draining` once jobs complete | `scontrol update State=resume` |
| `down` | Node is unreachable or has failed | Network issue, crash, container restart | Fix the underlying problem, then `scontrol update State=resume` |
| `down*` | Node is down and not responding to pings | slurmd is not running or cannot communicate | Restart slurmd, then resume |
| `idle*` | Node is idle but not responding | slurmd process is unresponsive | Restart slurmd |

**The Docker gotcha:** When Docker containers restart (or when you scale workers), nodes may briefly appear as `down` with the reason "Node unexpectedly re-registered." This is normal in a containerized environment -- the node came back with a fresh slurmd process. Fix it with:

```bash
docker exec slurmctld scontrol update NodeName=ALL State=resume
```

**Compound states:** You will often see states combined with flags like `IDLE+DYNAMIC_NORM` or `DOWN+DYNAMIC_NORM`. The `DYNAMIC_NORM` suffix just means the node was dynamically registered (using `slurmd -Z`). It does not change the meaning of the base state.

---

## 6. Scaling Workers

One of the advantages of this Docker cluster is that you can add and remove nodes on the fly. Let's scale up from 2 to 4 CPU workers.

From your host machine (not inside a container):

```bash
make scale-cpu-workers N=4
```

You will see output like:

```
 ✔ Container slurm-cpu-worker-3  Started
 ✔ Container slurm-cpu-worker-4  Started
Waiting for dynamic workers to register...
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      4   idle c1,c2,c3,c4
gpu          up   infinite      0    n/a
```

Verify with the detailed view:

```bash
docker exec slurmctld sinfo -N -l
```

```
Thu Mar 26 10:20:00 2026
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c2             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c3             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c4             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
```

You now have a 4-node cluster with 16 total CPUs.

### How Dynamic Registration Works

Here is what happened behind the scenes when those new containers started:

1. **Docker Compose** started containers `slurm-cpu-worker-3` and `slurm-cpu-worker-4`.
2. Each container's **entrypoint script** (`docker-entrypoint.sh`) ran `detect_replica_number()`, which queries Docker's internal DNS to figure out which replica number it is.
3. The replica number is used to set a hostname: replica 3 becomes `c3`, replica 4 becomes `c4`.
4. **slurmd** starts with the `-Z` flag (dynamic registration) and `--conf "Feature=cpu"`.
5. slurmd contacts **slurmctld** and says: "I am node c3, I have 4 CPUs and 15884 MB of memory, and my feature is `cpu`."
6. slurmctld checks the config: `MaxNodeCount=100` (room for more nodes), and the `cpu_nodes` NodeSet matches `Feature=cpu`.
7. The node is **accepted** and immediately appears in the `cpu` partition.

This is the power of dynamic registration -- no config file editing needed to add nodes.

---

## 7. GRES: Generic Resources (GPU Configuration)

GRES is how Slurm tracks anything beyond CPUs and memory. The most common use case is GPUs, but it can also track FPGAs, licenses, network bandwidth, or any custom resource.

Our cluster has GRES configured even though we are not running GPU workers. Let's look at the configuration.

### gres.conf

View the GRES config:

```bash
docker exec slurmctld cat /etc/slurm/gres.conf
```

```
# gres.conf - Generic Resource (GRES) configuration
# Defines GPU resources available on compute nodes
#
# This file is only used when GPU_ENABLE=true in .env
# Dynamic GPU workers register with --conf "Gres=gpu:nvidia:N"
# This entry validates the type name used during registration.

AutoDetect=nvml
Name=gpu Type=nvidia
```

| Directive | Meaning |
|-----------|---------|
| `AutoDetect=nvml` | Use NVIDIA Management Library to automatically detect GPU properties (model, memory, etc.) |
| `Name=gpu Type=nvidia` | Defines a GRES named `gpu` with type `nvidia`. This must match what workers advertise during registration. |

### How GPU Workers Register

In `docker-entrypoint.sh`, the GPU worker section does this:

```bash
GPU_COUNT=$(ls /dev/nvidia[0-9] 2>/dev/null | wc -l)
exec /usr/sbin/slurmd -Z -Dvvv \
    --conf "Feature=gpu Gres=gpu:nvidia:${GPU_COUNT}"
```

It counts the NVIDIA device files in `/dev/` and tells slurmctld: "I have N GPUs of type nvidia." If you had 2 GPUs, the node would register with `Gres=gpu:nvidia:2`.

### slurm.conf GRES Settings

In the main config, two directives enable GRES:

```conf
GresTypes=gpu
```

This declares that the cluster knows about a GRES type called `gpu`. Without this line, slurmctld would reject any node trying to register GPU resources.

The GPU partition uses a NodeSet that matches nodes with the `gpu` feature:

```conf
NodeSet=gpu_nodes Feature=gpu
PartitionName=gpu Nodes=gpu_nodes Default=NO MaxTime=INFINITE State=UP
```

### GRES Beyond GPUs

In a production cluster, you might also track other resources:

```conf
# In slurm.conf
GresTypes=gpu,fpga,license

# In gres.conf
Name=gpu Type=nvidia
Name=fpga Type=xilinx Count=2
Name=license Type=matlab Count=10
```

Users would then request them with `--gres=license:matlab:1`.

---

## 8. Experiment: Node State Management

Now let's practice the most common admin operations: draining and resuming nodes.

### Step 1: Drain a Node

Draining tells Slurm to stop scheduling new jobs on a node, while allowing existing jobs to finish. This is what you do before taking a node down for maintenance.

```bash
docker exec slurmctld scontrol update NodeName=c1 State=drain Reason="maintenance test"
```

No output means success. Now check the state:

```bash
docker exec slurmctld sinfo -N -l
```

```
Thu Mar 26 10:25:00 2026
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*       drained    4    1:4:1  15884        0      1      cpu  maintenance test
c2             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c3             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c4             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
```

Notice `c1` is now `drained` and the REASON column shows your message. Since no jobs were running on c1, it went directly to `drained` (not `draining`).

You can also see the drain reason in the node details:

```bash
docker exec slurmctld scontrol show node c1 | grep -i -E "state|reason"
```

```
   State=IDLE+DRAIN+DYNAMIC_NORM
   Reason=maintenance test [root@2026-03-26T10:25:00]
```

The Reason field includes **who** set it and **when** -- useful for auditing.

### Step 2: Verify the Node Rejects Jobs

Try submitting a job that specifically targets the drained node:

```bash
docker exec slurmctld sbatch --nodelist=c1 --wrap="hostname"
```

```
sbatch: error: Batch job submission failed: Required node not available (down, drained or reserved)
```

Slurm refuses to schedule anything on a drained node.

### Step 3: Resume the Node

```bash
docker exec slurmctld scontrol update NodeName=c1 State=resume
```

Verify:

```bash
docker exec slurmctld sinfo -N -l
```

```
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c2             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c3             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
c4             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
```

The node is `idle` again and the reason is `none`.

### Step 4: Scale Back Down

Let's return to 2 workers for the next lesson:

```bash
make scale-cpu-workers N=2
```

```
Removing stale dynamic nodes: c3,c4
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
gpu          up   infinite      0    n/a
```

The Makefile detected that c3 and c4 no longer have running containers and cleaned up their Slurm registrations automatically.

---

## 9. Checkpoint: Drain While Jobs Are Running

**Question:** What happens if you drain a node while a job is running on it?

Try it yourself. First submit a long-running job:

```bash
docker exec slurmctld sbatch --wrap="sleep 60" --job-name=long_job
```

```
Submitted batch job 1
```

Check which node it landed on:

```bash
docker exec slurmctld squeue -o "%.8i %.9P %.10j %.8T %.6M %.4D %R"
```

```
   JOBID PARTITION       NAME    STATE   TIME NODE NODELIST(REASON)
       1       cpu   long_job  RUNNING   0:03    1 c1
```

Now drain that node:

```bash
docker exec slurmctld scontrol update NodeName=c1 State=drain Reason="testing drain with running job"
```

Check `sinfo`:

```bash
docker exec slurmctld sinfo -N -l
```

```
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*      draining    4    1:4:1  15884        0      1      cpu  testing drain with running job
c2             1      cpu*        idle    4    1:4:1  15884        0      1      cpu  none
```

**Answer:** The node enters the `draining` state. The running job continues to execute -- Slurm does not kill it. But no new jobs will be scheduled on `c1`. Once the job finishes, the state changes to `drained`.

Wait for the job to finish (or cancel it with `scancel 1`), then resume the node:

```bash
docker exec slurmctld scontrol update NodeName=c1 State=resume
```

---

## 10. Key Takeaways

1. **Slurm tracks four types of resources per node:** CPUs, memory, temporary disk, and GRES (generic resources like GPUs). The `select/cons_tres` plugin makes all scheduling decisions based on these.

2. **sinfo is your dashboard:** Use `sinfo` for quick checks and `sinfo -N -l` for per-node detail. Use `scontrol show node` for the full picture of a single node.

3. **Node states tell you what is happening:** `idle`, `alloc`, `mixed` are normal operating states. `drain`/`draining`/`drained` are admin-controlled. `down` means something is wrong.

4. **Dynamic registration** (the `-Z` flag) lets nodes join and leave the cluster without config file changes. Nodes advertise their features, and NodeSets route them to the correct partition.

5. **GRES extends Slurm beyond CPUs and memory.** GPUs are the most common use case, but the mechanism is generic. The `gres.conf` file defines resource types, and nodes advertise their counts during registration.

6. **Draining is graceful.** It lets running jobs finish before the node becomes fully unavailable. Always drain before maintenance -- never just pull the plug (unless you must).

---

**Next:** [Lesson 5: Job Scheduling Internals](05-scheduling.md) -- See what happens on the admin side when users submit jobs.
