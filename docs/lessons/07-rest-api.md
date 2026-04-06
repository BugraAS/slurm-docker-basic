# Lesson 7: REST API and Monitoring

**Goal:** Understand programmatic cluster access through the Slurm REST API, JWT authentication, and optionally set up Elasticsearch/Kibana for job completion monitoring.

**Estimated time:** 45-60 minutes

**Prerequisites:** Complete [Lessons 1-6](01-daemons.md). Your cluster should be running with 2 CPU workers (`make status` shows `c1,c2` in `idle` state). You need `curl` and `jq` installed on your host machine.

---

## 1. Why the REST API Matters

As a TRUBA user, you interacted with Slurm exclusively through CLI commands: `sbatch`, `squeue`, `scancel`. These commands produce plain text output designed for humans reading a terminal.

As an admin, you will quickly run into situations where the CLI is not enough:

- **Dashboards**: A web page showing real-time cluster status. You need structured data, not text to parse.
- **CI/CD pipelines**: Automated systems that submit jobs and check results. Text parsing is fragile.
- **Custom scripts**: Python or Bash automation that needs to query job state, submit jobs, or pull usage data.
- **Remote access**: Users or systems that need cluster access without SSH.

The Slurm REST API (`slurmrestd`) provides all of this. It speaks HTTP, returns JSON, and authenticates with JWT tokens -- no SSH keys, no shell access, no text parsing.

### What is slurmrestd?

In our cluster, `slurmrestd` is a separate container that:

1. Listens on **port 6820** (mapped to the host, so you can reach it from your machine)
2. Also listens on a **Unix socket** (for container-internal access)
3. Accepts **JWT tokens** for authentication (not MUNGE -- MUNGE only works inside the cluster)
4. Translates HTTP requests into Slurm operations and returns JSON responses

You can see it running:

```bash
docker compose ps slurmrestd
```

```
NAME         IMAGE                              COMMAND         ...  STATUS                    PORTS
slurmrestd   slurm-docker-cluster:25.11.2       "docker-entry..."  ...  Up 5 minutes (healthy)   0.0.0.0:6820->6820/tcp
```

The `PORTS` column shows `0.0.0.0:6820->6820/tcp` -- this means port 6820 on your host machine is forwarded to the container. You will use `http://localhost:6820` for all API calls.

---

## 2. JWT Authentication

### How JWT Works in Slurm

JWT (JSON Web Token) is a stateless authentication mechanism. Here is the flow:

```
1. Admin generates a token on slurmctld (signed with jwt_hs256.key)
2. Client sends the token in HTTP headers with every request
3. slurmrestd verifies the token signature
4. If valid, the request is processed as the user specified in the header
```

The key file (`/etc/slurm/jwt_hs256.key`) is shared between slurmdbd, slurmctld, and slurmrestd via the `etc_slurm` Docker volume. It was auto-generated when the cluster first started.

### Generate a Token

```bash
docker exec slurmctld scontrol token lifespan=3600
```

```
SLURM_JWT=eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJleHAiOjE3NDMwMTAwMDAsImlhdCI6MTc0MzAwNjQwMCwic3VuIjoicm9vdCJ9.abc123...
```

This generates a token valid for 3600 seconds (1 hour) for the current user (`root`). The token is a long string of characters -- the entire line after `SLURM_JWT=` is the token.

Store it in a shell variable for convenience:

```bash
TOKEN=$(docker exec slurmctld scontrol token lifespan=3600 | cut -d= -f2)
```

Verify it was captured:

```bash
echo $TOKEN
```

```
eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJleHAiOjE3NDMwMTAwMDAsImlhdCI6MTc0MzAwNjQwMCwic3VuIjoicm9vdCJ9.abc123...
```

### Important Notes About JWT Tokens

- **Tokens are user-specific.** The token above is for `root`. To act as another user, you must generate a token as that user or use the `X-SLURM-USER-NAME` header.
- **Tokens expire.** The `lifespan=3600` parameter means this token is useless after 1 hour. Generate a new one.
- **The signing key is critical.** Anyone with access to `jwt_hs256.key` can forge tokens for any user. Protect it like a private SSH key.

---

## 3. Discover the API Version

This is the most important step and the one that trips up most people.

The Slurm REST API uses versioned URL paths like `/slurm/v0.0.44/jobs`. The version number **changes between Slurm releases**. If you hardcode a version and later upgrade Slurm, your scripts will break with 404 errors.

