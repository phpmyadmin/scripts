# phpMyAdmin error tracking

Sentry-SDK-compatible error tracking on PostgreSQL. Migration steps: [MIGRATION.md](MIGRATION.md).

| Service    | Role                                 | Published        |
|------------|--------------------------------------|------------------|
| `postgres` | database                             | —                |
| `sentry`   | API + dashboard + ingest             | `${SERVER_PORT}` |
| `smtp`     | exim relay, for alert email          | —                |
| `init`     | one-shot, fixes bind-mount ownership | —                |

`postgres` and `sentry` have no route out and resolve no external name; `smtp` is the only container with one, for mail delivery.

## Images

Pinned by tag and digest in `compose.yml`, where each `image:` line has a comment naming its tag and a `last-checked-at` date. Bump tag and digest together and move that date. To confirm a digest still belongs to its tag: `docker buildx imagetools inspect postgres:16-alpine`.

## Data directories

Two bind mounts, each owned by the user its container runs as. Rootless Docker remaps uids, so the ownership is set from a container, through the `init` profile (not started by `up`):

```sh
mkdir -p ../../../error-tracking-pg-data ../../../error-tracking-data
docker compose --profile init run --rm init
```

## Start

```sh
cp .env.dist .env     # fill in, see the file
docker compose up -d  # migrations run at startup
```

Admin: `CREATE_SUPERUSER="email:password"` in `.env` before the first start, or create it in the dashboard. Dashboard on `/`, API under `/api/`, health at `/health` and `/health/ready`.

## nginx

See `MIGRATION.md` §3: add `client_max_body_size` and the plain-HTTP redirect block; `X-Forwarded-Proto` is for the proxy logs, the server does not read it. The session cookie is `Secure` only when `COOKIE_SESSION_SECURE` is true.

## Projects

`rustrak.toml` declares the projects this instance is meant to have, and every start reconciles it: a declared project is created when missing, and its name, platform and disabled products are set to what the file says. An unknown section or field stops the server, so a typo cannot be ignored. The file is mounted read-only at `/etc/rustrak/rustrak.toml` and named by `RUSTRAK_CONFIG`; it must exist, so it lives in this directory and is committed.

It holds no secrets. The owner's password comes from `CREATE_SUPERUSER` (a bootstrap file can carry a superuser instead, but not both), and `sentry_key` is optional: leaving it out keeps whatever key the project already has. To pin the DSN across rebuilds, paste the key the dashboard shows — the server then refuses to start if it ever differs, which is the point, since a wrong key silently cuts off every client.

Projects made in the dashboard still work; the file only manages the ids it names. The DSN is `https://<key>@<host>/<id>`, where `<host>` is the hostname in `PUBLIC_URL`; ingestion is `POST /api/<id>/envelope/`.

Both the legacy `POST /api/<id>/store/` and the envelope endpoint are accepted since 0.26, so the error-reporting server forwards without code changes. `/api/embed/error-page/` is still 404: feedback goes in a `user_report` envelope item, or through `POST /api/0/projects/<org>/<project>/user-feedback/`.

## Email

