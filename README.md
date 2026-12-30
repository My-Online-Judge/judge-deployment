# judge-deployment

**Single source of truth** for running the whole Online Judge system with Docker Compose.
Every service is containerized; all configuration lives in this directory. Build contexts
reference the sibling repos (`../oj-submission-service`, `../oj-identity-service`, `../oj-problem-service`, `../oj-api-gateway`, `../oj-common`, `../judge-portal`,
`../judge-worker`, `../judge-server`) — no source is copied here.

> This directory supersedes the scattered compose files
> (`../docker-compose.integration.yml`, `../docker-compose.mock.yml`). Those are kept
> as legacy references; prefer this stack. `../judge-server/docker-compose.yml` (the qduoj setup) has been removed.

## Architecture

```
Browser
  └─ https://localhost  (80 → 308 to https)  → edge (Caddy, private-CA certificate; the only public listener)
        ├─ /api/*  → api-gateway   (Spring Cloud Gateway: CORS, client-IP boundary; accepts only CN=edge)
        └─ the rest → judge-portal (nginx, static Vue 3 build; accepts only CN=edge)
                                   ├─ /api/v1/{auth,users,roles,permissions,security}/** → identity-service ── identity-db
                                   ├─ /api/v1/problems/** → problem-service ── problem-db, MinIO (test cases)
                                   │                              ↑ gRPC :9090 (GetJudgeSpec, GetSampleTestCases)
                                   ├─ /api/v1/{submissions,languages,judge-servers}/** → submission-service ──┘
                                   └─ any other path → 404 from the gateway
                                                     ├── submission-db (Postgres 16)
                                                     └── kafka  ──produce→ submission.requested, oj.submission.events
                                                                ←consume── submission.judged
                                                                      │            └→ problem-service (statistics)
                                                                judge-worker (Python, kafka-python) ── relays each sandbox's Ping
                                                                      │  gRPC Judge/Ping :8080 (mTLS)    → submission-service:8000
                                                                      │  (sandbox-net: internal, worker + sandboxes only)   /api/judge_server_heartbeat/
                                                                      └→ judge-server ×2 (Go sandbox: no privileged, 6 caps, read-only, 1.5 GiB each)
Traces: api-gateway, submission-service, identity-service, problem-service, judge-worker ──OTLP, mutual TLS──→ jaeger (UI http://127.0.0.1:16686)
```

## Services

