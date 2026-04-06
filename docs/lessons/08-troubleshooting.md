# Lesson 8: Troubleshooting and Admin Scenarios

**Goal:** Apply everything from Lessons 1-6 to realistic admin problems. Diagnose broken states, fix them, and understand the reasoning behind each fix.

**Estimated time:** 45-60 minutes

**Prerequisites:** Complete [Lessons 1-7](01-daemons.md). Your cluster should be running with 2 CPU workers (`make status` shows `c1,c2` in `idle` state). Accounting should be set up from Lesson 6 (at minimum, a `physics` account should exist).

---

This is the capstone lesson. It is structured as four scenarios -- I break something, you diagnose and fix it. The skills tested here are the same ones you will use daily as an admin: reading `sinfo`, interpreting `scontrol` output, checking accounting, and reading logs.

Before each scenario, verify your cluster is healthy:

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

If your nodes are not `idle`, resume them before starting:

```bash
docker exec slurmctld scontrol update NodeName=ALL State=resume
```

---

## Scenario 1: The Drained Node

### The Problem

A user emails you: "My jobs are only running on one node even though we have two. Jobs take twice as long as they should."

### Create the Problem

Run this command to simulate the broken state:

```bash
docker exec slurmctld scontrol update NodeName=c1 State=drain Reason="Low RealMemory"
```

### Step 1: Check Cluster Overview

The first thing you should always do when a user reports a problem is check the overall cluster state:

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      1  drain c1
cpu*         up   infinite      1   idle c2
```

One node is `drain`. That means the scheduler will not send new jobs to it. Jobs already running on it will complete, but nothing new will start there.

### Step 2: Get Details on the Drained Node

```bash
docker exec slurmctld sinfo -N -l
```

```
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*      drained    2    1:2:1   1000        0      1      cpu Low RealMemory
c2             1      cpu*         idle    2    1:2:1   1000        0      1      cpu none
```

The `-N -l` flags give you per-node detail. Notice the `REASON` column -- it says "Low RealMemory". Now get even more detail:

```bash
docker exec slurmctld scontrol show node c1
```

Look for these lines in the output:

```
State=IDLE+DRAIN ThreadCntPerCore=1
...
Reason=Low RealMemory [root@2026-03-26T...]
```

Key observations:
- **State=IDLE+DRAIN** means the node is drained (admin took it offline) and currently idle (no jobs running on it). If it had jobs, it would show `MIXED+DRAIN` or `ALLOCATED+DRAIN`.
- **Reason** tells you who drained it and when. In production, this could be you, another admin, or Slurm itself (automatic drain for health check failures).

### Step 3: Understand the Reason

"Low RealMemory" means Slurm detected that the node's actual memory is lower than what `slurm.conf` says it should have. In Docker, this is common after container restarts because memory detection can be slightly different each time.

In production, this could mean:
- A DIMM failed and the node now has less RAM
- Someone edited `slurm.conf` to advertise more memory than the node actually has
- The kernel is reserving more memory than expected

**The admin question you must always ask:** Is the reason legitimate? If a node genuinely has a hardware problem, blindly resuming it will cause jobs to fail with out-of-memory errors.

In our Docker case, the reason is spurious -- we set it manually. In production, you would check with `free -h` on the actual node before resuming.

### Step 4: Fix It

```bash
docker exec slurmctld scontrol update NodeName=c1 State=resume
```

### Step 5: Verify

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

Both nodes are back to `idle`. Submit a test job to confirm:

```bash
docker exec slurmctld bash -c "sbatch --wrap='hostname' -N 1 && sleep 2 && squeue"
```

### Node State Reference

Here is a quick reference for the node states you will see most often:

| State | Meaning | Admin Action |
|-------|---------|--------------|
| `idle` | No jobs, ready to accept work | None needed |
| `alloc` / `allocated` | All CPUs busy with jobs | None needed |
| `mixed` | Some CPUs busy, some free | None needed |
| `drain` | Admin took offline, no jobs currently running | Investigate reason, then `State=resume` |
| `draining` | Admin took offline, but jobs still running | Wait for jobs to finish, then becomes `drained` |
| `down` | Node is unresponsive | Check if slurmd is running on the node |
| `down*` | Node was `down`, Slurm will attempt to bring it back | `ReturnToService=1` in slurm.conf handles this |

**Key distinction:** `drain` is voluntary (an admin chose this). `down` is involuntary (Slurm lost contact with the node). The response is different: for `drain`, you resume when ready. For `down`, you troubleshoot the node itself.

---

## Scenario 2: Stuck Pending Job

### The Problem

A user messages you: "I submitted a job 20 minutes ago and it is still pending. The cluster looks empty."

### Create the Problem

```bash
# Drain all nodes first (simulates scheduled maintenance that was not undone)
docker exec slurmctld scontrol update NodeName=ALL State=drain Reason="scheduled maintenance"

