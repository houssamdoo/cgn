# School app on Docker Swarm: multi-environment, zero-downtime, scaling

This directory deploys the application in `~/dotnet-docker-poc` (ASP.NET Core Razor frontend, ASP.NET Core API and PostgreSQL) on the 3-node Swarm cluster. It runs **one stack per environment**, all behind **one HAProxy gateway**:

| URL | Stack | Replicas (front / back) |
|---|---|---|
| https://dev.domain.lan | `dev` | 1 / 1 |
| https://preprod.domain.lan | `preprod` | 2 / 2 |
| https://prod.domain.lan | `prod` | 3 / 3 |

PostgreSQL (1 per stack) can run on any node: its data is on GlusterFS, so it moves if its node goes down.

It is built to demonstrate, on a real application:

1. **Zero-downtime rolling updates:** a new version replaces the old one while users keep getting answers.
2. **Scaling up and down:** without errors, and the gateway discovers new replicas by itself.
3. **Automatic rollback:** a release that never gets healthy is rolled back by Swarm.
4. **Several environments of the same app:** isolated from each other, routed by host name.

The application source code is **not modified**. Everything Swarm-specific lives here.

> **[RESET-AND-DEPLOY.md](RESET-AND-DEPLOY.md)** resets every stack and rebuilds the platform from scratch by hand, then lists the scenarios in order.
>
> **[MANUAL.md](MANUAL.md)** walks through the same use cases with plain `docker` commands only: build, push, `stack deploy`, `watch docker service ps`, `service update`, `scale`, `rollback`. Use it to show each step by hand.

---

## 1. Architecture

```
                   dev.domain.lan / preprod.domain.lan / prod.domain.lan
                                         │
                     ┌───────────────────▼────────────────────┐
                     │  HAProxy gateway (stack apigateway)     │  one per node (global),
                     │  ports 80 / 443 / 8404 on every node    │  routing on the Host header
                     └───┬──────────────┬──────────────┬───────┘
        network: apigateway_external-net (shared by all stacks, frontends only)
                         │              │              │
               ┌─────────▼───┐  ┌───────▼─────┐  ┌─────▼───────┐
   stack dev   │ dev_frontend│  │preprod_front│  │prod_frontend│ x3   stateless:
               └─────┬───────┘  └──────┬──────┘  └──────┬──────┘      scale + roll
       <stack>_frontend-net            │                │
               ┌─────▼───────┐  ┌──────▼──────┐  ┌──────▼──────┐
               │ dev_backend │  │preprod_back │  │prod_backend │ x3   stateless:
               └─────┬───────┘  └──────┬──────┘  └──────┬──────┘      scale + roll
       <stack>_backend-net  (internal: no access outside the cluster)
               ┌─────▼───────┐  ┌──────▼──────┐  ┌──────▼──────┐
               │ dev_postgres│  │preprod_pg   │  │prod_postgres│ x1   stateful:
               └─────────────┘  └─────────────┘  └─────────────┘      any node, data on GlusterFS

   registry (stack registry)  127.0.0.1:5000 from every node, images stored on GlusterFS
   GlusterFS /mnt/gluster     (volume gv0)  registry storage + ASP.NET Data Protection keys per stack
   GlusterFS /mnt/gluster-db  (volume gvdb, db-workload profile)  PostgreSQL data per stack
```

**Isolation, tested:** from a `dev` frontend, `backend` (its own) is reachable. `prod_backend`, `prod_postgres` and even `dev_postgres` are not. Each stack has its own networks, secrets, configs and database.

---

## 2. Directory layout

Same layout as `~/deployment/gestion-stock`: one folder per component.

```
dotnet-docker-poc/
├── manage.sh                     # every operation: ./manage.sh help
├── envs/
│   ├── dev.env                   # STACK, DOMAIN, VERSION, replicas, DB name...
│   ├── preprod.env
│   └── prod.env
├── apigateway/
│   ├── docker-compose.yaml       # HAProxy, global, host ports 80/443/8404
│   └── configs/haproxy.cfg       # host routing + DNS discovery + health checks
├── registry/docker-compose.yaml  # private registry, storage on GlusterFS
├── postgres/
│   ├── docker-compose.yaml       # 1 replica, data on GlusterFS, stop-first
│   └── init/001_init.sql         # copy of the app's database/init.sql
├── backend/docker-compose.yaml   # API: rolling update, healthcheck, rollback
├── frontend/docker-compose.yaml  # Razor Pages: same + shared Data Protection keys
├── common/entrypoint.sh          # secrets -> env vars + graceful drain on SIGTERM
└── secrets/                      # GENERATED, git-ignored
    ├── apigateway/{cert.pem,crt.pem,stats_password.txt}
    └── <env>/db_password.txt
```

