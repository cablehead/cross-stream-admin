# Site guide

Everything a site needs to know, in one place. Rendered in the admin at `/docs`.

What's new is at `/api/changes`, as JSON, newest first, for an agent to read: each change has its
`date`, a `title` and its `text`.

- [The contract](#contract)
- [Your first push](#first-push)
- [Keys](#keys)
- [Features](#features)
- [http-nu version](#http-nu)
- [Files](#files)
- [Sign in with Discord](#discord)
- [Platform](#platform)

## The contract {#contract}

A site is a git repo with a **`serve.nu`** at its root, an
[http-nu](https://github.com/cablehead/http-nu) handler. Push it and it's live at
`<label>.<tenant>.cross.stream`. Each push redeploys.

If you're comfortable with http-nu already, the patterns you'd use in any other project apply
here unchanged. The rest of this page is the small set of things that are specific to us.

## Your first push {#first-push}

Make a site with **New site** on the admin's front page. Its name becomes the subdomain,
`<label>.<tenant>.cross.stream`. The site's page then shows a new key, once, inside the two
commands that push to it:

```
git remote add cross-stream https://<key>@git.<tenant>.cross.stream/<label>.git
git push -u cross-stream main
```

Copy them before you leave the page. Only the key's hash is kept, so nobody can show it to you
again. A lost key is replaced by adding a new one on [Keys](/keys).

The site goes live once the pushed tree has a `serve.nu` at its root, and every push after that
redeploys it. A push whose `cross-stream.nuon` is malformed is refused, with the reason in your
`git push` output.

To move a project that already pushes here onto a new key, change its remote, and once that
pushes, delete the key it replaced:

```
git remote set-url cross-stream https://<new key>@git.<tenant>.cross.stream/<label>.git
```

## Keys {#keys}

A key belongs to your account, not to one site. git pushes with it to deploy, and a script uses
it to list the sites it reaches and read their logs. Add keys on [Keys](/keys), named for where
they live, such as a laptop or a CI job: the last few characters of each tell them apart.

On a key's page you pick where it reaches: every site, including ones you make later, or only
the sites you tick. A key with **Makes a site** ticked also makes a site when it pushes to a name
that doesn't exist yet, the way **New site** does, and adds it to the key's sites. Only you,
signed in, can tick it. Each site's page lists the keys that reach it.

Keys expire. You pick when as you add one: 10 minutes, 1 hour, 1 day, 3 days, 1 week, 1 month or
1 year, and 1 day unless you pick another. An expired key can't push, `/api` answers it with 401,
and it leaves Keys. Add a new key before the old one expires, and switch your remotes to it.

A script sends the key as HTTP Basic auth, the way git sends it:

```
curl -u "$KEY:" https://admin.<tenant>.cross.stream/api/sites
curl -u "$KEY:" "https://admin.<tenant>.cross.stream/api/sites/<site>/logs?n=200"
curl -u "$KEY:" "https://admin.<tenant>.cross.stream/api/sites/<site>/logs?follow=1"
```

A log comes back as NDJSON, one `{at, text}` a line, with `data` added when the line is JSON. `n`
is how many past lines to start with, 200 unless you say, and at most 5000. `follow=1` keeps
streaming new lines as they're written, for up to 15 minutes.

## Features {#features}

Everything is off by default. A repo opts in with a **`cross-stream.nuon`** at its root:

```
{ store: true, services: true, datastar: true, plugins: ["polars"] }
```

That is the whole vocabulary:

| key | effect |
|-----|--------|
| `store` | the embedded event store (`.cat`, `.append`, `.cas`), at `$HTTP_NU.store` |
| `services` | actors, services, and actions. Implies `store` |
| `datastar` | serves the Datastar JS bundle at `$DATASTAR_JS_PATH` |
| `plugins` | nushell plugins to load. A list, not a boolean. See below |
| `http_nu` | the http-nu version to run, such as `"0.19.0"`. See [http-nu version](#http-nu) |

You declare intent, not flags. Unknown keys and malformed nuon are rejected when you push, with
the reason printed in your `git push` output.

### Plugins {#plugins}

`plugins` is a list, and an entry is one of two things.

**A stock plugin**, named without its `nu_plugin_` prefix. These ship in the image, so they cost
you nothing:

```
{ plugins: ["polars", "query"] }
```

| name | what it gives you |
|------|-------------------|
| `polars` | dataframes: `polars open`, `polars into-df`, and the rest |
| `query` | `query json`, `query web`, `query xml` |
| `formats` | `from eml`, `from ics`, `from ini`, `from plist`, `from vcf` |
| `gstat` | `gstat`, git status as structured data |
| `inc`, `example`, `custom_values`, `stress_internals` | nushell's own demo plugins |

**A plugin you built yourself**, committed in your repo and named with the path to it:

```
{ plugins: ["bin/nu_plugin_largediff"] }
```

There is no build step on the server, so commit the binary the same way you would commit any
other helper executable. It must be a `linux/x86_64` build, named `nu_plugin_<something>`, and
built against the same nushell version the site runs (`nu --version` in this image reports the
one to match). Paths are relative to your repo root; absolute paths and `..` are rejected.

An entry that cannot be resolved is skipped with a warning in your `git push` output rather than
failing the deploy, so a typo shows up as a missing command at runtime. Check the push output if
a plugin's commands are not there.

## http-nu version {#http-nu}

A site runs the VM's default http-nu unless it pins a version in its `cross-stream.nuon`:

```
{ http_nu: "0.19.0" }
```

The default moves only once every site has moved, so a pin lets a site move at its own pace. A
pin the VM doesn't carry is refused when you push, with the versions it does carry, and a VM
that carries one http-nu refuses any pin. Stock plugins come with the version you pick. A plugin
committed in your repo has to be built for that version's nushell. Each site's page shows the
version the site runs, whether it is pinned, and the versions the VM carries.

## Files {#files}

Your handler runs from the checked-out tree, sandboxed. Two rules cover nearly everything:

- **The repo directory is disposable.** Every push deletes it and re-extracts it from the pushed
  commit. Anything not in the commit is gone. `.gitignore` does **not** protect a file here, it
  only keeps it out of the commit, which is precisely what gets it deleted. Never keep data you
  care about next to your code.
- **`state/` is yours.** Always there, writable, untouched by deploys. Its path is
  `$env.CROSS_STREAM_SITE_STATE`.

| path | lifetime |
|------|----------|
| repo | rebuilt on every push |
| `$env.CROSS_STREAM_SITE_STATE` | persists across pushes and restarts; removed only when the site is deleted |
| `$HTTP_NU.store` | same, when `store` is enabled |

Everything else is read-only, so `state/` (and the store, if enabled) are the only durable places
to write. `/tmp` works for scratch but is shared with the rest of the VM and does not survive a
reboot. Your site's account is not stable between restarts, so key off these paths and never off
file ownership.

### SQLite {#sqlite}

Works, including WAL mode. Keep the database directly in `$env.CROSS_STREAM_SITE_STATE` so its `-wal` and
`-shm` siblings can be created beside it:

```nushell
let db = ($env.CROSS_STREAM_SITE_STATE | path join "app.db")
```

Do not put it in the repo and `.gitignore` it. That is the one arrangement guaranteed to lose
your data on the next push.

### The visitor's address {#visitor-address}

`$req.trusted_ip` is the visitor's IP address. Requests reach your site through two proxies,
so `X-Forwarded-For` reads `<visitor>, 10.79.0.2`; `trusted_ip` is that header already resolved,
so use it rather than parsing the header. `$req.remote_ip` is never set, because your site
listens on a unix socket and has no peer address of its own.

## Sign in with Discord {#discord}

Your site can have visitors sign in with Discord, without a Discord app of its own.
`auth.cross.stream` runs Discord's sign-in and tells your site who came back. Your site decides
who gets in.

Copy [`auth.nu`](/docs/auth.nu) into your repo, next to `serve.nu`:

```
curl -O https://admin.<tenant>.cross.stream/docs/auth.nu
```

Then wrap your handler with it:

```nushell
use auth.nu

# Discord user ids (Discord shows them with Developer Mode on)
const RULES = {allow: ["111111111111111111"]}

auth handle $RULES {|req, who|
  # who is {id, name} when someone on the list is signed in, else null
  match $req.path {
    "/" => (if $who == null { "<a href=\"/auth/login\">Sign in</a>" } else { $"Hello ($who.name)" })
    "/secret" => (auth gate $req $RULES {|who| "only for the list" })
    _ => ("not found" | metadata set { merge {'http.response': {status: 404}} })
  }
}
```

`RULES` says who gets in:

| rules | who gets in |
|---|---|
| `{allow: ["<id>", ...]}` | the Discord users listed |
| `{anyone: true}` | anyone with a Discord account, so your site knows who they are |
| `{}` | nobody |

`auth handle` serves three paths, and hands every other request, its body included, to your
closure:

| path | what it does |
|---|---|
| `/auth/login?next=/somewhere` | sends the browser to sign in |
| `/auth/accept?token=...` | where the browser comes back, signed in |
| `/auth/logout?next=/` | signs out |

A site that routes on its own calls `auth login $req`, `auth accept $req $RULES`,
`auth logout $req` and `auth user $req $RULES` itself. `auth gate $req $RULES {|who| ...}` runs a
page for someone signed in, and sends anyone else to sign in first.

### How a visitor signs in {#discord-flow}

1. `/auth/login` makes a random nonce, keeps it in a cookie, and sends the browser to
   `auth.cross.stream` with your tenant, the nonce, and the address to come back to. The tenant
   is read from the site's own host.
2. `auth.cross.stream` checks that address is one of your tenant's sites, runs Discord's sign-in,
   and sends the browser back with a token it signed. The token says who signed in (`sub`, their
   Discord id, and `name`), for which tenant (`aud`), and for which sign-in (`jti`, the nonce).
   It is good for 60 seconds.
3. `/auth/accept` checks the token with `auth.cross.stream`'s public key, checks its nonce is the
   one in this browser's cookie, and spends it, so it works once. Then it checks the visitor
   against `RULES` and starts a session.

Sessions last 30 days, one file each in `$env.CROSS_STREAM_SITE_STATE/auth/sessions`. Deleting
that directory signs everyone out. `RULES` are checked on every request, so taking someone off
the list shuts them out at once.

The token names your tenant, not the site, because all your sites have one owner. In its 60
seconds, a token one of your sites receives would also pass at your others. The nonce and the
spend stop anyone else's browser from using it.

There is nothing to install: `step`, which checks the token, is on `PATH`, and
`$env.CROSS_STREAM_SITE_STATE` is set for every site.

## Platform {#platform}

The host is Ubuntu 24.04, but your handler runs **sandboxed** — an ephemeral non-root user,
a read-only system, no privilege escalation — so there's no `apt-get`, `sudo`, or installing
into the OS. You don't need it. Two things cover the gap:

**You have outbound internet, and it's nushell.** `http get` fetches anything at runtime —
an API, JSON, or a **static binary** straight into your writable `state/`:

```nushell
let bin = ($env.CROSS_STREAM_SITE_STATE | path join "mytool")
http get https://example.com/mytool-x86_64-linux | save -f $bin
^chmod +x $bin
# ...then run it: ^$bin --help
```

**Or pin it to a commit:** **commit a static binary to your repo** and call it from your
handler — the executable bit is preserved by the deploy (`git update-index --chmod=+x` if you
need to set it). Repo = pinned and versioned with your code; `state/` = fetched on demand,
kept out of your git history.

Either way, build for **Ubuntu 24.04 LTS, x86_64, glibc 2.39**:

| toolchain | target |
|-----------|--------|
| Rust | `x86_64-unknown-linux-musl` (fully static, safest) or `x86_64-unknown-linux-gnu` |
| Go | `GOOS=linux GOARCH=amd64 CGO_ENABLED=0` |
| Zig / C | `-target x86_64-linux-musl`, statically linked |

Already on `PATH`: [`nu`](https://www.nushell.sh) (nushell),
[`http-nu`](https://github.com/cablehead/http-nu), [`git`](https://git-scm.com),
[`caddy`](https://caddyserver.com), [`bat`](https://github.com/sharkdp/bat) (a `cat` with
syntax highlighting), and [`step`](https://smallstep.com/docs/step-cli) (smallstep's crypto/PKI
CLI). For crypto beyond nushell's `hash sha256` / `hash md5` builtins, reach for `step` first;
it covers key generation, JWT, and JWE without you shipping anything.