**Always discover the version dynamically.** Here is how:

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/openapi | jq '.paths | keys[0:5]'
```

```json
[
  "/slurm/v0.0.44/diag",
  "/slurm/v0.0.44/job/submit",
  "/slurm/v0.0.44/job/{job_id}",
  "/slurm/v0.0.44/jobs",
  "/slurm/v0.0.44/licenses"
]
```

The version is `v0.0.44` in this example. Extract it cleanly:

```bash
API_VERSION=$(curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/openapi | jq -r '.paths | keys[0]' | grep -oP 'v[0-9.]+')
echo $API_VERSION
```

```
v0.0.44
```

Save this -- you will use `$API_VERSION` in every API call below. If you are running a different Slurm version (e.g., 25.05.x), you may see a different version string like `v0.0.42`. That is normal.

For the rest of this lesson, all examples use `v0.0.44`. **Replace this with your discovered version if it differs.**

---

## 4. Querying the Cluster

Every API call follows the same pattern:

```bash
curl -s \
  -H "X-SLURM-USER-NAME: root" \
  -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/ENDPOINT | jq 'FILTER'
```

The two headers are always required:
- `X-SLURM-USER-NAME`: the Slurm user you are authenticating as
- `X-SLURM-USER-TOKEN`: the JWT token

### Cluster Diagnostics

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/diag | jq '{
    server_thread_count: .statistics.server_thread_count,
    jobs_submitted: .statistics.jobs_submitted,
    jobs_started: .statistics.jobs_started,
    jobs_completed: .statistics.jobs_completed,
    agent_count: .statistics.agent_count
  }'
```

```json
{
  "server_thread_count": 3,
  "jobs_submitted": 8,
  "jobs_started": 8,
  "jobs_completed": 8,
  "agent_count": 0
}
```

This is the same data as `sdiag` on the command line, but in structured JSON that is trivial to parse in any programming language.

### List Nodes

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/nodes | jq '.nodes[] | {
    name: .name,
    state: .state,
    cpus: .cpus,
    real_memory: .real_memory,
    partitions: .partitions
  }'
```

```json
{
  "name": "c1",
  "state": ["idle"],
  "cpus": 2,
  "real_memory": 1000,
  "partitions": ["cpu"]
}
{
  "name": "c2",
  "state": ["idle"],
  "cpus": 2,
  "real_memory": 1000,
  "partitions": ["cpu"]
}
```

### List Partitions

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/partitions | jq '.partitions[] | {
    name: .name,
    state: .state,
    total_cpus: .total_cpus,
    total_nodes: .total_nodes,
    default: .is_default
  }'
```

```json
{
  "name": "cpu",
  "state": "UP",
  "total_cpus": 4,
  "total_nodes": 2,
  "default": true
}
{
  "name": "gpu",
  "state": "UP",
  "total_cpus": 0,
  "total_nodes": 0,
  "default": false
}
```

### List Jobs

First, submit a job so there is something to see:

```bash
docker exec slurmctld sbatch --wrap="sleep 30" --time=00:05:00 --job-name=api_test
```

```
Submitted batch job 1
```

Now query the API:

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/jobs | jq '.jobs[] | {
    job_id: .job_id,
    name: .name,
    job_state: .job_state,
    partition: .partition,
    user_name: .user_name,
    node_count: .node_count,
    nodes: .nodes
  }'
```

```json
{
  "job_id": 1,
  "name": "api_test",
  "job_state": ["RUNNING"],
  "partition": "cpu",
  "user_name": "root",
  "node_count": 1,
  "nodes": "c1"
}
```

### Query a Specific Job

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/job/1 | jq '.jobs[0] | {
    job_id: .job_id,
    name: .name,
    job_state: .job_state,
    start_time: .start_time,
    submit_time: .submit_time,
    partition: .partition,
    nodes: .nodes,
    exit_code: .exit_code
  }'
```

```json
{
  "job_id": 1,
  "name": "api_test",
  "job_state": ["RUNNING"],
  "start_time": 1743006400,
  "submit_time": 1743006399,
  "partition": "cpu",
  "nodes": "c1",
  "exit_code": {
    "status": ["SUCCESS"],
    "return_code": 0
  }
}
```

Note that timestamps are Unix epoch (seconds since 1970). Convert them with: `date -d @1743006400`.

---

## 5. Submit a Job via the API

The REST API can also submit jobs. This is a POST request with a JSON body:

