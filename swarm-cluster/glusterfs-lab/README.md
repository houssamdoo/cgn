# GlusterFS shared storage for Docker Swarm (lab)

This lab builds a **3-way replicated GlusterFS volume** on the three Swarm nodes and mounts it on each one at `/mnt/gluster`. It shows **data high availability**: every file is stored on all three disks, so the data survives the loss of a node. Combined with Swarm, which moves containers when a node fails, it shows **application HA as well as data HA**.

> Lab use only. Total capacity equals **one** disk (5 GB), because every file is stored three times. Don't put databases on GlusterFS.

---

## 1. Architecture

```
            Docker Swarm (3 managers)
 ┌───────────────┬───────────────┬───────────────┐
 │   swarm-01    │   swarm-02    │   swarm-03    │
 │ 10.10.10.211  │ 10.10.10.212  │ 10.10.10.213  │
 │               │               │               │
 │ /mnt/gluster ◄┼── same data ─►┼► /mnt/gluster │   ← containers bind-mount this
 │      │        │      │        │      │        │
 │  glusterd     │  glusterd     │  glusterd     │
 │      │        │      │        │      │        │
 │ brick: /dev/sdb  brick: /dev/sdb  brick: /dev/sdb
 │ (full copy)   │ (full copy)   │ (full copy)   │
 └───────────────┴───────────────┴───────────────┘
              volume gv0 = replica 3
```

| Term | Meaning |
|---|---|
| **Brick** | A directory on a node's disk that stores data (`/data/glusterfs/brick1/gv0`) |
| **Volume** | The logical shared filesystem built from bricks (`gv0`) |
| **Replica 3** | Every file is written to all 3 bricks |
| **Self-heal** | When a node comes back, it copies the changes it missed |
| **Quorum** | Writes need a majority of bricks (2 of 3), which prevents split-brain |

---

## 2. Prerequisites

On **each** node:

- Ubuntu with the `ubuntu` user able to `sudo`
- An empty extra disk (default `/dev/sdb`). **The script formats it.** Check with:
  ```bash
  lsblk
  ```
- The nodes can reach each other on these ports (open them if you run a firewall such as `ufw`):
  - TCP `24007-24008` (glusterd management)
  - TCP `49152-49251` (bricks)

  ```bash
  sudo ufw allow from 10.10.10.0/24 to any port 24007:24008 proto tcp
  sudo ufw allow from 10.10.10.0/24 to any port 49152:49251 proto tcp
  ```

Copy this folder to every node:

```bash
scp -r ~/glusterfs-lab swarm-02:~/      # or use the IP: 10.10.10.212
scp -r ~/glusterfs-lab swarm-03:~/      # or use the IP: 10.10.10.213
```

> If SSH warns **"REMOTE HOST IDENTIFICATION HAS CHANGED"** and you know you rebuilt the VMs, clear the old keys first:
> `ssh-keygen -R 10.10.10.212 && ssh-keygen -R 10.10.10.213`

---

## 3. Configuration

The defaults at the top of `setup-glusterfs.sh` match this lab:

| Variable | Default | Description |
|---|---|---|
| `NODES` | `swarm-01 swarm-02 swarm-03` | Node hostnames |
| `IPS` | `10.10.10.211 10.10.10.212 10.10.10.213` | Node IPs, in the same order |
| `DISK` | `/dev/sdb` | Disk used as the brick (**will be formatted**) |
| `BRICK_MOUNT` | `/data/glusterfs/brick1` | Where the brick disk is mounted |
| `VOLUME` | `gv0` | Volume name |
| `MOUNT_POINT` | `/mnt/gluster` | Where the shared volume is mounted |
| `FORCE` | `0` | `1` = format the disk even if it already has a filesystem |

Override any of them on the command line, for example `sudo DISK=/dev/sdc ./setup-glusterfs.sh prepare`.

Built-in help, which doesn't need sudo and shows the current values:
```bash
./setup-glusterfs.sh help              # all commands, settings, examples
./setup-glusterfs.sh help prepare      # details for one command
./setup-glusterfs.sh prepare --help    # same thing
```

---

## 4. Setup (3 steps)

### Step 1: prepare every node

Run on **swarm-01, swarm-02 and swarm-03**:

```bash
cd ~/glusterfs-lab
sudo ./setup-glusterfs.sh prepare
```

