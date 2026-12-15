#!/usr/bin/env bash
# Build a single architecture-independent package for both Ubuntu suites.
set -euo pipefail
umask 022
export LC_ALL=C
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

version=$(< VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'VERSION must contain MAJOR.MINOR.PATCH' >&2; exit 1; }
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-$(git log -1 --format=%ct 2>/dev/null || echo 0)}
[[ $SOURCE_DATE_EPOCH =~ ^[0-9]+$ ]] || { echo 'Invalid SOURCE_DATE_EPOCH' >&2; exit 1; }

mkdir -p dist
work=$(mktemp -d dist/.build-XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
root=$work/root
make --no-print-directory install "DESTDIR=$root"
install -dm0755 "$root/DEBIAN"
{
    printf 'Version: %s\n' "$version"
    printf 'Installed-Size: %s\n' "$(find "$root/usr" -printf '%y %s\n' | awk '{n += ($1 == "d" ? 1 : int(($2 + 1023) / 1024))} END {print n}')"
    cat packaging/debian/control
} > "$root/DEBIAN/control"
(cd "$root" && find usr -type f -print0 | sort -z | xargs -0 md5sum) > "$root/DEBIAN/md5sums"
find "$root" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
dpkg-deb -Zxz -z6 --threads-max=1 --root-owner-group --build "$root" "$work/package.deb"
target="dist/octoapate_${version}_all.deb"
mv -f -- "$work/package.deb" "$target"
(cd dist && sha256sum "${target##*/}" > SHA256SUMS)
printf '%s\n' "$target"
