# Amp self-hosted orbs on Agent Substrate

Runs [Amp's self-hosted orbs](https://ampcode.com/news/self-hosted-orbs) as
[Agent Substrate](https://github.com/kagent-dev/substrate) actors, on a
local kind cluster or on GKE. Tested with
kagent-dev/substrate **v1.1.0-alpha1**. Every pinned version is in [`versions.env`](versions.env);
[Bumping versions](#bumping-versions) says how to move them.

```mermaid
flowchart LR
  amp["ampcode.com<br/>jobs · threads · tunnel"]

  subgraph cluster["Kubernetes cluster"]
    subgraph ns["namespace amp-orbs"]
      provider["amp orb provider<br/>dispatch.sh · kubectl-ate"]
      subgraph pool["WorkerPool amp-orbs (gVisor)"]
        orb["orb actor<br/>orbd → amp orb bootstrap"]
      end
    end
    subgraph ate["ate-system (Agent Substrate)"]
      api["ate-api<br/>actors · tags · egress policies"]
      router["atenet-router"]
      egress["atenet-egress<br/>TLS passthrough"]
      s3[("RustFS<br/>snapshots")]
    end
  end

  provider -- "poll jobs (HTTPS, outbound)" --> amp
  provider -- "create · suspend · tag · delete" --> api
  provider -- "POST /bootstrap {token}" --> router
  router -- "resume + route" --> orb
  orb -- "all TCP" --> egress
  egress -- "WSS (outbound)" --> amp
  orb -. "snapshot on pause" .-> s3
```

| Amp operation | Substrate |
|---|---|
| `spawn` | create the actor if missing (from the `ORB_SNAPSHOT_ID` tag if there is one, else the template's golden snapshot), create its egress policy, POST the token to orbd through `atenet-router`, which resumes a suspended actor (~0.2s) |
| `pause` | `suspend` synchronously (memory snapshot: disk, memory, processes, in the bucket before pause returns); with `ORB_SNAPSHOT_ID`, tag the snapshot |
| `delete` | `delete actor --any-state` |

## Layout

- `orb-image/`: the orb image (amd64 and arm64; Amp's is amd64 only) and
  `orbd`, its entrypoint: substrate has no exec, so orbd takes the
  bootstrap token over HTTP and supervises `amp orb bootstrap`.
  `GET /diag` prints a fixed set of sandbox facts.
- `provider-image/`: `amp orb provider` + `dispatch.sh` (lifecycle) +
  `setup.sh` (init: template, golden snapshot) + `kubectl-ate`, compiled
  in the Dockerfile from kagent-dev/substrate at `SUBSTRATE_VERSION`
  (the client has to match the server).
- `versions.env`: the Substrate release, and the Go and Ubuntu base
  images. The Amp CLI is not pinned: every build takes the latest.
- `deploy/`: the `amp-orbs` namespace, the egress policy, the provider
  manifest template, and per Substrate series (`substrate/v1.1`) the
  WorkerPool (a kind and a GKE variant), the actor template and the
  access policy.
- `cluster/`: a kind cluster with a local registry and Substrate installed
  from its published Helm charts (`up.sh`, `down.sh`, kind config, chart
  values); `cluster/gke/` does the same on an existing GKE cluster, with
  the images in Artifact Registry (`up.sh`, `down.sh`, chart values).
  `cluster/lib.sh` is the install sequence both share.
- `build.sh`: puts both images into the registry the cluster pulls from
  (the local one, or Artifact Registry with `IMAGE_REGISTRY`, built there by
  Cloud Build from `cloudbuild.yaml`), from source or pulled from GHCR,
  for the Substrate version the cluster runs, and records their digests and
  the Amp CLI version in `.images`.
- `deploy.sh`: renders the provider manifest with those digests and a
  template name derived from them (templates are immutable), creates the
  token Secret and applies everything.
- `.github/workflows/images.yaml`: builds both images for linux/amd64 and
  linux/arm64 on every push to `main`, tag and weekly (new Amp CLI), and
  publishes `ghcr.io/paurosello/amporbs/orb` tagged `main`, `sha-<commit>`
  and the release version, and `.../provider` with the same tags suffixed
  `-substrate-<version>` for the Substrate in `versions.env`.
- `hack/check-versions.sh`: compares the pins, and the Amp CLI in the
  last build, with the latest upstream releases.
- `docs/`: `architecture.html` (the architecture page) and
  `kagent-feature-request.md` (what kagent would need to host orbs).

## Run it on kind

Needs docker, kind, kubectl, helm and go, and an Amp workspace where you
can add a Custom Orb Provider. Docker needs about 15 GB of free disk:
snapshots live on the node, and uploads fail (S3 503) when it fills up.
With many kind clusters on one Docker VM, pods can crash with "too many
open files" (inotify instances); rerun `cluster/up.sh` once they recover,
or raise `fs.inotify.max_user_instances` in the VM.

1. `cluster/up.sh` creates the kind cluster `amp-orbs` and the registry
   `kind-registry` (127.0.0.1:5001), and installs Substrate: CRDs, the pod
   certificate controller, the CA and JWT pools and PostgreSQL (with
   substrate's own `ate-setup` and `hack/install-postgres.sh`, from a
   pinned checkout), the substrate chart, then the `amp-orbs` WorkerPool,
   atespace and access policy.
2. `./build.sh` builds both images into the registry. Or, after
   `docker login ghcr.io`, `IMAGE_SOURCE=ghcr ./build.sh` takes the ones CI
   published (`IMAGE_TAG=sha-<commit>` pins a build). The GHCR packages
   are private and Substrate cannot pull with credentials, so build.sh
   pulls them with your login and pushes them to the local registry.
3. In Amp, workspace settings → **Custom Orb Providers** → add one, and put
   its token in `.env` (ignored by git): `AMP_ORB_PROVIDER_TOKEN=aop_live_…`.
   Under **Orbs**, turn on **Orb Saver Mode**: otherwise opening a thread
   wakes its orb, and idle orbs never stay paused. Self-hosted orb providers
   must be enabled for the workspace, or Amp reports the provider as not
   available.
4. `./deploy.sh`
5. In ampcode.com, new thread → **Orb** → **Self-Hosted** → this provider.

`cluster/down.sh` deletes the cluster.

Watch it:

```sh
kubectl --context kind-amp-orbs -n amp-orbs logs deploy/amp-orb-provider -f
kubectl ate --context kind-amp-orbs get actors -a amp-orbs
kubectl ate --context kind-amp-orbs logs actor <amp-…> -a amp-orbs -f
```

`kubectl ate` is the plugin from kagent-dev/substrate; `cluster/up.sh`
builds it as `.cache/bin/kubectl-ate-<version>`.

## Run it on GKE

Needs gcloud (with `gke-gcloud-auth-plugin`), kubectl, helm, jq and go, a
Google Cloud project where you can create clusters and Artifact Registry
repositories and run Cloud Build, and the Amp workspace as above. No local
docker: Cloud Build builds the images on amd64, the nodes' architecture.
(Emulated amd64 builds on an Arm Mac fail: the Amp CLI and Ubuntu's `gyp`
package both crash under qemu.)

1. A GKE cluster on 1.37 or later (Substrate's pod certificate APIs are
   served by default from there). For example, three `c3-standard-4` nodes
   in one zone:

   ```sh
   gcloud container clusters create amp-orbs --location europe-west1-b \
     --release-channel regular --cluster-version 1.37 \
     --machine-type c3-standard-4 --num-nodes 3 --disk-size 200
   gcloud container clusters get-credentials amp-orbs --location europe-west1-b
   ```

2. `LOCATION=europe-west1-b cluster/gke/up.sh` (`CLUSTER`, `PROJECT_ID`,
   `REGISTRY` and `KUBE_CONTEXT` have defaults; the script's header lists
   them) creates the Artifact Registry repository and lets the nodes' service
   account pull from it, then installs Substrate like `cluster/up.sh` with
   `cluster/gke/substrate-values.yaml`: snapshots in the chart's in-cluster
   RustFS on a 100Gi disk, images pulled with the node's identity, and the
   `amp-orbs` WorkerPool from `deploy/substrate/v1.1/workerpool-gke.yaml`
   (2 CPU / 4608Mi per worker, for a 4Gi orb). It ends by printing the next two commands for
   its cluster.
3. `IMAGE_REGISTRY=europe-west1-docker.pkg.dev/<project>/amp-orbs
   KUBE_CONTEXT=<context> ./build.sh` submits each image's directory to
   Cloud Build with `cloudbuild.yaml`, which builds it and pushes it to the
   repository; build.sh records the digests Cloud Build reports.
4. The provider token in `.env`, as above.
5. `KUBE_CONTEXT=<context> ./deploy.sh`
6. In ampcode.com, new thread → **Orb** → **Self-Hosted** → this provider.

`cluster/gke/down.sh` removes everything from the cluster, snapshots
included, and keeps the cluster and the repository;
`DELETE_CLOUD=1 cluster/gke/down.sh` also deletes the repository. Then
`gcloud container clusters delete amp-orbs --location europe-west1-b`.

Watch it with the same commands as on kind, with `--context <context>`.

What differs from kind:

- **Images.** atelet pulls through the node's kubelet credential provider
  (`atelet.imageCredentialProviderConfig`), so the template needs no pull
  secret. `cluster/gke/up.sh` grants the nodes' service account
  `roles/artifactregistry.reader` on the repository, or, when you may not
  set IAM on it, checks that a project role of theirs (editor, viewer, an
  Artifact Registry role) already covers it.
- **Storage.** Snapshots stay in the cluster, in RustFS on a persistent
  disk, as on kind; PostgreSQL keeps upstream's 500Gi disk
  (`hack/install-postgres.sh` without `--kind`). Substrate's own GKE setup
  puts snapshots in a GCS bucket instead (`rustfs.enabled=false`,
  `ateApi.snapshotLocation=gs://…`, `atelet.storageBackend=gcs`, a transfer
  service account that ate-api impersonates with per-actor tokens, and the
  IAM bindings `tools/setup-gcp` in kagent-dev/substrate documents); the
  repo does not do that, so the only cloud resource besides the cluster is
  the registry.
- **gVisor.** No GKE Sandbox node pool: the chart's `SandboxConfig` points
  atelet at the gVisor release tarball, and the workers run `runsc`
  themselves on ordinary Container-Optimized OS nodes.

## Things Substrate forced

- **Own orb image.** gVisor on an arm64 node can't run Amp's amd64-only
  image, so this repo builds one for both architectures.
- **Image pulls.** atelet pulls actor images itself, over HTTPS unless the
  ref is `localhost`. The template names `localhost:5001/...`, and
  `cluster/substrate-values.yaml` sets atelet's
  `--localhost-registry-replacement=kind-registry:5000`. On GKE, `build.sh`
  pushes to Artifact Registry and atelet pulls with the node's identity
  through the kubelet credential provider (`cluster/gke/substrate-values.yaml`).
- **Orbs run as root.** Substrate starts every actor process as uid 0
  whatever the image's `USER` (`internal/ocispec/ocispec.go:94`), unpacks
  layers without ownership or setuid bits, and a process that switches to
  uid 1000 cannot exec anything, so Amp's `user` cannot work. orbd runs the
  bootstrap as root in `/home/user` (`ORBD_RUN_AS=root`); `sudo` works
  for root with SETUID/SETGID, which the template grants with the rest of
  Docker's default capabilities (substrate's default is only KILL,
  NET_BIND_SERVICE, AUDIT_WRITE).
- **Egress.** Substrate refuses WebSocket on intercepted HTTPS, and orbs
  keep WSS to `ampcode.com` / `tunnel.ampcode.com`, so the policy uses
  `tlsPassthrough` (not decrypted, no MITM CA to trust) for every host,
  plus plain HTTP on port 80. Narrow `deploy/egress-policy.yaml` to lock
  orbs down. The policy belongs to the actor:
  `kubectl ate get egress-policy <actor> -a amp-orbs` shows it.
- **Authorization.** ate-api authorizes every call. `cluster/up.sh`
  creates the `amp-orbs` atespace as the release's bootstrap owner and
  grants the provider's ServiceAccount `editor` on it
  (`deploy/substrate/v1.1/access-policy.yaml`), nothing global. ate-system
  also denies ingress except from namespaces labeled
  `ate.dev/api-access=true`, which `deploy/00-namespace.yaml` sets.
- **Durable pause.** Suspends are asynchronous by default and a
  snapshot that is still local can't be tagged, so `dispatch.sh` suspends
  with `--mode sync`.
- **Capacity.** An actor takes a whole worker: the `amp-orbs` WorkerPool's
  `replicas` (2) is the number of orbs running at once; paused orbs only
  cost snapshot storage. The cluster scripts own the WorkerPool (the kind
  one keeps requests low, the GKE one requests what an orb is promised);
  edit it and rerun `cluster/up.sh` or `cluster/gke/up.sh`.

## Bumping versions

Start with what is behind:

```sh
hack/check-versions.sh
```

**Amp CLI.** Nothing to edit. `./build.sh && ./deploy.sh` bakes in the
latest release, and CI's weekly run republishes the GHCR images with it.
A new orb image gets a new actor template and golden snapshot; running
orbs keep theirs.

**Go or Ubuntu.** Change `GO_VERSION` or `UBUNTU_VERSION` in
`versions.env`, then `./build.sh && ./deploy.sh`.

**Substrate.** Releases so far have changed the API, the CRD storage
versions and the snapshot metadata without migrating them, so a cluster is
not upgraded in place: it is recreated, and suspended orbs are lost (Amp
starts the next turn of those threads in a fresh orb). `cluster/up.sh`
refuses to run against a cluster on another release.

1. Read the release notes and the "Upgrading" notes in the chart's README
   for every release in between. `cluster/up.sh` clones each release into
   `.cache/substrate-<version>`, so you can diff the old and the new one.
2. Set `SUBSTRATE_VERSION` in `versions.env`. For a new `vX.Y` series,
   `git mv deploy/substrate/<old> deploy/substrate/vX.Y`: the repo
   supports one series at a time.
3. Check what this repo uses against the new release:

   | This repo | Compare with, in the substrate checkout |
   |---|---|
   | `deploy/substrate/<series>/workerpool.yaml`, `workerpool-gke.yaml` | `charts/substrate-crds/templates/ate.dev_workerpools.yaml` |
   | `deploy/substrate/<series>/orb-template.yaml`, `access-policy.yaml`, `deploy/egress-policy.yaml` | `api/ateapi/v1/ateapi.proto`, `docs/reference/api-guide.md` |
   | `provider-image/dispatch.sh`, `setup.sh` (kubectl-ate flags, states, errors) | `cmd/kubectl-ate/internal/cmd/` |
   | `cluster/substrate-values.yaml`, `cluster/gke/substrate-values.yaml` | `charts/substrate/values.yaml` |
   | `cluster/lib.sh` (ate-setup steps, PostgreSQL) | `cmd/ate-setup/commands.md`, `hack/install-postgres.sh` |
   | `cluster/kind-config.yaml` | `hack/create-kind-cluster.sh` |

4. Recreate and deploy:

   ```sh
   cluster/down.sh && cluster/up.sh && ./build.sh && ./deploy.sh
   ```

5. Verify with a real thread: spawn an orb from Amp, let it pause, send
   another message so it resumes, and check the provider log.
6. Update the "Tested with" line above and commit. CI publishes the
   provider image tagged `-substrate-<version>`, which
   `IMAGE_SOURCE=ghcr ./build.sh` needs.

For example, v0.6.0-alpha3 to v0.7.0-alpha1 moved the WorkerPool to
`ate.dev/v1`, changed actor template limits to `cpuMillicores` and
`memoryBytes`, made the template's snapshot `storageLocation` a preview
field (snapshots now go under ate-api's cluster-wide location), and
removed `--any-state` from `kubectl ate delete actor`, which deletes in
any state.

v0.7.0-alpha1 to v1.1.0-alpha1 made atenet-router mTLS-only with an
allow-list of client SPIFFE IDs (the provider now mounts a pod certificate,
and `atenetRouter.ingressAllowedSPIFFEIDs` names it), stopped accepting
`NET_RAW` and `MKNOD` in a template's added capabilities, and made a
worker keep some of its memory limit for itself, so the pool's limit is
above the 4Gi an orb asks for. With every worker busy, the router now
holds a request for 60 seconds before it answers 503.
