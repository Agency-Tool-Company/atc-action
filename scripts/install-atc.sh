#!/usr/bin/env bash
# Install the atc CLI for the atc action. It downloads the atc installer
# from the install-url input, and its signature from <install-url>.sig.v2.
# It runs the installer only when the signature verifies with a pinned
# Agency release key. The installer verifies the signed release index and
# installs into <temp root>/atc-bin. The platform adapter then puts the bin
# directory on PATH for the later steps, or the caller does.
#
# The signature check needs OpenSSL 3 (pkeyutl -rawin). Without it, the
# script stops before the installer runs. So the installer always finds
# OpenSSL 3 too, and always checks the index signature.
#
# Usage: install-atc.sh
#
# Required env (set by the runner, action.yml or run.sh):
#   ATC_ACTION_PLATFORM   the platform adapter to load (see platform.sh)
#   ATC_ACTION_TEMP       the temp root
#   ATC_ACTION_TRACK      stable or nightly
#   ATC_ACTION_INSTALL_URL  the installer URL, the install-url input. It has
#                           no default: `atc ci <platform>` prints it. It
#                           must be https, and curl follows no redirect to
#                           another scheme.
#   and the runner variables that the adapter names
set -euo pipefail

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

temp="${ATC_ACTION_TEMP:-}"
[ -n "$temp" ] || fail temp "set ATC_ACTION_TEMP to a private temp directory"
require_path_env
track="${ATC_ACTION_TRACK:-stable}"
url="${ATC_ACTION_INSTALL_URL:-}"
[ -n "$url" ] ||
  fail install-url "$(input_name install-url) is empty. Set it to the installer URL that atc ci $ATC_ACTION_PLATFORM prints."
case "$url" in
  https://*) ;;
  *) fail install-url "$(input_name install-url) must be an https:// URL, not $url" ;;
esac

case "$track" in
  stable | nightly) ;;
  *) fail atc-track "$(input_name atc-track bare) must be stable or nightly, not $track" ;;
esac

# The destination, checked before anything is installed: the server input,
# else ATC_SERVER_URL as the job set it. A blank ATC_SERVER_URL is set, and it
# reaches atc, which refuses it. publish.sh checks the same before it passes
# the token.
if [ -z "${ATC_ACTION_SERVER:-}" ] && [ -z "${ATC_SERVER_URL+x}" ]; then
  fail server "no server to send the token to. Set $(input_name server) to your atc-server URL; the setup that 'atc ci' prints already sets it"
fi

# The release keys and the tracks each may sign, the same table as
# ATC_INDEX_PUBKEYS in the atc installer: the AGENCY_KEY_TRACKS table of the
# atc-update keys.rs, one "<public key hex> <track pattern>..." line per key.
# tests/install_test.sh checks that this table equals keys.rs.
ATC_INDEX_PUBKEYS='8f0661861de15f450781f8cdb08a33e094aff7c67539371d9ecc4dd12362202d *'

# may_sign_stable <pattern>...: exit 0 when a pattern admits the track
# stable. Only the stable release signs the installer (keys.rs
# verify_installer). A pattern that ends in "*" matches a prefix with a
# non-empty rest, and "*" alone matches every track.
may_sign_stable() {
  local p
  for p in "$@"; do
    case "$p" in
      "*" | stable) return 0 ;;
      *"*") [[ stable == "${p%"*"}"?* ]] && return 0 ;;
    esac
  done
  return 1
}

