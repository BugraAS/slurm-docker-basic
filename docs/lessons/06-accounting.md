# Lesson 6: Accounting and Fair-Share

**Goal:** Understand Slurm's multi-tenant accounting and priority system. Learn to create accounts, assign users, configure fair-share scheduling, and generate usage reports.

**Estimated time:** 45-60 minutes

**Prerequisites:** Complete [Lessons 1-5](01-daemons.md). Your cluster should be running with 2 CPU workers (`make status` shows `c1,c2` in `idle` state).

---

## 1. Why Accounting Matters

On TRUBA, you ran `sbatch` and your job eventually ran. You probably never thought about who pays for the CPU hours, or why some jobs wait longer than others.

As an admin, these are your core responsibilities:

- **Track usage.** The department head asks: "How much CPU time did the physics group use last month?" You need an answer.
- **Enforce fairness.** If one research group submits 10,000 jobs and another submits 10, the first group should not starve the second.
- **Set limits.** A student should not be able to consume the entire cluster. Groups should have budgets.
- **Generate reports.** Funding agencies want utilization numbers. Management wants to see who is using the expensive hardware.

Slurm handles all of this through its **accounting system**, which stores every job record in the MariaDB database (via slurmdbd) and uses that data to compute priorities.

### The Accounting Hierarchy

Slurm organizes resources in a tree:

```
Cluster: linux
    |
    +-- Account: root (default, always exists)
    |       |
    |       +-- Account: physics
    |       |       +-- User: physicist
    |       |
    |       +-- Account: biology
    |               +-- User: biologist
    |
    (accounts can nest deeper)
```

Think of **accounts** as research groups, departments, or projects. **Users** belong to accounts. This hierarchy determines:

1. **Who can submit jobs** (users must belong to at least one account)
2. **How priority is calculated** (fair-share compares actual usage vs. allocated share)
3. **What limits apply** (max jobs, max CPUs, max wall time per account)

---

## 2. Enable Multifactor Priority

By default, this cluster uses `priority/basic`, which is simple FIFO (first in, first out). Every job gets the same priority and they run in submission order. This is useless for fair-share because there is no concept of "shares" or "usage weight."

To make fair-share work, you must switch to `priority/multifactor`. Let's check the current setting:

```bash
docker exec slurmctld scontrol show config | grep PriorityType
```

```
PriorityType           = priority/basic
```

Now enable multifactor priority. We need to uncomment and set the priority parameters in slurm.conf:

```bash
docker exec slurmctld bash -c "sed -i 's/^#PriorityType=priority\/multifactor/PriorityType=priority\/multifactor/' /etc/slurm/slurm.conf"
```

Next, add the priority weight configuration. These weights determine how much each factor contributes to a job's priority score:

```bash
docker exec slurmctld bash -c "cat >> /etc/slurm/slurm.conf << 'EOF'

# Multifactor priority weights
PriorityWeightAge=1000
PriorityWeightFairshare=10000
PriorityWeightJobSize=500
PriorityWeightPartition=1000
PriorityWeightQOS=2000
PriorityDecayHalfLife=7-0
PriorityMaxAge=7-0
EOF"
```

What each weight means:

| Parameter | Weight | What it controls |
|-----------|--------|-----------------|
| PriorityWeightAge | 1000 | How long the job has been waiting in the queue. Longer wait = higher priority. |
| PriorityWeightFairshare | 10000 | Usage vs. allocated share. **This is the biggest weight** -- it dominates priority. Groups that have used less than their share get a boost. |
| PriorityWeightJobSize | 500 | Larger jobs get a slight priority boost. This prevents large jobs from starving behind a stream of small ones. |
| PriorityWeightPartition | 1000 | Per-partition priority adjustments (admins can make some partitions higher priority). |
| PriorityWeightQOS | 2000 | Quality of Service overrides. QOS can boost or penalize priority. |
| PriorityDecayHalfLife | 7-0 | Old usage "decays" over 7 days. Usage from a week ago counts half as much. |
| PriorityMaxAge | 7-0 | A job waiting 7 days gets the maximum age bonus. After that, the age component is capped. |