```bash
curl -s -X POST \
  -H "X-SLURM-USER-NAME: root" \
  -H "X-SLURM-USER-TOKEN: $TOKEN" \
  -H "Content-Type: application/json" \
  http://localhost:6820/slurm/$API_VERSION/job/submit \
  -d '{
    "job": {
      "name": "rest_api_job",
      "partition": "cpu",
      "time_limit": {
        "number": 5,
        "set": true
      },
      "current_working_directory": "/data",
      "environment": ["PATH=/bin:/usr/bin"],
      "script": "#!/bin/bash\necho \"Hello from the REST API\"\nhostname\ndate"
    }
  }' | jq '.'
```

```json
{
  "result": {
    "job_id": 2,
    "step_id": "batch",
    "error_code": 0,
    "error": "No error",
    "job_submit_user_msg": ""
  }
}
```

The job was submitted with ID 2. Verify it ran:

```bash
curl -s -H "X-SLURM-USER-NAME: root" -H "X-SLURM-USER-TOKEN: $TOKEN" \
  http://localhost:6820/slurm/$API_VERSION/job/2 | jq '.jobs[0] | {
    job_id: .job_id,
    name: .name,
    job_state: .job_state,
    nodes: .nodes
  }'
```

```json
{
  "job_id": 2,
  "name": "rest_api_job",
  "job_state": ["COMPLETED"],
  "nodes": "c1"
}
```

Check the output:

```bash
docker exec slurmctld cat /data/slurm-2.out
```

```
Hello from the REST API
c1
Wed Mar 26 10:45:00 UTC 2026
```

---

## 6. REST API vs. CLI Comparison

Here is when to use each approach:

| Aspect | CLI (`sbatch`/`squeue`/`sacct`) | REST API (`slurmrestd`) |
|--------|--------------------------------|------------------------|
| **Output** | Plain text, column-aligned for humans | Structured JSON, trivial to parse |
| **Auth** | MUNGE (requires cluster membership) or SSH keys | JWT tokens (stateless, no shell needed) |
| **Access** | Need a shell on the controller node | HTTP from anywhere that can reach port 6820 |
| **Automation** | Fragile text parsing (`awk`, `grep`, `cut`) | Robust JSON parsing (`jq`, Python `json`) |
| **Interactive** | Great for admin sessions | Awkward (long curl commands) |
| **Dashboards** | Cannot feed directly to web UIs | Perfect for Grafana, custom web apps |
| **CI/CD** | Works but requires SSH setup | Clean HTTP calls, easy in any pipeline |
| **Discovery** | Command flags are stable across versions | API version path changes between releases |
| **Overhead** | Minimal (direct daemon call) | HTTP + JSON serialization (slightly more) |

**Rule of thumb**: Use the CLI for interactive admin work. Use the API for anything automated, remote, or that feeds data to another system.

---

## 7. Optional: Elasticsearch and Kibana Monitoring

Slurm can send job completion records to Elasticsearch, giving you a searchable, visualizable database of every job that has ever run. Kibana provides a web UI for exploring this data.

This section is optional and requires extra RAM (~512 MB for Elasticsearch).

### Step 1: Enable Monitoring

Edit your `.env` file in the repository root. Uncomment the Elasticsearch line:

```bash
# In the repository root (not inside a container)
sed -i 's/^#ELASTICSEARCH_HOST=/ELASTICSEARCH_HOST=/' .env
```

Verify:

```bash
grep ELASTICSEARCH_HOST .env
```

```
ELASTICSEARCH_HOST=http://elasticsearch:9200
```

### Step 2: Start the Monitoring Containers

```bash
make up
```

The Makefile auto-detects that `ELASTICSEARCH_HOST` is set and adds `--profile monitoring` automatically. You do not need to specify it manually.

Wait for Elasticsearch to become healthy (this can take 30-60 seconds):

```bash
docker compose ps
```

```
NAME              IMAGE                                             ...  STATUS                    PORTS
elasticsearch     docker.elastic.co/elasticsearch/elasticsearch:9.3.0  ...  Up 45 seconds (healthy)
kibana            docker.elastic.co/kibana/kibana:9.3.0               ...  Up 30 seconds (healthy)   0.0.0.0:5601->5601/tcp
mysql             mariadb:12                                          ...  Up 5 minutes (healthy)
slurm-cpu-worker-1  slurm-docker-cluster:25.11.2                     ...  Up 5 minutes (healthy)
slurm-cpu-worker-2  slurm-docker-cluster:25.11.2                     ...  Up 5 minutes (healthy)
slurmctld         slurm-docker-cluster:25.11.2                        ...  Up 5 minutes (healthy)
slurmdbd          slurm-docker-cluster:25.11.2                        ...  Up 5 minutes (healthy)
slurmrestd        slurm-docker-cluster:25.11.2                        ...  Up 5 minutes (healthy)   0.0.0.0:6820->6820/tcp
```

