# admin.<tenant>, broker-verified login + site management. Holds NO OAuth secret: only the
# broker's public key + an allowlist. Runs as root (see deploy/admin.service) so it can drive
# git + systemctl; the sites it manages stay DynamicUser-sandboxed (see deploy/site@.service).
#
# Deploy model: PUSH-TO-DEPLOY. "Create site" mints a push key for the site + a bare repo at
# /home/app/git/<label>.git with a post-receive hook; each site's push commands live on its
# own page (/s/<label>). The reserved `git` label (git-host.service on /run/sites/git.sock)
# receives the push, checks the tree out into /home/app/sites/<label>/repo and restarts it.
#
# Surface: Stellar tokens via assets/{stellar,base}.css (raw tags styled once) + a thin
# admin.css. Markup is minijinja (templates/*.html), raw table/nav/pre, no bespoke chrome.
const CFG = "/home/app/admin/tenant.json"
const BROKER_PUB = "/home/app/admin/broker-pub.jwk"
const AUTH_DIR = "/home/app/admin/auth"
const STEP = "/usr/local/bin/step"
const SITES = "/home/app/sites"
const TOKENS = "/home/app/git/tokens.json"
# Push keys live in git-host's store, not here. We reach it over the socket http-nu puts in
# the store directory. That directory is inside /home/app/git (0750 app:app), so no site can
# reach it, and connecting to a unix socket needs write on it, which only app and root have.
# This process is root. That filesystem boundary is the entire authentication: there is no
# shared secret between the admin and git-host, and nothing to rotate or leak.
const STORE_SOCK = "/home/app/git/store/sock"
const KEY_TOPIC = "site.token"
const ASSETS = "/home/app/admin/assets"
const TPL = "/home/app/admin/templates"
const SHOTS = "/home/app/admin/screenshots"
const DOCS = "/home/app/admin/docs"
# live log tail: how much backlog to open with, how many rows the panel holds, and how long one
# tail may live before the client reconnects (see logs-stream for why the cap exists)
const LOG_TAIL = 200
const LOG_CAP = 500
const LOG_WINDOW = 900
use /home/app/admin/oauth/lib.nu *
use /home/app/admin/git-host/site.nu *
use http-nu/html *
use http-nu/datastar *

def verify-token [token: string, cfg: record] {
  let r = ($token | ^$STEP crypto jwt verify --key $BROKER_PUB --iss $cfg.broker --aud $cfg.tenant | complete)
  if $r.exit_code == 0 { $r.stdout | from json | get payload } else { null }
}

def load-cfg [] { if ($CFG | path exists) { open --raw $CFG | from json } else { null } }
def load-tokens [] { if ($TOKENS | path exists) { open --raw $TOKENS | from json } else { {} } }

# --- push keys, over git-host's store socket -------------------------------------------
# A key is one frame on `site.token`. Its meta holds name, hash, suffix, created, and where it
# may push: `every: true` for every site, including ones made later, or `sites`, a list of
# labels. The secret is hashed on the way in and never stored, so the admin cannot show you a
# key after it is minted, only the moment it is made. That is what a credential should do, and
# it is why there is no "rotate" verb: any number of keys may reach a site, so rolling one is
# add, deploy, remove. Keys belong to the account, not to a site: /keys lists them all.
#
# A key minted when keys belonged to one site carries `label` instead of `sites`; it reads as
# a key for that one site, so nothing needs migrating.

def store-cat [topic: string] {
  let r = (^curl -s --unix-socket $STORE_SOCK $"http://localhost/?topic=($topic)" | complete)
  if $r.exit_code != 0 { [] } else {
    $r.stdout | lines | where {|l| ($l | str trim | is-not-empty) } | each {|l| try { $l | from json } catch { null } } | where {|f| $f != null }
  }
}

def store-append [topic: string, meta: record, ttl: string = "forever"] {
  let m = ($meta | to json --raw | encode base64)
  (^curl -s --unix-socket $STORE_SOCK -X POST --data "" -H $"xs-meta: ($m)"
    $"http://localhost/append/($topic)?ttl=($ttl)" | complete)
}

def store-remove [id: string] {
  (^curl -s --unix-socket $STORE_SOCK -X DELETE $"http://localhost/($id)" | complete)
}

def key-scope [meta: record] {
  let manage = ($meta.manage? | default false)
  if ($meta.every? | default false) { {every: true, sites: [], manage: $manage} } else {
    let legacy = (if ($meta.label? | is-empty) { [] } else { [$meta.label] })
    {every: false, sites: ($meta.sites? | default $legacy | sort), manage: $manage}
  }
}

# Where a key pushes, in a few words: the table cell on /keys.
def reach [k: record] {
  let sites = (if $k.every { "every site" } else {
    match ($k.sites | length) {
      0 => "no site yet"
      1 => ($k.sites | first)
      $n => $"($n) sites"
    }
  })
  if $k.manage { $"($sites), makes sites" } else { $sites }
}

# Every key, newest first. The id is the frame id, which is what a page and a delete name.
def all-keys [] {
  store-cat $KEY_TOPIC
    | each {|f| {
        id: $f.id
        name: ($f.meta?.name? | default "unnamed")
        suffix: ($f.meta?.suffix? | default "")
        created: ($f.meta?.created? | default "")
        expires: (key-end ($f.meta? | default {}) | date to-timezone UTC | format date "%Y-%m-%d %H:%M")
        expired: (not (key-live ($f.meta? | default {})))
      } | merge (key-scope ($f.meta? | default {})) }
    | each {|k| $k | insert reach (reach $k) }
    | sort-by id --reverse
}

# The keys that can push to one site.
def keys-for [label: string] { all-keys | where {|k| $k.every or ($label in $k.sites) } }

