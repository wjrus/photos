# Deploy

Production is a small Docker Compose stack:

- `app_proxy`: local nginx router on host port `3000`
- `web_blue` / `web_green`: Rails, Puma, and Thruster app backends
- `worker`: Solid Queue workers for imports, derivatives, maintenance, local analysis, and paid vision
- `analysis-local`: private local OpenCLIP/YOLO analysis sidecar
- `db`: PostgreSQL with persistent data
- `redis`: Redis cache for hot Rails cache entries
- `app_storage`: persistent Active Storage originals and variants

The Postgres volume is mounted at `/var/lib/postgresql`, which is the expected layout for the official PostgreSQL 18+ Docker image.

A reverse proxy should terminate TLS for your configured `PHOTOS_HOST` and proxy to:

```text
http://<vm-ip>:3000
```

## First Setup

Copy the example environment file on the VM:

```sh
cp .env.production.example .env.production
cp .env.postgres.example .env.postgres
```

Fill in every blank value. `.env.postgres` `POSTGRES_PASSWORD` and `.env.production` `PHOTOS_DATABASE_PASSWORD` should be the same value for this Compose stack.

For production storage on the Unraid mount, set this in `.env.production`:

```sh
PHOTOS_STORAGE_PATH=/mnt/photos/app_storage
PHOTOS_IMPORT_PATH=/mnt/photos/imports
```

`PHOTOS_IMPORT_PATH` is mounted read-only at `/rails/imports` for directory and
Google Takeout imports.

To enable Qwen captions through OpenRouter, add a dedicated limited key and the
worker settings before deploying:

```sh
OPENROUTER_API_KEY=sk-or-v1-your-dedicated-key
OPENROUTER_VISION_MODEL=qwen/qwen3-vl-30b-a3b-instruct
OPENROUTER_BUDGET_USD=100
OPENROUTER_ESTIMATED_COST_USD=0.0025
OPENROUTER_MAX_TOKENS=768
VISION_JOB_THREADS=2
```

Deploying does not permit external requests by itself. Enable the OpenRouter
runtime flags from **Repository Status > Photo Analysis** after the app is up.
See [Photo Analysis](photo-analysis.md) for privacy settings, pilots, backfills,
monitoring, and queue controls.

Required Google OAuth redirect URI:

```text
https://photos.example.com/auth/google_oauth2/callback
```

Build and start:

```sh
./scripts/deploy
```

The deploy script runs `bin/rails db:prepare` before switching web traffic. That creates and migrates the primary, cache, queue, and cable databases without adding migration time to the web restart window. Redis is used for the runtime Rails cache when `REDIS_URL` is present; Solid Cache remains available as a fallback.

The deploy script also enables the Compose `analysis` profile, starts
`analysis-local` before Rails workers, verifies the storage mount, and waits for
its `/health` check. Provider feature flags still default off in the app, so
deploying the sidecar does not start broad analysis by itself.

The local analysis image uses CPU-only PyTorch and TorchVision wheels on Linux,
matching the server's CPU-only hardware. The explicit PyTorch CPU index in
`services/analysis_local/pyproject.toml` keeps CUDA, NVIDIA, and Triton packages
out of the locked Linux dependency set. macOS and Windows retain their PyPI
builds. Model names, pretrained weights, and persisted embeddings are unchanged.

Every deploy runs `docker compose build --pull analysis-local`.
Docker reuses unchanged dependency layers, while sidecar code, the checked-in
`uv.lock`, and base-image updates are applied automatically. The old
`REBUILD_ANALYSIS` flag is no longer needed.

Ordinary deploys start missing infrastructure and reuse existing PostgreSQL,
Redis, and nginx containers. Apply their image or Compose configuration updates
in a maintenance window:

```sh
PHOTOS_UPDATE_INFRASTRUCTURE=1 ./scripts/deploy
```

Maintenance deploys pull and reconcile those three images. The nginx container
is recreated to pick up changes to its bind-mounted configuration. Replacing a
singleton can interrupt traffic or in-flight transfers. Compose preserves the
database and Redis data volumes. PostgreSQL follows the `postgres:18` tag within
major version 18. A major version change requires a separate database migration.
Dependabot proposes nginx patches within the current stable branch and blocks
automatic PostgreSQL major-version proposals.

