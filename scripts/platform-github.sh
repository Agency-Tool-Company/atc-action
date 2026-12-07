# shellcheck shell=bash
# The GitHub Actions adapter of the atc action. action.yml runs
# install-atc.sh and publish.sh with ATC_ACTION_PLATFORM=github, and both
# source this file. platform.sh lists the functions that an adapter defines.
#
# GitHub reads workflow commands (::error, ::add-mask::) from stdout. It
# reads step outputs, the summary and PATH additions from the files that the
# runner names in GITHUB_OUTPUT, GITHUB_STEP_SUMMARY and GITHUB_PATH. The
# user passes the secrets as action inputs.
#
# GitHub masks only the exact secret string. So publish.sh trims each secret
# and masks the trimmed form. A leading newline in the token would split the
# ::add-mask:: line and leave the token bare.
#
# Required env (set by the runner):
#   GITHUB_OUTPUT, GITHUB_STEP_SUMMARY   for publish.sh
#   GITHUB_PATH                          for install-atc.sh

# Escape a workflow-command message (%, CR, LF).
esc_data() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}

# Escape a workflow-command property value (the data set plus : and ,).
esc_prop() {
  local s
  s="$(esc_data "$1")"
  s="${s//:/%3A}"
  s="${s//,/%2C}"
  printf '%s' "$s"
}

# The message is escaped, because it can hold an input value.
fail() {
  printf '::error title=%s::%s\n' "$(esc_prop "$1")" "$(esc_data "$2")"
  exit 1
}

diag() {
  local level="$1" file="$2" line="$3" code="$4" msg="$5" props
  props="file=$(esc_prop "$file"),title=$(esc_prop "$code")"
  # Digits only: the line comes from the lint report, unescaped.
  [[ "$line" =~ ^[0-9]+$ ]] && props="$props,line=$line"
  printf '::%s %s::%s\n' "$level" "$props" "$(esc_data "$msg")"
}

# GitHub decodes %25, %0D and %0A in the value before it masks it. So the
# value is escaped, and a literal `%0A` in a secret cannot split it.
mask() {
  printf '::add-mask::%s\n' "$(esc_data "$1")"
}

# GITHUB_OUTPUT takes any value on one line.
output_rules() { :; }

write_outputs() {
  {
    printf 'delivery-id=%s\n' "$1"
    printf 'version=%s\n' "$2"
    printf 'signed=%s\n' "$3"
    printf 'console-url=%s\n' "$4"
  } >> "$GITHUB_OUTPUT"
}

# mirror.sh: the one output, a JSON array on one line.
write_mirror_outputs() {
  printf 'images=%s\n' "$1" >> "$GITHUB_OUTPUT"
}

write_summary() {
  cat >> "$GITHUB_STEP_SUMMARY"
}

# GitHub gives each step a fresh GITHUB_OUTPUT.
clear_outputs() { :; }

require_platform_env() {
  : "${GITHUB_OUTPUT:?set by the GitHub runner}"
  : "${GITHUB_STEP_SUMMARY:?set by the GitHub runner}"
}

# The secrets are action inputs.
secret_name() {
  printf 'the %s input' "$1"
}

# "the token", or "token" with bare.
secret_label() {
  if [ "${2:-}" = bare ]; then
    printf '%s' "$1"
  else
    printf 'the %s' "$1"
  fi
}

# "the channel input", or "channel" with bare.
input_name() {
  if [ "${2:-}" = bare ]; then
    printf '%s' "$1"
  else
    printf 'the %s input' "$1"
  fi
}

# token_hint [federation]: publish.sh passes federation, because the Publish
# step also takes a federation rule. The mirror action does not.
token_hint() {
  if [ "${1:-}" = federation ]; then
    printf '%s' "Pass an operator API key, for example \${{ secrets.ATC_TOKEN }}, or set the federation-rule and federation-audience inputs."
  else
    printf '%s' "Pass an operator API key, for example \${{ secrets.ATC_TOKEN }}."
  fi
}

# Federation: atc reads the federation-rule and federation-audience inputs as
# ATC_FEDERATION_RULE and ATC_FEDERATION_AUDIENCE, gets the job's OIDC token
# with the runner's ACTIONS_ID_TOKEN_REQUEST_ pair, and exchanges it. Only
# this adapter reads the pair: the GitLab include must not hold that code.
federation_source() {
  printf 'github_federation_env'
}

# drop_id_token_request: mask the runner's request token and unset the
# ACTIONS_ID_TOKEN_REQUEST_ pair. In a job with `id-token: write`, the runner
# gives the pair to every step. Each step of action.yml and mirror/action.yml
# except Publish calls this before its first child process. So no other
# program can get an OIDC token for the job.
drop_id_token_request() {
  [ -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ] || mask "$ACTIONS_ID_TOKEN_REQUEST_TOKEN"
  unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
}

# take_id_token_request: publish.sh calls it before its first child process.
# It keeps the pair in shell variables for the publish call, then drops it
# from the environment as the other steps do.
take_id_token_request() {
  id_token_request_url="${ACTIONS_ID_TOKEN_REQUEST_URL:-}"
  id_token_request_token="${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"
  drop_id_token_request
}

# require_id_token_request: fail when the runner gave this step no pair.
require_id_token_request() {
  if [ -z "${id_token_request_url:-}" ] || [ -z "${id_token_request_token:-}" ]; then
    fail id-token "federation needs an OIDC token from the runner, and this step cannot request one. Add 'permissions: id-token: write' to the job."
  fi
}

# with_id_token_request <command...>: run the command with the pair in its
# environment. Only the publish call of publish.sh uses it.
with_id_token_request() {
  ACTIONS_ID_TOKEN_REQUEST_URL="$id_token_request_url" \
    ACTIONS_ID_TOKEN_REQUEST_TOKEN="$id_token_request_token" "$@"
}

# GitHub gets the mask of the trimmed form, so a secret with whitespace is
# used trimmed and stays masked.
secret_as_stored() { :; }

require_path_env() {
  : "${GITHUB_PATH:?set by the GitHub runner}"
}

add_to_path() {
  printf '%s\n' "$1" >> "$GITHUB_PATH"
}
