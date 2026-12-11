#!/usr/bin/env bash
# The installer end to end, in podman containers with systemd, against a
# local repository signed with a throwaway key (releases spec §6):
#   1. platform: install.sh (no terminal: prints the next steps), setup
#      --quick with the baseline rules published, openvibes-admin agent
#      command → the one-line agent command;
#   2. agent: that command enrolls the agent (install.sh --agent) and,
#      through its --rules and --alarm-rules, the agent gets the threat
#      alarm collector (process_events) and fetches and accepts both the
#      baseline and the baseline alarm rules (P14);
#   2a. the same line enrolls agents on Debian 12, Ubuntu 22.04, Arch,
#      AlmaLinux 9 and Fedora 45 from the test apt, pacman and dnf repositories, and each
#      accepts the baseline rule set;
#   2b. a Repair moves distribution (--move-agent-ports); an agent from the
#      new line (--distribution-port) accepts the baseline there;
#   2c. the console's short line (ADDRESS KEY), by the platform's IP address:
#      the agent gets the project's rule sets with none named in its config;
#   3. refusals, each leaving no agent package behind: a wrong package-key
#      fingerprint, a wrong CA fingerprint, a server whose certificate is
#      not from the CA it serves, Fedora 43 and Debian 11 agents, the
#      platform on Debian 12 and Fedora 45, and an agent that is already configured (its
#      agent.toml unchanged).
# Usage: tests/install-e2e.sh PKG_DIR
#   PKG_DIR  openvibes-{ingest,distribution,vulns,admin}-*.rpm, one
#            openvibes-agent-*.rpm, one openvibes-agent_*_amd64.deb, one
#            openvibes-agent-*-x86_64.pkg.tar.zst and
#            openvibes-rules-baseline-*.noarch.rpm (other files are ignored)
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PODMAN=${PODMAN:-podman}
NET=ov-install-e2e
W=$ROOT/target/install-e2e
IMAGE=ov-install-e2e:44
[[ $# == 1 ]] || { echo "usage: $0 RPM_DIR" >&2; exit 2; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }
in_c() { "$PODMAN" exec "$1" bash -c "$2"; }
names=(repo platform agent agent2 agent3 agent4 platform2 f43 debian11 debplatform agent-debian agent-ubuntu agent-arch agent-alma agent-fedora45 f45platform)
cleanup() {
    local status=$?
    if ((status != 0)); then
        for c in platform agent agent3 agent4; do
            echo "--- $c: openvibes-ingest, openvibes-distribution, openvibes-agent"
            "$PODMAN" exec "$c" journalctl -u openvibes-ingest -u openvibes-distribution -u openvibes-agent --no-pager -n 60 2>/dev/null || true
        done
        # What the platform stored for each agent: a missed health write
        # shows here, not in the journals.
        echo "--- platform: agents as stored"
        # shellcheck disable=SC2016  # expands inside the container
        "$PODMAN" exec platform bash -c '
            for id in $(runuser -u openvibes-admin -- openvibes-admin agent list | awk "{print \$1}"); do
                runuser -u openvibes-admin -- openvibes-admin agent show "$id"
            done
            runuser -u postgres -- psql -d openvibes -Atc \
                "SELECT agent_id, last_seen_at, health_at, health->'"'"'rule_sets'"'"' FROM agents"' 2>/dev/null || true
    fi
    # KEEP=1 leaves the containers for inspection after a failure.
    if ((status != 0)) && [[ -n ${KEEP:-} ]]; then exit "$status"; fi
    "$PODMAN" rm -f "${names[@]}" >/dev/null 2>&1 || true
    "$PODMAN" network rm -f "$NET" >/dev/null 2>&1 || true
    exit "$status"
}
trap cleanup EXIT
wait_for() { # DESC SECONDS CONTAINER COMMAND
    local i
    for ((i = 0; i < $2; i++)); do
        if in_c "$3" "$4" >/dev/null 2>&1; then ok "$1"; return 0; fi
        sleep 1
    done
    fail "$1 (after $2 s)"
}

# The repository: every package signed with a throwaway key (RPMs inside,
# the .deb and Arch package by a detached .sig) and published by the real
# scripts/build-repo.sh: dnf, apt and pacman repositories, metadata signed.
rm -rf "$W"; mkdir -p "$W/repo/rpm/fedora/44/x86_64" "$W/repo/deb" "$W/repo/arch/x86_64"
for f in "$1"/openvibes-{ingest,distribution,vulns,admin,agent}-[0-9]*.x86_64.rpm \
    "$1"/openvibes-rules-baseline-[0-9]*.noarch.rpm; do
    cp "$f" "$W/repo/rpm/fedora/44/x86_64/"
done
cp "$1"/openvibes-agent_*_amd64.deb "$W/repo/deb/"
cp "$1"/openvibes-agent-[0-9]*-x86_64.pkg.tar.zst "$W/repo/arch/x86_64/"
cp "$ROOT/install.sh" "$W/"
# shellcheck disable=SC2016  # expands inside the container
"$PODMAN" run --rm -v "$W:/w:z" -v "$ROOT:/src:ro,z" -w /src registry.fedoraproject.org/fedora:44 bash -c '
    set -e
    dnf -q -y install rpm-build rpm-sign gnupg2 createrepo_c dpkg-dev pacman bsdtar zstd >/dev/null 2>&1
    export GNUPGHOME=/tmp/g; mkdir -m 0700 $GNUPGHOME
    gpg --batch --pinentry-mode loopback --passphrase pw --quick-gen-key "test <t@example.invalid>" rsa2048 sign 1d 2>/dev/null
    fpr=$(gpg --with-colons --list-secret-keys | awk -F: "\$1==\"fpr\"{print \$10; exit}")
    gpg --armor --export "$fpr" > /w/openvibes.gpg
    echo "$fpr" > /w/fpr
    export RPM_SIGNING_KEY=$(gpg --batch --pinentry-mode loopback --passphrase pw --armor --export-secret-keys "$fpr")
    export RPM_SIGNING_PASSPHRASE=pw
    bash scripts/sign-rpms.sh /w/repo/rpm/fedora/44/x86_64 /w/openvibes.gpg
    for p in /w/repo/deb/*.deb /w/repo/arch/x86_64/*.pkg.tar.zst; do
        gpg --batch --pinentry-mode loopback --passphrase pw --detach-sign --output "$p.sig" "$p"
    done
    bash scripts/build-repo.sh /w/repo /w/openvibes.gpg' >/dev/null || fail "sign and publish the test repository"
FPR=$(cat "$W/fpr")
ENV="OPENVIBES_SITE=http://repo:8000 OPENVIBES_KEY_FINGERPRINT=$FPR"
ok "test repository signed ($FPR)"

# Image: systemd without gnupg2 (the installer adds it); python3 serves
# the test repository from the same image, so the server starts without a
# dnf download (installing it at start was flaky on the runner).
# udev's default MAC policy would give eth0 a new address when systemd
# boots in the container, so replies to podman's address never arrive and
# the other containers cannot reach it: keep podman's MAC.
printf 'FROM registry.fedoraproject.org/fedora:44
RUN dnf -q -y install systemd postgresql-server procps-ng util-linux curl polkit sudo python3 openssl && dnf -q -y remove gnupg2 || true; dnf clean all
RUN mkdir -p /etc/systemd/network && printf "[Match]\\nOriginalName=*\\n[Link]\\nMACAddressPolicy=none\\n" > /etc/systemd/network/99-default.link
' | "$PODMAN" build -q -t "$IMAGE" -f - "$W" >/dev/null
"$PODMAN" network create "$NET" >/dev/null
# Names go into each container's /etc/hosts: container DNS on a user
# network is missing on some hosts (the GitHub runner's podman).
HOSTS=()
known() { # NAME: later containers can reach it by name
    HOSTS+=(--add-host "$1:$("$PODMAN" inspect "$1" --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')")
}
"$PODMAN" run -d --name repo --network "$NET" -v "$W/repo:/srv:z" -w /srv \
    "$IMAGE" python3 -m http.server 8000 >/dev/null
known repo
systemd_container() { # NAME [IMAGE INIT]
    "$PODMAN" run -d --name "$1" --hostname "$1" --network "$NET" "${HOSTS[@]}" --systemd=always --privileged \
        -v "$W:/test:z" "${2:-$IMAGE}" "${3:-/sbin/init}" >/dev/null
    wait_for "$1 is up" 60 "$1" 'systemctl is-system-running | grep -qE "running|degraded"'
}
systemd_container platform
known platform
wait_for "the repository answers" 60 platform 'curl -fsS http://repo:8000/openvibes.gpg -o /dev/null'

# 1. The platform through the installer and Setup.
out=$(in_c platform "$ENV sh /test/install.sh" 2>&1) || { echo "$out"; fail "install.sh (platform)"; }
grep -q "setup --quick" <<<"$out" || { echo "$out"; fail "no next steps without a terminal"; }
# Steps, not dnf's scriptlet output (install walkthrough, 2026-10-08).
grep -q "installing openvibes-admin" <<<"$out" || { echo "$out"; fail "no install step shown"; }
! grep -q '^>>> ' <<<"$out" || { echo "$out"; fail "dnf's scriptlet output reached the user"; }
in_c platform 'command -v gpg >/dev/null' || fail "gnupg2 was not installed"
in_c platform 'rpm -q --quiet openvibes-admin' || fail "openvibes-admin not installed"
in_c platform 'openvibes-admin setup --quick --components ingest,distribution,vulns,rules --hostname platform --san 127.0.0.1' \
    > "$W/setup.out" 2>&1 || { cat "$W/setup.out"; fail "setup --quick"; }
LINE=$(in_c platform 'runuser -u openvibes-admin -- openvibes-admin agent command --platform platform' | head -1)
[[ $LINE == "curl -fsSL https://openvibes-project.github.io/install.sh | sudo sh -s -- --agent "* ]] || fail "agent command: $LINE"
ARGS=${LINE#*sh -s -- }
in_c platform 'runuser -u openvibes-admin -- openvibes-admin rules list' | grep -q '^baseline v[0-9]' ||
    { cat "$W/setup.out"; fail "baseline rules not published by Setup"; }
# The rules package carries the threat-alarm rules (rules v2): Setup
# publishes them and the agent line hands them on.
in_c platform 'runuser -u openvibes-admin -- openvibes-admin rules list' | grep -q '^baseline-alarms v[0-9]' ||
    { cat "$W/setup.out"; fail "baseline alarm rules not published by Setup"; }
grep -q -- " --alarm-rules baseline-alarms," <<<"$LINE" || fail "agent command has no --alarm-rules: $LINE"
ok "platform installed through install.sh and Setup; baseline and alarm rules published; agent command printed"

# 2. An agent through the printed command.
systemd_container agent
# Fedora's stock audit rules switch syscall auditing off (board #112): the
# installer must warn that alarms can't fire, and change nothing.
in_c agent 'mkdir -p /etc/audit && printf -- "-D\n-a task,never\n" > /etc/audit/audit.rules'
out=$(in_c agent "$ENV sh /test/install.sh $ARGS" 2>&1) || { echo "$out"; fail "install.sh --agent"; }
grep -q "enrolled as agent\." <<<"$out" || { echo "$out"; fail "no 'enrolled as'"; }
! grep -q '^>>> ' <<<"$out" || { echo "$out"; fail "dnf's scriptlet output reached the user (agent)"; }
if [[ $ARGS == *--alarm-rules* ]]; then
    # An agent from agent #57 on ships its exec rule as a template and puts
    # it in rules.d only on audit-fallback hosts: it still has alarms.
    ! grep -q "has no threat alarms" <<<"$out" || { echo "$out"; fail "alarms refused for a current agent"; }
    # The warning is for an agent reading kernel audit (its rule in
    # rules.d); on an eBPF host (BTF, like this runner) it does not apply.
    if in_c agent 'test -f /etc/audit/rules.d/openvibes-agent.rules'; then
        grep -q "threat alarms can't fire" <<<"$out" || { echo "$out"; fail "no warning for -a task,never"; }
    else
        ! grep -q "threat alarms can't fire" <<<"$out" || { echo "$out"; fail "a task,never warning on an eBPF host"; }
    fi
    in_c agent 'grep -q "^-a task,never" /etc/audit/audit.rules' || fail "install.sh changed the audit rules"
fi
wait_for "the platform lists the agent as active" 30 platform \
    'runuser -u openvibes-admin -- openvibes-admin agent list | grep -q "  active  "'
ok "agent enrolled through the one-line command"
grep -q -- " --rules baseline," <<<"$LINE" || fail "agent command has no --rules: $LINE"
AGENT_ID=$(in_c platform 'runuser -u openvibes-admin -- openvibes-admin agent list' | awk 'NR == 1 {print $1}')
wait_for "the agent accepted the baseline rule set" 180 platform \
    "runuser -u openvibes-admin -- openvibes-admin agent show $AGENT_ID | grep -q '^rule set baseline version [0-9]'"
ok "the enrolled agent fetched and accepted the baseline rule set"
# Threat alarms (P14): the collector is on, both rule sets are configured,
# and the agent accepted the alarm rules too.
# A P15 agent (its package lists owners.conf, or the root-facts helper that
# replaced it) also gets "services".
in_c agent 'rpm -ql openvibes-agent | grep -qE "/owners.conf$|/openvibes-agent-facts$" || exit 0; grep -q "^collectors = .*\"services\"" /etc/openvibes-agent/agent.toml' ||
    { in_c agent 'cat /etc/openvibes-agent/agent.toml'; fail "a P15 agent did not get the services collector"; }
in_c agent 'grep -q "^collectors = .*\"process_events\"" /etc/openvibes-agent/agent.toml' ||
    { in_c agent 'cat /etc/openvibes-agent/agent.toml'; fail "agent.toml does not turn process_events on"; }
[[ "$(in_c agent 'grep -c "^id = \"baseline\(-alarms\)\?\"$" /etc/openvibes-agent/agent.toml')" == 2 ]] ||
    { in_c agent 'cat /etc/openvibes-agent/agent.toml'; fail "agent.toml does not hold both rule sets"; }
wait_for "the agent accepted the baseline alarm rule set" 180 platform \
    "runuser -u openvibes-admin -- openvibes-admin agent show $AGENT_ID | grep -q '^rule set baseline-alarms version [0-9]'"
ok "the enrolled agent has process_events and accepted the baseline alarm rule set"

# 2a. The same kind of line on the other supported systems, each from its
# own repository (apt, pacman, dnf on EL); gnupg is left out of the Debian
# and Ubuntu images so the installer's own install of it runs.
other_image() { # BASE PREP: BASE with systemd and PREP, our MAC policy, printed as a tag
    local tag=${1##*/}
    tag=ov-install-e2e-${tag//[^a-z0-9]/-}
    printf 'FROM %s\nRUN %s\nRUN mkdir -p /etc/systemd/network && printf "[Match]\\nOriginalName=*\\n[Link]\\nMACAddressPolicy=none\\n" > /etc/systemd/network/99-default.link\n' \
        "$1" "$2" | "$PODMAN" build -q -t "$tag" -f - "$W" >/dev/null || fail "image $1"
    echo "$tag"
}
apt_prep='apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q systemd dbus curl ca-certificates procps && apt-get clean'
for system in debian=docker.io/library/debian:12 ubuntu=docker.io/library/ubuntu:22.04 \
    arch=docker.io/library/archlinux:latest alma=docker.io/library/almalinux:9 \
    fedora45=registry.fedoraproject.org/fedora:45; do
    name=agent-${system%%=*} base=${system#*=}
    case ${system%%=*} in
        debian | ubuntu) prep=$apt_prep ;;
        arch) prep='pacman -Syu --noconfirm --needed procps-ng && pacman-key --init && pacman-key --populate archlinux' ;;
        alma | fedora45) prep='dnf -q -y install systemd procps-ng && dnf clean all' ;;
    esac
    systemd_container "$name" "$(other_image "$base" "$prep")" /usr/lib/systemd/systemd
    line=$(in_c platform 'runuser -u openvibes-admin -- openvibes-admin agent command --platform platform' | head -1)
    out=$(in_c "$name" "$ENV sh /test/install.sh ${line#*sh -s -- }" 2>&1) || { echo "$out"; fail "install.sh --agent on $base"; }
    id=$(sed -n 's/.*enrolled as \(agent\.[0-9a-f-]*\).*/\1/p' <<<"$out")
    [[ -n $id ]] || { echo "$out"; fail "no 'enrolled as' on $base"; }
    # The package lists owners.conf (or the root-facts helper) on every format,
    # so the services collector is on.
    in_c "$name" 'grep -q "^collectors = .*\"services\"" /etc/openvibes-agent/agent.toml' ||
        { in_c "$name" 'cat /etc/openvibes-agent/agent.toml'; fail "$base: no services collector"; }
    wait_for "$base: the agent accepted the baseline rule set" 180 platform \
        "runuser -u openvibes-admin -- openvibes-admin agent show $id | grep -q '^rule set baseline version [0-9]'"
    ok "$base: agent installed from its repository and enrolled"
    "$PODMAN" rm -f "$name" >/dev/null   # one at a time: memory
