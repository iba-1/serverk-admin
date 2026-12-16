#!/usr/bin/env bash
# =============================================================================
# k01-healthcheck.sh — avvisa quando il server va in crisi di memoria/PHP
#
# Gira ogni minuto da /etc/cron.d/k01-healthcheck (installato da
# install-k01-healthcheck.sh). Controlla:
#   - MemAvailable, swap usata, load a 1 minuto, numero di processi php-cgi
#   - probe HTTP di 2-3 pagine PHP reali (timeout 10 s; allarme dopo 3
#     fallimenti consecutivi)
#   - (se harden-06 è installato) che il master Apache sia nel cgroup
#     httpd.service, cioè dentro il limite di memoria
#   - eventi: processi uccisi da earlyoom o dal limite memoria del cgroup Apache
#
# Avvisi via email (sendmail/exim locale) con stato: un'email all'inizio,
# un promemoria ogni 30 minuti, un'email "risolto". Niente raffiche.
# Ping Healthchecks.io a ogni giro (/fail se c'è un problema): se il server
# è troppo lento anche per mandare email, Healthchecks avvisa da fuori.
#
# Configurazione e segreti SOLO in /root/.k01-alert.env (mode 600), mai nel
# repo (pubblico). Esempio: monitor/k01-alert.env.example
#
# Uso:
#   k01-healthcheck.sh           # un giro di controlli (da cron)
#   k01-healthcheck.sh --test    # manda un'email di prova + ping Healthchecks
#
# Exit: 0 giro completato (anche con problemi rilevati), 2 configurazione
# mancante o insicura, 1 --test fallito.
# Le variabili K01_* servono ai test (tests/healthcheck) per simulare il sistema.
# =============================================================================
set -euo pipefail

ENV_FILE="${K01_ENV_FILE:-/root/.k01-alert.env}"
STATE_DIR="${K01_STATE_DIR:-/var/lib/k01-healthcheck}"
PROC_MEMINFO="${K01_PROC_MEMINFO:-/proc/meminfo}"
PROC_LOADAVG="${K01_PROC_LOADAVG:-/proc/loadavg}"
PROC_ROOT="${K01_PROC_ROOT:-/proc}"
MAIL_CMD="${K01_MAIL_CMD:-/usr/sbin/sendmail -t -oi}"
GUARD_DROPIN="${K01_GUARD_DROPIN:-/etc/systemd/system/httpd.service.d/k01-memory-guard.conf}"
HTTPD_PIDFILE="${K01_HTTPD_PIDFILE:-/run/apache2/httpd.pid}"
HTTPD_CONF="${K01_HTTPD_CONF:-/etc/apache2/conf/httpd.conf}"
if [[ -n "${K01_HTTPD_MEMCG_DIR:-}" ]]; then
    HTTPD_MEMCG_DIR="$K01_HTTPD_MEMCG_DIR"
elif [[ -d /sys/fs/cgroup/memory/system.slice/httpd.service ]]; then
    HTTPD_MEMCG_DIR=/sys/fs/cgroup/memory/system.slice/httpd.service   # cgroup v1
else
    HTTPD_MEMCG_DIR=/sys/fs/cgroup/system.slice/httpd.service          # cgroup v2
fi
NOW="${K01_NOW:-$(date +%s)}"
HOST="$(hostname -s 2>/dev/null || echo server)"

MODE=run
case "${1:-}" in
    "") ;;
    --test) MODE="test" ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "Opzione sconosciuta: $1 (usa --help)" >&2; exit 2 ;;
esac

log() {
    echo "$1"
    command -v logger >/dev/null 2>&1 && logger -t k01-healthcheck -- "$1" 2>/dev/null || true
}
fatal_config() { log "ERRORE CONFIGURAZIONE: $1"; exit 2; }

# -- Configurazione -----------------------------------------------------------

