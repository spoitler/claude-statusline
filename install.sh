#!/usr/bin/env bash
# Installe la status line dans Claude Code. Relançable sans risque : sert aussi à mettre à jour.
set -euo pipefail

src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/statusline.sh"
dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
script="$dir/statusline.sh"
settings="$dir/settings.json"
stamp=$(date +%Y%m%d-%H%M%S)

missing=""
for c in jq curl git awk; do command -v "$c" >/dev/null || missing+=" $c"; done
[ -z "$missing" ] || { echo "Commandes manquantes :$missing (ex. sudo apt install$missing)" >&2; exit 1; }

mkdir -p "$dir"
created=""
[ -s "$settings" ] || { echo '{}' >"$settings"; created=1; }
# Vérifié avant toute écriture : un settings.json invalide n'est jamais écrasé.
jq -e 'type == "object"' "$settings" >/dev/null 2>&1 || { echo "$settings n'est pas un JSON valide, rien n'a été modifié." >&2; exit 1; }

if [ -f "$script" ] && ! cmp -s "$src" "$script"; then
  cp -p "$script" "$script.bak-$stamp"
  echo "Ancien script sauvegardé : $script.bak-$stamp"
fi
install -m 755 "$src" "$script"

if [ "$dir" = "$HOME/.claude" ]; then cmd="~/.claude/statusline.sh"; else cmd=$(printf '%q' "$script"); fi
new=$(jq --arg cmd "$cmd" '.statusLine = {type: "command", command: $cmd, padding: 0, refreshInterval: 5}' "$settings")
if [ "$(jq -S . <<<"$new")" != "$(jq -S . "$settings")" ]; then
  if [ -z "$created" ]; then
    cp -p "$settings" "$settings.bak-$stamp"
    echo "Anciens réglages sauvegardés : $settings.bak-$stamp"
  fi
  printf '%s\n' "$new" >"$settings"
fi

echo "Status line installée. Relance Claude Code si elle n'apparaît pas."
