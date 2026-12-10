#!/bin/sh
# Install zedit next to the other user commands. Nothing is built into zaif.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
dest=${PREFIX:-$HOME/.local/bin}
mkdir -p "$dest"
install -m 755 "$here/zedit.py" "$dest/zedit"
echo "installed $dest/zedit"
case ":$PATH:" in
  *":$dest:"*) ;;
  *) echo "note: $dest is not on PATH" ;;
esac