# Mint a key and return {id, secret}, or null. The caller shows the secret once; we keep the
# hash. The key expires `life` from now, one of the KEY_LIVES ids.
def mint-key [name: string, every: bool, sites: list, life: string = $KEY_LIFE] {
  let span = ($KEY_LIVES | where id == $life | get 0.span)
  let secret = (random chars --length 32)
  let meta = ({
    name: $name, every: $every, sites: $sites, manage: false
    hash: ($secret | hash sha256)
    suffix: ($secret | str substring (-6..))
    created: (date now | format date "%Y-%m-%d")
    expires: ((date now) + $span | date to-timezone UTC | format date "%+")
  })
  let r = (store-append $KEY_TOPIC $meta (key-ttl $meta))
  let id = (try { $r.stdout | from json | get id } catch { null })
  if ($r.exit_code != 0) or ($id | is-empty) { null } else { {id: $id, secret: $secret} }
}

# Change where a key pushes. Frames don't change, so this appends the key again with its new
# sites, then removes the old frame. In between, both frames hold the same hash and the key
# reaches the sites of either, never a site neither names. The copy keeps the key's `expires`,
# and its TTL is the time the key has left. Returns the new frame's id, or null, which is also
# the answer for a key that has expired.
def rescope-key [id: string, every: bool, sites: list, manage: bool] {
  let old = (store-cat $KEY_TOPIC | where id == $id | get -o 0)
  if ($old | is-empty) or not (key-live $old.meta) { null } else {
    let meta = ($old.meta | reject -o label | merge {every: $every, sites: $sites, manage: $manage})
    let r = (store-append $KEY_TOPIC $meta (key-ttl $meta))
    let new = (try { $r.stdout | from json | get id } catch { null })
    if ($r.exit_code != 0) or ($new | is-empty) { null } else {
      store-remove $id
      $new
    }
  }
}

def push-remote [token: string, tenant: string, label: string] {
  $"https://($token)@git.($tenant).cross.stream/($label).git"
}

def cookie [req: record, name: string] {
  let raw = ($req.headers | get -o cookie | default "")
  if ($raw | is-empty) { "" } else { $raw | parse-cookies | get -o $name | default "" }
}

def resp [body: string, status: int, headers: record] {
  $body | metadata set { merge {'http.response': {status: $status, headers: $headers}} }
}

def parse-form [body: string] {
  if ($body | is-empty) { {} } else {
    $body | split row "&" | reduce --fold {} {|pair, acc|
      let kv = ($pair | split row "=")
      $acc | insert ($kv.0) (($kv.1? | default "") | str replace --all "+" " " | url decode)
    }
  }
}

# A form as a list of {k, v}, for fields that repeat (a ticked checkbox per site).
def form-pairs [body: string] {
  if ($body | is-empty) { [] } else {
    $body | split row "&" | each {|pair|
      let kv = ($pair | split row "=")
      {k: $kv.0, v: (($kv.1? | default "") | str replace --all "+" " " | url decode)}
    }
  }
}

def valid-key-id [id: string] { $id =~ '^[0-9a-z]{25,32}$' }
def valid-key-name [name: string] { $name =~ '^[\w][\w .-]{0,31}$' }

# The VM's own units, reachable as labels. They are not sites -- no push token, no repo, nothing
# to deploy -- but they run and they log, and being unable to read the admin's own log while
# standing in the admin is a silly place to be. Everything about them is read-only.
const BUILTIN = {
  admin: {unit: "admin.service", note: "this app"}
  git: {unit: "git-host.service", note: "the push gateway"}
  www: {unit: "site@placeholder", note: "the bare-domain placeholder"}
}
def builtin? [label: string] { $label in ($BUILTIN | columns) }
def unit-for [label: string] { $BUILTIN | get -o $label | get -o unit | default $"site@($label)" }
# a label we will show a log for: a real site, or one of the VM's own units
def log-label [label: string] { (valid-label $label) or (builtin? $label) }

# Each session gets a random id (sid) when an admin signs in. The session cookie is a
# hash of the session's contents, so the random id makes every cookie different and
# impossible to guess. Sessions saved before this change have no sid. They are refused,
# so those admins sign in again.
def load-session [req: record, ss: record] {
  let hash = (cookie $req "session")
  if ($hash | is-empty) { null } else {
    let v = (do $ss.get $hash)
    if ($v | is-empty) { null } else {
      let p = ($v | from json)
      if ("sub" in ($p | columns)) and ("sid" in ($p | columns)) { $p } else { null }
    }
  }
}
def who-of [s: record] { $s.username? | default ($s.sub? | default "?") }

def unit-state [unit: string] { try { ^systemctl show -p ActiveState --value $unit | str trim } catch { "unknown" } }

# Serve a file (asset or screenshot). png-typed dir passed in. basename-guarded. No `return`
#, `return (resp ...)` drops the pipeline metadata, leaking 404s as 200s.
def serve-file [dir: string, prefix: string, path: string, ct: string] {
  let file = ($path | str replace --regex $"^($prefix)" '' | path basename)
  let full = ($dir | path join $file)
  if not ($full | path exists) {
    resp "not found" 404 {}
  } else {
    let cty = (if $ct != "" { $ct } else {
      match ($file | path parse | get extension) {
        "css" => "text/css", "woff2" => "font/woff2", "js" => "text/javascript",
        "png" => "image/png", "svg" => "image/svg+xml", _ => "application/octet-stream"
      }
    })
    open --raw $full | metadata set { merge {'http.response': {status: 200, headers: {"Content-Type": $cty, "Cache-Control": "public, max-age=3600"}}} }
  }
}

# The git commands, syntax-highlighted by `.md` (one <pre><code>, no wrapper). Two of them,
# because a key is handed out in two different situations: a project that has never pushed
# here needs a remote, and a project that is swapping a key already has one. `remote add`
# fails with "remote cross-stream already exists" in the second case, which is a confusing
# thing to hit while you are holding a secret you cannot get shown again.
def push-commands [remote: string] {
  $"```bash\ngit remote add cross-stream ($remote)\ngit push -u cross-stream main\n```" | .md | get __html
}

