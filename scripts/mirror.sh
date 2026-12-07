#!/usr/bin/env bash
# The mirror step of the atc action (mirror/action.yml). It copies container
# images that CI already pushed to its own registry, for example ECR, into the
# registry of an atc-server. The source registry stays the canonical copy. The
# atc copy is a mirror that devices and `atc ota publish --from-registry` read.
#
# Each image goes through `skopeo copy --preserve-digests`, so the mirror holds
# the same manifest digest as the source. Without the platform input, an image
# index is copied with every platform (--all). With it, only that platform's
# manifest is copied, which is the form `--from-registry` publishes.
#
# skopeo reads the source credentials the usual way, for example the docker
# config that aws-actions/amazon-ecr-login writes. The atc token goes to skopeo
# only in a 0600 auth file in a 0700 directory under the temp root. It never
# appears in argv, in a child environment, or in the log. An EXIT trap removes
# the directory.
#
# Usage: mirror.sh   (inputs arrive as env; see mirror/action.yml)
#
# Required env:
#   ATC_ACTION_PLATFORM   the platform adapter to load (github)
#   ATC_ACTION_TEMP       the temp root
#   ATC_ACTION_TOKEN      an operator API key of the org
#   ATC_ACTION_SERVER     the atc-server host or URL, for example atc.example.com
#   ATC_ACTION_NAMESPACE  the org's registry namespace
#   ATC_ACTION_IMAGES     one image per line: <source-ref> <repository>:<tag>
# Optional env:
#   ATC_ACTION_IMAGE_PLATFORM   copy only this platform, os/arch[/variant]
#   ATC_ACTION_SKOPEO           the skopeo binary (default: skopeo on PATH;
#                               tests set a stub)
#   ATC_ACTION_JQ               the jq binary (default: jq on PATH)
#   and the runner variables that the adapter names
set -euo pipefail

# A credential that the job set for atc. The mirror never runs atc, so no
# child process (skopeo, jq, base64, rm) gets one.
unset ATC_SERVER_TOKEN ATC_CLIENT_SECRET ATC_CLIENT_ID ATC_CLIENT_SCOPE

