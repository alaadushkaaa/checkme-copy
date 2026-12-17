#!/usr/bin/env bash
#
# checkme-deploy.sh — pull-based деплой CheckMe.
#1. прочитать настройки
#2. взять блокировку (чтобы два деплоя не шли одновременно)
#3. спросить GitHub: какой релиз последний?
#4. сравнить с тем, что уже развёрнуто
#5. скачать архив + checksum
#6. проверить sha256
#7. распаковать во временную папку
#8. проверить, что внутри есть jar и client
#9. переключить симлинк current
#10. перезапустить systemd-сервис
#11. подождать, пока приложение ответит
#12. если не ответило — откатить на предыдущий релиз
#13. удалить старые релизы
#
# Запускается из checkme-deploy.service (systemd timer в 02:00 Europe/Moscow).
# Можно запускать руками:
#   sudo systemctl start checkme-deploy.service
#   sudo /opt/checkme/bin/checkme-deploy.sh --force
#
# Настройки читаются из /etc/checkme/deploy.env (см. deploy.env.example).

set -euo pipefail

if [[ -r /etc/checkme/deploy.env ]]; then
    set -a
    # shellcheck disable=SC1091
    . /etc/checkme/deploy.env
    set +a
fi

REPO="${REPO:-}"
APP_DIR="${APP_DIR:-/opt/checkme}"
SERVICE="${SERVICE:-checkme}"
KEEP_RELEASES="${KEEP_RELEASES:-5}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
HEALTH_PORT="${HEALTH_PORT:-}"
HEALTH_CHECK_ATTEMPTS="${HEALTH_CHECK_ATTEMPTS:-60}"

FORCE=0
for arg in "$@"; do
    case "$arg" in
        --force)
            FORCE=1
            ;;
        -h|--help)
            cat <<'EOF'
Usage: checkme-deploy.sh [--force]

  --force   переразвернуть даже если тег совпадает с текущим

Переменные окружения (обычно в /etc/checkme/deploy.env):
  REPO                    owner/repo на GitHub (обязательно)
  APP_DIR                 каталог приложения (по умолчанию /opt/checkme)
  SERVICE                 имя systemd-сервиса (по умолчанию checkme)
  KEEP_RELEASES           сколько старых релизов хранить (по умолчанию 5)
  GITHUB_TOKEN            токен для приватного репозитория (необязательно)
  HEALTH_PORT             порт health-check (по умолчанию берётся из app.properties)
  HEALTH_CHECK_ATTEMPTS   сколько раз * 2 секунды ждать старта (по умолчанию 60)
EOF
            exit 0
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

[[ -n "$REPO" ]] || die "REPO is not set (see /etc/checkme/deploy.env)"
[[ -d "$APP_DIR" ]] || die "APP_DIR $APP_DIR does not exist"
[[ "$HEALTH_CHECK_ATTEMPTS" =~ ^[0-9]+$ ]] || die "HEALTH_CHECK_ATTEMPTS must be a number"

for cmd in curl jq tar unzip sha256sum flock systemctl; do
    command -v "$cmd" >/dev/null 2>&1 || die "$cmd is not installed"
done

RELEASES_DIR="$APP_DIR/releases"
[[ -d "$RELEASES_DIR" ]] || die "Releases directory $RELEASES_DIR does not exist"

TMP_DIR="$(mktemp -d)"
TMP_RELEASE=""
cleanup() {
    rm -rf "$TMP_DIR"
    if [[ -n "$TMP_RELEASE" ]]; then
        rm -rf "$TMP_RELEASE"
    fi
}
trap cleanup EXIT

exec 9>"$APP_DIR/.deploy.lock"
if ! flock -n 9; then
    log "Another deployment is already running; exiting."
    exit 0
fi

curl_gh() {
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        curl -H "Authorization: Bearer ${GITHUB_TOKEN}" "$@"
    else
        curl "$@"
    fi
}

log "Fetching latest release for ${REPO}"
RELEASE_JSON="$TMP_DIR/release.json"

if ! curl_gh -fsSL --retry 3 --retry-delay 5 \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${GITHUB_API}/repos/${REPO}/releases/latest" \
    -o "$RELEASE_JSON"; then
    die "Cannot fetch the latest release. Check REPO, network and GITHUB_TOKEN (for private repos)."
fi

TAG="$(jq -r '.tag_name // empty' "$RELEASE_JSON")"
[[ -n "$TAG" ]] || die "The latest release has no tag_name"

