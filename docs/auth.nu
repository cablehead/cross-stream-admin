# Copied from cross-stream-site-auth (commit d014c55): change it there, then copy it here.
# auth.nu: sign in with Discord on a cross.stream site, through the broker at
# auth.cross.stream. Copy this file into your site's repo, next to serve.nu.
#
#   use auth.nu
#   const RULES = {allow: ["<a Discord user id>"]}     # or {anyone: true}
#
#   auth handle $RULES {|req, who|
#     # who is {id, name} when signed in and allowed, else null
#   }
#
# `auth handle` serves /auth/login, /auth/accept and /auth/logout, and hands every other
# request to your closure. `auth login`, `auth accept`, `auth logout`, `auth user` and
# `auth gate` are there for a site that routes on its own.
#
# The broker runs Discord's sign-in and sends back a token for 60 seconds, signed by it,
# saying which Discord user this is (sub), for which tenant (aud). This file checks the
# token with the broker's public key, checks it answers the sign-in this browser began
# (jti, the nonce), spends it, checks the user against RULES, and keeps a session.
#
# Needs: `step` on PATH (it is, on a tenant VM) and $env.CROSS_STREAM_SITE_STATE (set for
# every site). Sessions and the broker's public key live in $CROSS_STREAM_SITE_STATE/auth.

const BROKER = "https://auth.cross.stream"
const SESSION = "xs_auth_session"
const NONCE = "xs_auth_nonce"
const NEXT = "xs_auth_next"
const SESSION_DAYS = 30

# --- plumbing -----------------------------------------------------------------------

def respond [status: int, headers: record, body: string = ""] {
  $body | metadata set { merge {'http.response': {status: $status, headers: $headers}} }
}

def dir [] {
  let base = ($env.CROSS_STREAM_SITE_STATE? | default "")
  if ($base | is-empty) { error make {msg: "auth.nu: $env.CROSS_STREAM_SITE_STATE is not set"} }
  let d = ($base | path join "auth")
  mkdir ($d | path join "sessions") ($d | path join "spent")
  $d
}

def cookies [req: record] {
  let raw = ($req.headers | get -o cookie | default "")
  $raw | split row ";" | each {|c| $c | str trim | split row "=" -n 2 }
    | where {|p| ($p | length) == 2 }
    | reduce --fold {} {|p, acc| $acc | upsert $p.0 $p.1 }
}

def set-cookie [name: string, value: string, max_age: int] {
  $"($name)=($value); Path=/; Max-Age=($max_age); HttpOnly; Secure; SameSite=Lax"
}

def host-of [req: record] {
  $req.headers | get -o host | default "" | split row ":" | first
}

# <label>.<tenant>.cross.stream -> <tenant>
def tenant-of [host: string] {
  let p = ($host | split row ".")
  if ($p | length) == 4 and ($p | skip 2 | str join ".") == "cross.stream" { $p.1 } else { null }
}

# where to land after signing in: a path on this site, never another host
def safe-next [] {
  let n = ($in | default "/")
  if ($n =~ '^/[A-Za-z0-9._~!$&''()*+,;=:@%/?-]*$') and not ($n | str starts-with "//") { $n } else { "/" }
}

def now [] { date now | format date "%s" | into int }

def session-file [sid: string] { dir | path join "sessions" ($sid | hash sha256) }

def allowed [rules: record, id: string] {
  ($rules.anyone? | default false) or ($id in ($rules.allow? | default []))
}

# the broker's public key: fetched once over https, then kept in state
def pubkey [] {
  let f = (dir | path join "broker-pub.jwk")
  if not ($f | path exists) {
    let k = (try { http get --raw $"($BROKER)/pubkey" } catch { "" })
    if ($k | str contains '"OKP"') { $k | save -f $f }
  }
  if ($f | path exists) { $f } else { null }
}

def verify [token: string, tenant: string] {
  let key = (pubkey)
  if ($token | is-empty) or $key == null {
    null
  } else {
    let r = ($token | ^step crypto jwt verify --key $key --iss $BROKER --aud $tenant | complete)
    if $r.exit_code == 0 { $r.stdout | from json | get payload } else { null }
  }
}

