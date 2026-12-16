# Reset everything, deploy from scratch, then run the scenarios

This guide takes the cluster back to an **empty Swarm**: no stacks, no images, no data. It then rebuilds everything **by hand**, with plain `docker` commands, in the order a real platform is built:

```
Part A  reset        stacks -> configs/secrets -> data -> images -> labels -> generated files
Part B  from scratch checks -> labels -> shared folders -> registry -> cert -> gateway
                     -> build/push -> secrets -> dev -> preprod -> prod -> verification
Part C  scenarios    the use cases of MANUAL.md, in a working order
```

**What is NOT reset:** the Swarm cluster itself (nodes, managers) and the two GlusterFS volumes (`gv0` on `/mnt/gluster`, `gvdb` on `/mnt/gluster-db`). They are infrastructure; only their **content** is wiped.

All commands run on **swarm-01**, from the deployment folder, unless a step says otherwise:

```bash
cd ~/deployment/dotnet-docker-poc
```

> `manage.sh` can do Part B in four commands (`init`, `build`, `deploy`...). This guide deliberately does not use it, so every step is visible.

### Before you start: SSH by node name

Some steps run a command on another node with `ssh swarm-02 ...`. SSH must know the nodes **by name**, not only by IP. Do this once, and answer `yes` after checking the fingerprint:

```bash
ssh swarm-02 hostname
ssh swarm-03 hostname
```
If it says `Host key verification failed` without asking, the key for that name is missing or wrong in `~/.ssh/known_hosts`. Remove the old entry with `ssh-keygen -R swarm-02`, then retry.

---

# Part A: reset everything

> **This deletes all data** of dev, preprod and prod: students, courses and enrollments, which are recreated from `init.sql`. It also deletes the images in the registry and the generated passwords. Nothing here can be undone.

### A1. Look at what exists (before)

```bash
docker stack ls
docker service ls
docker config ls
docker secret ls
docker network ls --filter driver=overlay
ls /mnt/gluster /mnt/gluster/school /mnt/gluster-db/postgres
```

### A2. Remove the application stacks first, then the platform stacks

The apps are attached to the gateway network (`apigateway_external-net`), so they go first:

```bash
docker stack rm dev preprod prod
```

`docker stack rm` returns **before** everything is gone. Wait until the stacks' networks have disappeared:

```bash
for s in dev preprod prod; do
  while [ -n "$(docker network ls -q --filter label=com.docker.stack.namespace=$s)" ]; do
    echo "waiting for $s to be removed..."; sleep 2
  done
done
echo "app stacks removed"
```

Then the gateway and the registry:

```bash
docker stack rm apigateway registry
for s in apigateway registry; do
  while [ -n "$(docker network ls -q --filter label=com.docker.stack.namespace=$s)$(docker service ls -q --filter label=com.docker.stack.namespace=$s)" ]; do
    echo "waiting for $s..."; sleep 2
  done
done
docker stack ls          # empty
docker service ls        # empty
```

### A3. Remove the configs and secrets

They aren't always deleted with the stacks. Old versions (other hashes) are never deleted with them.

```bash
docker config ls --format '{{.Name}}' | grep -E '^(dev|preprod|prod|apigateway)_' | xargs -r docker config rm
docker secret ls --format '{{.Name}}' | grep -E '^(dev|preprod|prod|apigateway)_' | xargs -r docker secret rm
docker config ls ; docker secret ls      # empty
```

### A4. Wipe the data on GlusterFS

The volumes are shared, so this is done **once**, from any node:

```bash
sudo rm -rf /mnt/gluster-db/postgres/*     # PostgreSQL data of every stack
sudo rm -rf /mnt/gluster/school            # ASP.NET Data Protection keys
sudo rm -rf /mnt/gluster/registry          # all images pushed to the registry
ls -la /mnt/gluster /mnt/gluster-db        # only the empty roots are left
```

### A5. Remove the old local DB volumes

These come from before the move to GlusterFS, and were kept as a backup. Each one lives on the node where that DB used to run:

```bash
docker volume rm dev_pgdata                      # on swarm-01
ssh swarm-02 docker volume rm preprod_pgdata
ssh swarm-03 docker volume rm prod_pgdata
```

### A6. Remove the images cached on every node (to really start from zero)

Every node keeps a copy of the images it ran. Remove them so the nodes pull them again:

```bash
clean_images='docker image ls --format "{{.Repository}}:{{.Tag}}" | grep -E "^127.0.0.1:5000/school/" | xargs -r docker image rm >/dev/null
               docker image prune -f >/dev/null; echo "$(hostname): $(docker image ls | grep -c school) school images left"'
for n in swarm-01 swarm-02 swarm-03; do
  if [ "$n" = "$(hostname)" ]; then bash -c "$clean_images"; else ssh $n "$clean_images"; fi
done
```