What it does:
1. Adds the 3 nodes to `/etc/hosts`, and disables Ubuntu's `127.0.1.1 <hostname>` line so GlusterFS registers the node on its real IP. A backup of `/etc/hosts` is kept.
2. Installs `glusterfs-server` and starts `glusterd`.
3. Formats `/dev/sdb` as XFS. It refuses if the disk has partitions or another filesystem, unless `FORCE=1`.
4. Mounts the disk on `/data/glusterfs/brick1` through `/etc/fstab`, using the UUID.
5. Creates the brick directory `/data/glusterfs/brick1/gv0`.

### Step 2: create the cluster and volume

Run on **one node only** (swarm-01):

```bash
sudo ./setup-glusterfs.sh cluster
```

What it does:
1. `gluster peer probe swarm-02` and `swarm-03`, then waits until both are connected.
2. Creates volume `gv0` with `replica 3`, one brick per node.
3. Starts the volume.
4. Sets `network.ping-timeout` to 10 s, so failover takes about 10 s instead of 42 s. This makes the demos faster.

Optional: so the other peers list swarm-01 by name instead of by IP, run this once on swarm-02:
```bash
sudo gluster peer probe swarm-01
```

### Step 3: mount the volume on every node

Run on **swarm-01, swarm-02 and swarm-03**:

```bash
sudo ./setup-glusterfs.sh mount
```

This adds the following line to `/etc/fstab`, so the volume is mounted again after a reboot:

```
localhost:/gv0 /mnt/gluster glusterfs defaults,_netdev,backup-volfile-servers=swarm-01:swarm-02:swarm-03,x-systemd.requires=glusterd.service 0 0
```

- `localhost:/gv0`: each node fetches the volume layout from its own glusterd.
- `backup-volfile-servers`: if that glusterd isn't available, the node asks another one.
- `_netdev` and `x-systemd.requires`: the mount waits for the network and glusterd at boot.

### Check

```bash
sudo ./setup-glusterfs.sh status
```

Expected:
- **Peers**: 3 nodes, all `Connected`
- **Volume**: `Type: Replicate`, `Number of Bricks: 1 x 3 = 3`, `Status: Started`
- **Bricks**: every brick `Online: Y`
- **Heal**: 0 entries
- **Mount**: `/mnt/gluster` about 5 GB

Quick test: write on one node, read on another:
```bash
# swarm-01
echo "hello" | sudo tee /mnt/gluster/test.txt
# swarm-02
cat /mnt/gluster/test.txt
```

---

## 5. HA demonstrations

### Demo 1: every node has a full copy

```bash
# swarm-01
echo "hello from swarm-01" | sudo tee /mnt/gluster/demo.txt

# On each node, read the BRICK (the raw disk) directly, not the mount:
sudo cat /data/glusterfs/brick1/gv0/demo.txt
```
**Point to make:** the same file is physically stored on all three disks.

> Read bricks to look, but never write to them directly. Always write through `/mnt/gluster`.

### Demo 2: lose a node, keep the data

Simulate a failure on **swarm-03**, either by powering off the VM or by running:
```bash
sudo systemctl stop glusterd
sudo pkill glusterfsd
```

On **swarm-01**:
```bash
cat /mnt/gluster/demo.txt                                          # still readable
echo "written while swarm-03 was down" | sudo tee /mnt/gluster/outage.txt   # still writable
sudo gluster volume status gv0          # swarm-03 brick: Online = N
sudo gluster volume heal gv0 info       # outage.txt is waiting to be healed onto swarm-03
```
**Point to make:** with one node down, data stays available for reading and writing.

### Demo 3: self-heal

Bring **swarm-03** back by starting the VM, or with `sudo systemctl start glusterd`. Then:
```bash
sudo gluster volume heal gv0 info       # the pending count drops to 0 within seconds
```
On **swarm-03**:
```bash
sudo cat /data/glusterfs/brick1/gv0/outage.txt   # the file it missed is now there
```
**Point to make:** the node catches up automatically, with no manual copy.

### Demo 4: Swarm and GlusterFS together

```bash
# swarm-01
sudo mkdir -p /mnt/gluster/web
echo "<h1>Served from GlusterFS shared storage</h1>" | sudo tee /mnt/gluster/web/index.html

docker service create --name web --replicas 1 -p 8080:80 \
  --mount type=bind,src=/mnt/gluster/web,dst=/usr/share/nginx/html,ro \
  nginx:alpine

docker service ps web                   # note the node it runs on
curl http://10.10.10.211:8080           # page served (the routing mesh reaches it from any node)
```

Simulate a failure of the node running the container (for example swarm-02):
```bash
docker node update --availability drain swarm-02
docker service ps web                   # the task is rescheduled on another node
curl http://10.10.10.211:8080           # same page: the data was already there
docker node update --availability active swarm-02
```
**Point to make:** Swarm moves the **container**, and GlusterFS makes sure the **data** is already on the node it moves to.