# Shell-only path splitting: an external dirname would inherit the token,
# which is still in the environment here.
case "${BASH_SOURCE[0]}" in
  */*) script_dir="${BASH_SOURCE[0]%/*}" ;;
  *) script_dir=. ;;
esac
# shellcheck source=platform.sh disable=SC1091
. "$script_dir/platform.sh"
if ! platform_adapter "${ATC_ACTION_PLATFORM:-}"; then
  printf "error: ATC_ACTION_PLATFORM must be %s, not '%s'\n" \
    "$(platform_list fail ', ' ' or ')" "${ATC_ACTION_PLATFORM:-}" >&2
  exit 1
fi
# shellcheck source=/dev/null disable=SC2154 # platform_adapter sets adapter
. "$adapter"
declare -F write_mirror_outputs > /dev/null ||
  fail platform "the mirror step runs only on $(platform_list write_mirror_outputs ', ' ' or ')"

# ── Environment ───────────────────────────────────────────────────────────────

temp="${ATC_ACTION_TEMP:-}"
[ -n "$temp" ] || fail temp "set ATC_ACTION_TEMP to a private temp directory"
require_platform_env

skopeo_bin="${ATC_ACTION_SKOPEO:-skopeo}"
jq_bin="${ATC_ACTION_JQ:-jq}"
token_raw="${ATC_ACTION_TOKEN:-}"
token="${token_raw//[[:space:]]/}"
server="${ATC_ACTION_SERVER:-}"
namespace="${ATC_ACTION_NAMESPACE:-}"
images="${ATC_ACTION_IMAGES:-}"
image_platform="${ATC_ACTION_IMAGE_PLATFORM:-}"
# From here on the token lives only in a shell variable, so no child inherits it.
unset ATC_ACTION_TOKEN

# ── Inputs ────────────────────────────────────────────────────────────────────

[ -n "$token" ] || fail token "the token is empty. $(token_hint)"
secret_as_stored token "$token_raw" "$token"
mask "$token"

[ -n "$server" ] || fail server "$(input_name server) is empty"
tls_verify=true
case "$server" in
  https://*) host="${server#https://}" ;;
  http://*)
    host="${server#http://}"
    tls_verify=false
    ;;
  *) host="$server" ;;
esac
host="${host%%/*}"
# A host and an optional port: it becomes a key of the auth file and a part of
# every image reference.
[[ "$host" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] ||
  fail server "$(input_name server bare) must be a host or URL such as atc.example.com, not '$server'"

# The distribution-spec component grammar: a separator is '.', '_', '__' or
# a run of '-'.
component='[a-z0-9]+(([._]|__|-+)[a-z0-9]+)*'
[[ "$namespace" =~ ^$component$ ]] ||
  fail namespace "$(input_name namespace bare) must be the org's registry namespace (lowercase letters, digits, '.', '_', '-'), not '$namespace'"

platform_args=(--all)
if [ -n "$image_platform" ]; then
  if ! [[ "$image_platform" =~ ^([a-z0-9]+)/([a-z0-9]+)(/([a-z0-9]+))?$ ]]; then
    fail platform "$(input_name platform bare) must be os/arch[/variant], for example linux/amd64, not '$image_platform'"
  fi
  platform_args=(--override-os "${BASH_REMATCH[1]}" --override-arch "${BASH_REMATCH[2]}")
  [ -n "${BASH_REMATCH[4]}" ] && platform_args+=(--override-variant "${BASH_REMATCH[4]}")
fi

# The distribution-spec grammar for the path below the namespace, and for a tag.
repo_re="^$component(/$component)*\$"
tag_re='^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$'

sources=()
targets=()
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  line="${line%%#*}"
  # Split on whitespace without expanding a glob against the cwd.
  set -f
  # shellcheck disable=SC2206 # the split is the point
  fields=($line)
  set +f
  [ "${#fields[@]}" -eq 0 ] && continue
  if [ "${#fields[@]}" -ne 2 ]; then
    fail images "line $n of $(input_name images bare) must be '<source-ref> <repository>:<tag>', not '$line'"
  fi
  src="${fields[0]}"
  dst="${fields[1]}"
  repo="${dst%:*}"
  tag="${dst##*:}"
  if [ "$repo" = "$dst" ] || ! [[ "$repo" =~ $repo_re ]] || ! [[ "$tag" =~ $tag_re ]]; then
    fail images "line $n of $(input_name images bare): '$dst' must be <repository>:<tag> below the namespace, for example perception/detector:2.1.0"
  fi
  sources+=("$src")
  targets+=("$host/$namespace/$repo:$tag")
done <<< "$images"
[ "${#sources[@]}" -gt 0 ] || fail images "$(input_name images) names no image"

command -v "$skopeo_bin" > /dev/null ||
  fail skopeo "skopeo is not installed. GitHub's ubuntu-24.04 runner has it; on another runner, install it before this step."
# jq builds the output after the copies. Check it first, so a missing jq
# fails before any tag in the registry changes.
command -v "$jq_bin" > /dev/null ||
  fail jq "jq is not installed. GitHub's ubuntu-24.04 runner has it; on another runner, install it before this step."

# ── Auth file ─────────────────────────────────────────────────────────────────

auth_dir="$temp/atc-action-mirror"
rm -rf -- "$auth_dir"
cleanup() { rm -rf -- "$auth_dir"; }
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
(umask 077 && mkdir -p "$auth_dir")
auth_file="$auth_dir/auth.json"
# The registry ignores the user name. base64 gets the token on stdin only.
basic="$(printf 'ci:%s' "$token" | base64 | tr -d '\n')"
mask "$basic"
(umask 077 && printf '{"auths":{"%s":{"auth":"%s"}}}\n' "$host" "$basic" > "$auth_file")

# ── Copy ──────────────────────────────────────────────────────────────────────

digests=()
for i in "${!sources[@]}"; do
  src="${sources[i]}"
  dst="${targets[i]}"
  digest_file="$auth_dir/digest-$i"
  printf 'mirror: %s -> %s\n' "$src" "$dst"
  if ! "$skopeo_bin" copy --retry-times 3 --preserve-digests \
    "${platform_args[@]}" \
    --dest-authfile "$auth_file" --dest-tls-verify="$tls_verify" \
    --digestfile "$digest_file" \
    "docker://$src" "docker://$dst"; then
    fail "skopeo copy" "copying $src to $dst failed; see the log above. A 401 from $host means the token is not an operator API key of this org. 'unknown flag: --preserve-digests' means the runner's skopeo is too old: use ubuntu-24.04."
  fi
  digest="$(cat "$digest_file" 2> /dev/null || true)"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
    fail "skopeo copy" "skopeo copied $src but reported no digest"
  digests+=("$digest")
done

# ── Outputs ───────────────────────────────────────────────────────────────────

mirrored="$(
  for i in "${!sources[@]}"; do
    # The single quotes hold a jq program, not shell expansions.
    # shellcheck disable=SC2016
    "$jq_bin" -n -c --arg source "${sources[i]}" --arg target "${targets[i]}" \
      --arg digest "${digests[i]}" '{source: $source, target: $target, digest: $digest}'
  done | "$jq_bin" -s -c .
)"
write_mirror_outputs "$mirrored"

# The backticks below are Markdown code spans, not command substitution.
# shellcheck disable=SC2016
{
  printf '### atc mirror\n\n'
  printf '| Source | Mirror | Digest |\n|---|---|---|\n'
  for i in "${!sources[@]}"; do
    printf '| `%s` | `%s` | `%s` |\n' "${sources[i]}" "${targets[i]}" "${digests[i]}"
  done
  printf '\nTo make an image installable, run `atc ota publish --from-registry <repository>:<tag>` on a single-platform image.\n'
} | write_summary