done

# 2b. Distribution moved (platform #92, board #62): a Repair moves it only
# with --move-agent-ports and says what that means for enrolled agents; the
# new agent line carries the port, and an agent from it gets the rules there.
before=$(in_c platform 'sha256sum /etc/openvibes/setup.toml')
if out=$(in_c platform 'openvibes-admin setup --repair --distribution-port 18502' 2>&1); then
    fail "moving distribution without --move-agent-ports was accepted"
fi
grep -qF -- "add --move-agent-ports" <<<"$out" || { echo "$out"; fail "moving distribution: wrong refusal"; }
[[ "$(in_c platform 'sha256sum /etc/openvibes/setup.toml')" == "$before" ]] || fail "setup.toml changed on a refused move"
ok "moving distribution without --move-agent-ports: refused, setup.toml unchanged"
in_c platform 'openvibes-admin setup --repair --distribution-port 18501 --move-agent-ports' \
    > "$W/repair.out" 2>&1 || { cat "$W/repair.out"; fail "setup --repair --distribution-port"; }
grep -q "agents on other hosts still call 18424" "$W/repair.out" ||
    { cat "$W/repair.out"; fail "no word about agents on other hosts"; }
LINE3=$(in_c platform 'runuser -u openvibes-admin -- openvibes-admin agent command --platform platform' | head -1)
grep -q -- " --distribution-port 18501" <<<"$LINE3" || fail "agent command has no --distribution-port: $LINE3"
systemd_container agent3
out=$(in_c agent3 "$ENV sh /test/install.sh ${LINE3#*sh -s -- }" 2>&1) || { echo "$out"; fail "install.sh --agent (moved distribution)"; }
AGENT3=$(sed -n 's/.*enrolled as \(agent\.[0-9a-f-]*\).*/\1/p' <<<"$out")
[[ -n $AGENT3 ]] || { echo "$out"; fail "no 'enrolled as' (moved distribution)"; }
in_c agent3 'grep -qx "distribution_url = \"https://platform:18501\"" /etc/openvibes-agent/agent.toml' ||
    fail "agent.toml does not name the moved distribution port"
