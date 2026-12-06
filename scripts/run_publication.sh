#!/usr/bin/env bash
# Point d'entrée déclenché par launchd (voir automation/*.plist).
#
# 1. Détermine si une publication est due cette semaine (dimanche courant ou
#    dimanche manqué non traité — rattrapage si le Mac était éteint/endormi).
# 2. Invoque Claude Code en mode non-interactif pour exécuter le pipeline
#    documenté dans automation/PIPELINE.md, avec un nombre limité de
#    tentatives en cas d'échec.
# 3. Notifie l'auteur par email (scripts/notify_author.py, photo en pièce
#    jointe) une fois la preview prête — ou en cas d'échec après épuisement
#    des tentatives.
#
# N'effectue jamais de mise en ligne : le pipeline s'arrête à la preview.

set -uo pipefail

PROJECT_DIR="/Users/fabien_1/Documents/Projets Claude code/Blog photo"
SCRIPTS_DIR="$PROJECT_DIR/scripts"
STATE_DIR="$PROJECT_DIR/automation/state"
LOG_DIR="$PROJECT_DIR/automation/logs"
LAST_RUN_FILE="$STATE_DIR/last_run.txt"
THEMES_FILE="$PROJECT_DIR/themes.md"
CLAUDE_BIN="${CLAUDE_BIN:-/Users/fabien_1/.local/bin/claude}"
CLAUDE_VERSIONS_DIR="/Users/fabien_1/.local/share/claude/versions"
tried_bins=" $(readlink -f "$CLAUDE_BIN") "
PYTHON_BIN="${PYTHON_BIN:-/Library/Frameworks/Python.framework/Versions/3.14/bin/python3}"
MAX_ATTEMPTS=3
RETRY_DELAY_SECONDS=60

mkdir -p "$STATE_DIR" "$LOG_DIR"
RUN_LOG="$LOG_DIR/run_publication.log"

log() {
	printf '%s — %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$1" >>"$RUN_LOG"
}

next_claude_bin() {
	# Une mise à jour automatique de claude peut produire une version que macOS
	# empêche de lire le dossier du projet (EPERM, vu avec 2.1.333) : on bascule
	# sur la version installée la plus récente qui n'a pas encore été essayée.
	local f
	for f in $(ls -1t "$CLAUDE_VERSIONS_DIR" 2>/dev/null); do
		f="$CLAUDE_VERSIONS_DIR/$f"
		[[ "$tried_bins" == *" $f "* ]] && continue
		tried_bins+="$f "
		CLAUDE_BIN="$f"
		return 0
	done
	return 1
}

notify() {
	# Best-effort : une notification qui échoue ne doit pas faire planter le script.
	# Usage : notify "<sujet>" "<corps>" ["<chemin_image>"]
	"$PYTHON_BIN" "$SCRIPTS_DIR/notify_author.py" "$1" "$2" "${3:-}" >>"$RUN_LOG" 2>&1 || log "échec de l'envoi email (sujet : $1)"
}

# --- 1. Une publication est-elle due ? ---------------------------------

today_dow=$(date +%u) # 1=lundi ... 7=dimanche
if [[ "$today_dow" == "7" ]]; then
	last_sunday=$(date +%Y-%m-%d)
else
	last_sunday=$(date -v-"${today_dow}"d +%Y-%m-%d)
fi

last_recorded=""
[[ -f "$LAST_RUN_FILE" ]] && last_recorded=$(cat "$LAST_RUN_FILE")

if [[ "$last_recorded" == "$last_sunday" ]]; then
	log "rien à faire : publication déjà réalisée pour la semaine du $last_sunday"
	exit 0
fi

log "publication due pour la semaine du $last_sunday (dernière connue : ${last_recorded:-aucune}) — démarrage"

# --- 2. themes.md a-t-il encore un thème ? ------------------------------

if ! grep -qE '^- ' "$THEMES_FILE"; then
	log "themes.md est vide, aucun thème disponible"
	notify "Prisme : plus de thème disponible" "themes.md est vide, impossible de générer une publication. Ajoute des thèmes pour la suite."
	exit 0
fi

# --- 3. Invocation de Claude Code, avec tentatives -----------------------

PROMPT="Exécute la procédure de publication hebdomadaire décrite dans automation/PIPELINE.md (le thème à traiter est la première ligne de themes.md). Termine ta réponse par une ligne exactement au format 'PREVIEW_DIR: publications/<dossier>' comme demandé à l'étape 8 de PIPELINE.md."

