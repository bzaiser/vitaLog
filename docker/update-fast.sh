#!/bin/bash
# Einheitliches Baukasten FAST-Update (persistente Kits in /opt/ds-pkg, kein Rebuild)
# Optionen:
#   --no-kits     Ueberspringt Kit-Sync (nur App-Code + Migrationen + Restart)
#   --deps        Erzwingt Installation externer PyPI-Pakete aus requirements.txt
#   --force-kits  Installiert alle aktiven Baukasten-Kits neu nach /opt/ds-pkg
set -eE

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
cd "$ROOT_DIR"

NO_KITS=0
FORCE_DEPS=0
FORCE_KITS=0
ENV_FILE="${ENV_FILE:-.env}"
while [ $# -gt 0 ]; do
    case "$1" in
        --no-kits) NO_KITS=1 ;;
        --deps) FORCE_DEPS=1 ;;
        --force-kits) FORCE_KITS=1 ;;
        --env-file) shift; [ -n "${1:-}" ] && ENV_FILE="$1" ;;
        --env-file=*) ENV_FILE="${1#--env-file=}" ;;
    esac
    shift
done

ENV_ARG=""
[ -f "$ENV_FILE" ] && ENV_ARG="--env-file $ENV_FILE"

on_error() {
    local rc=$?
    echo "❌ FAST Update fehlgeschlagen (Exit $rc in Zeile $1). Diagnose:"
    docker compose $ENV_ARG ps 2>/dev/null || true
    docker compose $ENV_ARG logs --tail 30 web 2>/dev/null || true
    exit $rc
}
trap 'on_error $LINENO' ERR

echo "⚡ Starte FAST Update..."

# 1. Sync APP_UID/APP_GID with host user (prevents host git pull vs container autoupdate UID ping-pong)
HOST_UID=$(id -u)
HOST_GID=$(id -g)
UID_CHANGED=0
if [ -f "$ENV_FILE" ] && [ "$HOST_UID" != "0" ]; then
    CUR_APP_UID=$(grep -E '^APP_UID=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r' || echo "")
    CUR_APP_GID=$(grep -E '^APP_GID=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r' || echo "")
    if [ "$CUR_APP_UID" != "$HOST_UID" ] || [ "$CUR_APP_GID" != "$HOST_GID" ]; then
        echo "🔧 Gleiche Container-User (APP_UID/APP_GID) in $ENV_FILE an Host-Benutzer (${HOST_UID}:${HOST_GID}) an..."
        if grep -qE '^APP_UID=' "$ENV_FILE"; then
            sed -i "s/^APP_UID=.*/APP_UID=${HOST_UID}/" "$ENV_FILE"
        else
            printf '\nAPP_UID=%s\n' "$HOST_UID" >> "$ENV_FILE"
        fi
        if grep -qE '^APP_GID=' "$ENV_FILE"; then
            sed -i "s/^APP_GID=.*/APP_GID=${HOST_GID}/" "$ENV_FILE"
        else
            printf 'APP_GID=%s\n' "$HOST_GID" >> "$ENV_FILE"
        fi
        UID_CHANGED=1
    fi
fi

# 1b. Self-heal .git (incl. .git/objects) and app code ownership for host user if needed, then Git Pull
NEED_HEAL=0
if [ -d ".git" ]; then
    if [ ! -w ".git" ] || { [ -e ".git/FETCH_HEAD" ] && [ ! -w ".git/FETCH_HEAD" ]; }; then
        NEED_HEAL=1
    elif [ -d ".git/objects" ] && [ -n "$(find .git/objects -maxdepth 2 ! -writable 2>/dev/null | head -n1 || true)" ]; then
        NEED_HEAL=1
    fi
fi
if [ "$NEED_HEAL" = "0" ] && [ -n "$(find apps config templates docker -maxdepth 3 ! -writable 2>/dev/null | head -n1 || true)" ]; then
    NEED_HEAL=1
