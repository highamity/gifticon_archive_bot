#!/bin/sh
# Idempotent on-demand deploy for the QNAP NAS.
#
#   sh /share/homes/highlucky/gifticon_archive_bot/scripts/nas_deploy.sh
#   FORCE=1 ...      # same commit, rebuild + recreate (e.g. .env changed)
#   NO_CACHE=1 ...   # docker build --no-cache
#   DRY_RUN=1 ...    # pull + build only, container untouched
#
# The script exits early (one git ls-remote call) when the deployed commit is
# already the remote HEAD, so it is safe to run from a scheduler or on demand.
set -eu

REPO_DIR=${REPO_DIR:-/share/homes/highlucky/gifticon_archive_bot}
BRANCH=${BRANCH:-main}
IMAGE=${IMAGE:-gifticon-archive-bot:latest}
CONTAINER=${CONTAINER:-gifticon-archive-bot}
ENV_FILE=${ENV_FILE:-$REPO_DIR/.env}
DATA_VOLUME=${DATA_VOLUME:-/share/homes/highlucky/gifticon_bot_data:/data}
IMAGE_PATHS=${IMAGE_PATHS:-Dockerfile requirements.txt bot.py storage.py}
STATE_FILE=${STATE_FILE:-$REPO_DIR/.deploy_state}
LOG_FILE=${LOG_FILE:-$REPO_DIR/deploy.log}
FORCE=${FORCE:-0}
NO_CACHE=${NO_CACHE:-0}
DRY_RUN=${DRY_RUN:-0}
LOCK_DIR=${LOCK_DIR:-/tmp/gifticon-archive-bot-deploy.lock}

log() {
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" | tee -a "$LOG_FILE"
}

fail() {
    log "ERROR: $*"
    exit 1
}

[ -d "$REPO_DIR/.git" ] || fail "repository not found: $REPO_DIR"
cd "$REPO_DIR" || fail "cannot cd to $REPO_DIR"

# Keep the log small (QNAP storage is shared with the bot database).
if [ -f "$LOG_FILE" ]; then
    tail -n 500 "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null && mv "$LOG_FILE.tmp" "$LOG_FILE"
fi

# --- single-instance lock (no flock on QNAP) --------------------------------
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    if [ -f "$LOCK_DIR/pid" ] && kill -0 "$(cat "$LOCK_DIR/pid")" 2>/dev/null; then
        fail "another deploy is already running (pid $(cat "$LOCK_DIR/pid"))"
    fi
    log "Removing stale deploy lock"
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || fail "could not acquire deploy lock"
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT INT TERM

# --- locate docker (not on PATH in non-interactive SSH) --------------------
DOCKER=${DOCKER:-}
if [ -z "$DOCKER" ]; then
    for candidate in /share/*/.qpkg/container-station/bin/docker /share/*/.qpkg/ContainerStation/bin/docker; do
        if [ -x "$candidate" ]; then
            DOCKER=$candidate
            break
        fi
    done
fi
[ -n "$DOCKER" ] && [ -x "$DOCKER" ] || fail "docker binary not found"
export DOCKER_CONFIG=${DOCKER_CONFIG:-/tmp/docker-config-${USER:-deploy}}

# --- decide whether anything changed ---------------------------------------
REMOTE_HEAD=$(git ls-remote origin "refs/heads/$BRANCH" | awk '{print $1}')
[ -n "$REMOTE_HEAD" ] || fail "could not read origin/$BRANCH"
DEPLOYED=$(cat "$STATE_FILE" 2>/dev/null || true)

if [ "$REMOTE_HEAD" = "$DEPLOYED" ] && [ "$FORCE" != "1" ]; then
    log "Already deployed ($REMOTE_HEAD). Set FORCE=1 to redeploy the same commit."
    exit 0
fi

log "Deploy start: target=$REMOTE_HEAD deployed=${DEPLOYED:-none} force=$FORCE dry_run=$DRY_RUN"

git fetch --prune origin "$BRANCH" || fail "git fetch failed"
git merge --ff-only "origin/$BRANCH" || fail "git merge --ff-only failed (NAS has local commits or modified tracked files)"
NEW_HEAD=$(git rev-parse HEAD)