Two new containers: `elasticsearch` and `kibana`.

### Step 3: Verify Elasticsearch is Working

**Important gotcha:** Elasticsearch port 9200 is NOT mapped to the host. You cannot reach it from your machine with `curl http://localhost:9200`. You must query it from inside a container:

```bash
docker exec slurmctld curl -s http://elasticsearch:9200
```

```json
{
  "name" : "elasticsearch",
  "cluster_name" : "docker-cluster",
  "cluster_uuid" : "abc123...",
  "version" : {
    "number" : "9.3.0",
    ...
  },
  "tagline" : "You Know, for Search"
}
```

### Step 4: Verify slurmctld is Configured for Elasticsearch

When `ELASTICSEARCH_HOST` is set, the `docker-entrypoint.sh` script automatically reconfigures slurmctld to use Elasticsearch for job completion logging:

```bash
docker exec slurmctld scontrol show config | grep JobComp
```

```
JobCompLoc             = http://elasticsearch:9200/slurm/_doc
JobCompType            = jobcomp/elasticsearch
```

This means every completed job will be indexed into Elasticsearch under the `slurm` index.

### Step 5: Submit Jobs and Check Elasticsearch

Submit a few test jobs:

```bash
docker exec slurmctld sbatch --wrap="echo 'Job for Elasticsearch 1'" --time=00:01:00
docker exec slurmctld sbatch --wrap="echo 'Job for Elasticsearch 2'" --time=00:01:00
docker exec slurmctld sbatch --wrap="echo 'Job for Elasticsearch 3'" --time=00:01:00
```

Wait for them to complete (~5 seconds), then query the Elasticsearch index:

```bash
docker exec slurmctld curl -s 'http://elasticsearch:9200/slurm/_search?pretty' | head -40
```

```json
{
  "took" : 5,
  "timed_out" : false,
  "_shards" : {
    "total" : 1,
    "successful" : 1,
    "skipped" : 0,
    "failed" : 0
  },
  "hits" : {
    "total" : {
      "value" : 3,
      "relation" : "eq"
    },
    "hits" : [
      {
        "_index" : "slurm",
        "_id" : "1",
        "_score" : 1.0,
        "_source" : {
          "jobid" : 1,
          "partition" : "cpu",
          "jobname" : "wrap",
          "uid" : 0,
          "state" : "COMPLETED",
          "nodes" : "c1",
          "@start" : "2026-03-26T10:50:00",
          "@end" : "2026-03-26T10:50:01",
          "elapsed" : 1,
          "exitcode" : 0
        }
      },
      ...
    ]
  }
}
```

Every completed job is now searchable in Elasticsearch. You can filter by state, user, partition, time range, or any field.

### Step 6: Access Kibana

Open your browser and navigate to:

```
http://localhost:5601
```

Kibana provides a web interface for:
- Creating visualizations (job count over time, CPU usage by partition, etc.)
- Searching job records with full-text queries
- Building dashboards for cluster monitoring

On first access, you may need to create a "data view" pointing to the `slurm` index pattern. Go to Management > Data Views > Create data view and enter `slurm` as the index pattern.

### Step 7: Useful Elasticsearch Queries

Count jobs by state:

```bash
docker exec slurmctld curl -s 'http://elasticsearch:9200/slurm/_search?pretty' \
  -H 'Content-Type: application/json' \
  -d '{"size": 0, "aggs": {"by_state": {"terms": {"field": "state.keyword"}}}}'
```

```json
{
  ...
  "aggregations" : {
    "by_state" : {
      "buckets" : [
        { "key" : "COMPLETED", "doc_count" : 3 }
      ]
    }
  }
}
```

Find failed jobs:

```bash
docker exec slurmctld curl -s 'http://elasticsearch:9200/slurm/_search?pretty' \
  -H 'Content-Type: application/json' \
  -d '{"query": {"term": {"state.keyword": "FAILED"}}}'
```

