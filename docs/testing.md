# Kubernetes test results

## Step 7.1 — Pod recovery and MongoDB persistence

Passed on 2026-12-24 (UTC), Minikube with Kubernetes v1.37.0, context `minikube`, namespace `default`. The node was Ready, Flask had 2/2 available replicas and MongoDB had 1/1 ready. The Flask HPA reported 6% CPU against 70%, with two replicas and bounds of 2–5. The macOS tunnel at `http://127.0.0.1:65508/` returned HTTP 200. This URL is session-specific.

### Flask self-healing

At 17:53:47 UTC, requested normal deletion of only the first Pod below. Polled Pods and the `flask-service` EndpointSlice approximately once per second with a 150-second deadline. ReplicaSet `flask-app-64d7c9bcd8` owned all three Pod identities.

| Pod | UID | Service endpoint | Result |
| --- | --- | --- | --- |
| `flask-app-64d7c9bcd8-52cb9` | `d2bf7885-deba-48d5-99c3-7386b6e6e7b8` | `10.244.0.9:5000` | Removed |
| `flask-app-64d7c9bcd8-nqcl9` | `05cf8c24-4267-42ac-a75f-ed119b8c0af2` | `10.244.0.8:5000` | Remained ready |
| `flask-app-64d7c9bcd8-wml5w` | `41c783b6-e08d-4eb5-a78e-3c3608c8d753` | `10.244.0.10:5000` | Replacement |

The old endpoint was marked unready by 0.29 s. The replacement appeared at 1.41 s and restored two ready endpoints by 7.13 s. The terminating endpoint disappeared by 30.96 s. Both `GET /` and `GET /data` returned 200 through the tunnel after recovery.

### MongoDB persistence

Before and after normal deletion of only `mongodb-0`, authenticated with the application account in `mongosh` and queried `flask_db.data`. Both checks found one document total and exactly one match for `m5-db80ef00-2aab-4c5d-9405-af3875ff3d54`. ObjectId `6b2d5aad3d30bbe76d2eb2e9`, module `kubernetes` and test `persistence` were unchanged.

| Resource | UID before | UID after |
| --- | --- | --- |
| `mongodb-0` | `d2f93e2c-0b3e-4338-a180-c09c0cae4e6a` | `931934d0-d164-4ed6-bb4c-1b249aa5475b` |
| `mongodb-pv` | `44c698b1-8137-4b4e-b23d-294b6bebeb1b` | Unchanged |
| `mongodb-pvc` | `a83c0446-8e77-4616-a362-bf0cf5d279e9` | Unchanged |

Deletion began at 17:54:39 UTC. The StatefulSet recreated the Pod at 17:54:41 and Kubernetes recorded Ready at 17:54:52, about 13 s after the request. The endpoint changed from `10.244.0.6` to `10.244.0.11` on TCP 27017. The 1Gi volume and claim stayed Bound, with the same claim mounted at `/data/db`.

The endpoint poll raised a Python TypeError when the endpoint list became null. A separate `kubectl wait --for=condition=Ready pod/mongodb-0 --timeout=120s` succeeded. Timing uses the recorded Ready transition. No deletion was repeated.

After recovery both host GETs returned 200. The data array contained the marker once without `_id`. Flask finished at 2/2, MongoDB at 1/1 and the HPA at 7% CPU with two replicas. No database writes or load tests were performed. Recovery times measure readiness. Continuous availability and survival of node loss were not tested.

## Step 7.2 — Controlled CPU autoscaling

Run `./scripts/load-test.sh` on the Docker Desktop host with Python 3, kubectl, the active `minikube` context and the existing local ARM64 image. The script uses the default namespace. It requires two healthy Flask replicas, a ready MongoDB Pod, live metrics and the original 2–5 replica HPA with a 70% CPU target. All times below are UTC on 2026-12-24.

### Capacity and safety

At 17:56:56 the node used 614m CPU and 1,408 MiB. The nine system Pods accounted for about 307m and 622 MiB. Docker enforced 3 CPUs and 2,816 MiB. The current requests including system workloads were 1,550m and about 1,135 MiB. Three extra Flask Pods and the generator would bring requests to about 2,200m and 1,882 MiB. Simultaneous memory limits exceed the budget, so the test stops at the first observed scale-out.

