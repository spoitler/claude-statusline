#!/usr/bin/env bash
# Status line Claude Code :
#   1. modèle · dossier · git · durée / lignes de la session · coût
#   2. barre de contexte avec repère d'auto-compaction + estimation des tours restants
#   3. (LiteLLM) dernier message : prefill / decode + historique / TTFT / tokens / cache / alertes
#   4. (LiteLLM) moyennes de la session : vitesses, tokens générés, backends
# Les chiffres LiteLLM viennent des spend logs (/spend/logs?request_id=<id du message>), récupérés
# en arrière-plan une fois par requête : l'affichage reste instantané.
# Réglage : STATUSLINE_COMPACT_AT=<tokens> force le seuil de compaction affiché.

input=$(cat)
IFS=$'\x1f' read -r session transcript model win cwd dur_ms added removed ctx_in cc_cost < <(jq -r '[
    (.session_id // "x"), (.transcript_path // ""), (.model.display_name // .model.id // "?"),
    (.context_window.context_window_size // ""), (.workspace.current_dir // .cwd // ""),
    (.cost.total_duration_ms // ""), (.cost.total_lines_added // ""), (.cost.total_lines_removed // ""),
    (.context_window.current_usage // null | if . then (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0) else "" end),
    (.cost.total_cost_usd // "")
  ] | map(tostring) | join("\u001f")' <<<"$input")
win=${win:-${CLAUDE_CODE_MAX_CONTEXT_TOKENS:-200000}}

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/claude-statusline"
mkdir -p "$cache_dir"
cache="$cache_dir/$session.json"      # stats du dernier message récupéré
hist="$cache_dir/$session.hist"       # vitesses de decode des derniers messages
spent="$cache_dir/$session.reqs"      # une ligne par requête : id spend dur ttft ptok out think host alerts status
pending="$cache_dir/$session.pending" # nb de requêtes de la session pas encore comptées

E=$'\033'
R="$E[0m" B="$E[1m" G="$E[90m" C="$E[36m" M="$E[35m" Y="$E[33m" GR="$E[32m" RD="$E[31m" BL="$E[34m"

# ---------- transcript : dernier message + série du contexte (session principale) ----------
id="" ctx=0 series=""
if [ -f "$transcript" ]; then
  series=$(tail -n 3000 "$transcript" | grep -F '"type":"assistant"' | jq -r 'select(.type=="assistant" and .isSidechain!=true and .message.usage!=null)
      | .message.id + " " + ((.message.usage | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)) | tostring)' 2>/dev/null \
    | awk '$2 > 0 { if ($1 != last) print; last = $1 }')
  read -r id ctx < <(tail -n 1 <<<"$series")
fi
# Pendant le streaming via LiteLLM, l'usage vaut 0 jusqu'à la fin de la réponse : on garde la dernière valeur non nulle.
[ "${ctx_in:-0}" -gt 0 ] 2>/dev/null && ctx=$ctx_in
ctx=${ctx:-0}

# ---------- LiteLLM : récupération en arrière-plan ----------
JQ_TS='def ts: (capture("^(?<s>[^.Z]+)(\\.(?<f>[0-9]+))?") | (.s + "Z" | fromdateiso8601) + ((.f // "0") | ("0." + .) | tonumber));'

getlog() { # $1 = request id -> JSON brut des spend logs LiteLLM
  local hdr="" line
  [ -n "$ANTHROPIC_AUTH_TOKEN" ] && hdr="header = \"Authorization: Bearer $ANTHROPIC_AUTH_TOKEN\""$'\n'
  while IFS= read -r line; do
    [ -n "$line" ] && hdr+="header = \"$line\""$'\n'
  done <<<"$ANTHROPIC_CUSTOM_HEADERS"
  printf '%s' "$hdr" | curl -s -m 5 -K - "${ANTHROPIC_BASE_URL%/}/spend/logs?request_id=$1"
}

record_req() { # $1 = id, $2 = "final" si l'absence est définitive, stdin = JSON brut
  local rec
  rec=$(jq -r --arg id "$1" "$JQ_TS"'
    if type != "array" then "ERR" elif length == 0 then "NONE" else .[0]
    | (.metadata.usage_object // {}) as $u
    | ($u.prompt_tokens_details.cached_tokens // 0) as $cached
    | (.startTime | ts) as $t0 | (.endTime | ts) as $t2 | ((.completionStartTime // .endTime) | ts) as $t1
    | [$id, (.spend // 0), ($t2 - $t0), ($t1 - $t0), ((.prompt_tokens // 0) - $cached), (.completion_tokens // 0),
       ($u.completion_tokens_details.reasoning_tokens // 0),
       ((.api_base // "-") | sub("^[a-z]+://"; "") | sub("/.*"; "")),
       ((.metadata.attempted_retries // 0) + (.metadata.attempted_fallbacks // 0)),
       (.status // "-")]
    | map(tostring) | join(" ") end' 2>/dev/null)
  case "$rec" in
    ""|ERR) return ;;                                     # réseau / auth : on réessaiera
    NONE) [ "$2" = final ] && echo "$1 0" >>"$spent" ;;   # inconnu de LiteLLM (ex. message Opus)
    *) echo "$rec" >>"$spent" ;;
  esac
}

save_stats() { # $1 = id, stdin = JSON brut ; détail du message, échoue si LiteLLM ne l'a pas encore
  jq -c --arg id "$1" "$JQ_TS"'
    (if type == "array" then .[0] else . end) // empty
    | select(.startTime and .endTime)
    | (.metadata.usage_object // {}) as $u
    | ($u.prompt_tokens_details.cached_tokens // 0) as $cached
    | (.startTime | ts) as $t0 | (.endTime | ts) as $t2
    | ((.completionStartTime // .endTime) | ts) as $t1
    | {id: $id,
       ttft: ($t1 - $t0),
       dur: ($t2 - $t0),
       ptok: (.prompt_tokens - $cached),
       cache: (if .prompt_tokens > 0 then 100 * $cached / .prompt_tokens else null end),
       out: .completion_tokens,
       think: ($u.completion_tokens_details.reasoning_tokens // 0),
       retries: (.metadata.attempted_retries // 0),
       fallbacks: (.metadata.attempted_fallbacks // 0),
       status: (.status // ""),
       host: ((.api_base // "") | sub("^[a-z]+://"; "") | sub("/.*"; "")),
       prefill: (if $t1 > $t0 then (.prompt_tokens - $cached) / ($t1 - $t0) else null end),
       decode: (if $t2 > $t1 then .completion_tokens / ($t2 - $t1) else null end)}
  ' 2>/dev/null >"$cache.tmp"
  if [ -s "$cache.tmp" ]; then
    mv "$cache.tmp" "$cache"
    jq -r '.decode // empty' "$cache" >>"$hist"
    tail -n 12 "$hist" >"$hist.tmp" && mv "$hist.tmp" "$hist"
    return 0
  fi
  rm -f "$cache.tmp"
  return 1
}

worker() { # stats du dernier message + rattrapage des requêtes de la session (30 max par passage)
  local lock="$cache_dir/$session.lock" rid cached_id n=0
  local -A bodies
  if ! mkdir "$lock" 2>/dev/null; then
    [ $(( $(date +%s) - $(stat -c %Y "$lock" 2>/dev/null || date +%s) )) -lt 120 ] && return
    rmdir "$lock"; mkdir "$lock" || return
  fi
  trap 'rmdir "$lock" 2>/dev/null' EXIT

  # LiteLLM enregistre avec du retard : on remonte du dernier message vers le plus récent disponible.
  cached_id=$(jq -r '.id // empty' "$cache" 2>/dev/null)
  while IFS= read -r rid; do
    [ -z "$rid" ] && continue
    [ "$rid" = "$cached_id" ] && break
    bodies[$rid]=$(getlog "$rid") || continue
    save_stats "$rid" <<<"${bodies[$rid]}" && break
  done < <(tail -n 5 <<<"$series" | cut -d' ' -f1 | tac)

  touch "$spent"
  local todo recent
  # ids dans l'ordre chronologique (session principale puis sous-agents), moins ceux déjà comptés
  todo=$(cat "$transcript" "${transcript%.jsonl}"/subagents/*.jsonl 2>/dev/null \
    | grep -F '"type":"assistant"' | jq -r 'select(.type=="assistant") | .message.id // empty' 2>/dev/null \
    | awk '!seen[$0]++' | grep -vxF -f <(cut -d' ' -f1 "$spent"; echo '#'))
  recent=$(tail -n 3 <<<"$series" | cut -d' ' -f1)
  while IFS= read -r rid; do
    [ -z "$rid" ] && continue
    [ $n -ge 30 ] && break
    n=$((n + 1))
    local fin=final; grep -qxF "$rid" <<<"$recent" && fin=""
    if [ -n "${bodies[$rid]}" ]; then record_req "$rid" "$fin" <<<"${bodies[$rid]}"
    else getlog "$rid" | record_req "$rid" "$fin"; fi
  done <<<"$todo"
  printf '%s\n' "$todo" | grep -c . | awk -v n="$n" '{ r = $1 - n; print (r > 0 ? r : 0) }' >"$pending.tmp"
  mv "$pending.tmp" "$pending"
}

litellm=""
[ -n "$ANTHROPIC_BASE_URL" ] && [[ "$ANTHROPIC_BASE_URL" != *anthropic.com* ]] && litellm=1

# Lance le worker quand le dernier message a changé ou qu'il reste des requêtes à compter, au plus toutes les 8 s.
if [ -n "$litellm" ] && [ -n "$id" ]; then
  stamp="$cache_dir/$session.try"
  last_seen=$(cat "$cache_dir/$session.lastid" 2>/dev/null)
  if { [ "$id" != "$last_seen" ] || [ "$(cat "$pending" 2>/dev/null || echo 1)" != "0" ] \
       || [ "$id" != "$(jq -r '.id // empty' "$cache" 2>/dev/null)" ]; } \
     && { [ ! -f "$stamp" ] || [ $(( $(date +%s) - $(stat -c %Y "$stamp") )) -ge 8 ]; }; then
    touch "$stamp"
    echo "$id" >"$cache_dir/$session.lastid"
    ( worker & ) >/dev/null 2>&1
  fi
fi

# ---------- helpers d'affichage ----------
k()  { awk -v n="$1" 'BEGIN{ if (n >= 1000000) printf "%.1fM", n/1e6; else if (n >= 1000) printf "%.0fk", n/1000; else printf "%d", n }'; }
f0() { awk -v v="$1" 'BEGIN{ if (v == "" || v < 0) print "—"; else if (v >= 1000) printf "%.1fk", v/1000; else printf "%.0f", v }'; }
f1() { awk -v v="$1" 'BEGIN{ if (v == "" || v < 0) print "—"; else printf "%.1f", v }'; }
hms() { awk -v s="$1" 'BEGIN{ s = int(s); if (s >= 3600) printf "%dh%02d", s/3600, (s%3600)/60;
                                         else if (s >= 60) printf "%dm%02d", s/60, s%60; else printf "%ds", s }'; }

# ---------- ligne 1 : modèle · dossier · git · session · coût ----------
dir=${cwd/#$HOME/\~}
git_part=""
if [ -n "$cwd" ]; then
  gs=$(timeout 1 git -C "$cwd" --no-optional-locks status --porcelain=v2 --branch 2>/dev/null)
  if [ -n "$gs" ]; then
    git_part=$(awk -v G="$G" -v M="$M" -v GR="$GR" -v Y="$Y" -v RD="$RD" -v C="$C" -v R="$R" '
      /^# branch.head/ { head = $3 } /^# branch.oid/ { oid = substr($3, 1, 7) }
      /^# branch.ab/   { ahead = substr($3, 2) + 0; behind = substr($4, 2) + 0 }
      /^[12] / { if (substr($2, 1, 1) != ".") st++; if (substr($2, 2, 1) != ".") mod++ }
      /^u / { cf++ } /^\? / { un++ }
      END {
        if (head == "(detached)") head = oid
        s = G "on " R M head R
        if (ahead)  s = s " " C "↑" ahead R
        if (behind) s = s " " C "↓" behind R
        if (st)  s = s " " GR "●" st R
        if (mod) s = s " " Y "~" mod R
        if (un)  s = s " " G "?" un R
        if (cf)  s = s " " RD "✖" cf R
        if (!st && !mod && !un && !cf) s = s " " GR "✔" R
        print s }' <<<"$gs")
  fi
fi

cost="" cost_mark=""
if [ -n "$litellm" ]; then
  [ -s "$spent" ] && cost=$(sort -u -k1,1 "$spent" | awk '{ s += $2 } END { printf "%.2f", s }')
  [ -n "$cost" ] && [ "$(cat "$pending" 2>/dev/null || echo 1)" != "0" ] && cost_mark="≥"
elif [ -n "$cc_cost" ]; then
  cost=$(awk -v v="$cc_cost" 'BEGIN{ printf "%.2f", v }')
fi

line1="${B}${C}${model}${R} ${G}│${R} ${BL}${dir}${R}"
[ -n "$git_part" ] && line1+=" $git_part"
sess=""
[ -n "$dur_ms" ] && sess="⏱ $(hms $((dur_ms / 1000)))"
[ -n "$added" ] && sess+="${sess:+ ${G}·${R} }${GR}+${added}${R}${G}/${R}${RD}−${removed:-0}${R}"
[ -n "$sess" ] && line1+=" ${G}│${R} ${sess}"
[ -n "$cost" ] && line1+=" ${G}│${R} ${GR}${cost_mark}\$${cost}${R}"

# ---------- ligne 2 : contexte + compaction ----------
if [ -n "$STATUSLINE_COMPACT_AT" ]; then compact_at=$STATUSLINE_COMPACT_AT
elif [ -n "$CLAUDE_AUTOCOMPACT_PCT_OVERRIDE" ]; then compact_at=$((win * CLAUDE_AUTOCOMPACT_PCT_OVERRIDE / 100))
else
  # Fenêtre de compaction si elle est réglée, sinon fenêtre totale ; moins réserve de sortie (20k) + marge (13k).
  acw=$CLAUDE_CODE_AUTO_COMPACT_WINDOW
  { [[ "$acw" =~ ^[0-9]+$ ]] && [ "$acw" -lt "$win" ]; } || acw=$win
  compact_at=$((acw - 33000))
fi

pct=$(awk -v a="$ctx" -v b="$win" 'BEGIN{ printf "%.0f", b ? 100 * a / b : 0 }')
if   [ "$ctx" -ge "$compact_at" ] || [ "$pct" -ge 75 ]; then bc=$RD
elif [ "$pct" -ge 50 ]; then bc=$Y
else bc=$GR; fi

bar=$(awk -v a="$ctx" -v b="$win" -v c="$compact_at" -v w=30 -v BC="$bc" -v G="$G" -v RD="$RD" -v R="$R" 'BEGIN{
  p = b ? a / b : 0; if (p > 1) p = 1
  full = int(p * w + 0.5)   # cases entières : un bloc partiel laisse voir le fond du terminal (coupure sombre)
  mk = (b && c < b) ? int(c / b * w + 0.5) : -1; if (mk >= w) mk = w - 1
  s = ""
  for (i = 0; i < w; i++) {
    if (i == mk)                 s = s RD "┃" R
    else if (i < full)           s = s BC "█" R
    else                         s = s G "░" R
  }
  print s }')

line2="${G}ctx${R} ${bar} ${bc}${B}${pct}%${R} ${G}$(k "$ctx")/$(k "$win")${R}"
# Croissance moyenne du contexte par tour sur les 15 derniers (en repartant après une compaction).
growth=$(tail -n 15 <<<"$series" | awk '{ v[NR] = $2 } END {
  st = 1; for (i = 2; i <= NR; i++) if (v[i] < v[i-1] * 0.7) st = i
  n = NR - st; if (n >= 2 && v[NR] > v[st]) printf "%.0f", (v[NR] - v[st]) / n }')
left=$((compact_at - ctx))
if [ "$left" -le 0 ]; then
  line2+=" ${G}│${R} ${RD}${B}compaction imminente${R}"
else
  line2+=" ${G}│${R} ${G}compaction à${R} $(k "$compact_at")"
  [ -n "$growth" ] && [ "$growth" -gt 0 ] && {
    turns=$((left / growth))
    tc=$G; [ "$turns" -le 10 ] && tc=$Y; [ "$turns" -le 3 ] && tc=$RD
    line2+=" ${tc}≈ ${turns} tours${R} ${G}(+$(k "$growth")/tour)${R}"
  }
fi

# ---------- ligne 3 : dernier message (LiteLLM) ----------
line3="" line4=""
if [ -n "$litellm" ] && [ -f "$cache" ]; then
  IFS=$'\x1f' read -r sid pf dc tt du pt ca out th rt fb status host < <(jq -r '[.id, (.prefill // -1), (.decode // -1), (.ttft // -1),
      (.dur // -1), (.ptok // -1), (.cache // -1), (.out // -1), (.think // 0), (.retries // 0), (.fallbacks // 0),
      (.status // ""), (.host // "")] | map(tostring) | join("\u001f")' "$cache" 2>/dev/null)
  spark=$(awk 'BEGIN{ split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", c, " ") }
    { v[NR] = $1; if (NR == 1 || $1 > mx) mx = $1; if (NR == 1 || $1 < mn) mn = $1 }
    END{ if (NR < 2) exit; for (i = 1; i <= NR; i++) {
           j = (mx > mn) ? int((v[i] - mn) / (mx - mn) * 7) + 1 : 4; printf "%s", c[j] } }' "$hist" 2>/dev/null)

  line3="${M}⚡ prefill ${B}$(f0 "$pf")${R}${M} t/s${R} ${G}($(f0 "$pt") tok)${R}"
  line3+=" ${G}·${R} ${Y}decode ${B}$(f0 "$dc")${R}${Y} t/s${R}"
  [ -n "$spark" ] && line3+=" ${Y}${spark}${R}"
  line3+=" ${G}·${R} ${C}TTFT $(f1 "$tt")s${R}"
  outs="$(f0 "$out") tok"; [ "$th" != "0" ] && outs+=" dont $(f0 "$th") think"
  line3+=" ${G}·${R} ${outs} en $(f1 "$du")s"
  [ "$ca" != "-1" ] && line3+=" ${G}·${R} ${GR}cache $(awk -v v="$ca" 'BEGIN{printf "%.0f", v}')%${R}"
  [ "${rt:-0}" != "0" ] && line3+=" ${Y}⚠ ${rt} retry${R}"
  [ "${fb:-0}" != "0" ] && line3+=" ${RD}⚠ fallback${R}"
  [ -n "$status" ] && [ "$status" != "success" ] && line3+=" ${RD}⚠ ${status}${R}"
  [ "$sid" != "$id" ] && line3+=" ${G}(msg précédent)${R}"

  # ---------- ligne 4 : moyennes de la session ----------
  if [ -s "$spent" ]; then
    line4=$(sort -u -k1,1 "$spent" | awk -v wall="${dur_ms:-0}" -v last_host="$host" \
        -v G="$G" -v M="$M" -v Y="$Y" -v C="$C" -v RD="$RD" -v B="$B" -v R="$R" '
      function kk(n) { return n >= 1e6 ? sprintf("%.1fM", n/1e6) : n >= 1000 ? sprintf("%.0fk", n/1000) : sprintf("%d", n) }
      function sp(v) { return v >= 1000 ? sprintf("%.1fk", v/1000) : sprintf("%.0f", v) }
      function hm(s) { s = int(s); return s >= 3600 ? sprintf("%dh%02d", s/3600, (s%3600)/60) : s >= 60 ? sprintf("%dm%02d", s/60, s%60) : sprintf("%ds", s) }
      NF >= 7 { n++; gpu += $3; if ($4 > 0) { tt += $4; pt += $5 } out += $6; th += $7
                if ($3 > $4) { dt += $3 - $4; dout += $6 }
                if ($8 != "-" && $8 != "") hosts[$8] = 1; if ($9 > 0) alerts += $9 }
      END {
        if (!n) exit
        s = G "Σ session" R " " M "prefill ~" sp(tt ? pt / tt : 0) " t/s" R
        s = s " " G "·" R " " Y "decode ~" sp(dt ? dout / dt : 0) " t/s" R
        s = s " " G "·" R " " kk(out) " tok" (th ? " dont " kk(th) " think" : "")
        nh = 0; for (h in hosts) nh++
        if (nh > 1) s = s " " G "·" R " " nh " backends" (last_host ? " (dernier : " last_host ")" : "")
        if (alerts) s = s " " G "·" R " " Y alerts " retry/fallback" R
        print s }')
  fi
fi

printf '%s\n' "$line1" "$line2"
[ -n "$line3" ] && printf '%s\n' "$line3"
[ -n "$line4" ] && printf '%s\n' "$line4"
exit 0
