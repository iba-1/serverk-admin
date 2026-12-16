#!/usr/bin/env bash
# =============================================================================
# harden-06-memory-guard.sh
# Contiene un'ondata di richieste PHP (CGI) prima che esaurisca la RAM.
#
# Contesto: incidente del 15/12/2026 — un'ondata di bot su siti legacy ha
# generato ~900 php-cgi (≈7 GB): 8 ore di server inutilizzabile, OOM killer
# arrivato dopo 5 ore e che ha ucciso anche MariaDB, DNS, lfd.
# Causa: PHP gira come CGI sotto nobody, nessun limite di concorrenza o memoria.
#
# Cosa fa (fasi interattive, ognuna con conferma):
#   1. Apache (via cPanel, così gli aggiornamenti non lo annullano):
#        Timeout 300 → 60, MaxRequestWorkers dimensionato sulla RAM,
#        RLimitMEM/RLimitCPU per i CGI  → Cpanel::EA4::Conf (ea4.conf)
#        CGIDScriptTimeout 60           → include EA4 pre_virtualhost_global.conf
#      poi /scripts/rebuildhttpdconf, httpd -t, restart.
#   2. systemd drop-in per httpd.service: MemoryLimit (cgroup v1, systemd 239)
#      su Apache e tutti i figli (php-cgi): un'ondata viene uccisa DENTRO il
#      box di Apache e non affama MariaDB, Exim, DNS, SSH.
#   3. earlyoom (EPEL): se RAM e swap scendono sotto ~10% uccide prima i
#      php-cgi e mai mariadbd, sshd, exim, dovecot, pdns, cpsrvd, lfd.
#
# Sicurezza (come harden-01..05):
#   - --dry-run mostra tutto senza toccare nulla
#   - backup completo prima di ogni modifica + rollback.sh generato in
#     /root/harden-06-backup_<timestamp>/
#   - httpd -t prima di ogni restart; se fallisce ripristina da solo
#
# Uso:
#   bash harden-06-memory-guard.sh --dry-run        # anteprima
#   bash harden-06-memory-guard.sh                  # interattivo
#   bash harden-06-memory-guard.sh --yes            # tutte le fasi senza chiedere
#   bash harden-06-memory-guard.sh --verify         # solo verifica (anche giorni dopo)
#   HTTPD_MEMORY_LIMIT_MB=4608 bash harden-06-memory-guard.sh
#
# Riferimenti cPanel:
#   https://api.docs.cpanel.net/guides/guide-to-perl/guide-to-perl-in-cpanel-apache-configuration/
#   https://docs.cpanel.net/whm/service-configuration/global-configuration/
#   https://docs.cpanel.net/whm/service-configuration/include-editor/
# =============================================================================
set -euo pipefail

DRY_RUN=0 YES=0 VERIFY_ONLY=0
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=1 ;;
        --verify) VERIFY_ONLY=1 ;;
        --yes|-y) YES=1 ;;
        -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
        *) echo "Opzione sconosciuta: $arg (usa --help)"; exit 1 ;;
    esac
done

# -- Config (tutto sovrascrivibile da variabili d'ambiente) ---------------------

HTTPD_MEMORY_LIMIT_MB="${HTTPD_MEMORY_LIMIT_MB:-5120}"   # ≈5 GB su 8: resta RAM per DB/mail/DNS
APACHE_BASE_MB="${APACHE_BASE_MB:-512}"                  # Apache stesso (processi httpd, cgid)
PHP_RSS_MB="${PHP_RSS_MB:-50}"                           # php-cgi medio misurato il 15/12
THREADS_PER_CHILD="${THREADS_PER_CHILD:-25}"             # default EA4 mpm_event
APACHE_TIMEOUT="${APACHE_TIMEOUT:-60}"
CGID_SCRIPT_TIMEOUT="${CGID_SCRIPT_TIMEOUT:-60}"
RLIMIT_MEM_SOFT_MB="${RLIMIT_MEM_SOFT_MB:-768}"          # per singolo processo CGI (spazio virtuale)
RLIMIT_MEM_HARD_MB="${RLIMIT_MEM_HARD_MB:-1024}"
RLIMIT_CPU_SOFT="${RLIMIT_CPU_SOFT:-60}"                 # secondi di CPU per processo CGI
RLIMIT_CPU_HARD="${RLIMIT_CPU_HARD:-120}"
EARLYOOM_MEM_PCT="${EARLYOOM_MEM_PCT:-10}"
EARLYOOM_SWAP_PCT="${EARLYOOM_SWAP_PCT:-10}"
EARLYOOM_PREFER='^php-cgi$'
EARLYOOM_AVOID='^(mariadbd|mysqld|sshd|exim|dovecot|pdns_server|cpsrvd|lfd|systemd|httpd|crond|chkservd|tailwatchd|init)'