# Now submit a job
docker exec slurmctld sbatch --wrap="echo stuck; sleep 5" --job-name=stuck_job
```

```
Submitted batch job 42
```

### Step 1: Check the Queue

When a user says "my job is stuck," the first command is `squeue`. But the default output hides the most important column. Use a custom format:

```bash
docker exec slurmctld squeue -o "%.10i %.9P %.12j %.8T %.10M %.6D %R"
```

```
     JOBID PARTITION         NAME    STATE       TIME  NODES REASON
        42       cpu    stuck_job  PENDING       0:00      1 (Nodes required for job are DOWN or DRAINED)
```

The `REASON` column is everything. It tells you exactly why the job is not running.

### Step 2: Interpret the Reason

Here is a reference table for the most common pending reasons:

| Reason | What It Means | How to Fix |
|--------|---------------|------------|
| `Resources` | Not enough free CPUs/memory/GPUs right now | Wait for running jobs to finish, or add nodes |
| `Priority` | Other jobs have higher priority | Wait for fair-share to cycle, or adjust priorities |
| `Dependency` | Waiting on another job to complete | Check `--dependency` flag: `scontrol show job <id>` |
| `PartitionDown` | The partition itself is inactive | `scontrol update PartitionName=X State=UP` |
| `QOSMaxJobsPerUserLimit` | QOS limits reached | Wait or adjust QOS with `sacctmgr` |
| `QOSMaxCpuPerUserLimit` | QOS CPU limit reached | Wait or adjust QOS with `sacctmgr` |
| `AssocMaxJobsLimit` | Account-level job limit reached | Wait or adjust association limits |
| `Nodes required...DOWN or DRAINED` | All viable nodes are unavailable | Resume or bring nodes back up |
| `ReqNodeNotAvail` | Requested specific node(s) that are unavailable | Check node state, resume if appropriate |
| `BeginTime` | Job has a `--begin` time in the future | Wait, or the user can cancel and resubmit |
| `JobHeldUser` | User held the job with `scontrol hold` | `scontrol release <jobid>` |
| `JobHeldAdmin` | Admin held the job | `scontrol release <jobid>` (admin only) |

In our case, the reason is clear: "Nodes required for job are DOWN or DRAINED."

### Step 3: Cross-Reference with Node State

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2  drain c1,c2
```

Both nodes are drained. The job cannot run anywhere.

### Step 4: Fix It

```bash
docker exec slurmctld scontrol update NodeName=ALL State=resume
```

### Step 5: Verify

```bash
docker exec slurmctld squeue -o "%.10i %.9P %.12j %.8T %.10M %.6D %R"
```

The job should now be running or completed (it only sleeps for 5 seconds). If you are fast:

```
     JOBID PARTITION         NAME    STATE       TIME  NODES REASON
        42       cpu    stuck_job  RUNNING       0:02      1 c1
```

Wait a few seconds, then check:

```bash
docker exec slurmctld squeue
```

Empty queue means it completed. Verify:

```bash
docker exec slurmctld sacct -j 42 --format=JobID,JobName,State,ExitCode,Elapsed
```

