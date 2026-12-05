# Docker networking across two machines

CO3094 lab, week 3. A Flask app runs on machine A and talks to Redis on machine B in three different ways: port mapping, Docker Swarm overlay and SSH tunnel.

## Layout

```text
setup.sh        install Docker and open firewall ports (Fedora)
Makefile        shortcuts (make help)
app/            Flask app: /ping, /counter, /redis-ping
method/         portmap/, overlay/, ssh-tunnel/
benchmark/      bench.sh, results in benchmark/results/
security/       scan.sh (nmap), capture.sh (tcpdump)
monitoring/     cAdvisor, Prometheus, Grafana
```

## Setup (both machines)

Copy this folder to both machines, which must be on the same network. Then run:

```bash
./setup.sh
```

Log out and back in so that `docker` works without `sudo`. Find each IP with `ip -4 -br addr`, then set the variables:

```bash
export A_IP=192.168.1.10 B_IP=192.168.1.20 B_USER=user_on_b
```

Run all `make` commands from the project root. The `[A]` and `[B]` tags show which machine to use.

## Methods

Run one method at a time, since they share port 8000 and container names. Take the current one down on both machines before starting another.

### Port mapping

```bash
make portmap-b          # [B]
make portmap-a          # [A]
make test               # [A] all three endpoints return 200
make portmap-down-a     # [A] when finished
make portmap-down-b     # [B] when finished
```

### Overlay (Docker Swarm)

```bash
make swarm-init         # [A] prints a "docker swarm join" command
                        # [B] run that command
make overlay-up         # [A]
make overlay-status     # [A] wait until every service shows 1/1
make test               # [A]
make overlay-down       # [A] when finished
```

To leave the swarm, run `docker swarm leave` on B and `docker swarm leave --force` on A.

### SSH tunnel

```bash
ssh-copy-id "$B_USER@$B_IP"   # [A] once; run ssh-keygen first if you have no key
make ssh-b                    # [B]
make ssh-a                    # [A] opens the tunnel and starts the app
make test                     # [A]
make ssh-down-a               # [A] when finished
make ssh-down-b               # [B] when finished
```

## Benchmark

With a method running, on machine A (`M` is `portmap`, `overlay` or `ssh-tunnel`):

```bash
make bench M=portmap
```

Details go to `benchmark/results/<method>.txt` (overwritten each run) and one row is appended to `benchmark/results/summary.csv`. Parameters can be changed, for example `N=500 DUR=30 UDP_BW=100M make bench M=portmap`.

| Metric | portmap | overlay | ssh-tunnel |
|---|---|---|---|
| Ping | host B | Redis task, plus underlay | underlay only |
| App latency | `/ping`, `/redis-ping` | same | same |
| TCP throughput | `B_IP:5201` | `tasks.iperf` | `127.0.0.1:15201` |
| UDP loss | iperf3 | iperf3 | N/A (TCP only) |
| TCP retransmits | iperf3 | iperf3 | host-wide counter |
| Stability | failure rate, avg/p95/max | same | same |
| Resources | `docker stats`, host CPU | same | plus `ssh` CPU and memory |

Notes:

- Use `/redis-ping` to compare latency across all three methods.
- `N/A` means the value could not be measured; the reason is in the `.txt` file.
- UDP tests need both 5201/tcp and 5201/udp. Use the same `UDP_BW` for every method.
- For resource usage on B, run `docker stats --no-stream` there during the test.

## Security tests

Only scan machines that belong to your group. Redis has no password in this lab, so keep it on a trusted network and remove it afterwards.

```bash
make scan M=portmap       # [A]
make capture M=portmap    # [A]
```

Output is saved in `security/results/`. Port mapping and overlay should show the `INCR` command in plain text. With the SSH tunnel it should be visible on loopback only.

To compare with an encrypted overlay, keep the plain results first, then redeploy:

```bash
cp -r security/results security/results-plain
make overlay-down
make overlay-encrypted
make capture M=overlay
```

## Monitoring

```bash
cp monitoring/.env.example monitoring/.env   # [A] set GRAFANA_PASSWORD
make mon-up                                  # [A]
make mon-b                                   # [B] cAdvisor only
```

To collect metrics from B, replace the contents of `monitoring/prometheus/targets/machineB.yml` on A with:

```yaml
- targets: ["192.168.1.20:8080"]
  labels:
    machine: B
```

- Grafana: `http://<A_IP>:3000`, dashboard "Netlab - Containers"
- Prometheus targets: `http://<A_IP>:9091/targets` (9090 is taken by Cockpit on Fedora Server)
- cAdvisor: port 8080

With the SSH tunnel the app uses host networking, so its network graphs may be empty or show host-wide traffic.

## Failure demo

1. On A, run `make load` in one terminal and `make logs` in another (add `M=overlay` for overlay).
2. Wait about a minute to get a baseline in Grafana.
3. Stop Redis: `docker stop netlab-redis` on B, or `docker service scale netlab_redis=0` on A for overlay.
4. Requests now return 503, the app logs show Redis errors, and the Grafana panels for Redis stop updating.
5. Restore it with `docker start netlab-redis` on B, or `docker service scale netlab_redis=1` on A.

## Troubleshooting

| Symptom | Check |
|---|---|
| `/counter` returns 503 | Redis is running on B, `B_IP` is correct, the tunnel is open |
| Swarm service stuck at `0/1` | B has joined; ports 2377/tcp, 7946/tcp+udp, 4789/udp are open |
| Large transfers hang on overlay | The MTU of the physical or VM network is below 1500 |
| `port is already allocated` | The previous method is still running |
| UDP result is N/A | 5201/udp is open on B and iperf3 is not busy |
| Grafana has no data | `docker logs netlab-cadvisor` and the Prometheus targets page |