def seturl-commands [remote: string] {
  $"```bash\ngit remote set-url cross-stream ($remote)\n```" | .md | get __html
}

# Rows for the dashboard table, as records the template loops over.
def site-records [reg: list, tenant: string] {
  $reg | each {|d| {
    label: $d.label
    host: $"($d.label).($tenant).cross.stream"
    state: (unit-state $"site@($d.label)")
    manage: $"/s/($d.label)"
    note: null
  }}
}

def login-page [reason: string, tenant: string] {
  {tenant: $tenant, user: "", reason: $reason} | .mj $"($TPL)/login.html"
}

def admin-page [user: string, cfg: record, reg: list] {
  let www_target = (try { ls -l /run/sites/www.sock | get target.0 | path basename } catch { "placeholder.sock" })
  let www_state = (if $www_target == "placeholder.sock" { unit-state "site@placeholder" } else { unit-state $"site@($www_target | str replace '.sock' '')" })
  let sites = ([
    ...(site-records $reg $cfg.tenant)
    {label: "www", host: $"www.($cfg.tenant).cross.stream", state: $www_state, manage: null, note: "builtin placeholder"}
    {label: "git", host: $"git.($cfg.tenant).cross.stream", state: (unit-state "git-host.service"), manage: null, note: "builtin push gateway"}
    {label: "admin", host: $"admin.($cfg.tenant).cross.stream", state: (unit-state "admin.service"), manage: null, note: "builtin, this app"}
  ])
  {tenant: $cfg.tenant, user: $user, sites: $sites} | .mj $"($TPL)/dashboard.html"
}

# Which http-nu features a site is actually running with, read from the resolved flags the
# hook wrote to its env (source of truth for what's live, post-whitelist).
def site-flags [label: string] {
  let envf = $"($SITES)/($label)/env"
  let s = (if ($envf | path exists) { open --raw $envf } else { "" })
  # http_nu: the version the site's env pins (HTTPNU_VERSION), else the layer's default
  # (/opt/http-nu/default), which ce-http-nu runs; a layer without /opt/http-nu has one.
  let pin = ($s | lines | where {|l| $l | str starts-with "HTTPNU_VERSION=" } | get -o 0 | default "" | str replace "HTTPNU_VERSION=" "")
  let default = (try { ls -l /opt/http-nu/default | get 0.target | path basename } catch { "" })
  let carried = (try { ls /opt/http-nu | where type != symlink | get name | path basename | sort } catch { [] })
  {
    store: ($s | str contains "--store"), services: ($s | str contains "--services"), datastar: ($s | str contains "--datastar")
    http_nu: (if ($pin | is-not-empty) { $pin } else { $default }), http_nu_pinned: ($pin | is-not-empty)
    http_nu_carried: ($carried | str join ", ")
  }
}

# The left column: every site, as a link that stays on whichever tab you're reading. That's the
# whole mechanism for "keep my tab when I switch site" -- the tab is in the URL, so an ordinary
# anchor carries it. No state, no script, and the back button behaves.
def site-nav [label: string, tab: string, reg: list] {
  let sites = ($reg | each {|d| {label: $d.label, unit: false}})
  # the VM's own units sit under the sites: same list, always the log tab, since that is all
  # they have
  let units = ($BUILTIN | columns | each {|b| {label: $b, unit: true}})
  $sites | append $units | each {|d| {
    label: $d.label
    href: (if ($tab == "logs") or $d.unit { $"/s/($d.label)/logs" } else { $"/s/($d.label)" })
    current: ($d.label == $label)
    unit: $d.unit
  }}
}

# A site's own page. Two tabs over one template: `detail` (the site's own facts: its remote, the
# keys that reach it, its http-nu version, its features, and restart, each linked to its section
# of the guide) and `logs` (the live tail). Also the create-landing -- create redirects to the
# detail tab.
def site-page [label: string, user: string, cfg: record, tab: string, new_key: string = ""] {
  if (builtin? $label) {
    # a unit has one tab, because a unit has one thing to show
    {
      tenant: $cfg.tenant, user: $user, label: $label
      host: $"($label).($cfg.tenant).cross.stream"
      state: (unit-state (unit-for $label))
      tab: "logs", unit: ($BUILTIN | get $label | get note)
      nav: (site-nav $label "logs" (load-registry))
      datastar_js: $DATASTAR_JS_PATH, log_cap: $LOG_CAP
    } | .mj $"($TPL)/site.html"
  } else {
  # Existence is the registry's answer, not the key store's. It used to be "can I find this
  # label's plaintext token", which stopped working the moment keys were hashed -- and was
  # always the wrong question, since a site with no key still exists.
  let reg = (load-registry)
  if not ($label in ($reg | get -o label | default [])) {
    resp $"no such site: ($label)" 404 {}
  } else {
    let base = {
      tenant: $cfg.tenant, user: $user, label: $label
      host: $"($label).($cfg.tenant).cross.stream"
      state: (unit-state $"site@($label)")
      tab: $tab
      nav: (site-nav $label $tab $reg)
    }
    let page = (if $tab == "logs" {
      # served by http-nu itself (admin.service runs with --datastar), not by this handler
      $base | merge {datastar_js: $DATASTAR_JS_PATH, log_cap: $LOG_CAP}
    } else {
      # `new_key` is set only on the response that just minted one. There is no other moment
      # it can be shown: what we keep is a hash.
      $base | merge {keys: (keys-for $label), new_key: $new_key} | merge (site-flags $label)
        | merge (if ($new_key | is-empty) { {} } else {
            let remote = (push-remote $new_key $cfg.tenant $label)
            {commands: (push-commands $remote), seturl: (seturl-commands $remote)}
          })
    })
    $page | .mj $"($TPL)/site.html"
  }
  }
}