>
> Optional: to also show the slow first pull of the base images, add `postgres:17-alpine haproxy:3.4-alpine3.24 registry:3 mcr.microsoft.com/dotnet/sdk:10.0 mcr.microsoft.com/dotnet/aspnet:10.0` to the `docker image rm` list. Expect several minutes of downloads in Part B.

### A7. Remove the node labels

```bash
for n in swarm-01 swarm-02 swarm-03; do docker node update --label-rm apigateway $n; done
docker node inspect swarm-01 swarm-02 swarm-03 --format '{{.Description.Hostname}} {{.Spec.Labels}}'   # map[]
```

### A8. Remove the generated files (passwords, certificate)

```bash
rm -rf secrets/apigateway secrets/dev secrets/preprod secrets/prod
ls -A secrets/          # only .gitkeep
```

### A9. Check that everything is empty

```bash
docker stack ls; docker service ls; docker config ls; docker secret ls
docker network ls --filter driver=overlay       # only "ingress"
docker node ls                                  # the 3 nodes are still Ready
```

---

# Part B: deploy from scratch

### B1. Check the prerequisites

```bash
docker node ls                                   # 3 nodes, Ready, Active
for n in swarm-01 swarm-02 swarm-03; do          # GlusterFS mounted everywhere
  m='findmnt -n -o TARGET -t fuse.glusterfs | tr "\n" " "'
  if [ "$n" = "$(hostname)" ]; then echo "$n: $(bash -c "$m")"; else echo "$n: $(ssh $n "$m")"; fi
done
sudo gluster volume status gv0   | grep -c ' Y '  # 6 = 3 bricks + 3 self-heal daemons
sudo gluster volume status gvdb  | grep -c ' Y '
ls ~/dotnet-docker-poc/backend/Dockerfile ~/dotnet-docker-poc/frontend/Dockerfile
```
Expected: `/mnt/gluster /mnt/gluster-db` on each node.

### B2. Label the nodes that run the gateway

```bash
for n in swarm-01 swarm-02 swarm-03; do docker node update --label-add apigateway=true $n; done
docker node ls --filter node.label=apigateway=true
```
The gateway is `mode: global` with `node.labels.apigateway == true`: one HAProxy on every labelled node.

### B3. Create the shared folders on GlusterFS

From one node, because they are shared. The Data Protection keys belong to uid **1654**, the `app` user of the .NET images:

```bash
sudo mkdir -p /mnt/gluster/registry
for s in dev preprod prod; do
  sudo mkdir -p /mnt/gluster/school/$s/dataprotection-keys
  sudo chown 1654:1654 /mnt/gluster/school/$s/dataprotection-keys
  sudo mkdir -p /mnt/gluster-db/postgres/$s
done
ls -ln /mnt/gluster/school/*/ /mnt/gluster-db/postgres/
```

### B4. Deploy the registry

```bash
docker stack deploy --detach=false -c registry/docker-compose.yaml registry
docker service ps registry_registry
until curl -sf http://127.0.0.1:5000/v2/ >/dev/null; do echo "waiting for the registry..."; sleep 2; done
curl -s http://127.0.0.1:5000/v2/_catalog          # {"repositories":[]}
```

`127.0.0.1:5000` works **from every node**: the port goes through the routing mesh. Check it:
```bash
ssh swarm-03 curl -s http://127.0.0.1:5000/v2/_catalog
```

### B5. Generate the TLS certificate and the stats password

```bash
mkdir -p secrets/apigateway && chmod 700 secrets/apigateway
openssl req -x509 -newkey rsa:2048 -nodes -days 825 \
  -subj "/CN=*.domain.lan" -addext "subjectAltName=DNS:*.domain.lan,DNS:domain.lan" \
  -keyout secrets/apigateway/key.pem -out secrets/apigateway/crt.pem
# HAProxy wants the certificate and the key in ONE file
(umask 077; cat secrets/apigateway/crt.pem secrets/apigateway/key.pem > secrets/apigateway/cert.pem)
rm secrets/apigateway/key.pem
(umask 077; openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 16 > secrets/apigateway/stats_password.txt)

openssl x509 -in secrets/apigateway/cert.pem -noout -subject -ext subjectAltName
```
`crt.pem` (public part only) is the file to import in a browser, so it trusts `*.domain.lan`.

### B6. Validate, then deploy the gateway

