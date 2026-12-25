# Flask and MongoDB on Kubernetes

A Flask API stores JSON documents in MongoDB. This project runs both workloads on a single Minikube node and demonstrates authenticated database access, recovery after Pod replacement and CPU-based autoscaling.

**Verified on Linux ARM64** · Two ready Flask endpoints restored in **7.13 s** · MongoDB recovered in **~13 s** with the original ObjectId · **37,890 successful GETs, zero failures** · Automatic scaling **2 → 3 → 2**

[Deploy on Minikube](#deploy-on-minikube) · [Try the API](#try-the-api) · [Test evidence](docs/testing.md) · [Image details](docs/image-distribution.md)

## Architecture

```mermaid
flowchart LR
    Host["macOS client"] --> Tunnel["Minikube tunnel"]
    Metrics["Metrics Server"]
    subgraph Cluster["Minikube · default namespace"]
        Tunnel --> Web["flask-service · NodePort 30080"]
        Client["In-cluster client"] --> Web
        Web -->|HTTP 5000| Flask["flask-app · 2–5 Pods"]
        Flask -->|PyMongo| DB["mongodb · ClusterIP"]
        DB -->|TCP 27017| Mongo["mongodb-0 · StatefulSet"]
        Headless["mongodb-headless"] -. DNS identity .-> Mongo
        Mongo -->|/data/db| PVC["mongodb-pvc"]
        PVC --> PV["mongodb-pv · 1Gi"]
        Secret["mongodb-secret"] -. app account .-> Flask
        Secret -. initialization .-> Mongo
        HPA["flask-hpa"] -->|scales| Flask
    end
    Metrics -->|CPU| HPA
```

| Requirement | Implementation |
| --- | --- |
| Python API and container image | [app.py](app.py), [pinned dependencies](requirements.txt) and [Dockerfile](Dockerfile) using Python 3.10 slim |
| Two Flask replicas and host access | [Deployment](k8s/flask-deployment.yaml) with HTTP probes and [NodePort Service](k8s/flask-service.yaml) |
| Authenticated MongoDB | [StatefulSet](k8s/mongodb-statefulset.yaml), [Secret template](k8s/mongodb-secret.example.yaml) and [user initialization](k8s/mongodb-init-configmap.yaml) |
| Internal database discovery | [Governing headless Service](k8s/mongodb-headless-service.yaml) and [client ClusterIP Service](k8s/mongodb-service.yaml) |
| Persistent database directory | [Static PV](k8s/mongodb-pv.yaml) and [PVC](k8s/mongodb-pvc.yaml) mounted at `/data/db` |
| Resource management and scaling | Requests and limits in both workloads, Metrics Server and [autoscaling/v2 HPA](k8s/flask-hpa.yaml) |

## Prerequisites

Install [Git](https://git-scm.com/install/), [Docker Desktop](https://docs.docker.com/desktop/) with Linux containers, [Minikube](https://minikube.sigs.k8s.io/docs/start/), [kubectl](https://kubernetes.io/docs/tasks/tools/), [Python 3](https://www.python.org/downloads/) and [curl](https://curl.se/download.html). Local Python development also needs Python 3.10 with [pip and venv](https://packaging.python.org/en/latest/guides/installing-using-pip-and-virtual-environments/).

Clone the repository in a POSIX-compatible shell and run the remaining commands from its root.

```sh
git clone https://github.com/Priyanshu2894/flask-mongodb-kubernetes.git
cd flask-mongodb-kubernetes
```

The verified environment used Apple Silicon, Minikube 1.39.0, Kubernetes 1.37.0 and kubectl 1.38.0. Allow room for the node, system Pods and image downloads.

## Build the Flask image

Skip the build if the verified tag is already available. The Dockerfile installs dependencies before copying `app.py` so application edits can reuse the dependency layer. The [build exclusions](.dockerignore) cover local environments and Kubernetes files.

```sh
docker build -t flask-mongodb-app:1.0 .
docker image inspect flask-mongodb-app:1.0 --format '{{.Os}}/{{.Architecture}} {{.Id}}'
```

The [image distribution guide](docs/image-distribution.md) covers the verified `linux/arm64` Minikube deployment. AMD64 and multi-platform builds remain untested. On AMD64, build natively for a matching node and verify the API separately. No image was published to a registry.

### Optional Docker Hub distribution

Local loading below requires no registry account. To publish an approved image, create a Docker Hub repository named `flask-mongodb-app`, replace the username placeholder and enter a write-capable access token at the login prompt. Public repositories expose all packaged layers.

```sh
DOCKERHUB_USERNAME='your-dockerhub-username'
IMAGE="docker.io/${DOCKERHUB_USERNAME}/flask-mongodb-app:1.0"
docker login --username "$DOCKERHUB_USERNAME"
docker tag flask-mongodb-app:1.0 "$IMAGE"
docker push "$IMAGE"
docker buildx imagetools inspect "$IMAGE"
docker pull "$IMAGE"
docker image inspect --format '{{json .RepoDigests}}' "$IMAGE"
```

Compare the push and remote index digests. On a second machine, use `docker tag "$IMAGE" flask-mongodb-app:1.0` after pulling to match the local deployment instructions. Keep registry tokens out of files and command arguments.

## Deploy on Minikube

Use a fresh, dedicated `minikube` profile. Run the steps in order in one terminal and stop on errors. **Apply only the named files.** The directory also contains a Secret template with placeholder values.

### 1. Start the cluster and load the image

Check existing profiles first. If the name belongs to another project, stop before proceeding. The following allocation matches the tested configuration.

```sh
minikube profile list
minikube start -p minikube --driver=docker --nodes=1 --cpus=3 --memory=2816mb
kubectl config current-context
kctl() { kubectl --context=minikube -n default "$@"; }
kctl wait --for=condition=Ready node/minikube --timeout=150s
kctl get node minikube -o jsonpath='{.status.nodeInfo.architecture}{"\n"}'
minikube -p minikube image load flask-mongodb-app:1.0
minikube -p minikube image ls | grep flask-mongodb-app
```

Confirm the context is `minikube` and the node architecture matches the image. The Flask Deployment uses `IfNotPresent`. Use a new tag for changed builds to avoid running stale images.

### 2. Enable resource metrics

```sh
minikube -p minikube addons enable metrics-server
kubectl --context=minikube -n kube-system rollout status deployment/metrics-server --timeout=150s
kctl wait --for=condition=Available apiservice/v1beta1.metrics.k8s.io --timeout=90s
kctl top nodes
```

### 3. Check for conflicts and bind storage

```sh
kctl get pv
kubectl --context=minikube get pvc,svc -A
kctl get secret,deploy,sts,hpa
minikube -p minikube ssh -- 'sudo ls -la /data'
```

On first installation, confirm that the project resource names, NodePort `30080` and node path `/data/flask-assignment-mongodb` are unused. Stop if you find existing database files or conflicting resources. For an existing installation, preserve the original data and credentials.

```sh
kctl apply -f k8s/mongodb-pv.yaml
kctl apply -f k8s/mongodb-pvc.yaml
kctl wait --for=jsonpath='{.status.phase}'=Bound pvc/mongodb-pvc --timeout=60s
kctl get pv/mongodb-pv pvc/mongodb-pvc
```

Both should be `Bound`. Empty storage classes and an explicit volume name select the static `ReadWriteOnce` volume instead of dynamic provisioning.

### 4. Generate credentials once

Run this from the root of a Git checkout or an extracted ZIP with fresh storage. In a checkout, the generator requires Git to confirm the destination is ignored. In a standalone ZIP, it skips that check. It creates an owner-only plaintext file once and prints no credentials. Keep a secure copy for the same database. Never commit or redistribute the populated file.

```sh
python3 - <<'PY'
import os
import secrets
import subprocess
from pathlib import Path

path = "k8s/mongodb-secret.yaml"
root = Path.cwd()
if any(os.path.lexists(folder / ".git") for folder in (root, *root.parents)):
    subprocess.run(["git", "check-ignore", "-q", "--", path], check=True)

text = Path("k8s/mongodb-secret.example.yaml").read_text()
for role in ("ROOT", "APP"):
    username = role.lower() + "_" + secrets.token_hex(8)
    text = text.replace(f"<{role}_USERNAME>", username)
    text = text.replace(f"<{role}_PASSWORD>", secrets.token_urlsafe(32))
with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as out:
    out.write(text)
PY
```

After generation succeeds, apply the local Secret. Verify type `Opaque` and four keys using the summary output.

```sh
kctl apply --server-side -f k8s/mongodb-secret.yaml
kctl get secret mongodb-secret
```

### 5. Initialize MongoDB and expose it inside the cluster

```sh
kctl apply -f k8s/mongodb-headless-service.yaml
kctl apply -f k8s/mongodb-init-configmap.yaml
kctl apply -f k8s/mongodb-statefulset.yaml
kctl rollout status statefulset/mongodb --timeout=300s
kctl wait --for=condition=Ready pod/mongodb-0 --timeout=90s
kctl apply -f k8s/mongodb-service.yaml
kctl get endpointslice -l kubernetes.io/service-name=mongodb
```

Expect one endpoint on port 27017. On empty storage, the official `mongo:7.0` entrypoint creates the administrator in `admin` and runs the mounted script in `/docker-entrypoint-initdb.d`. The script grants the application user only `readWrite` on `flask_db`. Updating the Secret alone cannot rotate users in an initialized database.

### 6. Deploy Flask, expose it and enable autoscaling

```sh
kctl apply -f k8s/flask-deployment.yaml
kctl rollout status deployment/flask-app --timeout=150s
kctl apply -f k8s/flask-service.yaml
kctl get endpointslice -l kubernetes.io/service-name=flask-service
kctl apply -f k8s/flask-hpa.yaml
kctl wait --for=condition=ScalingActive hpa/flask-hpa --timeout=180s
kctl get deploy,sts,pods,svc,hpa
kctl top pods
```

Expect two ready Flask endpoints on port 5000 at idle and a numeric CPU target reading. Check DNS and HTTP from a Flask Pod with the image's Python interpreter.

```sh
kctl exec deployment/flask-app -- python -c 'import socket, urllib.request
print(socket.gethostbyname("mongodb"))
print(urllib.request.urlopen("http://flask-service:5000/data", timeout=5).status)'
```

### 7. Open the macOS Docker-driver tunnel

```sh
minikube -p minikube service flask-service -n default --url
```

Keep this terminal running. Its loopback URL can change each session. NodePort 30080 belongs to the Minikube node and may be unreachable directly from macOS.

## Try the API

In a second terminal, run the next block and enter the printed URL when prompted.

```sh
printf 'Flask URL > '
read -r BASE_URL
```

The POST creates one document each time it runs. If a request times out, inspect the data before retrying.

```sh
BASE_URL=${BASE_URL%/}
curl -i --max-time 10 "$BASE_URL/"
curl -i --max-time 10 -H 'Content-Type: application/json' \
  -d '{"sampleKey":"sampleValue"}' "$BASE_URL/data"
curl -i --max-time 10 "$BASE_URL/data"
```

| Request | Expected response |
| --- | --- |
| `GET /` | 200 · `Welcome to the Flask app! The current time is: <Date and Time>` |
| `POST /data` | 201 · `{"status":"Data inserted"}` |
| `GET /data` | 200 · All documents in `flask_db.data`, for example `[{"sampleKey":"sampleValue"}]`, with `_id` excluded |

## Optional local development

This separate practice setup uses a loopback-only MongoDB without authentication. Start with free ports 27017 and 5001 and an unused container name. Skip container creation if the intended local MongoDB is already running. A virtual environment isolates the pinned Python dependencies from other projects.

```sh
python3.10 -m venv .venv
. .venv/bin/activate
python -m pip install -r requirements.txt
python -m pip check
docker run -d --name flask-assignment-mongodb -p 127.0.0.1:27017:27017 mongo:7.0
```

Once MongoDB starts, check connectivity. Repeat this read-only check if the server is still starting.

```sh
docker exec flask-assignment-mongodb mongosh --quiet --eval 'db.adminCommand({ping:1})'
```

After the ping returns `ok: 1`, load the trusted local configuration and start Flask.

```sh
cp -n .env.example .env
set -a
. ./.env
set +a
FLASK_APP=app.py python -m flask run --host=127.0.0.1 --port=5001
```

Use `http://127.0.0.1:5001` for the API examples. The CLI port avoids macOS conflicts on 5000. The container runs `python app.py` on `0.0.0.0:5000`.

## Design and resource management

- **Routing.** NodePort supports host and in-cluster access without a cloud load balancer. CoreDNS resolves `flask-service` in the same namespace. Kubernetes routes new connections to ready Pod endpoints matching `app: flask`.
- **Database identity.** The headless Service gives the StatefulSet Pod a stable name, `mongodb-0.mongodb-headless.default.svc.cluster.local`. Flask uses the shorter `mongodb` name, which resolves to the internal ClusterIP of `mongodb.default.svc.cluster.local`. Traffic goes to the ready backend on 27017. Hardcoded Pod IPs would break on replacement.
- **Authentication.** Kubernetes expands the two application Secret references into `MONGODB_URI` with `authSource=flask_db`. PyMongo reads it at startup. Flask receives no administrator credentials. A separate client verified authenticated reads and rejection of anonymous reads with MongoDB error 13.
- **Storage.** A StatefulSet with an explicit PVC keeps the database directory across Pod replacements. An ephemeral volume would lose it. The local `hostPath` design suits a one-node demonstration. Production would need durable storage, backups and database replication for failover.

| Per single-container Pod | CPU request | CPU limit | Memory request | Memory limit |
| --- | ---: | ---: | ---: | ---: |
| Flask | 200m | 500m | 250M | 500M |
| MongoDB | 200m | 500m | 250M | 500M |

Requests guide scheduling. CPU limits can throttle work and exceeding memory limits can trigger an OOM kill. Memory uses decimal megabytes. Metrics Server supplies CPU samples. The HPA targets 70% of the 200m CPU request, or **140m per Flask Pod** on average. At 78% with two replicas, the nominal calculation is `ceil(2 × 78 / 70) = 3`. Bounds are 2–5. Sampling, tolerance and stabilization affect timing.

## Recovery tests

See [timestamped measurements and recovery evidence](docs/testing.md). The times measure readiness after a deletion request. They do not establish continuous availability.

| Test | Observed outcome |
| --- | --- |
| Flask self-healing | Two ready endpoints restored in **7.13 seconds**. The terminating endpoint disappeared by 30.96 seconds. |
| MongoDB replacement | Ready in **approximately 13 seconds**. The original document, ObjectId, PV and PVC identities were retained. |

## Autoscaling Results

### Original test · 24 December 2026 (UTC)

During the [controlled Minikube test](docs/testing.md#observed-ramp) on 24 December 2026, the Horizontal Pod Autoscaler (HPA) scaled Flask **2 → 3 → 2** without manual replica changes. The [HPA configuration](k8s/flask-hpa.yaml) set a **70% average CPU utilization target**, a minimum of **2 replicas** and a maximum of **5**.

| Phase | Time (UTC) | HPA CPU utilization | Ready replicas |
| --- | --- | ---: | ---: |
| Baseline | 17:57:54 | 7% | 2 |
| Peak, third replica ready | 18:01:15 | 78% | 3 |
| Recovery after cooldown | 18:07:15 | 4% | 2 |

Up to five workers sent `GET /` requests for 199 seconds. The client recorded **37,890 successful HTTP requests** (HTTP 200), **0 failed requests** and an average of **approximately 190 requests/second**. No workload restarts or OOM events occurred during the run.

The HPA requested a third replica after 190 seconds. Traffic stopped when it became ready at 199 seconds. The HPA [scaled back down](docs/testing.md#cooldown-and-final-checks) 338 seconds after traffic stopped. Two replicas were confirmed at 360 seconds.

### Screenshot evidence · 25 December 2026 (UTC)

In a separate run of the same script, the HPA scaled Flask **2 → 3 → 2** automatically. CPU utilization rose from **4%** to **88%** against the 70% target and returned to **3%**. The HPA requested three replicas at **01:58:26** and two at **02:04:12**.

The test ramped up to five workers and recorded **44,805 HTTP 200 responses and 0 failures**. The average was **approximately 201.8 requests/s** over the 222 seconds from the script's traffic start to the client's final report.

The client finished as the script tried to send its stop signal via `kubectl exec`. That command failed and the script exited after deleting the generator Pod. Independent Kubernetes checks confirmed cleanup and automatic scale-in. The live xterm.js terminal screenshots below show this run only.

**Baseline.** Flask had two ready replicas, MongoDB had one and the HPA reported 4% CPU.

![Minikube workloads and Flask HPA before traffic](docs/screenshots/01-baseline.png)

**Under load.** With five workers active, the two Flask Pods used 136m and 137m CPU. The HPA reported 68% at this sample.

![Flask CPU readings and successful request counts during the ramp](docs/screenshots/02-cpu-load.png)

**Scale-out.** At 88% CPU, the Deployment and HPA both showed three replicas. All three Pods were ready.

![Flask HPA and three ready Pods after automatic scale-out](docs/screenshots/03-scale-out.png)

**HTTP results.** The final client report and the throughput calculation use this run’s timestamps and counters.

![Final success and failure counts, generator deletion and average request rate](docs/screenshots/04-http-results.png)

**Scale-in.** After cooldown, Flask returned to two ready replicas.

![Flask HPA and Deployment back at two replicas](docs/screenshots/05-scale-in.png)

**Controller events.** The two `SuccessfulRescale` events record when and why the HPA changed the replica count.

![Flask HPA events requesting three replicas and then two](docs/screenshots/06-hpa-events.png)

### Running the test

After checking idle capacity, run `./scripts/load-test.sh`. The [load test](scripts/load-test.sh) requires Docker to enforce exactly **3 CPUs and 2816 MiB** on the Minikube node container and intentionally refuses other configurations. The script normally stops traffic when it observes a third ready replica or the bounded ramp ends. The 400 GET/s setting was a ceiling. Metrics lagged changes, and the five-replica ceiling and maximum throughput remain untested.

## Deployment limits

Kubernetes reported 8 CPUs and about 3.83 GiB allocatable while Docker enforced **3 CPUs and 2,816 MiB**. Use the lower budget and allow for system Pods. Simultaneous workload memory limits exceed it. The single node and single MongoDB replica provide no failover. Flask uses its development server, has no API authentication and returns all documents without pagination. Use only in a trusted development environment.

## Troubleshooting and safe cleanup

| Symptom | Check |
| --- | --- |
| Image pull error | Compare `minikube -p minikube image ls` with the exact tag and node architecture. |
| Empty endpoints or failed probes | Run `kctl get pods` and `kctl get events --sort-by=.lastTimestamp`. Flask probes check only `/`. Test `/data` separately. |
| Database authentication fails | Confirm the original Secret matches the initialized volume and `authSource=flask_db`. Avoid dumping Secrets or expanded environment variables. |
| HPA shows unknown CPU | Allow time for initial samples. Check `kctl top pods` and `kctl describe hpa flask-hpa`. |
| Host connection refused | Keep the tunnel open and use its latest URL. Check whether a standalone container already occupies port 5001 for local development. |

Stop the tunnel or local Flask CLI with Ctrl+C. For local practice, run `deactivate` and stop only the MongoDB container you started with `docker stop flask-assignment-mongodb`. For a dedicated Minikube profile, use `minikube stop -p minikube` to pause it and `minikube start -p minikube` to resume. Stopping affects every workload in that profile. Preserve the original Secret, PV and PVC. The `Retain` policy does not protect node-local files against profile deletion. Back up data before any teardown.

## Repository structure

```text
app.py, requirements.txt, .env.example    API, pinned dependencies and local configuration
Dockerfile, .dockerignore                Image build and context exclusions
k8s/flask-*.yaml                         Deployment, NodePort and HPA
k8s/mongodb-*.yaml                       Storage, Secret template, initialization, Services and StatefulSet
scripts/load-test.sh                     Bounded HTTP test and HPA observation
docs/image-distribution.md               Image identity and optional distribution
docs/testing.md                          Recovery, persistence and load measurements
docs/screenshots/                        Autoscaling evidence from the second run
```