# The account's push keys, one row per key.
def keys-page [user: string, cfg: record] {
  {tenant: $cfg.tenant, user: $user, keys: (all-keys), lives: ($KEY_LIVES | select id label), life: $KEY_LIFE} | .mj $"($TPL)/keys.html"
}

# One key: where it pushes, and the sites it could. `secret` is set only on the response that
# just minted it, the one moment it can be shown.
def key-page [id: string, user: string, cfg: record, secret: string = ""] {
  let k = (all-keys | where id == $id | get -o 0)
  if ($k | is-empty) { resp "no such key" 404 {} } else {
    let labels = (load-registry | get -o label | default [] | sort)
    {
      tenant: $cfg.tenant, user: $user, key: $k
      others: ($labels | where {|l| $l not-in $k.sites })
      total: ($labels | length)
      secret: $secret
      remote: (if ($secret | is-empty) { "" } else { push-remote $secret $cfg.tenant "<site>" })
      datastar_js: $DATASTAR_JS_PATH
    } | .mj $"($TPL)/key.html"
  }
}

# The tenant-facing guide, rendered straight from docs/site-guide.md through `.md`. The markdown
# is the single source: the site page shows only the site's own facts and links each to its
# section here (`/docs#keys`, from `## Keys {#keys}`), so there's one copy to keep true.
def docs-page [user: string, cfg: record] {
  let src = $"($DOCS)/site-guide.md"
  if not ($src | path exists) {
    resp "guide not found" 404 {}
  } else {
    # `decode utf-8` is load-bearing: `open --raw` hands back a byte stream and plain `open`
    # parses .md into a table, and `.md` accepts neither, only a string.
    {tenant: $cfg.tenant, user: $user, body: (open --raw $src | decode utf-8 | .md | get __html)} | .mj $"($TPL)/docs.html"
  }
}

def caption-for [file: string] { $file | str replace --regex '^[0-9]+-' '' | str replace --regex '\.png$' '' | str replace --all '-' ' ' }

def screenshots-page [user: string, cfg: record] {
  let files = (glob $"($SHOTS)/*.png" | each {|p| $p | path basename } | sort)
  let grid = ($files | each {|f|
    r#'<figure><a href="/screenshots/{{F}}" target="_blank" rel="noopener"><img src="/screenshots/{{F}}" alt="{{CAP}}" loading="lazy"></a><figcaption><small>{{CAP}}</small></figcaption></figure>'#
      | str replace --all "{{F}}" $f | str replace --all "{{CAP}}" (caption-for $f)
  } | str join "\n")
  {tenant: $cfg.tenant, user: $user, count: ($files | length), grid: $grid} | .mj $"($TPL)/screenshots.html"
}

# Mint a key + bare repo + post-receive hook, register, then render the site's page with the
# key shown. Rendered, not redirected: a redirect would have to carry the secret in a URL, and
# a URL is the one place a credential must never be -- browser history, the referer header,
# and the access log all keep it.
def do-create [label: string, cfg: record, user: string] {
  let failed = (create-site $label $user)
  if ($failed | is-not-empty) { resp $failed.error $failed.status {} } else {
    ^chown -R app:app $"($GIT_ROOT)/($label).git"
    let minted = (mint-key "initial" false [$label])
    if ($minted | is-empty) {
      resp $"site ($label) created, but the key store did not answer -- add a key on /keys" 500 {}
    } else {
      site-page $label $user $cfg "detail" $minted.secret
    }
  }
}

# A site's live log, at /s/<label>/logs/stream. The stream IS the state: journalctl is the only
# source, the label is the only parameter, and nothing is shared with any other request -- a
# reconnect just re-reads. Datastar retries the fetch itself, so a dropped connection or a site
# restart self-heals with no code.
#
# Rows are built with the HTML DSL, which escapes plain strings. That matters: a log line
# carries the request path and Host header of whoever hit the site. Never pass one through
# `{__html:}` or `.md`, and never put one in a data-* attribute -- those are Datastar
# expressions, evaluated, so escaping does not cover them. `.highlight` also returns `{__html:}`
# but escapes its input first (checked with a payload carrying `<img onerror=>`), so it is safe
# on log content.
#
# The shapes a site's journal actually holds, counted over 1422 lines across ndyg's five sites:
#
#   http-nu jsonl        request / response / complete  (three per request, ~78% of all lines)
#                        started, stopping, stopped, error
#   systemd              "Started site@x.service - ...", "Stopped ...", "Deactivated
#                        successfully.", "Consumed 13.561s CPU time."
#   raw                  panics and their `note:` trailer

# Gate on a leading `{` rather than just trying `from json`: nushell's parser is lenient enough
# to read `site@cube.service: Deactivated successfully.` as a one-field record, so parsing
# everything would dress systemd's own prose up as structured data.
def log-parse [raw: string] {
  if not ($raw | str starts-with "{") { null } else {
    let v = (try { $raw | from json } catch { null })
    if (($v | describe) | str starts-with "record") { $v } else { null }
  }
}

def log-bytes [n: int] {
  if $n < 1024 { $"($n)B" } else if $n < 1048576 { $"(($n / 1024 * 10 | math round) / 10)k" } else { $"(($n / 1048576 * 10 | math round) / 10)M" }
}

# A payload block, syntax-highlighted. These stack under a row, one per event it has seen.
def log-payload [v: record] { PRE ($v | to json --indent 2 | .highlight json) }

# Rows carry no styling classes: the cells are the tags that mean what they hold -- time, b,
# code, data, small -- and the panel styles them by descending from its one class. The only
# hooks here are behavioural: the line-index id the cap removes by, and the r-<request_id>
# class the follow-up events patch through.

def dsp [selector: string, mode: string] { to datastar-patch-elements --selector $selector --mode $mode }

