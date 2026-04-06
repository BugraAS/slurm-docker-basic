# Lesson 5: Job Scheduling Internals

**Goal:** Understand the full job lifecycle from submission to completion, from the admin perspective. Learn how the scheduler makes decisions, how array jobs and dependencies work, and how the Lua job submit plugin can enforce site policies.

**Estimated time:** 45-60 minutes

**Prerequisites:** Complete [Lessons 1-4](01-daemons.md). Your cluster should be running with 2 CPU workers (`make status` shows `c1,c2` in `idle` state).

---

## 1. What Happens When a User Runs sbatch

On TRUBA, you typed `sbatch my_job.sh` and it disappeared into a queue. As an admin, you need to understand every step of that process. Here is the full sequence:

```
User runs sbatch
       |
       v
  1. slurmctld receives the submission
       |
       v
  2. Lua job submit plugin runs (job_submit.lua)
     - Can reject, modify, or accept the job
       |
       v
  3. Job enters PENDING state
     - Priority is calculated
       |
       v
  4. Scheduler (sched/backfill) runs
     - Finds a node with enough resources
       |
       v
  5. Job dispatched to slurmd on the chosen node
     - State changes to RUNNING
       |
       v
  6. slurmd executes the batch script
       |
       v
  7. Job finishes → COMPLETING → COMPLETED (or FAILED/TIMEOUT)
       |
       v
  8. Accounting record written to slurmdbd → MariaDB
```

Every one of these steps is inspectable. Let's trace a real job through the entire lifecycle.

---

## 2. Submit and Trace a Job

### Step 1: Submit

```bash
docker exec slurmctld sbatch /data/examples/jobs/simple_hostname.sh
```

```
Submitted batch job 1
```

The number `1` is the **JobID**. It is a cluster-wide unique identifier assigned by slurmctld. Job IDs increment monotonically and never reset (unless you reconfigure `FirstJobId` and wipe the state).

### Step 2: Inspect with scontrol

The job will likely complete in under a second, but let's look at all the details. If the job already finished, `scontrol` still shows it (for a while -- controlled by `MinJobAge=300` in slurm.conf, meaning 5 minutes):

```bash
docker exec slurmctld scontrol show job 1
```

Expected output (annotated):

```
JobId=1 JobName=hostname_test
   UserId=root(0) GroupId=root(0) MCS_label=N/A
   Priority=1 Nice=0 Account=(null) QOS=normal
   JobState=COMPLETED Reason=None Dependency=(null)
   Requeue=1 Restarts=0 BatchFlag=1 Reboot=0 ExitCode=0:0
   RunTime=00:00:01 TimeLimit=00:01:00 TimeMin=N/A
   SubmitTime=2026-03-26T10:30:00 EligibleTime=2026-03-26T10:30:00
   AccrueTime=2026-03-26T10:30:00
   StartTime=2026-03-26T10:30:00 EndTime=2026-03-26T10:30:01 Deadline=N/A
   ...
   Partition=cpu AllocNode:Sid=slurmctld:48
   ReqNodeList=(null) ExcNodeList=(null)
   NodeList=c1
   BatchHost=c1
   NumNodes=1 NumCPUs=1 NumTasks=1 CPUs/Task=1 ReqB:S:C:T=0:0:*:*
   ...
   Command=/data/examples/jobs/simple_hostname.sh
   WorkDir=/data
   StdErr=/data/hostname_test_1.out
   StdOut=/data/hostname_test_1.out
   ...
```

Here are the most important fields, grouped by category:

**Identity:**

| Field | Meaning |
|-------|---------|
| JobId=1 | Unique job identifier. |
| JobName=hostname_test | Set by `#SBATCH --job-name`. |
| UserId=root(0) | Who submitted the job. In Docker, we run as root. On a real cluster, this would be the user's UID. |
| Account=(null) | Slurm accounting account. `(null)` because we have not set up accounts yet. |

**State and timing:**

