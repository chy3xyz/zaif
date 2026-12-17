#!/bin/sh
# Build and package one ReleaseSafe zaif archive: the same archive that
# .github/workflows/release.yml attaches to a tagged GitHub release.
#
# The archive is OUT/zaif-<VERSION>-<TARGET>.tar.gz; its top-level directory
# has the same name as the archive without .tar.gz and holds the zaif binary,
# README.md, LICENSE and THIRD_PARTY_NOTICES.md. A .sha256 file next to the
# archive names it for `shasum -a 256 -c` / `sha256sum -c`.

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

usage() {
    cat <<'EOF'
Usage: tools/release.sh [--target TARGET] [--version VERSION] [--out DIR] [--zig ZIG]

Build a ReleaseSafe zaif binary and package it as
OUT/zaif-<VERSION>-<TARGET>.tar.gz with a .sha256 file next to it. The archive
has a single top-level directory holding zaif, README.md, LICENSE and
THIRD_PARTY_NOTICES.md.

  --target TARGET    Zig target triple (default: this host)
  --version VERSION  release tag such as v1.0.0 (default: git describe)
  --out DIR          output directory (default: <repo>/dist)
  --zig ZIG          zig executable (default: $ZIG, then zig)
EOF
}

target=${TARGET:-}
version=${VERSION:-}
out=${OUT:-}
zig=${ZIG:-zig}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --target) [ $# -ge 2 ] || { echo "release.sh: --target needs a value" >&2; exit 2; }; target=$2; shift 2 ;;
        --target=*) target=${1#*=}; shift ;;
        --version) [ $# -ge 2 ] || { echo "release.sh: --version needs a value" >&2; exit 2; }; version=$2; shift 2 ;;
        --version=*) version=${1#*=}; shift ;;
        --out) [ $# -ge 2 ] || { echo "release.sh: --out needs a value" >&2; exit 2; }; out=$2; shift 2 ;;
        --out=*) out=${1#*=}; shift ;;
        --zig) [ $# -ge 2 ] || { echo "release.sh: --zig needs a value" >&2; exit 2; }; zig=$2; shift 2 ;;
        --zig=*) zig=${1#*=}; shift ;;
        *) echo "release.sh: unknown argument: $1 (try --help)" >&2; exit 2 ;;
    esac
done

if [ -z "$target" ]; then
    case "$(uname -s)/$(uname -m)" in
        Darwin/arm64) target=aarch64-macos ;;
        Darwin/x86_64) target=x86_64-macos ;;
        Linux/x86_64) target=x86_64-linux-musl ;;
        Linux/aarch64|Linux/arm64) target=aarch64-linux-musl ;;
        *)
            echo "release.sh: unknown host $(uname -s)/$(uname -m); pass --target" >&2
            exit 2
            ;;
    esac
fi

if [ -z "$version" ]; then
    version=$(git -C "$root" describe --tags --always --dirty 2>/dev/null || true)
    if [ -z "$version" ]; then
        echo "release.sh: pass --version (no git history to describe)" >&2
        exit 2
    fi
fi

case "$target" in
    ""|*[!A-Za-z0-9._-]*) echo "release.sh: bad target: $target" >&2; exit 2 ;;
esac
case "$version" in
    ""|*[!A-Za-z0-9._+-]*) echo "release.sh: bad version: $version" >&2; exit 2 ;;
esac

for doc in README.md LICENSE THIRD_PARTY_NOTICES.md; do
    if [ ! -f "$root/$doc" ]; then
        echo "release.sh: missing $root/$doc" >&2
        exit 1
    fi
done

if [ -z "$out" ]; then
    out="$root/dist"
fi
mkdir -p "$out"
out=$(CDPATH= cd -- "$out" && pwd)

name="zaif-${version}-${target}"
stage=$(mktemp -d "${TMPDIR:-/tmp}/zaif-release.XXXXXX")
trap 'rm -rf "$stage"' EXIT HUP INT TERM

echo "== zig build -Doptimize=ReleaseSafe -Dtarget=$target -Dversion=${version#v}"
"$zig" build -Doptimize=ReleaseSafe -Dtarget="$target" -Dversion="${version#v}" --prefix "$stage/prefix"

if [ ! -x "$stage/prefix/bin/zaif" ]; then
    echo "release.sh: zig build did not install bin/zaif" >&2
    exit 1
fi

mkdir "$stage/$name"
cp "$stage/prefix/bin/zaif" "$stage/$name/zaif"
cp "$root/README.md" "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.md" "$stage/$name/"
chmod 755 "$stage/$name" "$stage/$name/zaif"
chmod 644 "$stage/$name/README.md" "$stage/$name/LICENSE" "$stage/$name/THIRD_PARTY_NOTICES.md"

archive="$out/$name.tar.gz"
COPYFILE_DISABLE=1 tar -C "$stage" -czf "$archive" "$name"

if command -v sha256sum >/dev/null 2>&1; then
    hash=$(sha256sum "$archive" | awk '{print $1}')
elif command -v shasum >/dev/null 2>&1; then
    hash=$(shasum -a 256 "$archive" | awk '{print $1}')
elif command -v openssl >/dev/null 2>&1; then
    hash=$(openssl dgst -sha256 "$archive" | awk '{print $NF}')
else
    echo "release.sh: no sha256 tool found (need sha256sum, shasum or openssl)" >&2
    exit 1
fi

printf '%s  %s\n' "$hash" "$name.tar.gz" > "$archive.sha256"
echo "wrote $archive"
echo "wrote $archive.sha256"
printf '%s  %s\n' "$hash" "$name.tar.gz"