# `to datastar-patch-elements` takes one string or one {__html} record, so a batch of rows has
# to be joined before it can be sent as a single patch.
def html-join [nodes: list] { {__html: ($nodes | each {|n| $n.__html } | str join "")} }

# The client column is `trusted_ip`, which http-nu resolves from X-Forwarded-For because
# site@.service runs it with `--trust-proxy 10.79.0.2/32` (the edge). Requests logged before
# that flag landed have none, and the cell is blank for them.
#
# One row per request, not three: http-nu emits request -> response -> complete sharing a
# request_id, and they belong on one apache-style line. `res` and `comp` are null while the
# request is still in flight, which is the live case -- the cells render pending and get patched
# when those events arrive. The backlog passes all three at once and renders the row finished.
#
# Correlation is a class, `r-<request_id>`, not an id: the row's id stays the line index, which
# is what the panel cap removes by. A class also sidesteps a CSS problem -- a scru128
# request_id starts with a digit, and `.03gmk...` is not a valid selector.
def row-req [i: int, ts: string, rid: string, req: record, res: any, comp: any] {
  let st = (if $res == null { "" } else { $res.status? | default 0 | into string })
  LI {id: $"log-($i)" class: $"r-($rid)"} (
    DETAILS
      (SUMMARY
        (TIME $ts)
        (B ($req.method? | default "?"))
        (CODE ($req.path? | default ""))
        (SAMP ($req.trusted_ip? | default ""))
        (DATA {value: $st} $st)
        (SMALL (if $comp == null { "" } else { log-bytes ($comp.bytes? | default 0) }))
        (SMALL (if $comp == null { "" } else { $"($comp.duration_ms? | default 0)ms" })))
      ([$req $res $comp] | where {|v| $v != null } | each {|v| log-payload $v })
  )
}

# Everything that is not a request: lifecycle, error, an http-nu event we do not know, an
# orphaned response whose request fell outside the window, and the systemd / panic lines that
# are not JSON at all. One row, same grid, nothing pending.
def row-note [i: int, ts: string, v: any, raw: string] {
  let kind = (if $v == null { "" } else { $v | get -o message | default "" })
  let text = (match $kind {
    "started" => $"($v.address? | default '') nu ($v.nu_version? | default '?') up in ($v.startup_ms? | default '?')ms"
    "stopping" => $"($v.inflight? | default 0) in flight"
    "stopped" => ""
    "error" => (($v.error? | default "" | lines | where {|l| ($l | str trim) != ""} | get -o 0 | default "") | str trim)
    # a site's own `print`. http-nu routes it into the log as its own event, with the text in
    # `content` -- there is no request_id on it (or on `error`), so neither can be folded into
    # the request that provoked it; they land on their own line, next to it in time.
    "print" => ($v.content? | default "" | str replace --all "\n" " ")
    "response" => $"($v.status? | default '?') in ($v.latency_ms? | default '?')ms, request not in window"
    "complete" => $"(log-bytes ($v.bytes? | default 0)) in ($v.duration_ms? | default '?')ms, request not in window"
    "" => $raw
    # an http-nu event we do not have a line for yet: show what it carries, not its field names
    _ => ($v | reject -o stamp message | transpose k v | each {|r| $"($r.k)=($r.v)" } | str join " ")
  })
  let tag = (if ($kind | is-empty) { "log" } else { $kind })
  if $v == null {
    # nothing behind a systemd line or a panic, so no expander -- and no <summary> either, so
    # the row itself is the line. The note spans the columns a request would fill.
    LI {id: $"log-($i)"} (TIME $ts) (B $tag) (SPAN $text)
  } else {
    # an error's payload is already a rendered block; as JSON it is one line of escaped \n
    let body = (if $kind == "error" { PRE ($v.error? | default "") } else { log-payload $v })
    LI {id: $"log-($i)"} (DETAILS (SUMMARY (TIME $ts) (B $tag) (SPAN $text)) $body)
  }
}

def log-stamp [e: record] {
  try { ($e.__REALTIME_TIMESTAMP | into int) * 1000 | into datetime | format date "%H:%M:%S" } catch { "" }
}

# MESSAGE comes back as a byte list when the line is not valid UTF-8; show it either way.
def log-message [e: record] {
  if ($e.MESSAGE? | describe) == "string" { $e.MESSAGE } else { $e.MESSAGE? | default "" | to json -r }
}

# The backlog is finite, so its requests can be stitched here rather than in the browser: each
# `request` collects the response and complete that share its id, and the two follow-ups are
# then dropped rather than sent as patches of their own.
def backlog-rows [entries: list] {
  let parsed = ($entries | enumerate | each {|it| {
    i: $it.index, ts: (log-stamp $it.item), raw: (log-message $it.item), v: (log-parse (log-message $it.item))
  }})
  let by_rid = ($parsed | where {|p| $p.v != null } | where {|p| ($p.v | get -o request_id) != null })
  let followed = ($by_rid | where {|p| ($p.v | get -o message) in ["response" "complete"] }
    | where {|p| $by_rid | any {|q| ($q.v | get -o message) == "request" and ($q.v.request_id == $p.v.request_id) } }
    | get i)
  $parsed | where {|p| $p.i not-in $followed } | each {|p|
    let rid = (if $p.v == null { null } else { $p.v | get -o request_id })
    if $rid != null and (($p.v | get -o message) == "request") {
      let rest = ($by_rid | where {|q| $q.v.request_id == $rid })
      row-req $p.i $p.ts $rid $p.v ($rest | where {|q| ($q.v | get -o message) == "response" } | get -o 0.v) ($rest | where {|q| ($q.v | get -o message) == "complete" } | get -o 0.v)
    } else {
      row-note $p.i $p.ts $p.v $p.raw
    }
  }
}

