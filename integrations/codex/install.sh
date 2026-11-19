#!/bin/bash
# Install only the skill. Never edit MCP credentials, user AGENTS.md or Codex config.
set -euo pipefail
source_root="$(cd "$(dirname "$0")" && pwd)/skills/snapin-screenshot"
skill_root="${CODEX_HOME:-$HOME/.codex}/skills"
if [[ $# -gt 0 ]]; then
  if [[ $# -ne 2 || "$1" != "--skills-dir" || "$2" != /* ]]; then
    echo "Usage: bash install.sh [--skills-dir /absolute/skills/path]" >&2
    exit 2
  fi
  skill_root="$2"
fi
target="$skill_root/snapin-screenshot"
if [[ -L "$target" ]]; then
  echo "Refusing to replace an existing symlink: $target" >&2
  exit 1
fi
if [[ -e "$target" ]]; then
  if diff -qr "$source_root" "$target" >/dev/null; then
    echo "Already installed: $target"
    exit 0
  fi
  echo "Existing skill differs; preserved without changes: $target" >&2
  exit 1
fi
mkdir -p "$skill_root"
cp -R "$source_root" "$target"
echo "Installed: $target"
echo "Automatic invocation enabled. If absent in Codex, restart Codex."
echo "Snapin MCP and screen permission must already be enabled; no settings were changed."
