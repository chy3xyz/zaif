#!/bin/sh
# install.sh - download and install a released zaif binary.
#
#   curl -fsSL https://raw.githubusercontent.com/chy3xyz/zaif/main/install.sh | sh
#
# Detects the host target, resolves the latest release tag (or the tag named
# by --version), downloads the archive and its .sha256 from GitHub, verifies
# the checksum, and installs the zaif binary to ~/.local/bin (or --dir).
# POSIX sh only; no bashisms.

set -eu

repo=chy3xyz/zaif
version=
dry_run=0
print_target=0

usage() {
    cat <<'EOF'
Usage: install.sh [--version TAG] [--dir DIR] [--dry-run] [--print-target]

Download a zaif release and install its binary.

  --version TAG    release tag to install (default: the latest release)
  --dir DIR        where to put the zaif binary (default: ~/.local/bin)
  --dry-run        print the target, URLs and destination; download nothing
  --print-target   print the detected target name and exit
  -h, --help       this text

Without --version the latest tag is resolved by following
https://github.com/chy3xyz/zaif/releases/latest to its /releases/tag/ URL.
--dry-run does not touch the network, so without --version it shows <latest>
for the tag.
EOF
}

die() {
    printf 'install.sh: %s\n' "$*" >&2
    exit 1
}

dir=

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --version)
            [ $# -ge 2 ] || die "--version needs a tag"
            version=$2; shift 2 ;;
        --version=*) version=${1#*=}; shift ;;
        --dir)
            [ $# -ge 2 ] || die "--dir needs a path"
            dir=$2
            [ -n "$dir" ] || die "--dir needs a path"
            shift 2 ;;
        --dir=*)
            dir=${1#*=}
            [ -n "$dir" ] || die "--dir needs a path"
            shift ;;
        --dry-run) dry_run=1; shift ;;
        --print-target) print_target=1; shift ;;
        *) die "unknown argument: $1 (try --help)" ;;
    esac
done

detect_target() {
    os=$(uname -s)
    arch=$(uname -m)
    case "$os/$arch" in
        Darwin/arm64|Darwin/aarch64) printf '%s\n' aarch64-macos ;;
        Darwin/x86_64|Darwin/amd64) printf '%s\n' x86_64-macos ;;
        Linux/x86_64|Linux/amd64) printf '%s\n' x86_64-linux-musl ;;
        Linux/aarch64|Linux/arm64) printf '%s\n' aarch64-linux-musl ;;
        *) die "unsupported platform $os/$arch" ;;
    esac
}

target=$(detect_target)
if [ "$print_target" = 1 ]; then
    printf '%s\n' "$target"
    exit 0
fi

if [ -z "$dir" ]; then
    [ -n "${HOME:-}" ] || die "HOME is not set; pass --dir DIR"
    dir=$HOME/.local/bin
fi

if [ -n "$version" ] && [ "$version" != latest ]; then
    case "$version" in
        v*) ;;
        [0-9]*) version=v$version ;;
        *) die "bad version: $version" ;;
    esac
fi

if [ -z "$version" ] || [ "$version" = latest ]; then
    if [ "$dry_run" = 1 ]; then
        version=
    else
        latest=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$repo/releases/latest") \
            || die "could not resolve the latest release tag"
        version=${latest##*/}
        [ -n "$version" ] || die "could not resolve the latest release tag"
    fi
fi

if [ -n "$version" ]; then
    case "$version" in
        v*) ;;
        *) die "bad version: $version" ;;
    esac
    case "$version" in
        *[!A-Za-z0-9._+-]*) die "bad version: $version" ;;
    esac
    name="zaif-$version-$target"
    asset="$name.tar.gz"
    url="https://github.com/$repo/releases/download/$version/$asset"
else
    name="zaif-<latest>-$target"
    asset="$name.tar.gz"
    url="https://github.com/$repo/releases/download/<latest>/$asset"
fi

if [ "$dry_run" = 1 ]; then
    printf 'dry-run: no download, no write\n'
    printf 'target: %s\n' "$target"
    printf 'version: %s\n' "${version:-<latest>}"
    printf 'asset: %s\n' "$asset"
    printf 'url: %s\n' "$url"
    printf 'sha256-url: %s.sha256\n' "$url"
    printf 'install: %s/zaif\n' "$dir"
    exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar >/dev/null 2>&1 || die "tar is required"

tmp=
cleanup() {
    if [ -n "${tmp:-}" ]; then
        rm -rf "$tmp"
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

tmp=$(mktemp -d "${TMPDIR:-/tmp}/zaif-install.XXXXXX") || die "could not create a temporary directory"
archive="$asset"
base="https://github.com/$repo/releases/download/$version"

printf 'downloading zaif %s for %s\n' "$version" "$target"
curl -fsSL -o "$tmp/$archive" "$base/$archive" || die "download failed: $base/$archive"
curl -fsSL -o "$tmp/$archive.sha256" "$base/$archive.sha256" || die "download failed: $base/$archive.sha256"

expected=$(awk 'NR == 1 { print $1 }' "$tmp/$archive.sha256")
if [ "${#expected}" -ne 64 ]; then
    die "bad checksum file for $archive"
fi
case "$expected" in
    *[!0-9a-fA-F]*) die "bad checksum file for $archive" ;;
esac

if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum "$tmp/$archive" | awk '{ print $1 }')
elif command -v shasum >/dev/null 2>&1; then
    actual=$(shasum -a 256 "$tmp/$archive" | awk '{ print $1 }')
elif command -v openssl >/dev/null 2>&1; then
    actual=$(openssl dgst -sha256 "$tmp/$archive" | awk '{ print $NF }')
else
    die "no sha256 tool found (need sha256sum, shasum or openssl)"
fi
if [ "$actual" != "$expected" ]; then
    die "sha256 mismatch for $archive"
fi
printf 'sha256 ok: %s\n' "$actual"

mkdir "$tmp/unpack"
tar -xzf "$tmp/$archive" -C "$tmp/unpack" || die "could not extract $archive"
binary="$tmp/unpack/$name/zaif"
if [ ! -x "$binary" ]; then
    die "archive does not contain $name/zaif"
fi

mkdir -p "$dir" || die "could not create $dir"
install -m 755 "$binary" "$dir/zaif" || die "could not install $dir/zaif"
printf 'installed zaif %s to %s/zaif\n' "$version" "$dir"

case ":${PATH:-}:" in
    *":$dir:"*) ;;
    *)
        printf "\n%s is not on your PATH. Add it with:\n  export PATH=\"%s:\$PATH\"\n" "$dir" "$dir"
        ;;
esac