The priority formula is roughly: `Priority = (Age * 1000) + (FairShare * 10000) + (JobSize * 500) + (Partition * 1000) + (QOS * 2000)`. Since FairShare has the highest weight (10000), it dominates -- exactly what we want for a multi-tenant cluster.

Apply the configuration change:

```bash
docker exec slurmctld scontrol reconfigure
```

No output means success. Verify:

```bash
docker exec slurmctld scontrol show config | grep PriorityType
```

```
PriorityType           = priority/multifactor
```

Also verify the weights are loaded:

```bash
docker exec slurmctld scontrol show config | grep PriorityWeight
```

```
PriorityWeightAge      = 1000
PriorityWeightAssoc    = 0
PriorityWeightFairShare = 10000
PriorityWeightJobSize  = 500
PriorityWeightPartition = 1000
PriorityWeightQOS      = 2000
```

---

## 3. View Current Accounting State

Before creating anything new, let's see what already exists.

### The Cluster

```bash
docker exec slurmctld sacctmgr show cluster format=Cluster,Classification,RPC
```

```
   Cluster Classification     RPC
---------- -------------- -------
     linux        default    9600
```

There is one cluster called `linux` (set in slurm.conf with `ClusterName=linux`). This name ties everything together -- all accounting data is stored under this cluster name.

### Existing Accounts

```bash
docker exec slurmctld sacctmgr show account format=Account,Description,Organization
```

```
   Account                Descr   Organization
---------- -------------------- --------------
      root default root account           root
```

Only the `root` account exists. This is created automatically and is the top of the hierarchy.

### Existing Users

```bash
docker exec slurmctld sacctmgr show user format=User,DefaultAccount,AdminLevel
```

```
      User   Def Acct  Admin
---------- ---------- ---------
      root       root Administr
```

Only the `root` user is registered in accounting. Even though Linux users exist on the system, Slurm accounting is a separate database. You need to register users in both places.

---

## 4. Create Accounts and Users

Let's simulate a real multi-tenant setup with two research groups: physics and biology.

### Step 1: Create the Accounts

```bash
docker exec slurmctld sacctmgr -i add account physics Description="Physics Department" Organization="Science"
```

```
 Adding Account(s)
  physics
 Associations
  A = physics   C = linux
```

```bash
docker exec slurmctld sacctmgr -i add account biology Description="Biology Department" Organization="Science"
```

```
 Adding Account(s)
  biology
 Associations
  A = biology   C = linux
```

The `-i` flag means "immediate" -- it skips the confirmation prompt. Without it, sacctmgr would ask "Would you like to commit changes? (You have 2 seconds to decide)".

### Step 2: Add Users to Accounts in Slurm

```bash
docker exec slurmctld sacctmgr -i add user physicist Account=physics
```

```
 Adding User(s)
  physicist
 Associations
  U = physicist  A = physics    C = linux
 Non Default Associations
  U = physicist  A = physics    C = linux
```

```bash
docker exec slurmctld sacctmgr -i add user biologist Account=biology
```

```
 Adding User(s)
  biologist
 Associations
  U = biologist  A = biology    C = linux
 Non Default Associations
  U = biologist  A = biology    C = linux
```

### Step 3: Create Linux Users on ALL Nodes

This is a critical step that catches many new admins. Slurm accounting and Linux are separate systems. When `physicist` submits a job that runs on `c1`, the `slurmd` on `c1` needs a Linux user called `physicist` to run the job as. Without this, jobs will fail with a "user not found" error.

You must create the Linux user on **every node** that might run their jobs: the controller and all workers.

```bash
docker exec slurmctld useradd -M physicist
docker exec slurmctld useradd -M biologist
docker exec slurm-cpu-worker-1 useradd -M physicist
docker exec slurm-cpu-worker-1 useradd -M biologist
docker exec slurm-cpu-worker-2 useradd -M physicist
docker exec slurm-cpu-worker-2 useradd -M biologist
```

The `-M` flag means "do not create a home directory." These are service accounts for job execution, not interactive users.

