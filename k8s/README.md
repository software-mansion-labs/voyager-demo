# voyager-demo on Kubernetes (GKE test cluster)

Test deployments for connecting Voyager to nodes in Kubernetes (VOY-414). Three variants of the
station run side by side in one GKE cluster:

| App | Namespace | URL | What it is |
| -- | -- | -- | -- |
| `station.yaml` | `station` | https://34-118-62-3.sslip.io | 1 replica, `station@<pod IP>`, no network policies |
| `station-secure.yaml` | `station-secure` | https://secure.34-118-62-3.sslip.io | 2 replicas clustered by `dns_cluster`, Pod Security "restricted", network policies, sticky sessions |
| `station-sshd.yaml` | `station-sshd` | https://sshd.34-118-62-3.sslip.io | 1 replica with a non-root `sshd` sidecar (port 2222), hardened like `station-secure` |

`station-secure-bastion.yaml` lets the `station-bastion` VM through `station-secure`'s network policy.
`sshd/` is the sidecar image. Every node uses distribution port 9100 and epmd on 4369.

| | |
| -- | -- |
| Project | `meta-fulcrum-516610-s1` |
| Cluster | `voyager-test`, zone `europe-central2-a` (one spot `e2-standard-2` node, Calico network policies) |
| Ingress | Traefik (load balancer `34.118.62.3`) + cert-manager (Let's Encrypt, `ClusterIssuer letsencrypt`) |
| Bastion VM | `station-bastion`, `voyager@34.118.111.158`, internal IP `10.186.0.5` |
| Images | `europe-central2-docker.pkg.dev/meta-fulcrum-516610-s1/voyager/{station,sshd}` |

## Connect (for the team)

### Once: get access

Ask the cluster owner to run, with your Google account:

```sh
gcloud projects add-iam-policy-binding meta-fulcrum-516610-s1 \
  --member=user:<you>@swmansion.com --role=roles/container.developer
```

For the SSH approaches, also send them your SSH public key (see "Adding a teammate's SSH key").

Then on your machine:

```sh
brew install --cask gcloud-cli && brew install kubectl
gcloud components install gke-gcloud-auth-plugin
echo 'source "$(brew --prefix)/share/google-cloud-sdk/path.zsh.inc"' >> ~/.zshrc && exec zsh
gcloud auth login
gcloud container clusters get-credentials voyager-test --zone europe-central2-a --project meta-fulcrum-516610-s1
kubectl get pods -A -l app=station -o wide
```

### Every time: find the node

Pod names and IPs change whenever a pod is replaced, so start here:

```sh
NS=station-secure            # or station, station-sshd
kubectl get pods -n "$NS" -l app=station -o wide
POD=<pod from the list>
kubectl exec -n "$NS" "$POD" -c station -- bin/station rpc 'IO.puts(node()); IO.puts(Node.get_cookie()); IO.inspect(:erl_epmd.names())'
POD_IP=$(kubectl get pod -n "$NS" "$POD" -o jsonpath='{.status.podIP}')
```

It prints the node name (`station@<pod IP>`, a long name), the cookie, and `{~c"station", 9100}`.

### Port-forward and Direct (any app)

Needs `sudo`. Remove the alias when you are done: while it exists, any real host with that IP is
unreachable from your machine.

```sh
sudo ifconfig lo0 alias "$POD_IP" netmask 255.255.255.255
kubectl port-forward -n "$NS" --address "$POD_IP" pod/"$POD" 4369:4369 9100:9100
# done: sudo ifconfig lo0 -alias "$POD_IP"
```

Voyager: **Direct**, node `station@<pod IP>`, long name, the cookie. Use `pod/`, not `deploy/`: with
two replicas `deploy/` may forward the other pod, and the node name will not match.

### SSH Tunnel through the bastion (`station-secure` only)

Voyager: **SSH Tunnel**, SSH Host `34.118.111.158`, port 22, user `voyager`, auth **key file**
(your private key) or **agent** after `ssh-add <your key>`, node `station@<pod IP>`, long name, the cookie.
Only `station-secure`'s network policy lets the bastion in.

### SSH Tunnel to the `sshd` sidecar (`station-sshd` only)

```sh
kubectl port-forward -n station-sshd deploy/station 2222:2222
```

Voyager: **SSH Tunnel**, SSH Host `127.0.0.1`, **SSH Port `2222`** (under Advanced; with 22 Voyager
logs in to your own Mac if Remote Login is on), user `voyager`, key file or agent, node
`station@<pod IP>`, long name, the cookie. Host key: `SHA256:kXWlXgQyLW3s9g65Q9LRI/oew5ZBVI8xGOgb4WZ0Rgg`.
`sshd` only forwards to ports 4369 and 9100.

### When it fails

| Symptom | Check |
| -- | -- |
| "Node unreachable" with Direct | The alias and `--address` are missing, or the forward stopped |
| "SSH authentication failed" | Agent auth with an empty agent (`ssh-add -l`): run `ssh-add`, or pick the key file. Your key is not on the bastion or in `sshd-authorized-keys` yet |
| "Unexpected response from remote epmd" | The SSH host cannot reach the pod: bastion used for a namespace other than `station-secure`, or an old pod IP |
| `gke-gcloud-auth-plugin not found` | The `path.zsh.inc` line is missing from `~/.zshrc` |
| It worked yesterday | The spot node was replaced or the pod restarted: find the node again |

## Adding a teammate's SSH key (cluster owner)

Bastion (appends; `add-metadata` replaces the whole `ssh-keys` value):

```sh
gcloud compute instances describe station-bastion --zone europe-central2-a \
  --format='value(metadata.items.ssh-keys)' > keys.txt
echo "voyager:<their public key>" >> keys.txt
gcloud compute instances add-metadata station-bastion --zone europe-central2-a --metadata-from-file ssh-keys=keys.txt
```

`station-sshd` (sshd reads the file on each login, no restart):

```sh
kubectl -n station-sshd get configmap sshd-authorized-keys -o jsonpath='{.data.authorized_keys}' > authorized_keys
echo "<their public key>" >> authorized_keys
kubectl -n station-sshd create configmap sshd-authorized-keys --from-file=authorized_keys --dry-run=client -o yaml | kubectl apply -f -
```

## Build and deploy (cluster owner)

Images build on Cloud Build (native amd64; a local build on Apple Silicon crashes the BEAM under emulation):

```sh
gcloud builds submit . --region=europe-central2 --config=k8s/cloudbuild.yaml \
  --substitutions=_IMAGE=europe-central2-docker.pkg.dev/meta-fulcrum-516610-s1/voyager/station:main
gcloud builds submit k8s/sshd --region=europe-central2 --config=k8s/cloudbuild.yaml \
  --substitutions=_IMAGE=europe-central2-docker.pkg.dev/meta-fulcrum-516610-s1/voyager/sshd:1
```

`station-secure` runs `station:main-dnscluster`: `main` plus the `DNSCluster` child that `phx.new`
generates, which `main` does not start. Without it the two replicas never join. Add to the children in
`lib/station/application.ex`, after `StationWeb.Telemetry`:

```elixir
{DNSCluster, query: Application.get_env(:station, :dns_cluster_query) || :ignore},
```

Cluster add-ons, once:

```sh
helm repo add traefik https://traefik.github.io/charts && helm repo add jetstack https://charts.jetstack.io
helm install traefik traefik/traefik -n traefik --create-namespace --wait
helm install cert-manager jetstack/cert-manager -n cert-manager --create-namespace --set crds.enabled=true --wait
```

Secrets are created by `kubectl`, never stored here. Per app namespace (create the namespace first:
`kubectl apply -f` the file's first document, or `kubectl create namespace station`):

```sh
kubectl -n <namespace> create secret generic station \
  --from-literal=SECRET_KEY_BASE="$(openssl rand -base64 48)" \
  --from-literal=STATION_OPS_PASSWORD="$(openssl rand -hex 6)" \
  --from-literal=STATION_COOKIE="$(openssl rand -hex 16)"
```

`station-sshd` also needs its host key and authorized keys:

```sh
ssh-keygen -q -t ed25519 -N '' -f ssh_host_ed25519_key
kubectl -n station-sshd create secret generic sshd-host-key --from-file=ssh_host_ed25519_key
kubectl -n station-sshd create configmap sshd-authorized-keys --from-file=authorized_keys=$HOME/.ssh/id_ed25519.pub
rm ssh_host_ed25519_key
```

Then `kubectl apply -f k8s/<app>.yaml`. The ops panel is `/ops`, user `ops`, password from the
`station` Secret. `PHX_HOST` and the Ingress hosts use the load balancer IP through sslip.io; change them
if the IP changes.

## Teardown (cluster owner)

About 7 cents an hour while it runs. In this order (Traefik first, or its load balancer can be left behind):

```sh
helm uninstall traefik -n traefik
gcloud compute instances delete station-bastion --zone europe-central2-a
gcloud container clusters delete voyager-test --zone europe-central2-a
gcloud artifacts repositories delete voyager --location europe-central2
```
