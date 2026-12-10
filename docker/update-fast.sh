#!/bin/bash
# Einheitliches Baukasten FAST-Update (persistente Kits in /opt/ds-pkg, kein Rebuild)
# Optionen:
#   --no-kits     Ueberspringt Kit-Sync (nur App-Code + Migrationen + Restart)
#   --deps        Erzwingt Installation externer PyPI-Pakete aus requirements.txt
#   --force-kits  Installiert alle aktiven Baukasten-Kits neu nach /opt/ds-pkg
set -e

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

echo "⚡ Starte FAST Update..."

# 1. Git Pull (clean untracked .mo files that could block merge; safe.directory=* for root/appuser parity)
GIT_SAFE="git -c safe.directory=*"
OLD_HEAD=$($GIT_SAFE rev-parse HEAD 2>/dev/null || echo "")
if [ -d "locale" ]; then
    find locale -name "*.mo" -type f -delete 2>/dev/null || true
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
mkdir -p "$ROOT_DIR/data" "$ROOT_DIR/data/backups"
chmod -R 777 "$ROOT_DIR/data" 2>/dev/null || true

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

# 3. Ensure persistent /opt/ds-pkg volume is writable & bootstrapped BEFORE starting web
# (Prevents restart-loops when attaching a fresh empty ds_pkg volume to an older image!)
STATE=$(get_web_state)
if [ "$NO_KITS" = "0" ]; then
    NEED_BOOT=0
    if [ "$STATE" != "running" ]; then
        NEED_BOOT=1
    elif ! docker compose $ENV_ARG exec web test -f /opt/ds-pkg/.kit_commits.json >/dev/null 2>&1; then
        NEED_BOOT=1
    fi
    if [ "$NEED_BOOT" = "1" ]; then
        echo "  → Initial-Bootstrap der Baukasten-Kits nach /opt/ds-pkg..."
        docker compose $ENV_ARG run --rm --no-deps -u 0 --entrypoint "" web sh -c '
            mkdir -p /opt/ds-pkg /app/staticfiles
            grep -E "(django-design-studio|-django-kit)" /app/requirements.txt > /tmp/req_kits.txt || true
            if [ -s /tmp/req_kits.txt ]; then
                pip install -q --upgrade --force-reinstall --no-deps --no-cache-dir --root-user-action=ignore --target /opt/ds-pkg -r /tmp/req_kits.txt
            fi
            chmod -R a+rwX /opt/ds-pkg /app/staticfiles 2>/dev/null || true
        '
    fi
fi

# 4. Start/update container & wait until running (not restarting)
docker compose $ENV_ARG up -d
for i in 1 2 3 4 5 6 7 8 9 10; do
    STATE=$(get_web_state)
    [ "$STATE" = "running" ] && break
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

# 5b. Ensure /opt/ds-pkg & /app/staticfiles belong to container runtime UID BEFORE ops_sync_kits + allow git safe.directory=* in older reused images
WEB_UID=$(docker compose $ENV_ARG exec web id -u 2>/dev/null | tr -d '\r\n' || echo "0")
WEB_GID=$(docker compose $ENV_ARG exec web id -g 2>/dev/null | tr -d '\r\n' || echo "0")
docker compose $ENV_ARG exec -u 0 web sh -c "mkdir -p /app/data /app/data/backups /app/staticfiles /opt/ds-pkg && chown -R ${WEB_UID}:${WEB_GID} /app/data /app/staticfiles /opt/ds-pkg && ([ -d /backups ] && chown -R ${WEB_UID}:${WEB_GID} /backups || true) && ([ \"$WEB_UID\" != \"0\" ] && [ -d /app/.git ] && chown -R ${WEB_UID}:${WEB_GID} /app/.git || true) && (command -v git >/dev/null 2>&1 && git config --system --add safe.directory '*' || true)" 2>/dev/null || true

# 6. Sync Baukasten kits persistently into /opt/ds-pkg (only changed commits!)
if [ "$NO_KITS" = "0" ]; then
    echo "🧩 Synchronisiere Baukasten-Kits nach /opt/ds-pkg..."
    SYNC_FLAG=""
    [ "$FORCE_KITS" = "1" ] && SYNC_FLAG="--force"
    docker compose $ENV_ARG exec web python manage.py ops_sync_kits $SYNC_FLAG
fi

# 7. Database migrations (auto-detect multi-tenant migrate_all vs standard migrate)
echo "⚙️ Datenbank-Migrationen..."
if [ -f "core/management/commands/migrate_all.py" ]; then
    docker compose $ENV_ARG exec web python manage.py migrate_all
else
    docker compose $ENV_ARG exec web python manage.py migrate --noinput
fi
if grep -q "DatabaseCache" config/settings.py 2>/dev/null; then
    docker compose $ENV_ARG exec web python manage.py createcachetable 2>/dev/null || true
fi

# 8. Translations (if locale/ exists) & static files
if [ -d "locale" ]; then
    echo "🌍 Kompiliere Uebersetzungen..."
    docker compose $ENV_ARG exec web python manage.py compilemessages 2>/dev/null || true
fi
echo "🎨 Sammle statische Dateien..."
docker compose $ENV_ARG exec web python manage.py collectstatic --noinput

# 9. Restart web container
echo "🔄 Starte Container neu..."
docker compose $ENV_ARG restart web

echo "-----------------------------------"
echo "✅ FAST Update abgeschlossen!"
