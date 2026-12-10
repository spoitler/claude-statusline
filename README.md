# claude-statusline

Status line pour Claude Code :

1. modèle · dossier · git · durée et lignes de la session · coût
2. barre de contexte, avec un repère rouge à l'endroit de la compaction
3. (LiteLLM) dernier message : prefill, decode, TTFT, tokens, cache
4. (LiteLLM) moyennes de la session

## Installer ou mettre à jour

```bash
git clone <url-du-depot> claude-statusline   # ou git pull
cd claude-statusline
./install.sh
```

L'installeur copie `statusline.sh` dans `~/.claude` et ajoute le bloc `statusLine` à `~/.claude/settings.json`, sans toucher aux autres réglages. Ce qu'il remplace est sauvegardé en `.bak-<date>`.

Prérequis : Linux, `jq`, `curl`, `git`.

## Bon à savoir

- Les lignes 3 et 4 ne s'affichent que si Claude Code passe par LiteLLM (`ANTHROPIC_BASE_URL`). L'adresse et le token viennent de l'environnement de la session, rien n'est stocké ici.
- Le repère de compaction est à `CLAUDE_CODE_AUTO_COMPACT_WINDOW` − 33k, ou à la taille de la fenêtre − 33k si la variable n'est pas réglée. `STATUSLINE_COMPACT_AT=<tokens>` le force.
