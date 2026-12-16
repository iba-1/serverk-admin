#!/usr/bin/env bash
# =============================================================================
# install-k01-healthcheck.sh — installa k01-healthcheck.sh (avvisi memoria/PHP)
#
# Cosa installa:
#   /usr/local/sbin/k01-healthcheck.sh   lo script di controllo
#   /etc/cron.d/k01-healthcheck          lo esegue ogni minuto come root
#   /root/.k01-alert.env (mode 600)      destinatario, mittente, ping URL
#                                        Healthchecks.io, URL da sondare
#
# I valori arrivano da variabili d'ambiente o, se mancano, da prompt.
# Nessun valore va nel repo (è pubblico).
#
# Sicurezza:
#   - backup dei file che verrebbero sovrascritti + rollback.sh generato in
#     /root/k01-healthcheck-backup_<timestamp>/
#   - un /root/.k01-alert.env esistente NON viene toccato senza --reconfigure
#
# Uso:
#   bash install-k01-healthcheck.sh                 # interattivo
#   bash install-k01-healthcheck.sh --dry-run       # mostra cosa farebbe
#   ALERT_TO=... ALERT_FROM=... HC_PING_URL=https://hc-ping.com/<uuid> \
#   PROBE_URLS="https://sito1/pagina.php https://sito2/" \
#       bash install-k01-healthcheck.sh --yes       # non interattivo
#   bash install-k01-healthcheck.sh --reconfigure   # riscrive il file env
#
# Healthchecks.io: crea un check con Period 1 minuto e Grace 4 minuti, così
# avvisa se il server smette di dare notizie per 5 minuti.
# =============================================================================
set -euo pipefail

DRY_RUN=0 YES=0 RECONFIGURE=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --yes|-y) YES=1 ;;
        --reconfigure) RECONFIGURE=1 ;;
        -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
        *) echo "Opzione sconosciuta: $arg (usa --help)"; exit 1 ;;
    esac
done

# K01_ROOT serve solo ai test (installazione in un albero finto).
ROOT="${K01_ROOT:-}"
SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_SCRIPT="$SRC_DIR/k01-healthcheck.sh"
DST_SCRIPT="$ROOT/usr/local/sbin/k01-healthcheck.sh"
DST_CRON="$ROOT/etc/cron.d/k01-healthcheck"
DST_ENV="$ROOT/root/.k01-alert.env"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_DIR="$ROOT/root/k01-healthcheck-backup_${TIMESTAMP}"

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; BOLD='\033[1m'; NC='\033[0m'
ok()   { echo -e "${GREEN}  ✓ $1${NC}"; }
warn() { echo -e "${YELLOW}  ⚠ $1${NC}"; }
die()  { echo -e "${RED}  ✗ $1${NC}"; exit 1; }

echo -e "${BOLD}━━ Installazione k01-healthcheck ━━${NC}"
[[ $DRY_RUN -eq 1 ]] && echo -e "  ${YELLOW}Modalità DRY-RUN — nessuna modifica verrà applicata.${NC}"
[[ -n "$ROOT" || $EUID -eq 0 ]] || die "Devi eseguire come root"
[[ -f "$SRC_SCRIPT" ]] || die "Non trovo $SRC_SCRIPT: copia sul server l'intera cartella monitor/ del repo"
if [[ -z "$ROOT" ]]; then
    for c in curl flock /usr/sbin/sendmail; do
        command -v "$c" >/dev/null 2>&1 || die "Comando mancante: $c"
    done
fi

# -- Valori di configurazione ----------------------------------------------------

WRITE_ENV=1
if [[ -f "$DST_ENV" && $RECONFIGURE -eq 0 ]]; then
    WRITE_ENV=0
    ok "$DST_ENV esiste già: lo lascio com'è (usa --reconfigure per riscriverlo)"
fi

ask() {   # var, prompt
    local cur="${!1:-}"
    if [[ -z "$cur" && $YES -eq 0 && $DRY_RUN -eq 0 ]]; then
        read -rp "  $2: " cur
    fi
    printf -v "$1" '%s' "$cur"
}

EMAIL_RE='^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
URL_RE='^https?://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/?&=%+,-]*)?$'

if [[ $WRITE_ENV -eq 1 ]]; then
    ask ALERT_TO    "Email destinatario avvisi (ALERT_TO)"
    ask ALERT_FROM  "Email mittente (ALERT_FROM)"
    ask HC_PING_URL "Ping URL Healthchecks.io (HC_PING_URL, https://hc-ping.com/...)"
    ask PROBE_URLS  "2-3 URL di pagine PHP reali da sondare, separati da spazio (PROBE_URLS)"

    if [[ $DRY_RUN -eq 0 || -n "${ALERT_TO:-}" ]]; then
        for a in ${ALERT_TO//,/ }; do
            [[ "$a" =~ $EMAIL_RE ]] || die "ALERT_TO non valido: '$a'"
        done
        [[ -z "${ALERT_TO:-}" ]] && die "ALERT_TO è obbligatorio"
        [[ "${ALERT_FROM:-}" =~ $EMAIL_RE ]] || die "ALERT_FROM non valido: '${ALERT_FROM:-}'"
        [[ "${HC_PING_URL:-}" =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9._~/-]+$ ]] \
            || die "HC_PING_URL deve essere un URL https:// di Healthchecks.io"
        [[ -n "${PROBE_URLS:-}" ]] || die "PROBE_URLS è obbligatorio (almeno una pagina PHP)"
        for u in $PROBE_URLS; do
            [[ "$u" =~ $URL_RE ]] || die "PROBE_URLS: URL non valido o con caratteri non ammessi: '$u'"
        done
    fi
