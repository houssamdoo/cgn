# Manual guide: running the use cases with plain Docker commands

`manage.sh` automates everything. This guide does **the same things by hand**, with only `docker`, `curl` and `watch`, so you can show and explain each step: build, push, deploy, watch the rolling update task by task, scale, break, roll back.

All commands run on **swarm-01** (a manager), from the deployment folder:

```bash
cd ~/deployment/dotnet-docker-poc
```

The names used below are the real ones on this cluster:

| What | Name |
|---|---|
| Registry | `127.0.0.1:5000` (reachable from every node) |
| Images | `127.0.0.1:5000/school/backend:<version>`, `127.0.0.1:5000/school/frontend:<version>` |
| Stacks | `dev`, `preprod`, `prod` (+ `apigateway`, `registry`) |
| Services | `<stack>_frontend`, `<stack>_backend`, `<stack>_postgres`, `apigateway_haproxy` |
| Gateway stats | http://10.10.10.211:8404 (user `admin`, password in `secrets/apigateway/stats_password.txt`) |

---

> **SSH by name:** some steps use `ssh swarm-02 ...`. Run `ssh swarm-02 hostname` and `ssh swarm-03 hostname` once and accept the keys. `Host key verification failed` means the key is only known by IP: run `ssh-keygen -R swarm-02`, then retry.

## 0. Set up the screen (three terminals)

Use three SSH sessions to swarm-01, or `tmux`. In tmux, `Ctrl-b "` splits horizontally and `Ctrl-b %` splits vertically.

```
┌──────────────────────────────┬──────────────────────────────┐
│ T1  traffic: requests in a   │ T2  watch: the tasks of a    │
│     loop through the gateway │     service, every second    │
├──────────────────────────────┴──────────────────────────────┤
│ T3  the commands you type (build, push, deploy, scale...)   │
└─────────────────────────────────────────────────────────────┘
```
Also open the **stats page** in a browser: http://10.10.10.211:8404.

### T1: traffic loop

Every 0.2 s, it requests the home page of prod through the gateway and prints the backend version, the backend container and the frontend container that answered. If the page doesn't come back with data, it prints `ERROR`.

```bash
while true; do
  r=$(curl -sk -m 3 --resolve prod.domain.lan:443:10.10.10.211 https://prod.domain.lan/)
  v=$(grep -oP '<span>Version</span><b>\K[^<]+' <<<"$r")
  if [[ -n "$v" ]] && ! grep -q 'badge down' <<<"$r"; then
    echo "$(date +%T)  OK     v$v  backend=$(grep -oP '<span>Conteneur</span><code>\K[^<]+' <<<"$r")  frontend=$(grep -oP 'conteneur <code>\K[^<]+' <<<"$r")"
  else
    echo "$(date +%T)  ERROR  ----------------------------------------"
  fi
  sleep 0.2
done
```

> `--resolve prod.domain.lan:443:10.10.10.211` sends the request to that node with the right host name, so no DNS is needed. If your machine has `prod.domain.lan` in its hosts file, `curl -sk https://prod.domain.lan/` is enough.
>
> To count the errors at the end, add `| tee /tmp/traffic.log` after `done`, then run `grep -c ERROR /tmp/traffic.log`.

### T2: watch the tasks

```bash
watch -n 1 "docker service ps prod_backend --format 'table {{.Name}}\t{{.Image}}\t{{.Node}}\t{{.DesiredState}}\t{{.CurrentState}}\t{{.Error}}' | sed 's/@sha256:[^ ]*//' | head -15"
```

How to read it:
- **DesiredState** is what Swarm wants (`Running` / `Shutdown`). **CurrentState** is what is actually happening: `Preparing` (pulling the image), `Starting` (waiting for the healthcheck), `Running`, `Shutdown`, `Failed`, `Complete`.
- Lines starting with `\_` are the **history** of a slot: the previous tasks that held it.
- `sed` only removes the long `@sha256:...` digest, to keep lines short.

Variants:
```bash
# only what is supposed to run now
watch -n 1 "docker service ps prod_backend --filter desired-state=running --format 'table {{.Name}}\t{{.Image}}\t{{.Node}}\t{{.CurrentState}}' | sed 's/@sha256:[^ ]*//'"

# the whole stack at once
watch -n 1 "docker stack ps prod --filter desired-state=running --format 'table {{.Name}}\t{{.Image}}\t{{.Node}}\t{{.CurrentState}}' | sed 's/@sha256:[^ ]*//'"

# replica counts of all services
watch -n 1 docker service ls

# the update state machine: updating / completed / rollback_started / rollback_completed / paused
watch -n 1 "docker service inspect prod_backend --format '{{if .UpdateStatus}}{{.UpdateStatus.State}}: {{.UpdateStatus.Message}}{{else}}no update yet{{end}}'"

# containers and their health on THIS node only: (health: starting) -> (healthy)
watch -n 1 "docker ps --filter name=prod_ --format 'table {{.Names}}\t{{.Status}}'"
```

