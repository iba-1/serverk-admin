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
THREADS_PER_CHILD="${THREADS_PER_CHILD:-}"               # vuoto = letto da httpd.conf (default 25)
MRW_OVERRIDE="${MAX_REQUEST_WORKERS:-}"
APACHE_TIMEOUT="${APACHE_TIMEOUT:-60}"
CGID_SCRIPT_TIMEOUT="${CGID_SCRIPT_TIMEOUT:-60}"
RLIMIT_MEM_SOFT_MB="${RLIMIT_MEM_SOFT_MB:-768}"          # per singolo processo CGI (spazio virtuale)
RLIMIT_MEM_HARD_MB="${RLIMIT_MEM_HARD_MB:-1024}"
# Spazio virtuale (VSZ) di un php-cgi a riposo, oltre al suo memory_limit:
# misurato su serverk01 il 16/12/2026, 403-405 MB (RSS ~41 MB).
PHP_VIRT_OVERHEAD_MB="${PHP_VIRT_OVERHEAD_MB:-400}"
RLIMIT_CPU_SOFT="${RLIMIT_CPU_SOFT:-60}"                 # secondi di CPU per processo CGI
RLIMIT_CPU_HARD="${RLIMIT_CPU_HARD:-120}"
EARLYOOM_MEM_PCT="${EARLYOOM_MEM_PCT:-10}"
EARLYOOM_SWAP_PCT="${EARLYOOM_SWAP_PCT:-50}"             # agire prima di uno swap profondo (thrashing)
EARLYOOM_PREFER='^php-cgi$'
# earlyoom confronta il nome del processo (comm), es. "cpsrvd (SSL) - " e "lfd - sleeping".
EARLYOOM_AVOID='^(mariadbd|mysqld|sshd|exim|dovecot|pdns_server|cpsrvd|lfd|clamd|spamd|systemd|httpd|crond|chkservd|tailwatchd|init)'

ALLOW_NO_SWAP_ACCOUNTING="${ALLOW_NO_SWAP_ACCOUNTING:-0}"
CGROUP_ROOT="${CGROUP_ROOT:-/sys/fs/cgroup}"
PROC_ROOT="${PROC_ROOT:-/proc}"
SITES_ROOT="${SITES_ROOT:-/home}"
PHP_INI_GLOBAL=(/opt/cpanel/ea-php*/root/etc/php.ini /opt/alt/php*/etc/php.ini)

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

