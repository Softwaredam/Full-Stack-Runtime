# Full Stack Runtime

**The problem.** Getting your own code running on Kubernetes normally takes
a Dockerfile, an image build, a registry, a pipeline and a rollout, even for
a one-line change. On many clusters you can't even do that: you have a
kubeconfig, but no registry push access, no SSH and no CI. That leaves AI
agents in particular able to build a full-stack app but unable to put it
live.

**The solution.** Full Stack Runtime installs once, with Helm, a fixed
runtime of stock public images, storage, routing and TLS for a frontend and
an optional Node.js backend (PostgreSQL is provided externally). After that,
deploying your app is copying files: `kubectl cp` for the frontend build and
the backend code, live within seconds. No image, no registry, no pipeline.
Helm is only needed again when the infrastructure changes. Immutable
runtime, mutable app.

Built for demos, prototypes, internal tools and early-stage apps; see
**When you need a real pipeline instead** for when to graduate.

This README is meant to be a complete, standalone operating manual — for a
human or an AI agent. Everything needed to stand up the runtime, deploy a
real application onto it, and know exactly what does and doesn't survive a
restart is below; nothing else needs to be read first. If you're an agent
asked to "spin up a demo full-stack app," **Quickstart** below is directly
executable.

## Architecture

| | Frontend | Backend (optional) |
| --- | --- | --- |
| Image | `nginxinc/nginx-unprivileged` (stock, unmodified) | `node:*-alpine` (stock, unmodified) |
| App code lives on | PVC named `frontend.name` | PVC named `<backend.name>-code` |
| Mounted at | `/usr/share/nginx/html` | `/app` |
| Process supervisor | nginx itself | `nodemon`, watching `/app` |
| Required entry point | any static files nginx can serve | `/app/index.js` — this exact filename |
| Port | `frontend.containerPort` (default `8080`) | `backend.containerPort` (default `3000`, read from `$PORT`) |

Also deployed: two Traefik `Ingress` objects (a plain-HTTP → HTTPS redirect,
and the TLS-terminating one — cert issued via cert-manager if
`ingress.tls.enabled`), one Traefik `Middleware` (`force-https`), a
`Service` per component, and a ConfigMap carrying the nginx config
(`files/default.conf` + `files/security-headers.conf`). `/api` (if the
backend is enabled) and `/` route off the same Ingress host. Full object
list in **Resources created** below.

Nothing in `templates/` needs editing to deploy a different app or site —
every site-specific value (hostname, image tags, resource limits, storage
class, replica counts, whether the backend exists at all, secret names)
lives in `values.yaml`.

## Requirements

- A Kubernetes cluster with the **Traefik** ingress controller (the chart's
  `Ingress` annotations and `Middleware` CRD are Traefik-specific).
- **cert-manager** with a `ClusterIssuer` already configured — only needed
  if `ingress.tls.enabled` (the default; set it `false` to skip both).
