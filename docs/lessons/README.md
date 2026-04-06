# Slurm Administration: Interactive Lessons

Seven self-contained lessons for learning Slurm cluster administration using this Docker-based cluster. Designed for users who have experience with `sbatch` and `squeue` (e.g., from TRUBA or another HPC cluster) and want to understand the admin side.

No AI assistant needed -- follow along like a textbook. Every command is given explicitly.

---

## Prerequisites

Before starting Lesson 1, you need:

- **Docker** and **Docker Compose** (v2) installed
- **docker-buildx** plugin installed (provides the `TARGETARCH` build arg required by the Dockerfile)
  - Arch Linux: `pacman -S docker-buildx`
  - Ubuntu/Debian: `apt install docker-buildx-plugin`
  - macOS: included with Docker Desktop
- This repository cloned
- `.env` created from `.env.example`

## Quick Start

```bash
cp .env.example .env
make build    # builds the Slurm Docker image (~10-15 minutes first time)
make up       # starts the cluster (slurmctld, slurmdbd, mysql, 2 CPU workers)
make status   # verify everything is running
```

You should see two CPU worker nodes (`c1`, `c2`) in `idle` state. If nodes do not appear immediately, wait 15-20 seconds and run `make status` again -- dynamic node registration takes a moment.

---

## Lessons

| # | Lesson | Time | Focus |
|---|--------|------|-------|
| 1 | [Build, Boot, and Observe the Daemons](01-daemons.md) | 30-45 min | Understand what slurmctld, slurmd, slurmdbd do and how they start |
| 2 | [Authentication — MUNGE and JWT](02-authentication.md) | 45-60 min | How daemons prove identity, HMAC cryptography, shared keys, hands-on exercises |
| 3 | [Configuration Deep Dive](03-configuration.md) | 45-60 min | Read and modify slurm.conf, understand key directives |
| 4 | [Resource Management and Node Lifecycle](04-resources.md) | 30-45 min | Manage node states, drain/resume, scale workers |
| 5 | [Job Scheduling Internals](05-scheduling.md) | 45-60 min | How backfill works, partition configuration, job priorities |
| 6 | [Accounting and Fair-Share](06-accounting.md) | 45-60 min | Create accounts/users, configure fair-share, generate reports |
| 7 | [REST API and Monitoring](07-rest-api.md) | 45-60 min | JWT tokens in practice, curl the API, optional Elasticsearch setup |
| 8 | [Troubleshooting and Admin Scenarios](08-troubleshooting.md) | 45-60 min | Diagnose drained nodes, stuck jobs, user errors, maintenance windows |

**Total estimated time:** 6-8 hours

Lessons are **sequential** -- each builds on concepts and cluster state from the previous one. Start from Lesson 1.

---

## Cleanup

When you are finished with all lessons (or want to start fresh):

```bash
make clean    # stops all containers and removes volumes
```

To restart the cluster later:

```bash
make build    # only needed if you changed the Dockerfile or Slurm version
make up
```