fi
if [ "$NEED_HEAL" = "1" ]; then
    echo "🔧 Repariere Dateirechte (.git & App-Code) für Host-Benutzer (${HOST_UID}:${HOST_GID})..."
    CHOWN_CMD="chown -R ${HOST_UID}:${HOST_GID} /app/.git /app/apps /app/config /app/templates /app/docker 2>/dev/null; for f in manage.py requirements.txt entrypoint.sh docker-compose.yml Dockerfile; do [ -f \"/app/\$f\" ] && chown ${HOST_UID}:${HOST_GID} \"/app/\$f\" 2>/dev/null || true; done"
    docker compose $ENV_ARG exec -u 0 web sh -c "$CHOWN_CMD" 2>/dev/null \
        || docker compose $ENV_ARG run --rm --no-deps -u 0 --entrypoint "" web sh -c "$CHOWN_CMD" 2>/dev/null \
        || true
fi
GIT_SAFE="git -c safe.directory=* -c core.fileMode=false"
OLD_HEAD=$($GIT_SAFE rev-parse HEAD 2>/dev/null || echo "")
if [ -d "locale" ] && [ -d ".git" ]; then
    $GIT_SAFE checkout -- "locale/*/LC_MESSAGES/*.mo" 2>/dev/null || true
fi
if [ -d ".git" ] && $GIT_SAFE rev-parse --verify HEAD >/dev/null 2>&1; then
    echo "⏬ Git pull..."
    $GIT_SAFE pull --ff-only origin "$($GIT_SAFE rev-parse --abbrev-ref HEAD)"
fi

if [ -d ".git" ]; then
    $GIT_SAFE describe --tags --always > VERSION 2>/dev/null || $GIT_SAFE rev-parse --short HEAD > VERSION 2>/dev/null || true
    $GIT_SAFE log -1 --format="%cs" > VERSION_DATE 2>/dev/null || true
fi

# 2. Permissions & persistent directories
echo "🔐 Berechtigungen & Datenverzeichnis..."
chmod -R a+rX . 2>/dev/null || true
[ -f "manage.py" ] && chmod +x manage.py 2>/dev/null || true
mkdir -p "$ROOT_DIR/data" "$ROOT_DIR/data/backups" "$ROOT_DIR/staticfiles"
chmod -R 777 "$ROOT_DIR/data" "$ROOT_DIR/staticfiles" 2>/dev/null || true
CUSTOM_BACKUP_DIR=""
[ -f "$ENV_FILE" ] && CUSTOM_BACKUP_DIR=$(grep -E '^BACKUP_DIR=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r' || echo "")
if [ -n "$CUSTOM_BACKUP_DIR" ] && [ -d "$CUSTOM_BACKUP_DIR" ]; then
    chmod -R 777 "$CUSTOM_BACKUP_DIR" 2>/dev/null || true
fi

# Helper: portable container status check (works on Synology & all Docker Compose versions)
get_web_state() {
    local cid
    cid=$(docker compose $ENV_ARG ps -q web 2>/dev/null | head -n1 || true)
    if [ -n "$cid" ]; then
        docker inspect -f '{{.State.Status}}' "$cid" 2>/dev/null || echo ""
    else
        echo ""
    fi
}

# 2b. First-run image bootstrap on NAS: reuse existing Baukasten image in 0.1s (NEVER build in update-fast.sh!)
IMG_NAME=""
[ -f "$ENV_FILE" ] && IMG_NAME=$(grep -E '^IMAGE_NAME=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r' || echo "")
[ -z "$IMG_NAME" ] && IMG_NAME=$(grep -E '^\s*image:\s*' docker-compose.yml 2>/dev/null | head -n1 | awk '{print $2}' | tr -d '\r"' | sed -E 's/^\$\{[^:}]+:-([^}]+)\}$/\1/' || echo "")
if [ -n "$IMG_NAME" ] && ! docker image inspect "$IMG_NAME" >/dev/null 2>&1; then
    REUSED=""
    for base_img in \
        "sammlungsverwaltung-image:latest" "sammlungsverwaltung-image" \
        "finanzplan-image:latest" "finanzplan-image" \
        "finanzplan-broker-image:latest" "finanzplan-broker-image" \
        "buckezz_image:latest" "buckezz_image" \
        "gewicht-web:latest" "vitalog-web:latest" \
        "sammlungsverwaltung-web:latest" "finanzplan-web:latest"; do
        if docker image inspect "$base_img" >/dev/null 2>&1; then
            echo "♻️  Nutze vorhandenes Baukasten-Basis-Image ($base_img -> $IMG_NAME) — kein Build!"
            docker tag "$base_img" "$IMG_NAME"
            REUSED="$base_img"
            break
        fi
    done
    # Fallback: auto-detect image from any running Baukasten container on the NAS
    if [ -z "$REUSED" ]; then
        for cand_img in $(docker ps --format '{{.Image}}' 2>/dev/null || true); do
            if docker image inspect "$cand_img" 2>/dev/null | grep -q "/opt/ds-pkg"; then
                echo "♻️  Nutze laufendes Baukasten-Image ($cand_img -> $IMG_NAME) — kein Build!"
                docker tag "$cand_img" "$IMG_NAME"
                REUSED="$cand_img"
                break
            fi
        done
    fi
    if [ -z "$REUSED" ]; then
        echo "❌ Kein vorhandenes Baukasten-Image ($IMG_NAME) auf dem NAS gefunden."
        echo "   Bitte entweder ./docker/load-nas-image.sh nutzen oder einmalig ./docker/update.sh ausführen."
        exit 1
    fi