- A **StorageClass** that can satisfy `ReadWriteOnce` PVCs (`values.yaml`
  defaults assume one named `retain-local` — override
  `frontend.persistence.storageClassName` / `backend.persistence.storageClassName`
  to match your cluster; `kubectl get storageclass` lists what's available).
- `helm` 3.x and `kubectl`, both pointed at the target cluster (check with
  `kubectl config current-context`).

## Quickstart: deploy a demo full-stack app from nothing

The complete loop — runtime up, a trivial app running on it, verified
live — assuming nothing beyond `kubectl`/`helm` pointed at a cluster that
meets the requirements above.

### 1. Install the runtime

```bash
NAMESPACE=demo
RELEASE=demo
HOST=demo.<your-cluster-domain>   # must resolve to this cluster's Ingress

helm install "$RELEASE" . -n "$NAMESPACE" --create-namespace \
  --set ingress.host="$HOST" \
  --set backend.postgres.enabled=false   # this demo backend has no database
```

Without a checkout, install a released version straight from the registry instead of `.`:

```bash
helm install "$RELEASE" oci://ghcr.io/<owner>/charts/full-stack-runtime --version <version> \
  -n "$NAMESPACE" --create-namespace --set ingress.host="$HOST" --set backend.postgres.enabled=false
```

`<owner>` is this repository's GitHub owner in lower case; the versions are on the repository's Releases
page. See **Releasing the chart**.

If the cluster has no cert-manager/`ClusterIssuer`, also pass `--set
ingress.tls.enabled=false` or the Ingress will never get a certificate.

Both PVCs start **empty**: the frontend's `/` returns 404 and the backend
pod loops printing "waiting for code" until step 4. Expected, not a
failure — see **Persistence & lifecycle**.

### 2. Scaffold a minimal frontend

```bash
mkdir -p demo-app/frontend
cat > demo-app/frontend/index.html <<'EOF'
<!doctype html>
<html><body><h1>Hello from the Full Stack Runtime frontend</h1></body></html>
EOF
# nginx falls back to this exact filename for any path that isn't a real
# file on disk (see "SPA fallback filename" under Trade-offs) — for this
# single-page demo it's just a copy of index.html.
cp demo-app/frontend/index.html demo-app/frontend/index.csr.html
```

### 3. Scaffold a minimal backend

```bash
mkdir -p demo-app/backend
cat > demo-app/backend/package.json <<'EOF'
{
  "name": "demo-backend",
  "type": "module",
  "main": "index.js",
  "dependencies": {
    "express": "^4.19.2",
    "nodemon": "^3.1.4"
  }
}
EOF
cat > demo-app/backend/index.js <<'EOF'
import express from 'express';
const app = express();
// This exact path is hardcoded as the pod's readiness/liveness probe (see
// Trade-offs) — the backend never receives traffic without it.
app.get('/api/health', (_req, res) => res.sendStatus(200));
app.get('/api/hello', (_req, res) => res.json({ message: 'Hello from the backend' }));
const port = process.env.PORT || 3000;
app.listen(port, '0.0.0.0', () => console.log(`listening on ${port}`));
EOF
(cd demo-app/backend && npm install --omit=dev --omit=optional)
```

Two easy-to-miss requirements baked into that snippet:
- `nodemon` must be a regular `dependencies` entry, not `devDependencies` —
  a production install (`--omit=dev`) would otherwise strip the exact
  binary the pod's entrypoint runs (`/app/node_modules/.bin/nodemon`).
- The app must bind `0.0.0.0`, not `localhost` — the kubelet's readiness/
  liveness probes hit the pod's IP directly, not loopback.

### 4. Push both onto the running pods

```bash
FRONTEND_POD=$(kubectl get pod -n "$NAMESPACE" -l app=frontend -o jsonpath='{.items[0].metadata.name}')
BACKEND_POD=$(kubectl get pod -n "$NAMESPACE" -l app=api-backend -o jsonpath='{.items[0].metadata.name}')

kubectl cp demo-app/frontend/. "$NAMESPACE/$FRONTEND_POD:/usr/share/nginx/html"
kubectl cp demo-app/backend/.  "$NAMESPACE/$BACKEND_POD:/app"
```

nginx serves the new frontend files immediately. The backend takes a couple
of seconds: `nodemon` notices `/app/index.js` appear and starts the process
(first deploy) or restarts it (every deploy after) — watch it happen with
`kubectl logs -n "$NAMESPACE" "$BACKEND_POD" -f`.

### 5. Verify

```bash
curl -s https://"$HOST"/            # the frontend HTML
curl -s https://"$HOST"/api/hello   # {"message":"Hello from the backend"}
```

No public DNS for `$HOST` yet (e.g. a local kind/minikube cluster)? Skip
Ingress entirely:

```bash
kubectl port-forward -n "$NAMESPACE" svc/frontend-service 8080:8080 &
kubectl port-forward -n "$NAMESPACE" svc/api-backend 3000:3000 &
curl -s localhost:8080/
curl -s localhost:3000/api/hello
```

That's the whole loop. Everything past this point is the same two
`kubectl cp` commands, repeated as the app changes — see **Iterating on a
real app**.

## Persistence & lifecycle

**Survives a pod restart or reschedule:** everything on the PVCs. Both
`frontend` and `<backend.name>-code` are `ReadWriteOnce` PersistentVolumeClaims,
and both Deployments use `strategy: Recreate` (not `RollingUpdate`) —
required because an RWO volume can't attach to a second pod before the
first releases it. When a pod is deleted, rescheduled, or crashes, the new
pod mounts the *same* PVC and finds the *same* files — deployed frontend
build output, backend source + `node_modules` — no re-`kubectl cp` needed.
Only in-memory application state is lost, exactly like any other process
restart.

**Survives `helm uninstall` / `helm delete`:** the PVCs, and therefore
everything on them. Both carry a `helm.sh/resource-policy: keep` annotation
(`templates/pvc.yaml`), which tells Helm to skip deleting them when the
release goes away — `helm uninstall` prints "These resources were kept due
to the resource policy" as confirmation. Reinstalling under the *same*
release name and namespace re-adopts them automatically, since their
existing `meta.helm.sh/release-name`/`release-namespace` annotations already
match the new install — no manual `kubectl annotate` needed, a plain `helm
install` after the uninstall is enough. The backend resumes straight into
`nodemon` without ever re-entering the "waiting for code" bootstrap loop,
since `/app/index.js` was never actually gone.

**Does *not* survive:** deleting the PVC object directly (`kubectl delete
pvc ...`), or a StorageClass whose reclaim policy is `Delete` rather than
`Retain` — that's a property of the StorageClass on your cluster, not
something this chart controls (check with `kubectl get storageclass
<name> -o jsonpath='{.reclaimPolicy}'`). Either one actually destroys the
underlying volume and its data.

## Iterating on a real app

Same two commands as the quickstart, generalized:

- **Frontend**: build your app locally into a static output directory,
  then:
  ```bash
  kubectl cp <build-output-dir>/. "$NAMESPACE/$FRONTEND_POD:/usr/share/nginx/html"
  ```
- **Backend**: install a clean, Linux-safe `node_modules` locally —
  `npm ci --omit=dev --omit=optional` (the second flag drops
  platform-specific optional natives, e.g. `fsevents` on macOS, which have
  no business on the Linux pod) — then:
  ```bash
  kubectl cp <server-dir>/. "$NAMESPACE/$BACKEND_POD:/app"
  ```

`$FRONTEND_POD`/`$BACKEND_POD` change on every pod recreate — re-derive them
with the `kubectl get pod -l app=... -o jsonpath=...` one-liner from step 4
rather than hardcoding a pod name.

`helm upgrade` only re-enters the picture when *infrastructure* changes: a
new env var, a resource limit, a different hostname, flipping
`backend.enabled`, bumping a base image tag, editing the nginx config.
Every ordinary feature/bugfix iteration on the app itself is a `kubectl cp`,
live in seconds — no image build, no registry, no pipeline.

## Guardrails (mandatory)

These are non-negotiable rules for any application built on this runtime —
for a human or an AI agent. The runtime makes it easy to reach for the
wrong storage (an in-memory object, the code PVC), to skip auth on a fast
demo, or to promote straight to production because a `kubectl cp` deploy
feels cheap to redo — all of those are data-loss-, breach-, or
outage-shaped mistakes, not style choices.

### 1. Any state the user "registers" must live in a real datastore, not memory

If a request causes the application to remember something — an upload, a
submitted form, a review, a counter, a computed statistic, a session,
anything a *different* request or a *restarted* process needs to see
again — it must be written to:

- **PostgreSQL** (wired via `backend.postgres.*` — already set up by this
  chart) for structured/relational data, or
- **S3-compatible object storage** (not provisioned by this chart — bring
  your own bucket/credentials, e.g. AWS S3, MinIO, Cloudflare R2, and wire
  them the same way Postgres is wired: an existing Secret consumed via
  `secretKeyRef`/`backend.env`) for files and blobs.

**In-memory storage (a JS variable, an in-process array/Map) is allowed
only for cache** — data that is genuinely fine to lose at any moment,
because:

- `nodemon` restarts the Node process on every `kubectl cp` (see
  **Iterating on a real app** above) — any in-memory state vanishes on
  every ordinary code push, silently, with no warning to the user.
- Pod eviction/rescheduling wipes it identically, and unlike the PVC-backed
  code, there is no `Recreate`-strategy protection for what's sitting in a
  running process's heap.

Do not use the backend's code PVC (`/app`) as a substitute for a real
datastore either. It's a single `ReadWriteOnce` volume, sized for code +
`node_modules` (`backend.persistence.size`, default `256Mi`), mounted to
exactly one pod, and overwritten by every `kubectl cp` — using it to also
stash uploads or app data conflates two different lifecycles (redeploying
code vs. persisting data) on one volume, with one size limit and no backup
story of its own. If a feature needs file storage and no S3-compatible
store is available yet, that's a "provision one first" situation, not a
"put it on the code PVC" situation.

### 2. Data input, data management, and auth/authz must be secured before being considered done

Any endpoint that accepts input (`POST`/`PUT`/`PATCH`/`DELETE`), exposes
management/admin operations, or touches authentication/authorization must
not ship open. Concretely:

- **Fail closed, not open.** If the credentials/secret a protected endpoint
  needs aren't configured yet, the endpoint should refuse (e.g. `503`/`401`),
  never silently allow the action. `backend.adminSecretName` models the
  mechanics for this: it's wired as `optional: true` (`templates/deployment.yaml`,
  `ADMIN_USER`/`ADMIN_PASSWORD`), so the chart deploys fine with the Secret
  absent — but that only works safely if *your application code* treats a
  missing `ADMIN_USER`/`ADMIN_PASSWORD` as "refuse this action," not
  "skip the check."