Temporary Pod `flask-load-dv4s6` reused the cached image with a Python client in place of Flask. It had no application credentials, a 250m CPU limit and a 64 MiB memory limit. Workers opened fresh connections to `http://flask-service:5000/` and checked HTTP 200 and the welcome prefix. No database endpoint received load.

The client stops on three consecutive or five total failures. The host also stops on observed HTTP errors, workload instability, node pressure, OOM events, Docker CPU at 2,550m, working memory at 2,250 MiB or VM available memory at 512 MiB or less. A 15-second lease, 220-second traffic schedule and 300-second Pod deadline bound the run. Cleanup targets only the generated Pod. Recovery observation lasts up to eight minutes.

### Observed ramp

Traffic began at 17:57:56. Each row pairs the most recent client count with a host observation. Rates are configured ceilings. CPU measurements come from `kubectl top` and the HPA, sampled on different schedules.

| Host time | Workers | GET/s cap | Cumulative 200s | Flask CPU per Pod | HPA CPU | Desired / ready | Node CPU / MiB |
| --- | ---: | ---: | ---: | --- | ---: | --- | --- |
| 17:57:54 | 0 | 0 | 0 | 15m, 16m | 7% | 2 / 2 | 614m / 1,408 |
| 17:58:28 | 1 | 40 | 1,100 | 10m, 8m | 4% | 2 / 2 | 394m / 1,410 |
| 17:58:55 | 2 | 100 | 3,180 | 52m, 42m | 4% | 2 / 2 | 654m / 1,432 |
| 17:59:42 | 3 | 180 | 10,448 | 52m, 42m | 23% | 2 / 2 | 654m / 1,432 |
| 18:00:28 | 4 | 280 | 21,564 | 98m, 105m | 50% | 2 / 2 | 869m / 1,435 |
| 18:01:10 | 5 | 400 | 35,122 | 157m, 158m | 78% | 3 / 2 | 1,072m / 1,441 |
| 18:01:15 | 5 | 400 | 37,890 | 157m, 158m | 78% | 3 / 3 | 1,072m / 1,441 |

At 18:01:06 the HPA recorded `SuccessfulRescale` from two to three for above-target CPU, 190 seconds after traffic began. Three Pods were ready by 18:01:15 (+199 s). Traffic stopped then, with 37,890 successful GETs and zero failures, about 190 GET/s overall. The client was removed. During traffic the highest sampled Docker readings were 1,455m and 1,483 MiB. The third replica had no CPU sample yet at shutdown.

### Cooldown and final checks

| UTC | Traffic | Flask CPU per Pod | HPA CPU | Current / desired / ready | Node CPU / MiB |
| --- | --- | --- | ---: | --- | --- |
| 18:01:32 | Off | 157m, 158m | 78% | 3 / 3 / 3 | 1,072m / 1,441 |
| 18:02:18 | Off | 29m, 109m, 99m | 52% | 3 / 3 / 3 | 780m / 1,470 |
| 18:03:21 | Off | 7m, 11m, 9m | 4% | 3 / 3 / 3 | 397m / 1,467 |
| 18:06:59 | Off | 6m, 10m, 8m | 4% | 3 / 2 / 2 | 394m / 1,460 |
| 18:07:15 | Off | 6m, 10m, 8m | 4% | 2 / 2 / 2 | 394m / 1,460 |
| 18:07:27 | Off | 10m, 8m | 4% | 2 / 2 / 2 | 394m / 1,460 |

The HPA reported `ScaleDownStabilized` while CPU fell. It recorded a second `SuccessfulRescale` at 18:06:53, 338 seconds after traffic stopped, because all metrics were below target. Current, desired and ready counts agreed at two by 360 seconds. Metrics lagged the replica changes, including a stale third CPU reading during termination. The test demonstrated 2 → 3 → 2 without manual scaling. It did not establish maximum throughput or exercise the five-replica ceiling.

The generator was absent from the final Pod list. No pressure guard fired or OOM kill occurred. Flask was 2/2 available with two Service endpoints, MongoDB was 1/1 ready and all three Pods had zero restarts. The PVC remained Bound. Host GETs to `/` and `/data` returned 200. The response contained the Step 7.1 marker once without `_id`. An independent authenticated MongoDB read found one document total, matching that marker, ObjectId and both payload fields. The standalone Docker containers remained running. No database writes were issued.
