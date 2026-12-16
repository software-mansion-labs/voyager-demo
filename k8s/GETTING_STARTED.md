# Getting started on the voyager-demo cluster

Everything runs in the cluster owner's Google Cloud project. You need no Google Cloud account of your own,
no project and no billing, only a Google account. Details and troubleshooting are in [README.md](README.md).

## 1. Get access (once)

1. Use a Google account. Your work email usually is one already. If it is not, create one at
   https://accounts.google.com/signup → **Use your existing email** (no Gmail, no card).
2. Send that email to the cluster owner. They grant you **Kubernetes Engine Admin** and **Editor** on
   project `meta-fulcrum-516610-s1`.

## 2. Install the tools (once, macOS)

```sh
brew install --cask gcloud-cli
brew install kubectl helm
gcloud components install gke-gcloud-auth-plugin
echo 'source "$(brew --prefix)/share/google-cloud-sdk/path.zsh.inc"' >> ~/.zshrc && exec zsh
```

## 3. Log in and connect kubectl (once)

```sh
gcloud auth login                                    # browser opens: sign in with the email from step 1
gcloud config set project meta-fulcrum-516610-s1
gcloud container clusters get-credentials voyager-test --zone europe-central2-a
kubectl get pods -A -l app=station -o wide          # works = you are in
```

## 4. Everyday commands

Namespaces: `station`, `station-secure`, `station-sshd` (see the table in README.md).

```sh
NS=station
kubectl -n $NS get pods -o wide                                   # what runs, pod IPs
kubectl -n $NS logs deploy/station -c station -f                  # follow logs
kubectl -n $NS exec -it deploy/station -c station -- bin/station remote   # IEx on the node
kubectl -n $NS get secret station -o jsonpath='{.data.STATION_OPS_PASSWORD}' | base64 -d   # /ops password
```

## 5. Deploy a new version

From a clean checkout of the commit you want (the build uploads your local files):

```sh
TAG=$(git rev-parse --short HEAD)
IMAGE=europe-central2-docker.pkg.dev/meta-fulcrum-516610-s1/voyager/station:$TAG
gcloud builds submit . --region=europe-central2 --config=k8s/cloudbuild.yaml --substitutions=_IMAGE=$IMAGE
kubectl -n station      set image deploy/station station=$IMAGE
kubectl -n station-sshd set image deploy/station station=$IMAGE
kubectl -n station rollout status deploy/station
```

- Always use a new tag: rebuilding `:main` and restarting keeps the old image cached on the node.
- A deploy restarts the pod: game state and the leaderboard are lost.
- `station-secure` needs an image with `DNSCluster` started: see "Build and deploy" in README.md.

## 6. Connect Voyager

See "Connect (for the team)" in README.md: **Direct** over `kubectl port-forward` (any namespace), or
**SSH Tunnel** (send the owner your public SSH key first). Keep the cookie private: it gives full
control of the node, and the node gets the same over your Voyager.

## Don't

- Don't delete the cluster or uninstall Traefik/cert-manager without asking the owner.
- Don't commit secrets: they are created with `kubectl create secret`, never stored in the repo.