[[ -f "$ENV_FILE" ]] || fatal_config "$ENV_FILE non trovato (crealo con install-k01-healthcheck.sh)"
read -r env_uid env_mode < <(stat -c '%u %a' "$ENV_FILE")
if [[ "$env_uid" != "$EUID" ]] || (( 8#$env_mode & 8#077 )); then
    fatal_config "$ENV_FILE ha permessi insicuri (owner uid $env_uid, mode $env_mode): serve owner $EUID e mode 600"
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

[[ -n "${ALERT_TO:-}" ]] || fatal_config "ALERT_TO mancante in $ENV_FILE"
ALERT_FROM="${ALERT_FROM:-root@$(hostname -f 2>/dev/null || echo localhost)}"
HC_PING_URL="${HC_PING_URL:-}"
PROBE_URLS="${PROBE_URLS:-}"
PROBE_TIMEOUT="${PROBE_TIMEOUT:-10}"
PROBE_FAILS="${PROBE_FAILS:-3}"
MEM_AVAIL_MIN_PCT="${MEM_AVAIL_MIN_PCT:-10}"
SWAP_USED_MAX_PCT="${SWAP_USED_MAX_PCT:-50}"
LOAD1_MAX="${LOAD1_MAX:-$(( $(nproc 2>/dev/null || echo 6) * 3 ))}"
# Default: 80% di MaxRequestWorkers (con harden-06: 75 -> 60), altrimenti 60.
# Con il guard i php-cgi non superano i worker: oltre l'80% Apache è saturo.
if [[ -z "${PHPCGI_MAX:-}" ]]; then
    mrw=$(awk '$1 == "MaxRequestWorkers" {v = $2} END {print v}' "$HTTPD_CONF" 2>/dev/null || true)
    if [[ "$mrw" =~ ^[0-9]+$ ]]; then PHPCGI_MAX=$(( mrw * 80 / 100 )); else PHPCGI_MAX=60; fi
fi
REMIND_MIN="${REMIND_MIN:-30}"
set -f   # gli URL in PROBE_URLS contengono ? e [ ]: niente espansione dei glob

# -- Lock: un solo giro alla volta (sotto carico cron potrebbe accavallarli) --

mkdir -p "$STATE_DIR"
chmod 700 "$STATE_DIR"
exec 9>"$STATE_DIR/lock"
if ! flock -n 9; then
    exit 0
fi

# -- Stato (key=value, letto senza source) -----------------------------------

STATE_FILE="$STATE_DIR/state"
declare -A ST=()
if [[ -f "$STATE_FILE" ]]; then
    while IFS='=' read -r k v; do
        [[ "$k" =~ ^[a-z0-9_]+$ ]] && ST[$k]="$v"
    done < "$STATE_FILE"
fi
save_state() {
    local tmp="$STATE_FILE.tmp" k
    : > "$tmp"
    for k in "${!ST[@]}"; do printf '%s=%s\n' "$k" "${ST[$k]}" >> "$tmp"; done
    mv -f "$tmp" "$STATE_FILE"
}

# -- Canali di avviso -----------------------------------------------------------

send_mail() {   # subject, body
    local msg
    msg="From: $ALERT_FROM
To: $ALERT_TO
Subject: [k01 $HOST] $1
Date: $(LC_ALL=C date -R)
MIME-Version: 1.0
Content-Type: text/plain; charset=UTF-8
Content-Transfer-Encoding: 8bit

$2
"
    # shellcheck disable=SC2086
    if printf '%s' "$msg" | $MAIL_CMD; then
        log "email inviata: $1"
        return 0
    fi
    log "ATTENZIONE: invio email fallito ($1) — riprovo al prossimo giro"
    return 1
}

hc_ping() {   # suffix ("" or "/fail"), body
    [[ -n "$HC_PING_URL" ]] || return 0
    if ! curl -fsS -m 10 --retry 2 --retry-max-time 20 -o /dev/null \
            --data-raw "$2" "${HC_PING_URL}$1" 2>/dev/null; then
        log "ATTENZIONE: ping Healthchecks fallito (${1:-ok})"
    fi
}

# -- Snapshot del sistema -----------------------------------------------------------

meminfo() { awk -v k="$1:" '$1==k {print $2; exit}' "$PROC_MEMINFO"; }
MEM_TOTAL=$(meminfo MemTotal); MEM_AVAIL=$(meminfo MemAvailable)
SWAP_TOTAL=$(meminfo SwapTotal); SWAP_FREE=$(meminfo SwapFree)
MEM_AVAIL_PCT=$(( MEM_AVAIL * 100 / MEM_TOTAL ))
SWAP_USED_PCT=0
(( SWAP_TOTAL > 0 )) && SWAP_USED_PCT=$(( (SWAP_TOTAL - SWAP_FREE) * 100 / SWAP_TOTAL ))
LOAD1=$(awk '{print $1}' "$PROC_LOADAVG")
PHPCGI=$(pgrep -c -x php-cgi 2>/dev/null || true); PHPCGI=${PHPCGI:-0}

snapshot() {
    echo "Ora:            $(date -d "@$NOW" '+%Y-%m-%d %H:%M:%S %Z')"
    echo "MemAvailable:   $(( MEM_AVAIL / 1024 )) MB su $(( MEM_TOTAL / 1024 )) MB (${MEM_AVAIL_PCT}%)"
    echo "Swap usata:     $(( (SWAP_TOTAL - SWAP_FREE) / 1024 )) MB su $(( SWAP_TOTAL / 1024 )) MB (${SWAP_USED_PCT}%)"
    echo "Load 1 min:     $LOAD1"
    echo "php-cgi:        $PHPCGI processi"
    echo ""
    echo "Processi con più memoria (RSS KB):"
    ps -eo rss=,user=,comm= --sort=-rss 2>/dev/null | head -8 | sed 's/^/  /' || true
}

# -- Controlli --------------------------------------------------------------------

PROBLEMS=()
(( MEM_AVAIL_PCT < MEM_AVAIL_MIN_PCT )) && \
    PROBLEMS+=("MemAvailable ${MEM_AVAIL_PCT}% (soglia ${MEM_AVAIL_MIN_PCT}%)")
(( SWAP_USED_PCT > SWAP_USED_MAX_PCT )) && \
    PROBLEMS+=("Swap usata ${SWAP_USED_PCT}% (soglia ${SWAP_USED_MAX_PCT}%)")
awk -v l="$LOAD1" -v m="$LOAD1_MAX" 'BEGIN{exit !(l > m)}' && \
    PROBLEMS+=("Load 1 min $LOAD1 (soglia $LOAD1_MAX)")
(( PHPCGI > PHPCGI_MAX )) && \
    PROBLEMS+=("php-cgi: $PHPCGI processi (soglia $PHPCGI_MAX)")

# Contatori dei soli URL configurati ora (un URL tolto dalla config non resta in stato)
declare -A PREV_PROBE=()
for k in "${!ST[@]}"; do
    [[ "$k" == probe_* ]] || continue
    PREV_PROBE[$k]="${ST[$k]}"; unset "ST[$k]"
done
for url in $PROBE_URLS; do
    key="probe_$(printf '%s' "$url" | cksum | awk '{print $1}')"
    rc=0
    # -L: segue fino a 3 redirect; conta solo la risposta finale, che deve essere 2xx
    # (un sito che rimanda a una pagina di errore o di login non è "sano").
    code=$(curl -sS -L --max-redirs 3 -o /dev/null -w '%{http_code}' -m "$PROBE_TIMEOUT" "$url" 2>/dev/null) || rc=$?
    why=""
    case "$rc" in
        0)  [[ "$code" =~ ^2 ]] || why="HTTP $code" ;;
        47) why="troppi redirect" ;;
        6)  why="DNS: host non risolto" ;;
        7)  why="connessione rifiutata" ;;
        28) why="timeout dopo ${PROBE_TIMEOUT}s" ;;
        *)  why="errore curl $rc" ;;
    esac
    if [[ -z "$why" ]]; then
        ST[$key]=0
    else
        ST[$key]=$(( ${PREV_PROBE[$key]:-0} + 1 ))
        (( ST[$key] >= PROBE_FAILS )) && \
            PROBLEMS+=("Probe $url: $why (${ST[$key]} fallimenti consecutivi)")
    fi