attempt=1
success=0
preview_dir=""

while [[ $attempt -le $MAX_ATTEMPTS ]]; do
	log "tentative $attempt/$MAX_ATTEMPTS"
	ts=$(date +%Y%m%dT%H%M%S)
	out_file="$LOG_DIR/claude_${ts}_attempt${attempt}.json"
	err_file="$LOG_DIR/claude_${ts}_attempt${attempt}.err"

	(
		cd "$PROJECT_DIR" &&
			"$CLAUDE_BIN" -p "$PROMPT" \
				--permission-mode acceptEdits \
				--add-dir "/Users/fabien_1/Documents/Projets Claude code/ShowMe-5WH" \
				--allowedTools "Bash" "WebSearch" \
				--output-format json \
				>"$out_file" 2>"$err_file"
	)
	exit_code=$?

	if [[ $exit_code -eq 0 ]] && jq -e '.is_error == false' "$out_file" >/dev/null 2>&1; then
		# Une réponse sans erreur technique ne veut pas dire qu'une publication a
		# été produite (ex. Claude s'arrête sur une question bloquante en
		# headless, personne ne peut répondre) : on ne considère la tentative
		# réussie que si le marqueur PREVIEW_DIR pointe vers un dossier réel.
		result_text=$(jq -r '.result // ""' "$out_file")
		candidate_dir=$(printf '%s\n' "$result_text" | grep -oE 'PREVIEW_DIR: *[^[:space:]]+' | tail -1 | sed -E 's/^PREVIEW_DIR: *//')

		if [[ -n "$candidate_dir" && -d "$PROJECT_DIR/$candidate_dir" ]]; then
			preview_dir="$candidate_dir"
			success=1
			break
		fi

		log "tentative $attempt terminée sans erreur mais sans dossier de preview détecté (voir $out_file)"
	else
		if grep -q "Can't read the current directory" "$err_file" 2>/dev/null && next_claude_bin; then
			log "claude refusé par macOS sur le dossier du projet (EPERM) — bascule sur $CLAUDE_BIN, sans compter une tentative"
			notify "Prisme : claude basculé sur une ancienne version" "La version de claude utilisée par défaut ne peut pas lire le dossier du projet (EPERM). Le run continue avec $CLAUDE_BIN. À corriger : voir etat.md."
			continue
		fi
		log "tentative $attempt échouée (code sortie $exit_code — voir $err_file)"
	fi

	attempt=$((attempt + 1))
	[[ $attempt -le $MAX_ATTEMPTS ]] && sleep "$RETRY_DELAY_SECONDS"
done

if [[ $success -ne 1 ]]; then
	log "échec définitif après $MAX_ATTEMPTS tentatives"
	notify "Prisme : échec de la génération" "Échec de la génération automatique après $MAX_ATTEMPTS tentatives (erreur technique ou aucune preview produite). Vérifie automation/logs/ sur le Mac mini."
	exit 1
fi

echo "$last_sunday" >"$LAST_RUN_FILE"

# --- 4. Notification email de la preview ---------------------------------

theme_title=$(basename "$preview_dir" | sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2}-//')
first_image=$(find "$PROJECT_DIR/$preview_dir" -name "photo.png" | sort | head -1)

# Plus grand UID de INBOX AVANT l'envoi de la preview : sert de repère à
# scripts/check_validation.py pour détecter une nouvelle réponse.
baseline_uid=$("$PYTHON_BIN" "$SCRIPTS_DIR/gmail_latest_uid.py" 2>>"$RUN_LOG")
[[ "$baseline_uid" =~ ^[0-9]+$ ]] || baseline_uid=0

subject="Prisme : \"$theme_title\" est prête"
body="La publication \"$theme_title\" est prête ($preview_dir). Réponds OUI / JE VALIDE / OK / GO pour la mettre en ligne."
notify "$subject" "$body" "$first_image"

jq -n --arg preview_dir "$preview_dir" --arg theme_title "$theme_title" --argjson baseline_uid "$baseline_uid" \
	'{preview_dir: $preview_dir, theme_title: $theme_title, baseline_uid: $baseline_uid}' >"$STATE_DIR/pending_validation.json"
log "run terminé avec succès — preview : $preview_dir — en attente de validation par email (voir scripts/check_validation.py)"

exit 0