fi

# 3. Ensure persistent /opt/ds-pkg volume is writable & bootstrapped BEFORE starting web
# (Prevents restart-loops when attaching a fresh empty ds_pkg volume to an older image!)
STATE=$(get_web_state)
ALREADY_SYNCED=0
if [ "$NO_KITS" = "0" ]; then
    NEED_BOOT=0
    if [ "$STATE" != "running" ]; then
        NEED_BOOT=1
    elif ! docker compose $ENV_ARG exec web test -f /opt/ds-pkg/.kit_commits.json >/dev/null 2>&1; then
        NEED_BOOT=1
    elif [ -n "$OLD_HEAD" ] && $GIT_SAFE diff --name-only "$OLD_HEAD" HEAD 2>/dev/null | grep -q "^requirements\.txt$"; then
        NEED_BOOT=1
    fi
    if [ "$NEED_BOOT" = "1" ]; then
        echo "  → Initial-Bootstrap der Baukasten-Kits nach /opt/ds-pkg..."
        # Fast-path: merge pre-installed kits + .kit_commits.json from existing *_ds_pkg volumes on the NAS
        PROJ_NAME=""
        [ -f "$ENV_FILE" ] && PROJ_NAME=$(grep -E '^COMPOSE_PROJECT_NAME=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r' || echo "")
        [ -z "$PROJ_NAME" ] && PROJ_NAME=$(basename "$ROOT_DIR")
        TARGET_VOL=$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E "^${PROJ_NAME}_ds_pkg$" | head -n1 || true)
        if [ -z "$TARGET_VOL" ]; then
            docker compose $ENV_ARG up --no-start --no-build 2>/dev/null || true
            TARGET_VOL=$(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E "^${PROJ_NAME}_ds_pkg$" | head -n1 || true)
        fi
        if [ -n "$TARGET_VOL" ] && [ -n "$IMG_NAME" ]; then
            for DONOR_VOL in $(docker volume ls --format '{{.Name}}' 2>/dev/null | grep -E '_ds_pkg$' | grep -v "^${TARGET_VOL}$" || true); do
                echo "  ⚡ Übernehme gecachte Kits aus Volume '$DONOR_VOL'..."
                if docker run --rm -u 0 -v "${DONOR_VOL}:/src:ro" -v "${TARGET_VOL}:/dst" --entrypoint "" "$IMG_NAME" python -c "
import json, shutil, sys
from pathlib import Path
src, dst = Path('/src'), Path('/dst')
sc, dc = src / '.kit_commits.json', dst / '.kit_commits.json'
if not sc.exists():
    sys.exit(1)
dst.mkdir(parents=True, exist_ok=True)
for item in src.iterdir():
    if item.name == '.kit_commits.json':
        continue
    target = dst / item.name
    if not target.exists():
        if item.is_dir():
            shutil.copytree(item, target)
        else:
            shutil.copy2(item, target)
sdata = json.loads(sc.read_text('utf-8'))
ddata = json.loads(dc.read_text('utf-8')) if dc.exists() else {}
for k, v in sdata.items():
    ddata.setdefault(k, v)