[[ "$TAG" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "Unsafe tag name: $TAG"
[[ "$TAG" != *".."* ]] || die "Unsafe tag name: $TAG"

CURRENT_TAG=""
if [[ -L "$APP_DIR/current" ]]; then
    CURRENT_TAG="$(basename "$(readlink -f "$APP_DIR/current")")"
fi

if [[ "$FORCE" -ne 1 && "$TAG" == "$CURRENT_TAG" ]]; then
    log "Already running ${TAG}; nothing to do."
    exit 0
fi

ASSET_NAME="checkme-${TAG}.tar.gz"
CHECKSUM_NAME="${ASSET_NAME}.sha256"

ASSET_URL="$(jq -r --arg name "$ASSET_NAME" \
    '.assets[]? | select(.name == $name) | .url' "$RELEASE_JSON")"
CHECKSUM_URL="$(jq -r --arg name "$CHECKSUM_NAME" \
    '.assets[]? | select(.name == $name) | .url' "$RELEASE_JSON")"

[[ -n "$ASSET_URL" && "$ASSET_URL" != "null" ]] || die "Release ${TAG} has no asset ${ASSET_NAME}"
[[ -n "$CHECKSUM_URL" && "$CHECKSUM_URL" != "null" ]] || die "Release ${TAG} has no asset ${CHECKSUM_NAME}"

log "Downloading ${TAG}"
curl_gh -fsSL --retry 3 --retry-delay 5 \
    -H "Accept: application/octet-stream" \
    "$ASSET_URL" -o "$TMP_DIR/$ASSET_NAME"
curl_gh -fsSL --retry 3 --retry-delay 5 \
    -H "Accept: application/octet-stream" \
    "$CHECKSUM_URL" -o "$TMP_DIR/$CHECKSUM_NAME"

log "Verifying checksum"
(cd "$TMP_DIR" && sha256sum -c "$CHECKSUM_NAME") || die "Checksum verification failed"


TMP_RELEASE="$(mktemp -d "$RELEASES_DIR/.tmp.XXXXXX")"

chmod 755 "$TMP_RELEASE"
log "Unpacking into $TMP_RELEASE"
tar -xzf "$TMP_DIR/$ASSET_NAME" -C "$TMP_RELEASE" --no-same-owner

[[ -s "$TMP_RELEASE/server/checkme-all.jar" ]] || die "Archive does not contain server/checkme-all.jar"
[[ -s "$TMP_RELEASE/client/index.html" ]] || die "Archive does not contain client/index.html"

unzip -p "$TMP_RELEASE/server/checkme-all.jar" META-INF/MANIFEST.MF 2>/dev/null \
    | grep -F 'Main-Class: checkme.ServerKt' >/dev/null \
    || die "The jar has no Main-Class: checkme.ServerKt"

NEW_DIR="$RELEASES_DIR/$TAG"

rm -rf "$NEW_DIR"
mv "$TMP_RELEASE" "$NEW_DIR"
TMP_RELEASE=""

if [[ -z "$HEALTH_PORT" && -f "$APP_DIR/run/app.properties" ]]; then
    HEALTH_PORT="$(sed -n \
        's/^[[:space:]]*web\.port[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
        "$APP_DIR/run/app.properties" | tail -n 1)"
fi
HEALTH_PORT="${HEALTH_PORT:-9999}"

PREVIOUS_TAG="$CURRENT_TAG"

rollback() {
    if [[ -n "$PREVIOUS_TAG" ]] \
        && [[ -s "$RELEASES_DIR/$PREVIOUS_TAG/server/checkme-all.jar" ]]; then
        log "Rolling back to $PREVIOUS_TAG"
        ln -sfn "$RELEASES_DIR/$PREVIOUS_TAG" "$APP_DIR/.current.new"
        mv -Tf "$APP_DIR/.current.new" "$APP_DIR/current"
        systemctl restart "$SERVICE" || log "Rollback restart failed"
    else
        log "No previous release to roll back to"
    fi
}

log "Switching current -> $TAG"
ln -sfn "$NEW_DIR" "$APP_DIR/.current.new"
mv -Tf "$APP_DIR/.current.new" "$APP_DIR/current"

log "Restarting $SERVICE"
if ! systemctl restart "$SERVICE"; then
    log "systemctl restart failed"
    rollback
    die "Deployment of $TAG failed"
fi

log "Waiting for $SERVICE to become healthy on 127.0.0.1:${HEALTH_PORT}"
HEALTHY=0
for _ in $(seq 1 "$HEALTH_CHECK_ATTEMPTS"); do
    sleep 2
    if systemctl is-active --quiet "$SERVICE"; then
        HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' \
            --max-time 3 "http://127.0.0.1:${HEALTH_PORT}/" || true)"
        if [[ "$HTTP_CODE" =~ ^[0-9]{3}$ && "$HTTP_CODE" != "000" ]]; then
            HEALTHY=1
            break
        fi
    fi
done

if [[ "$HEALTHY" -ne 1 ]]; then
    log "Health check failed for $TAG"
    rollback
    die "Deployment of $TAG failed"
fi

log "Deployed $TAG successfully"

if [[ "$KEEP_RELEASES" =~ ^[0-9]+$ ]] && [[ "$KEEP_RELEASES" -gt 0 ]]; then
    CURRENT_REAL="$(basename "$(readlink -f "$APP_DIR/current")")"
    mapfile -t ALL_RELEASES < <(
        find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -rV
    )
    for old in "${ALL_RELEASES[@]:$KEEP_RELEASES}"; do
        [[ "$old" == "$CURRENT_REAL" ]] && continue
        log "Removing old release $old"
        rm -rf "$RELEASES_DIR/$old" || log "Could not remove $old"
    done
fi

log "Done."