Validate the HAProxy config **before** deploying, the same check a CI pipeline would run:

```bash
docker run --rm --user root -e STATS_PASSWORD=check \
  -v $PWD/apigateway/configs/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro \
  -v $PWD/secrets/apigateway/cert.pem:/run/secrets/cert.pem:ro \
  haproxy:3.4-alpine3.24 haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg
# -> Configuration file is valid
```

Deploy it. The config and the certificate are named after their content hash:

```bash
export HAPROXY_CFG_HASH=$(sha256sum apigateway/configs/haproxy.cfg | cut -c1-10)
export TLS_CERT_HASH=$(sha256sum secrets/apigateway/cert.pem | cut -c1-10)
export STATS_PASSWORD=$(cat secrets/apigateway/stats_password.txt)

docker stack deploy --detach=false -c apigateway/docker-compose.yaml apigateway
docker service ps apigateway_haproxy --format 'table {{.Node}}\t{{.CurrentState}}'   # 1 per node
docker network ls --filter name=apigateway_external-net                              # the shared network
```

Test it. No app yet, so: unknown host → 404, known host without a stack → 503.
```bash
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: whatever.domain.lan' https://10.10.10.211/   # 404
curl -sk -o /dev/null -w '%{http_code}\n' -H 'Host: prod.domain.lan'     https://10.10.10.211/   # 503
```
Stats page: http://10.10.10.211:8404, user `admin`, password `cat secrets/apigateway/stats_password.txt`. The `be_dev`, `be_preprod` and `be_prod` backends are all red for now.

### B7. Build and push the releases

```bash
# release 1.0.0
docker build -t 127.0.0.1:5000/school/backend:1.0.0  ~/dotnet-docker-poc/backend
docker build -t 127.0.0.1:5000/school/frontend:1.0.0 ~/dotnet-docker-poc/frontend
docker push 127.0.0.1:5000/school/backend:1.0.0
docker push 127.0.0.1:5000/school/frontend:1.0.0

# release 1.1.0 (same code, another version number: enough for the rolling update demo)
docker tag 127.0.0.1:5000/school/backend:1.0.0  127.0.0.1:5000/school/backend:1.1.0
docker tag 127.0.0.1:5000/school/frontend:1.0.0 127.0.0.1:5000/school/frontend:1.1.0
docker push 127.0.0.1:5000/school/backend:1.1.0
docker push 127.0.0.1:5000/school/frontend:1.1.0

curl -s http://127.0.0.1:5000/v2/_catalog
curl -s http://127.0.0.1:5000/v2/school/backend/tags/list     # ["1.0.0","1.1.0"]
```
The page shows the version from `APP_VERSION`, set by the stack to the tag you deploy, so 1.0.0 and 1.1.0 look different. Release 1.2.0, with a visible colour change, is built in MANUAL.md section 2 (Part C).

### B8. Generate one database password per environment

```bash
for s in dev preprod prod; do
  mkdir -p secrets/$s && chmod 700 secrets/$s
  (umask 077; openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24 > secrets/$s/db_password.txt)
done
ls -l secrets/*/db_password.txt
```
These files become Swarm secrets (`<stack>_db_password_v1`). PostgreSQL reads the secret through `POSTGRES_PASSWORD_FILE`, and the API gets it from `entrypoint.sh`.

### B9. Two helpers for the environments

`docker stack deploy` takes its `${VARIABLES}` from the shell. Paste these two functions in your terminal:

```bash
load_env() {      # load_env dev|preprod|prod
  set -a; . "envs/$1.env"; set +a
  export REGISTRY=127.0.0.1:5000
  export ENTRYPOINT_HASH=$(sha256sum common/entrypoint.sh | cut -c1-10)
  export PG_INIT_HASH=$(sha256sum postgres/init/001_init.sql | cut -c1-10)
  echo "loaded: STACK=$STACK DOMAIN=$DOMAIN VERSION=$VERSION front=$FRONTEND_REPLICAS back=$BACKEND_REPLICAS"
}
deploy_env() {    # deploys the environment loaded by load_env
  docker stack deploy --detach=false --with-registry-auth \
    -c postgres/docker-compose.yaml \
    -c backend/docker-compose.yaml \
    -c frontend/docker-compose.yaml  "$STACK"
}
```

### B10. Deploy dev

```bash
load_env dev
docker stack config -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml | less   # optional: final config
deploy_env
```
Written out, `deploy_env` is:
```bash
docker stack deploy --detach=false --with-registry-auth \
  -c postgres/docker-compose.yaml -c backend/docker-compose.yaml -c frontend/docker-compose.yaml dev
```

