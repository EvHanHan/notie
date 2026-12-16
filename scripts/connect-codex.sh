#!/bin/zsh
set -euo pipefail
# Register the server bundled with the installed app so moving/deleting a source
# checkout does not break the connection. Quote paths containing spaces safely.
app_path="${1:-/Applications/Notie.app}"
server_path="$app_path/Contents/Resources/codex/server.py"
if [[ ! -f "$server_path" ]]; then
  echo "No Notie Codex server at $server_path. Build/install this version first." >&2
  exit 1
fi
codex_binary="$(command -v codex || true)"
if [[ -z "$codex_binary" ]]; then
  for candidate in "$HOME/.local/bin/codex" /opt/homebrew/bin/codex /usr/local/bin/codex; do
    if [[ -x "$candidate" ]]; then codex_binary="$candidate"; break; fi
  done
fi
if [[ -z "$codex_binary" ]]; then
  echo 'Codex CLI was not found. See Notie Quick Start.txt for manual desktop setup.' >&2
  exit 1
fi
python_binary="$(command -v python3 || true)"
if [[ -z "$python_binary" ]] || ! "$python_binary" -c 'import sys; sys.exit(sys.version_info < (3, 8))'; then
  echo 'Python 3.8 or newer is required for the local drawing connection.' >&2
  exit 1
fi
"$codex_binary" mcp add screen-ink -- "$python_binary" "$server_path"
echo 'Notie drawing connected. Restart the Codex MCP connection to load it.'
