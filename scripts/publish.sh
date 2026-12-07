#!/usr/bin/env bash
# The publish step of the atc action. It lints the atc.kdl or atc.toml, runs
# `atc ota publish`, and reports the result as outputs and a summary. When the
# publish stops because the atc cache has no image for an `oci` artifact
# (ATC-E0412), it imports that image and publishes again. With
# deliver=true it signs the release with the org key and fails unless the
# release is signed.
#
# ATC_ACTION_PLATFORM names the platform adapter, platform-<name>.sh, beside
# this script. The adapter holds all the code that differs per platform:
# platform.sh lists its functions.
#
# The org key reaches atc the way it does on a laptop: as
# $ATC_CONFIG_HOME/org-keys/<org>.key. ATC_CONFIG_HOME is a fresh 0700
# directory under the temp root, so no login or key from an earlier job on a
# self-hosted runner is read. An EXIT trap deletes it.
#
# The key never appears in argv, in a process environment of atc, or in the
# log: it is written with the printf builtin and only the file path is ever
# printed.
#
# The credential is the token, or a federation rule and audience on a
# platform whose adapter defines federation_source (credential_mode picks
# one). With federation, atc asks the runner for an OIDC token and exchanges
# it itself. The adapter takes the runner's OIDC request out of the
# environment (take_id_token_request) and gives it to the publish call only
# (with_id_token_request), with the rule and the audience. The action stores
# and exports no credential.
#
# Usage: publish.sh   (inputs arrive as env; see action.yml and run.sh)
#
# Required env:
#   ATC_ACTION_PLATFORM   the platform adapter to load
#   ATC_ACTION_TEMP       the temp root
#   ATC_ACTION_CHANNEL, ATC_ACTION_VERSION
#   ATC_ACTION_TOKEN, or (federation only) ATC_ACTION_FEDERATION_RULE,
#   ATC_ACTION_FEDERATION_AUDIENCE, ATC_ACTION_SERVER and the runner's
#   OIDC request variables that the adapter names
#   and the runner variables that the adapter names
# Optional env:
#   ATC_ACTION_DELIVER, ATC_ACTION_SIGNING_KEY, ATC_ACTION_ORG,
#   ATC_ACTION_SERVER, ATC_ACTION_CONSOLE_URL, ATC_ACTION_CONFIG,
#   ATC_ACTION_ONLY, ATC_ACTION_WAIT
#   ATC_ACTION_WORKSPACE     trimmed from lint file paths
#   ATC_ACTION_ATC   the atc binary (default: atc on PATH; tests set a stub)
#   and the optional env of the adapter
set -euo pipefail

# Shell-only path splitting: an external dirname would inherit the secrets,
# which are still in the environment here.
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

# output_value <name> <value>: refuse a value that the outputs cannot carry.
# A line break would add a line to the output file. The adapter adds the
# rules of its own output file.
output_value() {
  if [[ "$2" == *[$'\r\n']* ]]; then
    fail outputs "$1 holds a line break, which a step output cannot carry"
  fi
  output_rules "$1" "$2"
}