On a real HPC cluster, you would use LDAP or NIS to synchronize users across all nodes. In our Docker environment, we create them manually on each container.

### Step 4: Verify the Setup

```bash
docker exec slurmctld sacctmgr show account format=Account,Description,Organization
```

```
   Account                Descr   Organization
---------- -------------------- --------------
      root default root account           root
   biology  Biology Department        Science
   physics  Physics Department        Science
```

```bash
docker exec slurmctld sacctmgr show user format=User,DefaultAccount,AdminLevel
```

```
      User   Def Acct  Admin
---------- ---------- ---------
 biologist    biology      None
 physicist    physics      None
      root       root Administr
```

Both users are registered with their respective default accounts. `AdminLevel=None` means they are regular users (not Slurm administrators).

### Step 5: Verify the Association Tree

The "association" is the link between a user, an account, and a cluster. Let's see the full picture:

```bash
docker exec slurmctld sacctmgr show association format=Cluster,Account,User,Share tree
```

```
   Cluster    Account       User     Share
---------- ---------- ---------- ---------
     linux       root                    1
     linux       root       root         1
     linux    biology                    1
     linux    biology  biologist         1
     linux    physics                    1
     linux    physics  physicist         1
```

Every row here is an "association." The `Share` column shows the fair-share weight -- currently all set to 1, meaning equal shares. We will change this later.

---

## 5. Fair-Share in Action

Now let's see fair-share actually working. The idea is simple: if two groups have equal shares but one group uses more resources, that group's priority should drop so the other group can catch up.

### Step 1: Check Initial Shares

```bash
docker exec slurmctld sshare -a
```

```
             Account       User  RawShares  NormShares    RawUsage  EffectvUsage  FairShare
-------------------- ---------- ---------- ----------- ----------- ------------- ----------
root                                          0.000000           0      0.000000   0.500000
 root                      root          1    1.000000           0      0.000000   0.500000
 biology                              1    0.500000           0      0.000000   0.500000
  biology              biologist          1    1.000000           0      0.000000   0.500000
 physics                              1    0.500000           0      0.000000   0.500000
  physics              physicist          1    1.000000           0      0.000000   0.500000
```

Key columns:

| Column | Meaning |
|--------|---------|
| RawShares | The assigned share weight (1 for everyone right now) |
| NormShares | Normalized share -- the fraction of total cluster this entity "deserves" |
| RawUsage | Actual resource-seconds consumed |
| EffectvUsage | Normalized usage as a fraction |
| FairShare | The fair-share factor (0.0 to 1.0). Higher = more priority. 0.5 = neutral (no usage yet). |

Both groups start with `FairShare=0.500000` -- perfectly equal. No one has used anything yet.

### Step 2: Generate Usage for Physics

Let's submit several jobs as the `physicist` user:

```bash
docker exec slurmctld su -s /bin/bash physicist -c "sbatch --wrap='sleep 10' --time=00:05:00"
docker exec slurmctld su -s /bin/bash physicist -c "sbatch --wrap='sleep 10' --time=00:05:00"
docker exec slurmctld su -s /bin/bash physicist -c "sbatch --wrap='sleep 10' --time=00:05:00"
```

```
Submitted batch job 1
Submitted batch job 2
Submitted batch job 3
```

Watch them run:

```bash
docker exec slurmctld squeue -o "%.8i %.9P %.8j %.8u %.8T %.6M %.4D %R"
```

```
   JOBID PARTITION     NAME     USER    STATE   TIME NODE NODELIST(REASON)
       1       cpu     wrap physici+  RUNNING   0:02    1 c1
       2       cpu     wrap physici+  RUNNING   0:02    1 c2
       3       cpu     wrap physici+  PENDING   0:00    1 (Priority)
```

Two jobs are running (one per node), and the third is pending. Wait about 15 seconds for all three to complete.

### Step 3: Observe Fair-Share Impact

After the jobs complete, check shares again:

```bash
docker exec slurmctld sshare -a
```