- **Secrets go in a Kubernetes Secret, never in code.** Code pushed via
  `kubectl cp` lands unencrypted on a PVC, readable by anyone who can
  `kubectl exec`/`cp` into that namespace. Credentials, API keys, and
  tokens must come from an existing Secret via `secretKeyRef`, the same
  mechanism `backend.postgres.*` and `backend.adminSecretName` already
  use — not be hardcoded in the app source you `kubectl cp` onto the pod.
- **TLS is handled by the runtime; application-layer auth is not.**
  `ingress.tls.enabled` + cert-manager gets you HTTPS and the
  `force-https` redirect — that's transport security, not authentication.
  Every endpoint that reads or writes user data, or performs a privileged
  action, needs its own explicit authn/authz check in application code;
  this chart implies no default protection on any route beyond the
  admin-Basic-Auth pattern above.
- **Open-by-design is only acceptable for genuinely public, non-destructive
  endpoints** — read-only data with no PII, or a create action explicitly
  meant to be anonymous and public. Anything that deletes data, modifies
  something another user owns, or manages/configures the system needs
  authentication and an authorization check, full stop.

### 3. Never copy, push, or commit credentials

Treat any kubeconfig, access token, password, username, API key, private
key/certificate, or connection string as radioactive — it must never travel
through any of the three channels this workflow relies on:

- **Never `kubectl cp` it onto a pod.** A kubeconfig (or any cluster
  credential) copied into `/app` or `/usr/share/nginx/html` grants
  whole-cluster access to anyone who can `kubectl exec`/`cp` into that
  namespace — worse than an ordinary leak, since the pod itself becomes a
  path back into the cluster that created it. Before every `kubectl cp`,
  check the source directory doesn't contain `.env`, `kubeconfig*.yaml`,
  `*.pem`, `id_rsa*`, `.git`, or anything else that isn't meant to run
  inside the container.
- **Never `git commit`/`git push` it** — in this chart repo, in an app repo
  built on it, or in a commit message/PR description. This applies even to
  a private repo: history is forever, and repos have a habit of becoming
  public or getting forked later. `.gitignore` local secrets
  (`kubeconfig.yaml`, `.env`, `*.token`) proactively, and before staging a
  broad change (`git add -A`/`git add .`), review `git status`/`git diff`
  for anything that shouldn't be there — a credential can hide behind an
  innocuous-looking filename.
- **Never paste it into logs, chat, issues, or this chart's own values.**
  `values.yaml`/`-f my-values.yaml` should hold Secret *names* and *key
  names* (`backend.postgres.secretName`, `backend.postgres.secretKeys.*`),
  never the credential values themselves — those belong only inside the
  Kubernetes Secret object, created out-of-band
  (`kubectl create secret generic ...`) and referenced by name.
- **A kubeconfig for this cluster is itself sensitive data**, full stop —
  it typically grants far more than "deploy this one app." Treat it exactly
  like the database password or admin token it can be used to read.