# hex_to_file <hex> <out-file>: write the bytes that the hex names.
hex_to_file() {
  local hex="$1" esc="" i
  [[ "$hex" =~ ^([0-9a-f]{2})+$ ]] || return 1
  for ((i = 0; i < ${#hex}; i += 2)); do
    esc+="\\x${hex:i:2}"
  done
  printf '%b' "$esc" > "$2"
}

# verify_installer <script> <sig file>: exit 0 only when the sig file is a
# signature of the atc-installer-v1 statement of the script by a pinned key
# that may sign stable. The statement is "atc-installer-v1 install.sh <length>
# <sha256 hex>" with no newline (keys.rs installer_statement). Some OpenSSL
# builds have returned 0 on a failed verify, so its text must say so.
# The sig file must be exactly one line, "<16 hex> <128 hex>", with or
# without a newline: 145 or 146 bytes. The work files go in a new private
# directory, so a failed write cannot leave an old file for OpenSSL to read.
verify_installer() {
  local script="$1" key_id sig_hex rest size pubkey="" row out len work
  size="$(wc -c < "$2" | tr -d ' ')" || return 1
  [ "$size" = 145 ] || [ "$size" = 146 ] || return 1
  read -r key_id sig_hex rest < "$2" || [ -n "${key_id:-}" ] || return 1
  [[ "$key_id" =~ ^[0-9a-f]{16}$ && "$sig_hex" =~ ^[0-9a-f]{128}$ && -z "$rest" ]] || return 1
  while read -r -a row; do
    [ "${#row[@]}" -gt 1 ] || continue
    [[ "${row[0]}" == "$key_id"* ]] && may_sign_stable "${row[@]:1}" && pubkey="${row[0]}"
  done <<< "$ATC_INDEX_PUBKEYS"
  [ -n "$pubkey" ] || return 1
  work="$(mktemp -d "$temp/atc-sig.XXXXXX")" || return 1
  # `read` splits on a tab and drops a NUL, so the file must also equal the
  # canonical line byte for byte.
  printf '%s %s' "$key_id" "$sig_hex" > "$work/line" || return 1
  [ "$size" = 146 ] && { printf '\n' >> "$work/line" || return 1; }
  cmp -s "$2" "$work/line" || return 1
  # An ed25519 SubjectPublicKeyInfo in DER is a fixed 12-byte prefix and the
  # raw 32-byte key.
  hex_to_file "302a300506032b6570032100$pubkey" "$work/key.der" || return 1
  hex_to_file "$sig_hex" "$work/sig.raw" || return 1
  out="$(openssl dgst -sha256 -r "$script")" || return 1
  len="$(wc -c < "$script" | tr -d ' ')" || return 1
  printf 'atc-installer-v1 install.sh %s %s' "$len" "${out%% *}" > "$work/statement" || return 1
  out="$(openssl pkeyutl -verify -pubin -inkey "$work/key.der" -keyform DER \
    -rawin -in "$work/statement" -sigfile "$work/sig.raw" 2>&1)" || return 1
  rm -rf -- "$work"
  [[ "$out" == *"Signature Verified Successfully"* ]]
}

# OpenSSL 3 has `pkeyutl -rawin`, which an ed25519 check needs. LibreSSL (the
# macOS openssl) and OpenSSL 1.1 do not. The check runs before any download.
if ! command -v openssl > /dev/null || [[ "$(openssl pkeyutl -help 2>&1)" != *-rawin* ]]; then
  fail openssl "OpenSSL 3 is needed to check the signature of the atc installer, and this runner has none. Install OpenSSL 3, or use an image that has it."
fi

bin_dir="$temp/atc-bin"
installer="$temp/atc-install.sh"
mkdir -p "$bin_dir"

# The signature is beside the installer: .sig.v2 goes after the path, before
# a query. A fragment is not sent, so it is dropped.
url_path="${url%%[?#]*}"
url_query="${url:${#url_path}}"
url_query="${url_query%%#*}"
sig_url="$url_path.sig.v2$url_query"

curl -q -fsSL --proto =https --proto-redir =https --retry 5 --retry-delay 2 -o "$installer" "$url"
curl -q -fsSL --proto =https --proto-redir =https --retry 5 --retry-delay 2 -o "$installer.sig.v2" "$sig_url" ||
  fail install-url "cannot download the installer signature $sig_url. The atc installer is not run without its signature."
verify_installer "$installer" "$installer.sig.v2" ||
  fail install-url "the installer at $url has no valid signature from an Agency release key ($sig_url). Refusing to run it."
rm -f "$installer.sig.v2"
ATC_TRACK="$track" ATC_BIN_DIR="$bin_dir" ATC_INSTALL_SKILL=0 sh "$installer"
rm -f "$installer"

add_to_path "$bin_dir"
"$bin_dir/atc" --version