Deploys use a blue/green app backend behind the local `app_proxy` service:

1. Build the new app image.
2. Start the inactive app backend, either `web_blue` or `web_green`.
3. Wait for that backend's `/up` healthcheck to pass.
4. Validate and reload `app_proxy`, then require `/up` on host port `3000` to identify the new backend. If the cutover fails, the script restores the previous upstream when available and leaves the old backend running.
5. Wait up to 30 seconds for the previous nginx workers to finish active requests before stopping the old backend. Longer transfers keep that backend running. Another deploy can reuse the backend after those workers exit.

The first deploy after enabling blue/green removes the legacy `web` container so
`app_proxy` can bind port `3000`. The deploy host needs `flock` from `util-linux`
to prevent concurrent deploys from the same checkout. Database migrations run
before the switch, so they must allow both application versions to run during
the cutover and rollback.

The web and analysis containers use Docker's init process to reap orphaned
children. Docker probes them every five seconds until a check passes or the
four-minute startup period ends, then every two minutes. Three consecutive
failures outside the startup grace period mark the container unhealthy. The
deploy still verifies the new web backend through nginx before stopping the
previous backend. The startup probe interval requires Docker Engine 25 or later
and Docker Compose 2.20.2 or later.

Check status:

```sh
docker compose ps
./scripts/logs
```

Follow local model or paid vision work separately:

```sh
./scripts/logs analysis
./scripts/logs vision
```

Open a Rails console:

```sh
docker compose exec worker bin/rails console
```

## Updates

```sh
./scripts/deploy
```

### Docker disk cleanup

After web traffic has switched successfully and the worker is running, deploy
prunes dangling images built by this Compose project that were created more
than seven days ago. It discovers the project name from the worker container
and uses the positive `com.docker.compose.project` image label added by Compose.
If the project label cannot be verified, cleanup is skipped. Docker reports the
space reclaimed, followed by a read-only `docker system df` summary for the
shared host. Cleanup/reporting failures warn without failing a healthy release.

The prune does not use `--all`: tagged images and images referenced by any
container, including the stopped previous blue/green backend, are retained.
It does not prune containers, volumes, networks, other projects' images, or the
shared build cache. Pulled PostgreSQL, Redis, nginx, and base images without
this project's build label are outside this cleanup. Extremely old images
built without Compose labels also remain outside it.

To temporarily skip image cleanup:

```sh
PHOTOS_DOCKER_CLEANUP=0 ./scripts/deploy
```

BuildKit's cache garbage collection should be configured at the shared-host
level with an agreed disk budget. An app deploy must not run global
`docker system prune` or `docker builder prune` on this server. Image cleanup
is not a hard cap on total Docker disk usage, and shared cache can retain layers
after an image is removed. Inspect current usage without deleting anything:

```sh
docker system df
docker buildx ls
docker buildx du
```