---

## 8. Challenge: REST API Automation Script

Write a Bash script that does the following:

1. Generates a JWT token
2. Discovers the API version automatically
3. Submits a job via the REST API
4. Polls until the job completes (checking every 2 seconds)
5. Prints the final job state, exit code, and runtime

This is exactly the kind of automation that the REST API was designed for. No SSH, no text parsing, just clean HTTP + JSON.

Try it yourself before looking at the solution below.

---

<details>
<summary><strong>Click to reveal the solution</strong></summary>

Create a file called `api_job_runner.sh` anywhere on your host machine:

```bash
#!/bin/bash
# api_job_runner.sh -- Submit and monitor a Slurm job via the REST API
set -euo pipefail

API_HOST="http://localhost:6820"

echo "=== Step 1: Generate JWT token ==="
TOKEN=$(docker exec slurmctld scontrol token lifespan=3600 | cut -d= -f2)
echo "Token generated (first 20 chars): ${TOKEN:0:20}..."

echo ""
echo "=== Step 2: Discover API version ==="
API_VERSION=$(curl -s \
  -H "X-SLURM-USER-NAME: root" \
  -H "X-SLURM-USER-TOKEN: $TOKEN" \
  "$API_HOST/openapi" | jq -r '.paths | keys[0]' | grep -oP 'v[0-9.]+')
echo "API version: $API_VERSION"

echo ""
echo "=== Step 3: Submit job ==="
SUBMIT_RESPONSE=$(curl -s -X POST \
  -H "X-SLURM-USER-NAME: root" \
  -H "X-SLURM-USER-TOKEN: $TOKEN" \
  -H "Content-Type: application/json" \
  "$API_HOST/slurm/$API_VERSION/job/submit" \
  -d '{
    "job": {
      "name": "api_automated_job",
      "partition": "cpu",
      "time_limit": {"number": 5, "set": true},
      "current_working_directory": "/data",
      "environment": ["PATH=/bin:/usr/bin"],
      "script": "#!/bin/bash\necho \"Automated job started at: $(date)\"\nsleep 10\necho \"Automated job finished at: $(date)\""
    }
  }')

JOB_ID=$(echo "$SUBMIT_RESPONSE" | jq -r '.result.job_id')
SUBMIT_ERROR=$(echo "$SUBMIT_RESPONSE" | jq -r '.result.error')
echo "Job ID: $JOB_ID"
echo "Submit status: $SUBMIT_ERROR"

if [ "$JOB_ID" = "null" ] || [ -z "$JOB_ID" ]; then
  echo "ERROR: Job submission failed"
  echo "$SUBMIT_RESPONSE" | jq '.'
  exit 1
fi

echo ""
echo "=== Step 4: Poll until completion ==="
while true; do
  JOB_DATA=$(curl -s \
    -H "X-SLURM-USER-NAME: root" \
    -H "X-SLURM-USER-TOKEN: $TOKEN" \
    "$API_HOST/slurm/$API_VERSION/job/$JOB_ID" | jq '.jobs[0]')

  STATE=$(echo "$JOB_DATA" | jq -r '.job_state[0]')
  echo "  Job $JOB_ID state: $STATE"

  # Check for terminal states
  case "$STATE" in
    COMPLETED|FAILED|CANCELLED|TIMEOUT|NODE_FAIL|OUT_OF_MEMORY)
      break
      ;;
  esac

  sleep 2
done

echo ""
echo "=== Step 5: Final results ==="
EXIT_CODE=$(echo "$JOB_DATA" | jq -r '.exit_code.return_code')
START_TIME=$(echo "$JOB_DATA" | jq -r '.start_time')
END_TIME=$(echo "$JOB_DATA" | jq -r '.end_time')
NODES=$(echo "$JOB_DATA" | jq -r '.nodes')

# Calculate runtime from Unix timestamps
if [ "$START_TIME" != "null" ] && [ "$END_TIME" != "null" ] && [ "$START_TIME" != "0" ] && [ "$END_TIME" != "0" ]; then
  RUNTIME=$((END_TIME - START_TIME))
else
  RUNTIME="unknown"
fi

echo "Job ID:     $JOB_ID"
echo "State:      $STATE"
echo "Exit code:  $EXIT_CODE"
echo "Node:       $NODES"
echo "Runtime:    ${RUNTIME}s"

echo ""
echo "=== Job output ==="
docker exec slurmctld cat "/data/slurm-${JOB_ID}.out" 2>/dev/null || echo "(output file not found)"
```