```
JobID           JobName      State ExitCode    Elapsed
------------ ---------- ---------- -------- ----------
42             stuck_job  COMPLETED      0:0   00:00:05
42.batch           batch  COMPLETED      0:0   00:00:05
```

### A More Subtle Example

Not all pending reasons are obvious. Try this:

```bash
# Submit a job requesting more CPUs than any single node has
docker exec slurmctld sbatch --wrap="echo big" --cpus-per-task=8 --job-name=too_big
```

```bash
docker exec slurmctld squeue -o "%.10i %.9P %.12j %.8T %.10M %.6D %R"
```

```
     JOBID PARTITION         NAME    STATE       TIME  NODES REASON
        43       cpu      too_big  PENDING       0:00      1 (Nodes required for job are DOWN or DRAINED)
```

Wait -- the nodes are up now. The reason is misleading. Let's dig deeper:

```bash
docker exec slurmctld scontrol show job 43 | grep -E "NumCPUs|MinMemory|Reason"
```

The job requests 8 CPUs, but each node only has 2. No combination of nodes can satisfy this request (because `--cpus-per-task` means all CPUs must be on the same node).

**Fix:** Cancel the impossible job and tell the user to adjust their request:

```bash
docker exec slurmctld scancel 43
```

**Lesson:** The pending reason is a hint, not always the full story. When the reason does not match what you see in `sinfo`, use `scontrol show job` to inspect the job's actual resource requirements.

---

## Scenario 3: User Cannot Submit Jobs

### The Problem

A new researcher joins the lab. The sysadmin (you) created their Linux account on all nodes. The researcher tries to submit a job and gets an error.

### Create the Problem

Create the Linux user on all containers (the controller and both workers):

```bash
docker exec slurmctld useradd -M newresearcher
docker exec slurm-cpu-worker-1 useradd -M newresearcher
docker exec slurm-cpu-worker-2 useradd -M newresearcher
```

The `-M` flag skips creating a home directory (we do not need one for this test).

### Step 1: Reproduce the Error

Try submitting a job as the new user:

```bash
docker exec slurmctld su - newresearcher -s /bin/bash -c "sbatch --wrap='echo hello'"
```

You will see an error like:

```
sbatch: error: AssocMaxSubmitJobLimit
sbatch: error: Batch job submission failed: Invalid account or account/partition combination specified
```

The exact error text may vary, but the key phrase is **"Invalid account"**.

### Step 2: Check Slurm Accounting

```bash
docker exec slurmctld sacctmgr show user newresearcher
```

```
      User   Def Acct     Admin
---------- ---------- ---------
```

Empty. The user exists in Linux (`/etc/passwd`) but not in Slurm's accounting database. These are two completely separate systems:

| System | What It Controls | Where It Lives |
|--------|-----------------|----------------|
| Linux users (`/etc/passwd`) | Can the user log in? Can they run processes? | Each node's filesystem |
| Slurm accounting (sacctmgr) | Can the user submit jobs? What account do they belong to? | MariaDB via slurmdbd |

You need BOTH. A user must exist in Linux (so processes can run as them on compute nodes) AND in Slurm accounting (so the scheduler accepts their jobs).

### Step 3: Verify the Account Exists

Before adding a user to an account, confirm the account exists:

```bash
docker exec slurmctld sacctmgr show account format=Account,Description
```

If you completed Lesson 6, you should see the `physics` account (and possibly others). If not, create one:

```bash
docker exec slurmctld sacctmgr -i add account physics Description="Physics Department"
```

### Step 4: Add the User to Slurm Accounting

```bash
docker exec slurmctld sacctmgr -i add user newresearcher Account=physics
```

```
 Associations =
  U = newresearcher A = physics        C = linux
```

### Step 5: Verify the Fix

```bash
docker exec slurmctld su - newresearcher -s /bin/bash -c "sbatch --wrap='echo hello from newresearcher'"
```

```
Submitted batch job 44
```

Success. Verify it ran:

```bash
docker exec slurmctld su - newresearcher -s /bin/bash -c "sacct --format=JobID,JobName,User,Account,State -u newresearcher"
```