# MaxRequestWorkers: quante richieste PHP stanno nel limite del cgroup,
# arrotondato per difetto a un multiplo di ThreadsPerChild (minimo uno).
if [[ -z "${MAX_REQUEST_WORKERS:-}" ]]; then
    MAX_REQUEST_WORKERS=$(( (HTTPD_MEMORY_LIMIT_MB - APACHE_BASE_MB) / PHP_RSS_MB / THREADS_PER_CHILD * THREADS_PER_CHILD ))
    (( MAX_REQUEST_WORKERS >= THREADS_PER_CHILD )) || MAX_REQUEST_WORKERS=$THREADS_PER_CHILD
fi

EA4_CONF=/etc/cpanel/ea4/ea4.conf
CPANEL_PERL=/usr/local/cpanel/3rdparty/bin/perl
REBUILD=/scripts/rebuildhttpdconf
HTTPD_CONF=/etc/apache2/conf/httpd.conf
INCLUDE_FILE=/etc/apache2/conf.d/includes/pre_virtualhost_global.conf
HTTPD_PIDFILE=/run/apache2/httpd.pid
DROPIN_DIR=/etc/systemd/system/httpd.service.d
DROPIN="$DROPIN_DIR/k01-memory-guard.conf"
EARLYOOM_DEFAULTS=/etc/default/earlyoom
MARK=k01-memory-guard

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
BACKUP_DIR="/root/harden-06-backup_${TIMESTAMP}_$$"   # $$: due run nello stesso secondo non condividono il backup
LOG_FILE="/root/harden-06-memory-guard_${TIMESTAMP}.log"
[[ $DRY_RUN -eq 1 || $VERIFY_ONLY -eq 1 ]] && LOG_FILE=/dev/null
VERIFY_PHP_WAIT="${VERIFY_PHP_WAIT:-30}"   # secondi di attesa per vedere almeno un php-cgi

LIMIT_BYTES=$(( HTTPD_MEMORY_LIMIT_MB * 1048576 ))
RLIMIT_MEM_SOFT=$(( RLIMIT_MEM_SOFT_MB * 1048576 ))
RLIMIT_MEM_HARD=$(( RLIMIT_MEM_HARD_MB * 1048576 ))
if (( RLIMIT_MEM_SOFT_MB > RLIMIT_MEM_HARD_MB || RLIMIT_CPU_SOFT > RLIMIT_CPU_HARD )); then
    echo "RLIMIT_*_SOFT deve essere <= RLIMIT_*_HARD"; exit 1
fi

# -- UI (stesso stile di harden-01) ------------------------------------------------

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'
BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'

