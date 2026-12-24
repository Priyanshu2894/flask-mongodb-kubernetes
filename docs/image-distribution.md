# Flask image distribution

The verified ARM64 Minikube deployment used a locally built image. Docker Hub is an optional distribution path for sharing the image across machines.

## Verified local image

| Property | Docker inspection result |
| --- | --- |
| Image | `flask-mongodb-app:1.0` |
| Image ID (OCI index) | `sha256:cc8daca13644a71cd85ae12a824f165df0af5f2a9e8cb5055d060f33e4672c5a` |
| Local repository digest | `flask-mongodb-app@sha256:cc8daca13644a71cd85ae12a824f165df0af5f2a9e8cb5055d060f33e4672c5a` |
| Size | 233 MB disk usage, 50.7 MB content (50,668,178 bytes) |
| Runnable platform | `linux/arm64` only |
| Runtime | `python app.py` in `/app`, port `5000/tcp` |

The ARM64 image passed the welcome, insert and retrieval tests in Docker and Minikube. Both Flask replicas used the cached image. See the [cluster test results](testing.md). AMD64 and multi-platform builds remain untested. No image was published to a registry.

## Build locally

With Docker running, work from the project root containing `Dockerfile`, `.dockerignore`, `requirements.txt` and `app.py`. The final dot selects that directory as the build context. Skip the build to preserve the verified local tag.

```sh
docker build -t flask-mongodb-app:1.0 .
docker image ls --digests flask-mongodb-app:1.0
docker image inspect flask-mongodb-app:1.0
docker image history flask-mongodb-app:1.0
```

Check the platform and runtime against the target node. A rebuild can produce a different digest because the Python base tag, indirect dependencies and build attestations can change.

## Load into Minikube locally

To reproduce the verified deployment, start the [Minikube profile](../README.md#deploy-on-minikube) and confirm its node architecture matches the image. The tested node used Linux ARM64.

```sh
minikube image load flask-mongodb-app:1.0
minikube image ls
```

Confirm the listing includes the same repository and tag, possibly prefixed with `docker.io/library/`. Use these fields in the Flask Deployment container specification.

```yaml
image: flask-mongodb-app:1.0
imagePullPolicy: IfNotPresent
```

`IfNotPresent` uses the matching node-local image when available and attempts a registry pull otherwise. A different username, repository or tag can cause a cache miss. Use a fresh tag for changed builds to avoid reusing stale images.

## Publish through Docker Hub

These registry commands have not been executed. Obtain approval before publishing. Create a Docker Hub account and a `flask-mongodb-app` repository under your username with push access. Anyone can download a public image and inspect its packaged files and layers. A private repository requires authorized access, including an image pull secret for Kubernetes if the cluster lacks credentials.

Replace the placeholder with your lowercase Docker Hub username. Run the commands in the same shell. At the login prompt, enter a personal access token with read and write access. Keep the token out of command arguments and shell history.

```sh
DOCKERHUB_USERNAME='your-dockerhub-username'
REPOSITORY="docker.io/${DOCKERHUB_USERNAME}/flask-mongodb-app"
IMAGE="${REPOSITORY}:1.0"
docker login --username "$DOCKERHUB_USERNAME"
docker tag flask-mongodb-app:1.0 "$IMAGE"
docker push "$IMAGE"
```

Tagging adds a registry-qualified name and preserves the existing platform. After a successful push, record the reported digest. Verify the remote tag and pull it on a compatible host.

```sh
docker buildx imagetools inspect "$IMAGE"
docker pull "$IMAGE"
docker image inspect --format '{{json .RepoDigests}}' "$IMAGE"
```

Compare the remote **top-level** digest with the push output and the pulled repository digest. A platform manifest has its own digest. Use the registry-qualified image reference in the Deployment for this path.

## Optional platform builds

These commands are untested. Buildx platform listings indicate builder capability. Verify dependency installation, startup and API behavior separately on each target architecture.

For an Intel or AMD x86-64 Linux target, build a separate local tag to preserve the verified ARM64 image.

```sh
docker buildx build --platform linux/amd64 --load -t flask-mongodb-app:1.0-amd64 .
```

For a shared release, use a multi-platform builder and the authenticated Docker Hub shell above. This command publishes directly under a separate tag. Inspect the index for both runnable platforms.

```sh
docker buildx build --platform linux/arm64,linux/amd64 --push -t "${REPOSITORY}:1.0-multi" .
docker buildx imagetools inspect "${REPOSITORY}:1.0-multi"
```

## Credentials

Never put credentials in the Dockerfile or image layers. Never commit registry tokens, passwords or populated Secret manifests. Keep real credentials out of documentation. Supply MongoDB credentials separately at runtime through `MONGODB_URI`, using a Kubernetes Secret and the MongoDB Service hostname in the cluster.