```
JobID           JobName      User    Account      State
------------ ---------- --------- ---------- ----------
44                  wrap newresea+    physics  COMPLETED
44.batch           batch newresea+    physics  COMPLETED
```

### Step 6: Understand the Enforcement Mechanism

What controls whether Slurm requires accounting? Check this setting:

```bash
docker exec slurmctld scontrol show config | grep AccountingStorageEnforce
```

```
AccountingStorageEnforce = (null)
```

If this is `(null)` or empty, Slurm does NOT enforce accounting -- users without accounts can still submit jobs (they just will not be tracked). This means on some clusters, you might not see this error at all.

Common enforcement levels:

| Value | Effect |
|-------|--------|
| `(null)` / not set | No enforcement. Anyone with a Linux account can submit. |
| `associations` | Users must have a Slurm association (account) to submit. |
| `limits` | Enforce resource limits set on associations and QOS. |
| `qos` | Require valid QOS for job submission. |
| `safe` | Combines `associations` + `limits` + `qos` + rejects jobs that exceed limits. |

In production, you almost always want at least `associations` so that all jobs are tracked to an account. Most production clusters use:

```
AccountingStorageEnforce=associations,limits,qos
```

### Cleanup

Remove the test user:

```bash
docker exec slurmctld sacctmgr -i delete user newresearcher
docker exec slurmctld userdel newresearcher
docker exec slurm-cpu-worker-1 userdel newresearcher
docker exec slurm-cpu-worker-2 userdel newresearcher
```

---

## Scenario 4: Graceful Maintenance Window

### The Problem

No one is complaining -- this time, you are being proactive. You need to take the cluster down for maintenance (maybe a Slurm upgrade, maybe a kernel update on the compute nodes). You want to do it gracefully: let running jobs finish, prevent new jobs from starting, then perform the maintenance.

This is a planning exercise. There is nothing broken to diagnose. Instead, you will execute a complete maintenance workflow.

### Step 1: Submit a Long-Running Job

First, create a job that will take a while, so we have something to drain around:

```bash
docker exec slurmctld sbatch --wrap="echo 'Starting long job'; sleep 60; echo 'Done'" --job-name=long_job
```

```
Submitted batch job 45
```

Verify it is running:

```bash
docker exec slurmctld squeue -o "%.10i %.9P %.12j %.8T %.10M %.6D %R"
```

```
     JOBID PARTITION         NAME    STATE       TIME  NODES REASON
        45       cpu     long_job  RUNNING       0:03      1 c1
```

### Step 2: Drain All Nodes

This is the key step. Draining prevents new jobs from starting on a node, but lets currently running jobs finish.

```bash
docker exec slurmctld scontrol update NodeName=ALL State=drain Reason="scheduled maintenance window"
```

### Step 3: Observe the Draining State

```bash
docker exec slurmctld sinfo -N -l
```

```
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*     draining    2    1:2:1   1000        0      1      cpu scheduled maintenance window
c2             1      cpu*      drained    2    1:2:1   1000        0      1      cpu scheduled maintenance window
```

Notice the difference:
- **c1** is `draining` -- it has a running job (long_job). It will not accept new jobs, but the running job continues.
- **c2** is `drained` -- no running jobs. It immediately entered the fully drained state.

Try submitting a new job:

```bash
docker exec slurmctld sbatch --wrap="echo new" --job-name=new_job
```

```
Submitted batch job 46
```

```bash
docker exec slurmctld squeue -o "%.10i %.9P %.12j %.8T %.10M %.6D %R"
```

```
     JOBID PARTITION         NAME    STATE       TIME  NODES REASON
        45       cpu     long_job  RUNNING       0:15      1 c1
        46       cpu      new_job  PENDING       0:00      1 (Nodes required for job are DOWN or DRAINED)
```

The new job is stuck pending. The maintenance window is working -- no new work starts.

### Step 4: Wait for Running Jobs to Complete

In production, you would monitor with a loop. Here is a simple approach:

```bash
# Check every 10 seconds until the queue is empty
docker exec slurmctld bash -c '
while [ "$(squeue -h -t running | wc -l)" -gt 0 ]; do
    echo "$(date +%H:%M:%S) - Waiting for $(squeue -h -t running | wc -l) running job(s)..."
    squeue -o "%.10i %.12j %.8T %.10M"
    sleep 10
done
echo "All running jobs have completed."
'
```

Or, if you do not want to wait the full 60 seconds, cancel the long job for this exercise:

```bash
docker exec slurmctld scancel --name=long_job
```

### Step 5: Verify All Nodes Are Fully Drained

```bash
docker exec slurmctld sinfo -N -l
```

```
NODELIST   NODES PARTITION       STATE CPUS    S:C:T MEMORY TMP_DISK WEIGHT AVAIL_FE REASON
c1             1      cpu*      drained    2    1:2:1   1000        0      1      cpu scheduled maintenance window
c2             1      cpu*      drained    2    1:2:1   1000        0      1      cpu scheduled maintenance window
```

Both show `drained` (not `draining`). No jobs are running anywhere. It is safe to perform maintenance.

### Step 6: Perform Maintenance

In a real scenario, this is where you would:
- Upgrade Slurm packages
- Apply kernel updates to compute nodes
- Modify configurations
- Run hardware diagnostics

For this exercise, we will just pretend:

```bash
echo "Performing maintenance... (updating packages, checking hardware, etc.)"
```

### Step 7: Resume the Cluster

```bash
docker exec slurmctld scontrol update NodeName=ALL State=resume
```

### Step 8: Verify Everything is Back to Normal

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
```

The pending job (new_job from Step 3) should now run automatically:

```bash
docker exec slurmctld squeue
```

If the queue is empty, it already ran. Check with `sacct`:

```bash
docker exec slurmctld sacct --format=JobID,JobName,State,Start,End -S now-10minutes
```

### Production Considerations

In a real HPC environment, a maintenance window involves much more than just draining nodes:

**Before the maintenance:**
1. **Send advance notice.** Email users at least 1-2 weeks ahead. Include the date, expected duration, and what to do about running jobs.
2. **Create a reservation** so users can see the upcoming downtime:
   ```bash
   # Example: reserve all nodes for maintenance on a specific date
   scontrol create reservation ReservationName=maint \
       StartTime=2026-04-01T22:00:00 Duration=04:00:00 \
       Nodes=ALL User=root Flags=MAINT,IGNORE_JOBS
   ```
3. **Set a wall-time limit** on the partition so new jobs cannot extend past the maintenance window:
   ```bash
   scontrol update PartitionName=cpu MaxTime=48:00:00
   ```

**During the maintenance:**
4. **Check for requeueable jobs.** Jobs submitted with `--requeue` can be automatically restarted after maintenance:
   ```bash
   squeue -o "%.10i %.12j %.8T %q" -t running
   ```
5. **Hold pending jobs** if the maintenance might change configurations that affect them:
   ```bash
   scontrol hold $(squeue -h -t pending -o "%i" | tr '\n' ',')
   ```

**After the maintenance:**
6. **Release held jobs:**
   ```bash
   scontrol release $(squeue -h -t pending -o "%i" | tr '\n' ',')
   ```
7. **Remove the reservation:**
   ```bash
   scontrol delete ReservationName=maint
   ```
8. **Send an all-clear notice** to users.

---

## Reading Logs

Throughout these scenarios, we used Slurm commands to diagnose problems. But sometimes the commands do not give you enough information. When that happens, read the logs.

### Where Are the Logs?

| Daemon | Log File | Docker Command |
|--------|----------|----------------|
| slurmctld | `/var/log/slurm/slurmctld.log` | `docker exec slurmctld tail -50 /var/log/slurm/slurmctld.log` |
| slurmd (per node) | `/var/log/slurm/slurmd.log` | `docker exec slurm-cpu-worker-1 tail -50 /var/log/slurm/slurmd.log` |
| slurmdbd | `/var/log/slurm/slurmdbd.log` | `docker exec slurmdbd tail -50 /var/log/slurm/slurmdbd.log` |

You can also use the Makefile shortcuts:

```bash
make logs-slurmctld    # streams slurmctld container output (includes startup messages)
make logs-slurmdbd     # streams slurmdbd container output
```

### What to Look For

Increase verbosity temporarily if you need more detail:

```bash
# Set slurmctld to debug mode
docker exec slurmctld scontrol setdebug debug