Make it executable and run it:

```bash
chmod +x api_job_runner.sh
./api_job_runner.sh
```

Expected output:

```
=== Step 1: Generate JWT token ===
Token generated (first 20 chars): eyJhbGciOiJIUzI1NiIs...

=== Step 2: Discover API version ===
API version: v0.0.44

=== Step 3: Submit job ===
Job ID: 3
Submit status: No error

=== Step 4: Poll until completion ===
  Job 3 state: PENDING
  Job 3 state: RUNNING
  Job 3 state: RUNNING
  Job 3 state: RUNNING
  Job 3 state: RUNNING
  Job 3 state: RUNNING
  Job 3 state: COMPLETED

=== Step 5: Final results ===
Job ID:     3
State:      COMPLETED
Exit code:  0
Node:       c1
Runtime:    10s

=== Job output ===
Automated job started at: Wed Mar 26 10:55:00 UTC 2026
Automated job finished at: Wed Mar 26 10:55:10 UTC 2026
```

This script demonstrates the core pattern for REST API automation: generate token, discover version, submit, poll, report. You can adapt this for CI/CD pipelines, monitoring scripts, or integration with other systems.

</details>

---

## 9. Quick Reference: REST API Endpoints

Here are the most useful endpoints. All require the `X-SLURM-USER-NAME` and `X-SLURM-USER-TOKEN` headers.

| Endpoint | Method | Description |
|----------|--------|-------------|
| `/openapi` | GET | API schema and version discovery |
| `/slurm/{version}/diag` | GET | Cluster diagnostics (scheduler stats, thread counts) |
| `/slurm/{version}/nodes` | GET | List all nodes with state, CPUs, memory |
| `/slurm/{version}/node/{name}` | GET | Details for a specific node |
| `/slurm/{version}/partitions` | GET | List all partitions |
| `/slurm/{version}/jobs` | GET | List all jobs (pending, running, recently completed) |
| `/slurm/{version}/job/{id}` | GET | Details for a specific job |
| `/slurm/{version}/job/submit` | POST | Submit a new job |
| `/slurm/{version}/job/{id}` | DELETE | Cancel a job |
| `/slurm/{version}/licenses` | GET | List configured licenses |
| `/slurm/{version}/reservations` | GET | List reservations |

---

## 10. Key Takeaways

1. **The REST API gives you structured JSON output.** No more parsing `squeue` text with `awk` and `cut`. Every field is a named JSON key, making automation robust and maintainable.

2. **Always discover the API version dynamically.** Query `/openapi` and extract the version prefix. Never hardcode `v0.0.44` in production scripts -- it will break on the next Slurm upgrade.

3. **JWT tokens are stateless and short-lived.** Generate them with `scontrol token`, set a reasonable lifespan, and rotate them. The signing key (`jwt_hs256.key`) is the master secret -- protect it.

4. **slurmrestd is a separate daemon with its own container.** It does not replace slurmctld; it translates HTTP requests into Slurm operations. If slurmrestd goes down, the CLI still works. If slurmctld goes down, both the CLI and API are broken.

5. **Elasticsearch monitoring is opt-in.** Set `ELASTICSEARCH_HOST` in `.env` and `make up` handles the rest. It gives you a searchable, aggregatable record of every completed job -- invaluable for usage analysis and debugging.

6. **Elasticsearch port 9200 is internal only.** You must query it from inside a container (`docker exec slurmctld curl http://elasticsearch:9200/...`). Kibana port 5601 IS mapped to the host.

7. **Use the CLI for interactive work, the API for automation.** They complement each other. An admin SSH-ing into the controller uses `squeue` and `scontrol`. A dashboard, a CI pipeline, or a custom web portal uses the REST API.

---

**Note:** Changes made inside running containers (submitted jobs, generated tokens) do not persist across `make clean`. Elasticsearch data persists in the `elasticsearch_data` volume across `make down` / `make up`, but is destroyed by `make clean`. The `.env` configuration (ELASTICSEARCH_HOST) is a host file and always persists.

---

**Congratulations!** You have now completed the core Slurm admin lesson sequence. You understand daemons, configuration, resources, scheduling, accounting, and programmatic access. From here, you are equipped to manage a real Slurm cluster -- start by experimenting with QOS policies, resource limits, and custom Lua plugins in this Docker environment before applying changes to a production system.