Watch it start in another terminal:
```bash
watch -n 1 "docker stack ps dev --format 'table {{.Name}}\t{{.Image}}\t{{.Node}}\t{{.DesiredState}}\t{{.CurrentState}}' | sed 's/@sha256:[^ ]*//'"
```
**What to expect on a cold start:** the images are pulled first (`Preparing`), and PostgreSQL initializes its database from `init.sql` (first start only). Meanwhile, the backend's `/health` fails, because it checks the DB. You may see a backend task replaced once or twice before everything is `Running`. That's normal: the restart policy is the "wait for the DB" mechanism.

Check it:
```bash
docker stack services dev
curl -sk --resolve dev.domain.lan:443:10.10.10.211 https://dev.domain.lan/health ; echo
curl -sk --resolve dev.domain.lan:443:10.10.10.211 https://dev.domain.lan/ | grep -oP '(<span>(Version|Environnement)</span><b>\K[^<]+|class="badge \K[a-z]+)'
# -> up / 1.0.0 / Development
```

### B11. Deploy preprod and prod

```bash
load_env preprod && deploy_env
load_env prod    && deploy_env
```

### B12. Verify the whole platform

```bash
docker stack ls
for s in dev preprod prod; do docker stack services $s --format 'table {{.Name}}\t{{.Replicas}}\t{{.Image}}'; echo; done

# each domain answers with its environment and version
for h in dev preprod prod; do
  printf '%-20s ' $h.domain.lan
  curl -sk --resolve $h.domain.lan:443:10.10.10.211 https://$h.domain.lan/ \
    | grep -oP '(<span>(Version|Environnement)</span><b>\K[^<]+|class="badge \K[a-z]+)' | paste -sd' '
done
# dev.domain.lan       up 1.0.0 Development
# preprod.domain.lan   up 1.0.0 Staging
# prod.domain.lan      up 1.0.0 Production

# where each database runs, and its data on GlusterFS
for s in dev preprod prod; do docker service ps ${s}_postgres --filter desired-state=running --format "$s: {{.Node}}"; done
sudo ls /mnt/gluster-db/postgres/*/pgdata | head
```

Every database starts with the seed data: 4 students, 3 courses, 6 enrollments.
```bash
docker exec $(docker ps -q -f name=dev_postgres | head -1) psql -U school_user -d schooldb -c 'SELECT count(*) FROM students'
```
(Run it on the node where `dev_postgres` runs.)

On the stats page, `be_dev` has 1 green server, `be_preprod` 2 and `be_prod` 3.

The platform is back to the starting state. Part B took the same path as `./manage.sh init && ./manage.sh build ... && ./manage.sh deploy ...`.

---

# Part C: run the scenarios

Run them in this order: each one leaves the cluster in a state the next one expects. Details, explanations and what to look at are in **[MANUAL.md](MANUAL.md)**, by section. Commands are repeated here in short.

**Before you start**, open the three terminals (MANUAL.md section 0):
- **T1:** the traffic loop on prod.
- **T2:** `watch` on the service you're working on.
- **T3:** your commands, with `load_env prod` done, plus the stats page in a browser.

| # | Scenario | MANUAL.md | Main commands (T3) | What you show |
|---|---|---|---|---|
| 1 | **Build a visible release 1.2.0** | §2 | `cp -r ~/dotnet-docker-poc /tmp/build-1.2.0`, `sed` on `--primary`, `docker build`, `docker push` | One tag = one version; the registry content |
| 2 | **Zero-downtime rolling update** | §3 | `load_env prod; export VERSION=1.2.0; deploy_env` | T2: new task `Starting` → `Running`, then the old one `Shutdown` → `Complete`. T1: no `ERROR`. Browser: red header |
| 3 | **Scale up / down** | §4 | `docker service scale prod_frontend=6`, then `=2`; same for `prod_backend` | Stats page: servers appear and disappear; `nslookup tasks.prod_frontend` |
| 4 | **Broken release, automatic rollback** | §5 | build `backend:9.9.9` from `/tmp/broken`, `docker service update --image ...:9.9.9 prod_backend` | `rollback_started` → `rollback_completed`; T1 clean |
| 5 | **Manual rollback** | §5 | `docker service rollback prod_frontend` | Back to the previous spec (purple header) |
| 6 | **Self-healing** | §6 | `docker kill <a prod_frontend container>` | Desired state: Swarm recreates it |
| 7 | **Promotion between environments** | §7 | `load_env dev; export VERSION=1.2.0; deploy_env`, then preprod | Same image, different env files; isolation test |
| 8 | **PostgreSQL moves to another node** | §8a, 8b, 8c | `docker service update --constraint-add 'node.hostname!=<node>' preprod_postgres`; drain; stop Docker on a node | The DB restarts elsewhere with its data |
| 9 | **Change a config** | §9 | edit `common/entrypoint.sh`, new `ENTRYPOINT_HASH`, `deploy_env` | Immutable configs: new name → rolling update |