# Reproduce the problem...

# Check the log
docker exec slurmctld tail -100 /var/log/slurm/slurmctld.log

# Set it back to normal when done
docker exec slurmctld scontrol setdebug info
```

Common log patterns to search for:

```bash
# Errors only
docker exec slurmctld grep -i "error" /var/log/slurm/slurmctld.log | tail -20

# Node communication problems
docker exec slurmctld grep -i "node.*not responding" /var/log/slurm/slurmctld.log | tail -20

# Job failures
docker exec slurmctld grep -i "job.*fail\|job.*kill\|job.*cancel" /var/log/slurm/slurmctld.log | tail -20

# Authentication issues
docker exec slurmctld grep -i "auth\|munge\|credential" /var/log/slurm/slurmctld.log | tail -20
```

---

## Self-Assessment Checklist

After completing all 7 lessons, review this checklist. If you can confidently check every box, you have a solid foundation for Slurm cluster administration.

- [ ] **Daemons:** I can name all Slurm daemons (slurmctld, slurmd, slurmdbd, slurmrestd) and explain each one's role
- [ ] **Configuration:** I can find and modify any directive in slurm.conf, and I know the difference between `scontrol reconfigure` and a full restart
- [ ] **Node management:** I can drain, resume, and troubleshoot nodes using `sinfo` and `scontrol`
- [ ] **Job lifecycle:** I can trace a job from submission to completion using `squeue`, `scontrol show job`, and `sacct`
- [ ] **Accounting:** I can create accounts, add users, configure fair-share, and generate usage reports with `sacctmgr`
- [ ] **REST API:** I can generate JWT tokens, query the API with `curl`, and submit jobs programmatically
- [ ] **Troubleshooting:** I can diagnose stuck jobs, drained nodes, and user submission errors by reading reasons, checking states, and reading logs

---

## Cleanup

When you are done with all lessons:

```bash
make clean   # stops all containers and removes volumes
```

This removes all containers and their data volumes. Next time you `make up`, you start fresh.

---

## Where to Go Next

You now have hands-on experience with the core admin tools. Here are resources for going deeper:

**Official Documentation:**
- Slurm documentation hub: [https://slurm.schedmd.com/documentation.html](https://slurm.schedmd.com/documentation.html)
- slurm.conf reference: [https://slurm.schedmd.com/slurm.conf.html](https://slurm.schedmd.com/slurm.conf.html)
- Man pages inside the container: `docker exec slurmctld man slurm.conf`, `docker exec slurmctld man squeue`, etc.
- SchedMD tutorials: [https://slurm.schedmd.com/tutorials.html](https://slurm.schedmd.com/tutorials.html)

**Topics Not Covered in These Lessons:**
- **Preemption** -- letting high-priority jobs kill lower-priority ones to free resources
- **Reservations** -- blocking out nodes/times for specific users or maintenance
- **Burst buffer** -- staging data for I/O-intensive jobs
- **Topology-aware scheduling** -- optimizing job placement based on network topology
- **Cgroups v2** -- fine-grained resource isolation (memory limits, CPU pinning)
- **Federation** -- connecting multiple Slurm clusters together
- **Power saving** -- automatically powering down idle nodes

**Practice Ideas:**
- Scale to 4 CPU workers (`make scale-cpu-workers N=4`) and experiment with backfill scheduling behavior
- Enable the GPU profile and learn GRES (Generic Resources) management
- Set up Elasticsearch monitoring and build a Kibana dashboard for job completion data
- Write a Python script that uses the REST API to build a simple cluster status dashboard

---

[< Previous: Lesson 7 - REST API and Monitoring](07-rest-api.md) | [Back to Lesson Index](README.md)