Alerts and invitations go through the local `smtp` relay: `smtp:25`, no TLS, on the internal `mail` network. Both `SENTRY_SERVER_EMAIL` (the sender) and `SMTP_HELO_HOSTNAME` (this host's FQDN) are required; compose refuses to start without them.

Since 0.33 an email integration that brings its own SMTP host must resolve to a public address, or the send is refused. Ours uses the server's `SMTP_HOST`, so it is unaffected; a per-integration host would need `RUSTRAK_ALERTS_ALLOW_PRIVATE_NETWORKS=on`.

The queue is a tmpfs, so a message queued while delivery is failing is lost on restart. Add a named volume on `/var/spool/exim4` if that matters. The relay is a plain relay on a trusted network — it accepts mail from anything on `mail`, and only that network.

### IPv4 only, and no STARTTLS

The relay resolves IPv4 only (`exim/ipv4-only.conf`, `dns_ipv4_lookup = *`). exim prefers AAAA records and `egress` has no IPv6, so every delivery first tried IPv6 and logged `Network is unreachable`.

The same file empties `tls_advertise_hosts`. The image leaves it unset, exim's default is `*`, so the daemon offered STARTTLS on every EHLO and minted a self-signed certificate per connection: `No server certificate defined; will use a selfsigned one`. The only client is the server on `mail`, with `SMTP_TLS: none`.

To use the host's IPv6 instead, all three:

- rootful Docker — rootless gives containers no outbound IPv6
- `ip6tables` in the daemon, and IPv6 forwarding on the host
- `enable_ipv6: true` with a ULA subnet on `egress`

Then drop the overlay mount and `command:` from `smtp`. Receivers weigh IPv6 senders by forward-confirmed reverse DNS, so the address needs a PTR record pointing at `SMTP_HELO_HOSTNAME`.

### Stopping it

The relay runs as root so the entrypoint can prepare the spool; the exim daemon it starts runs as `Debian-exim`. Signalling across uids needs `KILL` in `cap_add`. Without it tini exits 1 with `Unexpected error when forwarding signal: 'Operation not permitted'` and the daemon never sees `SIGTERM`.

### Accepted senders

One sender, enforced. Two checks:

- the envelope sender must be `SENTRY_SERVER_EMAIL`
- the `From:` header must be the same address

That address reaches the relay as `RELAY_SENDERS`, from `SENTRY_SERVER_EMAIL`, so the server's `From:` and the allow-list cannot drift. Unset, the list is empty and matches nobody: the relay starts and denies everything, rather than accepting it all.

Both checks live in the data ACL (`exim/relay-acl-data`), not the recipient ACL. The image relays for any peer (`MAIN_RELAY_NETS` is `0.0.0.0/0`) and ends the recipient ACL early with `accept hosts = +relay_from_hosts`, before a local hook would run. Cost: a rejected message has already sent its body.

That default matters on its own: anything that reaches port 25 can relay. Here only `sentry` is on `mail`, so the allow-list is the check that counts.

### Delivery, SPF and DMARC

Whether alerts arrive depends on the sending domain, not on this stack. With a sender whose domain SPF covers the host, and a PTR on its address, production scored 9/10 on mail-tester: SPF, DMARC and reverse DNS pass. The missing point is DKIM, which the relay does not sign with.

A sender whose domain does not authorize this host is refused:

```
550-5.7.26 Unauthenticated email from <the sender's domain> is not accepted due to
domain's DMARC policy. ...
```

So `SENTRY_SERVER_EMAIL` needs a domain whose SPF covers the sending IP, and that IP needs a PTR. DKIM is optional; signing in the relay recovers the last point but means managing a key.

Outbound TLS verifies receiver certificates (`CV=yes`). DANE needs nothing from us: exim is built with it, `dns_dnssec_ok` is on, TLSA is looked up for every host. It is opportunistic — `hosts_require_dane` is empty — so unsigned receivers fall back to the CA check.

### Testing delivery

```
./test-email.sh alerts@example.com someone@example.org
```

One real message per address, sent as `SENTRY_SERVER_EMAIL` through the relay. Reports what each receiving MX answered — `delivered`, `REFUSED`, `deferred` — read from the relay's `mainlog`. Writes nothing to the database, so it is safe in production. Exit code is the number of addresses not accepted.

It also proves the allow-list accepts production traffic, since it runs the real config. A refused delivery logs `exim user lost privilege for using -D option` once: exim re-executes as `Debian-exim` and reports the inherited macro. Noise, not a failure.

## Turning products off (crons, agents, logs…)

Still **no environment variable and no server-wide switch** since 0.28: products are per project, in `disabled_products`. This stack sets them in `rustrak.toml` (`["crons", "agents", "metrics"]`), which applies them on every start and is the declarative answer. The dashboard (**Settings → Data → Products**) and the API still work, but a field the file declares wins on the next restart.

Values: `feedback`, `releases`, `performance`, `agents`, `logs`, `metrics`, `crons`. `issues` cannot be turned off (400), and turning `performance` off turns `agents` off too. `CreateProject` still does not accept the field, so the REST API alone has no way to declare these at creation — the bootstrap file does.

What turning one off does, verified on the running stack:

| Product off   | Ingest behaviour                                              |
|---------------|---------------------------------------------------------------|
| `crons`       | check-ins answer `202` and store nothing; no monitor is created |
| `agents`      | transaction still stored, its AI spans dropped                |
| `performance` | whole transactions and their spans dropped                    |
| `logs`        | log items dropped                                             |
| `metrics`     | `trace_metric` items dropped, no metric or monitor created    |

Dropped data is acknowledged like filtered data (the SDK does not retry), and what was already stored stays until retention removes it.

## Plugins

Off: `RUSTRAK_PLUGIN_REGISTRY=off`. The **server** is the one that fetches the registry, and nothing here has egress except the mail relay, so leaving it on would only produce `the registry could not be read: …` — turning it on means giving `sentry` a route to the internet.

Off does not remove the page: Settings › Plugins stays in the dashboard, and an owner sees `The plugin registry is not available: no plugin registry is configured` where the published list would be. Installing from a file still works; there is no switch that hides the page.

The registry holds one plugin today, `web-traffic` 0.1.0 (cookieless visitors, pages, referrers and campaigns; needs 0.34). Nothing for error tracking, so nothing is lost. Installed packages would live in `/data/plugins`, inside the volume, and so inside the backup.

## Security

Verified on the running stack:

- Rootless Docker; non-root users (`70`, `65532`); `cap_drop: ALL`; `no-new-privileges`; read-only rootfs; `noexec,nosuid` tmpfs; mem/CPU/pids limits; digests pinned.
- All four networks are plain bridges; `db`, `mail` and `front` disable masquerading, so outbound packets keep their private source address and get no answer. `postgres` and `sentry` also set `dns: 127.0.0.1`, which stops Docker's resolver forwarding external names upstream; peer names still resolve.
- `egress` is the only network with NAT, and `smtp` is its only member. The relay keeps the default resolver, because MX lookups need it.
- The consequence of using bridges rather than `internal: true`: a sealed container still has a default route to the host, so its packets are emitted and then dropped for want of NAT. Add `internal: true` to `db` and `mail` if you want no route at all; the cost is that it cannot be mixed with a published port on the same network.
- `sentry` publishes the only port. Telemetry, `DO_NOT_TRACK` and `RUSTRAK_METRICS` off, so the Prometheus `/metrics` endpoint returns 404 — unrelated to the `metrics` product above, which is application metrics sent by SDKs.
- `postgres` runs without `chown`/`fowner`/`dac_override`: the bind mount is pre-chowned by the `init` profile instead.

## Backup

```sh
docker compose exec -T postgres pg_dump -U sentry sentry | gzip > sentry-tracking-$(date +%F).sql.gz
```

Set `SENTRY_DATA_VOLUME` aside too (source maps). Restore with `psql -U sentry sentry < dump.sql`.

## Upgrade

### Doing an upgrade

```sh
git ls-remote --tags https://github.com/rustrak/rustrak | sed 's#.*refs/tags/##' | sort -V | tail -3
docker buildx imagetools inspect rustrak/rustrak-server:vX.Y.Z-postgres   # the index digest to pin
```

1. Read `git diff --stat vOLD vNEW -- apps/server/migrations` and the release notes. Ask one question of each migration: does it only add? One that rewrites a table inherits the "do not restart midway, allow a long start" rule of 0.27 and 0.30.
2. Confirm the image exists before pinning anything: `docker buildx imagetools inspect rustrak/rustrak-server:vX.Y.Z-postgres`. The git tag and the image come from different jobs: 0.39.1 was tagged at 16:49 and its image only appeared hours later, so a pin read off the tag list alone can name something that cannot be pulled.
3. Pin the tag **and** its index digest in `compose.yml`, and set `last-checked-at` on that line to the day it was checked. The digest is what makes the pin immutable; a tag can be repushed.
4. `docker pull` the tag and compare the digest Docker prints with the one pinned. A difference means the pin is wrong or the tag moved.
5. `sh verify-upgrade.sh vOLD-postgres`. It seeds a throwaway stack on the old tag, ingests events, repins to what `compose.yml` holds, and asserts on the new release: migrations ran, nothing logged an error, the bootstrap file was read, the old account still signs in, the session cookie name is unchanged, project id, key and dsn are intact, `disabled_products` kept what it had, no event was lost, the new endpoints answer. It prints `UPGRADE CHECK PASSED` or names the check that failed, and touches neither the real stack nor the real data.
6. `sh verify.sh`. It builds a throwaway stack from the committed files and asserts capabilities, read-only rootfs, network isolation, ingestion, dashboard, SMTP, health, and the exchange with `exim`.
7. Dump, `docker compose up -d`, then read the startup log until the port answers. Migrations run before it opens, and the image's own healthcheck reports `unhealthy` while a long one is working (see 0.38.1).
8. On a large table, `VACUUM (ANALYZE) events;` after a major.

`rustrak.toml` moves with the image: the file is validated against the release reading it, so a product a release does not know is a startup error, not a warning. Rolling back to 0.37 with a file listing `metrics` gives `/etc/rustrak/rustrak.toml: line 18 (disabled_products): unknown variant 'metrics', expected one of …` and the container restarts on loop. Revert `rustrak.toml` with the image, or a rollback that should have worked will not start.

### From 0.28 or older (0.29 to 0.42.0)

Every migration from 0.29 to 0.38.1 runs on the first start (34 of them), and 0.30 builds two indexes before the port opens — 154 s on 42M spans in upstream's benchmark. The "do not restart midway, allow a long start" rule from 0.27 applies. Run `VACUUM (ANALYZE) events;` afterwards.

- 0.30 reads transactions and spans over **90 days at most**, and caps `total_count` at **1000**. Both are silent to the API: a wider query is narrowed, a bigger total is reported as 1000.
- 0.33 declares projects in a bootstrap file (`RUSTRAK_CONFIG`, see Projects above) and confines email integrations with their own SMTP host to public addresses.
- 0.33 changes `RUSTRAK_BOOTSTRAP_TOKEN` to be the token itself, 40 hex characters, printed once and never again. This stack does not set it.
- 0.34 adds plugins, which need **server egress** to fetch the registry. Kept off here.
- 0.35 auto-resolves issues on release.
- 0.36 adds a built-in MCP server at `/mcp`. It is off until someone turns it on in **Settings → AI assistants (MCP)**, and `/mcp` answers 404 until then, which is the state here. Enabling it needs `DASHBOARD_URL` or `PUBLIC_URL` for its OAuth sign-in; we have one host, so `PUBLIC_URL` covers it. Plugin public files, when plugins are used, are served on `PUBLIC_URL`.
- 0.36.1 rebuilds the issue index the performance list reads, so the first start can take a while on a large database, for the same reason as 0.30. It also makes alert channel secrets write-only: the API returns a placeholder instead of the stored value, and sending that placeholder back on an update keeps what is stored. Only the fields a provider marks as secret are replaced — for email that is `smtp_password` — so a credential kept under any other key comes back in plain text.
- 0.37 adds uptime monitors, which request a URL on a schedule from the `sentry` container and can reach private addresses. Its four migrations are additive. `uptime` is not a `disabled_products` value, so there is nothing to switch off; they only exist once one is created. A monitor on a public URL would always report down here, for the same reason the plugin registry cannot be fetched. Cron check-ins move to the Storage page's retention, and each monitor keeps its newest 720.
- 0.38 adds application metrics (`trace_metric` items) and its `metrics` product. Add it to `disabled_products` in the same change as the image, and note that the older release then refuses the file, so a rollback reverts both. N+1 query detection is on by default but only runs when a transaction's performance issues are read, and this project stores no transactions, so the `RUSTRAK_N_PLUS_ONE_*` thresholds are left at their defaults. Two-factor sign-in is per user, off until enabled, and writes to the account's email when it changes — our relay covers that. `OIDC_TRUST_PROVIDER_MFA` only matters with SSO.
- 0.38.1 puts a `HEALTHCHECK` in the image: `/app/rustrak healthcheck`, every 30 s, 30 s start period, 3 retries. Our compose declares none for `sentry`, so Docker now uses that one and `docker compose ps` reports health. Consequence worth knowing on an upgrade: a start long enough to build indexes passes 30 s + 3 × 30 s and is then shown as `unhealthy` while it is working normally. Do not restart it — that is the "do not restart midway" case from 0.27. Its one migration is additive. Forwarding to another Sentry DSN is off: `RUSTRAK_ALERTS_ALLOW_PRIVATE_NETWORKS` is off and this stack has no egress.
- 0.38.2 lets plugins subscribe to core events, delivered from a queue with a bounded per-event retry budget. Its one migration (`plugin_deliveries`) only adds a table, and the queue stays empty because plugins are off here. SSO accounts can be created before their first sign-in (`POST /api/team`, `users:create`); with OIDC unset it answers 400, as `OidcState::disabled()` is always registered, so no route breaks when SSO is off. ELF debug files now symbolicate Linux and Android NDK native events — storage only, nothing to turn on. The dashboard draws the ANSI colours a log line carries and keeps the selected time window across pages, and a Korean locale is added. `serde_json` goes to 1.0.157 for RUSTSEC-2026-0649, which is the reason not to stay on 0.38.1.
- 0.39.0 puts the stack trace into the grouping key, following Sentry's `frame`/`stacktrace` strategies: an event groups on its in-app frames when any of them contributes, on the whole trace otherwise, and only falls back to the exception message when no frame contributes. Before this, the key was built from the exception chain and the message. **Consequence to expect on the first event after the upgrade:** issues can split or merge, and the dashboard counts move although no event is lost. Its four migrations are all cheap — `debug_files.last_used` with a `DEFAULT NOW()` (metadata only on Postgres 11+), a nullable `plugin_id` on issue activity, a `new_event` alert type with its table, and `user_recovery_codes.code_hash` widened to `VARCHAR(64)` — so no start to babysit. New `RUSTRAK_AUTH_TRUSTED_NETWORKS`, unset here and empty by default: a comma-separated list of addresses or CIDR networks whose requests **act as the owner with no sign-in**, and the server logs a warning at startup when it is set. Never point it at the docker bridge or at anything that is not a reverse proxy we control.
- 0.39.1 adds issue snoozing that wakes on its own (escalation, a set time, a number of events or a number of users) and the `escalating` alert trigger to go with it, so `alert_rules.type` gains a value. It is also the release with IP scrubbing: `RUSTRAK_SCRUB_IP_ADDRESSES` stops every project from storing the client's address, and the new `projects.scrub_ip_addresses` column does it per project. **Both default to off**; here the global one is set to `true` in `compose.yml`, because ingestion is public, and it covers the access log as well. The flag acts on ingress: addresses already stored stay where they are. Five migrations and none rewrites a table: one `ADD COLUMN ... DEFAULT FALSE` (metadata only), three `CREATE TABLE` (snoozes, forecasts, plugin integrations) and one extended `CHECK` on `alert_rules`. The rest is dashboard and MCP: copy an event as Markdown, alert rules and history over MCP, plugins sending through the instance's integrations, project pages grouped in the sidebar, and an issue list that reopens on the sort last picked.
- 0.40.0 adds session replay as a product. Recordings are files under `REPLAY_STORAGE_PATH` (default `/data/replays`), documented upstream as state to back up like the database. It is disabled in `rustrak.toml` here (`"replays"` joins crons, agents and metrics) because the container's rootfs is read-only and no volume holds that path; enabling it needs a writable mount and its own backup. The same release lets an alert rule carry several triggers (`alert_types` JSONB) and adds a resolved trigger: the migration drops `alert_type`, and its `down.sql` folds several triggers back to one, so a rollback past 0.40.0 loses a rule's extra triggers. An uptime monitor can turn its outages into an alert, event timestamps are corrected for device clock drift and clamped when more than 60 s ahead, and cron check-ins lock only their own monitor. Three of the four migrations are `CREATE TABLE`s and a `CHECK` swap; the fourth is the `alert_types` change above.
- 0.40.1 and 0.40.2 are security releases, worth taking promptly. 0.40.2 closes two: the HTTP cron check-in endpoint refuses a body past 100 KiB once decoded (GHSA-q943-xpvh-m49v), and an account created by accepting an invitation is never linked to an SSO identity on the provider's word, whatever `OIDC_LINK_EXISTING_ACCOUNTS` says (GHSA-mww7-2jq3-3v5p). Its migration sets `email_verified` to false for addresses that came from an accepted invitation, so those accounts still sign in with their password but SSO asks for it before linking. 0.40.1 (GHSA-9447-8gg6-5rhc): uptime checks and alert deliveries never reach link-local or cloud metadata addresses, a check's reason no longer quotes the response and its migration clears the ones already stored, and a request the server makes for a user never gets `RUSTRAK_AUTH_TRUSTED_NETWORKS`' trust. New `RUSTRAK_UPTIME_ALLOW_PRIVATE_NETWORKS`, unset here and true by default: while true a member can point an uptime check at loopback and private addresses; set it to `off` if members should not be able to make the server call its own network. Both migrations are plain UPDATEs.
- 0.41.0 turns the data scrubber on. The migration adds `scrub_data` and `scrub_defaults` to `projects`, both `DEFAULT TRUE`, so from the upgrade on every project replaces personal data with `[Filtered]` before storing it (passwords, tokens, card numbers and the like); events already stored keep what they have. Per-project settings in the dashboard: `pii_config` (Sentry Advanced Data Scrubbing format), `sensitive_fields`, `safe_fields`. Instance-wide overrides, all unset here: `RUSTRAK_SCRUB_DATA` and `RUSTRAK_SCRUB_DEFAULTS` (off by default, "require ... whatever the project's own setting", as Sentry's organization-wide settings), `RUSTRAK_SENSITIVE_FIELDS`, `RUSTRAK_SAFE_FIELDS`, `RUSTRAK_PII_CONFIG`. `RUSTRAK_SCRUB_IP_ADDRESSES`, already `true` here, still acts globally. Three cheap migrations: two `ADD COLUMN` with defaults/nullable (metadata only) and a partial `CREATE INDEX` on `spans` — not `CONCURRENTLY`, so it holds writes for its build, on a table this stack does not fill. Also: OTLP/HTTP trace ingestion, an issue short id opens it from search or Cmd+K, the event page shows request body, query string and cookies, source maps resolve the exact column.
- 0.42.0 adds a GitLab integration (connect gitlab.com or self-managed: frames link to their line, issues sync both ways, commits resolve errors, new errors can open GitLab issues), off until connected in the dashboard. Its one migration only creates the empty `gitlab_*` tables plus `users.gitlab_login` with a lower-case unique index: cheap on a small `users`. New `RUSTRAK_GITLAB_PRIVATE_URL`, unset here: the exact self-managed HTTPS base URL allowed to resolve to private addresses. Rustrak can now be served under a sub-path of a shared host (dashboard setting), the dashboard adds Traditional Chinese and Brazilian Portuguese, the all-projects issues page filters by state, a negative alert cooldown is refused, source-mapped frames are named after their function, and events write less to disk.

### From 0.26 or older (0.27 is breaking)

0.27 indexes the `events` table and builds the indexes by reading the whole table before it opens the port.

- The first start takes noticeably longer on a large table. Do not restart it midway: the index build is not resumable and starting over costs the same again. Give any liveness probe at least 30 minutes, or leave the service out of a probe for the upgrade.
- On PostgreSQL, run `VACUUM (ANALYZE) events;` afterwards to give the planner fresh statistics.
- A numeric environment variable that does not parse now stops startup instead of silently falling back to its default. The two this stack sets (`DATABASE_MAX_CONNECTIONS`, `DATABASE_MIN_CONNECTIONS`) are valid.
- New since 0.27 and left at their defaults here: `INGEST_MAX_PENDING_EVENTS` (100000) and `INGEST_MIN_FREE_DISK_MB` (64), the latter refusing new uploads when the volume is nearly full.

0.26 → 0.28 was verified in place on an existing cluster, and from an empty one.

### From 0.25 or older

- Sessions moved to the database, so everyone signs in once more.
- `GET /api/projects` answers `{"items": […]}` instead of a bare array; anything parsing the list needs updating.
- `/auth/register` is gone, and any idempotent client that read it needs a different check.
- `per_page` above 100 answers 400.
- Webhook and Slack alerts no longer reach private addresses, and proxy variables are ignored. Set `RUSTRAK_ALERTS_ALLOW_PRIVATE_NETWORKS=on` only if an alert target is internal. Email through `smtp` is unaffected.

### What changed in 0.28

- Sessions are persistent: the cookie carries a 30-day `Max-Age`, with a 14-day idle and 30-day absolute limit enforced server-side.
- The dashboard is an installable PWA, so `/sw.js` and `/manifest.webmanifest` are served.
- Assets are served precompressed (Brotli or gzip, chosen from `Accept-Encoding`, with `Vary: accept-encoding`). nginx must pass `Accept-Encoding` through, which it does by default; do not clear it, or every client gets the uncompressed build.

## Sentry → now

| Sentry 9.1.2                        | Now                        |
|-------------------------------------|----------------------------|
| `sentry`, `cron`, `worker`, `redis` | one process                |
| `smtp` (exim)                       | kept                       |
| `POST /api/<id>/store/`             | `POST /api/<id>/envelope/` |
| `sentry-pg-data`                    | new cluster, no import     |