Between scenarios, go back to the declared state of an environment with:
```bash
load_env prod && deploy_env        # VERSION and replicas from envs/prod.env
```
To start over completely, run Part A, then Part B, again.

### Notes for scenario 8 after a fresh deploy

Databases are placed wherever Swarm decides, so first check where they run:
```bash
for s in dev preprod prod; do docker service ps ${s}_postgres --filter desired-state=running --format "$s: {{.Node}}"; done
```
Pick the node that hosts the DB you want to move. In T1, point the traffic loop at **another** node (`--resolve preprod.domain.lan:443:<ip of a node that stays up>`), because a stopped or drained node also loses its gateway.

---

## Quick reference: the full sequence without explanations

```bash
cd ~/deployment/dotnet-docker-poc
# ---------- A: reset ----------
docker stack rm dev preprod prod
for s in dev preprod prod; do while [ -n "$(docker network ls -q --filter label=com.docker.stack.namespace=$s)" ]; do sleep 2; done; done
docker stack rm apigateway registry
for s in apigateway registry; do while [ -n "$(docker network ls -q --filter label=com.docker.stack.namespace=$s)$(docker service ls -q --filter label=com.docker.stack.namespace=$s)" ]; do sleep 2; done; done
docker config ls --format '{{.Name}}' | grep -E '^(dev|preprod|prod|apigateway)_' | xargs -r docker config rm
docker secret ls --format '{{.Name}}' | grep -E '^(dev|preprod|prod|apigateway)_' | xargs -r docker secret rm
sudo rm -rf /mnt/gluster-db/postgres/* /mnt/gluster/school /mnt/gluster/registry
for n in swarm-01 swarm-02 swarm-03; do docker node update --label-rm apigateway $n; done
rm -rf secrets/apigateway secrets/dev secrets/preprod secrets/prod
# ---------- B: from scratch ----------
for n in swarm-01 swarm-02 swarm-03; do docker node update --label-add apigateway=true $n; done
sudo mkdir -p /mnt/gluster/registry
for s in dev preprod prod; do sudo mkdir -p /mnt/gluster/school/$s/dataprotection-keys /mnt/gluster-db/postgres/$s; sudo chown 1654:1654 /mnt/gluster/school/$s/dataprotection-keys; done
docker stack deploy --detach=false -c registry/docker-compose.yaml registry
until curl -sf http://127.0.0.1:5000/v2/ >/dev/null; do sleep 2; done
mkdir -p secrets/apigateway && chmod 700 secrets/apigateway
openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=*.domain.lan" -addext "subjectAltName=DNS:*.domain.lan,DNS:domain.lan" -keyout secrets/apigateway/key.pem -out secrets/apigateway/crt.pem
(umask 077; cat secrets/apigateway/crt.pem secrets/apigateway/key.pem > secrets/apigateway/cert.pem); rm secrets/apigateway/key.pem
(umask 077; openssl rand -base64 18 | tr -dc 'A-Za-z0-9' | head -c 16 > secrets/apigateway/stats_password.txt)
export HAPROXY_CFG_HASH=$(sha256sum apigateway/configs/haproxy.cfg | cut -c1-10) TLS_CERT_HASH=$(sha256sum secrets/apigateway/cert.pem | cut -c1-10) STATS_PASSWORD=$(cat secrets/apigateway/stats_password.txt)
docker stack deploy --detach=false -c apigateway/docker-compose.yaml apigateway
for svc in backend frontend; do
  docker build -t 127.0.0.1:5000/school/$svc:1.0.0 ~/dotnet-docker-poc/$svc
  docker tag 127.0.0.1:5000/school/$svc:1.0.0 127.0.0.1:5000/school/$svc:1.1.0
  docker push 127.0.0.1:5000/school/$svc:1.0.0; docker push 127.0.0.1:5000/school/$svc:1.1.0
done
for s in dev preprod prod; do mkdir -p secrets/$s && chmod 700 secrets/$s; (umask 077; openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 24 > secrets/$s/db_password.txt); done
# paste load_env and deploy_env (B9), then:
load_env dev && deploy_env
load_env preprod && deploy_env
load_env prod && deploy_env
```
(The old local volumes of step A5 and the cached images of step A6 only need removing once.)
