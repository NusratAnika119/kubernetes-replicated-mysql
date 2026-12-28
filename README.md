# Replicated MySQL on Kubernetes, with a task app, monitoring, logging and backups

A complete, self-healing database platform that runs on one laptop and is built from zero with **one command**.

- **3-pod MySQL 8.4 StatefulSet** with GTID replication: one primary for writes, two read-only replicas.
- **FastAPI task app** that writes to the primary and reads from the replicas.
- **Monitoring** with Prometheus and Grafana, plus a dashboard stored as code.
- **Central logging** with Loki and Grafana Alloy.
- **Backups** with Velero and a nightly `mysqldump` to in-cluster S3 storage.
- **Tested**: the whole stack was rebuilt from zero three times and survived pod deletes, a node drain, scaling and the loss of the whole namespace.

> Inspired by ACIT4430 Project 2 (Alternative 4, replicated stateful application) at OsloMet, rebuilt from scratch as a personal project. This is not the course submission.

```bash
make up      # about 7.5 minutes from nothing to a fully working, tested stack
```

---

## Contents

1. [Architecture](#architecture)
2. [Quick start](#quick-start)
3. [What was tested and what happened](#what-was-tested-and-what-happened)
4. [Monitoring and logging](#monitoring-and-logging)
5. [Backup and disaster recovery](#backup-and-disaster-recovery)
6. [Automation](#automation)
7. [Troubleshooting stories](#troubleshooting-stories)
8. [Workflow guide for a junior engineer](#workflow-guide-for-a-junior-engineer)
9. [Known limits and next steps](#known-limits-and-next-steps)
10. [Repository layout](#repository-layout)

---

## Architecture

```mermaid
flowchart LR
    user([Browser]) -->|port-forward :8080| svc[Service taskapp]

    subgraph ns_app[namespace: taskapp]
        svc --> app1[taskapp pod 1]
        svc --> app2[taskapp pod 2]
        app1 & app2 -->|writes| m0[(mysql-0<br/>primary)]
        app1 & app2 -->|reads| read[Service mysql-read]
        read --> m1[(mysql-1<br/>replica)]
        read --> m2[(mysql-2<br/>replica)]
        m0 -. GTID replication .-> m1
        m0 -. GTID replication .-> m2
        cron[CronJob mysql-backup<br/>02:00 nightly] -->|mysqldump| read
    end

    subgraph ns_mon[namespace: monitoring]
        prom[Prometheus] --> graf[Grafana]
    end

    subgraph ns_log[namespace: logging]
        alloy[Grafana Alloy] --> loki[Loki]
    end

    subgraph ns_bak[namespace: backup / velero]
        s3[(SeaweedFS S3<br/>buckets: velero, mysql-backups)]
        velero[Velero<br/>daily 02:30]
    end

    prom -->|scrapes mysqld-exporter sidecars| m0 & m1 & m2
    alloy -->|reads pod logs| ns_app
    loki --> graf
    cron -->|upload .sql.gz| s3
    velero -->|namespace objects| s3
```

**Cluster:** [kind](https://kind.sigs.k8s.io/) with 1 control plane and 3 workers (Kubernetes v1.37). Each MySQL pod runs on its own worker because of `podAntiAffinity`.

**Each MySQL pod runs three containers:**

| Container | Job |
|---|---|
| `mysql` | MySQL 8.4. The init container writes a unique `server-id` and picks `primary.cnf` (binary log + GTID) or `replica.cnf` (`read_only`). |
| `replication` | A sidecar. On the primary it creates the app database and users, so the replicas receive them through replication. On replicas it runs `CHANGE REPLICATION SOURCE` on every start, with fast retries. |
| `mysqld-exporter` | Exposes MySQL metrics to Prometheus with a read-only `exporter` user. |

**Kubernetes objects used:** Namespaces, StatefulSet with PersistentVolumeClaims (dynamic provisioning), Deployment, headless and normal Services, ConfigMaps, Secrets, PodDisruptionBudgets, CronJob, Job, readiness/liveness probes, `preStop` hooks, resource requests and limits, PodMonitor.

---

## Quick start

### Requirements

macOS or Linux with Docker. Tested on an Apple Silicon Mac (16 GB RAM, Docker Desktop given 4 CPUs and 8 GB).

```bash
brew install kind kubectl helm velero
```

### Build everything

```bash
git clone https://github.com/NusratAnika119/kubernetes-replicated-mysql.git
cd kubernetes-replicated-mysql
make up
```

On the first run, `make up` creates a `.env` file with new random passwords. `.env` is in `.gitignore` and never leaves your machine. See `.env.example` for the keys.

### Open it

```bash
kubectl port-forward -n taskapp svc/taskapp 8080:80                       # http://localhost:8080
kubectl port-forward -n monitoring svc/monitoring-grafana 3000:80        # http://localhost:3000  (admin / GRAFANA_ADMIN_PASSWORD in .env)
```

### Other commands

| Command | What it does |
|---|---|
| `make up` | Build everything, or update what is already there (safe to run again) |
| `make test` | Run the 10-check smoke test |
| `make down` | Delete the whole cluster (`.env` is kept) |
| `make rebuild` | `down`, then `up`, timed |

---

## What was tested and what happened

A traffic pod sent one read and one write per second during every test, and logged each response code with a timestamp (`results/traffic-log.txt`).

| Test | What I did | Result |
|---|---|---|
| App pod loss | Deleted one app pod | **0 failed requests**; new pod ready in 1 s |
| Replica loss | Deleted replica `mysql-2` | Back in **16 s** with the same name and disk; caught up on missed writes by itself (GTID) |
| Primary loss (first try) | Deleted primary `mysql-0` | Writes failed for 11 s, then **reads also failed for 38 s**. A bug, see [story 2](#2-a-cascading-failure-reads-died-with-the-primary) |
| Primary loss (after fixes) | Deleted `mysql-0` again | **0 failed reads**; writes returned a clear `503` for **28 s** (down from 48 s) |
| Rolling update | App image 0.1 → 0.2 | 1 failed request, then **0** after adding a `preStop` hook |
| Scaling | StatefulSet 3 → 4 → 3 | `mysql-3` copied all data and replicated; **0 failed requests**; its PVC kept by design |
| Node drain | `kubectl drain` on a worker | App pod moved in 6 s; the MySQL pod waited, because local disks are tied to a node (see [limits](#known-limits-and-next-steps)) |
| Disaster | Deleted the whole `taskapp` namespace | Fully recovered in **about 2–3 minutes**, no data lost, see [below](#disaster-test) |

---

## Monitoring and logging

![Grafana dashboard](results/grafana-dashboard.png)

- **kube-prometheus-stack** (Helm) with settings in `monitoring/kube-prometheus-stack-values.yaml`.
- **mysqld-exporter** sidecar in every MySQL pod, found by a `PodMonitor`.
- **Own dashboard "Task app · replicated MySQL"**, stored as code in a ConfigMap that Grafana loads by itself: pods up, replicas replicating, worst replication lag, app pods ready, lag per replica, queries per second, CPU, memory, restarts and a live log panel.
- **Loki** (single binary, 72 h retention) with **Grafana Alloy** collecting pod logs through the Kubernetes API. I used Alloy because Promtail is retired.

The log panel paid for itself: it showed why replicas reconnected slowly after a primary restart ([story 4](#4-found-with-loki-replicas-waited-60-seconds-to-reconnect)).

![Loki shows the reconnect fix](results/loki-reconnect.png)

---

## Backup and disaster recovery

There are two layers, because they protect against different things:

| Layer | What it saves | When | Kept |
|---|---|---|---|
| `mysqldump` CronJob | The data (consistent dump from a replica, `--single-transaction`, gzip) | 02:00 nightly | Last 7 dumps |
| Velero schedule | The Kubernetes objects in `taskapp` (Deployments, Services, ConfigMaps, Secrets…) | 02:30 nightly | 7 days |

Both go to **SeaweedFS**, an S3-compatible store running in the cluster. In production this would be AWS S3 or another off-site bucket.

### Disaster test

1. Added marker tasks ("Survive the disaster"), took a fresh dump and a Velero backup.
2. **Deleted the whole `taskapp` namespace**: app, database, disks, everything.
3. `velero restore create --from-backup taskapp-before-disaster` brought back all objects. The database came back empty, as expected, because disks are not in the Velero backup.
4. `backup/restore/mysql-restore-job.yaml` loaded the newest dump into the primary.
5. All three MySQL pods had the same 5 tasks, and the browser showed them with their checked state.

**RTO about 2–3 minutes. RPO up to 24 hours** with nightly dumps (see [next steps](#known-limits-and-next-steps)).

![After restore](results/after-restore.png)

> Velero backups contain Kubernetes Secrets. A real backup bucket must be private and encrypted.

---

## Automation

`make up` runs `scripts/up.sh`, which builds the whole stack in order:

1. Checks the tools, and that Docker is running
2. Creates `.env` with random passwords, if it is missing
3. Creates the kind cluster, if it is missing
4. Creates namespaces and Secrets from `.env`
5. Builds the app image and loads it into kind
6. Deploys MySQL and the app, and waits for them
7. Installs monitoring (Helm), the PodMonitor and the dashboard
8. Installs logging (Loki and Alloy)
9. Installs S3 storage, buckets, the dump CronJob and Velero with its schedule
10. Runs the **smoke test**

Every step is **idempotent**: it checks or updates instead of failing when something already exists.

The smoke test (`scripts/smoke-test.sh`) runs 10 checks:
- 3 MySQL pods and 2 app pods are ready
- Both replicas are replicating
- A task can be written and read back through the app
- Prometheus sees 3 exporters
- Loki is ready
- Velero's storage is available
- The CronJob and the schedule exist

### Three rebuilds from zero

| Run | Time | Smoke test |
|---|---|---|
| 1 | 454 s (7 m 34 s) | 10/10 ✅ |
| 2 | 446 s (7 m 26 s) | 10/10 ✅ |
| 3 | 439 s (7 m 19 s) | 10/10 ✅ |
| **Average** | **446 s (about 7.5 min)** | **30/30** |

Logs: `results/rebuild-run-1.txt`, `-2.txt` and `-3.txt`. Before committing them, I checked that no value from `.env` appears in any log.

---

## Troubleshooting stories

Real problems I hit, how I found the cause, and how I fixed it.

### 1. Replication stopped with error 1396
**Symptom:** replicas stopped with `Operation CREATE USER failed`.
**Cause:** the MySQL image created the app user on *every* pod at first start. The primary wrote that to its binary log, and the replicas failed when they replayed it, because they already had the user.
**Fix:** the image creates only root. The primary's sidecar creates the app database and users, and replicas get them through replication. I did **not** skip the failed transaction, because that hides the inconsistency instead of fixing it.

### 2. A cascading failure: reads died with the primary
**Symptom:** after deleting the primary, reads also failed for 38 s, although both replicas were healthy.
**Cause:** the app's readiness probe checked the *primary*. When it went down, both app pods became "not ready", the Service had no endpoints, and all traffic stopped.
**Fix:** readiness checks the read replicas. Writes return a clear `503` while the primary is away. Result: **0 failed reads** during primary loss.

### 3. Slow shutdown: 48 s of write downtime
**Cause:** the sidecar ran `sleep infinity`, which ignores SIGTERM, so Kubernetes waited the full 30 s grace period.
**Fix:** a signal trap in the sidecar. Write downtime went from 48 s to **28 s**. A `preStop` sleep in the app also removed the last failed request during rolling updates.

### 4. Found with Loki: replicas waited 60 seconds to reconnect
**Symptom in the logs:** `Error reconnecting to source … attempt 1/10, with a delay of 60 seconds`.
**Cause:** the headless Service removes the DNS name while `mysql-0` is not ready. MySQL's default is to wait 60 s between retries and give up after 10 tries.
**Fix:** `SOURCE_CONNECT_RETRY=5` and `SOURCE_RETRY_COUNT=86400`. Replicas now reconnect seconds after the primary is ready.

### 5. "Missing" replication metrics
**Symptom:** `mysql_slave_status_seconds_behind_master` returned nothing.
**Cause:** MySQL 8.4 renamed the column, so the metric is now `..._seconds_behind_source`. I proved the collector worked (`mysql_exporter_collector_success = 1`) *before* changing anything.
**Lesson:** check the evidence before changing versions.

### 6. A backup that would have destroyed the data
**Found before the test:** the Velero backup contained a finished one-off dump Job. On restore it would run again against the new, *empty* database and upload an empty dump. The restore Job picks the newest dump, so all data would be lost.
**Fix:** Velero backups exclude Jobs.

### 7. Images that disappeared
The MinIO images were no longer on Docker Hub (`repository does not exist`), so I switched to **SeaweedFS**. Later, the Velero client asked for `velero/velero:1.19.0`, but the real tag is `v1.19.0`. The script now pins every image tag.
**Lesson:** pin versions and test the pull first.

### 8. A smoke test that lied
**Symptom:** the first smoke test failed both replica checks, but replication was fine.
**Cause:** the helper runs `mysql -N`, which also removes the field names from `\G` output, so `grep "Replica_SQL_Running: Yes"` could never match.
**Fix:** the check reads `SERVICE_STATE` from `performance_schema`. `shellcheck` also found a race between `grep -q` and `pipefail`, which is now fixed.

---

## Workflow guide for a junior engineer

I ran the work as a Kanban board, with one card per phase. Each card moves to *Done* only when its check passes.

| # | Card | Done when |
|---|---|---|
| 0 | Install tools | `docker info`, `kind version`, `helm version` all work |
| 1 | Cluster | `kubectl get nodes` shows 4 Ready nodes |
| 2 | Replicated MySQL | A row written on `mysql-0` appears on `mysql-1` and `mysql-2`, and a write on a replica is refused |
| 3 | App | You can add a task in the browser |
| 4 | Resilience tests | Every test in the table above is run and written down |
| 5 | Monitoring | The Grafana dashboard shows 3 MySQL pods up |
| 6 | Logging | MySQL logs are searchable in Grafana → Explore → Loki |
| 7 | Backup | Delete the namespace, restore, and the data is back |
| 8 | Automation | `make rebuild` passes 10/10, three times in a row |

**Rules I followed:**
- One change at a time. Apply it, check it, commit it.
- When something breaks, read the logs (`kubectl logs`, `kubectl describe`, Loki) before changing anything.
- Never commit `.env` or keys. Run `git status` before every commit.
- Pin image versions, and test-pull new images first.

**If something goes wrong:**

```bash
kubectl get pods -A                         # anything not Running?
kubectl describe pod <pod> -n <namespace>   # read the Events at the bottom
kubectl logs <pod> -n taskapp -c replication   # replication sidecar
make test                                    # which part is broken?
```

---

## Known limits and next steps

- **No automatic failover.** While `mysql-0` is down, writes return `503` until it is back (about 28 s). Next level: MySQL Group Replication or the MySQL Operator.
- **Local disks.** kind's `local-path` storage ties each MySQL pod to one node, so a drained node's pod waits. On a cloud cluster, network storage (for example AWS EBS via CSI) lets the pod move with its disk.
- **RPO up to 24 hours.** Dumps are nightly. Binary log shipping or more frequent dumps would shrink this.
- **One failed read during a drain.** A single retry on another read connection would hide it.
- **Off-site backups.** The S3 store runs inside the same cluster. Production should use an external bucket.

---

## Repository layout

```
├── Makefile                 make up / test / down / rebuild
├── kind-config.yaml         1 control plane + 3 workers
├── .env.example             the keys .env must have (no real values)
├── scripts/                 up.sh, smoke-test.sh, down.sh
├── app/                     FastAPI task app + Dockerfile
├── k8s/                     namespace, MySQL StatefulSet, Services, app, PDBs
├── monitoring/              Helm values, PodMonitor, Grafana dashboard as code
├── logging/                 Loki and Alloy Helm values
├── backup/                  S3 storage, buckets Job, dump CronJob, restore Job
└── results/                 traffic log, rebuild logs, screenshots
```

**Built with:** Kubernetes (kind), MySQL 8.4, Python/FastAPI, Docker, Helm, Prometheus, Grafana, Loki, Grafana Alloy, Velero, SeaweedFS, Bash, Make.

---

**Nusrat Akter**, Oslo · [Portfolio](https://nusratanika119.github.io) · MSc in Cloud-Based Services and Operations, OsloMet