Same thing in a stack file (`docker stack deploy -c web.yml web`):
```yaml
services:
  web:
    image: nginx:alpine
    ports: ["8080:80"]
    volumes:
      - /mnt/gluster/web:/usr/share/nginx/html:ro
    deploy:
      replicas: 2
```

### Demo 5 (bonus): quorum, and why 3 nodes

Stop GlusterFS on **two** nodes (swarm-02 and swarm-03), then on swarm-01:
```bash
cat /mnt/gluster/demo.txt                     # reads still work
echo test | sudo tee /mnt/gluster/x.txt       # fails: Read-only file system / Transport endpoint...
```
**Point to make:** with 1 of 3 bricks, there is no majority, so GlusterFS blocks writes rather than risk **split-brain**, where two sides each accept different writes. Swarm managers use the same majority rule (Raft): 3 managers tolerate 1 failure.

Restart the nodes, and writes work again.

Clean up after the demos:
```bash
docker service rm web
sudo rm -rf /mnt/gluster/web /mnt/gluster/*.txt
```

---

## 6. Useful commands

| Command | Purpose |
|---|---|
| `sudo gluster pool list` | Peers in the trusted pool |
| `sudo gluster peer status` | Peer connection state |
| `sudo gluster volume info gv0` | Volume layout and options |
| `sudo gluster volume status gv0` | Brick processes, ports, online state |
| `sudo gluster volume heal gv0 info` | Files waiting to be healed |
| `sudo gluster volume heal gv0 info split-brain` | Files in split-brain |
| `sudo gluster volume heal gv0` | Trigger a heal now |
| `sudo gluster volume get gv0 all \| grep quorum` | Show quorum settings |
| `df -h /mnt/gluster` | Mounted capacity |
| `sudo tail -f /var/log/glusterfs/mnt-gluster.log` | Client (mount) log |
| `sudo tail -f /var/log/glusterfs/glusterd.log` | Management daemon log |

---

## 7. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `peer probe: failed: Probe returned with Transport endpoint is not connected` | glusterd isn't running on the peer, or ports 24007-24008 are blocked. Check `systemctl status glusterd` and the firewall. |
| `volume create: failed: ... is already part of a volume` | The brick directory was used before. For a lab reset, see section 8. |
| `volume create: failed: Commit failed on localhost`; log shows `brickN.mount_dir not present` or `uuid does not match`; `gluster pool list` shows a peer under another name | Another `/etc/hosts` line with the same IP (for example `10.10.10.211 app.domain.lan`) comes before the swarm lines, so reverse lookup returns the wrong name. Run `prepare` again: it puts the nodes right after `localhost` and checks resolution. Then, since no volume exists yet, on every node run: `sudo systemctl stop glusterd; sudo rm -f /var/lib/glusterd/peers/*; sudo systemctl start glusterd`, clean the brick (section 8), and run `cluster` again. |
| `volume create: failed: Host swarm-0X is not in 'Peer in Cluster' state` | Wait a few seconds and check `gluster peer status`, then run `cluster` again. |
| Brick shows `Online: N` | The node is down or the brick disk isn't mounted. Run `findmnt /data/glusterfs/brick1`, then `sudo gluster volume start gv0 force`. |
| `/mnt/gluster` not mounted after reboot | Run `sudo mount /mnt/gluster` and check `journalctl -b \| grep -i gluster`. |
| `Transport endpoint is not connected` on `/mnt/gluster` | The client lost its bricks. Run `sudo umount -l /mnt/gluster && sudo mount /mnt/gluster`. |
| Script says the disk has a filesystem | That's the safety check. If you're sure, run `sudo FORCE=1 ./setup-glusterfs.sh prepare`. |

---

## 8. Reset the lab (destroys all data on the volume)

On **one** node:
```bash
sudo gluster --mode=script volume stop gv0
sudo gluster --mode=script volume delete gv0
sudo gluster peer detach swarm-02
sudo gluster peer detach swarm-03
```
On **every** node:
```bash
sudo umount /mnt/gluster
sudo sed -i '\#/mnt/gluster#d' /etc/fstab
sudo rm -rf /data/glusterfs/brick1/gv0     # removes the brick data and GlusterFS metadata
```
Then run Steps 1 to 3 again. Running `prepare` again is safe: the disk is already mounted, so it isn't reformatted, and the brick directory is recreated.

---

## 9. Files

| File | Purpose |
|---|---|
| `README.md` | This guide |
| `setup-glusterfs.sh` | Setup script: `prepare`, `cluster`, `mount`, `status` |