```
             Account       User  RawShares  NormShares    RawUsage  EffectvUsage  FairShare
-------------------- ---------- ---------- ----------- ----------- ------------- ----------
root                                          0.000000          30      1.000000   0.500000
 root                      root          1    1.000000           0      0.000000   0.500000
 biology                              1    0.500000           0      0.000000   1.000000
  biology              biologist          1    1.000000           0      0.000000   1.000000
 physics                              1    0.500000          30      1.000000   0.000000
  physics              physicist          1    1.000000          30      1.000000   0.000000
```

Look at the changes:

- **Physics** now has `RawUsage=30` (roughly 30 CPU-seconds from 3 jobs x 10 seconds) and `FairShare=0.000000`. Their priority has dropped to the minimum.
- **Biology** still has `RawUsage=0` and `FairShare=1.000000`. They have used nothing, so they get maximum priority.

This means if both groups submit a job right now, the biology job will run first. The system is self-correcting.

### Step 4: See Priority in Action

Submit competing jobs from both users:

```bash
docker exec slurmctld su -s /bin/bash physicist -c "sbatch --wrap='sleep 5' --time=00:05:00 --job-name=phys_job"
docker exec slurmctld su -s /bin/bash biologist -c "sbatch --wrap='sleep 5' --time=00:05:00 --job-name=bio_job"
```

```
Submitted batch job 4
Submitted batch job 5
```

Check priority breakdown immediately:

```bash
docker exec slurmctld sprio -l
```

```
          JOBID PARTITION     USER   PRIORITY        AGE  FAIRSHARE    JOBSIZE  PARTITION        QOS
              4       cpu physici+       1500       1000          0        500          0          0
              5       cpu biologi+      11500       1000      10000        500          0          0
```

The biologist's job has a priority of **11500** vs. the physicist's **1500**. The difference is entirely in the FAIRSHARE column: the biologist gets the full 10000 (our PriorityWeightFairshare), while the physicist gets 0 because physics has already used more than its share.

If both jobs are pending at the same time, the biologist's job will be scheduled first. This is fair-share in action.

---

## 6. Challenge: Weighted Fair-Share

Right now, physics and biology have equal shares (both `RawShares=1`). But what if the physics department has a bigger grant and should get 70% of the cluster?

**Your task:**

1. Give physics a share of 70 and biology a share of 30.
2. Submit 3 jobs as each user.
3. Use `sshare` and `sprio` to verify that physics gets more favorable scheduling even after using resources.

**Hints:**
- Use `sacctmgr modify account` to change shares.
- The share values are relative (70 and 30 give the same ratio as 7 and 3).

Try it yourself before looking at the solution below.

---

<details>
<summary><strong>Click to reveal the solution</strong></summary>

### Step 1: Set Shares

```bash
docker exec slurmctld sacctmgr -i modify account physics set FairShare=70
```

```
 Modified account...
  physics
```

```bash
docker exec slurmctld sacctmgr -i modify account biology set FairShare=30
```

```
 Modified account...
  biology
```

### Step 2: Verify the New Shares

```bash
docker exec slurmctld sshare -a
```

```
             Account       User  RawShares  NormShares    RawUsage  EffectvUsage  FairShare
-------------------- ---------- ---------- ----------- ----------- ------------- ----------
root                                          0.000000          40      1.000000   0.500000
 root                      root          1    1.000000           0      0.000000   0.500000
 biology                             30    0.300000           5      0.125000   0.750000
  biology              biologist          1    1.000000           5      1.000000   0.750000
 physics                             70    0.700000          35      0.875000   0.350000
  physics              physicist          1    1.000000          35      1.000000   0.350000
```

Physics now has `NormShares=0.700000` (70% of the cluster). Biology has `NormShares=0.300000` (30%). Even though physics has used more resources, their fair-share factor (0.350000) is higher than before because they "deserve" a larger portion.

### Step 3: Submit Competing Jobs

```bash
docker exec slurmctld su -s /bin/bash physicist -c "sbatch --wrap='sleep 5' --time=00:05:00 --job-name=phys_test"
docker exec slurmctld su -s /bin/bash biologist -c "sbatch --wrap='sleep 5' --time=00:05:00 --job-name=bio_test"
```

