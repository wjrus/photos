# Photos

Photos is a private-first photo stream and personal archive. It is built with Rails 8, PostgreSQL, Solid Queue, Active Storage, Redis, Google OAuth, Google Drive, and Google Maps.

The app is intentionally closer to a personal Google Photos/Flickr hybrid than a marketing site. The default view is a chronological stream, with albums, locations, maps, archive tools, people tags, and imports supporting that stream without replacing it.

## License and Support

Photos is licensed under the [MIT License](LICENSE).

This is a personal project provided as-is. No support, maintenance, bug fixes,
or response times are promised.

## What It Does

- Displays images and videos from iPhone, Mac, upload, and Google Photos Takeout workflows.
- Preserves originals locally with Active Storage and mirrors originals to Google Drive.
- Generates stripped stream/display derivatives so public viewers do not receive originals or embedded metadata.
- Extracts EXIF, dimensions, capture dates, camera info, and GPS metadata for trusted views.
- Groups the main stream by day and supports infinite scrolling, timeline navigation, and bulk actions.
- Supports private/public albums, shared albums for invited users, and revocable guest links that do not require an account.
- Supports an archive stream for screenshots, memes, and other items that should not appear in the main stream.
- Supports map markers, dense location clusters, and `/locations` auto-galleries for geotagged photos.
- Supports public/private visibility for photos and albums, plus an owner-only locked private area.
- Supports invited users, Google login, password login, remember-me sessions, avatars, and owner-managed users.
- Lets the owner tag people in photos. Tagged users can see those photos even when the photo is otherwise private.
- Lets the owner share private albums with invited users without publishing them publicly.
- Sends invitation and password-reset links through Mailgun.
- Imports Google Takeout ZIP archives while preserving album memberships and sidecar metadata.
- Provides an owner-only repository status dashboard for queues, file health, derivative coverage, storage checks, runtime controls, and repository activity notifications.
- Provides opt-in photo analysis with local OpenCLIP semantic search and editable OpenRouter/Qwen vision captions.
- Keeps a separate owner-only locked private route for sensitive material.

## Privacy Model

Anonymous visitors normally see only photos and albums explicitly marked public. A revocable album link can grant anonymous access to the non-archived, non-restricted photos and captions in one album. Anonymous visitors receive display derivatives, not originals, and do not receive embedded metadata, archive state, locations, GPS, or original filenames.

Signed-in invited users can see richer details when allowed. They can also see private photos where they are tagged and private albums explicitly shared with them.

Trusted signed-in viewers can use metadata-backed surfaces such as map and locations.

The owner can upload, import, publish, unpublish, archive, restore, tag people, share albums, manage albums, manage users, retry Drive archives, inspect metadata, download originals, and use the locked private route.

## Main Concepts

- **Stream**: the default chronological view of visible photos, grouped by day.
- **Timeline**: right-side stream navigation by month/year.
- **Albums**: manual or imported groupings. Photos remain in the stream when added to albums. Private albums can be shared with invited users or through revocable guest links.
- **Photobooks**: owner-only layflat book designs with a separate photo pool, editable page layouts and captions, facing-page previews, covers, and background print PDF exports. Prodigi integration adds price review, separate spine artwork, confirmed sandbox/live ordering, and webhook status updates. See [the photobook guide](docs/photobooks.md) for workflow, print specifications, and server configuration. Live ordering is disabled by default.
- **Archive**: owner-only secondary stream for non-photo items that should be hidden from the main stream.
- **Map**: Google Maps view of geotagged photos, with album filtering and clustered markers.
- **Locations**: auto-generated geotagged galleries based on coordinate buckets. Dense map clusters link here.
- **People tags**: owner-managed user tags shown in the photo info panel as avatars. Tags also grant that user access.
- **Drive archive**: Google Drive mirror of originals. It is an archive copy, not the only source of truth.
- **Takeout imports**: Google Photos Takeout ZIP imports for backfilling the library and imported albums.
- **Repository health**: owner-only patrol jobs that read originals, verify size/checksums, report problems, record important activity, and can optionally heal from Drive.
- **Photo analysis**: opt-in provider pipelines for local embeddings, object detection, and external Qwen vision captions. See [Photo Analysis](docs/photo-analysis.md).
- **Mobile API**: versioned device authentication, photo/album browsing, navigation, metadata/maps, bulk operations, scoped media URLs, and durable original uploads. See [Mobile API v1](docs/mobile-api.md).
- **App settings**: runtime toggles stored in the database and managed from Repository Status. Environment files are for secrets and deploy wiring, not feature switches.