wait_for "the agent accepted the baseline rule set through port 18501" 180 platform \
    "runuser -u openvibes-admin -- openvibes-admin agent show $AGENT3 | grep -q '^rule set baseline version [0-9]'"
ok "distribution moved by Repair; an agent from the new line gets the rules there"

# 2c. The console's short line (platform #747): the platform's address and
# one key, the token and the CA's SHA-256. No rule set is named; the agent
# knows the project's own.
ADDRESS=$("$PODMAN" inspect platform --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')
KEY=$(sed -n 's/.*--token \([^ ]*\).*/\1/p' <<<"$LINE3")$(sed -n 's/.*--ca-sha256 \([^ ]*\).*/\1/p' <<<"$LINE3" |
    tr -d ':\n' | sed 's/../\\x&/g' | xargs -0 printf '%b' | base64 -w0 | tr '+/' '-_' | tr -d =)
systemd_container agent4
out=$(in_c agent4 "$ENV sh /test/install.sh $ADDRESS '$KEY' --distribution-port 18501" 2>&1) || { echo "$out"; fail "install.sh ADDRESS KEY"; }
AGENT4=$(sed -n 's/.*enrolled as \(agent\.[0-9a-f-]*\).*/\1/p' <<<"$out")
[[ -n $AGENT4 ]] || { echo "$out"; fail "no 'enrolled as' (short line)"; }
in_c agent4 "grep -qx 'platform_url = \"https://$ADDRESS\"' /etc/openvibes-agent/agent.toml && ! grep -q rule_sets /etc/openvibes-agent/agent.toml" ||
    { in_c agent4 'cat /etc/openvibes-agent/agent.toml'; fail "short line: agent.toml"; }
for set in baseline baseline-alarms; do
    wait_for "short line: the agent accepted $set" 180 platform \
        "runuser -u openvibes-admin -- openvibes-admin agent show $AGENT4 | grep -q '^rule set $set version [0-9]'"
done
ok "the console's short line enrolls an agent by the platform's IP address"

# 3. Refusals: each exits non-zero and installs no agent.
refused() { # DESC REASON CONTAINER ARGS…: refused for REASON (a fixed string)
    local desc=$1 reason=$2 c=$3 out; shift 3
    if out=$(in_c "$c" "$*" 2>&1); then fail "$desc: accepted"; fi
    # The right refusal, not an earlier one that happens to exit non-zero.
    grep -qF -- "$reason" <<<"$out" || { echo "$out"; fail "$desc: refused, but not for \"$reason\""; }
    if in_c "$c" 'rpm -q --quiet openvibes-agent' 2>/dev/null; then fail "$desc: agent installed"; fi
    ok "$desc: refused"
}
# A server that serves the platform's real root but holds a certificate
# from another CA: the fingerprint matches, the server check must not.
in_c platform 'cat /etc/openvibes/pki/root.crt' > "$W/root1.pem"
"$PODMAN" run -d --name platform2 --hostname platform2 --network "$NET" "${HOSTS[@]}" -v "$W:/test:z" \
    "$IMAGE" bash -c '
        mkdir -p /srv/v1 && cp /test/root1.pem /srv/v1/ca && cd /srv
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
            -subj /CN=platform2 -addext subjectAltName=DNS:platform2 -keyout /k.pem -out /c.pem 2>/dev/null
        exec openssl s_server -quiet -accept 18423 -cert /c.pem -key /k.pem -WWW' >/dev/null
known platform2
systemd_container agent2
TOKEN=$(sed -n 's/.*--token \([^ ]*\).*/\1/p' <<<"$ARGS")
FP=$(sed -n 's/.*--ca-sha256 \([^ ]*\).*/\1/p' <<<"$ARGS")
RULES=$(sed -n 's/.*--rules \([^ ]*\).*/\1/p' <<<"$ARGS")
refused "a wrong package key" "the package key's fingerprint is" agent2 \
    "OPENVIBES_SITE=http://repo:8000 OPENVIBES_KEY_FINGERPRINT=$(printf '0%.0s' {1..40}) sh /test/install.sh $ARGS"
refused "a malformed --rules" "--rules: unexpected characters" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $FP --rules 'baseline,x;y,z'"
refused "a --distribution-port that is not a port" "--distribution-port: 0 is not a port" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $FP --rules $RULES --distribution-port 0"
refused "a --rules set over 128 characters" "--rules: want SET,ISSUER,KEY" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $FP --rules $(printf 's%.0s' {1..129}),i,$(printf 'k%.0s' {1..43})"
refused "--alarm-rules without --rules" "--alarm-rules needs --rules" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $FP --alarm-rules $RULES"
refused "--alarm-rules naming the --rules set" "--alarm-rules: the same rule set as --rules" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $FP --rules $RULES --alarm-rules $RULES"
refused "a malformed --alarm-rules" "--alarm-rules: want SET,ISSUER,KEY" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $FP --rules $RULES --alarm-rules a,b"
refused "a wrong CA fingerprint" "the platform's CA has fingerprint" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform --token $TOKEN --ca-sha256 $(printf '0%.0s' {1..64})"
wait_for "the foreign server answers" 60 agent2 'curl -ksf https://platform2:18423/v1/ca -o /dev/null'
refused "a server whose certificate is not from that CA" "does not hold a certificate from that CA" agent2 \
    "$ENV sh /test/install.sh --agent --platform platform2 --token $TOKEN --ca-sha256 $FP"
# Systems with no agent package, and the platform anywhere but Fedora 44.
for case in "f43 registry.fedoraproject.org/fedora:43 agent" "debian11 docker.io/library/debian:11 agent" \
    "debplatform docker.io/library/debian:12 platform" "f45platform registry.fedoraproject.org/fedora:45 platform"; do
    read -r name image what <<<"$case"
    "$PODMAN" run -d --name "$name" --network "$NET" -v "$W:/test:z" "$image" sleep infinity >/dev/null
    if [[ $what == agent ]]; then
        args=$ARGS want="OpenVIBES agent packages are for Fedora 44 and 45, AlmaLinux and Rocky 9+"
    else
        args="" want="the OpenVIBES platform is for Fedora 44"
    fi
    if in_c "$name" "$ENV sh /test/install.sh $args" >"$W/$name.out" 2>&1; then fail "$image ($what): accepted"; fi
    grep -qF "$want" "$W/$name.out" || { cat "$W/$name.out"; fail "$image ($what): wrong refusal"; }
    ok "$image ($what): refused"
done
before=$(in_c agent 'sha256sum /etc/openvibes-agent/agent.toml')
if out=$(in_c agent "$ENV sh /test/install.sh $ARGS" 2>&1); then fail "a configured agent was overwritten"; fi
grep -qF "an agent is already configured" <<<"$out" || { echo "$out"; fail "a configured agent: wrong refusal"; }
[[ "$(in_c agent 'sha256sum /etc/openvibes-agent/agent.toml')" == "$before" ]] || fail "agent.toml changed"
ok "an already configured agent: refused, agent.toml unchanged"
echo "install-e2e: all checks passed"