### Step 4: Check Priority

```bash
docker exec slurmctld sprio -l
```

The exact numbers will vary based on accumulated usage, but you should see that the gap between physics and biology priority has narrowed compared to when shares were equal. Physics is no longer at rock-bottom priority because the system acknowledges they are entitled to 70% of resources.

### Key Insight

Fair-share is a ratio: `allocated share / actual usage`. If physics has 70% share and has used 70% of resources, their fair-share factor is neutral. They only lose priority if they use **more** than 70%. Meanwhile, biology loses priority if they use more than their 30% share.

</details>

---

## 7. Usage Reporting

As an admin, you will regularly need to generate usage reports. Slurm includes `sreport` for this purpose.

### Cluster Utilization by Account

```bash
docker exec slurmctld sreport cluster AccountUtilizationByUser start=now-1hour
```

```
--------------------------------------------------------------------------------
Cluster/Account/User Utilization 2026-03-26T09:30:00 - 2026-03-26T10:29:59 (3600 secs)
Usage reported in CPU Minutes
--------------------------------------------------------------------------------
  Cluster         Account     Login     Proper Name  Used   Energy
--------- --------------- --------- --------------- ------ --------
    linux         physics                                1        0
    linux         physics physicist                      1        0
    linux         biology                                0        0
    linux         biology biologist                      0        0
```

### Cluster Utilization by User

```bash
docker exec slurmctld sreport cluster UserUtilizationByAccount start=now-1hour
```

```
--------------------------------------------------------------------------------
Cluster/User/Account Utilization 2026-03-26T09:30:00 - 2026-03-26T10:29:59 (3600 secs)
Usage reported in CPU Minutes
--------------------------------------------------------------------------------
  Cluster     Login     Proper Name         Account     Used   Energy
--------- --------- --------------- --------------- -------- --------
    linux physicist                         physics        1        0
    linux biologist                         biology        0        0
```

### Top Users

```bash
docker exec slurmctld sreport user TopUsage start=now-1hour
```

```
--------------------------------------------------------------------------------
Top 10 Users 2026-03-26T09:30:00 - 2026-03-26T10:29:59 (3600 secs)
Usage reported in CPU Minutes
--------------------------------------------------------------------------------
  Cluster     Login     Proper Name     Account     Used   Energy
--------- --------- --------------- ----------- -------- --------
    linux physicist                     physics        1        0
```

### Custom Format with sacct

For more detailed reporting, use `sacct` with custom format strings:

```bash
docker exec slurmctld sacct --allusers --format=User,Account,JobID,JobName,State,Elapsed,NCPUS,NodeList --starttime=now-1hour
```

```
     User    Account JobID      JobName      State    Elapsed   NCPUS   NodeList
--------- ---------- ---------- ---------- ---------- ---------- ------- ----------
physicist    physics 1               wrap  COMPLETED   00:00:10       1         c1
                     1.batch        batch  COMPLETED   00:00:10       1         c1
physicist    physics 2               wrap  COMPLETED   00:00:10       1         c2
                     2.batch        batch  COMPLETED   00:00:10       1         c2
physicist    physics 3               wrap  COMPLETED   00:00:10       1         c1
                     3.batch        batch  COMPLETED   00:00:10       1         c1
```

---

## 8. How Fair-Share Works Under the Hood

Now that you have seen fair-share in action, let's understand the math at a high level.

### The Core Idea

Fair-share answers a simple question: **"Is this user/group using more or less than they should be?"**

- Each account has a **share allocation** -- a fraction of the cluster they "deserve" (NormShares).
- The system tracks **actual usage** -- how many CPU-seconds they have consumed (EffectvUsage).
- The **fair-share factor** (0.0 to 1.0) is derived from comparing the two.

```
User using LESS than their share  -->  FairShare close to 1.0  -->  HIGH priority
User using EXACTLY their share    -->  FairShare around 0.5    -->  NEUTRAL priority
User using MORE than their share  -->  FairShare close to 0.0  -->  LOW priority
```

