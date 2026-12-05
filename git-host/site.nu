# A site as the admin and git-host both make it: a bare repo with the shared hooks, and a row
# in the registry. The admin makes one from its "create site" form, after a Discord login;
# git-host makes one when a key that can make sites pushes to a site that doesn't exist yet.

export const GIT_ROOT = "/home/app/git"
export const REGISTRY = "/home/app/admin/registry.nuon"
# Canonical location of the deploy hooks: every bare repo's `core.hooksPath` points here, so
# editing a hook takes effect on the next push everywhere. (ce-boot-config symlinks this path at
# the merged layout /home/app/admin/git-host.)
export const HOOKS_DIR = "/home/app/git-host"

export def valid-label [label: string] {
  ($label =~ '^[a-z0-9][a-z0-9-]{0,31}$') and ($label not-in ["admin" "www" "placeholder" "git"])
}

# Keys expire. A key's meta holds `expires`, the moment it stops working (UTC, RFC 3339), and its
# frame on `site.token` is appended with an xs TTL that runs out at the same moment, so the store
# drops the frame too. git-host and the admin's /api also check the date themselves, because an
# older xs can still return a frame after its TTL, until its sweep.
#
# The lifetimes the add form offers. A new key gets KEY_LIFE unless another is chosen.
export const KEY_LIVES = [
  {id: "10m", label: "10 minutes", span: 10min}
  {id: "1h", label: "1 hour", span: 1hr}
  {id: "1d", label: "1 day", span: 1day}
  {id: "3d", label: "3 days", span: 3day}
  {id: "1w", label: "1 week", span: 1wk}
  {id: "1mo", label: "1 month", span: 30day}
  {id: "1y", label: "1 year", span: 365day}
]
export const KEY_LIFE = "1d"
# Keys made before keys expired have no `expires`. They, and the plaintext keys in tokens.json,
# expire at LEGACY_END, a year after expiry came in.
export const LEGACY_END = "2027-12-05T00:00:00Z"

# When a key expires: its `expires`, or LEGACY_END for a key made before keys expired.
export def key-end [meta: record] {
  let e = ($meta.expires? | default "")
  try { (if ($e | is-empty) { $LEGACY_END } else { $e }) | into datetime } catch { 0 | into datetime }
}

export def key-live [meta: record] { (key-end $meta) > (date now) }

# The TTL a key's frame is appended with: the time it has left.
export def key-ttl [meta: record] {
  let ms = ((key-end $meta) - (date now)) / 1ms | into int
  $"time:([$ms 1] | math max)"
}

# The registry is app:app 0660, so both the admin (root) and git-host (app) write it.
export def load-registry [] { if ($REGISTRY | path exists) { open $REGISTRY } else { [] } }

# Make the site `label`, recording who made it. Returns null when made, or {status, error}.
export def create-site [label: string, by: string] {
  let reg = (load-registry)
  let bare = $"($GIT_ROOT)/($label).git"
  if not (valid-label $label) {
    {status: 400, error: "invalid label, use a-z 0-9 - (<=32), not a reserved name"}
  } else if ($label in ($reg | get -o label | default [])) {
    {status: 409, error: $"label ($label) already in use, pick another"}
  } else if ($bare | path exists) {
    {status: 409, error: $"($bare) already exists on disk"}
  } else {
    let init = (^git init --bare -b main $bare | complete)
    if $init.exit_code != 0 { {status: 500, error: $"git init failed: ($init.stderr)"} } else {
      ^git -C $bare config http.receivepack true
      ^git -C $bare config http.uploadpack true
      ^git -C $bare config core.hooksPath $HOOKS_DIR
      $reg | append {label: $label, created: (date now | format date "%Y-%m-%d"), by: $by} | save --force $REGISTRY
      null
    }
  }
}
