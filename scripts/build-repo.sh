#!/usr/bin/env bash
# Builds the site in SITE from the released packages already collected
# (scripts/collect.sh): RPMs in SITE/rpm/fedora/44/x86_64, .debs in
# SITE/deb, Arch packages in SITE/arch/x86_64 (the agent RPMs are copied to
# SITE/rpm/fedora/45/x86_64), the Windows agent's MSIs in SITE/windows (only
# the newest is kept, and install.ps1 pins it), each .deb, Arch package and MSI
# with its detached .sig. Every package must be signed by PUBKEY (RPMs inside,
# the others by their .sig); each repository's metadata is
# indexed and signed (dnf repomd.xml.asc, apt InRelease, pacman
# openvibes.db.sig), and the installer, key, repository file and pages are
# added. Run from this
# repository's root. Env: RPM_SIGNING_KEY, RPM_SIGNING_PASSPHRASE.
# Any failure stops the build, so the live site keeps its previous state.
set -euo pipefail
[[ $# == 2 ]] || { echo "usage: $0 SITE PUBKEY" >&2; exit 2; }
site=$1 pubkey=$2
repo=$site/rpm/fedora/44/x86_64
repo45=$site/rpm/fedora/45/x86_64
here=$(cd "$(dirname "$0")" && pwd)
if grep -q '^KEY_FINGERPRINT=unset$' install.sh; then
    echo "build-repo: install.sh has no package key fingerprint" >&2; exit 1
fi
mkdir -p "$repo"
shopt -s nullglob; rpms=("$repo"/*.rpm); shopt -u nullglob
# The assistant's model (openvibes-llm-model-part*, gigabytes) comes from its
# publisher, not from here (decisions.md 2026-10-09). The empty
# openvibes-llm-model that keeps an upgraded host's model file stays.
for f in "${rpms[@]}"; do
    case ${f##*/} in
        *-llm-model-part*) echo "build-repo: $f: model packages are not published here (the model comes from its publisher)" >&2; exit 1 ;;
    esac
done
if ((${#rpms[@]})); then
    bash "$here/sign-rpms.sh" --check-only "$repo" "$pubkey"
fi
# Fedora 45 gets the agent (the same RPM), not the platform. Copies, not
# symlinks: Pages may not keep those.
mkdir -p "$repo45"
for f in "${rpms[@]}"; do
    case ${f##*/} in openvibes-agent-[0-9]*) cp "$f" "$repo45/" ;; esac
done
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export GNUPGHOME=$T/gnupg; mkdir -m 0700 "$GNUPGHOME"
printf '%s' "$RPM_SIGNING_KEY" | gpg --batch --quiet --import
printf '%s' "$RPM_SIGNING_PASSPHRASE" > "$T/pass"; chmod 0600 "$T/pass"
for r in "$repo" "$repo45"; do
    createrepo_c --quiet "$r"
    gpg --batch --yes --pinentry-mode loopback --passphrase-file "$T/pass" \
        --detach-sign --armor --output "$r/repodata/repomd.xml.asc" "$r/repodata/repomd.xml"
done
# signed_by_key FILE: FILE.sig is one detached signature over FILE (class 00,
# a binary document) by PUBKEY's primary key. A plain gpg --verify would also
# accept other signature forms; the status lines leave no doubt.
mkdir -m 0700 "$T/verify"
GNUPGHOME=$T/verify gpg --batch --quiet --import "$pubkey"
key=$(GNUPGHOME=$T/verify gpg --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
signed_by_key() {
    local status
    [[ -f $1.sig ]] || return 1
    status=$(GNUPGHOME=$T/verify gpg --batch --status-fd 1 --verify "$1.sig" "$1" 2>/dev/null) || return 1
    [[ $(grep -c '^\[GNUPG:\] NEWSIG' <<<"$status") == 1 ]] || return 1
    awk -v key="$key" '$2 == "VALIDSIG" && $11 == "00" && $NF == key { ok = 1 } END { exit !ok }' <<<"$status"
}
# apt: a flat repository ("deb URL ./"), its Release hashing the index and
# clear-signed as InRelease. A .deb has no signature inside: its .sig is
# checked here, and InRelease carries the trust to apt.
deb=$site/deb
if compgen -G "$deb/*.deb" >/dev/null; then
    for p in "$deb"/*.deb; do
        signed_by_key "$p" || { echo "build-repo: $p is not signed with the OpenVIBES key" >&2; exit 1; }
    done
    (cd "$deb" && dpkg-scanpackages --multiversion . /dev/null > Packages 2>/dev/null && gzip -9kf Packages)
    {
        echo "Origin: OpenVIBES"
        echo "Label: OpenVIBES"
        echo "Architectures: amd64"
        echo "Date: $(LC_ALL=C date -Ru)"
        # A stale signed index can't be replayed past this; publish.yml rebuilds weekly.
        echo "Valid-Until: $(LC_ALL=C date -Ru -d '+30 days')"
        echo "SHA256:"
        for f in Packages Packages.gz; do
            printf ' %s %s %s\n' "$(sha256sum "$deb/$f" | cut -d' ' -f1)" "$(stat -c %s "$deb/$f")" "$f"
        done
    } > "$deb/Release"
    gpg --batch --yes --pinentry-mode loopback --passphrase-file "$T/pass" \
        --clearsign --output "$deb/InRelease" "$deb/Release"
fi
# pacman: every package signed by PUBKEY, then the database built, made
# plain files (Pages may not keep symlinks) and signed.
arch=$site/arch/x86_64
if compgen -G "$arch/*.pkg.tar.zst" >/dev/null; then
    for p in "$arch"/*.pkg.tar.zst; do
        signed_by_key "$p" || { echo "build-repo: $p is not signed with the OpenVIBES key" >&2; exit 1; }
    done
    # -p: never replace an entry with an older version. The glob is in string
    # order (0.2.10 before 0.2.9), and repo-add otherwise keeps the last one.
    (cd "$arch" && rm -f openvibes.db* openvibes.files* && repo-add -q -p openvibes.db.tar.gz ./*.pkg.tar.zst)
    for f in openvibes.db openvibes.files; do cp --remove-destination "$arch/$f.tar.gz" "$arch/$f"; done
    gpg --batch --yes --pinentry-mode loopback --passphrase-file "$T/pass" \
        --detach-sign --output "$arch/openvibes.db.sig" "$arch/openvibes.db"
fi
cp install.sh install.ps1 "$pubkey" openvibes.repo index.html packages.html site.css "$site/"
cp -r assets "$site/"
# Windows can't check our signature, so it is checked here and install.ps1
# carries the SHA-256 of the MSI it may install.
win=$site/windows
if compgen -G "$win/*.msi" >/dev/null; then
    msi=$(cd "$win" && printf '%s\n' *.msi | sort -V | tail -1)
    [[ $msi =~ ^openvibes-agent-[0-9]+(\.[0-9]+)+-x64\.msi$ ]] || { echo "build-repo: odd MSI name: $msi" >&2; exit 1; }
    signed_by_key "$win/$msi" || { echo "build-repo: $win/$msi is not signed with the OpenVIBES key" >&2; exit 1; }
    # The signature does not cover the file's name: an old MSI under a newer
    # one would be a downgrade. The version inside must be the name's.
    inside=$(msiinfo export "$win/$msi" Property | tr -d '\r' | awk -F'\t' '$1 == "ProductName" { n = $2 } $1 == "ProductVersion" { v = $2 } END { print n, v }')
    [[ "$msi" == "openvibes-agent-${inside#OpenVIBES Agent }-x64.msi" && $inside == "OpenVIBES Agent "* ]] ||
        { echo "build-repo: $msi says inside it is: $inside" >&2; exit 1; }
    find "$win" -type f ! -name "$msi" ! -name "$msi.sig" -delete
    sha=$(sha256sum "$win/$msi" | cut -d' ' -f1)
    sed -i "s/^\$msiName = 'unset'/\$msiName = '$msi'/; s/^\$msiSha256 = 'unset'/\$msiSha256 = '$sha'/" "$site/install.ps1"
    [[ $(grep -cxF -e "\$msiName = '$msi'" -e "\$msiSha256 = '$sha'" "$site/install.ps1") == 2 ]] ||
        { echo "build-repo: could not pin the MSI in install.ps1" >&2; exit 1; }
fi
[[ $pubkey == openvibes.gpg ]] || cp "$pubkey" "$site/openvibes.gpg"
echo "build-repo: ${#rpms[@]} packages in $repo"