## Guest Album Links

The owner can create guest links from an album's **Album info > Sharing > Links** panel. Each link has a compact 16-character key, a label, an optional expiration, an access count, and a last-used timestamp. Revoking a link invalidates existing guest browser access immediately; create a replacement link to rotate access.

The `?key=...` URL is used once to establish an encrypted, HTTP-only album access cookie and then redirects to the clean album URL. A successful key exchange counts as one use. Guest access is limited to that album's non-archived, non-restricted photos and captions, and guest responses are marked private, non-cacheable, and excluded from search indexing.

## Kiosk slideshows

In **Repository status → Slideshows**, choose an album or location and create a slideshow. Copy its **Kiosk URL** into your screensaver or kiosk browser. The URL includes a key after `#`. Anyone with the complete URL can play the selected photos, including unpublished ones. The slideshow excludes archived photos, restricted photos, and videos.

Only the slideshow player allows cross-origin framing by Home Kiosk at `https://192.168.1.176`. Development uses `http://127.0.0.1:3000` and `http://127.0.0.1:3100` instead. If the appliance address changes, update the allowed origin in `KioskSlideshowsController`. The manifest and images still require the slideshow key.

The player fills the screen edge to edge with centered crops. It groups portraits side by side without gaps, choosing pairs or trios based on their proportions to reduce cropping. With **Shuffle** on, the player pairs portraits from the same half-hour first, then looks for a shared place or nearby coordinates. It groups remaining portraits in source order and shuffles the finished slides.

Ken Burns randomly chooses a pan direction and a zoom in or out for each photo, so portraits move independently within their tiles. This effect is on by default and respects the device’s reduced-motion preference. Slides crossfade every ten seconds by default and loop continuously. You can change the interval, shuffle, and Ken Burns settings on the Slideshows tab. Use the arrow keys to step through slides and Space to pause or resume. Move the pointer to see the controls, including fullscreen.

**Exclude people** is off by default. When enabled, the slideshow skips photos without a completed Qwen caption, photos with a person tag, and photos whose saved analysis indicates people. New Qwen results explicitly report whether people are visible. For older results, the filter checks the generated caption and visual tags for mentions of people. Detection can miss people in the background. Enabling the filter uses saved results without starting new analysis.

For a custom player, expand **API access** and copy the manifest URL and API key. Send `Authorization: Bearer <key>` on both manifest and image requests. The browser player reads the key from the URL fragment, which stays out of HTTP request URLs.

| Request | Response |
| --- | --- |
| `GET /api/slideshows/:id` | JSON with `name`, `interval_seconds`, `shuffle`, `ken_burns`, `exclude_people`, `slides`, and `next_cursor`. Each slide reference has an `id`, a same-origin `image_url` path, and oriented `width` and `height` when available. For shuffled shows, portrait candidates may include `capture_group` and `place_group`, opaque values for matching photos within this slideshow. |
| `GET /api/slideshows/:id?after=<next_cursor>` | Next page in ascending photo ID order, up to 100 photos per page. A null cursor marks the end. Fetch the first page again for a new pass. |
| `GET <image_url>` | A metadata-stripped JPEG scaled to fit 1920×1080. Photos removed from the source return HTTP 404. |