`manage.sh` deploys an environment as **one stack built from three files**:

```bash
docker stack deploy -c postgres/docker-compose.yaml \
                    -c backend/docker-compose.yaml \
                    -c frontend/docker-compose.yaml  <STACK>
```

The variables come from `envs/<env>.env`. Swarm doesn't read `.env` files, so the script exports them first.

---

## 3. Prerequisites

- The Swarm cluster (swarm-01..03, all managers).
- GlusterFS mounted on every node at `/mnt/gluster` (volume `gv0`) and `/mnt/gluster-db` (volume `gvdb`, for PostgreSQL). See `~/glusterfs-lab`. `gvdb` was created with:
  ```bash
  sudo VOLUME=gvdb MOUNT_POINT=/mnt/gluster-db ./setup-glusterfs.sh prepare   # every node
  sudo VOLUME=gvdb MOUNT_POINT=/mnt/gluster-db ./setup-glusterfs.sh cluster   # one node
  sudo VOLUME=gvdb MOUNT_POINT=/mnt/gluster-db ./setup-glusterfs.sh mount     # every node
  sudo gluster volume set gvdb group db-workload                              # profile for databases
  ```
- The application source in `~/dotnet-docker-poc`. Change the location with `APP_SRC=...`.
- **On the machine you browse from**, the names pointing to any node, because the gateway runs on all three:
  ```
  10.10.10.211  dev.domain.lan preprod.domain.lan prod.domain.lan
  ```
  (Linux/macOS: `/etc/hosts`. Windows: `C:\Windows\System32\drivers\etc\hosts`.)
  The certificate is self-signed for `*.domain.lan`. Accept it in the browser, or import `secrets/apigateway/crt.pem`.

> **Note on `~/deployment/gestion-stock`:** this gateway uses the same stack name (`apigateway`) and network (`apigateway_external-net`) as that project. Only one gateway can own ports 80/443. To serve both apps, add the `gs-*` backends to `apigateway/configs/haproxy.cfg` (see section 7).

---

## 4. Quick start

```bash
cd ~/deployment/dotnet-docker-poc

./manage.sh init              # labels, registry, TLS cert, gateway (once)
./manage.sh build 1.0.0       # build + push both images
./manage.sh build 1.1.0       # a second release for the demos

./manage.sh deploy dev
./manage.sh deploy preprod
./manage.sh deploy prod

./manage.sh status            # all stacks
./manage.sh status prod       # one environment
```

Like the GlusterFS script, `manage.sh` **prints every Docker command before running it**, so the audience sees the real commands.

The stats page is at **http://10.10.10.211:8404**, with user `admin` and the password in `secrets/apigateway/stats_password.txt`. Every frontend replica of every stack appears there, turning green or red as it passes or fails its health check.

---

## 5. Demos

Use two terminals. **Terminal 1** runs requests in a loop through the gateway. Each line shows the HTTP code, which gateway slot and frontend container answered, and the **backend version and container** behind it. Ctrl-C prints the summary.

```bash
./manage.sh traffic prod
```

A request counts as an error if it isn't HTTP 200, **or** if the page came back without data because the backend was unreachable (shown as `200*`).

### Demo A: zero-downtime rolling update

```bash
./manage.sh deploy prod 1.1.0         # terminal 2
```

What to point out in terminal 1:
- The `backend-version` column switches from `1.0.0` to `1.1.0`, one replica at a time, with both versions answering during the transition.
- **No red line.** Tested result: *557 requests, 0 errors*.

What makes it work (see `backend/docker-compose.yaml`):

| Setting | Role |
|---|---|
| `order: start-first` | The new task starts **and becomes healthy** before the old one stops |
| `healthcheck` | "Healthy" means the API answers `/health`, which includes the DB, so it's really ready |
| `parallelism: 1`, `delay: 10s` | One replica at a time, so capacity never drops |
| `entrypoint.sh` drain | On SIGTERM the task keeps serving 5 s while Swarm and HAProxy remove it, then .NET stops cleanly |
| `stop_grace_period: 40s` | Time for the drain plus in-flight requests before a forced kill |
| HAProxy `retry-on` + `redispatch` | A request that hits a dying task is retried on another one |