Cluster events, live (in another terminal):
```bash
docker events --filter scope=swarm --filter type=service
```

---

## 1. Load an environment's settings into your shell

`docker stack deploy` replaces `${VARIABLES}` in the compose files with values from **your shell**. Swarm doesn't read `.env` files. So first load the environment you want to work on:

```bash
set -a                       # export every variable that gets defined
. envs/prod.env              # STACK, DOMAIN, VERSION, replicas, DB name...
set +a
export REGISTRY=127.0.0.1:5000
# config names carry the hash of their content (configs are immutable in Swarm)
export ENTRYPOINT_HASH=$(sha256sum common/entrypoint.sh | cut -c1-10)
export PG_INIT_HASH=$(sha256sum postgres/init/001_init.sql | cut -c1-10)

echo "stack=$STACK version=$VERSION front=$FRONTEND_REPLICAS back=$BACKEND_REPLICAS"
```

> **Compute the hashes exactly like this.** If you forget them, the configs get the name `prod_entrypoint_manual`. That's a new name, so Swarm restarts every task to switch to it.
>
> To switch to another environment, open a new shell, or load the other file the same way. All its variables overwrite the previous ones.

See the final configuration Swarm will receive, with every variable replaced:

```bash
docker stack config -c postgres/docker-compose.yaml \
                    -c backend/docker-compose.yaml \
                    -c frontend/docker-compose.yaml | less
```

---

## 2. Build and push a new release (1.2.0) with a visible change

Real releases change the code. Here the change is the header colour, so you can **see** in the browser which version answered. Build from a **copy** of the source, so `~/dotnet-docker-poc` stays clean:

```bash
rm -rf /tmp/build-1.2.0 && cp -r ~/dotnet-docker-poc /tmp/build-1.2.0

# the change: purple header -> red header
sed -i 's/--primary:#512bd4/--primary:#e11d48/' /tmp/build-1.2.0/frontend/wwwroot/css/site.css
grep -o -- '--primary:#[0-9a-f]*' /tmp/build-1.2.0/frontend/wwwroot/css/site.css
```

Build both images and tag them with the version:

```bash
docker build -t 127.0.0.1:5000/school/backend:1.2.0  /tmp/build-1.2.0/backend
docker build -t 127.0.0.1:5000/school/frontend:1.2.0 /tmp/build-1.2.0/frontend
docker images | grep school
```

Push them to the cluster registry:

```bash
docker push 127.0.0.1:5000/school/backend:1.2.0
docker push 127.0.0.1:5000/school/frontend:1.2.0
```

Check what the registry holds. Every node will pull from it:

```bash
curl -s http://127.0.0.1:5000/v2/_catalog
curl -s http://127.0.0.1:5000/v2/school/backend/tags/list
curl -s http://127.0.0.1:5000/v2/school/frontend/tags/list
```

Points to explain:
- **One tag = one version**, never `latest`. You always know what runs, and can go back to an exact version.
- The image is built **once** and the same tag is promoted to dev, then preprod, then prod. Only the env file changes.
- The registry is published through the Swarm routing mesh, so `127.0.0.1:5000` works **on every node**, wherever the registry container runs. Docker trusts `127.0.0.0/8` without TLS.

---

## 3. Use case: zero-downtime rolling update

**T1:** traffic loop running. **T2:** watching `prod_backend` (or `prod_frontend`). **Browser:** stats page.

### Option A: declarative (the real-world way), via the stack files

```bash
# T3: load prod (section 1), then choose the version
export VERSION=1.2.0
docker stack deploy --detach=false --with-registry-auth \
  -c postgres/docker-compose.yaml \
  -c backend/docker-compose.yaml \
  -c frontend/docker-compose.yaml  prod
```

`--detach=false` shows the progress bars and returns when the update is finished.

### Option B: imperative, one service

```bash
docker service update --image 127.0.0.1:5000/school/backend:1.2.0  prod_backend
docker service update --image 127.0.0.1:5000/school/frontend:1.2.0 prod_frontend
```