| Field | Meaning |
|-------|---------|
| JobState=COMPLETED | Current state. See Section 3 for all states. |
| ExitCode=0:0 | `exit_code:signal`. `0:0` means clean exit, no signal. |
| SubmitTime | When sbatch was called. |
| StartTime | When the job actually began executing. |
| EndTime | When it finished. |
| RunTime=00:00:01 | Actual wall time used. |
| TimeLimit=00:01:00 | Maximum allowed (from `#SBATCH --time`). |

**Resources:**

| Field | Meaning |
|-------|---------|
| Partition=cpu | Which partition the job ran in. |
| NodeList=c1 | Which node(s) executed the job. |
| BatchHost=c1 | The node that ran the batch script (always one node for sbatch). |
| NumNodes=1 | Nodes requested. |
| NumCPUs=1 | CPUs allocated. |
| NumTasks=1 | Tasks (from `--ntasks`). |

**Paths:**

| Field | Meaning |
|-------|---------|
| Command | The script that was submitted. |
| WorkDir | Working directory (set by `slurmctld`'s working_dir in docker-compose.yml). |
| StdOut / StdErr | Where output goes. `%j` in the `#SBATCH --output` directive was replaced with the job ID. |

### Step 3: View Formatted Queue

While a job is still in the queue (pending or running), `squeue` shows it:

```bash
docker exec slurmctld squeue -l
```

If the job already completed, squeue will be empty:

```
Thu Mar 26 10:30:05 2026
             JOBID PARTITION     NAME     USER    STATE       TIME TIME_LIMI  NODES NODELIST(REASON)
```

To see completed jobs, use `sacct` (Slurm accounting):

### Step 4: Check Accounting Records

```bash
docker exec slurmctld sacct -j 1 --format=JobID,JobName,Partition,State,ExitCode,Elapsed,NodeList
```

```
JobID           JobName  Partition      State ExitCode    Elapsed   NodeList
------------ ---------- ---------- ---------- -------- ---------- ----------
1            hostname_+        cpu  COMPLETED      0:0   00:00:01         c1
1.batch           batch             COMPLETED      0:0   00:00:01         c1
```

Notice there are **two rows**: the main job (ID `1`) and the batch step (`1.batch`). Every sbatch job has an implicit batch step -- this is the process that actually runs your script. Multi-step jobs (using `srun` inside a batch script) would show additional steps.

### Step 5: Read the Output

```bash
docker exec slurmctld cat /data/hostname_test_1.out
```

```
Job started at: Thu Mar 26 10:30:00 UTC 2026
Running on node: c1
Job ID: 1
Number of tasks: 1
Job completed at: Thu Mar 26 10:30:00 UTC 2026
```

---

## 3. Job States Lifecycle

Every job passes through a series of states. Here is the complete lifecycle:

```
                              +---> CANCELLED (by user: scancel, or by admin)
                              |
PENDING ---> RUNNING ---> COMPLETING ---> COMPLETED  (exit code 0)
                |                    |
                |                    +--> FAILED      (exit code != 0)
                |                    |
                |                    +--> TIMEOUT     (hit wall time limit)
                |
                +---> SUSPENDED (admin: scontrol suspend)
                        |
                        +---> RUNNING (admin: scontrol resume)
```

| State | What triggers it |
|-------|-----------------|
| PENDING | Job is submitted but waiting. Could be waiting for resources, priority, or a dependency. |
| RUNNING | Scheduler found resources; job dispatched to slurmd. |
| COMPLETING | Job process has exited, but Slurm is cleaning up (epilog scripts, freeing resources). Usually lasts < 1 second. |
| COMPLETED | Clean exit (exit code 0). |
| FAILED | Non-zero exit code (your script returned an error). |
| TIMEOUT | Job hit its `--time` limit. Slurm sends SIGTERM, waits `KillWait=30` seconds, then SIGKILL. |
| CANCELLED | Someone ran `scancel`. Shows who cancelled it in `scontrol show job`. |
| SUSPENDED | Admin paused the job. Rare; used for preemption or manual intervention. |
| NODE_FAIL | The node running the job went down unexpectedly. |
| OUT_OF_MEMORY | Job exceeded its memory allocation (if memory enforcement is enabled). |

---

## 4. Array Jobs

Array jobs are one of the most powerful Slurm features for parameter sweeps and batch processing. You have probably used them on TRUBA. Let's look at them from the admin side.

### Submit an Array Job

```bash
docker exec slurmctld sbatch /data/examples/jobs/array_job.sh
```

```
Submitted batch job 2
```

This job was submitted with `#SBATCH --array=1-5`, meaning Slurm creates 5 sub-tasks. Check the queue immediately:

```bash
docker exec slurmctld squeue -l
```

```
Thu Mar 26 10:31:00 2026
             JOBID PARTITION     NAME     USER    STATE       TIME TIME_LIMI  NODES NODELIST(REASON)
             2_1         cpu array_te     root  RUNNING       0:01   00:01:00      1 c1
             2_2         cpu array_te     root  RUNNING       0:01   00:01:00      1 c2
             2_3         cpu array_te     root  PENDING       0:00   00:01:00      1 (Resources)
             2_4         cpu array_te     root  PENDING       0:00   00:01:00      1 (Resources)
             2_5         cpu array_te     root  PENDING       0:00   00:01:00      1 (Resources)
```

Notice the job IDs: `2_1`, `2_2`, `2_3`, etc. The format is `ArrayJobID_ArrayTaskID`. Two sub-tasks are running (one per available node), and three are pending because all CPUs are in use.

### What the Script Does

The array job script uses the `SLURM_ARRAY_TASK_ID` environment variable:

```bash
#!/bin/bash
#SBATCH --job-name=array_test
#SBATCH --output=/data/array_test_%A_%a.out
#SBATCH --array=1-5
#SBATCH --time=00:01:00

echo "Array job task $SLURM_ARRAY_TASK_ID of array job $SLURM_ARRAY_JOB_ID"
echo "Running on: $(hostname)"
sleep $((SLURM_ARRAY_TASK_ID))
echo "Task $SLURM_ARRAY_TASK_ID completed at: $(date)"
```

Key SBATCH directives for arrays:

| Directive | Meaning |
|-----------|---------|
| `--array=1-5` | Create tasks with IDs 1, 2, 3, 4, 5. Other formats: `1-100`, `1,3,5,7`, `1-100%10` (max 10 running at once). |
| `--output=%A_%a.out` | `%A` = array job ID, `%a` = array task ID. Each sub-task gets its own output file. |

### Admin View: Array Job Accounting

After the array job completes, check accounting:

```bash
docker exec slurmctld sacct -j 2 --format=JobID,JobName,State,ExitCode,Elapsed,NodeList
```

```
JobID           JobName      State ExitCode    Elapsed   NodeList
------------ ---------- ---------- -------- ---------- ----------
2_1          array_test  COMPLETED      0:0   00:00:01         c1
2_1.batch         batch  COMPLETED      0:0   00:00:01         c1
2_2          array_test  COMPLETED      0:0   00:00:02         c2
2_2.batch         batch  COMPLETED      0:0   00:00:02         c2
2_3          array_test  COMPLETED      0:0   00:00:03         c1
2_3.batch         batch  COMPLETED      0:0   00:00:03         c1
2_4          array_test  COMPLETED      0:0   00:00:04         c2
2_4.batch         batch  COMPLETED      0:0   00:00:04         c2
2_5          array_test  COMPLETED      0:0   00:00:05         c1
2_5.batch         batch  COMPLETED      0:0   00:00:05         c1
```

Each sub-task has its own accounting record with its own elapsed time and node assignment. This is what makes array jobs powerful -- one submission, full individual tracking.

---

## 5. Job Dependencies

Dependencies let you create workflows: "run job B only after job A succeeds." This is essential for multi-stage pipelines.

### Step 1: Submit a Base Job

```bash
docker exec slurmctld sbatch --wrap="echo 'Base job running'; sleep 30" --job-name=base_job
```

```
Submitted batch job 3
```

### Step 2: Submit a Dependent Job

Use the job ID from step 1 (in this case, `3`):

```bash
docker exec slurmctld sbatch --dependency=afterok:3 --wrap="echo 'Dependent job running - base succeeded'" --job-name=dep_job
```

```
Submitted batch job 4
```

### Step 3: Check the Queue

```bash
docker exec slurmctld squeue -o "%.8i %.9P %.10j %.8T %.6M %.4D %R"
```

```
   JOBID PARTITION       NAME    STATE   TIME NODE NODELIST(REASON)
       3       cpu   base_job  RUNNING   0:05    1 c1
       4       cpu   dep_job  PENDING   0:00    1 (Dependency)
```

Job 4 is `PENDING` with reason `(Dependency)`. It will not start until job 3 completes successfully (exit code 0).

### Step 4: Inspect the Dependency

```bash
docker exec slurmctld scontrol show job 4 | grep -i depend
```

```
   Dependency=afterok:3
```

### Dependency Types

| Type | Meaning |
|------|---------|
| `afterok:JobID` | Start after JobID completes with exit code 0. **Most common.** |
| `afternotok:JobID` | Start after JobID fails (exit code != 0). Useful for error-handling jobs. |
| `afterany:JobID` | Start after JobID finishes, regardless of exit code. |
| `after:JobID` | Start after JobID starts running (not finishes). Rare. |
| `singleton` | Only one job with this name+user can run at a time. Next one waits for the previous to finish. |

You can chain multiple dependencies:

```bash
# Job 6 waits for BOTH job 3 and job 5 to succeed
sbatch --dependency=afterok:3:5 --wrap="echo 'both done'" --job-name=both_done
```

**Admin tip:** If a dependency can never be satisfied (e.g., `afterok:3` but job 3 failed), the dependent job stays `PENDING` forever with reason `DependencyNeverSatisfied`. The admin or user must cancel it manually with `scancel`.

Wait for the base job to finish, then verify the dependent job runs:

```bash
# Wait ~30 seconds for base_job to finish, then:
docker exec slurmctld sacct --format=JobID,JobName,State,ExitCode -j 3,4
```

```
JobID           JobName      State ExitCode
------------ ---------- ---------- --------
3              base_job  COMPLETED      0:0
3.batch           batch  COMPLETED      0:0
4               dep_job  COMPLETED      0:0
4.batch           batch  COMPLETED      0:0
```

Both completed successfully. The dependency was satisfied.

---

## 6. Pending Job Reasons

When a job is stuck in `PENDING`, the reason tells you why. This is one of the most common things users will ask you about. Let's generate some pending reasons intentionally.

### Reason: Resources

Submit a job requesting more memory than any node has:

```bash
docker exec slurmctld sbatch --mem=999999 --wrap="hostname" --job-name=too_much_mem
```

```
Submitted batch job 5
```

```bash
docker exec slurmctld squeue -o "%.8i %.9P %.12j %.8T %.6M %.4D %R"
```

```
   JOBID PARTITION         NAME    STATE   TIME NODE NODELIST(REASON)
       5       cpu too_much_me  PENDING   0:00    1 (Resources)
```

The reason `(Resources)` means Slurm cannot find any node with enough resources. This job will sit in PENDING forever because no node has 999999 MB of memory.

Clean it up:

```bash
docker exec slurmctld scancel 5
```

### Reason: PartitionNodeLimit

Submit a job requesting more nodes than the partition has:

```bash
docker exec slurmctld sbatch --nodes=10 --wrap="hostname" --job-name=too_many_nodes
```

```
Submitted batch job 6
```

```bash
docker exec slurmctld squeue -o "%.8i %.9P %.12j %.8T %.6M %.4D %R"
```

```
   JOBID PARTITION         NAME    STATE   TIME NODE NODELIST(REASON)
       6       cpu too_many_no  PENDING   0:00   10 (Resources)
```

Clean up:

```bash
docker exec slurmctld scancel 6
```

### Common Pending Reasons Reference

| Reason | Meaning | What to do |
|--------|---------|------------|
| `Resources` | Not enough CPUs, memory, or nodes available right now | Wait for other jobs to finish, or reduce the request |
| `Priority` | Other jobs have higher priority | Wait (backfill scheduler may still start it sooner) |
| `Dependency` | Waiting for another job to finish | Check the dependency chain |
| `DependencyNeverSatisfied` | Dependency target failed/cancelled | Cancel this job |
| `QOSMaxJobsPerUserLimit` | User hit QOS job count limit | Wait or ask admin to adjust QOS |
| `PartitionDown` | The target partition is disabled | Admin must set partition UP |
| `ReqNodeNotAvail` | A specifically requested node is unavailable | Check node state |
| `BadConstraints` | Job constraints cannot be satisfied by any node | Fix the `--constraint` value |
| `InvalidAccount` | Submitted with a non-existent account | Fix `--account` |

---

## 7. The Lua Job Submit Plugin

Slurm supports plugins that run on every job submission **before** the job enters the queue. Our cluster uses the Lua plugin (`JobSubmitPlugins=lua` in slurm.conf). Let's examine it.

### Current Configuration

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

Right now, both functions just return `slurm.SUCCESS`, meaning every submission and modification is accepted without changes. This is a pass-through -- it does nothing but is ready for you to add policies.

### How It Works

The Lua plugin has two functions:

| Function | When it runs | What it receives |
|----------|-------------|-----------------|
| `slurm_job_submit` | On every `sbatch`/`salloc`/`srun` submission | The job description (modifiable), partition list, submitting user ID |
| `slurm_job_modify` | On every `scontrol update job` | The job description, existing job record, partition list, modifying user ID |

The function can:
- **Accept** the job: return `slurm.SUCCESS`
- **Reject** the job: return `slurm.ERROR` (submission fails with an error)
- **Modify** the job: change fields in `job_desc` before returning `slurm.SUCCESS`

### A Realistic Production Example

Here is what a real HPC site might use. This enforces two policies: (1) every job must have a time limit, and (2) if no memory is requested, default to 4 GB.

```lua
function slurm_job_submit(job_desc, part_list, submit_uid)

  -- Policy 1: Reject jobs without a time limit
  if job_desc.time_limit == slurm.NO_VAL then
    slurm.log_info("job_submit: Rejected job from uid %d: no time limit set", submit_uid)
    slurm.log_user("ERROR: You must specify a time limit (--time). Example: --time=01:00:00")
    return slurm.ERROR
  end

  -- Policy 2: Default memory to 4GB if not specified
  if job_desc.min_mem_per_node == slurm.NO_VAL then
    job_desc.min_mem_per_node = 4096
    slurm.log_info("job_submit: Set default memory to 4096MB for job from uid %d", submit_uid)
  end

  return slurm.SUCCESS
end

function slurm_job_modify(job_desc, job_rec, part_list, modify_uid)
  return slurm.SUCCESS
end
```

With this plugin:

```bash
# This would be REJECTED (no --time):
sbatch --wrap="hostname"
# sbatch: error: You must specify a time limit (--time). Example: --time=01:00:00

# This would be ACCEPTED (has --time, memory defaulted to 4GB):
sbatch --time=01:00:00 --wrap="hostname"
```

### Where the Logs Go

Plugin log messages (from `slurm.log_info`) appear in the slurmctld log:

```bash
docker exec slurmctld tail -5 /var/log/slurm/slurmctld.log
```

User-facing messages (from `slurm.log_user`) appear in the user's terminal as error output.

### Important Notes for Admins

- **No restart needed** to update the Lua plugin. Slurm re-reads `job_submit.lua` on every submission. Just edit the file and the next `sbatch` uses the new code.
- **Syntax errors crash submissions.** If your Lua has a bug, ALL submissions will fail. Always test with a simple `sbatch --wrap="hostname"` after editing.
- **The plugin runs on slurmctld**, not on compute nodes. It has access to the controller's filesystem and environment.

---

## 8. Challenge: Create an "express" Partition

Now put your knowledge together. Your task: create a new partition called `express` that is designed for short, quick jobs.

**Requirements:**
- Partition name: `express`
- Maximum wall time: 5 minutes
- Maximum nodes per job: 1
- Should use the same CPU nodes as the `cpu` partition
- Should NOT be the default partition

**Hints:**
- You need to edit `/etc/slurm/slurm.conf` inside the running container.
- You need a PartitionName line similar to the existing `cpu` partition.
- After editing, run `scontrol reconfigure` to apply changes (no restart needed).

Try it yourself before looking at the solution below.

---

<details>
<summary><strong>Click to reveal the solution</strong></summary>

### Step 1: Edit slurm.conf

Open the config file inside the slurmctld container:

```bash
docker exec slurmctld bash -c 'cat >> /etc/slurm/slurm.conf << EOF

# Express partition for quick jobs (max 5 minutes, max 1 node)
PartitionName=express Nodes=cpu_nodes Default=NO MaxTime=00:05:00 MaxNodes=1 State=UP
EOF'
```

### Step 2: Apply the Configuration

```bash
docker exec slurmctld scontrol reconfigure
```

No output means success.

### Step 3: Verify

```bash
docker exec slurmctld sinfo
```

```
PARTITION AVAIL  TIMELIMIT  NODES  STATE NODELIST
cpu*         up   infinite      2   idle c1,c2
express      up      5:00      2   idle c1,c2
gpu          up   infinite      0    n/a
```

The `express` partition now exists with a 5-minute time limit. Notice it shares the same nodes (`c1,c2`) as the `cpu` partition. Nodes can belong to multiple partitions.

### Step 4: Test It

Submit a quick job to the express partition:

```bash
docker exec slurmctld sbatch --partition=express --wrap="echo 'Express job on' \$(hostname)" --time=00:01:00
```

```
Submitted batch job 7
```

Verify it ran:

```bash
docker exec slurmctld sacct -j 7 --format=JobID,JobName,Partition,State,Elapsed
```

```
JobID           JobName  Partition      State    Elapsed
------------ ---------- ---------- ---------- ----------
7                  wrap    express  COMPLETED   00:00:00
7.batch           batch             COMPLETED   00:00:00
```

Now test the time limit enforcement. Submit a job that would exceed 5 minutes:

```bash
docker exec slurmctld sbatch --partition=express --time=00:10:00 --wrap="sleep 600"
```

```
sbatch: error: Batch job submission failed: Requested time limit is invalid (missing or exceeds some limit)
```

Slurm rejected the submission because `--time=00:10:00` exceeds the partition's `MaxTime=00:05:00`.

### Step 5: Test MaxNodes

```bash
docker exec slurmctld sbatch --partition=express --nodes=2 --time=00:01:00 --wrap="srun hostname"
```

```
sbatch: error: Batch job submission failed: Requested node configuration is not available
```

The partition only allows 1 node per job, so a 2-node request is rejected.

</details>

---

**Note:** Changes made inside running containers are not persistent. If you `make clean` and `make up`, the express partition will be gone because the container image does not include it. To make it permanent, you would edit `config/25.11/slurm.conf` in the repository and rebuild the image. You will learn about persistent configuration management in a future lesson.

---

## 9. Key Takeaways

1. **The job lifecycle is fully inspectable.** Use `scontrol show job` for live detail, `squeue` for the queue, and `sacct` for historical accounting. These three commands answer 90% of "what happened to my job?" questions.

2. **Pending reasons are your diagnostic tool.** When users ask "why isn't my job running?", the REASON column in `squeue` tells you exactly why. Learn the common reasons by heart.

3. **Array jobs are one submission, many tasks.** Each sub-task gets its own ID (`JobID_TaskID`), its own output file, its own accounting record, and its own node assignment. They are the right tool for parameter sweeps.

4. **Dependencies create workflows.** `afterok` is the most common type. Watch out for `DependencyNeverSatisfied` -- it means the chain is broken and the job will never run.

5. **The Lua job submit plugin is your policy engine.** It runs on every submission before the job enters the queue. Use it to enforce time limits, set defaults, restrict partitions, or implement any site-specific rules. No restart is needed to update it.

6. **Partitions are cheap to create.** A node can belong to multiple partitions. Use partitions to create different "service levels" -- express queues with short time limits, long-running queues with lower priority, GPU-only queues, etc.

7. **scontrol reconfigure is your friend.** Most slurm.conf changes take effect with `scontrol reconfigure` -- no daemon restart, no job disruption.

---

**Next steps:** You now understand resources, nodes, and job scheduling. Future lessons will cover accounting (sacctmgr, fairshare, QOS), the REST API, and monitoring with Elasticsearch.
