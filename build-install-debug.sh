#!/usr/bin/env bash

set -Eeuo pipefail

REPO="$(git rev-parse --show-toplevel)"
BRANCH="$(git -C "$REPO" branch --show-current)"
NODE_BIN="$(command -v node)"
TV_HOST="${TV_HOST:?Impostare TV_HOST con l\'indirizzo IP della TV}"
TV_PORT="${TV_PORT:-26101}"
TV_SERIAL="${TV_HOST}:${TV_PORT}"
APP_ID="${APP_ID:-xvvl3S1TT1.TizenTubeStandalone}"
PROFILE="${PROFILE:?Impostare PROFILE con il nome del profilo di firma Tizen locale}"
LOCAL_DEBUG_PORT="${LOCAL_DEBUG_PORT:-9222}"
OUT_DIR="/private/tmp/$BRANCH"
WGT="$OUT_DIR/TizenTube.wgt"
DEBUG_LOG=""
DEBUG_PID=""
TV_CONNECTED=false
FORWARD_ACTIVE=false
CLEANED_UP=false

cleanup() {
    if [[ "$CLEANED_UP" == true ]]; then
        return
    fi
    CLEANED_UP=true
    set +e

    printf '\n==> Cleanup\n'

    if [[ -n "$DEBUG_PID" ]] && kill -0 "$DEBUG_PID" 2>/dev/null; then
        kill "$DEBUG_PID" 2>/dev/null || true
        wait "$DEBUG_PID" 2>/dev/null || true
    fi

    if [[ "$FORWARD_ACTIVE" == true ]]; then
        sdb -s "$TV_SERIAL" forward --remove "tcp:$LOCAL_DEBUG_PORT" >/dev/null 2>&1 || true
        FORWARD_ACTIVE=false
        printf 'Forward tcp:%s rimosso.\n' "$LOCAL_DEBUG_PORT"
    fi

    if [[ "$TV_CONNECTED" == true ]]; then
        sdb -s "$TV_SERIAL" shell 0 app_launcher -k "$APP_ID" >/dev/null 2>&1 || true
        printf 'Applicazione chiusa.\n'
    fi

    if [[ -n "$DEBUG_LOG" && -f "$DEBUG_LOG" ]]; then
        rm -f "$DEBUG_LOG"
    fi

    if [[ "$TV_CONNECTED" == true ]]; then
        sdb disconnect "$TV_SERIAL" >/dev/null 2>&1 || true
        TV_CONNECTED=false
        printf 'TV disconnessa da SDB.\n'
    fi
}
trap cleanup EXIT INT TERM

log() {
    printf '\n==> %s\n' "$1"
}

fail() {
    printf 'Errore: %s\n' "$1" >&2
    exit 1
}

for command_name in git node npm npx tizen sdb; do
    command -v "$command_name" >/dev/null 2>&1 || fail "comando non trovato: $command_name"
done

[[ -n "$BRANCH" ]] || fail "HEAD è detached: impossibile determinare il branch corrente"

NODE_MAJOR="$("$NODE_BIN" -p 'Number(process.versions.node.split(".")[0])')"
(( NODE_MAJOR >= 18 )) || fail "Node di sistema $($NODE_BIN --version) non supportato: installare Node 18 o successivo"

log "Configurazione"
printf 'Repository: %s\n' "$REPO"
printf 'Branch: %s\n' "$BRANCH"
printf 'Node: %s (%s)\n' "$NODE_BIN" "$("$NODE_BIN" --version)"
printf 'TV: %s\n' "$TV_SERIAL"
printf 'WGT: %s\n' "$WGT"

log "Build userscript"
(
    cd "$REPO/mods"
    npm run build
)

log "Build proxy service"
(
    cd "$REPO/service"
    npx rollup -c rollup.config.js
)