done

# Nel cgroup di MEMORIA di httpd.service? Se c'è la riga del controller memory
# (cgroup v1, legacy o hybrid) decide solo quella: in hybrid la riga "0::" segue
# systemd, non la memoria. La riga "0::" vale solo in v2 puro.
in_httpd_cgroup() {
    awk -F: '$2 ~ /(^|,)memory(,|$)/ {m=1; if ($3 ~ /\/httpd\.service$/) f=1}
             $1 == "0" && $3 ~ /\/httpd\.service$/ {u=1}
             END {exit !(m ? f : u)}' "$1"
}
if [[ -f "$GUARD_DROPIN" ]]; then
    pid=$(cat "$HTTPD_PIDFILE" 2>/dev/null || true)
    if [[ -z "$pid" || ! -r "$PROC_ROOT/$pid/cgroup" ]]; then
        PROBLEMS+=("Apache: PID file $HTTPD_PIDFILE assente o processo non trovato")
    elif ! in_httpd_cgroup "$PROC_ROOT/$pid/cgroup"; then
        PROBLEMS+=("Apache (PID $pid) fuori dal cgroup httpd.service: il limite di memoria non si applica. Riavviare con: systemctl restart httpd")
    fi
    escaped=""
    for p in $(pgrep -x php-cgi 2>/dev/null || true); do
        [[ -r "$PROC_ROOT/$p/cgroup" ]] || continue   # processo già terminato
        in_httpd_cgroup "$PROC_ROOT/$p/cgroup" || escaped+=" $p"
    done
    [[ -z "$escaped" ]] || \
        PROBLEMS+=("php-cgi fuori dal cgroup httpd.service (PID$escaped): non sono coperti dal limite di memoria")
fi

# -- Eventi una tantum: kill di earlyoom e del limite memoria del cgroup ----------