dc.write_text(json.dumps(ddata, indent=2), 'utf-8')
sys.exit(0 if sdata else 1)
" 2>/dev/null; then
                    break
                fi
            done
        fi
        docker compose $ENV_ARG run --rm --no-deps -u 0 --entrypoint "" web sh -c '
            mkdir -p /opt/ds-pkg /app/staticfiles
            for url in $(grep -E "(django-design-studio|-django-kit)" /app/requirements.txt || true); do
                repo_slug=$(echo "$url" | sed -E "s|.*/([^/]+)/archive/.*|\1|")
                mod_name=$(echo "$repo_slug" | sed -e "s/django-design-studio/design_studio/" -e "s/-django-kit/_kit/")
                if [ ! -d "/opt/ds-pkg/$mod_name" ]; then
                    echo "  📦 Lade fehlendes Kit $repo_slug ..."
                    pip install --upgrade --no-deps --no-cache-dir --root-user-action=ignore --target /opt/ds-pkg "$url" >/dev/null
                fi
            done
            chmod -R a+rwX /opt/ds-pkg /app/data /app/staticfiles 2>/dev/null || true
        '
        echo "🧩 Synchronisiere Baukasten-Kits vor Container-Start nach /opt/ds-pkg..."
        SYNC_FLAG=""
        [ "$FORCE_KITS" = "1" ] && SYNC_FLAG="--force"
        if docker compose $ENV_ARG run --rm --no-deps -u 0 --entrypoint "" web sh -c "python -u manage.py ops_sync_kits $SYNC_FLAG && chmod -R a+rwX /opt/ds-pkg /app/data /app/staticfiles"; then
            ALREADY_SYNCED=1
        else
            echo "❌ Vorab-Kit-Sync fehlgeschlagen (siehe Ausgabe oben)."
            exit 1
        fi
    fi
fi

# 4. Start/update container & wait until running (not restarting) — --no-build guarantees zero image build!
PREV_STATE="$STATE"
if [ "$STATE" = "restarting" ] || [ "$UID_CHANGED" = "1" ]; then
    docker compose $ENV_ARG up -d --no-build --force-recreate
else
    docker compose $ENV_ARG up -d --no-build
fi
sleep 2
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    STATE=$(get_web_state)
    if [ "$STATE" = "running" ]; then
        if [ "$PREV_STATE" = "running" ]; then
            break
        fi
        if docker compose $ENV_ARG exec web python -c "import socket; s=socket.create_connection(('127.0.0.1', 8000), 1); s.close()" >/dev/null 2>&1; then
            break
        fi
    fi
    sleep 2
done
STATE=$(get_web_state)
if [ "$STATE" != "running" ]; then
    echo "❌ Container web startet nicht (Status: ${STATE:-unbekannt}). Diagnose:"
    docker compose $ENV_ARG run --rm --no-deps --entrypoint "" web python manage.py check || true
    docker compose $ENV_ARG logs --tail 40 web
    exit 1
fi

# 5. External PyPI deps ONLY when requirements.txt changed (exclude Baukasten kit URLs so kits never duplicate into site-packages)
if [ "$FORCE_DEPS" = "1" ] || { [ -n "$OLD_HEAD" ] && $GIT_SAFE diff --name-only "$OLD_HEAD" HEAD 2>/dev/null | grep -q "^requirements\.txt$"; }; then
    echo "📦 Aktualisiere externe Python-Pakete (ohne Baukasten-Kits)..."
    docker compose $ENV_ARG exec -u 0 web sh -c 'grep -Ev "(django-design-studio|-django-kit)" requirements.txt > /tmp/req_ext.txt || true; [ -s /tmp/req_ext.txt ] && pip install -q --no-cache-dir --root-user-action=ignore -r /tmp/req_ext.txt || true'
fi