log "Build standalone service"
(
    cd "$REPO/standalone/service"
    "$NODE_BIN" build-service.js

    cp "$REPO/dist/userScript.js" "$REPO/standalone/service/dist/userScript.js"
    "$NODE_BIN" -e '
        const fs = require("fs");
        const bundlePath = process.argv[1];
        let bundle = fs.readFileSync(bundlePath, "utf8");
        const routeAnchor = "app.get(\047/tizentube/getState\047";
        const routeDeclaration = "app.get(\047/tizentube/userScript.js\047";
        const localRoute = "app.get(\047/tizentube/userScript.js\047, (req, res) => res.sendFile(__dirname + \047/userScript.js\047));\\n\\n";

        if (!bundle.includes(routeDeclaration)) {
            if (!bundle.includes(routeAnchor)) {
                throw new Error("Unable to find the standalone service route anchor.");
            }
            bundle = bundle.replace(routeAnchor, localRoute + routeAnchor);
        }

        bundle = bundle.replaceAll(
            "https://cdn.jsdelivr.net/npm/@foxreis/tizentube/dist/userScript.js",
            "http://127.0.0.1:8099/tizentube/userScript.js"
        );
        fs.writeFileSync(bundlePath, bundle);
    ' "$REPO/standalone/service/dist/index.js"
)

[[ -f "$REPO/standalone/service/dist/userScript.js" ]] || fail "userscript standalone non generato"
[[ -f "$REPO/standalone/service/dist/index.js" ]] || fail "servizio standalone non generato"

log "Creazione WGT firmato"
mkdir -p "$OUT_DIR"
tizen package -t wgt -s "$PROFILE" -o "$OUT_DIR" -- "$REPO/standalone"
[[ -f "$WGT" ]] || fail "WGT non generato: $WGT"

log "Connessione alla TV"
sdb connect "$TV_HOST:$TV_PORT"
TV_CONNECTED=true
sdb -s "$TV_SERIAL" wait-for-device

log "Installazione tramite Tizen CLI"
tizen install -n "$(basename "$WGT")" -s "$TV_SERIAL" -- "$OUT_DIR"

log "Chiusura dell'eventuale istanza attiva"
sdb -s "$TV_SERIAL" shell 0 app_launcher -k "$APP_ID" || true

log "Avvio in debug"
DEBUG_LOG="$(mktemp /private/tmp/tizentube-debug.XXXXXX)"
sdb -s "$TV_SERIAL" shell 0 debug "$APP_ID" >"$DEBUG_LOG" 2>&1 &
DEBUG_PID=$!

DEBUG_PORT=""
for ((attempt = 1; attempt <= 60; attempt++)); do
    DEBUG_PORT="$(sed -nE '/[Pp]ort:/{s/.*[Pp]ort:[[:space:]]*([0-9]{1,5}).*/\1/p;}' "$DEBUG_LOG" | tail -n 1)"
    if [[ "$DEBUG_PORT" =~ ^[0-9]+$ ]] && (( DEBUG_PORT >= 1 && DEBUG_PORT <= 65535 )); then
        break
    fi
    if ! kill -0 "$DEBUG_PID" 2>/dev/null; then
        cat "$DEBUG_LOG" >&2
        fail "il comando debug è terminato senza restituire una porta valida"
    fi
    sleep 1
done

if [[ ! "$DEBUG_PORT" =~ ^[0-9]+$ ]] || (( DEBUG_PORT < 1 || DEBUG_PORT > 65535 )); then
    cat "$DEBUG_LOG" >&2
    fail "porta debug non ricevuta entro 60 secondi"
fi

sleep 1
kill "$DEBUG_PID" 2>/dev/null || true
wait "$DEBUG_PID" 2>/dev/null || true
DEBUG_PID=""

log "Forward localhost:$LOCAL_DEBUG_PORT -> TV:$DEBUG_PORT"
sdb -s "$TV_SERIAL" forward --remove "tcp:$LOCAL_DEBUG_PORT" >/dev/null 2>&1 || true
sdb -s "$TV_SERIAL" forward "tcp:$LOCAL_DEBUG_PORT" "tcp:$DEBUG_PORT"
FORWARD_ACTIVE=true
sdb -s "$TV_SERIAL" forward --list

log "Debug pronto"
printf 'WGT: %s\n' "$WGT"
printf 'Inspector: http://127.0.0.1:%s\n' "$LOCAL_DEBUG_PORT"
printf 'Esegui ora i controlli sulla TV o tramite inspector.\n'
read -r -p "Premi Invio quando hai finito per chiudere app, forward e connessione SDB... "

log "Controlli terminati"