# One live journal line in, zero or more patches out. A request opens a row; its response and
# complete fill the pending cells and push their payload under it. If the row is not there --
# the read opened mid-request, or it aged out of the cap -- the selectors match nothing and the
# patches are no-ops.
def live-events [i: int, e: record] {
  let ts = (log-stamp $e)
  let raw = (log-message $e)
  let v = (log-parse $raw)
  let rid = (if $v == null { null } else { $v | get -o request_id })
  let kind = (if $v == null { "" } else { $v | get -o message | default "" })
  if $rid == null or ($kind not-in ["request" "response" "complete"]) {
    [((row-note $i $ts $v $raw) | dsp "#loglines" "prepend")]
  } else if $kind == "request" {
    [((row-req $i $ts $rid $v null null) | dsp "#loglines" "prepend")]
  } else {
    # the cells are addressed by their tag and position, the same way they are styled
    let cells = (if $kind == "response" {
      let st = ($v.status? | default 0 | into string)
      [(DATA {value: $st} $st | dsp $".r-($rid) data" "outer")]
    } else {
      [
        (SMALL (log-bytes ($v.bytes? | default 0)) | dsp $".r-($rid) small:first-of-type" "outer")
        (SMALL $"($v.duration_ms? | default 0)ms" | dsp $".r-($rid) small:last-of-type" "outer")
      ]
    })
    $cells | append (log-payload $v | dsp $".r-($rid) details" "append")
  }
}

def logs-stream [label: string] {
  let unit = (unit-for $label)
  # Backlog first, held and sent as ONE patch rather than dribbled out a row at a time. This is
  # the threshold-gate shape from http-nu's examples (examples/quotes/serve.nu) without needing
  # the gate: an xs stream marks the replay/live boundary with an `xs.threshold` frame, and
  # journald has no such marker -- but every entry carries a `__CURSOR`, so reading the backlog
  # to completion and then following `--after-cursor` from its last one draws the boundary
  # exactly, with no gap and no line delivered twice.
  let backlog = (^journalctl -u $unit -o json -n $LOG_TAIL --no-pager | complete | get stdout | lines
    | each {|l| try { $l | from json } catch { null } } | where {|e| $e != null })
  let cursor = ($backlog | last | get -o __CURSOR | default "")
  # `inner` both seeds and clears: each read re-renders the backlog, and without replacing the
  # panel a reconnect would show it twice, with colliding ids. Reversed because the panel runs
  # newest first.
  let seed = (html-join (backlog-rows $backlog | reverse) | dsp "#loglines" "inner")

  # `timeout` is load-bearing, not a safety belt. http-nu does not reap the child when the
  # browser goes away: measured on 0.17.2, a bare `journalctl -f` stayed a live child of the
  # server long after the client disconnected, and a heartbeat write did not change that. So
  # every abandoned panel would hold a tail open until the admin restarts. Capping the child's
  # life bounds that to one window, and Datastar's own retry reconnects.
  # (`timeout` is coreutils, from the agnostic base image, not the customerenv layer.)
  let base = ($backlog | length)
  (^timeout $"($LOG_WINDOW)" journalctl -u $unit -o json -f --after-cursor $cursor
  | lines
  | enumerate
  | each {|it|
      let e = (try { $it.item | from json } catch { null })
      if $e == null { [] } else {
        let i = ($base + $it.index)
        let evs = (live-events $i $e)
        # bounded panel: drop whatever row line i-$LOG_CAP created, if it created one
        if $i >= $LOG_CAP { $evs | append ("" | dsp $"#log-($i - $LOG_CAP)" "remove") } else { $evs }
      }
    }
  | flatten
  # `prepend`, not a leading list: it keeps the tail lazy. A list literal would not parse here,
  # and `let` on the follow stream would try to collect it forever.
  | prepend $seed) | to sse
}

# --- the API: a push key does everything for its own sites. Besides pushing (git-host), it
# lists their names and reads their logs, with the key as HTTP Basic auth, the same way git
# sends it:
#   curl -u "$KEY:" https://admin.<tenant>.cross.stream/api/sites
#   curl -u "$KEY:" "https://admin.<tenant>.cross.stream/api/sites/<site>/logs?n=200"
#   curl -u "$KEY:" "https://admin.<tenant>.cross.stream/api/sites/<site>/logs?follow=1"
#   curl https://admin.<tenant>.cross.stream/api/changes   (what's new; no key needed)
# A key sees only its own sites: every site, or the ones it lists. The check is git-host's: the
# secret, as the Basic username or password, hashed and looked up on `site.token`.

# Where the presented key reaches, one {every, sites} per credential that matched.
def key-scopes [req: record] {
  let h = ($req.headers | get -o authorization | default "")
  if not ($h | str starts-with "Basic ") { return [] }
  let decoded = (try { $h | str replace 'Basic ' '' | decode base64 | decode utf-8 } catch { "" })
  let parts = ($decoded | split row ':')
  let keys = (store-cat $KEY_TOPIC
    | where {|f| ($f.meta?.hash? | default "" | is-not-empty) and (key-live $f.meta) }
    | each {|f| {hash: $f.meta.hash} | merge (key-scope $f.meta) })
  [($parts.0? | default "") ($parts.1? | default "")]
    | where {|c| $c != "" }
    | each {|c| $keys | where hash == ($c | hash sha256) | get -o 0 }
    | where {|k| $k != null }
}

# The sites a key reaches, of those this tenant has.
def key-sites [scopes: list] {
  let labels = (load-registry | get -o label | default [])
  if ($scopes | any {|k| $k.every }) { $labels } else {
    $scopes | each {|k| $k.sites } | flatten | uniq | where {|l| $l in $labels }
  }
}

# One journal entry as the API gives it: when, and the line the site printed. A line that is
# JSON (http-nu's own request log) is also given parsed, as `data`.
def log-entry [e: record] {
  let raw = (log-message $e)
  let at = (try { ($e.__REALTIME_TIMESTAMP | into int) * 1000 | into datetime | format date "%+" } catch { "" })
  let v = (log-parse $raw)
  if $v == null { {at: $at, text: $raw} } else { {at: $at, text: $raw, data: $v} }
}

