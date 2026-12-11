#!/usr/bin/env bash
# install.sh ADDRESS KEY (the console's short line) means the long form with
# the same token and CA fingerprint, and a cut or mangled key is refused.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "FAIL: $*"; exit 1; }
args() { OPENVIBES_PRINT_ARGS=1 sh "$ROOT/install.sh" "$@" | tr '\n' ' '; }

for _ in {1..50}; do
    token=$(head -c 32 /dev/urandom | base64 -w0 | tr '+/' '-_' | tr -d =)
    fp=$(head -c 32 /dev/urandom | sha256sum | cut -d' ' -f1)
    key=$token$(printf %s "$fp" | sed 's/../\\x&/g' | xargs -0 printf '%b' | base64 -w0 | tr '+/' '-_' | tr -d =)
    [[ ${#key} == 86 ]] || fail "the test's own key is ${#key} characters"
    [[ $(args 192.168.1.50 "$key") == "--agent --platform 192.168.1.50 --token $token --ca-sha256 $fp " ]] ||
        fail "key $key: $(args 192.168.1.50 "$key")"
done
echo "ok the key is the token and the CA fingerprint (50 random ones)"

[[ $(args 10.0.0.9:18500 "$key" --distribution-port 18501) == \
    "--agent --platform 10.0.0.9:18500 --token $token --ca-sha256 $fp --distribution-port 18501 " ]] || fail "ports are not passed on"
echo "ok other ports are passed on"

refused() { # DESC ARGS...
    local desc=$1 out; shift
    if out=$(sh "$ROOT/install.sh" "$@" 2>&1); then fail "$desc: accepted"; fi
    grep -q "the key is not complete" <<<"$out" || fail "$desc: $out"
    echo "ok $desc: refused"
}
refused "a cut key" 192.168.1.50 "${key:0:85}"
refused "a key with something after it" 192.168.1.50 "${key}x"
refused "a key with a shell character" 192.168.1.50 "${key:0:85};"
refused "the dots the console shows" 192.168.1.50 "••••••••"
if sh "$ROOT/install.sh" 192.168.1.50 >/dev/null 2>&1; then fail "no key: accepted"; fi
echo "test-install-short: all checks passed"