### 4. Test in a controlled environment before production

Before releasing any change to a production deployment of this runtime,
test it in a separate, non-production install first — a different
namespace, cluster, or `values.yaml` pointed at throwaway infrastructure
(the Quickstart's `demo` namespace is exactly this pattern). At minimum,
verify:

- **Functionality** — the feature does what it's supposed to, including
  edge cases and error paths, not just the happy path exercised while
  writing it.
- **Security** — every guardrail above actually holds under test: auth/authz
  is enforced and actually reachable (not just present somewhere in code),
  no secrets leaked into code/logs/commits, no state living somewhere it
  shouldn't (Guardrails 1–3).
- **Scale** — the app behaves under realistic load and data volume, not
  just a single manual click-through. This runtime doesn't horizontally
  scale past one replica per component (see **Trade-offs & constraints**) —
  know that ceiling before hitting it in production.
- **Anything else specific to the change** — a database migration, a new
  external dependency, a new Ingress path — deserves its own explicit
  check, not just the three above.

A `kubectl cp` deploy is fast and easy to iterate on, but that speed is not
a substitute for testing. Use it to iterate quickly *in* the test
environment — not to skip testing before promoting to production.

## Why this shape

Two real constraints this design is built around:

1. **No registry access, no SSH to the node.** On a cluster reachable only
   through `kubectl` (no SSH, no push access to a registry — true of many
   small/managed clusters), there's nowhere to push a custom image and no
   way to place one on the node directly. A stock public image with your
   own code mounted over a PVC sidesteps both problems.
2. **Pure-JS / no compiled dependencies.** The `kubectl cp`-a-`node_modules`
   trick only works when the backend's dependencies have no native
   bindings — a `node_modules` installed on your dev machine runs
   unmodified inside the Linux pod. A backend needing compiled/native
   modules would need a real image build instead for that one service; the
   runtime's immutable-infra/mutable-app split stays the same idea, it just
   isn't reachable through `kubectl cp` there.

For an agent with shell access and a working kubeconfig but no CI system, no
registry login, and no pipeline to write or trigger, this is the entire
deploy surface: `helm install` once, `kubectl cp` for every change after
that — no separate "deploy" step to design, no image tag to bump and wait
on, no pipeline run to poll. The change is live as soon as the copy
finishes.

## Release-based backend pushes (`scripts/`)

A plain `kubectl cp` onto `/app` works, but nodemon may restart on a half-copied tree and there is no way
back. The scripts in `scripts/` add releases, a health check and rollback, still with only `kubectl` and
`helm`. They are optional and not part of the chart (`.helmignore` keeps them out of every release).

```bash
# 1. Runtime: --context and --namespace are required, so it never lands on the wrong cluster.
scripts/fsr-install.sh --context <ctx> --namespace <ns> --release <name> -f my-values.yaml

# 2. Build the backend into a directory yourself (code + `npm ci --omit=dev`), then pack it.
#    Refuses likely secrets (.env*, kubeconfig*, *.pem, *.key, *token*, .git) and native *.node modules.
scripts/fsr-pack.sh ./dist --out ./releases          # prints ./releases/<id>.tar.gz

# 3. Push: unpack next to the running release, switch /app/index.js with one mv, wait for the health path.
scripts/fsr-push.sh --context <ctx> --namespace <ns> [--entry src/server.js] ./releases/<id>.tar.gz
scripts/fsr-push.sh --context <ctx> --namespace <ns> --list
scripts/fsr-push.sh --context <ctx> --namespace <ns> --rollback [<id>]
```

On the PVC this gives `/app/index.js` (one line: `require('./releases/<id>/<entry>')`),
`/app/releases/<id>/` per release (the last 5 are kept, `--keep`), and `/app/node_modules/.bin/nodemon`,
installed on the first push. A release that does not answer on `--health` (default `/api/health`) within
about 80 seconds is switched back to the previous one. Rollback does not undo database migrations.

## Releasing the chart

`.github/workflows/release-chart.yaml` runs on every push to `main`. It lints and renders the chart, and
when the `version` in `Chart.yaml` has no git tag yet, it packages the chart, pushes it to
`oci://ghcr.io/<owner>/charts` and creates the tag `v<version>` with a GitHub release (the `.tgz`
attached). To release: change the chart, bump `version` (SemVer: patch for fixes, minor for new values
that keep the defaults' behaviour, major for breaking changes), merge to `main`. A released version is
never overwritten.

The package only holds the chart: `.helmignore` keeps out `scripts/`, `.github/`, dotfiles and archives.
The first push creates a private package in GitHub; set its visibility to public (Package settings) for
`helm install` to work without `helm registry login ghcr.io`.

## Configuration reference

All keys live in `values.yaml`, grouped by resource. Highlights:

| Key | Purpose |
| --- | --- |
| `ingress.host` | Public hostname; also templates nginx's `server_name`. |
| `ingress.redirectHosts` | Extra hostnames (e.g. `www.`) that redirect permanently to `ingress.host`, over HTTP and HTTPS. Each gets its own certificate. Empty by default. |
| `ingress.className` | IngressClass name (`traefik` by default). |
| `ingress.tls.enabled` / `.secretName` / `.clusterIssuer` | TLS via cert-manager; set `enabled: false` to skip TLS/cert-manager entirely. |
| `ingress.httpEntrypoint` / `.httpsEntrypoint` | Traefik entrypoint names, only if your cluster's Traefik uses non-default ones. |
| `frontend.enabled` | Set `false` to omit nginx entirely (its Deployment/PVC/Service/ConfigMap) — for an app whose backend serves every page; use with `backend.serveAll`. |
| `frontend.name` | Base name for the frontend Deployment/PVC/Service/ConfigMap and its `app` label — change to run more than one instance of this chart's frontend in one namespace. |
| `frontend.image.*`, `.containerPort`, `.servicePort` | nginx image/tag, pull policy (default `Always`) and ports. |
| `frontend.persistence.size` / `.storageClassName` | Frontend content PVC. |
| `frontend.env` | Extra env vars for the frontend container, injected via a ConfigMap. |
| `backend.enabled` | Set `false` to omit the backend entirely (Deployment/Service/PVC/`/api` Ingress path) — a static-only site. |
| `backend.name`, `.apiPathPrefix` | Backend base name and the Ingress path prefix routed to it. |
| `backend.serveAll` | Set `true` to route every path (`/`) to the backend instead of only `apiPathPrefix` — for an app that renders its own pages. |
| `backend.env` | Extra non-secret env vars for the backend container, injected via the ConfigMap `<backend.name>-extra-env`; a checksum annotation restarts the pod when they change. |
| `backend.envSecretName` | Optional existing Secret whose keys all become backend env vars (not created by this chart, so no secrets in values or Helm history); restart the Deployment after changing it. The chart's own variables (`PORT`, `PG*`, `ADMIN_*`) win on a name clash. |
| `backend.secretMounts` | Existing Secrets mounted read-only as directories in the backend, one file per key, updated in place when the Secret changes. |
| `backend.image.*`, `.containerPort`, `.servicePort` | Base Node image/tag, pull policy (default `Always`) and ports — not an app-specific image. |
| `backend.persistence.size` / `.storageClassName` | Backend code PVC. |
| `backend.postgres.enabled` | Set `false` to skip wiring `PGHOST`/`PGPORT`/`PGDATABASE`/`PGUSER`/`PGPASSWORD` entirely — for a backend with no Postgres dependency, or one whose DB connection you'd rather wire yourself via `backend.env`. |
| `backend.postgres.secretName` | Existing Secret (provisioned elsewhere — e.g. a CloudNativePG cluster or a separate Postgres Helm release, not this chart) supplying the connection details. |
| `backend.postgres.secretKeys.*` | Key names inside that Secret (`host`/`port`/`dbname`/`username`/`password`) — default to CloudNativePG's own connection-Secret convention; override per key if yours differs. |
| `backend.adminSecretName` | Optional Secret (`username`/`password`) for HTTP Basic Auth on privileged endpoints; if absent, those endpoints just respond `503` and the rest of the API still works. |

## Resources created

| Template | Resources |
| --- | --- |
| `templates/pvc.yaml` | `frontend` PVC; `<backend.name>-code` PVC (if `backend.enabled`) — both annotated `helm.sh/resource-policy: keep` |
| `templates/configmap.yaml` | `frontend-conf` (nginx config + security headers); `frontend-extra-env` (only if `frontend.env` set); `<backend.name>-extra-env` (only if `backend.env` set) |
| `templates/deployment.yaml` | `frontend` Deployment (nginx); `<backend.name>` Deployment (Node + nodemon, if `backend.enabled`) |
| `templates/service.yaml` | `<frontend.name>-service`; `<backend.name>` Service (if `backend.enabled`) |
| `templates/ingress.yaml` | `nginx-redirect-ingress-to-https`, `nginx-ingress` (with `/api` + `/` paths), `force-https` Traefik `Middleware` |
| `templates/redirect-hosts.yaml` | Only with `ingress.redirectHosts`: `redirect-hosts-http`, `redirect-hosts-https`, `redirect-to-main-host` Traefik `Middleware` |

Path matching note: Traefik always routes by longest matching prefix
regardless of the order paths appear in the manifest, so `/api/*` reliably
wins over `/` for anything under the API prefix.

## Trade-offs & constraints

- **Traefik-specific.** `Ingress` annotations and the `Middleware` CRD won't
  work against nginx-ingress, ALB, or other controllers without rewriting
  `templates/ingress.yaml`.
- **No horizontal scaling past one replica per component.** Both PVCs are
  `ReadWriteOnce`; a second replica can't mount the same volume, so bumping
  `frontend.replicas`/`backend.replicas` above `1` will leave extra pods
  stuck unable to attach the volume, not silently load-balanced.
- **SPA fallback filename is fixed.** `files/default.conf`'s `try_files`
  falls back to `/index.csr.html` specifically (an Angular convention this
  chart was originally built around), not a generic `index.html`. A
  single-page app with client-side routing needs a file at exactly that
  path for deep links to resolve instead of 404ing.
- **The backend health-check path is hardcoded.** Both probes hit
  `/api/health` literally, regardless of `backend.apiPathPrefix` — your app
  must implement `GET /api/health` returning 2xx, or the pod never becomes
  Ready and the Service never sends it traffic (the container keeps
  running regardless; only routing is affected).
- **No compiled/native backend dependencies — and this cuts along three
  axes, not one.** `kubectl cp`-ing `node_modules` onto the pod only works
  if what you copy runs unmodified there, which means matching all three
  of:
  - **OS** — Linux, not macOS or Windows;
  - **CPU architecture** — the *cluster node's*, not your laptop's (check
    with `kubectl get nodes -o jsonpath='{.items[0].status.nodeInfo.architecture}'`);
  - **libc** — this chart's backend image is `node:*-alpine`, i.e.
    **musl**, not the glibc most native npm prebuilts are actually built
    against, even when the OS and CPU architecture already match.

  Plain JavaScript dependencies are unaffected by all three — they're just
  text, interpreted by whichever Node binary happens to be running in the
  pod, so an ARM laptop pushing onto an x86 cluster (or the reverse) works
  identically. A dependency with a compiled `.node` addon (`bcrypt`,
  `sharp`, `sqlite3`, native DB drivers, etc.) is built or fetched as a
  prebuilt binary **for the machine that ran `npm install`** — copy that
  onto a pod with a different architecture, OS, or libc and it fails to
  load (`invalid ELF header`, missing `GLIBC_*` symbols), regardless of
  which direction the mismatch runs. If a native dependency is genuinely
  required, build `node_modules` targeting the cluster's actual
  OS+arch+libc rather than your local machine's — e.g.
  `docker run --rm --platform linux/<cluster-arch> -v "$PWD":/app -w /app node:24-alpine npm ci`
  — never a plain local `npm install`. See **When you need a real pipeline
  instead** below for the point at which working around this stops being
  worth it.
- **First deploy (or a from-scratch PVC) needs a manual `kubectl cp`.**
  `helm install` alone leaves both PVCs empty; nothing serves real content
  until step 4 of the Quickstart runs once.

## When you need a real pipeline instead

Everything in this README describes a deliberately minimal deploy path —
well suited to demos, prototypes, internal tools, and early-stage apps
where speed of iteration matters more than release guarantees. It is
**not** a replacement for a real CI/CD pipeline building, testing, and
publishing your own container images, and this architecture should be
graduated away from once any of the following start to matter:

- **Reproducible, auditable releases.** `kubectl cp` deploys whatever
  happens to be on a laptop (or an agent's checkout) at that moment —
  there's no artifact to point to later and say "this exact thing is what
  shipped," no build log, no diff between what was tested and what was
  actually deployed.
- **Tests that actually gate a release.** Nothing in this runtime runs a
  test suite before code reaches a pod. A pipeline that builds an image,
  runs tests against *that image*, and only then allows it to be deployed
  catches regressions before users do — `kubectl cp` catches them after, if
  at all.
- **Native/compiled dependencies, or anything beyond Node.js.** See
  **Trade-offs & constraints** above — the correct fix is a real image
  build targeting the cluster's actual OS/arch/libc (ideally the same CI
  that runs the tests), not an increasingly elaborate `kubectl cp`
  workaround.
- **More than one replica per component, or zero-downtime deploys.** This
  runtime's `ReadWriteOnce` PVC + `Recreate` strategy caps each component
  at one pod, with a restart gap on every rollout (see **Persistence &
  lifecycle**). Real horizontal scaling and rolling updates require each
  pod to carry its own copy of the code — which means an image, not a
  shared volume.
- **Rollback.** Reverting a bad `kubectl cp` means re-copying an older
  build you happened to keep around locally. Reverting a bad image deploy
  is `kubectl set image ... image=<previous-tag>` — a rollback story that
  doesn't depend on anyone's laptop still having the right files.
- **Compliance, multi-person teams, or "who deployed what, when."** A
  registry, image tags, and a pipeline run give you that trail for free.
  `kubectl cp` gives you `kubectl exec ... -- ls -la /app` and whoever
  remembers running the command.

None of this means the immutable-runtime/mutable-app split described in
this README is the wrong idea — it means this chart's specific *deploy
mechanism* (`kubectl cp` onto stock images) is a starting point, not a
permanent end state. A natural evolution is to keep this chart's
Deployment/Service/Ingress/PVC shape but point `frontend.image`/
`backend.image` at your own built-and-tested images once they exist, and
retire the PVC-as-code-volume + `nodemon` pattern in favor of whatever a
real pipeline is already doing.

## Adopting existing resources into a release

If any of these objects already exist in the cluster from before this chart
managed them (e.g. created by hand with `kubectl apply`), `helm upgrade`
will refuse to touch them until you adopt them into the release:

```bash
kubectl annotate <kind> <name> meta.helm.sh/release-name=<release-name> meta.helm.sh/release-namespace=<namespace>
kubectl label <kind> <name> app.kubernetes.io/managed-by=Helm
```

(This is not needed for the PVCs after an `helm uninstall` — see
**Persistence & lifecycle**; their ownership annotations already survive
intact.)

## Disclaimer

This chart is licensed under the Apache License, Version 2.0 (see
`LICENSE`). That License already disclaims all warranties (§7, "Disclaimer
of Warranty"), limits Contributor liability (§8, "Limitation of
Liability"), and states that **You** are solely responsible for
determining the appropriateness of using the Work and assume any risks
from exercising permissions under it. Nothing in this section narrows,
replaces, or otherwise conflicts with those terms — it restates them in
plain language and extends them explicitly to this runtime's agent-driven
deployment model, which the License doesn't speak to by name. Where
anything below reads differently from `LICENSE`, the License text governs.

Using this software — deploying it, running it, or building on top of
it — is entirely at the user's own risk, with no warranty of any kind.

The user of this software is responsible at all times for how it is
used — whether that use is direct (someone running `helm install`/`kubectl
cp` themselves) or indirect (instructing an AI agent, script, CI job, or
any other automation to perform those actions on their behalf), and
regardless of how many layers of tooling, dependencies, or transitive calls
sit between the user's instruction and the action actually taken against a
cluster. Delegating an action to an agent, a script, or a dependency does
not transfer or reduce that responsibility.

This applies in full to the **Guardrails** above: following them reduces
risk, but does not shift responsibility for data protection, security,
credential handling, or production-readiness away from whoever is
operating this software.
