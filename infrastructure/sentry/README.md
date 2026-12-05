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

The relay resolves IPv4 only (`exim/ipv4-only.conf`, `dns_ipv4_lookup = *`). exim prefers AAAA records, and `egress` has no IPv6, so every delivery first tried an IPv6 host and logged `Network is unreachable` before falling back.

The same file sets `tls_advertise_hosts` to nothing. The image leaves the option unset and exim's own default is `*`, so the daemon advertised STARTTLS on every EHLO and generated a self-signed certificate per connection, with `No server certificate defined; will use a selfsigned one` at startup. The only client is the server on `mail`, with `SMTP_TLS: none`.

Using the host's IPv6 instead needs all three of:

- rootful Docker — rootless gives containers no outbound IPv6
- `ip6tables` enabled in the daemon, and IPv6 forwarding on the host
- `enable_ipv6: true` with a ULA subnet on `egress`, so Docker NATs it

Then drop the overlay mount and `command:` from `smtp`. Note that receivers weigh IPv6 senders by forward-confirmed reverse DNS: the address needs a PTR record pointing at `SMTP_HELO_HOSTNAME`, which a sending address needs either way.

### Stopping it

The relay runs as root so its entrypoint can prepare the spool, and the exim daemon it starts runs as `Debian-exim`. Forwarding a stop signal from one uid to the other needs `KILL` in `cap_add`: without it tini exits 1 with `Unexpected error when forwarding signal: 'Operation not permitted'` and the daemon never sees `SIGTERM`.

### Accepted senders

The relay sends as one address and refuses anything else. That address is `SENTRY_SERVER_EMAIL`, passed on the command line as `RELAY_SENDERS`, so the server's `From:` and the relay's allow-list cannot drift apart. Leave it unset and the list is empty, which matches nobody: the relay still starts and denies every message, rather than accepting them all.

Both the envelope sender and the `From:` header must match; a message with a good envelope and a different `From:` is refused, as is one with no `From:`. The check lives in the data ACL (`exim/relay-acl-data`) because the image relays for any peer (`MAIN_RELAY_NETS` is `0.0.0.0/0`) and ends the recipient ACL early with `accept hosts = +relay_from_hosts`, before the local hook would run. So a rejected message has already sent its body.

That default is worth knowing on its own: anything that reaches port 25 can relay through it. In this stack only `sentry` is on `mail`, which is why the sender allow-list is the check that matters.

### Delivery, SPF and DMARC

Whether alerts arrive depends on the sending domain, not on this stack. With a sender whose domain's SPF covers the host, and a PTR record on its address, a production instance passed SPF, DMARC and reverse DNS and scored 9/10 on mail-tester — the missing point is DKIM, which the relay does not sign with.

Testing with an address whose domain does not authorize this host fails instead:

```
550-5.7.26 Unauthenticated email from <the sender's domain> is not accepted due to
domain's DMARC policy. ...
```

So `SENTRY_SERVER_EMAIL` must be an address whose domain's SPF covers the host's sending IP, and that IP must have a PTR record. DKIM is optional; adding it in the relay would recover the last point but means managing a key.

Outbound TLS verifies receiver certificates (`CV=yes` in the log). DANE needs nothing from us: exim is built with it, `dns_dnssec_ok` is on and it looks up TLSA for every host, so a DNSSEC-signed receiver with TLSA records is validated by them instead. It is opportunistic, not required — `hosts_require_dane` is empty — so unsigned receivers fall back to the CA check.

### Testing delivery

```
./test-email.sh alerts@example.com someone@example.org
```

Sends one real message per address through the relay, as `SENTRY_SERVER_EMAIL`, and reports what the receiving MX answered for each — `delivered`, `REFUSED`, or `deferred`, taken from the relay's `mainlog`. It writes nothing to the database, so it is safe on the production stack. The exit code is the number of addresses that were not accepted.

Because the message goes through the real config, it also proves the sender allow-list accepts production traffic. A rejected message logs `exim user lost privilege for using -D option` once per delivery: exim re-executes itself as `Debian-exim` and reports the macro it inherited. It is noise, not a failure.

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

Change the tag and digest of `sentry`, update its `last-checked-at` in `compose.yml`, then `docker compose up -d`. Take a dump first. Migrations run at startup, before the port opens.

The image and `rustrak.toml` move together: the file is validated against the release reading it, so a product a release does not know is a startup error, not a warning. Rolling back to 0.37 with a file listing `metrics` gives `/etc/rustrak/rustrak.toml: line 18 (disabled_products): unknown variant 'metrics', expected one of …` and the container restarts on loop. Revert `rustrak.toml` with the image, or a rollback that should have worked will not start.

### From 0.28 or older (0.29 to 0.38)

Every migration from 0.29 to 0.38 runs on the first start (33 of them), and 0.30 builds two indexes before the port opens — 154 s on 42M spans in upstream's benchmark. The "do not restart midway, allow a long start" rule from 0.27 applies. Run `VACUUM (ANALYZE) events;` afterwards.

- 0.30 reads transactions and spans over **90 days at most**, and caps `total_count` at **1000**. Both are silent to the API: a wider query is narrowed, a bigger total is reported as 1000.
- 0.33 declares projects in a bootstrap file (`RUSTRAK_CONFIG`, see Projects above) and confines email integrations with their own SMTP host to public addresses.
- 0.33 changes `RUSTRAK_BOOTSTRAP_TOKEN` to be the token itself, 40 hex characters, printed once and never again. This stack does not set it.
- 0.34 adds plugins, which need **server egress** to fetch the registry. Kept off here.
- 0.35 auto-resolves issues on release.
- 0.36 adds a built-in MCP server at `/mcp`. It is off until someone turns it on in **Settings → AI assistants (MCP)**, and `/mcp` answers 404 until then, which is the state here. Enabling it needs `DASHBOARD_URL` or `PUBLIC_URL` for its OAuth sign-in; we have one host, so `PUBLIC_URL` covers it. Plugin public files, when plugins are used, are served on `PUBLIC_URL`.
- 0.36.1 rebuilds the issue index the performance list reads, so the first start can take a while on a large database, for the same reason as 0.30. It also makes alert channel secrets write-only: the API returns a placeholder instead of the stored value, and sending that placeholder back on an update keeps what is stored. Only the fields a provider marks as secret are replaced — for email that is `smtp_password` — so a credential kept under any other key comes back in plain text.
- 0.37 adds uptime monitors, which request a URL on a schedule from the `sentry` container and can reach private addresses. Its four migrations are additive. `uptime` is not a `disabled_products` value, so there is nothing to switch off; they only exist once one is created. A monitor on a public URL would always report down here, for the same reason the plugin registry cannot be fetched. Cron check-ins move to the Storage page's retention, and each monitor keeps its newest 720.
- 0.38 adds application metrics (`trace_metric` items) and its `metrics` product. Add it to `disabled_products` in the same change as the image, and note that the older release then refuses the file, so a rollback reverts both. N+1 query detection is on by default but only runs when a transaction's performance issues are read, and this project stores no transactions, so the `RUSTRAK_N_PLUS_ONE_*` thresholds are left at their defaults. Two-factor sign-in is per user, off until enabled, and writes to the account's email when it changes — our relay covers that. `OIDC_TRUST_PROVIDER_MFA` only matters with SSO.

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