# A site's log as NDJSON, one entry a line: the last `n` lines, then, with follow, each new
# one as it is written, for up to LOG_WINDOW seconds (the same cap as the log page, and for
# the same reason: http-nu does not reap a tail when the client goes away).
def api-logs [label: string, n: int, follow: bool] {
  let unit = (unit-for $label)
  let backlog = (^journalctl -u $unit -o json -n $n --no-pager | complete | get stdout | lines
    | each {|l| try { $l | from json } catch { null } } | where {|e| $e != null })
  let head = ($backlog | each {|e| (log-entry $e | to json -r) + "\n" })
  let ndjson = {'http.response': {headers: {"content-type": "application/x-ndjson"}}}
  if not $follow { return ($head | str join "" | metadata set { merge $ndjson }) }
  # Never `let` the tail: binding it collects it, and a tail only ends at the timeout.
  let cursor = ($backlog | last | get -o __CURSOR | default "")
  let args = (if $cursor == "" { [] } else { [--after-cursor $cursor] })
  ^timeout $"($LOG_WINDOW)" journalctl -u $unit -o json -f ...$args
    | lines
    | each {|l| try { (log-entry ($l | from json) | to json -r) + "\n" } catch { "" } }
    | where {|l| $l != "" }
    | prepend $head
    | metadata set { merge $ndjson }
}

# What's new for sites, docs/changes.md as JSON, newest first: one {date, title, text} per
# `## <date>: <title>` heading, the text its Markdown. Public, so any agent can read it.
def api-changes [] {
  let src = $"($DOCS)/changes.md"
  if not ($src | path exists) { return (resp "changes not found\n" 404 {}) }
  open --raw $src | decode utf-8
    | split row "\n## " | skip 1
    | each {|sec|
      let head = ($sec | lines | first | parse --regex '^(?<date>\d{4}-\d{2}-\d{2}): (?<title>.+)$')
      if ($head | is-empty) { null } else {
        {date: $head.0.date, title: $head.0.title, text: ($sec | lines | skip 1 | str join "\n" | str trim)}
      }
    }
    | where {|c| $c != null }
    | to json -r | metadata set { merge {'http.response': {headers: {"content-type": "application/json"}}} }
}

def api [req: record, cfg: record] {
  if $req.path in ["/api/changes" "/api/changes/"] { return (api-changes) }
  let scopes = (key-scopes $req)
  if ($scopes | is-empty) {
    return (resp "a key is needed, as with git: curl -u \"$KEY:\" ...\n" 401 {"WWW-Authenticate": 'Basic realm="api"'})
  }
  let sites = (key-sites $scopes)
  let parts = ($req.path | str replace --regex '^/api/' '' | split row '/' | where {|p| $p != "" })
  match $parts {
    ["sites"] => {
      $sites | each {|l| {
        site: $l
        remote: $"https://git.($cfg.tenant).cross.stream/($l).git"
        url: $"https://($l).($cfg.tenant).cross.stream/"
      } } | to json -r | metadata set { merge {'http.response': {headers: {"content-type": "application/json"}}} }
    }
    ["sites" $label "logs"] => {
      if $label not-in $sites { resp $"this key does not reach ($label)\n" 403 {} } else {
        let n = (try { $req.query.n? | default "200" | into int } catch { 200 } | [$in 1] | math max | [$in 5000] | math min)
        api-logs $label $n (($req.query.follow? | default "") in ["1" "true"])
      }
    }
    _ => { resp "not found\n" 404 {} }
  }
}

def do-restart [label: string] {
  let r = (^systemctl restart $"site@($label)" | complete)
  if $r.exit_code != 0 { resp $"restart failed: ($r.stderr)" 500 {} } else { resp "" 302 {Location: $"/s/($label)"} }
}