> **Option B causes drift:** the cluster no longer matches the files. The next `stack deploy` puts back whatever `VERSION` says. Use it to demonstrate; use option A to operate.

### What you see

In **T2**, for each replica, one at a time:
```
prod_backend.1   backend:1.2.0   swarm-02  Running   Starting 3 seconds ago      <- new task, healthcheck not passed yet
 \_ prod_backend.1  backend:1.0.0 swarm-02  Running   Running 25 minutes ago     <- old task STILL serving
...
prod_backend.1   backend:1.2.0   swarm-02  Running   Running 2 seconds ago       <- healthy
 \_ prod_backend.1  backend:1.0.0 swarm-02  Shutdown  Running 25 minutes ago     <- asked to stop (drain 5 s)
...
 \_ prod_backend.1  backend:1.0.0 swarm-02  Shutdown  Complete 1 second ago      <- stopped cleanly (exit 0)
```
Then a 10 s pause (`delay`), and the next replica.

In **T1**: the version switches from `v1.0.0` to `v1.2.0`, with both answering during the transition, and **no `ERROR`**. Refresh https://prod.domain.lan in the browser: the header turns red once the frontends are updated.

On the **stats page**: each prod server turns red as it's removed and green as the new one joins. There are always other green servers.

Watch the graceful stop in the logs:

```bash
docker service logs -f prod_backend 2>&1 | grep entrypoint
#  [entrypoint] SIGTERM received: still serving for 5s while load balancers drop this task
#  [entrypoint] stopping the application gracefully
#  [entrypoint] application exited with code 0
```

### Why there is no downtime: the settings involved

```bash
docker service inspect --pretty prod_backend | sed -n '/UpdateConfig/,/ContainerSpec/p'
```
```
UpdateConfig:
 Parallelism:       1            one replica at a time
 Delay:             10s          pause between replicas
 On failure:        rollback     automatic rollback if a new task fails
 Monitoring Period: 30s          how long a new task is watched for failures
 Update order:      start-first  the new task is HEALTHY before the old one stops
```

| Piece | Role |
|---|---|
| `start-first` + healthcheck | Capacity never goes down; a task receives traffic only when it can serve |
| Drain in `entrypoint.sh` | On SIGTERM, the task keeps serving 5 s while Swarm and HAProxy remove it, then .NET stops cleanly |
| HAProxy `retry-on` / `redispatch` | A request that hits a dying task is retried on another one |

Try changing the strategy live, then run another update and compare:
```bash
docker service update --update-parallelism 3 --update-delay 0s prod_frontend   # all at once: faster, riskier
docker service update --update-order stop-first prod_frontend                    # stop first: capacity drops
```
(The next `stack deploy` puts the values from the compose files back.)

---

## 4. Use case: scale up and scale down

**T2:**
```bash
watch -n 1 "docker service ps prod_frontend --filter desired-state=running --format 'table {{.Name}}\t{{.Node}}\t{{.CurrentState}}'"
```

**T3:**
```bash
docker service scale prod_frontend=6
docker service scale prod_backend=5
```
- **T2:** three new tasks appear (`Preparing` → `Starting` → `Running`), spread across the nodes.
- **Stats page:** `prod-4`, `prod-5` and `prod-6` appear in `be_prod` and turn green, with no HAProxy change or reload.
- **T1:** more distinct `frontend=` containers show up.

Why HAProxy follows by itself: it asks Swarm's DNS for **`tasks.prod_frontend`**, which returns **one IP per replica**. The plain service name returns a single virtual IP (VIP). See it from inside a gateway container:

```bash
GW=$(docker ps -q -f name=apigateway_haproxy | head -1)
docker exec $GW nslookup tasks.prod_frontend 127.0.0.11   # 6 addresses: one per task
docker exec $GW nslookup prod_frontend 127.0.0.11         # 1 address: the VIP
```

Now scale **down**, which is the risky direction because tasks are stopped while serving:
```bash
docker service scale prod_frontend=2
docker service scale prod_backend=2
```
In T1, no `ERROR`: each stopped task drains first.

Points to explain:
- **Load balancing behaves differently by layer.** In T1, the frontend changes on almost every request: HAProxy balances **per request** (round-robin). The **backend container often stays the same**: the frontend calls `http://backend:8080` (the Swarm VIP), and the VIP balances **per TCP connection**. The frontend reuses its keep-alive connection, so it keeps hitting the same backend. That's normal, and good to know before you conclude that "scaling doesn't work".
- `docker service scale` is an imperative change. The next `stack deploy` restores `FRONTEND_REPLICAS` / `BACKEND_REPLICAS` from `envs/prod.env`. To make it permanent, change the env file and deploy.
- `prod_postgres` doesn't scale: it's a single stateful replica. It can move between nodes (section 8), but never runs twice.

