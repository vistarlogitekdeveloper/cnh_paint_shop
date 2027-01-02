#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# The server this build talks to. The same rule in every Vistar app:
#   the live branch         LIVE_SERVER
#   any other branch        UAT, so a preview never writes to production
#   API_BASE_URL is set     that address
#   no branch, no address   the build stops here (and the app refuses it too)
# ---------------------------------------------------------------------------
LIVE_BRANCH="main"
LIVE_SERVER="https://api.vistarlogitek.com"
API_PATH=""  # only the host: the app adds /api/v1/cnh-paint-shop itself
BRANCH="${CF_PAGES_BRANCH:-${WORKERS_CI_BRANCH:-}}"
if [ -z "${API_BASE_URL:-}" ]; then
  case "$BRANCH" in
    "$LIVE_BRANCH") API_BASE_URL="${LIVE_SERVER}${API_PATH}" ;;
    "") echo "!! API_BASE_URL is not set, and this is not a Cloudflare build." >&2; exit 1 ;;
    *) API_BASE_URL="https://uat-api.vistarlogitek.com${API_PATH}" ;;
  esac
fi
API_BASE_URL="${API_BASE_URL%/}"
if [[ ! "$API_BASE_URL" =~ ^https://[A-Za-z0-9.-]+${API_PATH}$ ]]; then
  echo "!! API_BASE_URL must be https://<host>${API_PATH}, not ${API_BASE_URL}" >&2
  exit 1
fi
echo ">> Server: ${API_BASE_URL} (branch ${BRANCH:-none})"

FLUTTER_CHANNEL="${FLUTTER_CHANNEL:-stable}"
FLUTTER_DIR="$HOME/flutter"

if [ ! -d "$FLUTTER_DIR" ]; then
  git clone --depth 1 -b "$FLUTTER_CHANNEL" https://github.com/flutter/flutter.git "$FLUTTER_DIR"
fi

export PATH="$FLUTTER_DIR/bin:$PATH"

flutter --version
flutter config --enable-web
flutter pub get

# Usage analytics (lib/core/telemetry/telemetry.dart): on only when BOTH build
# variables are set, ET_APP_ID (paintshop_app) and ET_WRITE_KEY. Either one
# missing: no define is passed and the app sends nothing, exactly as before.
# ET_BASE_URL is optional (events go to the API host by default). Never echo
# the key.
DART_DEFINES=(--dart-define=API_BASE_URL="${API_BASE_URL}")
if [ -n "${ET_APP_ID:-}" ] && [ -n "${ET_WRITE_KEY:-}" ]; then
  DART_DEFINES+=(--dart-define=ET_APP_ID="${ET_APP_ID}" --dart-define=ET_WRITE_KEY="${ET_WRITE_KEY}")
  if [ -n "${ET_BASE_URL:-}" ]; then
    DART_DEFINES+=(--dart-define=ET_BASE_URL="${ET_BASE_URL}")
  fi
  echo ">> Usage analytics on, as ${ET_APP_ID}"
else
  echo ">> Usage analytics off (ET_APP_ID / ET_WRITE_KEY not set)"
fi

flutter build web --release "${DART_DEFINES[@]}"