# Durante un'ondata lunga questi eventi si ripetono ogni minuto: si contano a
# ogni giro e si manda al massimo un'email ogni REMIND_MIN con il totale.
event_due() { (( NOW - ${ST[$1]:-0} >= REMIND_MIN * 60 )); }

if [[ "$MODE" == run ]] && command -v journalctl >/dev/null 2>&1; then
    since="${ST[journal_since]:-$(( NOW - 120 ))}"
    kills=$(journalctl -u earlyoom --since "@$since" --until "@$NOW" -o cat --no-pager -q 2>/dev/null \
        | grep -E 'sending SIG[A-Z]+ to process' || true)   # non le righe di avvio con le soglie
    ST[journal_since]=$NOW
    pending_file="$STATE_DIR/earlyoom.pending"
    if [[ -n "$kills" ]]; then
        ST[eo_pending]=$(( ${ST[eo_pending]:-0} + $(grep -c . <<<"$kills") ))
        { cat "$pending_file" 2>/dev/null || true; echo "$kills"; } | tail -20 > "$pending_file.tmp"
        mv -f "$pending_file.tmp" "$pending_file"
    fi
    n=${ST[eo_pending]:-0}
    if (( n > 0 )) && event_due eo_last && send_mail "earlyoom ha terminato $n processi" \
"earlyoom è intervenuto perché RAM e swap erano quasi esaurite: $n processi terminati dall'ultima email.
Ultimi interventi:

$(cat "$pending_file" 2>/dev/null)

$(snapshot)"; then
        ST[eo_pending]=0; ST[eo_last]=$NOW; rm -f "$pending_file"
    fi
fi

oom_kill=""
for f in "$HTTPD_MEMCG_DIR/memory.oom_control" "$HTTPD_MEMCG_DIR/memory.events"; do
    if [[ -r "$f" ]]; then oom_kill=$(awk '$1=="oom_kill"{print $2}' "$f"); break; fi
done
if [[ "$MODE" == run && -n "$oom_kill" ]]; then
    prev="${ST[oom_kill]:-}"
    if [[ -n "$prev" ]] && (( oom_kill > prev )); then
        ST[oom_pending]=$(( ${ST[oom_pending]:-0} + oom_kill - prev ))
    fi
    ST[oom_kill]=$oom_kill   # contatore sempre aggiornato (se Apache riparte riparte da 0)
    n=${ST[oom_pending]:-0}
    if (( n > 0 )) && event_due oom_last && send_mail "limite memoria Apache raggiunto" \
"Il limite di memoria del cgroup httpd.service è stato raggiunto: il kernel ha terminato $n processi dentro Apache (di solito php-cgi) dall'ultima email. Gli altri servizi non sono stati toccati.

$(snapshot)"; then
        ST[oom_pending]=0; ST[oom_last]=$NOW
    fi
fi

# -- Modalità test ---------------------------------------------------------------------

if [[ "$MODE" == test ]]; then
    rc=0
    send_mail "TEST avvisi" "Email di prova di k01-healthcheck: il canale email funziona.

$(snapshot)" || rc=1
    hc_ping "" "k01-healthcheck --test"
    exit $rc
fi

# -- Macchina a stati: inizio -> promemoria ogni REMIND_MIN -> risolto ------------------

status="${ST[status]:-ok}"
if (( ${#PROBLEMS[@]} > 0 )); then
    list=$(printf -- '- %s\n' "${PROBLEMS[@]}")
    body="$list

$(snapshot)"
    if [[ "$status" != alert ]]; then
        if send_mail "ALLARME: ${PROBLEMS[0]}" "Problema rilevato:
$body"; then
            ST[status]=alert; ST[since]=$NOW; ST[last_sent]=$NOW
        fi
    elif (( NOW - ${ST[last_sent]:-0} >= REMIND_MIN * 60 )); then
        mins=$(( (NOW - ${ST[since]:-$NOW}) / 60 ))
        if send_mail "PROMEMORIA (da $mins min): ${PROBLEMS[0]}" "Problema ancora in corso da $mins minuti:
$body"; then
            ST[last_sent]=$NOW
        fi
    fi
    # Healthchecks.io è un servizio esterno: niente URL dei clienti, solo "#n".
    hc_list="$list"; n=0
    for url in $PROBE_URLS; do n=$((n + 1)); hc_list=${hc_list//"$url"/"#$n"}; done
    hc_ping "/fail" "$hc_list"
else
    if [[ "$status" == alert ]]; then
        mins=$(( (NOW - ${ST[since]:-$NOW}) / 60 ))
        if send_mail "RISOLTO dopo $mins min" "Tutti i controlli sono tornati nella norma.

$(snapshot)"; then
            ST[status]=ok
        fi
    else
        ST[status]=ok
    fi
    hc_ping "" "ok"
fi

save_state
exit 0