Afterwards, run `./manage.sh deploy prod 1.0.0` to go back, which is also a zero-downtime update.

### Demo B: scale up and down

```bash
./manage.sh scale prod frontend 6     # watch the stats page: prod-4..6 appear and turn green
./manage.sh scale prod backend 5
./manage.sh scale prod frontend 2     # scale DOWN: the risky direction
./manage.sh scale prod backend 2
```

Tested result: *639 requests, 0 errors* for 3 → 6 → 2 frontends and 3 → 5 → 2 backends.

Points to make:
- HAProxy resolves `tasks.prod_frontend`, which returns **one IP per replica** (not the service VIP). New replicas fill the 10 `server-template` slots by themselves, with no config change or reload.
- The backend has **no** gateway in front of it. The frontend calls `http://backend:8080`, the **Swarm VIP**, which balances over the backend replicas (look at the `backend-container` column).
- `scale` is a manual action. The next `deploy` goes back to the replicas in `envs/prod.env`, which remains the source of truth.

### Demo C: a broken release is rolled back automatically

```bash
./manage.sh build-broken 9.9.9 1.1.0  # same image + a wrong connection string baked in
./manage.sh deploy prod 9.9.9
```

What happens:
1. The first new backend task starts, but `/health` answers 503 (the DB host `db-typo` doesn't exist).
2. It never becomes healthy. `failure_action: rollback` makes Swarm stop the update and **put 1.1.0 back**.
3. The old replicas kept serving during the whole time. Tested result: *919 requests, 0 errors*.
4. `manage.sh deploy` **fails with exit code 1** and says which service was rolled back. `docker stack deploy` alone exits 0 in that case, so a CI pipeline would miss it.

```
[WARN] prod_backend: version 9.9.9 was ROLLED BACK by Swarm (state: rollback_completed)
  now running: 127.0.0.1:5000/school/backend:1.1.0
[FAIL] Release 9.9.9 NOT fully deployed to prod. Fix it, or redeploy the previous version.
```

Real-world point: services roll **independently**. Here the frontend (which is fine) moved to 9.9.9 while the backend went back. Redeploy a consistent version afterwards: `./manage.sh deploy prod 1.1.0`. To go back on purpose, run `./manage.sh rollback prod backend`.

### Demo D: several environments, isolated

```bash
./manage.sh deploy dev 1.1.0          # dev gets the new version...
./manage.sh status prod               # ...prod is untouched
```

Open https://dev.domain.lan, https://preprod.domain.lan and https://prod.domain.lan. Each shows its title, its environment (`Development` / `Staging` / `Production`) and its own data. Settings differ only through the env file: for example, `ENABLE_API_DOCS` is `true` in dev/preprod and `false` in prod. The API isn't published through the gateway, which is a deliberate choice: only the frontend is public.

The flow to explain: build **once**, then promote the **same image tag** from `dev` to `preprod` to `prod`. Only the env file changes between environments, never the image.

### Demo E: forms keep working across replicas

With 3 frontends, a form is often rendered by one replica and posted to another. Razor Pages protects forms with an antiforgery token encrypted by **ASP.NET Data Protection keys**. If each replica had its own keys, the POST would fail with HTTP 400. Here the keys are shared per stack on GlusterFS (`/mnt/gluster/school/<stack>/dataprotection-keys`).

Tested result: 6 forms rendered by one replica and posted to another all succeeded. Add a student on https://prod.domain.lan/Students to show it.

### Demo F: a node goes down, PostgreSQL restarts elsewhere

PostgreSQL data is on the GlusterFS volume **`gvdb`** (`/mnt/gluster-db/postgres/<stack>`), which is replicated on the 3 nodes, and the DB isn't pinned to a node. If its node disappears, Swarm recreates it on another node, which already has the data.

**Tested without stopping a node** (forcing a move): `preprod_postgres` moved from swarm-02 to swarm-01 in about 15 s, with all its data. The app saw 1 failed request out of 127.

```bash
docker service update --constraint-add 'node.hostname!=swarm-02' preprod_postgres   # force the move
./manage.sh deploy preprod                                                          # back to the declared spec
```

**Real failure (not tested here):** see MANUAL.md, section 8. Stop Docker on the node, or power the VM off:
```bash
ssh swarm-02 sudo systemctl stop docker      # every container of swarm-02 stops
watch -n 1 "docker node ls; docker service ps prod_postgres --format 'table {{.Node}}\t{{.CurrentState}}'"
```
Expected timeline: Swarm marks swarm-02 `Down` after a few seconds of missed heartbeats. The GlusterFS clients wait up to `network.ping-timeout` (10 s) before giving up on the lost brick. Each PostgreSQL that was on swarm-02 starts on another node and replays its WAL. During that time (about 30 to 60 s), the app shows "Hors ligne / DB KO" for that environment, then recovers on its own. The frontends and backends, which have several replicas, keep answering.

Point `traffic` at a node that stays up (`./manage.sh traffic prod 10.10.10.211`): a stopped node also loses its gateway.

> **Lab trade-off, to say out loud.** This works because there is **one PostgreSQL at a time** (1 replica, `stop-first`) on replicated storage. A database on a network filesystem is slower, and it has no real fencing. If swarm-02 were only cut off from the network (not stopped), its old PostgreSQL could keep running. GlusterFS's quorum limits the damage: the isolated node sees 1 brick out of 3, so it can no longer write. In production, use **PostgreSQL replication with automatic failover** (Patroni, repmgr), or a managed database.

---

## 6. Best practices used, and why

| Practice | Where | Why |
|---|---|---|
| One stack per environment, the same files for all | `envs/*.env` | Nothing differs between dev and prod except declared settings |
| Image tag = version, never `latest` | `VERSION` | Know exactly what runs, and roll back to a precise version |
| Build once, promote | `build` then `deploy <env> <version>` | prod runs the bytes tested in preprod |
| Health checks without changing the image | `bash /dev/tcp` in `healthcheck` | .NET runtime images have no `curl` |
| Rolling update `start-first` + rollback | backend/frontend `update_config` | Zero downtime, and automatic recovery |
| Graceful drain on SIGTERM | `common/entrypoint.sh` | No requests cut off when a task stops |
| Docker secrets, not env vars | `db_password` | The password isn't visible in `docker service inspect` |
| Versioned secret/config names | `*_v1`, `*_<hash>` | Swarm configs/secrets are immutable; a new name rolls the services |
| Network segmentation | `frontend-net`, `backend-net` (internal) | The gateway sees only frontends; only the backend reaches the DB |
| One gateway, host routing | `haproxy.cfg` | One entry point, a new environment is three lines |
| Per-task DNS discovery | `tasks.<stack>_frontend` | The gateway health-checks every replica and follows scaling |
| Stateful service: 1 replica, `stop-first`, data on replicated storage | `postgres` | It can move if its node dies, and two PostgreSQL must never share data |
| Shared state on shared storage | Data Protection keys on GlusterFS | Replicas are interchangeable |
| Resource limits and reservations | `resources` | One environment can't starve the others on 2-CPU nodes |
| Log rotation | `logging` | `json-file` logs can't fill the disk |
| Spread across nodes | `placement.preferences` | Losing a node loses only part of each service |

---

## 7. Adding an environment, or another application

**A new environment** of this app (for example `qa`):
1. `cp envs/preprod.env envs/qa.env` and set `STACK=qa`, `DOMAIN=qa.domain.lan`.
2. In `apigateway/configs/haproxy.cfg`, add:
   ```
   acl host_qa req.hdr(host),field(1,:) -i qa.domain.lan
   use_backend be_qa if host_qa
   ...
   backend be_qa
       balance roundrobin
       option httpchk
       http-check send meth GET uri /health ver HTTP/1.1 hdr Host qa.domain.lan
       http-check expect status 200
       http-response set-header X-Served-By %[srv_name]
       server-template qa- 10 tasks.qa_frontend:8080
   ```
3. Run `./manage.sh gateway`. It validates the config before deploying, then updates one node at a time.
4. Run `./manage.sh deploy qa`.

**Another application** (for example gestion-stock): its public service joins the external network `apigateway_external-net`, then add an ACL and a backend pointing to `tasks.<its-stack>_<service>:<port>`, as above.

> Updating the gateway restarts HAProxy **one node at a time** (`stop-first`, because host ports can't be shared). A client pointed at one node sees a few seconds of downtime. Real setups put several node IPs in DNS, or a virtual IP (keepalived) in front.

---

## 8. Secrets and configuration changes

- **The DB password** is generated at the first deploy (`secrets/<env>/db_password.txt`, git-ignored). PostgreSQL reads it through `POSTGRES_PASSWORD_FILE`. The API receives it as `$DB_PASSWORD` from `entrypoint.sh`.
- **Rotating it:** change the password inside PostgreSQL (`ALTER USER ...`), write it to the file, increase `DB_PASSWORD_VERSION` in the env file, then run `./manage.sh deploy <env>`. A new secret `<stack>_db_password_v2` is created and the services roll to it.
  > Changing the file alone does **not** change the password of an existing database: `init` runs only on an empty volume.
- **Configs** (`entrypoint.sh`, `init.sql`, `haproxy.cfg`) are named after their content hash. Edit the file and deploy: a new config is created, and the services roll to it.
- `./manage.sh prune` deletes the old versions that nothing uses anymore. Swarm refuses to delete those in use.

---

## 9. Command reference

| Command | What it does |
|---|---|
| `./manage.sh help` | Full help with the current settings |
| `./manage.sh init` | Node labels, registry, certificate, gateway |
| `./manage.sh gateway` | Validate and redeploy HAProxy |
| `./manage.sh build <ver>` | Build and push backend + frontend |
| `./manage.sh build-broken <ver> <base>` | Push a release that never gets healthy |
| `./manage.sh deploy <env> [ver]` | Create or update a stack, and fail if Swarm rolled back |
| `./manage.sh scale <env> <frontend\|backend> <n>` | Change the replica count |
| `./manage.sh rollback <env> <svc>` | Return a service to its previous version |
| `./manage.sh status [env]` | Stacks, tasks, update state, gateway check |
| `./manage.sh traffic <env> [ip]` | Requests in a loop with an error count (`DURATION=60` stops on its own) |
| `./manage.sh logs <env> <svc>` | Follow the logs of a service |
| `./manage.sh remove <env>` | Remove a stack (the DB volume is kept) |
| `./manage.sh prune` | Delete unused configs and secrets |

Useful raw commands:

```bash
docker stack ps prod                                   # task history: why something restarted
docker service ps prod_backend --no-trunc              # full error messages
docker service inspect prod_backend --pretty           # update/rollback settings
docker service logs -f prod_backend                    # logs of all replicas
curl -s http://127.0.0.1:5000/v2/school/backend/tags/list   # versions in the registry
```

---

## 10. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| A fresh environment takes several minutes; backend tasks restart a few times | First start: nodes download the images, and PostgreSQL initializes while the backend's `/health` fails. It stabilizes on its own. `start_period: 60s` limits the restarts |
| `Image ... not found. Run: ./manage.sh build <ver>` | The version isn't in the registry. `build` it first |
| Page shows **"Hors ligne / DB KO"** | The backend can't reach its DB. Run `./manage.sh status <env>` and `./manage.sh logs <env> postgres` |
| HTTP **503** from the gateway | No healthy frontend for that host: the stack isn't deployed, or all its tasks are failing |
| HTTP **404** "Unknown host" | The host name isn't in `haproxy.cfg` |
| A task stays `Pending` | Placement can't be met: `/mnt/gluster-db` isn't mounted on the nodes, or there isn't enough memory for the reservations |
| Form POST returns **400** | The Data Protection keys folder isn't shared or isn't writable (owner must be uid 1654) |
| `deploy` says ROLLED BACK | The new version never got healthy. Run `docker service ps <stack>_<svc> --no-trunc` and look at its logs |

---

## 11. Clean up

```bash
./manage.sh remove dev            # also: preprod, prod
docker stack rm apigateway registry
./manage.sh prune
# Data (only if you really want to lose it):
sudo rm -rf /mnt/gluster-db/postgres/{dev,preprod,prod}
# old local volumes from before the move to GlusterFS (kept as a backup):
ssh swarm-01 docker volume rm dev_pgdata
ssh swarm-02 docker volume rm preprod_pgdata
ssh swarm-03 docker volume rm prod_pgdata
```
