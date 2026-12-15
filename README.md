# Voyager Station

A booth demo for ElixirConf. The BEAM node _is_ a space station: visitors scan a
QR code and a ship is docked for them on the spot - name and cargo picked by the
station, nothing to type - and that ship joins this application's supervision
tree as a named process. [Voyager](https://github.com/software-mansion/voyager),
attached to the node from a laptop next to the television, shows it as facts
about a live node. The concept and the reasoning are in
[docs/concept.md](docs/concept.md).

| Screen          | URL              |
| --------------- | ---------------- |
| Television      | `/tv`            |
| Leaderboard     | `/leaderboard`   |
| Visitor's phone | `/` docks and lands on `/ship` |
| Traffic panel (staff) | `/ops`, password |

## Deploying to a server

The single-machine alternative to GKE below. Needs a box with Docker, a domain with an A record pointing at it, and ports 80
and 443 open. Everything else is in `docker-compose.yml`.

```bash
git clone git@github.com:software-mansion-labs/voyager-demo.git && cd voyager-demo
cp .env.example .env
```

Fill in `.env`:

| Variable          | Value                                                              |
| ----------------- | ------------------------------------------------------------------ |
| `PHX_HOST`        | the domain the phones will reach; it goes into the QR code as well |
| `SECRET_KEY_BASE` | `openssl rand -base64 48`                                          |
| `STATION_COOKIE`  | any private string; Voyager needs it to attach                     |
| `STATION_OPS_PASSWORD` | guards the traffic panel at `/ops`; username is `ops`         |
| `EPMD_PORT`       | leave `4369` unless the host runs its own Erlang                   |

Then:

```bash
docker compose up -d --build
```

Caddy answers on 80/443 with a Let's Encrypt certificate for `PHX_HOST` and
proxies to the station. The leaderboard survives redeploys in the `leaderboard`
volume. Redeploy with `git pull && docker compose up -d --build`; `up` alone
does not rebuild the image.

Check: `docker compose ps` shows `healthy`, `https://<PHX_HOST>/tv` opens and
the QR code on it leads to `https://<PHX_HOST>/`.

Two things the release insists on, in case the stack runs behind a different
reverse proxy than the bundled Caddy:

- **TLS is not optional.** `force_ssl` is compiled in, so the proxy has to
  terminate TLS and pass `X-Forwarded-Proto: https`. Without it every host but
  `localhost` redirects in a loop.
- **Open the pages through `PHX_HOST`.** LiveView rejects a websocket from any
  other origin, which shows up as "Attempting to reconnect" on the page. The
  proxy also has to pass the `Upgrade` and `Connection` headers.

## Deploying to GKE

The manifests are in `k8s/gke/`: one pod with a disk for the leaderboard, a
Google load balancer and a Google-managed certificate. The pod is pinned to
one replica and two CPUs, and the comments in the files say why.

Once, in this order - the certificate is only issued after the hostname
resolves to the load balancer's address, and that can take hours:

```bash
PROJECT=my-project REGION=europe-central2 ZONE=europe-central2-a
gcloud config set project $PROJECT
gcloud services enable container.googleapis.com artifactregistry.googleapis.com

# 1. An address, and a DNS A record for the hostname pointing at it.
gcloud compute addresses create station-ip --global
gcloud compute addresses describe station-ip --global --format='value(address)'

# 2. A cluster: one node with CPUs of its own, so the timings hold still.
gcloud container clusters create station --zone $ZONE --num-nodes 1 --machine-type n2-standard-4
gcloud container clusters get-credentials station --zone $ZONE

# 3. The image. The cluster is amd64 whatever the laptop is.
gcloud artifacts repositories create station --repository-format=docker --location=$REGION
gcloud auth configure-docker $REGION-docker.pkg.dev
docker buildx build --platform linux/amd64 --push \
  -t $REGION-docker.pkg.dev/$PROJECT/station/station:1 .

# 4. The secrets. The cookie is what Voyager attaches with.
kubectl create namespace station
kubectl -n station create secret generic station-env \
  --from-literal=SECRET_KEY_BASE="$(openssl rand -base64 48)" \
  --from-literal=STATION_COOKIE="$(openssl rand -hex 16)" \
  --from-literal=STATION_OPS_PASSWORD="$(openssl rand -base64 18)"
```

Put the image (`newName`, `newTag`) into `k8s/gke/kustomization.yaml` and the
hostname in place of `station.example.com` (three lines, in `station.yaml` and
`ingress.yaml`). Then, and for every later deploy after pushing a new tag:

```bash
kubectl apply -k k8s/gke
```

Check, in the order things come up:

```bash
kubectl -n station get pods                            # 1/1 Running
kubectl -n station get ingress station                 # has the reserved address
kubectl -n station get managedcertificate station      # Active, eventually
kubectl -n station exec deploy/station -- bin/station rpc "IO.inspect(System.schedulers_online())"   # 2
kubectl -n station exec deploy/station -- bin/station rpc "Station.Calibrate.run()"
```

The last one prints what an inspection costs on that machine. The numbers in
`config/config.exs` were tuned on a laptop; if `rush` does not sit above 100%
there, change them and push a new image. To read the secrets back:
`kubectl -n station get secret station-env -o jsonpath='{.data.STATION_COOKIE}' | base64 -d`.

Voyager attaches through a tunnel into the pod; the node's distribution ports
are not on any Service:

```bash
kubectl -n station port-forward deploy/station 4369:4369 9100:9100
```

then **Direct**, `station@127.0.0.1`, `--name`, the cookie. Port 4369 has to
be free on the laptop: a local Erlang or Elixir node keeps `epmd` on it
(`epmd -names` lists them; stop them, then `epmd -kill`). For **SSH Tunnel**
instead, see `k8s/gke/sshd.yaml`. Two people attaching at once each run their
own forward and need different names under **Settings → Distribution**; see
[docs/walkthrough.md](docs/walkthrough.md).

## Attaching Voyager to the server

EPMD and one fixed distribution port are published on the server's loopback
only. From the laptop, tunnel both and attach to `station@127.0.0.1` with
`STATION_COOKIE`:

```bash
ssh -N -L 4369:127.0.0.1:4369 -L 9100:127.0.0.1:9100 user@<server>
```

If the laptop runs its own Erlang, port 4369 is taken locally; set `EPMD_PORT`
on the server and tunnel that port instead.

## Running it locally

```bash
mix setup
iex --name station@127.0.0.1 --cookie station -S mix phx.server
```

The television is at `http://localhost:4000/tv` and the panel at `/ops`
(`ops` / `ops`). The name and the cookie are what make it a node Voyager can
attach to: **Direct**, `station@127.0.0.1`, `--name`, cookie `station`.

## Showing Voyager

`/ops` carries the scripts: five scenarios, one press each, with the Voyager
tab to open and what to see there, plus two that need no preset - ETS tables
and asking a coding agent. Between them they cover Node Info, the supervision
tree, processes, ETS, tracing and the MCP server.
[docs/walkthrough.md](docs/walkthrough.md) is the long version: what to expect
at every step, two people attached at once, prompts for the agent and a
checklist for a full pass.

For the agent, turn on Voyager's MCP server under **Settings → MCP Server** and
add it to the agent from the same page. The agent connects, inspects and traces
through Voyager; a cookie or a tracing session it asks for is confirmed in the
Voyager window, never in the chat.

The tracing story is the flaky scanner: `OpsPanel.set_scanner_fault(50)` makes
every second inspection raise at the end and get done again. Nothing is lost
and nothing looks wrong in Processes - the clerk's queue just grows - until a
tracing session on `Station.Cargo.inspect_container/1` shows the exceptions.

## The staff's switches

One switch has a page: simulated traffic, at `/ops` behind `STATION_OPS_PASSWORD`
(username `ops`), because it is the one that gets turned every time the aisle
fills or empties. Everything else lives in `Station.OpsPanel` and is flipped
from a shell on the node:

```bash
docker compose exec station bin/station remote
```

| Call                                            | What it is for                                        |
| ----------------------------------------------- | ----------------------------------------------------- |
| `OpsPanel.set_traffic(:normal)`                 | simulated visitors for a quiet aisle - see below      |
| `OpsPanel.set_clerks(8)`                        | how many clerks inspect, up to 8; `1` is the bottleneck demo, more is its fix (also on `/ops`) |
| `OpsPanel.set_scanner_fault(50)`                | percent of inspections that misread and are done again, up to 50; `0` mends it (also on `/ops`) |
| `OpsPanel.set_haulers(12)` or `set_hauler_boost(4)` | the producer/consumer demo, and its fix (also on `/ops`) |
| `OpsPanel.set_show_qr(false)`                   | take the QR codes off the television (also on `/ops`)  |
| `OpsPanel.set_freighter_interval(1000)`         | ms between a freighter's containers (also on `/ops`)   |
| `OpsPanel.set_hauler_interval(600)`             | ms between a hauler's pickups (also on `/ops`)         |
| `DockingBay.remove(:ship_amber_falcon)`         | kick one ship off the station                         |
| `OpsPanel.restart_warehouse()`                  | shows a supervisor restart: cargo dies, ETS survives  |
| `OpsPanel.clear_warehouse()`                    | empty the shelf, the queue and the clerks' queues (also on `/ops`) |
| `OpsPanel.reset_station()`                      | undock everyone, empty the shelves; the fleet stays   |
| `OpsPanel.reset_leaderboard()`                  | start a day from zero                                 |
| `OpsPanel.reset_hauled()`                       | HAULED on the television back to zero (also on `/ops`) |

### Simulated visitors

Traffic is off by default: an empty aisle is a station at zero. When nobody is
scanning, `/ops` (or `OpsPanel.set_traffic/1`) puts freighters on duty - robot ships that
dock, send cargo to the warehouse at a steady tap and take on a fresh load when
they run dry, exactly like a visitor with a timer for a thumb. They show up in
the supervision tree as `freighter_01`, `freighter_02`, ... under
`Station.FreighterLine`, fly on the television next to the real ships, and
never score on the leaderboard.

| Call                           | Freighters |
| ------------------------------ | ---------- |
| `OpsPanel.set_traffic(:off)`   | 0          |
| `OpsPanel.set_traffic(:quiet)` | 2          |
| `OpsPanel.set_traffic(:normal)`| 4          |
| `OpsPanel.set_traffic(:rush)`  | 8          |
| `OpsPanel.set_traffic(6)`      | any number up to the ship cap |

Freighters never take a berth from a person: the live ship cap counts visitors
only. With **yield to visitors** on (the default), every visitor who docks sends
one freighter home and gets it back when they leave, so `rush` means eight
ships on the screen whoever they are. Turn yield off to keep the freighters and
let visitors come on top; `UNDOCK ALL FREIGHTERS NOW` on the panel is
`set_traffic(:off)`. Unlike visitors, freighters do not divide the inspection
cost, so the count is the load: `quiet` idles at about 50% of one clerk,
`normal` sits on the line, `rush` congests the warehouse without a single visitor.
The levels, the pace and the yield default live in the tuning block of
`config/config.exs`.