# 5b. Ensure /app/data, /opt/ds-pkg, /app/staticfiles & /backups belong to container runtime UID + keep .git shared-writable (never steal host .git/code ownership!)
WEB_UID=$(docker compose $ENV_ARG exec web id -u 2>/dev/null | tr -d '\r\n' || echo "0")
WEB_GID=$(docker compose $ENV_ARG exec web id -g 2>/dev/null | tr -d '\r\n' || echo "0")
docker compose $ENV_ARG exec -u 0 web sh -c "mkdir -p /app/data /app/data/backups /app/staticfiles /opt/ds-pkg && chown -R ${WEB_UID}:${WEB_GID} /app/data /app/staticfiles /opt/ds-pkg && ([ -d /backups ] && chown -R ${WEB_UID}:${WEB_GID} /backups || true) && ([ -d /app/.git ] && chmod -R a+rwX /app/.git && (command -v git >/dev/null 2>&1 && git config --system --add safe.directory '*' 2>/dev/null || true; git -C /app config core.sharedRepository all 2>/dev/null || true) || true) && (command -v git >/dev/null 2>&1 && git config --system --add safe.directory '*' 2>/dev/null || true)" 2>/dev/null || true

# 6. Sync Baukasten kits persistently into /opt/ds-pkg (only changed commits!)
if [ "$NO_KITS" = "0" ] && [ "$ALREADY_SYNCED" = "0" ]; then
    echo "🧩 Synchronisiere Baukasten-Kits nach /opt/ds-pkg..."
    SYNC_FLAG=""
    [ "$FORCE_KITS" = "1" ] && SYNC_FLAG="--force"
    if ! docker compose $ENV_ARG exec web python -u manage.py ops_sync_kits $SYNC_FLAG; then
        echo "❌ Kit-Sync fehlgeschlagen! Container-Status & letzte Logs:"
        docker compose $ENV_ARG ps
        docker compose $ENV_ARG logs --tail 30 web
        exit 1
    fi
fi

# 7. Database migrations (auto-detect multi-tenant migrate_all vs standard migrate)
echo "⚙️ Datenbank-Migrationen..."
if [ -f "core/management/commands/migrate_all.py" ]; then
    docker compose $ENV_ARG exec web python -u manage.py migrate_all
else
    docker compose $ENV_ARG exec web python -u manage.py migrate --noinput
fi
if grep -q "DatabaseCache" config/settings.py 2>/dev/null; then
    docker compose $ENV_ARG exec web python -u manage.py createcachetable 2>/dev/null || true
fi

# 8. Translations (if locale/ exists: nur kompilieren, wenn .mo fehlt oder älter als .po) & static files
if [ -d "locale" ]; then
    NEED_MO=0
    for po_f in locale/*/LC_MESSAGES/*.po; do
        [ -f "$po_f" ] || continue
        mo_f="${po_f%.po}.mo"
        if [ ! -f "$mo_f" ] || [ "$po_f" -nt "$mo_f" ]; then
            NEED_MO=1
            break
        fi
    done
    if [ "$NEED_MO" = "1" ]; then
        echo "🌍 Kompiliere fehlende/veraltete Uebersetzungen..."
        docker compose $ENV_ARG exec -u 0 web sh -c "chown -R ${WEB_UID}:${WEB_GID} /app/locale" 2>/dev/null || true
        if ! docker compose $ENV_ARG exec web python -u manage.py langkit compile 2>/dev/null; then
            docker compose $ENV_ARG exec web python -u manage.py compilemessages || echo "⚠ Übersetzungs-Kompilierung übersprungen (weder langkit noch msgfmt verfügbar)."
        fi
    else
        echo "🌍 Uebersetzungen (.mo) bereits aktuell (B1)."
    fi
fi
echo "🎨 Sammle statische Dateien..."
docker compose $ENV_ARG exec web python -u manage.py collectstatic --noinput

# 9. Restart web container
echo "🔄 Starte Container neu..."
docker compose $ENV_ARG restart web

HOST_PORT=$(docker compose $ENV_ARG port web 8000 2>/dev/null | awk -F: '{print $NF}' | head -n1)
[ -z "$HOST_PORT" ] && [ -f "$ENV_FILE" ] && HOST_PORT=$(grep -E '^WEB_PORT=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r')
C_NAME=""
[ -f "$ENV_FILE" ] && C_NAME=$(grep -E '^CONTAINER_NAME=' "$ENV_FILE" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d ' "\r')
echo "-----------------------------------"
echo "✔ Container ${C_NAME:-$(basename "$ROOT_DIR")}  Started on Port ${HOST_PORT:-8000}"
echo "✅ FAST Update abgeschlossen!"