| Service        | Image / Build            | Host port | Purpose                          |
|----------------|--------------------------|-----------|----------------------------------|
| `kafka`        | `apache/kafka:3.8.1`     | — (internal) | Submission event bus (KRaft), heap `-Xmx512M -Xms512M`, `mem_limit` 1g: `kafka:29092` TLS + client certificate; `127.0.0.1:9092` PLAINTEXT only inside the container |
| `edge`         | `caddy:2.11.7-alpine`    | 80, 443   | The one public listener: HTTPS with the private-CA certificate, `/api/*` to the gateway, the rest to the portal, both over mutual TLS (`edge/Caddyfile`) |
| `api-gateway`  | build `../oj-api-gateway`| — (internal) | API entry behind the edge (CORS, client IP from the edge's `X-Forwarded-For`); answers only CN=`edge`; calls the services over mutual TLS; actuator `:8081` TLS + client certificate |
| `submission-service` | build `../oj-submission-service` | — (internal) | Submissions, judging, languages, judge servers; API `:8000` and actuator `:8081` TLS + client certificate (API callers allow-listed by CN) |
| `submission-db` | `postgres:16`           | — (internal) | submission-service's database (`submission`) |
| `identity-service` | build `../oj-identity-service` | — (internal) | Login, users, roles, bans; issues the tokens; API `:8000` and actuator `:8081` TLS + client certificate (API callers allow-listed by CN) |
| `identity-db`  | `postgres:16`            | — (internal) | identity-service's database (`identity`) |
| `problem-service` | build `../oj-problem-service` | — (internal) | Problems, test cases, statistics; gRPC API for submission-service; API `:8000` and actuator `:8081` TLS + client certificate (API callers allow-listed by CN) |
| `problem-db`   | `postgres:16`            | — (internal) | problem-service's database (`problem`) |
| `jaeger`       | `jaegertracing/jaeger:2.21.0` | 127.0.0.1:16686 | Tracing UI (plain HTTP, loopback only) + OTLP collector (`jaeger/config.yaml`): `:4317`/`:4318` TLS + client certificate, in-memory, at most 100000 traces |
| `judge-worker` | build `../judge-worker`  | —         | Kafka ⇄ judge-server bridge; relays sandbox status to the registry (mutual TLS); `/metrics` `:9100` TLS + client certificate |
| `judge-server` | build `../judge-server` (Go; `docker.io/thanhtuanle/judge-server`, tag `OJ_SANDBOX_TAG`) | — | Code sandbox (×2) on the internal `sandbox-net`; least privilege (no `privileged`, six capabilities, read-only root, 1.5 GiB and 2 CPUs each), see `x-sandbox` and [Go sandbox](#go-sandbox-sub-project-16); gRPC `:8080` over mutual TLS: a client certificate from the CA, and `Judge` only for `judge-worker` and `run-worker` |
| `judge-portal` | build `../judge-portal`  | — (internal) | Vue 3 frontend (nginx, TLS, answers only CN=`edge`) |
| `alertmanager` | see [Alerting](#alerting-sub-project-12) | 9093 (loopback) | Receives Prometheus's alerts; Telegram when configured |
| `grafana` | see [Dashboards](#dashboards-sub-project-12) | 3000 (loopback) | Provisioned dashboards over Prometheus |
| `node-exporter`, `cadvisor`, `{identity,problem,submission}-db-exporter`, `redis-exporter`, `kafka-exporter` | see [Observability](#observability-sub-project-12) | — (internal) | Metrics for Prometheus: the host, every container, the three databases, Redis and Kafka |

## Run

```bash
cd judge-deployment

# refuse to build from sibling repos that are off main or dirty (exit 1 on FAIL)
scripts/preflight.sh   # from a git worktree, set OJ_ROOT to the directory holding the sibling repos

# real sandbox (default): build one image at a time on this host (see Images), then start without building
for svc in identity-service problem-service submission-service api-gateway judge-worker judge-portal judge-server; do
  docker compose build "$svc"
done
docker compose up -d --no-build

# mock sandbox — offline / CI: the same builds (the mock is the same judge-server image running `judge-server mock`), then start
# without building
docker compose -f docker-compose.yml -f docker-compose.mock.yml up -d --no-build

# logs
docker compose logs -f submission-service judge-worker

# stop (keep Postgres data)
docker compose down

# stop + wipe Postgres volume
docker compose down -v
```

### Endpoints (after `up`)

| What        | URL                              |
|-------------|----------------------------------|
| Portal      | https://localhost (`OJ_PUBLIC_HOST`; http:// answers 308 to it) |
| API         | https://localhost/api/v1         |
| Swagger UI  | not published (the gateway has no host port; dev profile only) |
| Jaeger UI   | http://127.0.0.1:16686 (plain HTTP, loopback only) |
| Prometheus  | http://127.0.0.1:9090 (loopback only; scrapes the actuators over mutual TLS) |
| Alertmanager | http://127.0.0.1:9093 (plain HTTP, loopback only; alerts and silences) |
| MinIO       | https://127.0.0.1:9000 (API), https://127.0.0.1:9001 (console); loopback only |
| Kafka       | kafka:29092 inside oj-net (no host port) |
| Postgres    | identity-db, problem-db, submission-db inside oj-net (no host port) |

Clients trust the private CA: `curl --cacert pki/out/ca/ca.crt https://localhost/api/v1/languages`. Browsers need
`pki/out/ca/ca.crt` imported once (or accept the warning for local use).

## Run it on one machine (a laptop)

`scripts/local-stack.sh` starts the stack with the mock sandboxes on a laptop with Docker Desktop. Needs the sibling repos
beside this one (see `scripts/preflight.sh`), `python3`, `openssl`, `curl`, and on macOS Homebrew's bash (`brew install bash`;
the script runs itself under it).

```bash
scripts/local-stack.sh doctor   # what is missing; changes nothing
scripts/local-stack.sh init     # .env* files with random secrets, the private CA and every certificate (keeps what exists)
scripts/local-stack.sh build    # the images, one at a time (the first build downloads the Maven dependencies)
scripts/local-stack.sh up       # start and wait until healthy
scripts/local-stack.sh smoke    # log in, create a problem, submit, run: the stack answers end to end
scripts/local-stack.sh status   # containers and their memory (Kafka is capped at 1g, heap 512M)
scripts/local-stack.sh down [--volumes]   # stop; --volumes also deletes the databases and every upload
```

Then `https://localhost` is the portal and the API. Trust `pki/out/ca/ca.crt` in the browser (or accept the warning); the root
admin is `admin` with the password `local-stack.sh env` generated as `OJ_ADMIN_PASSWORD` in `.env.identity` (identity-service
sets it at its first start; `smoke` logs in with it).

What is different from the server stack:

- **Mock sandboxes** (`docker-compose.mock.yml`): the real engine needs the host's kernel (seccomp, rlimits). The Go image runs
  natively on arm64 (verified on Apple Silicon; amd64 is unverified until the VPS run), so the mock is the same image running
  `judge-server mock`: the same gRPC API over
  the same mutual TLS, the same token, hardening and healthcheck, nothing but the command differs. It answers like the real server
  where the worker can tell (one result per case of the bundle, `Ping`), and a `TRIGGER_WA`, `TRIGGER_TLE`, `TRIGGER_MLE`,
  `TRIGGER_RE`, `TRIGGER_SE` or `TRIGGER_CE` comment in the source picks the verdict; `TRIGGER_SLOW` makes the call wait
  `MOCK_SLOW_SECONDS` (default 3). The Python mock (`mock-judge-server/`) is gone.
- **No observability**: Prometheus, Grafana, Alertmanager, cAdvisor and the exporters read the Linux host (`/proc`, `/sys`,
  `docker.sock`) and are left out.
- **MinIO's console** (`127.0.0.1:9001`) is not published (`docker-compose.local.yml`); `doctor` and `up` stop when a port
  the stack needs is held by another container or process, and name it.
- **On an Apple-silicon Mac** the images build natively: the Java Dockerfiles run on `bellsoft/liberica-openjre-alpine:17`, which exists for
  arm64 and amd64 (the Temurin alpine JRE they used before has no arm64 variant, which is why this script used to swap it), and CI pushes
  both platforms to Docker Hub (`linux/amd64` and `linux/arm64`; the one tested and Trivy-scanned in CI is the amd64 build, and the push builds it again).
- `build` refuses when a service's pom pins an `oj-common` version other than the sibling checkout's: each Dockerfile compiles
  the checkout, so the image could not be built.
- **Mail** goes to smtp4dev, which delivers nothing and shows every message on `http://127.0.0.1:5080` (`smtp4dev.env`). On a
  server set the `OJ_MAIL_*` lines of `.env.identity` to any SMTP server (examples in `.env.identity.example`).
- `smoke` leaves its problem (`smoke-a-plus-b`) and submissions in the local database.

## TLS everywhere (sub-project 10)

Every hop is mutual TLS with certificates from the private CA in `pki/` (`pki/README.md`); the services admit callers by
certificate CN (`oj.tls.allowed-clients`), not by shared tokens. Only the edge is public.

### Deploy order (from `judge-deployment/`, once, before the first `up`)

1. If the site is not `localhost`, set `OJ_PUBLIC_HOST=<host>` in `.env` **first**: the edge certificate's SAN and the
   identity URLs below are built from it.
2. `pki/pki.sh init-ca` (once; refuses to overwrite) then `pki/pki.sh issue-all` (every leaf; the edge leaf names
   `OJ_PUBLIC_HOST`). `pki/pki.sh status` lists id, days left and serial.
3. `migrations/sp10-env.sh create`: backs up each `.env*` to `<file>.pre-sp10`, writes `.env.identity-db` (identity-db no
   longer receives the JWT and Google secrets), one MinIO account per service, a 48-character `JUDGE_SERVER_TOKEN`, drops
   the keys compose no longer reads (`PROBLEM_RPC_TOKEN`, `MINIO_ACCESS_KEY`, `MINIO_SECRET_KEY`, `MINIO_ENDPOINT`,
   `JUDGE_SERVER_URL`) and moves `APP_BASE_URL` / `GOOGLE_REDIRECT_URI` to `https://<OJ_PUBLIC_HOST>`. It prints names only.
4. Register the new redirect URI (`https://<OJ_PUBLIC_HOST>/api/v1/auth/outbound/google/callback`) in the Google console.
5. `docker compose up -d --build`: `tls-init` copies the certificates into the `tls` volume, then everything starts.
6. Import `pki/out/ca/ca.crt` into the browser or OS trust store, open `https://<OJ_PUBLIC_HOST>`.
7. Verify with `bash tests/tls.test.sh` (the matrix: wrong or missing client certificates must be refused on every hop).

### Rotation

Leaves live 365 days (alert `TlsCertificateExpiringSoon` names the service 30 days ahead). Re-issue with the same CA:
`pki/pki.sh issue-all`, then `docker compose up -d --force-recreate tls-init`, then restart the services
(`docker compose restart`): a subpath mount keeps the old directory until the container restarts. One service only:
`pki/pki.sh issue <id>`, re-run `tls-init`, `docker compose restart <id>`.

### The CA key is backed up

`pki/out/` holds the only copy of the CA key. `backup/backup.sh` includes `pki/out` in the nightly restic snapshot
(with the `.env*` files; `restore-drill.sh` checks the databases only, so restore `pki/out` from the snapshot by hand). Losing the CA means re-issuing everything and
re-importing the CA in every browser. A leaked CA key: `pki/pki.sh init-ca --force`, `issue-all`, redo the rotation.

### Rollback

`migrations/sp10-env.sh restore` puts the `.env*` files back from `<file>.pre-sp10`; then check out the previous commits of
this repo and of each service and `docker compose up -d --build --remove-orphans`. No data migration is involved; the
`tls` volume and `pki/out` can stay.

## Upgrading to the gateway (sub-project 0)

The api-gateway change spans four repos and must land **together**: the new judge-api image emits
no CORS headers and publishes no host port, so it only works behind `api-gateway`.

1. Clone the new repo beside the others:
   `git clone git@github.com:My-Online-Judge/oj-api-gateway.git ../oj-api-gateway`
   (without it, `docker compose up --build` fails with "path ../oj-api-gateway not found").
2. Pull `main` of `judge-api`, `judge-worker`, `oj-api-gateway` and this repo.
3. Deploy everything in one step: `docker compose up -d --build`.
4. Check: `curl --cacert pki/out/ca/ca.crt https://localhost/api/v1/languages` (from sub-project 10 on; originally `http://localhost:8000/...`) → 200 through the gateway, and
   `docker compose ps` shows `oj-api-gateway` and `oj-judge-api` healthy.

Rollback: check out the previous commit of this repo and of `judge-api`, then
`docker compose up -d --build` — judge-api publishes :8000 again and answers CORS itself. No data
changes are involved.

## Self-contained tokens (sub-project 1a)

`oj-common` (shared library) must be cloned beside the other repos; the judge-api and api-gateway
images compile it from there (`additional_contexts`). Deploy judge-api and api-gateway **together**:
judge-api no longer checks bans or revoked tokens — the gateway does, against Redis.
`JWT_SECRET_KEY` is no longer read and can be removed from `.env`.

## Extracting identity-service (sub-project 1b)

identity-service takes over `/api/v1/{auth,users,roles,permissions,security}/**` with its own
database. `oj-identity-service` must be cloned beside the other repos. Its secrets live in
`.env.identity`, read only by `identity-db` and `identity-service`: `.env` keeps no signing key and
no Google secret. The same RSA key pair moves across, so sessions survive the cutover.

Cutover runbook (all from `judge-deployment/`):

1. **Prepare, no traffic yet.** `migrations/split-env-sp1b.sh create` writes `.env.identity`
   (fresh identity-db password + a copy of the JWT and Google settings). Then
   `docker compose up -d --build identity-db identity-service` — Flyway builds the schema
   (V1) and seeds it (V2); the gateway does not route to it yet.
2. **Rehearse.** `migrations/rehearse-sp1-identity.sh` copies a restored dump of `oj-db` into a
   throwaway identity-db twice; every table must report `match`.
3. **Maintenance window.** `docker compose stop api-gateway judge-api`, then
   `migrations/run-sp1-identity.sh` — the eight identity tables are copied in one transaction and
   verified row by row; it exits non-zero on any mismatch.
4. **Switch.** `migrations/split-env-sp1b.sh strip` (removes the moved settings from `.env`;
   backup `.env.pre-sp1b`), then `docker compose up -d --build`: judge-api (Flyway V15 drops the
   `t_submissions → t_users` foreign key) and the gateway with the identity routes.
5. **Smoke test**, then re-open traffic. **Re-opening traffic is the point of no return.** Before
   it, rollback = `cp .env.pre-sp1b .env`, check out the previous commit of this repo, judge-api
   and oj-api-gateway, `docker compose up -d --build --remove-orphans` — the identity tables in `oj-db` were never
   modified. After it, identity-db holds the only up-to-date users. Once you are sure you will not
   roll back, `shred -u .env.pre-sp1b` — the backup still holds the signing key and the Google secret.

## Test cases on MinIO, the outbox (sub-project 2a)

judge-api keeps test-case files in MinIO (`sources/<slug>/<n>.in|out` in the `test-cases` bucket)
instead of on the container's disk, which lost the ones added through the API on every recreate.
Judge requests and verdict events leave judge-api through an outbox table and are sent right after
their commit (alert `OutboxBacklogStale`). Only judge-api changes; rollback = the previous judge-api
image, which runs on the V16/V17 schema unchanged.

Rollout (all from `judge-deployment/`):

1. **Record** the bundles judged today: `migrations/sp2a-bundle-hashes.sh > /tmp/sp2a-before.txt`.
2. **Deploy**: `docker compose up -d --build --no-deps judge-api`. On start, a one-time backfill copies
   every test-case file into MinIO — from the problem's current bundle, else from the copy in the
   jar — and logs `Test-case backfill done: uploaded=… orphans=[…] mismatched=[…] failed=[…]`.
3. **Orphans** are rows whose files exist nowhere; they are not judged today. `migrations/sp2a-orphans.sh`
   lists them; after checking, `migrations/sp2a-orphans.sh delete <id>…` deletes exactly those rows.
   Then `docker compose restart judge-api`.
4. **Verify**: the last backfill line reads `orphans=[] mismatched=[] failed=[]`, and
   `migrations/sp2a-bundle-hashes.sh | diff /tmp/sp2a-before.txt -` prints nothing: every problem is
   judged against exactly the bundle it was before.

## Extracting problem-service (sub-project 2b)

problem-service takes over `/api/v1/problems/**` with its own database; judge-api asks it for each
submission's limits and test-case version over gRPC (`problem-service:9090`, service token
`PROBLEM_RPC_TOKEN`), behind a circuit breaker: while it is away submissions get 503 (alerts
`ProblemServiceDown`, `ProblemServiceCircuitOpen`). Statistics move into problem-db and are kept from
`oj.submission.events`. `oj-problem-service` must be cloned beside the other repos. MinIO is shared: the
test-case files written in 2a stay where they are.

Cutover runbook (all from `judge-deployment/`):

1. **Prepare, no traffic yet.** `migrations/sp2-env.sh` writes `.env.problem` (problem-db credentials,
   generated password) and adds `PROBLEM_RPC_TOKEN` to `.env`. **Keep the running images for a rollback**
   — once oj-common is 0.2.0 the 2a images cannot be rebuilt (their poms require oj-common 0.1.0):
   `for s in judge-api api-gateway; do docker tag judge-deployment-$s:latest judge-deployment-$s:pre-sp2b; done`.
   Then build every image: `docker compose build problem-service judge-api api-gateway`, and
   `docker compose up -d problem-db problem-service` — Flyway builds the schema (V1 the problem tables, V2
   statistics) — and `docker compose stop problem-service`, so its statistics consumer is not running
   during the copy.
2. **Rehearse.** `migrations/rehearse-sp2-problem.sh` copies a restored dump of `oj-db` into a throwaway
   problem-db twice, checks that two tampered values make the verification fail and that a problem-db
   that has moved on makes a new copy refuse; it ends with `REHEARSAL OK`.
3. **Maintenance window.** `docker compose stop api-gateway` (no new submissions), then wait until no
   submission is waiting for its verdict —
   `docker exec oj-db psql -U "$DATABASE_USERNAME" -d "$DATABASE_NAME" -tAc "SELECT count(*) FROM t_submissions WHERE status IN (6, 7)"`
   prints `0` (values from `.env`). Otherwise a window longer than `JUDGE_JUDGING_TIMEOUT` (3 minutes; a
   PENDING row waits `JUDGE_PENDING_TIMEOUT`, 30 minutes) lets judge-api's reconcile job mark them SYSTEM_ERROR
   before their verdicts are read back. Then
   `docker compose stop judge-api` and `migrations/run-sp2-problem.sh` — the problem tables are copied and
   the statistics seeded from the terminal submissions in one transaction, then verified; it exits
   non-zero on any mismatch.
4. **Switch.** `docker compose up -d problem-service judge-api api-gateway`: judge-api (Flyway V18 makes
   `t_submissions.problem_slug` required) and the gateway with the problem routes.
5. **Smoke test** without changing any problem: the list and a problem page load, a submission is
   judged and its problem's accepted count goes up.
6. **Re-open traffic: the point of no return.** Before it, rollback = put the kept images back
   (`for s in judge-api api-gateway; do docker tag judge-deployment-$s:pre-sp2b judge-deployment-$s:latest; done`),
   check out the previous commit of this repo, and `docker compose up -d --no-build --remove-orphans`.
   The problem tables in `oj-db` were never modified; problem-db and its volume stay aside, unused;
   identity-service is not rebuilt in this runbook, so it keeps running as it was. The 2a judge-api runs
   on the V18 schema (it always writes `problem_slug`; Flyway ignores a migration newer than the image).
   After it, problem-db holds the only up-to-date problems — never run `migrations/run-sp2-problem.sh`
   again: oj-db's problem tables are stale from then on, and the copy refuses once problem-db holds
   anything oj-db does not (`FORCE=1` would replace it with the stale data).
7. **Smoke test the writes**: create a problem, delete it, create it again with the same slug — rejected.

## Renaming judge-api to submission-service (sub-project 3a)

What is left of the monolith is the submission side, and 3a gives it that name everywhere it runs: compose
service and container `submission-service`, its OpenTelemetry and Prometheus names (alert
`SubmissionServiceDown`), the sandboxes' `BACKEND_URL`. Its code still builds from `../judge-api` until 3b
moves it to `oj-submission-service`; the Kafka consumer group stays `judge-api-results`. The gateway now
routes `/api/v1/{submissions,languages,judge-servers}/**` to it explicitly (`SUBMISSION_URI`) and answers any
unclaimed `/api/v1/**` path with its own 404. All Java services share oj-common 0.3.0's error responses.
The runbooks above name the service `judge-api`, its name at the time.

Rollout (all from `judge-deployment/`):

1. **Record** the error responses: `PROBE_USERNAME=… PROBE_PASSWORD=… migrations/sp3a-error-responses.sh >
   /tmp/sp3a-before.txt` (an existing USER account; the script prints no credentials).
2. **Keep** the running images for a rollback:
   `for s in judge-api api-gateway identity-service problem-service; do docker tag judge-deployment-$s:latest judge-deployment-$s:pre-sp3a; done`.
3. **Rename** the service in your local `docker-compose.override.yml` too (`judge-api:` → `submission-service:`),
   then `docker compose up -d --build --remove-orphans submission-service identity-service problem-service
   api-gateway judge-server judge-server-2 prometheus` — `oj-judge-api` is removed, `oj-submission-service`
   takes its place; submissions pause for those seconds.
4. **Compare**: `migrations/sp3a-error-responses.sh | diff /tmp/sp3a-before.txt -` shows only the unclaimed
   path, now `404` from the gateway instead of `401` from judge-api (the language list differs too if a language
   was edited in between).
5. **Rollback**: re-tag the `:pre-sp3a` images to `:latest` under their old names (`judge-api` for
   submission-service), check out the previous commit of this repo, rename `submission-service:` back to
   `judge-api:` in your `docker-compose.override.yml` (Compose refuses an override entry for a service the file
   does not define), then `docker compose up -d --no-build --remove-orphans`.

## Extracting submission-service (sub-project 3b)

submission-service moves to its own repo, `oj-submission-service` (judge-api's history carried over), and its own
database, `submission-db`; oj-db is then retired. `oj-submission-service` must be cloned beside the other repos.
Its secrets live in `.env.submission`, read only by `submission-db` and `submission-service`, which no longer reads
the shared `.env`. The gateway and the sandboxes need no change: they have called it `submission-service` since 3a.

**Never start the new submission-service before the copy**: it would join Kafka consumer group
`judge-api-results` next to the running one and take verdicts for submissions it does not have. Its schema is
built by `migrations/sp3-flyway.sh`, a one-shot Flyway container on the service's own migrations.

Cutover runbook (all from `judge-deployment/`). Historical: its `docker tag judge-deployment-submission-service:latest|pre-sp3b`
commands use the image names from before sub-project 12, which now names images `docker.io/thanhtuanle/…` (see
[Images](#images-sub-project-12)).

1. **Prepare, no traffic yet.** `migrations/sp3-env.sh create` writes `.env.submission` (generated password).
   Keep the running image for a rollback:
   `docker tag judge-deployment-submission-service:latest judge-deployment-submission-service:pre-sp3b`.
   Build: `docker compose build submission-service`. Then `docker compose up -d --no-deps submission-db` and
   `migrations/sp3-flyway.sh` (V1 the submission tables, V2 the languages). **From here until step 4, never run a
   bare `docker compose up -d`** (nor `up -d` of a service that depends on submission-service, such as
   `prometheus` or `api-gateway`): it would recreate submission-service as the new one, started early. Name the
   service and pass `--no-deps`.
2. **Rehearse.** `migrations/rehearse-sp3-submission.sh` copies a restored dump of oj-db into a throwaway
   submission-db twice, checks that two tampered values make the verification fail and that a submission-db that
   has moved on makes a new copy refuse; it ends with `REHEARSAL OK`.
3. **Maintenance window.** `docker compose stop api-gateway`. Note how many submissions already ended in
   SYSTEM_ERROR —
   `docker exec oj-db psql -U "$DATABASE_USERNAME" -d "$DATABASE_NAME" -tAc "SELECT count(*) FROM t_submissions WHERE status = 5"`
   (values from `.env`) — then wait until nothing is in flight: the same command with
   `SELECT count(*) FROM t_submissions WHERE status IN (6, 7)` and with
   `SELECT count(*) FROM t_outbox WHERE published_at IS NULL` both print `0`. Then
   `docker compose stop submission-service` (the consumer group commits its offsets) and
   `migrations/run-sp3-submission.sh` — the four tables, every outbox row included, are copied in one transaction
   and verified; it exits non-zero on any mismatch.
4. **Switch.** `docker compose up -d submission-service prometheus api-gateway`: the new service resumes
   `judge-api-results` from the committed offsets; Prometheus scrapes it on 8081. Check the group:
   `docker exec oj-kafka /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server 127.0.0.1:9092 --describe --group judge-api-results`
   lists every partition with a consumer and `LAG` 0.
5. **Smoke test**: log in, submit; the verdict arrives over SSE through the gateway; the problem's accepted count
   goes up; old submission histories list completely. In Jaeger (<http://127.0.0.1:16686>, service `api-gateway`)
   the submission's trace spans api-gateway, submission-service, problem-service and judge-worker. Nothing was
   flipped to SYSTEM_ERROR by the window:
   `docker exec oj-submission-db psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "SELECT count(*) FROM t_submissions WHERE status = 5"`
   (values from `.env.submission`) prints the number noted in step 3, and the consumer group's `LAG` is back to 0.
6. **Re-open traffic: the point of no return.** Before it, rollback =
   `docker tag judge-deployment-submission-service:pre-sp3b judge-deployment-submission-service:latest`, check out
   the previous commit of this repo, `docker compose up -d --no-build --remove-orphans` (oj-db untouched; only the
   smoke submission is lost). After it, submission-db holds the only up-to-date submissions — never run
   `migrations/run-sp3-submission.sh` again (it refuses once submission-db holds anything oj-db does not;
   `FORCE=1` would replace it with stale data).
7. **Retire oj-db**: see "Retiring oj-db" below. Steps 1–6 run with the compose file of the commit that adds
   submission-db (oj-db still defined); the retirement moves to the next commit.

## Retiring oj-db (sub-project 3b, after the point of no return)

Nothing reads oj-db once submission-service runs on submission-db. Retire it in this order:

1. **Back it up**: `migrations/sp3-backup-oj-db.sh` writes `backups/oj-db-final-<date>.dump` (owner-only; it
   also holds the stale identity tables' password hashes, so it is gitignored and never pushed) and checks that
   `pg_restore --list` reads it back.
2. **Check out this commit** (the compose file without the `db` service), drop the `db:` entry from your local
   `docker-compose.override.yml` (Compose refuses an override for a service the file no longer defines), then
   `docker compose up -d --remove-orphans` — `oj-db` is stopped and removed.
3. **Strip** its credentials from `.env`: `migrations/sp3-env.sh strip` (backup `.env.pre-sp3b`, owner-only;
   `shred -u` it once you are sure).
4. **Delete** its volume once the backup reads back; the compose file no longer declares it, and this is
   irreversible: `docker volume rm judge-deployment_pgdata`.
5. **Archive** the judge-api repository on GitHub; its history lives on in `oj-submission-service`.

## Benchmarking (sub-project 5)

`bench/` holds the load and chaos harness: a separate `oj-bench` compose project, k6 scenarios, faults, and the
analysis that turns each run into CSV, charts and tables. The live stack is stopped while it runs. See
[bench/README.md](bench/README.md).

## Images (sub-project 12)

Every built service names its image `${OJ_REGISTRY:-docker.io/thanhtuanle}/<name>:<tag>` in `docker-compose.yml`
(`oj-identity-service`, `oj-problem-service`, `oj-submission-service`, `oj-api-gateway`, `judge-worker`, `judge-portal`, and the
sandbox `judge-server`, which both `judge-server` and `judge-server-2` run), with the tag `OJ_<NAME>_TAG` (`OJ_SANDBOX_TAG` for the
sandbox), else `OJ_TAG`, else `main` (`.env.example` lists the variables). Each service keeps its
`build:`, so `docker compose build <service>` tags the local build with that name and `docker compose up -d --no-build`
runs it without pulling. Build one image at a time on this host. The bench overlay runs the same names, never pulled.

The registry is Docker Hub, namespace `thanhtuanle` (public repositories): each service's CI logs in with the organization secrets
`DOCKERHUB_USERNAME` / `DOCKERHUB_TOKEN` and pushes `:<commit sha>` and `:main`. The K3s manifests name the same images (`tests/k3s-*.test.sh`
compare them with compose's). The one image still on the org's GHCR is MinIO (`ghcr.io/my-online-judge/minio:RELEASE…`, mirrored by hand): compose,
K3s and `scripts/k3d-up.sh` keep pulling it from there until it is copied to Hub. Anonymous pulls from Hub are rate-limited: on the server run
`docker login` (and give K3s's containerd a registry credential if pulls start failing with 429).

Compose v5 pulls first for a service with both `image:` and `build:`, and builds only when the pull fails. So once CI has
pushed a readable `:main`, a bare `docker compose up` on a host without the local tag runs CI's image instead of building
from the sibling checkouts. Pick the path explicitly. For a local build, run `docker compose build <service>` (one at a
time on this host), then `docker compose up -d --no-build`. For CI's images, run `docker compose pull`, then
`docker compose up -d --no-build`.

- **Rollback** to an earlier image: `OJ_<NAME>_TAG=<old sha> docker compose up -d <service>`, or for every service tagged
  alike `OJ_TAG=<shared tag> docker compose up -d`.
- **Logs** of every container rotate: json-file, 3 files of 10 MB (`x-logging`).
- **The sandbox** is the Go `judge-server`, built locally by compose from `../judge-server` (`target: release`); `OJ_SANDBOX_TAG` pins
  its tag alone. `judge-server`'s own CI pushes `docker.io/thanhtuanle/judge-server:<commit sha>` and `:main` (amd64 and arm64) on every push
  to its `main`, once that repository has the secrets `DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN` ([Go sandbox](#go-sandbox-sub-project-16)).
  The Go server is on that `main`; until the secrets exist and a push has run, that image is not on Docker Hub, and `docker compose pull`,
  the K3s manifests and the `k3s-live` CI job cannot fetch it: build it from the sibling checkout, and `docker push` it by hand if a server or
  cluster has to pull it. Rolling back to the previous sandbox is in [Go sandbox](#go-sandbox-sub-project-16). Its image is about 1.7 GB on disk
  (435 MB compressed).
- **The previous sandbox** (rollback only): `docker.io/qduoj/judge-server@sha256:a580a1643277b4ec5a103a46fe1dbfe8537c437996955f82a5a22801ec73239e`
  (the 2020-07-09 image, 2.25 GB, pinned by digest at its source; it was `x-sandbox.image` until the Go sandbox). To keep a copy that a
  Docker Hub outage cannot take away, mirror it into the org's GHCR (needs a GitHub token with `write:packages`; run it yourself):

  ```bash
  gh auth token | docker --context default login ghcr.io -u <github user> --password-stdin
  docker --context default buildx imagetools create --tag ghcr.io/my-online-judge/judge-server:qduoj-2020-07-09 \
    docker.io/qduoj/judge-server@sha256:a580a1643277b4ec5a103a46fe1dbfe8537c437996955f82a5a22801ec73239e
  docker --context default buildx imagetools inspect ghcr.io/my-online-judge/judge-server:qduoj-2020-07-09
  ```

  If the mirror's digest differs from `a580a164...` (it became an index), pin the mirror's own digest.

## Non-root containers (sub-project 12)

The four Java services, the worker and the portal run as uid 10001 (portal: nginx, uid 101). `pki/identities.txt` gives
each the matching owner, so `tls-init` chowns its certificate directory (0700) and key (0600) to it. `volume-init` chowns
the `test_case_cache` volume to 10001 before the worker starts. The portal binds 443 as uid 101 because Docker sets
`net.ipv4.ip_unprivileged_port_start=0` in a container (Docker 20.10 or newer, bridge networking). On a host where it is
not, switch to `listen 8443 ssl` in `portal/nginx-tls.conf`, `reverse_proxy https://judge-portal:8443` in
`edge/Caddyfile`, and `judge-portal:8443` in `tests/tls.test.sh`. `cap_add: NET_BIND_SERVICE` is no fallback.

`scripts/nonroot-audit.sh [project]` lists any root process in a running project (`ROOT <service> <comm>`, exit 1; else
`PASS`). Allowed to be root by default: the sandboxes, edge, minio, cadvisor and node-exporter (`NONROOT_ALLOW`).

## Observability (sub-project 12)

Prometheus (`http://127.0.0.1:9090`) scrapes, besides the services' actuators and the workers, one exporter per thing
it watches, each in its own job named after the service (`prometheus.yml`):

| Service | Image | Port | What it exports |
|---|---|---|---|
| `node-exporter` | `prom/node-exporter:v1.12.1` | 9100 | The host: CPU, memory, filesystems (host pid namespace, read-only `/proc`, `/sys`, `/`) |
| `cadvisor` | `ghcr.io/google/cadvisor:v0.60.6` | 8080 | CPU and memory of every container, labelled with its name |
| `identity-db-exporter`, `problem-db-exporter`, `submission-db-exporter` | `prometheuscommunity/postgres-exporter:v0.20.1` | 9187 | Each database, as the read-only role `oj_monitor` |
| `redis-exporter` | `oliver006/redis_exporter:v1.96.0` | 9121 | Redis |
| `kafka-exporter` | `danielqsj/kafka-exporter:v1.11.0` | 9308 | Topic offsets and consumer-group lag |

- **Mutual TLS, like every hop (sub-project 10).** Six exporters serve `/metrics` with the leaf of their own tls subpath
  and require a client certificate signed by the CA; Prometheus presents its own. node-exporter and the
  postgres-exporters read the compose config `exporter-web`, redis-exporter its `-tls-server-*` flags, kafka-exporter its
  `--server.tls.*` flags. Each runs as its image's own user, the owner `pki/identities.txt` gives its identity. None
  publishes a port. `bash tests/tls.test.sh` (section `exporters`) checks that no certificate and a foreign one are refused.
- **cAdvisor is plain HTTP** inside oj-net: it has no TLS (a documented exception, like the loopback operator UIs). It
  runs as root, not privileged, with read-only `docker.sock` and `containerd.sock`: this host's Docker keeps images in the
  containerd snapshotter, which v0.52.1 could not follow (no container was registered); v0.60.6 reads them through
  containerd. It collects only CPU and memory: the disk metrics filled about 200 MiB of kernel dentry cache charged to
  its 256 MiB cap.
- **The exporters' own connections are TLS with client certificates too.** The postgres-exporters use `verify-full`, plus
  scram as `oj_monitor`, whose password is `PG_MONITOR_PASSWORD` in `.env`. redis-exporter uses `rediss://redis:6379`.
  kafka-exporter uses `kafka:29092` as CN `kafka-exporter`, which `kafka/acls.sh` allows to describe every topic and group
  and the cluster, and nothing else.
- **Memory caps** (`mem_limit`): cadvisor 256 MiB, each of the others 64 MiB. On 2026-10-20 each used at most a third of
  its cap.
- **Bench:** the exporters are in profile `off` there (`bench/compose.bench.yml`), and the bench Prometheus reports their
  targets down.

Deploying them, once, from `judge-deployment/`:

1. `PG_MONITOR_PASSWORD` must be in `.env` (`migrations/sp12-env.sh create` generates it). Compose refuses to start
   without it.
2. `pki/pki.sh issue <id>` for each new identity: `node-exporter`, the three `*-db-exporter`, `redis-exporter` and
   `kafka-exporter`. Not `issue-all`, which re-issues every leaf (a rotation, see above).
3. `migrations/sp12-pg-monitor.sh` creates `oj_monitor` in the three running databases (`docker exec` over the Unix
   socket, password through stdin) and prints `ok <container>` for each. It is idempotent: run it again after the
   password changes.
4. `docker compose up -d --no-build`: `tls-init` installs the new leaves and `kafka-init` adds kafka-exporter's ACLs.
   Then check that every exporter target is up at `http://127.0.0.1:9090/targets`.

## Alerting (sub-project 12)

Prometheus evaluates `alerts.yml` and sends every firing alert to `alertmanager` (`prometheus.yml`, `alerting:`).
Alertmanager (`prom/alertmanager:v0.34.1`, `mem_limit` 64 MiB) groups them by `alertname`, waits 30 s, and repeats a
still-firing alert every 4 h.

- **UI and silences:** `http://127.0.0.1:9093` (plain HTTP, loopback only, like the other operator UIs). Silence an alert
  under *Silences*, or from an alert's *Silence* button; silences live in the `alertmanagerdata` volume.
- **Telegram, when configured.** Put both in `.env`, then `docker compose up -d alertmanager`:
  `ALERT_TELEGRAM_BOT_TOKEN` (from @BotFather) and `ALERT_TELEGRAM_CHAT_ID` (an integer; a group's starts with `-`;
  the bot must be a member). With either unset, alerts only show in the UI. `alertmanager/render.sh` renders the config
  at container start and prints only `alertmanager receiver: telegram` or `ui-only`; the token goes to a 0600 file in
  the container's `/tmp`, so it is not in `docker compose config` output beyond the environment passthrough. A message
  (`alertmanager/telegram.tmpl`, HTML) opens with the severity and alert name (red critical, orange warning, green resolved), then gives
  each alert's summary, description and start in Vietnam time; a resolved one says when it ended and how long it lasted. It shows at most
  five firing and five resolved alerts: over 4096 characters Alertmanager sends an error text instead of the alert.
- **Run lane:** `RunWorkerDown` (warning) fires when no `run-worker` replica answers its scrape for 15 s — Run answers
  504 meanwhile, Submit is unaffected (see "Run lane (custom test cases)").
- **Outbox:** `OutboxBacklogStale` (critical) means rows are not reaching Kafka; `OutboxDeadRow` (warning) means the relay gave
  up on a row the broker refused for good (too large, not authorised) five times, so it is never sent again. The relay sends
  outside a database transaction and a lease (`claimed_until`, 60 s) keeps two instances from sending one row. Look at the dead
  rows in submission-db: `SELECT id, topic, message_key, attempts, dead_at FROM t_outbox WHERE dead_at IS NOT NULL`. After
  fixing the cause (an ACL in `kafka/acls.sh`, a topic's `max.message.bytes`), put a row back with
  `UPDATE t_outbox SET attempts = 0, dead_at = NULL, claimed_until = NULL WHERE id = '<id>'`, or delete it when its work is
  moot (a submission whose request is lost is failed by reconcile as `Judging request lost` and can be rejudged).
- **Bench:** `alertmanager` is in profile `off` there; the bench Prometheus logs one failed notification per alert.
- Check: `bash tests/alertmanager.test.sh` (amtool in the pinned image, with and without the variables).

## Dashboards (sub-project 12)

Grafana (`grafana/grafana-oss:13.0.2`, `mem_limit` 256 MiB, container `oj-grafana`) is at `http://127.0.0.1:3000`
(plain HTTP, loopback only, like the other operator UIs). Log in as `admin` with `GRAFANA_ADMIN_PASSWORD` from `.env`.
Everything is provisioned read-only from `grafana/`, so a dashboard is changed in the repo, not in the UI.

- **Datasource:** `prometheus` (uid `prometheus`, `http://prometheus:9090`, the default).
- **Dashboards** (folder-less, tag `oj`): *OJ Overview* (`oj-overview`: verdicts per minute, judge latency p50/p95, queue
  depth, calls refused with 503 `QUEUE_FULL` per minute (submits and admin rejudges), 5xx rate and p95 latency per service, firing alerts, a
  pointer to Jaeger), *Infrastructure* (`oj-infrastructure`:
  host CPU, memory and disk; container CPU and memory from cAdvisor; Postgres connections; Redis memory; Kafka consumer
  lag) and *JVM* (`oj-jvm`: heap, GC pause time and live threads, with a `job` variable). The HighErrorRate, HighLatency and
  HostDiskAlmostFull expressions are the ones in `alerts.yml`, so a panel shows what the alert sees. The Infrastructure
  panels fill in once the exporters (sp12 task 15) are running.
- **The admin password applies only on first start.** `GF_SECURITY_ADMIN_PASSWORD` is read when the `grafanadata` volume is
  first created. A later change of `GRAFANA_ADMIN_PASSWORD` in `.env` does nothing; set the new value with
  `docker exec -it oj-grafana grafana cli admin reset-admin-password`, typing it at the prompt (never on a command line,
  where it would land in the shell history and the process list), then update `.env` to match.
- **No Jaeger datasource (deviation from spec 3.4).** Jaeger 2.21.0 removed the v1 HTTP endpoints Grafana's Jaeger
  datasource uses (release note #9260; `/api/services` answers 404). Checked on 2026-10-20 with a throwaway Grafana 12.0.2:
  the datasource health check fails ("cannot unmarshal number into ... ServicesResponse"), also with
  `GF_FEATURE_TOGGLES_ENABLE=jaegerEnableGrpcEndpoint`, which 12.0.2 accepts but which changes nothing for the health check.
  Traces are read in Jaeger's UI, `http://127.0.0.1:16686`; OJ Overview has a text panel that says so. Revisit when
  Grafana's Jaeger datasource speaks Jaeger v2's API.
- **Plugins:** `GF_PLUGINS_PREINSTALL_DISABLED=true`. By default Grafana 12 downloads three Grafana-Labs apps at start.
- **Bench:** `grafana` is in profile `off` there.
- Check: `bash tests/grafana.test.sh` (throwaway `prom/prometheus:v3.15.0` and Grafana: every panel query is valid, the
  three dashboards load) and the Grafana checks in `tests/compose.test.sh`.

## Go sandbox (sub-project 16)

`judge-server` and `judge-server-2` are the Go gRPC sandbox built from `../judge-server` (spec
`docs/superpowers/specs/2026-11-08-go-judge-server-design.md`; its own README has the build, the tests and the corpus). It replaces
the qduoj Python/gunicorn container: the same languages and verdict rules, a bounded memory budget, and `oj.judge.v1` gRPC over
mutual TLS instead of HTTP. `docker-compose.yml` changed (`x-sandbox`, `x-sandbox-health`, `x-sandbox-env`, the two services, the
workers' address and grace period), `docker-compose.mock.yml` now runs the same image as `judge-server mock`, and `mock-judge-server/`
was removed in favour of that subcommand. It goes live as one release with the worker and submission-service ([Cut-over](#cut-over)).

`judge-server`'s CI (GitHub Actions, `.github/workflows/ci.yml` in that repository) runs on every pull request and every push to its `main`: the
unit tests, the sandbox suite (`scripts/sandbox-test.sh` on an x86_64 runner, the first run of the seccomp filters off arm64), the smoke test over
mutual TLS, and a Trivy scan of the image (a CRITICAL vulnerability with a fix fails it). Only a push to `main` that passes all four then pushes
`docker.io/thanhtuanle/judge-server:<commit sha>` and `:main`, multi-arch (amd64 and arm64); that step needs the repository secrets
`DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`. Until that branch is merged and the secrets exist, no such image is on Docker Hub and compose builds the
sandbox from `../judge-server`. The `sandbox` job is the x86_64 verification the [Cut-over](#cut-over) prerequisites ask for, but it does not
replace a run on the real server: seccomp and cgroup behaviour depend on the host kernel, and a GitHub runner's kernel is not the server's.

### Memory and CPU

| | qduoj (before) | Go sandbox |
|---|---|---|
| Container cap per sandbox | 3 GiB + 1.25 GiB of tmpfs | 1.5 GiB (`mem_limit: 1536m`; tmpfs counted inside it) |
| Both sandboxes at peak | 3 GiB + 1.25 GiB of tmpfs per sandbox (the tmpfs counts inside the cgroup, so about 6 GiB real ceiling for both) | 3 GiB |
| CPUs per sandbox | 6 | 2 |
| Work space | 1 GiB `/judger` + 256 MiB `/tmp` (+ `shm_size` 256m) | 512 MiB `/work` (`exec`) + 64 MiB `/tmp`; a job's files are wiped when it ends; no `shm_size`, no `/log` volumes |
| Compile cap | 1 GiB | the request's `compile_max_memory` capped at 512 MiB (virtual) when the row gives a positive one; no address-space limit when it is `-1` (Java, Go) |
| Cases at once | all in parallel | a pool of `clamp(floor(1 GiB / reservation), 1, 8)`: a C++ case at 128 MiB reserves 256 MiB, so 4 at once |
| Jobs at once per sandbox | gunicorn workers | `MAX_JOBS` 2, no queue here (`MAX_QUEUE` 0): a third call gets `RESOURCE_EXHAUSTED` at once, the worker tries the other sandbox, then backs off 2, 4, 8 s (see [Settings](#settings)) |
| Stop | docker's 10 s | `stop_grace_period: 130s` (the server's graceful stop is 120 s); the image's entrypoint is `tini -s`, which reaps a killed run's grandchildren (compose keeps `init: true` too, redundant) |

`pids_limit` (1024), the six capabilities, `read_only`, `no-new-privileges`, `sandbox-net` and the Java policy mount are unchanged. A big
bundle now takes longer than under qduoj. The pool arithmetic of spec section 11 estimates a 20-case problem with a 1 s limit at up to about 15 s
in C++ (a pool of 4 at 128 MiB) and about 30 s in Java (a pool of 2 at 256 MiB), where qduoj took about 3 s; of these only the C++ figure was measured
(15.2 s, [Parity and memory](#parity-and-memory)), Java's and qduoj's were not. The owner accepted the cost for the memory (spec section 11), and the
worker's deadline scales with it (below). x86_64 is
unverified: everything was run on arm64 (Docker Desktop on Apple Silicon); the first x86_64 run is the server, where
`judge-server/scripts/sandbox-test.sh` must pass before the cut-over counts as done.

### Settings

Compose sets five variables (`x-sandbox-env`; the k3s sandbox containers set the same five, plus `HEALTHCHECK_SERVER_NAME`); the rest are the
server's defaults (`judge-server/README.md` has them all; to change one, add it to `x-sandbox-env`):

| Variable | Value here | Meaning |
|---|---|---|
| `TOKEN` | `${JUDGE_SERVER_TOKEN}` | additive: every call must also carry `x-judge-server-token: sha256(TOKEN)` |
| `TLS_DIR` | `/etc/oj/tls` | the sandbox's own tls subpath: `tls.crt`, `tls.key`, `ca.crt`; the server refuses to start without them and never listens in plaintext |
| `JUDGE_ALLOWED_CLIENTS` | `judge-worker,run-worker` | the client certificate CNs admitted to `Judge` (`Ping` admits any CA-signed client, for the healthcheck); an empty list stops the server |
| `LOG_FORMAT` | `json` | one JSON line per job and per failure on stderr (`docker compose logs judge-server` shows both streams) |
| `MAX_QUEUE` | `0` (the server's default is `4`) | jobs allowed to wait for a slot. The server queues up to `MAX_QUEUE` callers in a FIFO, and a queued call's wait counts against its own deadline; the worker cannot tell a queued call from one being judged and does not retry `DEADLINE_EXCEEDED`, so a call queued behind slow jobs would end as SYSTEM_ERROR. With 0 a full sandbox answers `RESOURCE_EXHAUSTED` at once and the worker fails over to the other sandbox and backs off. The 4 slots (2 per sandbox) are all there is: a burst beyond them is retried by the worker (judge lane up to 300 s, run lane 30 s) and only ends as SYSTEM_ERROR "Judge infrastructure unavailable" after that budget |
| `MAX_JOBS` | default `2` | jobs judged at once |
| `RUN_POOL_BUDGET_BYTES` | default 1 GiB | memory handed to running programs, shared by all jobs; sizes each job's pool |
| `COMPILE_MAX_MEMORY_BYTES` | default 512 MiB | ceiling over a request's compile memory limit |
| `OUTPUT_FILE_CAP_BYTES`, `OUTPUT_RESPONSE_CAP_BYTES`, `COMPILE_MESSAGE_CAP_BYTES` | default 16 MiB, 64 KiB, 64 KiB | the most a case's output file can hold (`RLIMIT_FSIZE`), the output returned per case, the compiler output returned in a compile error |

The mock (`judge-server mock`) also reads `MOCK_SLOW_SECONDS` (default 3, set in `docker-compose.mock.yml`).

### Worker deadline and shutdown

The worker's deadline for one `Judge` call is `min(JUDGE_TIMEOUT_SECONDS (30) + cases x 3 x max_cpu_time (seconds, rounded up) +
SPJ_COMPILE_ALLOWANCE_SECONDS (20, only when the problem has a checker), JUDGE_TIMEOUT_MAX_SECONDS (300))`; a Run's `cases` is its
inline count. A submission's compile may take 3 s of CPU and 20 s of wall clock (submission-service, `JudgeService`; it was 5 s, which failed a
correct program when the sandbox had just started and its disk was cold), inside the 30. The worst stretch without a Kafka poll is then MinIO 3 x 60 s plus two sandboxes x 300 s = 780 s, which is why
`MAX_POLL_INTERVAL_MS` is the worker's new default, 900000 (15 minutes), and compose does not set it; a third sandbox adds up to 300 s and needs
it raised. `judge-worker` and `run-worker` have `stop_grace_period: 6m` (one 300 s judgement plus the publish; K3s: `terminationGracePeriodSeconds: 360`).

### Job cgroups

`docker-compose.cgroup.yml` gives each sandbox a cgroup v2 per job, enforced by the kernel (judge-server README "Job cgroups", spec §14): `memory.max`,
`pids.max` and `cpu.max` over everything a job runs, and one write ends it. Without the overlay the sandboxes use `setrlimit` and the container's cap alone.

1. **Host, once** (cgroup v2 host, systemd): `sudo cp host/systemd/oj-judge-server*.slice /etc/systemd/system/ && sudo systemctl daemon-reload && sudo systemctl start
   oj-judge-server.slice oj-judge-server-2.slice`. Check `cat /sys/fs/cgroup/oj-judge-server.slice/cgroup.subtree_control` lists `cpu memory pids`.
   The slices carry the limits of `x-sandbox` (`MemoryMax=1536M`, `TasksMax=1024`, `CPUQuota=200%`): **the jobs run in the slice, outside the container's cgroup, so
   these replace the container's `mem_limit`, `cpus` and `pids_limit` for them.** Change both places together. One slice per sandbox.
2. **Start**: `docker compose -f docker-compose.yml -f docker-compose.cgroup.yml up -d`. Each sandbox mounts its slice read-write at `/oj-cgroup` and nothing else
   of the cgroup file system; the container stays unprivileged, with the same six capabilities. The log line `judge-server listening` shows `cgroup_isolation=true`.
3. **Mode**: `OJ_CGROUP_MODE=auto` (default, also the server's own default) uses the cgroups when the host gave them and otherwise runs as before, with one `WARN` ("cgroup isolation is off ...
   reason=...") that says why. After a release on the real host with `auto`, set `OJ_CGROUP_MODE=required` in `.env`: the sandbox then refuses to start
   without them and never falls back, so a sandbox that is up has the isolation. A slice without `memory.max`, `pids.max` or `cpu.max`, a missing
   controller, or a slice shared by two sandboxes is refused by the server, not used.
4. **Restart**: the server removes the empty job cgroups a crash left. A job cgroup that still has live processes belongs to another server: the sandbox
   refuses to start (`required`) or runs without cgroups (`auto`) and ends nothing.

K3s: `k3s/components/cgroup`, used by `overlays/vps`; see `k3s/README.md`, "Job cgroups".

### Recreating a sandbox

A worker keeps one gRPC channel per sandbox address for the life of its process and looks the name up again only after a long pause, so after a
sandbox is recreated (a new image, a changed `x-sandbox`) it can keep dialing the old address: it failed every call with
`Peer name judge-server is not in peer certificate` for over a minute when both sandboxes were recreated and swapped addresses. A failure
that names a certificate is permanent to the worker (an `UNAVAILABLE` whose details contain `ssl` or `certificate` is not retried), so a
submission that meets the stale address now ends as SYSTEM_ERROR `UNAVAILABLE: the judge sandbox's TLS certificate check failed` (the
address and the `Peer name judge-server is not in peer certificate` text are in the worker's log only) at once, on the judge lane and the run lane alike, instead of stalling inside the retry budget. After recreating a sandbox, recreate the workers
(`docker compose up -d --force-recreate judge-worker run-worker`) once no submission is in flight, or recreate the sandboxes one at a time
(`docker compose up -d --no-deps judge-server`, wait until it is `healthy`, then `judge-server-2`). Once the judge-worker image contains the commit
`fix(dispatcher): re-resolve the sandbox address within a second ...` (it sets `grpc.dns_min_time_between_resolutions_ms=1000`) the stale
address lasts about a second instead of over a minute: trim this note to that second and keep the order (sandboxes first, then workers).

### Checkers: the answer file and testlib

A checker runs as `<checker> <input> <user output> <answer>` and may include `testlib.h`, which the sandbox image has (the rules are in
`judge-server`'s README, "Checkers"). To deploy it on a stack that runs without it:

1. **`judge-server` and `judge-worker` first, in either order.** Checkers already uploaded keep working.
2. **Then `submission-service`,** which sends the third argument. Before it, a testlib checker makes every submission a System Error; after it,
   a checker that refuses to run unless `argc == 3` does, so change such a checker to accept 4.
3. **Bundles the old worker installed** keep expected outputs that a checker cannot read. This only matters for a problem that already
   had a checker which reads the answer file: uploading or replacing a checker makes a new bundle. To open them in place (K3s needs nothing,
   a new pod starts with an empty cache):

   ```bash
   docker compose exec judge-worker sh -c 'for i in /test_case/*/info; do d=${i%/info}
     if grep -q "\"spj\" *: *true" "$i"; then chgrp 12003 "$d"/*.out && chmod 640 "$d"/*.out; fi; done'
   ```

### Parity and memory

`scripts/parity-run.sh` is the check of spec sections 9.3 and 9.4. It submits every program of `../judge-server/testdata/corpus` (the eight
languages, plus the six checker programs one after the other on one problem, `parity-checker`) through the HTTPS gateway as the test users
`parity_1`..`parity_8`, polls each verdict and prints one line per program, `lang file expected got cases=...`, with `expected` from
`corpus.json`. It creates what it needs when absent (the users, with a random password each run, and the problems `parity-sum-128`,
`parity-sum-java` at 256 MiB, `parity-checker`, `parity-sum-20`) and exits 1 on a verdict that differs from the corpus and is not listed in
`scripts/parity-exceptions.txt` (`<lang>/<file> <got>-><expected>`, comments allowed). `tests/parity-run.test.sh` covers its refusals offline.

```bash
docker compose build judge-server && docker compose up -d --no-build   # the stack, as in Run
scripts/parity-run.sh > parity-go.txt                                  # the corpus, one submission at a time
scripts/parity-run.sh --parallel 8 --passes 2                          # 8 submissions at once, twice (memory)
scripts/parity-run.sh --latency 6                                      # cpp/ac.cpp on a 20-case problem, six times (each must be AC)
scripts/parity-run.sh --latency-worst 3                                # a program over the CPU limit on all 20 cases (each must be CPU_TLE)
```

- **Against qduoj** (an x86_64 host): start the stack from `git show 502958c:docker-compose.yml` with the pre-gRPC worker image, then
  `scripts/parity-run.sh --baseline qduoj > parity-qduoj.txt` and
  `diff <(grep -Ev '^(javascript|php) ' parity-go.txt) parity-qduoj.txt`. Only the lines of `cpp/crlf.cpp` and `cpp/stderr.cpp` may differ
  (qduoj WA, Go sandbox AC: design spec 4.3). `--baseline qduoj` does two things. It skips the eight JavaScript and PHP programs: the qduoj image
  has neither runtime, and migration `V11` (which offers them) belongs to the Go image, so on qduoj they would fail whatever the sandbox does
  (disable them by hand as in Rollback, or let the run skip them). And it makes the exceptions file accept `WA->AC` for those two programs; without
  the switch only the `REFUSED->...` lines apply, so a Go sandbox that answers WA there is a mismatch (exit 1), not an accepted divergence.
- **Memory:** compose runs one `judge-worker`, which judges one submission at a time, so 8 parallel submissions reach the sandboxes one by one.
  Scale it first, `docker compose up -d --no-deps --no-build --scale judge-worker=6 judge-worker` (the topic has 6 partitions), and read
  `docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' oj-judge-server oj-judge-server-2` every 2 s, `docker inspect -f '{{.State.OOMKilled}}'`
  and the cgroup's high-water mark, `docker exec oj-judge-server cat /sys/fs/cgroup/memory.peak` (a sample every 2 s misses a compile that
  lasts a fraction of a second; the peak does not). Recreate the sandboxes before a run so the peak starts at zero, and recreate the workers
  after them: a worker keeps the sandbox's old address (after both sandboxes were recreated and swapped addresses, a worker logged
  `Peer name judge-server is not in peer certificate` for over a minute until it was restarted, and the submissions in flight ended as SYSTEM_ERROR).
- **What the corpus cannot show through the gateway.** submission-service's source policy refuses seven programs with HTTP 400 before they are
  queued (`c/socket.c`, `python3/fork.py`, `java/exec.java`, `java/socket.java`, and `cpp/rtle.cpp`, `cpp/rtle_busy.cpp` (both REAL_TLE) and
  `cpp/tle_wait.cpp` (CPU_TLE after a wait), which include `<linux/futex.h>`), so they never reach a sandbox. The script prints them as `REFUSED` and lists them in
  `parity-exceptions.txt`; `judge-server`'s in-image tests (`scripts/run-all.sh`) are what judge them. A real-time limit (`REAL_TLE`) was
  checked by hand with a Python 3 and a JavaScript program that sleep for 5 s: verdict `REAL_TLE` on every case after 6 s.

Result of 2026-11-09 (every run with the committed script), Docker Desktop on Apple Silicon (arm64, 6 CPUs, 15.6 GiB), sandbox image
`docker.io/thanhtuanle/judge-server:main` = `sha256:5d3172abc51a62965d68d95a5d960743c192ea16f75a91ba6ffb3c058ce513bc` (`judge-server` 31df07a,
exported from git, built locally, linux/arm64: this is the image that was measured, tagged `:main` on this machine and not pulled from Docker Hub), worker image `sha256:95cf3452412037ef8ff285d27fb526e6d62efab8bcc05b50ae52e5d1cc9bca54`
(`judge-worker` 6040471):

| Check | Result |
|---|---|
| Verdicts, one at a time | 56 lines (50 corpus programs plus 6 checker runs): the 49 that reach the sandbox match `corpus.json` (including `cpp/crlf.cpp` and `cpp/stderr.cpp`: AC); 7 `REFUSED`; exit 0 |
| Verdicts, 8 at once, 2 passes | both passes identical, line by line (cases included), to the sequential table; 98 judgements, never more than 2 at once on a sandbox (`MAX_JOBS`), none refused; exit 0 |
| qduoj baseline | **not runnable on arm64**: qduoj's `libjudger` under Rosetta fails every run that has a memory limit (`rosetta error: mmap_anonymous_rw mmap failed`, RE) or the `c_cpp` filter (SE), whatever the program. Verdicts are compared with `corpus.json` only; the baseline and the diff are for an x86_64 host |
| Memory, both sandboxes | sampled every 2 s: at most 85 MiB together (0.08 GiB). Cgroup high-water marks over the whole run: 588 MiB and 78 MiB (sum 666 MiB, under the 3 GiB, and each far under its 1.5 GiB cap); `OOMKilled=false`, 0 restarts, on both. A 2 s sample misses sub-second spikes, so the peak is the figure that counts; which job caused it was not recorded |
| Latency, 20-case C++ problem, 1 s limit | AC program (`--latency 6`): 0.29 s median from submit to verdict (0.28-0.38 s). Worst case (`--latency-worst 3`, over the CPU limit on every case): 15.2 s median (15.15-15.31 s), a pool of 4 cases at once. qduoj: not measured (arm64); about 3 s is the figure of design spec section 11 |

### Cut-over

One release of four repositories: this compose change (`judge-deployment`), the gRPC worker (`judge-worker`), the submission-service image
that carries migration `V11` (`oj-submission-service`) and the sandbox image (`judge-server`). The pieces are not independent, so they go
live together (spec section 7).

- **Prerequisites.**
  1. `judge-server/scripts/sandbox-test.sh` passes on the x86_64 server (everything so far ran on arm64). The `sandbox` job of `judge-server`'s CI
     runs the same script on an x86_64 GitHub runner and is the first x86_64 verification, once it has passed; it does not replace this run, because
     seccomp and cgroup behaviour depend on the host kernel and the runner's kernel is not the server's.
  2. The sandbox image is the one `judge-server`'s CI publishes from its `main` (`docker.io/thanhtuanle/judge-server:main` or `:<commit sha>`, once the
     branch is merged and the Docker Hub secrets are set), or a local build of the same commit (`docker compose build judge-server`, then `docker push`
     it by hand before any K3s apply that has to pull it). Until the first publish nothing can pull it. The worker on this branch judges with
     `JudgeStream`, which `judge-server` has from `d386921`; an older sandbox answers UNIMPLEMENTED and the worker falls back to `Judge` (spec section
     13), so use `d386921` or later.
  3. When an x86_64 host is available, run `scripts/parity-run.sh --baseline qduoj` once against the old stack ([Parity and
     memory](#parity-and-memory)). Not on a production host: the script leaves `parity_1`..`parity_8` and the `parity-*` problems behind.
- **Ordering hazards.** `V11` offers JavaScript and PHP from the next start of submission-service; on the qduoj stack every submission in
  them fails. The gRPC worker cannot talk to qduoj: every judgement waits 300 s, then ends as SYSTEM_ERROR. CI pushes `:main` for `judge-worker`
  and `oj-submission-service` on every merge (and for `judge-server` once its Docker Hub secrets are set), and compose and `overlays/vps` default to `main`, so a merge in one repository can reach the server
  before the others. Either pin `OJ_WORKER_TAG` and `OJ_SUBMISSION_TAG` in `.env` to the images that run now until the switch (CI tags an image
  with the full 40-digit commit sha; the last commits before the cut-over work were `judge-worker` `b0f41d9` and `oj-submission-service`
  `19d767a`), and `OJ_SANDBOX_TAG` to the sandbox image you tested (no Go image existed before; the old compose file names the qduoj sandbox by
  digest), or merge and deploy the four repositories together.
- **Switch compose, worker and submission-service in one `up`.** Set the new `OJ_WORKER_TAG` and `OJ_SUBMISSION_TAG` in `.env`, then:

  ```bash
  docker compose build judge-server                                    # the tested sandbox, built from ../judge-server
  docker compose pull judge-worker run-worker submission-service       # by name: a bare `pull` also asks for judge-server:main
  docker compose up -d --no-build                                      # sandboxes, both workers and submission-service (V11) at once
  ```

  A bare `pull` fails for the sandbox until CI has published it, and afterwards it would replace the local build under the same tag. With the image
  from `judge-server`'s CI instead, skip the `build` and run a bare `docker compose pull`.

  K3s follows the same order: have the sandbox image on Docker Hub (CI's push, or your own `docker push`), pin the tags (`k3s/scripts/pin-images.sh`, or per image in `overlays/vps/kustomization.yaml`),
  and change the judge pods and submission-service in one `kubectl apply -k k3s/overlays/vps`, so `V11` and the gRPC worker arrive together.
- **Verify.** Both sandboxes are `healthy` in `docker compose ps`; `min by (sandbox) (oj_sandbox_up)` is 1 for both; `scripts/parity-run.sh` ends with
  exit 0 (it leaves 8 `parity_*` users and four public `parity-*` problems: remove or hide them afterwards); one real submission in each of the eight languages, JavaScript and PHP included, gets its
  verdict. If a check fails, roll back as below.

### Rollback

The cut-over is a compose change plus the worker image plus one migration, and on K3s the judge pod manifests; there is no dual-transport
period, so a rollback reverts all of them, in this order. `502958c` (the merge of pull request #25) is the last commit before the cut-over.

Handle JavaScript and PHP first. A submission in either that is still queued in Kafka when the sandbox goes back to qduoj, and a later rejudge of an
accepted one, is judged by qduoj, which has neither runtime, and fails. Wait until the queue is drained
(`docker exec oj-kafka /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server 127.0.0.1:9092 --describe --group judge-workers` shows no lag) and disable the
two languages (step 3) so no new ones arrive; do not rejudge JavaScript or PHP submissions while qduoj judges.

1. **Compose.** `git checkout 502958c -- docker-compose.yml docker-compose.mock.yml mock-judge-server` (the mock directory comes back with it).
   That puts the qduoj image (`docker.io/qduoj/judge-server@sha256:a580a164...`, see Images) back in `x-sandbox`, with its 3 GiB caps and the HTTPS
   mutual-TLS `/ping` healthcheck. A `git revert` must undo every commit that changed `docker-compose.yml` since `502958c`, newest first
   (`git log --oneline 502958c..HEAD -- docker-compose.yml`: `ebd645c` (`MAX_QUEUE`), `3d78263`, `245a4e2`, `9bacab8`, `65e78f6`); reverting
   one of them alone conflicts or leaves a half-state.
2. **Workers.** The gRPC worker cannot talk to qduoj: run the worker image of the tag before the cut-over (the shas pinned in Cut-over),
   `OJ_WORKER_TAG=<previous tag> docker compose up -d --no-build judge-worker run-worker` (build or pull it first).
3. **submission-service.** Pin `OJ_SUBMISSION_TAG` to an image from before the checkers' answer file ([Checkers](#checkers-the-answer-file-and-testlib)):
   qduoj fails on the `{answer_file_path}` a newer one sends, so every problem with a checker would end as SYSTEM_ERROR. Its database needs no
   rollback: `V10` (Python 3 compiles to `solution.pyc`) works on qduoj as well. `V11` has already run and stays run, whichever tag is
   deployed, and it offers JavaScript and PHP, which the qduoj image cannot judge. Disable them by hand (takes effect at once, nothing caches the
   language list):

   ```bash
   docker exec -i oj-submission-db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"' <<'SQL'
   UPDATE t_languages SET is_disabled = true WHERE identifier IN ('javascript','php');
   SQL
   ```

   Going forward again, set them back with `is_disabled = false` (V11 does not run twice).
4. `docker compose up -d --no-build`, then check `docker compose ps` (both sandboxes `healthy`) and the worker's `oj_sandbox_up`. The tests that
   assert the Go sandbox (`tests/compose.test.sh`, `tests/k3s-judge.test.sh`) fail on the restored files until the cut-over is redone.
5. **K3s.** The judge pods' image, environment, init container, probes, `MAX_POLL_INTERVAL_MS` and grace period changed in `0b7eab9`, `9bacab8`,
   `685ed66` and the `MAX_QUEUE` commit. If a cluster has applied them,
   `git checkout 502958c -- k3s/base/judge/judge.yaml k3s/overlays k3s/scripts` and `kubectl apply -k k3s/overlays/vps`, with the worker and
   submission-service tags pinned to the earlier images (`k3s/scripts/pin-images.sh <sha>` sets all seven to one tag; edit
   `overlays/vps/kustomization.yaml` for one image). Not `k3s/` as a whole: `k3s/base/data/init-scripts.yaml` also holds the unrelated Kafka ACLs
   (`48dd270`). If no cluster has applied the new manifests (a cluster pulls the sandbox image from Docker Hub, where it exists only once `judge-server`'s CI has published it or someone pushed it by hand), K3s was not cut over and there is nothing to revert.

Sandboxes recreated on their own later: see [Recreating a sandbox](#recreating-a-sandbox).

## Configuration

Shared knobs live in **`.env`**. No service loads it through `env_file`: each gets only the variables it
needs through `${VAR}` interpolation, and its database settings from its own file (`.env.identity`,
`.env.problem`, `.env.submission`).
Copy `.env.example` → `.env` to start from a clean template.

Notes:
- `api-gateway` does **not** load `.env`; compose passes it only the service URIs, the profile and
  the OpenTelemetry settings. submission-service is not published on the host — everything goes
  through the HTTPS edge (`https://localhost/api/v1`; the gateway has no host port).
- `.env` holds **container-network** addresses (`kafka:29092`). The worker's sandbox addresses are fixed in compose
  (`JUDGE_SERVER_URL: judge-server:8080,judge-server-2:8080`: gRPC, `host:port`; the worker accepts `https://host:port` too, and
  TLS comes from its `OJ_TLS_DIR`, not from the prefix).
- `.env` and every `.env.<service>` hold secrets: keep them mode 600 (`chmod 600 .env`).
- One `JUDGE_SERVER_TOKEN` is shared by api, worker, and judge-server (the sandbox's `TOKEN`; the worker sends its sha256 in the
  `x-judge-server-token` metadata, on top of the client certificate).
- `problem-service` does not load `.env` either: it reads `.env.problem` (its database) and compose
  passes it MinIO and Kafka; submission-service likewise reads `.env.submission` plus Kafka, Redis and
  the judge-server token. submission-service calls problem-service's gRPC API over mutual TLS: its
  certificate (CN `submission-service`) replaced `PROBLEM_RPC_TOKEN`.
- `submission-service` runs the profile in `.env.submission` (the image's default is **dev**, baked in via
  `pom.xml`); both serve the API on **8000** and actuator on **8081**.
- `GOOGLE_REDIRECT_URI` must match the Google console. It points at the Vite dev origin
  (`:5173`); if you drive OAuth through the containerized portal (`https://<OJ_PUBLIC_HOST>`), update
  both the `.env` value and the console.
- Google sign-in links an existing account that has no Google id yet (for example one an admin created) only when
  Google vouches for the address: a `@gmail.com` address, or a Google Workspace account. Any other Google account with
  that email is refused (`reason=GOOGLE_LINK_NOT_ALLOWED`) and its owner signs in with the password. A Google account
  whose email matches no account still gets a new one.

### Run lane (custom test cases)

The portal's **Run** button (`POST /api/v1/submissions/run`, `docs/superpowers/specs/2026-10-24-run-code-design.md`)
judges the user's code on the sample case and their own inputs and answers synchronously; nothing is stored. It goes
through its own lane: submission-service publishes `run.requested` (the cases inline, a deadline) and waits for
`run.judged`; **`run-worker`** — the judge-worker image on its own topics, consumer group `run-workers` and certificate
identity `run-worker`, no MinIO, no heartbeat relay — judges in the same sandboxes. Submit never queues behind Run and
Run never behind Submit.

- **submission-service instances:** each instance reads all of `run.judged` in a consumer group of its own,
  `run-results-<RUN_INSTANCE_ID, else HOSTNAME>` (ACL: `kafka/acls.sh`, prefix `run-results-`), and completes only the runs
  whose reply names it: the request carries `replyTo` (the instance's id) and the worker echoes it. The pending runs live in
  the memory of the instance that took the request, so with one shared group a reply could reach the wrong instance and end
  in 504. A reply that names another instance is dropped silently; one without `replyTo` (an older worker, a run in flight
  during an upgrade) is tried by every instance, as before. Admission (`RUN_MAX_INFLIGHT`) is still per instance.
- **Replicas:** two by default (`deploy.replicas`); `docker compose up -d --scale run-worker=N` changes it. One replica
  judges one run at a time (the sandbox runs a run's cases in parallel, not runs).
- **submission-service knobs** (`.env`, optional): `RUN_COOLDOWN_SECONDS` (3, per user), `RUN_MAX_INFLIGHT` (20: runs
  one instance keeps waiting; beyond it 503 `RUN_BUSY` — keep it around replicas × 10), `RUN_TIMEOUT` (45s: then 504
  `RUN_TIMED_OUT`, and the worker skips a run past its deadline — `oj_run_expired_total`). Also one pending run per
  user (429 `RUN_IN_PROGRESS`); limits of 6 cases and 64 KiB per input or expected output are fixed in the service.
- **Rollout (once):** add `run-worker` to `pki/identities.txt` (done), `pki/pki.sh issue run-worker`, then
  `docker compose up -d`: `tls-init` installs the certificate, `kafka-init` adds the ACLs (`kafka/acls.sh`),
  submission-service creates the topics, the replicas join. Rollback: stop `run-worker`, redeploy the previous
  submission-service image; the topics and ACLs persist harmlessly.
- **Alert:** `RunWorkerDown` (warning) when no replica answers its scrape (job `run-worker`, found through DNS like
  `judge-worker`). Metrics: `oj_run_*` on submission-service (latency, outcome, inflight, refused, timed_out,
  late_replies, unreadable_replies), `oj_run_expired_total` on the run-workers.

### Root admin password

identity's V2 migration seeds the root admin `admin` with a published default password. While admin still has it,
identity-service replaces it at startup with `OJ_ADMIN_PASSWORD` from `.env.identity`, and refuses to start when that is
empty, the seed itself, or shorter than 8 characters without a letter and a digit (oj-identity-service README "Root
admin password"). The `DefaultAdminPassword` alert (gauge `oj_identity_default_admin_password`) stays as a second line.
On this host the password was changed on 2026-10-21 and kept in `.env` as `OJ_ADMIN_PASSWORD`: move that line to
`.env.identity` (0600, in the restic backup with the other secrets; it reaches the K3s Secret `env-identity` and Vault
with the rest of the file). Read it without printing it, for example for the seed loader:
`OJ_PASSWORD=$(grep '^OJ_ADMIN_PASSWORD=' .env.identity | cut -d= -f2-) python3 seed/problems/load.py`. To change it
again: `PUT /api/v1/users/me/password` as the admin (`currentPassword`, `newPassword`; every admin session ends), then
update `.env.identity` (on the K3s server nothing: the value is not read again). The bench stack seeds its own throwaway identity-db, whose admin gets the same `OJ_ADMIN_PASSWORD`
(`bench/seed.sh` passes it to k6; `BENCH_ADMIN_PASSWORD` overrides it).

### Overload and verdict-correctness knobs (sub-project 11)

Defaults are in the services; none of these needs setting. submission-service reads the first three from
`.env.submission` (its `env_file`); the worker's is not passed by compose, so changing it means adding
`JUDGE_INFRA_RETRY_SECONDS` to the `judge-worker` `environment` (and to the allowlist in `tests/compose.test.sh`).

| Variable | Default | Meaning |
|---|---|---|
| `JUDGE_JUDGING_TIMEOUT` | `6m` | A JUDGING submission older than this is marked SYSTEM_ERROR (`Judging timed out`). Keep it above judge-worker's `JUDGE_TIMEOUT_MAX_SECONDS` (300 s) plus the publish, or a slow judging still running loses its verdict; the worker restarts the clock when it fails over to another sandbox. Replaces `JUDGE_STUCK_TIMEOUT_MIN`. |
| `JUDGE_PENDING_TIMEOUT` | `30m` | A PENDING submission whose judge request left the outbox longer ago than this is marked SYSTEM_ERROR (`Judging request lost`) — but only when no worker has started an *older* submission in the last `JUDGE_PENDING_PROGRESS_WINDOW`. A long queue drained in order is waiting, not lost; one that newer submissions overtook (its record was skipped) or nobody works on is failed. A request whose outbox row is dead (`OutboxDeadRow`) counts as not sent. |
| `JUDGE_PENDING_PROGRESS_WINDOW` | `5m` | How far back the PENDING rule looks for a worker's start (`submission.started`) of an older submission before it believes a request was lost. After the last worker dies, queued submissions fail at most this long after the timeout. |
| `JUDGE_MAX_QUEUE_DEPTH` | `500` (live: `200`) | PENDING + JUDGING submissions allowed at once; beyond it a submit gets 503 `QUEUE_FULL` with `Retry-After: 30` (counted in `oj_admission_refused_total`). A problem rejudge queues only as many of its newest submissions as there are free slots, and gets 503 only when there is none. |
| `JUDGE_INFRA_RETRY_SECONDS` | `300` | Worker: how long it retries MinIO / sandbox failures (2 s, 4 s, 8 s ... capped at 60 s) before giving up with `Judge infrastructure unavailable`. |

Sizing `JUDGE_MAX_QUEUE_DEPTH`. The wait of the last queued submission is about depth ÷ verdict throughput, and one
worker gives about 0.37 verdicts/s on A+B (`bench/REPORT.md` §4: 2.20/s for 6 workers). The code default 500 is sized
for the 6-worker bench (judge p95 292 s at 500, REPORT §13). Live runs `200` (`.env.submission`): about 9 minutes with
the one worker, under the 30-minute PENDING timeout. **Scaling the workers means raising the cap**, and the
`JudgeQueueBacklog` threshold (150) must stay below the cap, or the alert can never fire. A problem rejudge on a busy
queue queues only the newest submissions that fit; its answer's `queued` says how many.

With the live cap (200) below the batch size (500), even an idle queue takes at most the free slots. A repeated
**unfiltered** problem rejudge takes the newest finished submissions again, including the ones it just rejudged, so the
older ones are never reached. To reach them, filter with `?status=<verdict>` (rows that change verdict leave the filter),
rejudge them one by one, or raise `JUDGE_MAX_QUEUE_DEPTH` for the operation.

The bench stack (`bench/`) reads these same env files, so a bench run inherits `JUDGE_MAX_QUEUE_DEPTH=200` from
`.env.submission`. `bench/REPORT.md` §13 was measured at 500: a run that needs 500 must set it on purpose and say so in
its report. It also reads the same `.env.identity`, where the access token now lives 15 minutes
(`JWT_ACCESS_TOKEN_EXPIRATION=900000`, `migrations/sp12-env.sh`); `bench/k6` logs every user in once in `setup()`, so a
k6 phase that runs longer than 15 minutes after its login meets expired access tokens. Today's runs fit (the longest
step is 600 s); this is a limit to remember when adding a longer one.

### Login limits (sub-project 12)

identity-service counts failed password logins in Redis (the pair and the account count a login before its password is
checked, so a burst of guesses cannot get past them):

- per (username, IP) pair: 5 failures in 5 minutes lock that pair for 5 minutes (keys `oj:rl:login:pair:<username>|<ip>`);
  the 4th and 5th failures also wait 2 s and 4 s;
- per account: 50 failures in an hour shut the account for an hour to every browser that never signed in to it
  (`oj:rl:login:account:<username>`). The account is never disabled;
- per IP: 30 failures in 5 minutes ban the address from the whole API until an admin lifts the ban on the Security page
  (`oj:rl:login:ip:<ip>`; a private address is locked for 5 minutes, never banned). Only failures count toward it: correct logins never do, however many arrive at once;
- a browser that signed in to an account before (HttpOnly cookie `trustedDevice`, 180 days) is counted alone: 5
  failures lock only that browser for 5 minutes (`oj:rl:login:device:<hash>`), and what strangers do to the account does
  not reach it. A password change or reset cancels every such cookie;
- `PUT /users/me/password`: the check takes a place before the current password is checked, 5 places per 5 minutes per
  user (`pwchange:<user id>`), so parallel guesses cannot all reach the password check. The sixth request is the single
  probe and everything after it gets `429`. A 5th wrong current password locks password changes for 5 minutes. A
  success, or an outcome that says nothing about the current password (`PASSWORD_UNCHANGED`, `PASSWORD_INVALID`), hands
  its place back.

Known limits: a lab behind one NAT address shares the IP limit, so 30 wrong passwords from the whole lab within 5 minutes
**ban the whole lab** until an admin lifts it; trusted browsers behind a banned address are refused with it, the admin's
too (lift the ban from another network); and while someone attacks an account, a new browser waits up to an hour for its
first password login to it (Google sign-in and trusted browsers still work). An account also counts its logins
still in flight, so more than 50 simultaneous logins to one shared account (a class on a demo account) get `429` with
`Retry-After: 2` until the one attempt let past the limit has been checked, and a wrong password among them shuts the
account to new browsers for an hour. As correct logins do not count toward the IP limit, it is decided after the password check: a
burst of parallel guesses against many different usernames from one address gets a password check each until the 30th
failure bans the address, as before sub-project 12 (the pair and account limits still bound each account).

For a lab or a contest, raise the limits before the session in `.env.identity`: `OJ_LOGIN_IP_LIMIT` (default 30; for
example `OJ_LOGIN_IP_LIMIT=300` for a hall of 150 behind one address) and `OJ_LOGIN_ACCOUNT_LIMIT` (default 50; for a
shared account), then `docker compose up -d --no-deps identity-service` to recreate it. Both must be at least 1:
identity-service refuses to start with a lower value (0 included) and names the variable in the error. To relax the
limits for a contest, raise them; there is no setting that turns them off.

An address's ban is lifted on the Security page (Bans). There is **no admin endpoint** to clear a lock: it ends by itself
after 5 minutes, an account's after an hour. To clear one earlier, delete both
the lock key and the counter of the same suffix in Redis (with only the lock gone, a counter over its limit locks the
key again at the next attempt, or for an address at the next failure), for example for the pair `alice|10.0.0.5`:

```bash
docker exec oj-redis redis-cli --tls --cacert /etc/oj/tls/ca.crt --cert /etc/oj/tls/tls.crt --key /etc/oj/tls/tls.key \
  del 'oj:rl:lock:pair:alice|10.0.0.5' 'oj:rl:login:pair:alice|10.0.0.5'
```

For an account use `oj:rl:lock:account:<username>` and `oj:rl:login:account:<username>`; for an address,
`oj:rl:lock:ip:<ip>` and `oj:rl:login:ip:<ip>`. Redis fails open: while it is down, no limit applies.

### Messages to the admins

"Contact an admin" (the site's footer and the admin login page) sends `POST /api/v1/contact`, the one request the gateway
lets a banned client make. Each address may send 3 an hour (`oj:rl:contact:<ip>`; refused while Redis is down). Admins
read and settle them on the Security page, tab Messages. The alert `ContactMessageWaiting` tells Telegram that a message
waits, never what it says; it repeats every 4 hours until all are marked as handled.

### Sessions (sub-project 12)

An access token lives `JWT_ACCESS_TOKEN_EXPIRATION` (15 minutes), and its cookie lives exactly as long; the refresh
cookie lives 7 days at `Path=/api/v1/auth`, but the session itself ends `JWT_REFRESH_TOKEN_EXPIRATION` (3 days) after
the login, however often it is refreshed (rotation keeps the first login's expiry). A disable, a soft delete, a role change, a password change or reset, a
refresh-token reuse and a logout end every session of the user at once: identity-service writes a cutoff
(`oj:token:revoked-before:<user id>`) and the gateway strips every access token of that user issued before it. The cutoff
stays in Redis for `OJ_SESSION_REVOCATION_MARKER_TTL` (default `25h`, never less than the access-token lifetime plus a
minute), so it also covers the 1-day access tokens issued before sub-project 12 was deployed; a 16-minute cutoff would
let those back in for the rest of their day. The cost is one small Redis key per revoked user for 25 hours.

Revocation precision (sub-project 14). identity-service now puts the claim `iat_ms` (issue time in epoch milliseconds)
in every access token, and a revocation writes a second cutoff, `oj:token:revoked-before-ms:<user id>`, next to the
seconds key. The gateway compares a token that has `iat_ms` against the millisecond cutoff, so a login a few
milliseconds after a logout or a role change keeps its session. The gateway's old 2-second rule (a whole-second
comparison) now applies only to tokens minted before sub-project 14 was deployed, which are gone within 15 minutes. The
order of deployment does not matter: an older gateway reads the seconds key as before, and a newer gateway falls back to
it for any token without `iat_ms`. Nothing needs configuring.

### Handles, checker keys, avatars and logs (sub-project 14)

Public handles. A Google account no longer has its email address as its username. A new Google sign-in gets a handle
made from the Google display name: diacritics removed (Vietnamese included, `đ` becomes `d`), lowercase, letters,
digits and `_` only, at most 32 characters, and a numeric suffix (`_2`, `_3`, ...) if the handle is taken. A name that
leaves nothing usable becomes `user` plus 6 random hex digits. The email address is never used for the handle and stays
in the `email` field. Notes for the operator:

- identity's Flyway migration V8 replaced the email usernames of the existing accounts when sub-project 14 was deployed
  (the oldest account gets the plain handle). Soft-deleted accounts keep theirs. V8 logs only a count.
- An admin password reset on a Google account logs in with the handle, not the email address. Tell the user the handle
  (`GET /api/v1/users/<id>` as an admin shows it).
- Admin search by email in the submission list is gone: `/users/public/<name>` answers `404` for any name containing
  `@`, for every caller. Admins search submissions by handle, and find a user by email only in the user list.
- Rollback: V8 stays. An older identity image starts on a V8 database (Flyway ignores a newer migration) and serves the
  handles as usernames. A Google account created during a rollback gets an email username again; it gets its handle at
  its next sign-in on sub-project 14. Going back to email usernames would need a backup taken before the deploy and
  would undo everything written since, so it is not offered.

Checker sources. problem-service stores a custom checker at `sources/<slug>/spj-<sha256>.cpp` in the test-case bucket,
where the hash is the problem's checker version. An upload never overwrites or deletes another key, and removing a
checker deletes nothing, so old keys stay (at most 64 KiB each) and no clean-up job exists yet. A checker stored under
the old key `sources/<slug>/spj.cpp` is still read while its hash matches the version. After a rollback to the
sub-project 13 image, re-upload any checker that was uploaded on sub-project 14: the older image reads only
`spj.cpp`. When the stored source does not match its version, the judge spec fails and the submit is refused with
`PROBLEMS_UNAVAILABLE` (503). problem-service logs a WARN; submission-service logs an ERROR line,
`checker source missing for <slug>`, besides the handler's WARN `PROBLEMS_UNAVAILABLE (503), Retry-After 5s`.

Avatars. Public profile reads (`/users/public/...`) carry no avatar at all, and every profile page shows initials
only, the owner's own included. The header's account menu and the admin screens (the admin layout and `/admin/users`)
still show the Google picture, and the portal loads it with `referrerpolicy="no-referrer"`, so Google sees no page
address.

Logs. A 4xx answer with an error code logs one WARN line, `CODE (status): message`, with no stack trace; that
includes 404 codes such as `USER_NOT_FOUND`. Other 4xx answers also log one WARN line with no stack trace, in their own
form (`Bad request: ...`, `Already exists: ...`, `Validation failed: ...`, `Access denied: ...`, and `No resource: ...`
or `No handler: ...` for an unknown path); an invalid argument whose message is withheld still logs its stack trace.
Two answers log only at DEBUG, so they do not show at the default level: a 404 for a missing record (`Not found: ...`)
and a 429 rate-limit refusal (`CODE (429), Retry-After Ns`). A 5xx refusal that is a deliberate overload answer
(`ACCOUNT_BUSY`, `QUEUE_FULL`, `STREAMS_FULL`, `PROBLEMS_UNAVAILABLE`) logs one WARN line, `CODE (status), Retry-After
Ns`. Other 5xx answers keep their ERROR and stack trace, and a missing checker source also logs an ERROR line in
submission-service (see Checker sources). When looking for a refusal, grep for the code, for example
`docker logs oj-identity-service 2>&1 | grep ACCOUNT_BUSY`.

Dependabot. The `ignore` rules in the repos' `.github/dependabot.yml` (springdoc majors, Spring Cloud minors and
majors, the docker `maven` image) also suppress security-update PRs: a security alert on springdoc or Spring Cloud
whose fix needs a Boot 4 line is handled by hand (the alert still shows in the Security tab).

### Deploying sub-project 11: backfill `last_status`, check the statistics

Once, after problem-service has started with Flyway V5 and before any rejudge, from `judge-deployment/`:

```
migrations/sp11-last-status.sh     # fills t_processed_verdicts.last_status from submission-db; prints "backfilled <n> last_status value(s)"
scripts/stats-check.sh             # PASS, or one "MISMATCH <problem_id> <verdict> submissions=<a> stats=<b>" line per difference (exit 1)
```

The backfill only touches rows where `last_status` is NULL, so it can be run again (the second run prints
`backfilled 0`). A rejudge of a submission whose `last_status` is still NULL leaves the statistics alone. PENDING and
JUDGING submissions are not counted by either side; every terminal status is. Both scripts use `docker exec ... psql`
over the Unix socket and print counts only; `SUBMISSION_DB_CONTAINER` and `PROBLEM_DB_CONTAINER` override the container
names. `bash tests/sp11-stats.test.sh` checks them on throwaway containers.

Rollout notes. After deploying sub-project 11, look for `republishing <slug> failed` in the problem-service log: a
problem that fails keeps the `.bundle-format` marker unwritten, so the republish pass runs again on every start until it
succeeds. After a rollback during which a test case was edited, remove the marker before deploying sub-project 11
again, so the pass re-runs (inside `oj-minio`, over TLS, as `backup/backup.sh` does; `$BUCKET` is `MINIO_BUCKET`):

    docker --context default exec -e BUCKET="$MINIO_BUCKET" oj-minio sh -c \
      'SSL_CERT_FILE=/etc/oj/tls/ca.crt MC_HOST_local="https://$MINIO_ROOT_USER:$MINIO_ROOT_PASSWORD@localhost:9000" mc rm "local/$BUCKET/.bundle-format"'

### Replaying a dead-letter topic

Alert `VerdictDeadLettered` (verdicts on `submission.judged.dlq` not applied) and `ProblemStatsDeadLettered`
(records on `oj.submission.events.dlq` not counted) mean a consumer gave up on a record. Fix the cause first
(the service log names it), then copy the records back:

    scripts/replay-dlq.sh submission.judged.dlq submission.judged
    scripts/replay-dlq.sh oj.submission.events.dlq oj.submission.events [--max N]

The script runs in `oj-kafka` (override with `KAFKA_CONTAINER`) on its loopback listener, keeps record keys, and
prints `replayed <n> record(s) from <dlq> to <target>`. Its consumer group `dlq-replay` commits offsets, so a
second run copies only records not copied before. It reads for 10 s after the last record, so it takes a little
longer than the copy itself. A replayed record that fails again returns to the dead-letter topic.

If writing to the target fails, the script exits non-zero and prints a reset command, because the group's offsets were
already committed. Run it to read the records again (re-copying is safe: the consumers are idempotent, except for the
rejudge caveat below):

    docker --context default exec oj-kafka /opt/kafka/bin/kafka-consumer-groups.sh --bootstrap-server 127.0.0.1:9092 \
        --group dlq-replay --topic <dlq-topic> --reset-offsets --to-earliest --execute

Replaying `submission.judged.dlq`:

- A replayed verdict applies only to a submission that is still PENDING or JUDGING (status 6 or 7). Once the reconcile
  job marked it SYSTEM_ERROR (`Judging timed out` / `Judging request lost`), the replay is a no-op (the log says
  "late or duplicate verdict"): rejudge that submission instead (`POST /api/v1/submissions/{id}/rejudge`).
- A dead-lettered verdict of an earlier generation (the submission was rejudged since) is ignored: 0 rows, logged as
  late or duplicate. Verdicts carry their generation (`rejudgeCount`) from sub-project 12 on (requests queued by the new submission-service and judged by the new worker); a record without
  one (dead-lettered before that deploy) is still applied as before, so replay those only for submissions not
  rejudged since.
- After a Kafka outage longer than about 2.5 minutes, in-flight judgements may have been timed out; rejudge them with
  `POST /api/v1/problems/{slug}/rejudge?status=5`.

Limits: a record with a null key replays with the literal key `null`; a record containing a raw newline, or no tab
between key and value, cannot be replayed with this script.

Replaying `oj.submission.events.dlq` is safe for first verdicts. A REJUDGE event carries its generation
(`rejudgeCount`) from oj-common 0.10.0 on: one replayed after a newer rejudge of the same submission is ignored by
problem-service (statistics and contest score keep the newer verdict; logged as "generation … is older than the
counted generation …").

**Warning.** A REJUDGE event without a generation (dead-lettered before the oj-common 0.10.0 submission-service was
deployed) cannot be ordered: replayed after a newer rejudge of the same submission, it moves the statistics back to the
older verdict. Replay those only when no newer rejudge happened for those submissions, or run `scripts/stats-check.sh`
afterwards.

## Host notes (this machine)

The compose files are daemon-agnostic, but on this host there are two Docker daemons and
some local quirks worth recording:

- **Runs on the snap Docker daemon (`default` context), not Docker Desktop.** Docker
  Desktop's VM breaks Alpine/**musl** images — `apache/kafka:3.9.0`'s `/bin/bash` throws
  `Error relocating … symbol not found` and the container exits 127. The identical image
  (same digest) runs fine on the snap daemon. So manage this stack with the `default`
  context:
  ```bash
  docker --context default compose up -d --build
  docker --context default compose ps
  # or make it the default: docker context use default
  ```
- **Kafka has no host port.** Services and the worker use `kafka:29092` (listener `INTERNAL`: TLS, a client
  certificate from the private CA required). Tools run inside the container (`docker exec oj-kafka …`, the
  healthcheck, the bench drain) use the PLAINTEXT listener `LOCAL` on `127.0.0.1:9092`, which nothing else can reach.
  A client's principal is its certificate's CN, and each service may use only its own topics and consumer group: the
  one-shot `kafka-init` writes those ACLs from `kafka/acls.sh` on every `up`. A new topic or client needs a rule there
  (`submission.progress`, the worker's per-case progress for the portal's live ladder, was the last one added);
  deleting a rule does not revoke it (`docker exec oj-kafka /opt/kafka/bin/kafka-acls.sh --bootstrap-server 127.0.0.1:9092 --remove …`).
- **MinIO serves TLS only** (`https://minio:9000`; the console on `https://127.0.0.1:9001`), with the `minio` certificate
  from the private CA. problem-service (read, write, delete) and the worker (read only) each use their own key from
  `.env` (`MINIO_PROBLEM_*`, `MINIO_WORKER_*`), limited to the test-case bucket; only `minio` and the one-shot
  `minio-init` get the root account. `minio-init` creates the bucket, the policies (`minio/policies`) and the two users
  on every `up` and never touches objects. `mc` inside `oj-minio` needs an `https://` alias; the container's
  `SSL_CERT_FILE` points it at the CA.
- **Sandbox health and the admin "Judge servers" page.** The image declares no healthcheck; compose runs its own subcommand,
  `judge-server healthcheck` (`x-sandbox-health`): it dials `127.0.0.1:8080` over mutual TLS, verifies the server certificate against the
  container's hostname and presents the sandbox's own certificate (`Ping` admits any client the CA signed), sends the token, and exits 0
  only when `Ping` answers. So each sandbox's compose `hostname:` (`judge-server`, `judge-server-2`) must stay equal to the name in its
  certificate (`pki/identities.txt`); `start_period` is 60 s because the server warms its Go build cache before it listens.
  `judge-worker` waits for `service_healthy`. The sandboxes sit on the internal `sandbox-net` and cannot reach submission-service,
  so `judge-worker` relays each one's gRPC `Ping` (hostname, version, cores, load, `running_jobs`, `max_jobs`) to `t_judge_servers` every
  10 s (`SANDBOX_HEARTBEAT_URL`); rows are keyed by the fixed hostnames `judge-server` / `judge-server-2`. The registry stores the
  worker's IP for them, not the sandbox's. Rows from before the fixed hostnames (one per old container id) stay "Offline" until deleted.
- **JavaScript and PHP are judged again** (migration `V11__enable_javascript_php.sql` of oj-submission-service): the qduoj image had neither
  runtime, so V3 disabled them; the Go image ships both. V11 must be deployed with the cut-over, never before it (on qduoj those two
  languages would be offered and every submission in them would fail); its rollback is in [Go sandbox](#go-sandbox-sub-project-16).
  Python 3 compiles to a flat `solution.pyc` since `V10` (safe on either sandbox).
- **Seccomp, and what is not filtered (open item, sub-project 15).** The two filters (`c_cpp`: allow-list; `general`: deny-list) are ports of
  QingdaoU/Judger's, built into the sandbox's `judge-runner` shim; their provenance, the additions and what is not covered are in
  `judge-server/internal/sandbox/seccomp_rules.md`. `t_languages.seccomp_rule` is NULL for Java and `''` for Go, JavaScript and PHP
  (`V2__seed_languages.sql`), which means no filter of their own; C, C++ and Python run under `c_cpp`/`general`. Since 2026-11-13
  the sandbox runs the cases of those four under its `net` rule, which refuses every socket and io_uring and nothing else (on k3s
  the run shares the worker's pod network, so without it a program could reach kube-dns, Kafka and MinIO). What still bounds an
  unfiltered submission: the shim's rlimits (CPU, real time, address space where the language allows it, output), the unprivileged per-slot run user (uid and
  gid 12100-12107, one per job slot), the container's `cap_drop`/`no-new-privileges`/read-only root/`pids_limit`, and `sandbox-net` (no
  route out). Two jobs on one sandbox are kept apart by their slot's user, their job directories (closed to the other slots) and the uid sweep
  after every run (design spec 5.1a); the compiler (12001) and checker (12003) users are shared by the slots and run only trusted tools. It does
  *not* bound a fork bomb against the container's `pids_limit`. Not changed blind, because a rule the JVM or the Go runtime cannot live under turns every submission in that
  language into a runtime error. To decide on the host that runs the stack: judge a+b in each language, then a program that
  forks or opens a socket, with the candidate rule set by hand in `t_languages` (only a rule name the sandbox implements, `c_cpp` or
  `general`, and one that still passes a+b). If a rule passes, add it as the next Flyway migration in oj-submission-service
  (`UPDATE t_languages SET seccomp_rule = '<rule>' WHERE identifier = '<language>'`) and list the date and result here; if
  none does, either accept the isolation above or disable the language (`is_disabled = true`).
- **Legacy stacks may still be running** on the snap daemon (`judge-server` and `my-oj`
  compose projects — the scattered files this directory replaces). They coexist with this
  stack but are redundant; stop them when convenient (their privileged containers may need
  elevated privileges to stop).