Back to the declared state:
```bash
docker stack deploy --detach=false -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml prod
```

---

## 5. Use case: a broken release is rolled back automatically

Build a release that **starts but never becomes healthy**. A developer "committed" a connection string to a database host that doesn't exist:

```bash
mkdir -p /tmp/broken && cat > /tmp/broken/Dockerfile <<'EOF'
FROM 127.0.0.1:5000/school/backend:1.2.0
USER root
RUN echo '{"ConnectionStrings":{"Default":"Host=db-typo;Database=x;Username=x;Password=x;Timeout=2"}}' > /app/appsettings.json
USER $APP_UID
EOF
docker build -t 127.0.0.1:5000/school/backend:9.9.9 /tmp/broken
docker push 127.0.0.1:5000/school/backend:9.9.9
```

**T2:**
```bash
watch -n 1 "docker service ps prod_backend --format 'table {{.Name}}\t{{.Image}}\t{{.Node}}\t{{.DesiredState}}\t{{.CurrentState}}\t{{.Error}}' | sed 's/@sha256:[^ ]*//' | head -12; echo; docker service inspect prod_backend --format '{{.UpdateStatus.State}}: {{.UpdateStatus.Message}}'"
```

**T3:**
```bash
docker service update --image 127.0.0.1:5000/school/backend:9.9.9 prod_backend
```

What you see, in about 1.5 to 2 minutes:
1. A `9.9.9` task appears and stays in `Starting`. Its healthcheck fails: `/health` answers 503 because the DB is unreachable.
2. After the start period (60 s) and 3 failed checks, the task is unhealthy, so the update has failed.
3. The update state becomes `rollback_started`, with the message `update rolled back due to failure or early termination of task <id>`. Then it becomes `rollback_completed`, and the service is back on `1.2.0`.
4. The `9.9.9` task ends as `Shutdown` / `Complete` with an **empty error column**. Swarm stopped it, and the drain wrapper made it exit cleanly. The reason is in the **update status message**, not on the task.
5. **T1: no `ERROR` at any moment.** With `start-first`, the old replicas never stopped.

```bash
docker service inspect prod_backend --format '{{.UpdateStatus.State}} | {{.UpdateStatus.Message}}'
# why it was unhealthy: the logs of the failed version
docker service logs prod_backend 2>&1 | grep -iE 'db-typo|fail|exception' | head -5
```

Real-world note: `docker stack deploy` **exits with code 0 even if Swarm rolls back afterwards**. A CI pipeline must check `UpdateStatus.State`, which is what `manage.sh deploy` does.

### Manual rollback (a release that is healthy but wrong)

Sometimes a version passes its healthcheck but has a functional bug. Go back on purpose:
```bash
docker service rollback prod_frontend       # back to the previous spec (here: purple header)
```
Swarm keeps only **one** previous spec per service. To go back further, deploy an explicit version: `VERSION=1.0.0 docker stack deploy ...`, or `docker service update --image ...:1.0.0`.

---

## 6. Use case: self-healing (a container dies)

Kill one task abruptly. This simulates a crash, with no graceful drain:
```bash
docker ps --filter name=prod_frontend --format '{{.ID}}  {{.Names}}'
docker kill <container-id>
```
- **T2** (watching `prod_frontend`): the task becomes `Failed`, and a new one is created within seconds to get back to the declared replica count.
- **T1:** you may see one or two `ERROR` lines. A crash isn't a graceful stop, so in-flight requests on that container are lost. HAProxy's health checks remove it within about 4 s (`inter 2s fall 2`), and its retries cover most of the rest.

Explain: **desired state**. You declared 3 replicas, so Swarm keeps 3 running, whatever happens.

---

## 7. Use case: several environments of the same app

The same files deploy **dev**, **preprod** and **prod**. Only the env file changes. Promote 1.2.0 step by step:

```bash
# dev
set -a; . envs/dev.env; set +a; export VERSION=1.2.0
docker stack deploy --detach=false -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml dev

# preprod, after validating dev
set -a; . envs/preprod.env; set +a; export VERSION=1.2.0
docker stack deploy --detach=false -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml preprod
```
(Keep `REGISTRY`, `ENTRYPOINT_HASH` and `PG_INIT_HASH` exported from section 1.)