{|req|
  let body = $in
  if ($req.path | str starts-with "/assets/") {
    serve-file $ASSETS "/assets/" $req.path ""
  } else {
    let cfg = (load-cfg)
    if ($cfg | is-empty) {
      "admin not configured" | metadata set { merge {'http.response': {status: 503}} }
    } else {
      if ($req.path | str starts-with "/api/") { return (api $req $cfg) }
      let ss = (make-file-store $"($AUTH_DIR)/sessions" --ttl 30day)
      let sess = (load-session $req $ss)
      # gated areas that aren't a single fixed path: the gallery and per-site pages
      if ($req.path | str starts-with "/screenshots") {
        if ($sess | is-empty) { resp "" 302 {Location: "/"} } else if ($req.path == "/screenshots") { screenshots-page (who-of $sess) $cfg } else { serve-file $SHOTS "/screenshots/" $req.path "image/png" }
      } else if ($req.path | str starts-with "/k/") {
        if ($sess | is-empty) { resp "" 302 {Location: "/"} } else {
          let id = ($req.path | str replace '/k/' '')
          if not (valid-key-id $id) { resp "bad key id" 400 {} } else { key-page $id (who-of $sess) $cfg }
        }
      } else if ($req.path | str starts-with "/s/") {
        if ($sess | is-empty) { resp "" 302 {Location: "/"} } else {
          let parts = ($req.path | str replace --regex '^/s/' '' | split row '/' | where {|p| $p != ""})
          let label = ($parts | get -o 0 | default "")
          if not (log-label $label) { resp "bad label" 400 {} } else {
            match ($parts | skip 1) {
              [] => { site-page $label (who-of $sess) $cfg "detail" }
              ["logs"] => { site-page $label (who-of $sess) $cfg "logs" }
              ["logs" "stream"] => { logs-stream $label }
              _ => { resp "not found" 404 {} }
            }
          }
        }
      } else {
        match $req.path {
          "/auth/login" => {
            let nonce = (random uuid)
            resp "" 302 {Location: $"($cfg.broker)/login?tenant=($cfg.tenant)&nonce=($nonce)", "Set-Cookie": $"authnonce=($nonce); Path=/; HttpOnly; Secure; SameSite=Lax"}
          }
          "/auth/accept" => {
            let nonce = (cookie $req "authnonce")
            let payload = (verify-token ($req.query.token? | default "") $cfg)
            if ($payload | is-empty) {
              resp "invalid token" 403 {}
            } else if (($payload.jti? | default "-") != $nonce) {
              resp "nonce mismatch (replay?)" 403 {}
            } else if not (is-allowed "discord" {id: $payload.sub} $cfg.allowlist) {
              resp $"($payload.sub) is not on the allowlist" 403 {}
            } else {
              let hash = ({sub: $payload.sub, username: ($payload.name? | default ""), sid: (random binary 32 | encode hex)} | to json | do $ss.set)
              resp "" 302 {Location: "/", "Set-Cookie": [$"session=($hash); Path=/; HttpOnly; Secure; SameSite=Lax" "authnonce=; Path=/; Max-Age=0"]}
            }
          }
          # the guide is public: the header links it from the login page, so a logged-out
          # visitor must be able to read it. Everywhere else `who-of` is reached only after an
          # is-empty guard; here the empty case is legitimate, so it defaults instead. Passing
          # $sess straight in would hand `nothing` to a `record` param and 500 the page.
          "/docs" => { docs-page (if ($sess | is-empty) { "" } else { who-of $sess }) $cfg }
          # auth.nu, which the guide's "Sign in with Discord" has a site copy into its repo.
          # Public like the guide, and plain text, so it reads in a browser and saves with curl.
          "/docs/auth.nu" => { serve-file $DOCS "/docs/" $req.path "text/plain; charset=utf-8" }
          "/auth/logout" => {
            let hash = (cookie $req "session")
            if ($hash | is-not-empty) { do $ss.delete $hash }
            resp "" 302 {Location: "/", "Set-Cookie": "session=; Path=/; Max-Age=0"}
          }
          "/create" => {
            if ($sess | is-empty) { resp "unauthorized" 401 {} } else if ($req.method != "POST") { resp "method not allowed" 405 {} } else {
              let label = ((parse-form $body).label? | default "" | str trim)
              do-create $label $cfg (who-of $sess)
            }
          }
          "/keys" => {
            if ($sess | is-empty) { resp "" 302 {Location: "/"} } else { keys-page (who-of $sess) $cfg }
          }
          # Add a key. It starts out pushing nowhere; its page, rendered with the secret shown
          # once, is where you pick its sites. Rendered rather than redirected, for the same
          # reason do-create is: a secret does not belong in a URL.
          "/keys/create" => {
            if ($sess | is-empty) { resp "unauthorized" 401 {} } else if ($req.method != "POST") { resp "method not allowed" 405 {} } else {
              let form = (parse-form $body)
              let name = ($form.name? | default "" | str trim)
              let life = ($form.life? | default $KEY_LIFE)
              if not (valid-key-name $name) {
                resp "name it something, up to 32 of letters, digits, space, dot or dash" 400 {}
              } else if $life not-in ($KEY_LIVES | get id) {
                resp $"a key lasts one of: ($KEY_LIVES | get id | str join ', ')" 400 {}
              } else {
                let minted = (mint-key $name false [] $life)
                if ($minted | is-empty) { resp "the key store did not answer" 500 {} } else {
                  key-page $minted.id (who-of $sess) $cfg $minted.secret
                }
              }
            }
          }
          # Set where a key pushes: every site, or the ticked ones. Only sites that exist count.
          "/keys/update" => {
            if ($sess | is-empty) { resp "unauthorized" 401 {} } else if ($req.method != "POST") { resp "method not allowed" 405 {} } else {
              let f = (form-pairs $body)
              let id = ($f | where k == "id" | get -o 0.v | default "")
              let every = (($f | where k == "scope" | get -o 0.v | default "") == "every")
              let manage = ($f | any {|p| $p.k == "manage" })
              let labels = (load-registry | get -o label | default [])
              let sites = ($f | where k == "site" | get v | where {|l| $l in $labels } | uniq | sort)
              if not (valid-key-id $id) { resp "invalid key id" 400 {} } else {
                let new = (rescope-key $id $every (if $every { [] } else { $sites }) $manage)
                if ($new | is-empty) { resp "no such key, or the key store did not answer" 404 {} } else {
                  resp "" 302 {Location: $"/k/($new)"}
                }
              }
            }
          }
          # Remove a key. The frame id is the name of the thing, and nothing secret is in
          # flight, so this one redirects.
          "/keys/delete" => {
            if ($sess | is-empty) { resp "unauthorized" 401 {} } else if ($req.method != "POST") { resp "method not allowed" 405 {} } else {
              # One id from a key's own page, or every ticked one from the list.
              let ids = (form-pairs $body | where k == "id" | get v | each {|i| $i | str trim } | uniq)
              let known = (all-keys | get -o id | default [])
              if ($ids | is-empty) or ($ids | any {|i| not (valid-key-id $i) }) { resp "invalid key id" 400 {} } else if ($ids | any {|i| $i not-in $known }) {
                resp "no such key" 404 {}
              } else {
                $ids | each {|i| store-remove $i } | ignore
                resp "" 302 {Location: "/keys"}
              }
            }
          }
          "/restart" => {
            if ($sess | is-empty) { resp "unauthorized" 401 {} } else if ($req.method != "POST") { resp "method not allowed" 405 {} } else {
              let label = ((parse-form $body).label? | default "" | str trim)
              if not (valid-label $label) { resp "invalid label" 400 {} } else { do-restart $label }
            }
          }
          _ => {
            if ($sess | is-empty) { login-page "" $cfg.tenant } else { admin-page (who-of $sess) $cfg (load-registry) }
          }
        }
      }
    }
  }
}
