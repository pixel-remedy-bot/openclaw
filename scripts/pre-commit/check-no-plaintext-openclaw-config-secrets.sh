#!/usr/bin/env bash
set -euo pipefail

target="openclaw-config.json"
[[ -f "$target" ]] || exit 0

# Block obvious plaintext API keys in sample/runtime config committed to the repo.
if rg -n '"(MOONSHOT_API_KEY|GOOGLE_API_KEY|OPENAI_API_KEY|ANTHROPIC_API_KEY)"\s*:\s*"sk-[^"]+"' "$target" >/dev/null; then
  echo "ERROR: plaintext API key detected in $target" >&2
  echo "Use env placeholders (e.g. \${MOONSHOT_API_KEY}) and keep real keys in runtime config only." >&2
  exit 1
fi

exit 0