fi

# -- Piano -------------------------------------------------------------------------

echo ""
echo -e "${BOLD}Cosa farà:${NC}"
echo "  → backup dei file esistenti + rollback.sh in $BACKUP_DIR"
echo "  → copia k01-healthcheck.sh in $DST_SCRIPT"
echo "  → crea $DST_CRON (ogni minuto, come root)"
[[ $WRITE_ENV -eq 1 ]] && echo "  → scrive $DST_ENV (mode 600)"
if [[ $DRY_RUN -eq 1 ]]; then
    echo -e "  ${YELLOW}[DRY-RUN] Nessuna modifica.${NC}"
    exit 0
fi
if [[ $YES -eq 0 ]]; then
    read -rp "  Procedo? (y/N) " answer
    [[ "$answer" =~ ^[yY]$ ]] || { echo "Interrotto."; exit 0; }
fi

# -- Backup + rollback -----------------------------------------------------------------

umask 077
mkdir -p "$BACKUP_DIR"
{
    echo '#!/usr/bin/env bash'
    echo '# rollback.sh — annulla install-k01-healthcheck.sh. Generato automaticamente.'
    echo 'set -euo pipefail'
    echo 'B="$(cd "$(dirname "$0")" && pwd)"'
} > "$BACKUP_DIR/rollback.sh"
for f in "$DST_SCRIPT" "$DST_CRON" "$DST_ENV"; do
    name=$(basename "$f")
    if [[ -e "$f" ]]; then
        cp -a "$f" "$BACKUP_DIR/$name"
        printf 'cp -a "$B/%s" %q && echo "ripristinato %s"\n' "$name" "$f" "$f" >> "$BACKUP_DIR/rollback.sh"
    else
        printf 'rm -f %q && echo "rimosso %s"\n' "$f" "$f" >> "$BACKUP_DIR/rollback.sh"
    fi
done
chmod 700 "$BACKUP_DIR/rollback.sh"
ok "Backup e rollback: bash $BACKUP_DIR/rollback.sh"

# -- Installazione -----------------------------------------------------------------------

mkdir -p "$(dirname "$DST_SCRIPT")" "$(dirname "$DST_CRON")"
install -m 700 "$SRC_SCRIPT" "$DST_SCRIPT"
ok "Installato $DST_SCRIPT"

umask 022
printf '%s\n' \
    '# k01-healthcheck: avvisi memoria/PHP (serverk-admin/monitor). Log: journalctl -t k01-healthcheck' \
    'MAILTO=""' \
    '* * * * * root /usr/local/sbin/k01-healthcheck.sh >/dev/null 2>&1' > "$DST_CRON"
chmod 644 "$DST_CRON"
ok "Creato $DST_CRON"

if [[ $WRITE_ENV -eq 1 ]]; then
    umask 077
    tmp="$DST_ENV.tmp.$$"
    {
        echo "# k01-healthcheck — generato da install-k01-healthcheck.sh il $(date '+%Y-%m-%d %H:%M')"
        echo "# Contiene destinatari e il ping URL: NON copiarlo nel repo."
        printf 'ALERT_TO=%q\n' "$ALERT_TO"
        printf 'ALERT_FROM=%q\n' "$ALERT_FROM"
        printf 'HC_PING_URL=%q\n' "$HC_PING_URL"
        printf 'PROBE_URLS=%q\n' "$PROBE_URLS"
        echo "# Soglie opzionali (default):"
        echo "# MEM_AVAIL_MIN_PCT=10 SWAP_USED_MAX_PCT=50 LOAD1_MAX=<nproc*3> PHPCGI_MAX=<80% di MaxRequestWorkers, o 60>"
        echo "# PROBE_TIMEOUT=10 PROBE_FAILS=3 REMIND_MIN=30"
    } > "$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$DST_ENV"
    ok "Scritto $DST_ENV (mode 600)"
fi

# -- Prova -------------------------------------------------------------------------------

if [[ -z "$ROOT" ]]; then
    do_test=y
    [[ $YES -eq 0 ]] && read -rp "  Mando un'email di prova e un ping a Healthchecks? (Y/n) " do_test
    if [[ ! "$do_test" =~ ^[nN]$ ]]; then
        if "$DST_SCRIPT" --test; then
            ok "Prova inviata: controlla la casella e la pagina del check su Healthchecks.io"
        else
            warn "Prova fallita: controlla 'journalctl -t k01-healthcheck' e /var/log/maillog"
        fi
    fi
fi

echo ""
ok "Fatto. Su Healthchecks.io imposta il check con Period 1 min, Grace 4 min."