Since PriorityWeightFairshare is 10000 (the highest weight), the fair-share factor has the biggest impact on job priority.

### Usage Decay

Old usage does not count forever. The `PriorityDecayHalfLife=7-0` setting means usage decays with a 7-day half-life:

- Usage from today: counts at 100%
- Usage from 7 days ago: counts at 50%
- Usage from 14 days ago: counts at 25%
- Usage from 21 days ago: counts at 12.5%

This means a group that heavily used the cluster two weeks ago is nearly "forgiven" -- their fair-share recovers over time. Without decay, historical usage would accumulate forever and groups would be permanently penalized for past heavy usage.

### Why This Prevents Monopolization

Imagine physics has a 70% share but submits enough jobs to consume 90% of the cluster:

1. Physics uses 90%, but only deserves 70%. Their fair-share drops.
2. Biology uses 10%, but deserves 30%. Their fair-share rises.
3. New biology jobs get higher priority than new physics jobs.
4. Biology "catches up" until usage ratios match share ratios.
5. The system is self-balancing.

No admin intervention needed -- the scheduler continuously adjusts.

---

## 9. Quick Reference: sacctmgr Commands

Here are the accounting commands you will use most often:

| Task | Command |
|------|---------|
| List clusters | `sacctmgr show cluster` |
| List accounts | `sacctmgr show account` |
| List users | `sacctmgr show user` |
| Show associations (full tree) | `sacctmgr show association tree` |
| Create account | `sacctmgr -i add account NAME Description="..." Organization="..."` |
| Create user | `sacctmgr -i add user NAME Account=ACCT` |
| Change shares | `sacctmgr -i modify account NAME set FairShare=VALUE` |
| Remove user | `sacctmgr -i remove user NAME` |
| Remove account | `sacctmgr -i remove account NAME` |
| Show share/usage | `sshare -a` |
| Show priority breakdown | `sprio -l` |
| Usage report by account | `sreport cluster AccountUtilizationByUser start=START` |
| Usage report by user | `sreport cluster UserUtilizationByAccount start=START` |

---

## 10. Key Takeaways

1. **Slurm accounting is separate from Linux users.** You need to register users in both systems. `sacctmgr` manages the Slurm side; `useradd` manages the Linux side. On a real cluster, LDAP handles the Linux side.

2. **The accounting hierarchy is Cluster > Account > User.** Accounts represent organizational units (departments, research groups, projects). Users are associated with accounts. This structure determines who can submit jobs and how fair-share is calculated.

3. **Fair-share is the dominant priority factor.** With PriorityWeightFairshare=10000 (the highest weight), groups that have used less than their allocated share get significantly higher priority. The system is self-correcting.

4. **Usage decays over time.** PriorityDecayHalfLife ensures that old usage fades away, so groups are not permanently penalized for past heavy use. This encourages burst usage when needed.

5. **sreport is your reporting tool.** Use it to generate utilization reports for management, funding agencies, or your own capacity planning.

6. **Multifactor priority must be explicitly enabled.** The default `priority/basic` is just FIFO. For any meaningful fairness, you need `priority/multifactor` with appropriate weights.

7. **sshare and sprio are your debugging tools.** When a user asks "why is my job waiting?", `sprio -l` shows the exact priority breakdown, and `sshare -a` shows whether their group has exceeded its fair-share allocation.

---

**Note:** Changes made inside running containers (the priority configuration, accounts, and users) are **partially persistent**. The accounting data (accounts, users, shares) is stored in MariaDB and survives `make down` / `make up` (because the `var_lib_mysql` volume is preserved). However, the slurm.conf changes (PriorityType, weights) are lost on `make clean` because the config volume is destroyed. To make slurm.conf changes permanent, edit `config/25.11/slurm.conf` in the repository and rebuild.

---

**Next steps:** In the next lesson, you will learn how to access the cluster programmatically through the REST API, use JWT tokens in practice, and optionally set up Elasticsearch monitoring for job completion data.
