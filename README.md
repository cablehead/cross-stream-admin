# cross-stream-admin

The tenant admin app for [customerenv](https://cross.stream), served at
`admin.<tenant>.cross.stream`. A tenant logs in, creates a site, and `git push`es to deploy it
at `<label>.<tenant>.cross.stream`.

Public on purpose. It holds no secrets (see below), and it deploys itself through the same
git-push path it offers tenants.

## What it does

- **Login.** No OAuth secret here. It bounces to the identity broker (`auth.cross.stream`),
  which runs the Discord flow and returns a short-lived EdDSA token, verified with `step`
  against the broker's public key. The app checks the token's `sub` (the user's Discord ID)
  against a per-VM allowlist, then sets its own session. One Discord app serves every tenant;
  each tenant VM holds only a public key and a list.
- **Create site.** Pick a label. The app mints a push key for that site, creates a bare repo
  at `/home/app/git/<label>.git` with the deploy hooks, and hands back the exact
  `git remote add` and `git push` lines.
- **Keys** (`/keys`). Keys belong to the account. A key lets git push to its sites, and lets
  a script list them and read their logs through `/api/sites`. It reaches every site,
  including sites made after it, or the sites ticked on its page (`/k/<id>`). A site's page
  lists the keys that reach it. A key ticked "Makes a site" also makes a site by pushing to one
  that doesn't exist yet: git-host creates it the way "Create site" does, and adds it to the
  key's sites. Only the login can tick it. Every key expires, at a time chosen when it's added,
  from 10 minutes to a year, 1 day by default. The key's meta records it as `expires`, which
  git-host and `/api` check, and the key's frame carries an xs TTL that runs out at the same
  time, so the store drops it too. Keys made before this change have no `expires` and expire on
  2027-12-05.
- **Push to deploy.** The tenant pushes to `git.<tenant>.cross.stream/<label>.git`. The
  [git-host](git-host/) gateway checks the tree out
  into `/home/app/sites/<label>/repo` and restarts `site@<label>`. Each push redeploys.
- **Per-site page** (`/s/<label>`). Shows the push commands, the unit state, a restart button,
  which http-nu features the site opted into (see the site contract), and a live log.
- **Live log.** `/s/<label>/logs` is one long-lived SSE read that tails
  `journalctl -u site@<label>` and appends a row per line, rendered by Datastar. Everything the
  view needs is a parameter of that one request, so there is no shared state and no second
  channel: a reconnect just starts a fresh tail. The tail is deliberately capped in duration
  (see the comment on `logs-stream` for why) and Datastar's fetch retry reconnects on its own.
  Rows are built with http-nu's HTML DSL, which escapes them -- a log line carries whatever a
  stranger put in a request path.

The label is chosen independently of any repo. It becomes the subdomain, the socket name, the
systemd instance, and the site directory.

## Layout

```
serve.nu               # the app (an http-nu handler)
templates/             # minijinja pages (base, login, dashboard, site, docs, screenshots)
git-host/              # the push gateway + deploy hooks (own unit, runs as app)
docs/site-guide.md     # the tenant-facing guide, rendered at /docs via `.md`
assets/                # Stellar tokens (stellar.css) + base.css + admin.css + fonts
oauth/                 # shared OAuth lib (challenge/CSRF, providers). Dormant here: the
                       #   tenant verifies broker tokens, it does not talk to Discord itself
deploy/
  admin.service        # how the app runs (root, so it can drive git + systemctl)
  site@.service        # the per-site template the app manages (DynamicUser-sandboxed)
tenant.json.example    # copy to tenant.json per VM (see below)
```

## The site contract

A tenant repo must have a `serve.nu` at its root, an
[http-nu](https://github.com/cablehead/http-nu) handler. It runs as `site@<label>` on
`/run/sites/<label>.sock`, and the guest caddy dispatcher routes
`<label>.<tenant>.cross.stream` to that socket by subdomain (one dynamic rule, no per-site
config). Per-site `env`, a `state/` dir, and a `store/` dir live beside `repo/` under
`/home/app/sites/<label>/`.

### Filesystem and platform

Tenant-facing detail lives in [`docs/site-guide.md`](docs/site-guide.md), which the admin renders
at `/docs` through http-nu's `.md`. That file is the single source; don't restate it here or in
the templates. In short: the repo directory is rebuilt on every push, `$env.SITE_STATE` persists
and is where a SQLite file belongs, and a tool we don't ship should be committed as a static
binary built for the guide's stated target.

A repo may also carry a `cross-stream.nuon` manifest to opt into http-nu features. Everything is
off by default:

```
{ store: true, services: true, datastar: true, plugins: ["polars"] }
```

`store` enables the embedded event store, `services` enables actors/services/actions (and
implies `store`), and `datastar` serves the Datastar bundle. Those three booleans are the whole
vocabulary. The git-host hook whitelists these keys and builds the flags itself, so a repo
declares intent and can never inject raw args like `--expose` or `--tls`. An unknown key or
malformed nuon is rejected at push time, with the reason printed in the `git push` output.

## Instance state (never committed, `.gitignore`d)

Per-VM, materialized at provision or boot, not part of the source:

- `tenant.json`: `{tenant, broker, allowlist}`. The allowlist (Discord user IDs) is this VM's
  gate. Non-secret by design, but per-VM config. Copy from `tenant.json.example`.
- `broker-pub.jwk`: the broker's public verify key. Fetch from `<broker>/pubkey`.
- `registry.nuon`: the per-VM list of deployed labels. The app self-seeds it.
- `auth/`: live sessions and CSRF challenges.

The one OAuth secret lives only on the broker, never here.