# --- build only when image-relevant files changed ---------------------------
NEED_BUILD=1
if [ "$FORCE" != "1" ] && [ -n "$DEPLOYED" ] && git cat-file -e "$DEPLOYED^{commit}" 2>/dev/null; then
    NEED_BUILD=0
    for path in $IMAGE_PATHS; do
        if ! git diff --quiet "$DEPLOYED" "$NEW_HEAD" -- "$path"; then
            NEED_BUILD=1
            break
        fi
    done
fi

if [ "$NEED_BUILD" = "0" ]; then
    RUNNING=$($DOCKER ps -q -f "name=^${CONTAINER}$" 2>/dev/null || true)
    if [ -n "$RUNNING" ] && $DOCKER image inspect "$IMAGE" >/dev/null 2>&1; then
        log "No image-relevant changes; recording $NEW_HEAD without restart"
        printf '%s\n' "$NEW_HEAD" > "$STATE_FILE"
        exit 0
    fi
    log "Container or image is missing; rebuilding"
fi

# --- validate .env before touching the running container -------------------
[ -f "$ENV_FILE" ] || fail ".env not found: $ENV_FILE"
for key in TELEGRAM_BOT_TOKEN GIFTICON_ACTIVE_CHAT_ID GIFTICON_ARCHIVE_CHAT_ID; do
    grep -q "^${key}=." "$ENV_FILE" 2>/dev/null || fail ".env is missing $key"
done
awk -F= '/^TELEGRAM_BOT_TOKEN=/{ if (length($2) < 20) exit 1 }' "$ENV_FILE" \
    || fail "TELEGRAM_BOT_TOKEN looks invalid (too short or placeholder)"

# --- keep the last good image for rollback ---------------------------------
if [ -n "$($DOCKER images -q "$IMAGE" 2>/dev/null || true)" ]; then
    $DOCKER tag "$IMAGE" "${IMAGE%:*}:previous" >/dev/null 2>&1 || true
fi

BUILD_ARGS=""
[ "$NO_CACHE" = "1" ] && BUILD_ARGS="--no-cache"
log "Building $IMAGE"
# shellcheck disable=SC2086
$DOCKER build $BUILD_ARGS -t "$IMAGE" "$REPO_DIR" \
    || fail "docker build failed; the running container was left untouched"

if [ "$DRY_RUN" = "1" ]; then
    log "DRY_RUN=1: build OK, container left untouched"
    exit 0
fi

# --- recreate the container (data lives in DATA_VOLUME) --------------------
log "Recreating container $CONTAINER"
$DOCKER stop "$CONTAINER" >/dev/null 2>&1 || true
$DOCKER rm "$CONTAINER" >/dev/null 2>&1 || true

run_container() {
    $DOCKER run -d \
        --name "$CONTAINER" \
        --restart unless-stopped \
        --env-file "$ENV_FILE" \
        -v "$DATA_VOLUME" \
        "$1" >/dev/null
}

if ! run_container "$IMAGE"; then
    log "ERROR: docker run failed"
    PREVIOUS="${IMAGE%:*}:previous"
    if $DOCKER image inspect "$PREVIOUS" >/dev/null 2>&1; then
        log "Rolling back to $PREVIOUS"
        run_container "$PREVIOUS" || log "ERROR: rollback also failed"
    fi
    exit 1
fi

sleep 3
RUNNING=$($DOCKER ps -q -f "name=^${CONTAINER}$" 2>/dev/null || true)
if [ -z "$RUNNING" ]; then
    log "ERROR: container is not running; recent logs (token-masked):"
    $DOCKER logs --tail 40 "$CONTAINER" 2>&1 \
        | sed -E 's#bot[0-9]+:[A-Za-z0-9_-]+#bot<redacted>#g' \
        | tee -a "$LOG_FILE" >&2
    exit 1
fi

printf '%s\n' "$NEW_HEAD" > "$STATE_FILE"
log "Deploy complete: $NEW_HEAD ($($DOCKER ps -f "name=^${CONTAINER}$" --format '{{.Status}}'))"