# Colori come byte ESC veri e testo stampato con printf '%s': nessun messaggio
# (che può contenere testo dei siti) viene interpretato come printf '%s\n' farebbe.
RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'; CYAN=$'\033[0;36m'
BOLD=$'\033[1m'; DIM=$'\033[2m'; NC=$'\033[0m'

log()  { local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"; printf '%s\n' "$msg" >> "$LOG_FILE"; printf '%s\n' "$msg"; }
info() { printf '%s\n' "${CYAN}  ▸ $1${NC}"; }
ok()   { log "${GREEN}  ✓ $1${NC}"; }
warn() { log "${YELLOW}  ⚠ $1${NC}"; }
die()  { log "${RED}  ✗ FATAL: $1${NC}"; exit 1; }

banner() {
    echo ""
    printf '%s\n' "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    printf '%s\n' "${BOLD}  $1${NC}"
    printf '%s\n' "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
}
phase_header() { echo ""; printf '%s\n' "${BOLD}── Fase $1: $2 ──${NC}"; }
will_do() {
    printf '%s\n' "${DIM}  Cosa farà:${NC}"
    while [[ $# -gt 0 ]]; do printf '%s\n' "    ${DIM}→${NC} $1"; shift; done
}
undo_hint() {
    printf '%s\n' "  ${CYAN}↩ Undo questa fase:${NC}"
    while [[ $# -gt 0 ]]; do printf '%s\n' "    ${CYAN}$ $1${NC}"; shift; done
}
confirm_phase() {
    if [[ $DRY_RUN -eq 1 ]]; then
        printf '%s\n' "  ${YELLOW}[DRY-RUN] Saltato — nessuna modifica.${NC}"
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
conf_has() {  # directive "valore [valore]" -> la riga esiste nel httpd.conf generato (spazi qualsiasi)
    local v="${2// /[[:space:]]+}"
    grep -Eq "^[[:space:]]*$1[[:space:]]+${v}[[:space:]]*$" "$HTTPD_CONF"
}
is_cgroup_v1() { [[ -d "$CGROUP_ROOT/memory" ]]; }
memcg_dir() {
    if is_cgroup_v1; then echo "$CGROUP_ROOT/memory/system.slice/httpd.service"
    else echo "$CGROUP_ROOT/system.slice/httpd.service"; fi
}
# Il processo è nel cgroup di MEMORIA di httpd.service? Se c'è la riga del
# controller memory (v1, legacy o hybrid) decide solo quella: in hybrid la riga
# "0::" segue systemd, non la memoria. La riga "0::" vale solo in v2 puro.
in_httpd_cgroup() {   # pid
    awk -F: '$2 ~ /(^|,)memory(,|$)/ {m=1; if ($3 ~ /\/httpd\.service$/) f=1}
             $1 == "0" && $3 ~ /\/httpd\.service$/ {u=1}
             END {exit !(m ? f : u)}' "$PROC_ROOT/$1/cgroup" 2>/dev/null
}
has_cgid() {   # grep -c legge tutto: niente SIGPIPE a httpd con pipefail
    [[ "$(httpd -M 2>/dev/null | grep -c cgid_module)" -gt 0 ]]
}
# Sizing: ThreadsPerChild dal httpd.conf in uso; MaxRequestWorkers = quante
# richieste PHP stanno nel limite del cgroup, multiplo di ThreadsPerChild.
compute_sizing() {
    if [[ -z "$THREADS_PER_CHILD" ]]; then
        THREADS_PER_CHILD=$(awk '$1 == "ThreadsPerChild" {v = $2} END {print v}' "$HTTPD_CONF" 2>/dev/null)
        [[ "$THREADS_PER_CHILD" =~ ^[0-9]+$ ]] || THREADS_PER_CHILD=25
    fi
    if [[ -n "$MRW_OVERRIDE" ]]; then
        MAX_REQUEST_WORKERS=$MRW_OVERRIDE
    else
        MAX_REQUEST_WORKERS=$(( (HTTPD_MEMORY_LIMIT_MB - APACHE_BASE_MB) / PHP_RSS_MB / THREADS_PER_CHILD * THREADS_PER_CHILD ))
        (( MAX_REQUEST_WORKERS >= THREADS_PER_CHILD )) || MAX_REQUEST_WORKERS=$THREADS_PER_CHILD
    fi
}
# mpm_event: ServerLimit conta PROCESSI, ognuno con ThreadsPerChild worker.
serverlimit_ok() {   # serverlimit
    (( (MAX_REQUEST_WORKERS + THREADS_PER_CHILD - 1) / THREADS_PER_CHILD <= $1 ))
}
# Senza swap accounting (v1) il cgroup di Apache può andare in swap invece di
# essere terminato: si procede solo con ALLOW_NO_SWAP_ACCOUNTING=1.
swap_accounting_ok() {
    is_cgroup_v1 || return 0
    [[ -e "$CGROUP_ROOT/memory/memory.memsw.limit_in_bytes" ]] && return 0
    [[ "$ALLOW_NO_SWAP_ACCOUNTING" == 1 ]]
}
# memory_limit PHP (php.ini globali e per sito) vicino a RLimitMEM: avviso.
# RLimitMEM limita lo spazio virtuale: oltre a memory_limit servono ~PHP_VIRT_OVERHEAD_MB
# per interprete, estensioni e librerie.
# Testo scritto dagli utenti dei siti (valori, nomi di cartella, nomi di processo)
# arriva al terminale di root: ciò che non è un carattere "normale" (ESC, controlli,
# backslash) diventa "?".
printable() { local x="${1//[^[:alnum:]._\/+=:@ -]/?}"; printf '%s' "${x:0:${2:-200}}"; }

check_memory_limits() {
    local ini ml mlmb num n=0 sini
    # -print0 / read -d '': un nome di cartella con un "a capo" non spezza il percorso
    while IFS= read -r -d '' ini; do
        [[ -f "$ini" ]] || continue
        sini=$(printable "$ini")
        ml=$(awk -F= '/^[[:space:]]*memory_limit[[:space:]]*=/ {v = $2} END {gsub(/[[:space:]"\047]/, "", v); print v}' "$ini")
        [[ -n "$ml" ]] || continue
        # I file per sito li scrivono gli utenti dei siti e questo script gira come
        # root: il valore NON deve mai arrivare grezzo a $(( )) o (( )), che in bash
        # eseguirebbe ad es. "x[$(comando)]". Solo -1 o cifre (max 15) + K/M/G.
        if [[ "$ml" == -1 ]]; then
            warn "$sini: memory_limit=-1 (illimitato): RLimitMEM ${RLIMIT_MEM_SOFT_MB}M diventa il limite reale"; n=$((n+1)); continue
        fi
        if ! [[ "$ml" =~ ^([0-9]{1,15})([KkMmGg]?)$ ]]; then
            warn "$sini: memory_limit non riconosciuto (ignorato): $(printable "$ml" 40)"; continue
        fi
        num=$(( 10#${BASH_REMATCH[1]} ))
        case "${BASH_REMATCH[2]}" in
            [Gg]) mlmb=$(( num * 1024 )) ;;
            [Mm]) mlmb=$num ;;
            [Kk]) mlmb=$(( num / 1024 )) ;;
            *)    mlmb=$(( num / 1048576 )) ;;
        esac
        if (( mlmb + PHP_VIRT_OVERHEAD_MB > RLIMIT_MEM_SOFT_MB )); then
            warn "$sini: memory_limit=$ml + ~${PHP_VIRT_OVERHEAD_MB} MB supera RLimitMEM ${RLIMIT_MEM_SOFT_MB}M: richieste pesanti di quel sito possono fallire (valuta RLIMIT_MEM_SOFT_MB)"
            n=$((n+1))
        fi
    done < <(
        printf '%s\0' "${PHP_INI_GLOBAL[@]}"
        for d in "$SITES_ROOT"/*/public_html; do
            [[ -d "$d" ]] && find "$d" -maxdepth 3 \( -name php.ini -o -name .user.ini \) -type f -print0 2>/dev/null
        done
    )
    (( n == 0 )) && ok "memory_limit PHP: nessun valore vicino a RLimitMEM ${RLIMIT_MEM_SOFT_MB}M"
    return 0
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
    if is_cgroup_v1; then f="$d/memory.limit_in_bytes"; else f="$d/memory.max"; fi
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
        else vfail "memory.memsw.limit_in_bytes = $sw, atteso $lim: Apache può andare in swap (ExecStartPost del drop-in non applicato?)"; fi
    elif is_cgroup_v1; then
        if [[ "$ALLOW_NO_SWAP_ACCOUNTING" == 1 ]]; then
            warn "memory.memsw.limit_in_bytes assente (niente swap accounting): contenimento parziale, Apache può andare in swap; earlyoom resta come rete"
        else
            vfail "memory.memsw.limit_in_bytes assente (niente swap accounting, opzione di boot swapaccount=1): Apache può andare in swap invece di essere terminato. Per accettarlo: ALLOW_NO_SWAP_ACCOUNTING=1"
        fi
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
            [[ -r "$PROC_ROOT/$c/cgroup" ]] || continue
            in_httpd_cgroup "$c" || outside+=" $c($(printable "$(cat "$PROC_ROOT/$c/comm" 2>/dev/null)" 15))"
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
            [[ -r "$PROC_ROOT/$p/cgroup" ]] || continue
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

# Caricato con "source" (test unitari): solo le funzioni, niente MAIN.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi

# =============================================================================
# MAIN
# =============================================================================

banner "harden-06: memory guard per Apache/PHP (avvisa, contieni, recupera)"
[[ $DRY_RUN -eq 1 ]] && printf '%s\n' "  ${YELLOW}Modalità DRY-RUN — nessuna modifica verrà applicata.${NC}"
log "Log file: $LOG_FILE"

# -- Pre-flight -----------------------------------------------------------------------

echo ""
printf '%s\n' "${BOLD}Pre-flight checks:${NC}"
[[ $EUID -eq 0 ]] || die "Devi eseguire come root"
ok "Root: sì"
[[ -d /usr/local/cpanel && -x "$CPANEL_PERL" ]] || die "cPanel non trovato — script pensato per server cPanel/EA4"
ok "cPanel: trovato"
[[ -f "$EA4_CONF" ]] || die "$EA4_CONF non trovato (EA4 richiesto)"
[[ -x "$REBUILD" ]] || die "$REBUILD non trovato"
systemctl cat httpd >/dev/null 2>&1 || die "httpd.service non trovato in systemd"
ok "httpd.service: $(systemctl show httpd -p Type --value), PIDFile $(systemctl show httpd -p PIDFile --value)"
CG_TYPE=$(stat -fc %T "$CGROUP_ROOT" 2>/dev/null || echo "?")
if [[ "$CG_TYPE" == cgroup2fs ]]; then CG_VER=v2; else CG_VER=v1; fi
ok "cgroup: $CG_VER ($CG_TYPE), $(systemctl --version | head -1)"
command -v httpd >/dev/null || die "httpd non nel PATH"
if has_cgid; then ok "mod_cgid: caricato"; else warn "mod_cgid non caricato: CGIDScriptTimeout non avrà effetto"; fi

MEM_TOTAL_MB=$(( $(awk '/^MemTotal/{print $2}' /proc/meminfo) / 1024 ))
(( HTTPD_MEMORY_LIMIT_MB < MEM_TOTAL_MB )) || die "HTTPD_MEMORY_LIMIT_MB=$HTTPD_MEMORY_LIMIT_MB >= RAM totale ($MEM_TOTAL_MB MB)"

if [[ $VERIFY_ONLY -eq 1 ]]; then
    phase_header V "Verifica del memory guard"
    if verify_guard; then ok "Memory guard attivo e verificato"; exit 0; fi
    die "Verifica fallita: $VERIFY_FAILS problemi (vedi sopra)"
fi

echo ""
printf '%s\n' "${BOLD}Stato attuale:${NC}"
prev_backup=$(ls -d /root/harden-06-backup_* 2>/dev/null | head -1 || true)
[[ -n "$prev_backup" ]] && warn "Esiste già $prev_backup: per tornare allo stato originale usa il rollback.sh del backup PIÙ VECCHIO"
CUR=$(ea4_get timeout maxrequestworkers serverlimit rlimit_mem_soft rlimit_mem_hard rlimit_cpu_soft rlimit_cpu_hard)
echo "$CUR" | sed 's/^/    ea4: /'
compute_sizing
SERVERLIMIT=$(awk '$1 == "ServerLimit" {v = $2} END {print v}' "$HTTPD_CONF" 2>/dev/null)
[[ -n "$SERVERLIMIT" ]] || SERVERLIMIT=$(echo "$CUR" | awk -F= '$1=="serverlimit"{print $2}')
info "ThreadsPerChild: $THREADS_PER_CHILD, ServerLimit: ${SERVERLIMIT:-?}"
if [[ -n "$SERVERLIMIT" ]] && ! serverlimit_ok "$SERVERLIMIT"; then
    die "MaxRequestWorkers $MAX_REQUEST_WORKERS richiede più di ServerLimit $SERVERLIMIT processi da $THREADS_PER_CHILD thread"
fi
info "Limite memoria httpd.service attuale: $(systemctl show httpd -p MemoryLimit --value)"
info "RAM totale: $MEM_TOTAL_MB MB — php-cgi in esecuzione: $(pgrep -c -x php-cgi || true)"
if rpm -q earlyoom >/dev/null 2>&1; then info "earlyoom: installato ($(systemctl is-active earlyoom 2>/dev/null || true))"; else info "earlyoom: non installato"; fi

check_memory_limits

echo ""
printf '%s\n' "${BOLD}Valori che verranno applicati:${NC}"
echo "    Timeout                $APACHE_TIMEOUT s"
echo "    CGIDScriptTimeout      $CGID_SCRIPT_TIMEOUT s"
echo "    MaxRequestWorkers      $MAX_REQUEST_WORKERS  (= ($HTTPD_MEMORY_LIMIT_MB - $APACHE_BASE_MB) MB / $PHP_RSS_MB MB per php-cgi, multiplo di $THREADS_PER_CHILD)"
echo "    RLimitMEM              ${RLIMIT_MEM_SOFT_MB}M / ${RLIMIT_MEM_HARD_MB}M per processo CGI"
echo "    RLimitCPU              ${RLIMIT_CPU_SOFT}s / ${RLIMIT_CPU_HARD}s per processo CGI"
echo "    MemoryLimit Apache     ${HTTPD_MEMORY_LIMIT_MB}M (cgroup httpd.service, senza swap su v1)"
echo "    earlyoom               RAM < ${EARLYOOM_MEM_PCT}% e swap < ${EARLYOOM_SWAP_PCT}%, preferisce $EARLYOOM_PREFER"

echo ""
printf '%s\n' "${BOLD}Piano di esecuzione (5 fasi):${NC}"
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
        echo "HTTPD_CONF=$HTTPD_CONF"
        # valori che harden-06 applicherà: il rollback controlla che spariscano
        echo "APPLIED_DIRECTIVES=\"Timeout $APACHE_TIMEOUT|MaxRequestWorkers $MAX_REQUEST_WORKERS|RLimitMEM $RLIMIT_MEM_SOFT $RLIMIT_MEM_HARD|RLimitCPU $RLIMIT_CPU_SOFT $RLIMIT_CPU_HARD\""
    } > "$BACKUP_DIR/state.env"
    # Voci ea4.conf precedenti ESATTE, lette dal file (sola lettura): valore con il
    # suo tipo (240 numero, "" stringa vuota) oppure chiave assente. Servono al
    # rollback mirato se ea4.conf viene modificato dopo harden-06.
    "$CPANEL_PERL" -MJSON::PP -e '
        local $/; open my $f, "<", shift or die "ea4.conf: $!"; my $h = JSON::PP::decode_json(<$f>);
        my %out = map { $_ => (exists $h->{$_} ? { v => $h->{$_} } : { absent => 1 }) } @ARGV;
        print JSON::PP->new->canonical->encode(\%out), "\n";' \
        "$EA4_CONF" timeout maxrequestworkers rlimit_mem_soft rlimit_mem_hard rlimit_cpu_soft rlimit_cpu_hard \
        > "$BACKUP_DIR/ea4-previous.json"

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
if [[ "$(sha "$EA4_CONF")" == "$(sha "$B/ea4.conf")" ]]; then
    echo "  ✓ $EA4_CONF è già uguale al backup"
elif [[ -n "${APPLIED_EA4_SHA:-}" && "$(sha "$EA4_CONF")" != "$APPLIED_EA4_SHA" ]]; then
    echo "  ⚠ $EA4_CONF modificato dopo harden-06: ripristino solo le voci che aveva cambiato"
    # Voce per voce com'era: stesso valore e tipo, oppure chiave rimossa se non
    # c'era. as_hr/save_from_hr (API Cpanel::EA4::Conf) evitano i setter, che
    # potrebbero rifiutare un valore vuoto.
    "$CPANEL_PERL" -I/usr/local/cpanel -MCpanel::EA4::Conf -MJSON::PP -e '
        local $/; open my $f, "<", shift or die "ea4-previous.json: $!"; my $prev = JSON::PP::decode_json(<$f>);
        my $c = Cpanel::EA4::Conf->instance; my $h = $c->as_hr;
        for my $k (sort keys %$prev) {
            if ($prev->{$k}{absent}) { delete $h->{$k} } else { $h->{$k} = $prev->{$k}{v} }
        }
        $c->save_from_hr($h);' "$B/ea4-previous.json" || {
        echo "  ✗ ROLLBACK INCOMPLETO: $EA4_CONF non ripristinato (Cpanel::EA4::Conf ha rifiutato il ripristino mirato)."
        echo "    Drop-in ed earlyoom sono già stati annullati. Ripristino manuale (perde le modifiche fatte dopo harden-06):"
        echo "      cp -a $B/ea4.conf $EA4_CONF && $REBUILD && httpd -t && systemctl restart httpd"
        echo "    poi rilancia questo rollback per togliere il blocco $MARK dall'include e controllare httpd.conf."
        exit 1
    }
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

# 4. Controllo: nessun valore applicato da harden-06 deve restare nel httpd.conf
# generato (a meno che ci fosse già prima). Il template cPanel decide cosa
# emettere, quindi si guarda il risultato, non solo ea4.conf.
norm() { sed -E 's/^[[:space:]]+//; s/[[:space:]]+/ /g; s/ $//' "$1" 2>/dev/null; }
left=""
IFS='|' read -ra applied <<< "$APPLIED_DIRECTIVES"
for d in "${applied[@]}"; do
    if norm "$HTTPD_CONF" | grep -qxF "$d" && ! norm "$B/httpd.conf.reference" | grep -qxF "$d"; then
        left+="    $d"$'\n'
    fi
done
grep -q "BEGIN $MARK" "$INCLUDE_FILE" 2>/dev/null && left+="    blocco $MARK in $INCLUDE_FILE"$'\n'
if [[ -n "$left" ]]; then
    echo "  ✗ ROLLBACK INCOMPLETO: in $HTTPD_CONF restano valori di harden-06:"
    printf '%s' "$left"
    echo "    Correggi da WHM (Global Configuration / Memory Usage Restrictions), poi $REBUILD e riavvia Apache."
    exit 1
fi
echo "  ✓ httpd.conf senza valori di harden-06"
echo "=== Rollback completato ==="
ROLLBACK_EOF
    chmod 700 "$BACKUP_DIR/rollback.sh"
    BACKUP_DONE=1
    ok "Backup in $BACKUP_DIR"
    ok "Rollback: bash $BACKUP_DIR/rollback.sh"
fi

umask 022   # il backup è privato (077), i file di configurazione scritti dopo no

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
        [[ "$missing" == *RLimit* ]] && warn "Su serverk01 (16/12) rlimit_cpu_soft=240 con rlimit_cpu_hard vuoto non produceva nessuna riga RLimitCPU: il template cPanel sembra emetterle solo con soft E hard impostati. Controlla le righe RLimit del httpd.conf generato."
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
    if ! swap_accounting_ok; then
        die "cgroup v1 senza swap accounting ($CGROUP_ROOT/memory/memory.memsw.limit_in_bytes assente): il limite non impedirebbe lo swap di Apache. Abilita swapaccount=1 oppure rilancia con ALLOW_NO_SWAP_ACCOUNTING=1 (contenimento parziale)"
    fi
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
    printf '%s\n' "  ${YELLOW}[DRY-RUN] Nessuna modifica applicata.${NC}"
    exit 0
fi
verify_guard || die "Verifica fallita: $VERIFY_FAILS problemi (vedi sopra). Rollback: bash $BACKUP_DIR/rollback.sh"
echo ""
ok "Fatto. Log: $LOG_FILE"
[[ $BACKUP_DONE -eq 1 ]] && ok "Rollback completo: bash $BACKUP_DIR/rollback.sh"
if [[ ! -f /etc/cron.d/k01-healthcheck ]]; then
    warn "k01-healthcheck non installato: senza, nessuno viene avvisato (monitor/install-k01-healthcheck.sh)"
fi