See Docker's [image-prune filters](https://docs.docker.com/reference/cli/docker/image/prune/)
and [BuildKit garbage-collection policies](https://docs.docker.com/build/cache/garbage-collection/).

### November 2026 Rails Security Update

Rails and all framework components are locked to 8.1.4.1, released November 4.
The Gemfile requires at least this security patch while allowing later 8.1.x
updates. This release addresses 21 security issues, including Active Storage
processing, session handling, content negotiation, and view helpers. See the
[official announcement](https://rubyonrails.org/2026/11/4/Rails-8.0.5.2-and-8.1.4.1-have-been-released)
and [release notes](https://github.com/rails/rails/releases/tag/v8.1.4.1).
The application uses the vips variant processor; the new MiniMagick minimum
does not require changing processors or adding MiniMagick here.

Normal `./scripts/deploy` rebuilds the web and worker images with the updated
framework. There are no new application database migrations in this update.

### File delivery and background polling

Compose web containers set `PHOTOS_X_SENDFILE=true`. Production Rails then sets
the X-Sendfile response header explicitly, and the existing Thruster process
serves authorized local media files. Current Rack ignores request-supplied
`X-Sendfile-Type` headers, so relying on Thruster's request header alone would
leave Ruby transferring the file. This setting also accelerates existing
`send_file` downloads such as completed exports.

Only enable `PHOTOS_X_SENDFILE` when Rails runs behind a file-serving proxy
supporting X-Sendfile on the same filesystem. Keep Thruster's X-Sendfile support
enabled in the Compose stack. Direct Puma deployments should leave the setting
unset so Rails streams files itself.

Background queues default to a two-second polling interval. To override it, set
`BACKGROUND_JOB_POLL_INTERVAL` in `.env.production` before deploying. Derivative,
video-preview, and default jobs retain their faster polling interval. See the
[performance checks](performance.md) for reproducible benchmarks and tradeoffs.

### November 2026 Dependency Update

Ruby 3.4.13 is pinned in `.ruby-version`, `Gemfile.lock`, and the production
Dockerfile. GitHub Actions reads the same local version pin. When switching
Ruby versions, install the Bundler version in `Gemfile.lock` and run `bundle install`.
Normal `./scripts/deploy` rebuilds both the app and worker with the new Ruby.

The analysis dependency lock includes Pillow 13 and refreshed FastAPI, Pydantic,
and audit dependencies. It retains Python 3.13 and matching Linux CPU
PyTorch/torchvision wheels. Rails stays on 8.1.4.1 with JSON 2.x for compatibility.
CI builds both production images and checks CPU inference without downloading
model weights. Source updates do not deploy automatically.

These dependency changes introduce no additional database migrations.

### September 2026 Dependency Update

This update uses Ruby 3.4.10, Rails 8.1.4, Bundler 4.0.21, nginx 1.30.5, current compatible
Ruby dependencies, and a universal Python dependency lock. `./scripts/deploy`
builds the analysis image automatically. No additional database migration is
required.

Existing login sessions without the new password fingerprint will require a
fresh sign-in; valid remember-me cookies can establish a new session. Subsequent
password changes revoke existing sessions and remember-me tokens. Login and
password-reset rate limits use the shared Rails cache in production.

JSON remains pinned to 2.21.x; its major-version upgrade is outside this update.
Marcel and Retriable remain on the versions allowed by Rails
and the Google API client. Do not bypass these upstream constraints.

Solid Queue 1.7 remains compatible with the existing queue schema. Its optional
job-batch tables are not needed by this application; no new queue migration is
included. Brakeman is updated to 8.0.6 so its required latest-version check can
run the security scan again.

The deploy script exports `PHOTOS_STORAGE_PATH` from `.env.production` before invoking Docker Compose, verifies that app, worker, and analysis containers mount that exact path at `/rails/storage`, and waits for the new app backend healthcheck to pass before switching `app_proxy`.

If you need to run Docker Compose directly, export the storage path first:

```sh
export PHOTOS_STORAGE_PATH=/mnt/photos/app_storage
docker compose up -d
```

### Photo stream cursor indexes

Migration `20260924010000` adds two stream cursor indexes concurrently. It keeps
the original indexes because they support oldest-first album ordering. Normal
`./scripts/deploy` runs this through `db:prepare` before switching application
traffic. Allow disk space for the additional index pair and time for the builds
on a large library. No photo data changes or analysis backfill are required.
Rollback removes only the added indexes, also concurrently. If a build is
interrupted, inspect both new indexes and remove any already-created cursor
indexes (including invalid ones) before retrying the migration.

See [performance checks](performance.md) for the synthetic query benchmark.

## Backups

For a host move that preserves the existing library and analysis, use the
[host migration runbook](migrate-host.md) and its staged migration tools.

Back up the database volume and the app storage path:

- `photos_postgres_data`
- `photos_redis_data`
- `${PHOTOS_STORAGE_PATH}`

The database contains users, photo records, metadata, jobs, and Drive archive state. Redis contains disposable cache entries. `${PHOTOS_STORAGE_PATH}` contains originals and generated local files. Google Drive is an archive mirror, not the only source of truth.

## Nginx Proxy Manager

Use a Proxy Host:

- Domain: your configured `PHOTOS_HOST`
- Forward Hostname/IP: VM IP
- Forward Port: `3000`
- Scheme: `http`
- Websockets: enabled
- SSL certificate: Let's Encrypt
- Force SSL: enabled in Nginx Proxy Manager

Rails also treats requests as SSL when `PHOTOS_ASSUME_SSL=true` and uses secure cookies/redirects when `PHOTOS_FORCE_SSL=true`.