# credential_mode <platform> <token> <rule> <audience> <server input>
# [<job credential> [<job client credential>]]: print the credential mode,
# token or federation. The job credential is the name of a credential
# variable for atc that the job set, or empty. The job client credential is
# the name of a client credential variable that the job set, or empty. On a
# refusal, print the title and the message on two lines and return 1. It
# uses builtins only, and it changes nothing, so a command substitution can
# call it. Federation needs an adapter that defines federation_source.
credential_mode() {
  local platform="$1" token="$2" rule="$3" audience="$4" server="$5" job_credential="${6:-}"
  local job_client="${7:-}" hex4='[0-9A-Fa-f]{4}' other="" fn
  if [ -z "$rule$audience" ]; then
    if [ -z "$token" ]; then
      printf 'token\nthe token is empty. %s' "$(token_hint federation)"
      return 1
    fi
    # The publish call gets the token as ATC_SERVER_TOKEN, which replaces
    # one from the job. A client credential would reach atc beside it.
    if [ -n "$job_client" ]; then
      printf 'token\nset %s or %s, not both. atc takes one credential.' "$job_client" "$(secret_name token)"
      return 1
    fi
    printf token
    return 0
  fi
  if ! declare -F federation_source > /dev/null; then
    printf 'federation-rule\nfederation is not available on %s. Unset ATC_ACTION_FEDERATION_RULE and ATC_ACTION_FEDERATION_AUDIENCE, and use ATC_TOKEN.' "$platform"
    return 1
  fi
  # Without these, the request pair would stay in the environment or the
  # publish would stop with a missing command.
  for fn in take_id_token_request require_id_token_request with_id_token_request; do
    if ! declare -F "$fn" > /dev/null; then
      printf 'federation-rule\nfederation is not complete on %s: its adapter does not define %s. Use %s.' \
        "$platform" "$fn" "$(secret_name token)"
      return 1
    fi
  done
  if [ -n "$token" ]; then
    other="$(secret_name token)"
  elif [ -n "$job_credential" ]; then
    other="$job_credential"
  fi
  if [ -n "$other" ]; then
    printf 'token\nset %s or %s with %s, not both. Federation replaces the token.' \
      "$other" "$(input_name federation-rule)" "$(input_name federation-audience)"
    return 1
  fi
  if [ -z "$rule" ]; then
    printf 'federation-rule\n%s is empty. Federation needs it and %s.' \
      "$(input_name federation-rule)" "$(input_name federation-audience)"
    return 1
  fi
  if [ -z "$audience" ]; then
    printf 'federation-audience\n%s is empty. Federation needs it and %s.' \
      "$(input_name federation-audience)" "$(input_name federation-rule)"
    return 1
  fi
  if ! [[ "$rule" =~ ^$hex4$hex4-$hex4-$hex4-$hex4-$hex4$hex4$hex4$ ]]; then
    printf "federation-rule\n%s must be a rule id (a UUID), not '%s'" "$(input_name federation-rule)" "$rule"
    return 1
  fi
  case "$audience" in
    https://*) ;;
    *)
      printf "federation-audience\n%s must start with https://, not '%s'" "$(input_name federation-audience)" "$audience"
      return 1
      ;;
  esac
  if [ -z "$server" ]; then
    printf 'server\nfederation needs %s; atc never sends an OIDC token to a default server' "$(input_name server)"
    return 1
  fi
  printf federation
}

# ── Environment ───────────────────────────────────────────────────────────────

temp="${ATC_ACTION_TEMP:-}"
[ -n "$temp" ] || fail temp "set ATC_ACTION_TEMP to a private temp directory"
require_platform_env

atc_bin="${ATC_ACTION_ATC:-atc}"
# Trimmed, as the key is below: a platform masks only the exact secret string,
# so the mask must get the string that atc uses.
token_raw="${ATC_ACTION_TOKEN:-}"
# Trimmed in the shell: a `tr` child would inherit the secrets, which are still
# in the environment here.
token="${token_raw//[[:space:]]/}"
signing_key_raw="${ATC_ACTION_SIGNING_KEY:-}"
channel="${ATC_ACTION_CHANNEL:-}"
version="${ATC_ACTION_VERSION:-}"
deliver="${ATC_ACTION_DELIVER:-false}"
org="${ATC_ACTION_ORG:-}"
server="${ATC_ACTION_SERVER:-}"
console_url="${ATC_ACTION_CONSOLE_URL:-$server}"
config="${ATC_ACTION_CONFIG:-}"
only="${ATC_ACTION_ONLY:-}"
wait_flag="${ATC_ACTION_WAIT:-false}"
workspace="${ATC_ACTION_WORKSPACE:-}"
rule="${ATC_ACTION_FEDERATION_RULE:-}"
audience="${ATC_ACTION_FEDERATION_AUDIENCE:-}"
# A credential that the job sets for atc itself. With federation it is
# refused, because atc could read it in place of the rule. atc counts a
# client id or a client scope without the secret as a client credential too.
# A client credential is also refused with the token input.
job_client=""
for name in ATC_CLIENT_SCOPE ATC_CLIENT_ID ATC_CLIENT_SECRET; do
  if [ -n "${!name:-}" ]; then
    job_client="$name"
  fi
done
job_credential="$job_client"
if [ -n "${ATC_SERVER_TOKEN:-}" ]; then
  job_credential=ATC_SERVER_TOKEN
fi
# The action passes its own rule and audience to each call that needs them.
# A pair that the job sets never reaches atc.
unset ATC_FEDERATION_RULE ATC_FEDERATION_AUDIENCE
# The runner's OIDC request is a secret too. A federation adapter keeps it in
# shell variables, masks it and removes it from the environment. Then every
# OIDC request variable is removed, also when the adapter does not take it.
if declare -F take_id_token_request > /dev/null; then
  take_id_token_request