Compare the environments:
```bash
docker stack ls
for s in dev preprod prod; do docker stack services $s --format 'table {{.Name}}\t{{.Replicas}}\t{{.Image}}'; echo; done
for h in dev preprod prod; do
  curl -sk --resolve $h.domain.lan:443:10.10.10.211 https://$h.domain.lan/ | grep -oP '(<title>\K[^<]+|<span>(Version|Environnement)</span><b>\K[^<]+)' | paste -sd ' '
done
```

Each stack is isolated: its own networks, secrets, configs and database.
```bash
docker network ls --filter name=prod_     # prod_frontend-net, prod_backend-net (internal)
docker secret ls                          # dev_db_password_v1, preprod_..., prod_...
ls /mnt/gluster-db/postgres/              # one data folder per stack, on GlusterFS (volume gvdb)
```

Prove it from inside a dev frontend: it reaches its own backend, and nothing of prod.
```bash
docker service ps dev_frontend --filter desired-state=running --format '{{.Node}}'   # find the node, ssh there
C=$(docker ps -q -f name=dev_frontend | head -1)
docker exec $C bash -c 'for t in backend:8080 prod_backend:8080 prod_postgres:5432 postgres:5432; do
  timeout 2 bash -c "exec 3<>/dev/tcp/${t%:*}/${t#*:}" 2>/dev/null && echo "$t reachable" || echo "$t NOT reachable"; done'
```
Expected: only `backend:8080` is reachable. `postgres` is on the internal backend network, which the frontend isn't attached to.

The gateway routes on the **Host** header (`apigateway/configs/haproxy.cfg`):
```bash
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: prod.domain.lan'    https://10.10.10.211/   # 200
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: unknown.domain.lan' https://10.10.10.211/   # 404
```

---

## 8. Use case: a node goes away, and PostgreSQL follows

PostgreSQL data is on the GlusterFS volume **`gvdb`**, mounted on every node at `/mnt/gluster-db`. Each stack has its folder: `/mnt/gluster-db/postgres/<stack>`. The DB service has **no node pinning** (`node.role == manager` = any of the 3 nodes). So when its node disappears, Swarm recreates it elsewhere, and the data is already there.

```bash
docker service inspect preprod_postgres --format '{{.Spec.TaskTemplate.Placement.Constraints}}'   # [node.role == manager]
docker inspect $(docker ps -q -f name=_postgres | head -1) --format '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{println}}{{end}}'
sudo gluster volume info gvdb | grep -E 'Type|Brick[0-9]'
```

Find where each database runs now:
```bash
for s in dev preprod prod; do docker service ps ${s}_postgres --filter desired-state=running --format "$s: {{.Node}}"; done
```

**T1:** traffic loop on the environment whose DB you'll move, pointed at a node that stays up. For example, with `preprod`: `--resolve preprod.domain.lan:443:10.10.10.211 https://preprod.domain.lan/`.
**T2:**
```bash
watch -n 1 "docker node ls; echo; docker service ps preprod_postgres --format 'table {{.Node}}\t{{.DesiredState}}\t{{.CurrentState}}\t{{.Error}}' | head -6"
```

### 8a. Move it on purpose (no node stopped). Tested

```bash
docker service update --constraint-add 'node.hostname!=swarm-02' preprod_postgres
```
T2: the task on swarm-02 goes `Shutdown`, and a new one starts on swarm-01 or swarm-03. Tested result: **about 15 s, same data, 1 failed request out of 127** in T1.

Prove the data followed: count the rows on the new node.
```bash
docker exec $(docker ps -q -f name=preprod_postgres) psql -U school_user -d schooldb -c 'SELECT count(*) FROM students'
```
Back to the declared spec (it removes the extra constraint):
```bash
./manage.sh deploy preprod      # or: docker service update --constraint-rm 'node.hostname!=swarm-02' preprod_postgres
```

### 8b. Planned maintenance: drain the node

```bash
docker node update --availability drain swarm-02
docker node ls                                   # AVAILABILITY = Drain
```
Every task of swarm-02 is stopped cleanly and recreated on the other nodes. That includes any PostgreSQL, which now **moves** instead of waiting for the node. Frontends and backends keep answering, thanks to the other replicas. Each DB that moves is unavailable for a few seconds.

```bash
docker node update --availability active swarm-02
```
Tasks **don't move back by themselves**, because Swarm doesn't rebalance. To spread them again: `docker service update --force prod_frontend` (rolling, zero downtime).