log()  { local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"; echo -e "$msg" >> "$LOG_FILE"; echo -e "$msg"; }
info() { echo -e "${CYAN}  ▸ $1${NC}"; }
ok()   { log "${GREEN}  ✓ $1${NC}"; }
warn() { log "${YELLOW}  ⚠ $1${NC}"; }
die()  { log "${RED}  ✗ FATAL: $1${NC}"; exit 1; }

banner() {
    echo ""
    echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    echo -e "${BOLD}  $1${NC}"
    echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}
phase_header() { echo ""; echo -e "${BOLD}── Fase $1: $2 ──${NC}"; }
will_do() {
    echo -e "${DIM}  Cosa farà:${NC}"
    while [[ $# -gt 0 ]]; do echo -e "    ${DIM}→${NC} $1"; shift; done
}
undo_hint() {
    echo -e "  ${CYAN}↩ Undo questa fase:${NC}"
    while [[ $# -gt 0 ]]; do echo -e "    ${CYAN}$ $1${NC}"; shift; done
}
confirm_phase() {
    if [[ $DRY_RUN -eq 1 ]]; then
        echo -e "  ${YELLOW}[DRY-RUN] Saltato — nessuna modifica.${NC}"
        return 1
    fi
    [[ $YES -eq 1 ]] && return 0
    echo ""
    read -rp "  Procedo? (y/N/q=quit) " answer
    case "$answer" in
        y|Y) return 0 ;;
        q|Q) log "Interrotto dall'utente."; exit 0 ;;
        *)   log "Fase saltata dall'utente."; return 1 ;;
    esac
}

# -- Helper -----------------------------------------------------------------------------

ea4_get() {   # attr... -> "attr=value" per riga
    "$CPANEL_PERL" -I/usr/local/cpanel -MCpanel::EA4::Conf -e '
        my $c = Cpanel::EA4::Conf->instance;
        print "$_=", ($c->$_ // ""), "\n" for @ARGV;' "$@"
}
ea4_set() {   # attr value attr value ...
    "$CPANEL_PERL" -I/usr/local/cpanel -MCpanel::EA4::Conf -e '
        my $c = Cpanel::EA4::Conf->instance;
        my %v = @ARGV;
        $c->$_($v{$_}) for sort keys %v;
        $c->save;' "$@"
}
conf_has() {  # directive value -> la riga esiste nel httpd.conf generato
    grep -Eq "^[[:space:]]*$1[[:space:]]+$2[[:space:]]*$" "$HTTPD_CONF"
}
memcg_dir() {
    if [[ -d /sys/fs/cgroup/memory ]]; then
        echo /sys/fs/cgroup/memory/system.slice/httpd.service
    else
        echo /sys/fs/cgroup/system.slice/httpd.service
    fi
}
in_httpd_cgroup() {   # pid
    awk -F: '($2 ~ /(^|,)memory(,|$)/ || $1 == "0") && $3 ~ /\/httpd\.service$/ {f=1} END{exit !f}' \
        "/proc/$1/cgroup" 2>/dev/null
}
restore_apache_from_backup() {
    warn "Ripristino ea4.conf e include dal backup..."
    cp -a "$BACKUP_DIR/ea4.conf" "$EA4_CONF"
    if [[ -f "$BACKUP_DIR/include.conf" ]]; then cp -a "$BACKUP_DIR/include.conf" "$INCLUDE_FILE"; else rm -f "$INCLUDE_FILE"; fi
    "$REBUILD" >/dev/null 2>&1 || true
    httpd -t && systemctl restart httpd || true
}

# -- Verifica del contenimento (fase 2, fase 4 e --verify) ------------------------

VERIFY_FAILS=0
vfail() { log "${RED}  ✗ VERIFICA: $1${NC}"; VERIFY_FAILS=$((VERIFY_FAILS + 1)); }

# Limite del cgroup letto dal kernel (v1: memory.limit_in_bytes) e appartenenza
# al cgroup del master Apache e di TUTTI i suoi discendenti (cgid, php-cgi...).
verify_cgroup() {
    local want d f lim master p outside="" n=0
    [[ -f "$DROPIN" ]] || vfail "drop-in $DROPIN mancante"
    want=$(systemctl show httpd -p MemoryLimit --value)
    [[ "$want" =~ ^[0-9]+$ ]] || vfail "MemoryLimit di httpd.service = '$want': nessun limite attivo"
    d=$(memcg_dir)
    if [[ -d /sys/fs/cgroup/memory ]]; then f="$d/memory.limit_in_bytes"; else f="$d/memory.max"; fi
    if ! lim=$(cat "$f" 2>/dev/null); then
        vfail "$f non leggibile: il cgroup di memoria di Apache non esiste"
    elif [[ "$lim" != "$want" ]]; then
        vfail "$f = $lim, atteso $want: il kernel non applica il limite"
    else
        ok "$f = $(( lim / 1048576 )) MB"
    fi
    if [[ -r "$d/memory.memsw.limit_in_bytes" ]]; then
        local sw; sw=$(cat "$d/memory.memsw.limit_in_bytes")
        if [[ "$sw" == "$lim" ]]; then ok "memory.memsw.limit_in_bytes = limite (niente swap per Apache)"
        else warn "memory.memsw.limit_in_bytes = $sw (≠ limite): Apache può usare swap"; fi
    elif [[ -d /sys/fs/cgroup/memory ]]; then
        warn "memory.memsw.limit_in_bytes assente (kernel senza swap accounting, opzione di boot swapaccount=1):"
        warn "  oltre il limite Apache può andare in swap invece di essere terminato; earlyoom resta come rete"
    fi
    master=$(cat "$HTTPD_PIDFILE" 2>/dev/null || true)
    if [[ -z "$master" ]] || ! in_httpd_cgroup "$master"; then
        vfail "master Apache (PID ${master:-?}) NON è nel cgroup httpd.service: il limite non si applica"
        return
    fi
    declare -A kids=()
    while read -r p pp; do kids[$pp]+=" $p"; done < <(ps -eo pid=,ppid=)
    local queue=("$master")
    while (( ${#queue[@]} )); do
        p=${queue[0]}; queue=("${queue[@]:1}")
        for c in ${kids[$p]:-}; do
            queue+=("$c"); n=$((n + 1))
            [[ -r "/proc/$c/cgroup" ]] || continue
            in_httpd_cgroup "$c" || outside+=" $c($(cat "/proc/$c/comm" 2>/dev/null))"
        done
    done
    if [[ -n "$outside" ]]; then vfail "processi figli di Apache fuori dal cgroup:$outside"
    else ok "master Apache ($master) e i suoi $n discendenti sono in httpd.service"; fi
}

# php-cgi: nascono solo durante le richieste, quindi si aspetta di vederne
# almeno uno; ognuno deve stare nel cgroup di Apache.
verify_php_cgi() {
    local seen=0 outside="" p i
    for (( i = 0; i < VERIFY_PHP_WAIT; i++ )); do
        for p in $(pgrep -x php-cgi || true); do
            [[ -r "/proc/$p/cgroup" ]] || continue
            seen=$((seen + 1))
            in_httpd_cgroup "$p" || [[ " $outside " == *" $p "* ]] || outside+=" $p"
        done
        (( seen > 0 )) && break
        sleep 1
    done
    if [[ -n "$outside" ]]; then
        vfail "php-cgi fuori dal cgroup httpd.service (PID$outside): non coperti dal limite"
    elif (( seen > 0 )); then
        ok "php-cgi visti: $seen, tutti nel cgroup httpd.service"
    else
        warn "Nessun php-cgi in esecuzione in ${VERIFY_PHP_WAIT}s: non verificato ora (k01-healthcheck lo controlla ogni minuto)"
    fi
}

verify_guard() {
    VERIFY_FAILS=0
    httpd -t >/dev/null 2>&1 && ok "httpd -t: Syntax OK" || vfail "httpd -t fallisce"
    systemctl is-active -q httpd && ok "httpd attivo" || vfail "httpd non attivo"
    verify_cgroup
    verify_php_cgi
    if rpm -q earlyoom >/dev/null 2>&1; then
        systemctl is-active -q earlyoom && ok "earlyoom attivo" || vfail "earlyoom installato ma non attivo"
    else
        warn "earlyoom non installato"
    fi
    return $(( VERIFY_FAILS > 0 ))
}

# =============================================================================
# MAIN
# =============================================================================

banner "harden-06: memory guard per Apache/PHP (avvisa, contieni, recupera)"
[[ $DRY_RUN -eq 1 ]] && echo -e "  ${YELLOW}Modalità DRY-RUN — nessuna modifica verrà applicata.${NC}"
log "Log file: $LOG_FILE"

# -- Pre-flight -----------------------------------------------------------------------

echo ""
echo -e "${BOLD}Pre-flight checks:${NC}"
[[ $EUID -eq 0 ]] || die "Devi eseguire come root"
ok "Root: sì"
[[ -d /usr/local/cpanel && -x "$CPANEL_PERL" ]] || die "cPanel non trovato — script pensato per server cPanel/EA4"
ok "cPanel: trovato"
[[ -f "$EA4_CONF" ]] || die "$EA4_CONF non trovato (EA4 richiesto)"
[[ -x "$REBUILD" ]] || die "$REBUILD non trovato"
systemctl cat httpd >/dev/null 2>&1 || die "httpd.service non trovato in systemd"
ok "httpd.service: $(systemctl show httpd -p Type --value), PIDFile $(systemctl show httpd -p PIDFile --value)"
CG_TYPE=$(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo "?")
if [[ "$CG_TYPE" == cgroup2fs ]]; then CG_VER=v2; else CG_VER=v1; fi
ok "cgroup: $CG_VER ($CG_TYPE), $(systemctl --version | head -1)"
command -v httpd >/dev/null || die "httpd non nel PATH"
if httpd -M 2>/dev/null | grep -q cgid_module; then ok "mod_cgid: caricato"; else warn "mod_cgid non caricato: CGIDScriptTimeout non avrà effetto"; fi

MEM_TOTAL_MB=$(( $(awk '/^MemTotal/{print $2}' /proc/meminfo) / 1024 ))
(( HTTPD_MEMORY_LIMIT_MB < MEM_TOTAL_MB )) || die "HTTPD_MEMORY_LIMIT_MB=$HTTPD_MEMORY_LIMIT_MB >= RAM totale ($MEM_TOTAL_MB MB)"

if [[ $VERIFY_ONLY -eq 1 ]]; then
    phase_header V "Verifica del memory guard"
    if verify_guard; then ok "Memory guard attivo e verificato"; exit 0; fi
    die "Verifica fallita: $VERIFY_FAILS problemi (vedi sopra)"
fi

echo ""
echo -e "${BOLD}Stato attuale:${NC}"
prev_backup=$(ls -d /root/harden-06-backup_* 2>/dev/null | head -1 || true)
[[ -n "$prev_backup" ]] && warn "Esiste già $prev_backup: per tornare allo stato originale usa il rollback.sh del backup PIÙ VECCHIO"
CUR=$(ea4_get timeout maxrequestworkers serverlimit rlimit_mem_soft rlimit_mem_hard rlimit_cpu_soft rlimit_cpu_hard)
echo "$CUR" | sed 's/^/    ea4: /'
SERVERLIMIT=$(echo "$CUR" | awk -F= '$1=="serverlimit"{print $2}')
if [[ -n "$SERVERLIMIT" ]] && (( MAX_REQUEST_WORKERS > SERVERLIMIT )); then
    die "MaxRequestWorkers $MAX_REQUEST_WORKERS > ServerLimit $SERVERLIMIT (cPanel non lo accetta)"
fi
info "Limite memoria httpd.service attuale: $(systemctl show httpd -p MemoryLimit --value)"
info "RAM totale: $MEM_TOTAL_MB MB — php-cgi in esecuzione: $(pgrep -c -x php-cgi || true)"
if rpm -q earlyoom >/dev/null 2>&1; then info "earlyoom: installato ($(systemctl is-active earlyoom 2>/dev/null || true))"; else info "earlyoom: non installato"; fi

# Un memory_limit PHP più alto di RLimitMEM farebbe morire script legittimi.
# (Controlla solo i php.ini globali: php.ini/.user.ini per account non sono letti.)
for ini in /opt/cpanel/ea-php*/root/etc/php.ini /opt/alt/php*/etc/php.ini; do
    [[ -f "$ini" ]] || continue
    ml=$(awk -F= '/^[[:space:]]*memory_limit/{gsub(/[[:space:]]/,"",$2); print $2}' "$ini" | tail -1)
    case "$ml" in
        *[Mm]) mlmb=${ml%[Mm]} ;;
        *[Gg]) mlmb=$(( ${ml%[Gg]} * 1024 )) ;;
        -1)    warn "$ini: memory_limit=-1 (illimitato): RLimitMEM ${RLIMIT_MEM_SOFT_MB}M diventa il limite reale"; continue ;;
        *)     continue ;;
    esac
    if (( mlmb + 256 > RLIMIT_MEM_SOFT_MB )); then
        warn "$ini: memory_limit=$ml vicino o sopra RLimitMEM ${RLIMIT_MEM_SOFT_MB}M: valuta RLIMIT_MEM_SOFT_MB più alto"
    fi
done

echo ""
echo -e "${BOLD}Valori che verranno applicati:${NC}"
echo "    Timeout                $APACHE_TIMEOUT s"
echo "    CGIDScriptTimeout      $CGID_SCRIPT_TIMEOUT s"
echo "    MaxRequestWorkers      $MAX_REQUEST_WORKERS  (= ($HTTPD_MEMORY_LIMIT_MB - $APACHE_BASE_MB) MB / $PHP_RSS_MB MB per php-cgi, multiplo di $THREADS_PER_CHILD)"
echo "    RLimitMEM              ${RLIMIT_MEM_SOFT_MB}M / ${RLIMIT_MEM_HARD_MB}M per processo CGI"
echo "    RLimitCPU              ${RLIMIT_CPU_SOFT}s / ${RLIMIT_CPU_HARD}s per processo CGI"
echo "    MemoryLimit Apache     ${HTTPD_MEMORY_LIMIT_MB}M (cgroup httpd.service, senza swap su v1)"
echo "    earlyoom               RAM < ${EARLYOOM_MEM_PCT}% e swap < ${EARLYOOM_SWAP_PCT}%, preferisce $EARLYOOM_PREFER"

echo ""
echo -e "${BOLD}Piano di esecuzione (5 fasi):${NC}"
echo "  0. Backup completo + rollback.sh"
echo "  1. Apache: Timeout, MaxRequestWorkers, RLimit (cPanel EA4) + CGIDScriptTimeout"
echo "  2. Limite memoria cgroup su httpd.service (systemd drop-in)"
echo "  3. earlyoom"
echo "  4. Verifica + report"

if [[ $DRY_RUN -eq 0 && $YES -eq 0 ]]; then
    echo ""
    read -rp "Vuoi procedere fase per fase? (y/N) " start
    [[ "$start" =~ ^[yY]$ ]] || { log "Interrotto dall'utente."; exit 0; }
fi

# =============================================================================
# Fase 0: backup + rollback
# =============================================================================

phase_header 0 "Backup completo + rollback.sh"
will_do \
    "Crea $BACKUP_DIR" \
    "Salva: $EA4_CONF, $INCLUDE_FILE, $HTTPD_CONF (riferimento)" \
    "Salva: drop-in esistenti di httpd.service, $EARLYOOM_DEFAULTS" \
    "Salva: stato earlyoom (installato/abilitato/attivo), systemctl show httpd" \
    "Genera: rollback.sh"

BACKUP_DONE=0
if confirm_phase; then
    umask 077
    mkdir -p "$BACKUP_DIR"
    cp -a "$EA4_CONF" "$BACKUP_DIR/ea4.conf"
    [[ -f "$INCLUDE_FILE" ]] && cp -a "$INCLUDE_FILE" "$BACKUP_DIR/include.conf"
    [[ -f "$HTTPD_CONF" ]] && cp -a "$HTTPD_CONF" "$BACKUP_DIR/httpd.conf.reference"
    [[ -d "$DROPIN_DIR" ]] && cp -a "$DROPIN_DIR" "$BACKUP_DIR/httpd.service.d"
    [[ -f "$EARLYOOM_DEFAULTS" ]] && cp -a "$EARLYOOM_DEFAULTS" "$BACKUP_DIR/earlyoom.default"
    systemctl show httpd > "$BACKUP_DIR/systemctl-show-httpd.txt" 2>/dev/null || true
    {
        echo "EA4_CONF=$EA4_CONF"
        echo "INCLUDE_FILE=$INCLUDE_FILE"
        echo "DROPIN_DIR=$DROPIN_DIR"
        echo "DROPIN=$DROPIN"
        echo "REBUILD=$REBUILD"
        echo "EARLYOOM_DEFAULTS=$EARLYOOM_DEFAULTS"
        echo "DROPIN_DIR_EXISTED=$([[ -d "$DROPIN_DIR" ]] && echo 1 || echo 0)"
        echo "EARLYOOM_WAS_INSTALLED=$(rpm -q earlyoom >/dev/null 2>&1 && echo 1 || echo 0)"
        echo "EARLYOOM_WAS_ENABLED=$(systemctl is-enabled -q earlyoom 2>/dev/null && echo 1 || echo 0)"
        echo "EARLYOOM_WAS_ACTIVE=$(systemctl is-active -q earlyoom 2>/dev/null && echo 1 || echo 0)"
        echo "CPANEL_PERL=$CPANEL_PERL"
        echo "MARK=$MARK"
    } > "$BACKUP_DIR/state.env"
    # valori ea4 precedenti, per un rollback mirato se ea4.conf cambia dopo
    ea4_get timeout maxrequestworkers rlimit_mem_soft rlimit_mem_hard rlimit_cpu_soft rlimit_cpu_hard \
        > "$BACKUP_DIR/ea4-previous.txt"

    cat > "$BACKUP_DIR/rollback.sh" <<'ROLLBACK_EOF'
#!/usr/bin/env bash
# =============================================================================
# rollback.sh — Annulla le modifiche di harden-06-memory-guard.sh
# Generato automaticamente. Eseguire come root.
# =============================================================================
set -euo pipefail
B="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$B/state.env"
echo "=== Rollback harden-06: ripristino stato precedente ==="

# 1. earlyoom
if [[ "$EARLYOOM_WAS_INSTALLED" == 0 ]]; then
    if rpm -q earlyoom >/dev/null 2>&1; then
        systemctl disable --now earlyoom >/dev/null 2>&1 || true
        dnf -y -q remove earlyoom
        echo "  ✓ earlyoom rimosso"
    fi
    # dnf conserva la config modificata come .rpmsave: era nostra, va tolta
    rm -f "$EARLYOOM_DEFAULTS" "$EARLYOOM_DEFAULTS.rpmsave"
else
    [[ -f "$B/earlyoom.default" ]] && cp -a "$B/earlyoom.default" "$EARLYOOM_DEFAULTS"
    if [[ "$EARLYOOM_WAS_ENABLED" == 1 ]]; then systemctl enable -q earlyoom; else systemctl disable -q earlyoom || true; fi
    if [[ "$EARLYOOM_WAS_ACTIVE" == 1 ]]; then systemctl restart earlyoom; else systemctl stop earlyoom || true; fi
    echo "  ✓ earlyoom: config e stato ripristinati"
fi

# 2. drop-in systemd
rm -f "$DROPIN"
if [[ -d "$B/httpd.service.d" ]]; then
    cp -a "$B/httpd.service.d/." "$DROPIN_DIR/"
elif [[ "$DROPIN_DIR_EXISTED" == 0 ]]; then
    rmdir "$DROPIN_DIR" 2>/dev/null || true
fi
systemctl daemon-reload
echo "  ✓ Drop-in httpd.service rimosso"

# 3. configurazione Apache (cPanel)
# Se i file non sono cambiati dopo harden-06 si rimette la copia del backup
# (identica byte per byte). Se qualcuno li ha modificati dopo (WHM, php2shell...)
# si annullano solo le nostre modifiche, per non perdere le sue.
sha() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }
if [[ -n "${APPLIED_EA4_SHA:-}" && "$(sha "$EA4_CONF")" != "$APPLIED_EA4_SHA" ]]; then
    echo "  ⚠ $EA4_CONF modificato dopo harden-06: ripristino solo i valori che aveva cambiato"
    args=()
    while IFS='=' read -r k v; do [[ -n "$v" ]] && args+=("$k" "$v"); done < "$B/ea4-previous.txt"
    "$CPANEL_PERL" -I/usr/local/cpanel -MCpanel::EA4::Conf -e '
        my $c = Cpanel::EA4::Conf->instance; my %v = @ARGV;
        $c->$_($v{$_}) for sort keys %v; $c->save;' "${args[@]}"
else
    cp -a "$B/ea4.conf" "$EA4_CONF"
fi
if [[ -n "${APPLIED_INC_SHA:-}" && "$(sha "$INCLUDE_FILE")" != "$APPLIED_INC_SHA" ]]; then
    echo "  ⚠ $INCLUDE_FILE modificato dopo harden-06: tolgo solo il blocco $MARK"
    sed -i "/^# BEGIN $MARK/,/^# END $MARK/d" "$INCLUDE_FILE"
elif [[ -f "$B/include.conf" ]]; then
    cp -a "$B/include.conf" "$INCLUDE_FILE"
else
    rm -f "$INCLUDE_FILE"
fi
"$REBUILD" >/dev/null
httpd -t
systemctl restart httpd
systemctl is-active -q httpd
echo "  ✓ ea4.conf e include ripristinati, httpd.conf rigenerato, Apache riavviato"
echo "  MemoryLimit httpd.service ora: $(systemctl show httpd -p MemoryLimit --value)"
echo "=== Rollback completato ==="
ROLLBACK_EOF
    chmod 700 "$BACKUP_DIR/rollback.sh"
    BACKUP_DONE=1
    ok "Backup in $BACKUP_DIR"
    ok "Rollback: bash $BACKUP_DIR/rollback.sh"
fi

require_backup() {
    [[ $BACKUP_DONE -eq 1 ]] || { warn "Fase saltata: serve prima il backup (fase 0)"; return 1; }
}

# =============================================================================
# Fase 1: Apache via cPanel
# =============================================================================

phase_header 1 "Apache: timeout, worker, limiti per processo CGI"
will_do \
    "Cpanel::EA4::Conf (ea4.conf): timeout=$APACHE_TIMEOUT maxrequestworkers=$MAX_REQUEST_WORKERS" \
    "  rlimit_mem_soft/hard=$RLIMIT_MEM_SOFT/$RLIMIT_MEM_HARD byte, rlimit_cpu_soft/hard=$RLIMIT_CPU_SOFT/$RLIMIT_CPU_HARD" \
    "Aggiunge in $INCLUDE_FILE un blocco '# BEGIN $MARK' con CGIDScriptTimeout $CGID_SCRIPT_TIMEOUT" \
    "  (il resto del file, es. mitigazioni php2shell, non viene toccato)" \
    "$REBUILD, verifica che httpd.conf contenga i nuovi valori, httpd -t" \
    "systemctl restart httpd (se httpd -t fallisce: ripristino automatico)"

if confirm_phase && require_backup; then
    ea4_set timeout "$APACHE_TIMEOUT" maxrequestworkers "$MAX_REQUEST_WORKERS" \
        rlimit_mem_soft "$RLIMIT_MEM_SOFT" rlimit_mem_hard "$RLIMIT_MEM_HARD" \
        rlimit_cpu_soft "$RLIMIT_CPU_SOFT" rlimit_cpu_hard "$RLIMIT_CPU_HARD"
    ok "ea4.conf aggiornato"

    mkdir -p "$(dirname "$INCLUDE_FILE")"
    touch "$INCLUDE_FILE"
    sed -i "/^# BEGIN $MARK/,/^# END $MARK/d" "$INCLUDE_FILE"
    cat >> "$INCLUDE_FILE" <<EOF
# BEGIN $MARK (harden-06-memory-guard.sh — non modificare a mano)
# Uno script CGI bloccato libera il processo dopo $CGID_SCRIPT_TIMEOUT s invece di 300.
<IfModule cgid_module>
    CGIDScriptTimeout $CGID_SCRIPT_TIMEOUT
</IfModule>
# END $MARK
EOF
    ok "Blocco $MARK scritto in $INCLUDE_FILE"

    "$REBUILD" >/dev/null || { restore_apache_from_backup; die "$REBUILD fallito"; }
    missing=""
    conf_has Timeout "$APACHE_TIMEOUT" || missing+=" Timeout"
    conf_has MaxRequestWorkers "$MAX_REQUEST_WORKERS" || missing+=" MaxRequestWorkers"
    conf_has RLimitMEM "$RLIMIT_MEM_SOFT $RLIMIT_MEM_HARD" || missing+=" RLimitMEM"
    conf_has RLimitCPU "$RLIMIT_CPU_SOFT $RLIMIT_CPU_HARD" || missing+=" RLimitCPU"
    grep -q "$(basename "$INCLUDE_FILE")" "$HTTPD_CONF" || missing+=" include"
    if [[ -n "$missing" ]]; then
        restore_apache_from_backup
        die "Dopo $REBUILD httpd.conf non contiene:$missing (ripristinato)"
    fi
    ok "httpd.conf rigenerato con i nuovi valori"
    if ! httpd -t >/dev/null 2>&1; then
        httpd -t 2>&1 | tail -5 || true
        restore_apache_from_backup
        die "httpd -t fallito (ripristinato)"
    fi
    ok "httpd -t: Syntax OK"
    systemctl restart httpd
    systemctl is-active -q httpd || { restore_apache_from_backup; die "Apache non riparte (ripristinato)"; }
    ok "Apache riavviato"
    {
        echo "APPLIED_EA4_SHA=$(sha256sum "$EA4_CONF" | awk '{print $1}')"
        echo "APPLIED_INC_SHA=$(sha256sum "$INCLUDE_FILE" | awk '{print $1}')"
    } >> "$BACKUP_DIR/state.env"
    undo_hint "bash $BACKUP_DIR/rollback.sh   # rollback completo"
fi

# =============================================================================
# Fase 2: limite memoria del cgroup di Apache
# =============================================================================

phase_header 2 "Limite memoria cgroup per httpd.service"
will_do \
    "Crea $DROPIN:" \
    "  MemoryAccounting=yes, MemoryLimit=${HTTPD_MEMORY_LIMIT_MB}M" \
    "  ExecStartPost: su cgroup v1 imposta memory.memsw.limit_in_bytes = limite (niente swap per Apache)" \
    "systemctl daemon-reload + restart httpd" \
    "Verifica: master Apache e tutti i processi httpd nel cgroup, limite attivo"

if confirm_phase && require_backup; then
    mkdir -p "$DROPIN_DIR"
    cat > "$DROPIN" <<EOF
# harden-06-memory-guard.sh — non modificare a mano (rollback: $BACKUP_DIR/rollback.sh)
# Apache e tutti i suoi figli (mod_cgid -> php-cgi) condividono questo cgroup:
# se un'ondata di PHP supera il limite, il kernel uccide processi DENTRO Apache
# e MariaDB, Exim, DNS e SSH restano in piedi.
# cgroup v1 + systemd 239: MemoryLimit= (MemoryMax=/MemoryHigh= sono solo v2).
[Service]
MemoryAccounting=yes
MemoryLimit=${HTTPD_MEMORY_LIMIT_MB}M
# systemd 239 non gestisce lo swap del cgroup su v1: senza questo i php-cgi in
# eccesso finirebbero in swap (il thrashing del 15/12) invece di essere terminati.
ExecStartPost=-/bin/sh -c 'f=/sys/fs/cgroup/memory/system.slice/httpd.service/memory.memsw.limit_in_bytes; [ -w "\$f" ] && echo $LIMIT_BYTES > "\$f" || true'
EOF
    chmod 644 "$DROPIN"
    systemctl daemon-reload
    ok "Drop-in scritto, daemon-reload fatto"
    undo_dropin() { rm -f "$DROPIN"; systemctl daemon-reload; systemctl restart httpd || true; }
    httpd -t >/dev/null 2>&1 || { undo_dropin; die "httpd -t fallito prima del restart (drop-in rimosso)"; }
    systemctl restart httpd
    if ! systemctl is-active -q httpd; then
        undo_dropin
        die "Apache non riparte con il drop-in (drop-in rimosso)"
    fi
    ok "Apache riavviato"

    [[ "$(systemctl show httpd -p MemoryLimit --value)" == "$LIMIT_BYTES" ]] \
        || die "systemd non riporta MemoryLimit=$LIMIT_BYTES per httpd.service"
    VERIFY_FAILS=0
    verify_cgroup
    if (( VERIFY_FAILS > 0 )); then
        undo_dropin
        die "Contenimento NON attivo (vedi sopra): drop-in rimosso, Apache riavviato senza limite. Fase 1 resta applicata; rollback completo: bash $BACKUP_DIR/rollback.sh"
    fi
    undo_hint "rm -f $DROPIN && systemctl daemon-reload && systemctl restart httpd"
fi

# =============================================================================
# Fase 3: earlyoom
# =============================================================================

phase_header 3 "earlyoom: OOM killer precoce"
will_do \
    "dnf install earlyoom (EPEL) se manca" \
    "Scrive $EARLYOOM_DEFAULTS: -m $EARLYOOM_MEM_PCT -s $EARLYOOM_SWAP_PCT --prefer $EARLYOOM_PREFER" \
    "  --avoid $EARLYOOM_AVOID" \
    "systemctl enable --now earlyoom (gli interventi finiscono nel journal: k01-healthcheck li segnala via email)"

if confirm_phase && require_backup; then
    if ! rpm -q earlyoom >/dev/null 2>&1; then
        dnf -y -q install earlyoom || die "dnf install earlyoom fallito (EPEL abilitato?)"
    fi
    ok "earlyoom: $(rpm -q earlyoom)"
    # Niente apici nelle regex: systemd spezza \$EARLYOOM_ARGS sugli spazi e NON
    # toglie gli apici, che finirebbero dentro la regex.
    cat > "$EARLYOOM_DEFAULTS" <<EOF
# harden-06-memory-guard.sh — non modificare a mano (rollback: $BACKUP_DIR/rollback.sh)
# Agisce quando RAM disponibile < ${EARLYOOM_MEM_PCT}% E swap libera < ${EARLYOOM_SWAP_PCT}%.
# Uccide preferibilmente php-cgi; evita DB, SSH, posta, DNS, cPanel, lfd.
EARLYOOM_ARGS="-r 60 -m ${EARLYOOM_MEM_PCT} -s ${EARLYOOM_SWAP_PCT} --prefer ${EARLYOOM_PREFER} --avoid ${EARLYOOM_AVOID}"
EOF
    chmod 644 "$EARLYOOM_DEFAULTS"
    systemctl enable -q earlyoom
    systemctl restart earlyoom
    sleep 2
    systemctl is-active -q earlyoom || die "earlyoom non parte: journalctl -u earlyoom"
    ok "earlyoom attivo"
    journalctl -u earlyoom -n 6 -o cat --no-pager 2>/dev/null | sed 's/^/    /' || true
    undo_hint "systemctl disable --now earlyoom && dnf -y remove earlyoom"
fi

# =============================================================================
# Fase 4: verifica + report
# =============================================================================

phase_header 4 "Verifica finale"
if [[ $DRY_RUN -eq 1 ]]; then
    echo -e "  ${YELLOW}[DRY-RUN] Nessuna modifica applicata.${NC}"
    exit 0
fi
verify_guard || die "Verifica fallita: $VERIFY_FAILS problemi (vedi sopra). Rollback: bash $BACKUP_DIR/rollback.sh"
echo ""
ok "Fatto. Log: $LOG_FILE"
[[ $BACKUP_DONE -eq 1 ]] && ok "Rollback completo: bash $BACKUP_DIR/rollback.sh"
if [[ ! -f /etc/cron.d/k01-healthcheck ]]; then
    warn "k01-healthcheck non installato: senza, nessuno viene avvisato (monitor/install-k01-healthcheck.sh)"
fi