fi
unset_id_token_requests
# The secrets now live only in shell variables. Remove them from the
# environment so no child process (lint, import, jq) inherits them. The
# credential goes back into the environment for the publish call only.
unset ATC_ACTION_TOKEN ATC_ACTION_SIGNING_KEY
# A credential that the job set for atc goes too, in both modes. The checks
# below need only its name, which job_credential and job_client keep.
unset ATC_SERVER_TOKEN ATC_CLIENT_SECRET ATC_CLIENT_ID ATC_CLIENT_SCOPE
# After the unset: rm is the first child process, and it gets no secret.
clear_outputs

# Not in a command substitution: fail's error line must reach the log.
require_bool() {
  case "$2" in
    true | false) ;;
    *) fail "$1" "$(input_name "$1" bare) must be true or false, not '$2'" ;;
  esac
}

# ── Inputs ────────────────────────────────────────────────────────────────────

require_bool deliver "$deliver"
require_bool wait "$wait_flag"
# The refusal comes back as two lines, so fail runs here and its error line
# reaches the log.
if ! mode="$(credential_mode "$ATC_ACTION_PLATFORM" "$token" "$rule" "$audience" "$server" \
  "$job_credential" "$job_client")"; then
  fail "${mode%%$'\n'*}" "${mode#*$'\n'}"
fi
[ -n "$channel" ] || fail channel "$(input_name channel) is empty"
[ -n "$version" ] || fail version "$(input_name version) is empty"
# The destination is the server input, else ATC_SERVER_URL as the job set it.
# A blank ATC_SERVER_URL reaches atc, which refuses it. The config's server
# block names no destination here: atc sends a token only to a server that
# the job named, and the config may come from anywhere above the checkout.
if [ -z "$server" ] && [ -z "${ATC_SERVER_URL+x}" ]; then
  fail server "no server to send the token to. Set $(input_name server) to your atc-server URL; the setup that 'atc ci' prints already sets it"
fi
# Check the outputs that come from inputs now, so a bad value fails before
# anything is published. The console link is checked in the form it takes.
output_value version "$version"
[ -z "$console_url" ] || output_value console-url "${console_url%/}/channels/deliveries/x"
if [ "$mode" = federation ]; then
  require_id_token_request
else
  secret_as_stored token "$token_raw" "$token"
  mask "$token"
fi

only_args=()
# Split on whitespace, but never expand a glob such as `app*` against the cwd.
set -f
for name in $only; do
  only_args+=(--only "$name")
done
set +f
if [ "$deliver" = true ] && [ "${#only_args[@]}" -gt 0 ]; then
  fail only "$(input_name only bare) cannot be used with $(input_name deliver bare): a release carries every artifact in the config"
fi