### 8c. Unplanned failure: the node dies. Not tested here

Simulate the crash. Stopping Docker stops every container of the node at once:
```bash
ssh swarm-02 sudo systemctl stop docker docker.socket
#   or power the VM off from the hypervisor (closest to a real failure)
```
What to expect in T2:
1. After a few seconds of missed heartbeats, swarm-02 becomes `Down` in `docker node ls`. The cluster keeps working: 2 managers out of 3 is still a majority.
2. Its tasks are marked as lost, and Swarm schedules replacements on swarm-01 and swarm-03.
3. On the remaining nodes, GlusterFS waits up to `network.ping-timeout` (10 s) before giving up on the lost brick, then continues with 2 bricks out of 3 (quorum kept, writes allowed).
4. PostgreSQL starts on its new node, sees it wasn't shut down cleanly, and **replays its WAL** (crash recovery). Then it accepts connections.
5. In T1, that environment shows `ERROR` for about 30 to 60 s, then recovers on its own. Environments whose DB wasn't on swarm-02 aren't affected.

Bring the node back:
```bash
ssh swarm-02 sudo systemctl start docker
docker node ls                          # swarm-02 Ready again
sudo gluster volume heal gvdb info      # the brick of swarm-02 catches up (pending entries -> 0)
sudo gluster volume heal gv0 info
```

> **The limits of this design, to explain.** It's safe only because there is **one PostgreSQL at a time** (1 replica, `stop-first`). There is no real fencing. If swarm-02 were only cut off from the network instead of stopped, its old PostgreSQL could keep running. GlusterFS limits the damage: the isolated node sees 1 brick out of 3, below quorum, so its writes are refused. A database on a network filesystem is also slower. In production, use **PostgreSQL replication with automatic failover** (Patroni with etcd, repmgr), or a managed database outside the cluster.

---

## 9. Use case: change a configuration or a secret

Configs and secrets are **immutable** in Swarm. To change one, create a new one with another name and point the service to it. The service then rolls, with zero downtime.

Example: change the drain delay in `common/entrypoint.sh`:
```bash
nano common/entrypoint.sh                                   # edit
export ENTRYPOINT_HASH=$(sha256sum common/entrypoint.sh | cut -c1-10)
docker stack deploy --detach=false -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml prod
docker config ls | grep entrypoint                          # old and new versions
```
Old versions stay until you delete them. Swarm refuses to delete one that's in use:
```bash
docker config rm prod_entrypoint_<old-hash>
```

---

## 10. Cheat sheet

| Goal | Command |
|---|---|
| Tasks of a service, live | `watch -n 1 "docker service ps prod_backend \| sed 's/@sha256:[^ ]*//'"` |
| Only the running tasks | `docker service ps prod_backend --filter desired-state=running` |
| Whole stack | `docker stack ps prod` / `docker stack services prod` |
| Update state | `docker service inspect prod_backend --format '{{.UpdateStatus.State}}'` |
| Update settings | `docker service inspect --pretty prod_backend` |
| Full error of a failed task | `docker service ps prod_backend --no-trunc` |
| Logs of all replicas | `docker service logs -f prod_backend` |
| Cluster events | `docker events --filter scope=swarm` |
| Health on this node | `docker ps --format 'table {{.Names}}\t{{.Status}}'` |
| Change version (one service) | `docker service update --image 127.0.0.1:5000/school/backend:1.2.0 prod_backend` |
| Scale | `docker service scale prod_frontend=6` |
| Roll back | `docker service rollback prod_backend` |
| Force a rolling restart | `docker service update --force prod_frontend` |
| Registry content | `curl -s http://127.0.0.1:5000/v2/school/backend/tags/list` |
| Gateway DNS view | `docker exec $(docker ps -q -f name=apigateway_haproxy\|head -1) nslookup tasks.prod_frontend 127.0.0.11` |

## 11. Back to the starting point

```bash
set -a; . envs/prod.env; set +a      # VERSION=1.0.0, 3 + 3 replicas
export REGISTRY=127.0.0.1:5000 ENTRYPOINT_HASH=$(sha256sum common/entrypoint.sh | cut -c1-10) PG_INIT_HASH=$(sha256sum postgres/init/001_init.sql | cut -c1-10)
docker stack deploy --detach=false -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml prod
# same for dev and preprod; or simply:  ./manage.sh deploy dev  /  preprod  /  prod
```