Editing a slideshow keeps its URL. **Rotate key** issues a replacement kiosk URL and API key. **Revoke access** disables playback and keeps the slideshow in the list. **Delete slideshow** permanently removes an active or revoked slideshow and invalidates its key. The source album and photos stay in your library. Old keys receive HTTP 401 on subsequent requests.

## Development

Requirements:

- Ruby 3.4.x via rbenv
- PostgreSQL
- libvips
- Google OAuth credentials for sign-in and Drive access
- Optional Google Maps API key for map/location surfaces

Set up local environment variables:

```sh
cp .env.example .env
```

Important development values:

```sh
GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=
GOOGLE_DRIVE_ARCHIVE_FOLDER_ID=
GOOGLE_MAPS_EMBED_API_KEY=
GOOGLE_MAPS_GEOCODING_API_KEY=
GOOGLE_MAPS_MAP_ID=
PHOTOS_OWNER_EMAIL=owner@example.com
PHOTOS_TRUSTED_VIEWER_EMAILS=
MAILGUN_API_KEY=
MAILGUN_DOMAIN=mg.example.com
MAILGUN_FROM=photos@example.invalid
MAILGUN_FROM_NAME=Photos
```

`GOOGLE_MAPS_EMBED_API_KEY` is used in the browser for the map. Reverse geocoding
location names can use a separate server-side `GOOGLE_MAPS_GEOCODING_API_KEY`
with the Google Geocoding API enabled; if it is absent the app falls back to the
embed key. `GOOGLE_MAPS_MAP_ID` enables Google Maps advanced markers; if it is
absent the app uses Google's demo map id.