# a token is good once: its nonce is written down when spent, and kept 10 minutes
# (the token itself lasts 60 seconds)
def spend [jti: string] {
  let spent = (dir | path join "spent")
  ls $spent | where modified < ((date now) - 10min) | each {|f| rm -f $f.name } | ignore
  let f = ($spent | path join ($jti | hash sha256))
  if ($f | path exists) { false } else { "" | save $f; true }
}

# --- the API ------------------------------------------------------------------------

# GET /auth/login[?next=/path]: off to the broker, which comes back to /auth/accept
export def login [req: record] {
  let host = (host-of $req)
  let tenant = (tenant-of $host)
  if $tenant == null {
    respond 400 {} $"($host) is not a site of a cross.stream tenant"
  } else {
    let nonce = (random binary 32 | encode hex | str downcase)
    let ret = ($"https://($host)/auth/accept" | url encode --all)
    let next = ($req.query.next? | safe-next | url encode --all)
    respond 302 {
      Location: $"($BROKER)/login?tenant=($tenant)&nonce=($nonce)&return=($ret)"
      "Set-Cookie": [(set-cookie $NONCE $nonce 600) (set-cookie $NEXT $next 600)]
    }
  }
}

# GET /auth/accept?token=...: the broker's answer. Signs the person in if RULES allow them.
export def accept [req: record, rules: record] {
  let c = (cookies $req)
  let nonce = ($c | get -o $NONCE | default "")
  let tenant = (tenant-of (host-of $req))
  let p = (if $tenant == null { null } else { verify ($req.query.token? | default "") $tenant })
  let clear = [(set-cookie $NONCE "" 0) (set-cookie $NEXT "" 0)]
  if $p == null {
    respond 403 {"Set-Cookie": $clear} "The sign-in did not check out. Try again."
  } else if ($nonce | is-empty) or (($p.jti? | default "") != $nonce) {
    respond 403 {"Set-Cookie": $clear} "This sign-in was not started in this browser. Try again."
  } else if not (spend $p.jti) {
    respond 403 {"Set-Cookie": $clear} "This sign-in was already used. Try again."
  } else if not (allowed $rules $p.sub) {
    respond 403 {"Set-Cookie": $clear} $"Discord user ($p.sub) is not let in here."
  } else {
    let sid = (random binary 32 | encode hex | str downcase)
    {id: $p.sub, name: ($p.name? | default ""), exp: ((now) + $SESSION_DAYS * 86400)}
      | to json | save -f (session-file $sid)
    let next = ($c | get -o $NEXT | default "/" | url decode | safe-next)
    respond 302 {Location: $next, "Set-Cookie": ($clear | append (set-cookie $SESSION $sid ($SESSION_DAYS * 86400)))}
  }
}

# GET /auth/logout[?next=/path]
export def logout [req: record] {
  let sid = (cookies $req | get -o $SESSION | default "")
  if ($sid =~ '^[a-f0-9]{64}$') { rm -f (session-file $sid) }
  respond 302 {Location: ($req.query.next? | safe-next), "Set-Cookie": (set-cookie $SESSION "" 0)}
}

# who is signed in, as {id, name}, or null. RULES are checked again here, so taking
# someone off the list shuts them out at once.
export def user [req: record, rules: record] {
  let sid = (cookies $req | get -o $SESSION | default "")
  if not ($sid =~ '^[a-f0-9]{64}$') {
    null
  } else {
    let f = (session-file $sid)
    let s = (if ($f | path exists) { try { open --raw $f | from json } catch { null } } else { null })
    if $s == null {
      null
    } else if $s.exp < (now) {
      rm -f $f
      null
    } else if not (allowed $rules $s.id) {
      null
    } else {
      {id: $s.id, name: $s.name}
    }
  }
}

# run `page` with who is signed in, or send them to sign in first
export def gate [req: record, rules: record, page: closure] {
  let who = (user $req $rules)
  if $who == null {
    respond 302 {Location: $"/auth/login?next=($req.path | safe-next | url encode --all)"}
  } else {
    do $page $who
  }
}

# a whole site: serves /auth/*, and hands every other request to `site` with who
export def handle [rules: record, site: closure] {
  {|req|
    match $req.path {
      "/auth/login" => (login $req)
      "/auth/accept" => (accept $req $rules)
      "/auth/logout" => (logout $req)
      _ => (do $site $req (user $req $rules))
    }
  }
}