signing_key=""
if [ "$deliver" = true ]; then
  [ -n "$signing_key_raw" ] || fail signing-key "deliver is true and $(secret_name signing-key) is empty. The action never publishes an unsigned release. Pass the contents of the <org>.key file that 'atc org key generate' wrote."
  [ -n "$org" ] || fail org "deliver is true and $(input_name org) is empty. The signing key is filed under the org id."
  # The org names a file, so it must be one path component.
  case "$org" in
    '' | . | .. | */* | *[!A-Za-z0-9._-]*) fail org "$(input_name org bare) must be an org id (letters, digits, '.', '_', '-')" ;;
  esac
  signing_key="${signing_key_raw//[[:space:]]/}"
  secret_as_stored signing-key "$signing_key_raw" "$signing_key"
  # A platform masks only the exact secret string, so mask the trimmed form.
  mask "$signing_key"
  if ! [[ "$signing_key" =~ ^[0-9A-Fa-f]{64}$ ]]; then
    fail signing-key "$(secret_label signing-key bare) must be 64 hex characters (the <org>.key file). The value is not shown."
  fi
fi

# ── Isolated config home ──────────────────────────────────────────────────────

home="$temp/atc-action-home"
rm -rf -- "$home"
cleanup() { rm -rf -- "$home"; }
trap cleanup EXIT
# A cancelled job gets TERM (or INT). Exiting from the handler runs the EXIT
# trap, so the key directory goes. KILL runs nothing: the cleanup step of the
# caller covers it.
trap 'exit 143' TERM
trap 'exit 130' INT
(
  umask 077
  mkdir -p "$home/org-keys"
  if [ -n "$signing_key" ]; then
    printf '%s\n' "$signing_key" > "$home/org-keys/$org.key"
  fi
)

run_atc() {
  ATC_CONFIG_HOME="$home" "$atc_bin" --non-interactive "$@"
}

# run_atc_with_credential <args...>: run atc with the credential of the mode
# in its environment. Only the publish call uses it.
run_atc_with_credential() {
  if [ "$mode" = federation ]; then
    ATC_FEDERATION_RULE="$rule" ATC_FEDERATION_AUDIENCE="$audience" \
      with_id_token_request run_atc "$@"
  else
    ATC_SERVER_TOKEN="$token" run_atc "$@"
  fi
}

config_args=()
[ -n "$config" ] && config_args=(-c "$config")

# ── Federation preflight ──────────────────────────────────────────────────────

# An atc older than the federation support ignores the two variables and
# publishes with no credential. So the installed atc must report them as its
# credential source before anything else runs. The preflight gets no request
# token: the source comes from the two variables alone.
#
# Only a status that atc reported says which atc this is. A failed call, an
# error document ("ok": false, also with exit 0), or output that is not a JSON
# object, names no track. Under --json atc writes
# its error document only to stdout, and this step captures it. So the
# refusal carries what atc printed: the code and the message of the
# document, else the start of the output.
if [ "$mode" = federation ]; then
  command -v jq > /dev/null ||
    fail jq "jq is not installed. The federation preflight needs it to read the status that atc reports."
  set +e
  auth_json="$(ATC_FEDERATION_RULE="$rule" ATC_FEDERATION_AUDIENCE="$audience" run_atc --json auth status)"
  auth_status=$?
  set -e
  auth_source=""
  if [ "$auth_status" -ne 0 ] || [ -z "$auth_json" ] ||
    ! auth_source="$(jq -er 'if type != "object" then error("not an object")
      elif .ok == false then error("an error document") else .credential_source // "" end' \
      <<< "$auth_json" 2> /dev/null)"; then
    [ -n "$auth_json" ] || fail "atc auth status" "atc auth status failed (exit $auth_status) and printed nothing"
    # "<code>: <message>", or only the message when the document has no code.
    auth_error="$(jq -r 'if type == "object" and (.message | type) == "string"
      then [(.code // empty | tostring), .message] | join(": ") else empty end' <<< "$auth_json" 2> /dev/null)" ||
      auth_error=""
    [ -z "$auth_error" ] || fail "atc auth status" "atc auth status failed (exit $auth_status): $auth_error"
    fail "atc auth status" "atc auth status failed (exit $auth_status) and printed no JSON error. Its output, cut to 200 characters: ${auth_json:0:200}"
  fi
  if [ "$auth_source" != "$(federation_source)" ]; then
    fail "atc auth status" "this atc does not read ATC_FEDERATION_RULE; set atc-track to nightly. It reports the credential source '$auth_source'."
  fi
fi

# ── Lint ──────────────────────────────────────────────────────────────────────

lint_out="$temp/atc-action-lint.json"
set +e
run_atc --json "${config_args[@]+"${config_args[@]}"}" config lint > "$lint_out"
lint_status=$?
set -e

if [ -s "$lint_out" ] && jq -e 'type == "object" and (.diagnostics | type == "array")' "$lint_out" > /dev/null 2>&1; then
  lint_file="$(jq -r '.file' "$lint_out")"
  [ -n "$workspace" ] && lint_file="${lint_file#"$workspace"/}"
  while IFS= read -r diag; do
    sev="$(jq -r '.severity' <<< "$diag")"
    code="$(jq -r '.code' <<< "$diag")"
    msg="$(jq -r '.message' <<< "$diag")"
    line="$(jq -r '.line // empty' <<< "$diag")"
    case "$sev" in error) level=error ;; *) level=warning ;; esac
    diag "$level" "$lint_file" "$line" "$code" "$msg"
  done < <(jq -c '.diagnostics[]' "$lint_out")
  errors="$(jq -r '.errors' "$lint_out")"
  [ "$errors" = 0 ] || fail "atc config lint" "the config has $errors error(s); nothing was published"
elif [ "$lint_status" -ne 0 ]; then
  fail "atc config lint" "atc config lint failed (exit $lint_status) and wrote no report"
fi
rm -f "$lint_out"

# ── Publish ───────────────────────────────────────────────────────────────────

publish_args=(ota publish --channel "$channel" --version "$version")
publish_args+=("${only_args[@]+"${only_args[@]}"}")
[ -n "$server" ] && publish_args+=(--server "$server")
[ -n "$org" ] && publish_args+=(--org "$org")
[ "$deliver" = true ] && publish_args+=(--deliver)
[ "$wait_flag" = true ] && publish_args+=(--wait)

out_file="$temp/atc-action-publish.json"
err_file="$temp/atc-action-publish.err"

# publish_once: run `atc ota publish` one time. Sets publish_status, and on a
# failure err_code, err_msg, err_fix and err_docs.
publish_once() {
  local -a statuses
  # stdout (the JSON report) goes to a file. stderr goes to the log live and
  # to a file, so a failure can be explained. The credential reaches atc only
  # as env.
  exec 3> "$out_file"
  set +e
  run_atc_with_credential --json \
    "${config_args[@]+"${config_args[@]}"}" "${publish_args[@]}" 2>&1 1>&3 3>&- |
    tee "$err_file" >&2
  statuses=("${PIPESTATUS[@]}")
  set -e
  exec 3>&-
  publish_status="${statuses[0]}"
  err_code="" err_msg="" err_fix="" err_docs=""
  [ "$publish_status" -ne 0 ] || return 0
  # Under --json, atc writes its error as one document on stdout
  # ({ok: false, code, message, fix_command, docs_url}), not as text on stderr.
  # Read it from there; stderr still carries any progress lines.
  if [ -s "$out_file" ] && jq -e 'type == "object" and .ok == false' "$out_file" > /dev/null 2>&1; then
    err_code="$(jq -r '.code // empty' "$out_file")"
    err_msg="$(jq -r '.message // empty' "$out_file")"
    err_fix="$(jq -r '.fix_command // empty' "$out_file")"
    err_docs="$(jq -r '.docs_url // empty' "$out_file")"
  fi
}

# import_args_from_fix <fix command>: set import_args to the arguments of
# `atc oci import` when the fix command is exactly that import, as ATC-E0412
# gives it: `atc oci import <ref> [--platform <p>] [--layer-format <f>]`.
# Return 1 for anything else. The command is never run through a shell: each
# word must be plain (no quote, space or shell character), and only these two
# flags are accepted.
import_args_from_fix() {
  local rest word flag=""
  local -a words
  import_args=()
  case "$1" in
    'atc oci import '*) rest="${1#atc oci import }" ;;
    *) return 1 ;;
  esac
  set -f
  # shellcheck disable=SC2206 # split on spaces, globbing is off
  words=($rest)
  set +f
  [ "${#words[@]}" -gt 0 ] || return 1
  # The reference comes first, and it is not a flag.
  [[ "${words[0]}" != -* ]] || return 1
  for word in "${words[@]}"; do
    [[ "$word" =~ ^[A-Za-z0-9._:/@+=-]+$ ]] || return 1
    if [ -n "$flag" ]; then
      [[ "$word" != -* ]] || return 1
      import_args+=("$flag" "$word")
      flag=""
      continue
    fi
    case "$word" in
      --platform | --layer-format) flag="$word" ;;
      -*) return 1 ;;
      *)
        # One reference, first.
        [ "${#import_args[@]}" -eq 0 ] || return 1
        import_args+=("$word")
        ;;
    esac
  done
  [ -z "$flag" ] && [ "${#import_args[@]}" -gt 0 ]
}

# A config can name an `oci` artifact whose image is not in the atc cache of
# this runner: a hosted runner starts empty. atc then refuses the publish with
# ATC-E0412 and names the import that stores the image. Run that import and
# publish again, once per image, so the config alone says what is published.
# The cache is the per-user one ($HOME/.local/share/atc), not the isolated
# config home, so a self-hosted runner keeps it between jobs. The import gets
# no token: it reads registry credentials from the Docker config of the
# runner, as `docker pull` does.
imported=" "
while :; do
  publish_once
  [ "$publish_status" -ne 0 ] || break
  [ "$err_code" = ATC-E0412 ] || break
  import_args_from_fix "$err_fix" || break
  ref="${import_args[0]}"
  # The same image missing again after its import: importing again would not
  # help, so report the refusal.
  case "$imported" in *" $ref "*) break ;; esac
  imported="$imported$ref "
  printf 'atc-action: %s\n' "the cache has no image for an oci artifact. Importing $ref, then publishing again." >&2
  if ! run_atc oci import "${import_args[@]}" >&2; then
    fail "atc oci import" "could not import $ref, which the config names for an oci artifact. The runner needs read access to that registry: log in to it (docker login) before this step, or import the image yourself with 'atc oci import $ref'."
  fi
done

if [ "$publish_status" -ne 0 ]; then
  # Both the error document and stderr are searched for the known failures.
  haystack="$err_msg"$'\n'"$(cat "$err_file")"
  case "$haystack" in
    *'admin route not found'*)
      if [ "$mode" = federation ]; then
        fail "atc ota publish" "the server refused the federated credential. Check that $(input_name federation-rule) names a rule of this org that admits this repository and environment, and that $(input_name federation-audience) is the audience of that rule. The key of the rule needs role org_operator (or org_hook_publisher when the config declares hooks or a module)."
      fi
      fail "atc ota publish" "the server refused the token. Check that $(secret_name token) holds a live operator API key for this org with role org_operator (or org_hook_publisher when the config declares hooks or a module)."
      ;;
    *'does not verify against an active org key'*)
      fail "atc ota publish" "the server does not know this signing key. Register it with 'atc org key register --org $org' as an org admin, then re-run: the run adopts the release it created."
      ;;
  esac
  if [ -n "$err_msg" ]; then
    detail="${err_code:+$err_code: }$err_msg"
    [ -n "$err_fix" ] && detail="$detail"$'\n'"fix: $err_fix"
    [ -n "$err_docs" ] && detail="$detail"$'\n'"docs: $err_docs"
    fail "atc ota publish" "$detail"
  fi
  fail "atc ota publish" "atc ota publish failed (exit $publish_status) and wrote no error report; see the log above"
fi

if ! { [ -s "$out_file" ] && jq -e 'type == "object"' "$out_file" > /dev/null 2>&1; }; then
  fail "atc ota publish" "atc ota publish succeeded but wrote no JSON report"
fi

# ── Postflight and outputs ────────────────────────────────────────────────────

delivery_id="$(jq -r '.delivery_id // empty' "$out_file")"
signed="$(jq -r 'if has("signed") then (.signed | tostring) else "" end' "$out_file")"
published_version="$(jq -r '.version // empty' "$out_file")"

if [ "$deliver" = true ]; then
  # `null` is a release an earlier publish already published, which this run
  # reused without signing. That publish may have been unsigned on a channel
  # where signing is optional, and nothing here can read its signatures. So it
  # fails closed: the action promises a signed release.
  case "$signed" in
    true) ;;
    null) fail "atc ota publish" "this content was already published as release $delivery_id by an earlier publish, and the action cannot prove that release is signed. Publish under a new version label." ;;
    *) fail "atc ota publish" "release $delivery_id is not signed. Devices on a channel that requires signed releases will refuse it." ;;
  esac
fi

link=""
if [ -n "$console_url" ] && [ -n "$delivery_id" ]; then
  link="${console_url%/}/channels/deliveries/$delivery_id"
fi

# Check every value before the adapter opens the file: a refused value
# writes no output at all.
output_value delivery-id "$delivery_id"
output_value version "$published_version"
output_value signed "$signed"
output_value console-url "$link"
write_outputs "$delivery_id" "$published_version" "$signed" "$link"

# The backticks below are Markdown code spans, not command substitution.
# shellcheck disable=SC2016
{
  printf '### atc publish\n\n'
  printf '| Artifact | Kind | Version | State |\n|---|---|---|---|\n'
  jq -r '.artifacts[]? | "| `\(.name)` | \(.kind) | `\(.version)` | \(.state) |"' "$out_file"
  printf '\nChannel: `%s`\n' "$channel"
  if [ -n "$delivery_id" ]; then
    printf '\nRelease: `%s` (signed: %s)' "$delivery_id" "$signed"
    [ -n "$link" ] && printf ' [open in Deploy](%s)' "$link"
    printf '\n\nNo device moves until an assignment, pin or deployment names the release.\n'
  fi
} | write_summary

rm -f "$out_file" "$err_file"