Optional landmark refreshes use Places API (New). Enable that API and allow it
for the server geocoding key, or set `GOOGLE_MAPS_PLACES_API_KEY` to a dedicated
server key. Successful geocoding/Places responses are retained in PostgreSQL
without expiry and reused across deployments. Repository status → Files offers
bounded landmark refreshes of up to 100 photos; new API requests may add charges.
Geocoding uses native regional names and scripts. Existing names and coordinate
placeholders can be updated with the resumable, budget-limited repair described
in [location matching](docs/location-matching.md#native-names-and-resumable-repair).
Saved-data country/city splits can also be repaired through the
[canonical browsing catalog](docs/location-matching.md#canonical-browsing-groups),
without changing precise place identities or photo coordinates.

Photos are assigned to explicit places using the identity of the geographic
feature returned for their coordinates. Uncertain results keep coordinates or
Plus Codes; the app does not probe neighboring coordinates to guess a name.
At lower map zoom levels, qualified city and metropolitan groups can summarize
several specific places without changing their assignments. See
[location matching](docs/location-matching.md) for the matching rules and
transition from older shared grid labels.

Then run:

```sh
bin/setup
bin/dev
```

When running Rails commands from automation or a non-interactive shell, prefer
the explicit rbenv form:

```sh
rbenv exec bundle exec rails test
```

Google OAuth redirect URI for local development:

```text
http://127.0.0.1:3000/auth/google_oauth2/callback
```

Default Google sign-in requests only OpenID/email/profile scopes. The owner can
connect or refresh Drive access from `/repository_status`; that flow requests the
Drive scope used for archive mirrors and heals.

## Tests And Checks

```sh
rbenv exec bundle exec rails test
rbenv exec bundle exec rubocop
rbenv exec bundle exec brakeman --no-pager
rbenv exec bundle exec rails zeitwerk:check
```

System tests can be run separately when browser coverage is needed:

```sh
rbenv exec bundle exec rails test:system
```

The Python analysis service has its own locked dependencies and regression tests.
See [Local Analysis Sidecar](docs/photo-analysis.md#local-analysis-sidecar) for uv
setup, tests, and dependency audits. CI checks these alongside Rails and validates
both Dockerfiles.

## Production

Production runs as a Docker Compose stack:

- `app_proxy`: local nginx router exposed on host port `3000`
- `web_blue` / `web_green`: Rails, Puma, and Thruster app backends used for blue/green deploys
- `worker`: Solid Queue workers for imports, archive mirrors, metadata, checksums, derivatives, maintenance, and paid vision jobs
- `db`: PostgreSQL
- `redis`: low-latency Rails cache for hot UI/data reads
- mounted app storage for originals and generated derivatives
- mounted read-only import storage for Google Takeout ZIPs

A reverse proxy terminates TLS and proxies HTTP to the app host on port `3000`. The local `app_proxy` service keeps that host port stable while deploys switch between blue/green Rails backends.

See [docs/deploy.md](docs/deploy.md) for VM setup, environment files, storage mounts, and backup notes.

## Repository Operations

The owner dashboard at `/repository_status` is the main operational page. It combines:

- queue totals, job classes, workers, and paused queues
- derivative coverage for image and video display assets
- original storage path checks
- latest file health checks and hash fingerprints
- Drive archive/checksum status
- runtime controls for repository maintenance

Runtime controls live in the database via `AppSetting` and are managed from Repository Status. The default seed keeps original file auto-heal disabled:

```sh
docker compose exec worker bin/rails db:seed
```

Use the UI to enable auto-heal only when you want failed health checks to enqueue Drive restore jobs. The app intentionally does not use environment variables for this toggle.

Queue a baseline repository scan from `/repository_status` with `Queue baseline scan`, or from the VM:

```sh
docker compose exec worker bin/rails runner 'OriginalFileHealthPatrolJob.perform_later(batch_size: 50000, stale_after: 100.years)'
```

Routine patrols are scheduled through Solid Queue recurring jobs. The worker config includes a dedicated `solid_queue_recurring` worker plus bounded queues for imports, archive work, maintenance, local analysis, paid vision, video previews, derivatives, and default jobs.

Photo analysis uses optional provider flags and a local sidecar for OpenCLIP and
YOLO. Qwen captions use OpenRouter from a dedicated worker queue. See
[docs/photo-analysis.md](docs/photo-analysis.md) for setup, privacy, backfills,
monitoring, failure handling, and provider status.

## Useful Production Commands

Most routine owner operations should be available from `/repository_status`.
The scripts below are deployment helpers, diagnostics, or repair escape hatches
for when the UI is unavailable or a batch needs to be run from the VM.

Deploy on the VM:

```sh
./scripts/deploy
```

Follow logs:

```sh
./scripts/logs
./scripts/logs web
./scripts/logs web worker
./scripts/logs analysis
./scripts/logs vision
./scripts/logs all
```

`analysis` follows the local OpenCLIP/YOLO sidecar. `vision` follows the worker
that processes OpenRouter Qwen jobs.

Open a Rails console:

```sh
docker compose exec worker bin/rails console
```

Apply idempotent default app settings:

```sh
docker compose exec worker bin/rails db:seed
```

Check import, metadata, derivative, archive, and queue status:

```sh
./scripts/import-status
```

Prewarm missing derivatives:

```sh
./scripts/prewarm-variants
```

Prewarm video thumbnails only:

```sh
./scripts/prewarm-video-previews
```

Queue a bounded batch of missing location names:

```sh
./scripts/geocode-locations 25
```

The Repository Status maintenance page can queue the same per-photo sweep.
The command defaults to 100 photos and accepts at most 1,000 per run. Existing
manual addresses are restored from their saved per-photo data without an API
request. Remaining unmatched photos use their own coordinates. `--refresh`
rematches automatic assignments while preserving manual corrections and saved
place records. Wait for the queued photo jobs to finish and review the
provider's usage before processing another batch.

Prune stale jobs after code/queue changes:

```sh
./scripts/prune-stale-jobs
```

### Run Qwen vision captions

OpenRouter credentials and the spend ceiling live in `.env.production`. The two
runtime switches live under **Repository Status > Photo Analysis**:

- **OpenRouter Qwen vision captions** permits paid API calls.
- **OpenRouter captions for new uploads** automatically captions new web and
  directory imports after their stripped display JPEG is ready.

Preview a 100-photo backfill without queueing or spending anything, then run the
pilot:

```sh
docker compose exec -e DRY_RUN=true -e LIMIT=100 worker \
  bin/rails photos:openrouter_backfill
docker compose exec -e LIMIT=100 worker bin/rails photos:openrouter_backfill
```

Queue a larger bounded batch after reviewing the pilot in Repository Status:

```sh
docker compose exec -e LIMIT=1000 worker bin/rails photos:openrouter_backfill
```

Regenerate one photo by database ID:

```sh
docker compose exec worker bin/rails 'photos:qwen[40621]'
```

The one-photo command force-runs the current model and prompt. It replaces an
untouched generated caption while preserving a caption edited by the owner.
Backfills reserve photos before enqueueing, so rerunning a batch fills the next
eligible set instead of duplicating paid requests.

Monitor progress and detailed provider diagnostics with:

```sh
./scripts/logs vision
```

Repository Status shows coverage, pending/running/failed counts, recorded spend,
projected remaining cost, and recent errors. The **Queues** page can pause or
resume `vision`; pausing prevents queued and scheduled retry jobs from being
claimed but does not interrupt an HTTP request already in progress.

OpenRouter jobs retry transient HTTP failures, timeouts, empty responses, and
malformed JSON up to five paid attempts per photo/model/prompt/source. That
ceiling is enforced from persisted runs, survives worker restarts, and excludes
terminal failures from later automatic backfills. Output truncated with
`finish=length` is retried with a larger token allowance. Empty or malformed
completed output is retried while temporarily excluding the provider that
returned it. The final attempt can preserve a valid caption when only trailing
structured fields are malformed. Failed paid attempts remain in analysis
history and count toward the app's recorded spend. The explicit
`photos:qwen[PHOTO_ID]` task permits one deliberate forced call for an exhausted
photo without beginning another retry chain.

Queue a Google Takeout import from the configured import path:

```sh
docker compose exec worker bin/rails runner 'GoogleTakeoutImportJob.perform_later(GoogleTakeoutImportRun.create!(owner: User.find_by!(email: ENV.fetch("PHOTOS_OWNER_EMAIL")), path: ENV.fetch("PHOTOS_TAKEOUT_IMPORT_PATH", "/rails/imports/google-takeout")))'
```

### Import a server directory

For large normal imports, rsync a batch into the host import inbox. The default
host path is `/mnt/photos/imports`, mounted read-only as `/rails/imports` in the
web and worker containers:

```sh
rsync -av --progress /path/to/new-photos/ wjr@photos:/mnt/photos/imports/inbox/2026-08-03/
```

On the photo server, preview the import and then run it:

```sh
cd ~/apps/photos
DRY_RUN=true ./scripts/import-directory /rails/imports/inbox/2026-08-03
./scripts/import-directory /rails/imports/inbox/2026-08-03
```

The underlying Rails task can also be run directly:

```sh
docker compose exec -T \
  -e DIRECTORY_IMPORT_PATH=/rails/imports/inbox/2026-08-03 \
  worker bin/rails photos:import_directory
```

Directory imports are recursive. They import supported photos and videos,
pair Apple `.AAE` sidecars found beside their originals, and skip previously
imported originals by SHA-256. Imported records enter a committed upload batch
and use the same metadata, derivative, archive, geocoding, and enabled-analysis
jobs as web uploads. Source files remain in the read-only inbox and can be
removed after a successful import; rerunning the task is safe. The command emits
unbuffered progress for discovery, hashing, duplicate checks, and each import so
large batches never appear idle.

Repository Status is the preferred home for repeatable maintenance controls:
queue patrols, baseline scans, queue pause/resume, auto-heal, derivative
prewarming, location geocoding, failed-job visibility, and safe retry actions.
Low-level repair scripts such as missing-variant cleanup, stale-job pruning,
Takeout metadata repair, and health-state resets should stay CLI-first unless
they are wrapped in explicit owner-only confirmation UI.

## Worker Tuning

Solid Queue worker concurrency is configured with environment variables. Current defaults keep heavy work controlled while allowing derivative generation to use the larger VM:

```sh
IMPORT_JOB_THREADS=1
ARCHIVE_JOB_THREADS=1
MAINTENANCE_JOB_THREADS=1
ANALYSIS_JOB_THREADS=1
VISION_JOB_THREADS=2
DERIVATIVE_JOB_THREADS=3
DEFAULT_JOB_THREADS=1
JOB_PROCESSES=1
```

`VISION_JOB_THREADS=2` runs two OpenRouter calls concurrently. Change worker
thread counts conservatively and redeploy so the worker process is recreated.
The provider may apply account- or model-specific rate limits; four vision
threads is a reasonable next step only after a clean pilot.

If the VM shows memory pressure or swap activity, reduce
`DERIVATIVE_JOB_THREADS` first.

Queues can be paused and resumed from `/repository_status` for operational control. Worker thread/process counts still come from environment variables because they affect container process shape and require a restart.

## Important Environment Values

Production values live in `.env.production`:

```sh
PHOTOS_HOST=photos.example.com
PHOTOS_ASSUME_SSL=true
PHOTOS_FORCE_SSL=true
PHOTOS_DATABASE_PASSWORD=
PHOTOS_STORAGE_PATH=/mnt/photos/app_storage
PHOTOS_IMPORT_PATH=/mnt/photos/imports
PHOTOS_DIRECTORY_IMPORT_PATH=/rails/imports/inbox
PHOTOS_TAKEOUT_IMPORT_PATH=/rails/imports/google-takeout

GOOGLE_CLIENT_ID=
GOOGLE_CLIENT_SECRET=
GOOGLE_DRIVE_ARCHIVE_FOLDER_ID=
GOOGLE_MAPS_EMBED_API_KEY=
GOOGLE_MAPS_GEOCODING_API_KEY=
GOOGLE_MAPS_MAP_ID=
PHOTOS_OWNER_EMAIL=owner@example.com
PHOTOS_TRUSTED_VIEWER_EMAILS=
MAILGUN_API_KEY=
MAILGUN_DOMAIN=mg.example.com
MAILGUN_FROM=photos@example.invalid
MAILGUN_FROM_NAME=Photos
PHOTOS_LOCKED_FOLDER_PASSWORD=

OPENROUTER_API_KEY=
OPENROUTER_VISION_MODEL=qwen/qwen3-vl-30b-a3b-instruct
OPENROUTER_BUDGET_USD=100
OPENROUTER_ESTIMATED_COST_USD=0.0025
OPENROUTER_MAX_TOKENS=768
VISION_JOB_THREADS=2
```

`REDIS_URL` is supplied internally by Compose. If it is absent, production falls back to Solid Cache.

Mailgun is used for invitations and password resets. `MAILGUN_FROM` is required, with `MAILER_SENDER` supported as a legacy alias. `MAILGUN_FROM_NAME` is used as the sender display name when the sender is a bare address. `MAILGUN_REPLY_TO` is optional, and `MAILGUN_API_BASE_URL` is supported as an alias for `MAILGUN_API_BASE`.

Runtime repository controls, such as original file auto-heal, are stored in the app settings table and controlled from `/repository_status`.

OpenRouter vision is also enabled from the **Photo Analysis** section of
Repository Status. Enable **OpenRouter Qwen vision captions** to permit API
calls and **OpenRouter captions for new uploads** to caption new web/CLI imports
after their stripped display JPEG is ready. The API key and spend ceiling remain
server-side environment values. Set a hard credit limit on the dedicated
OpenRouter key as the final billing guard; the app ceiling includes recorded
costs but cannot cancel requests already in flight.
