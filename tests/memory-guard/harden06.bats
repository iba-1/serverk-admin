#!/usr/bin/env bats
# Unit tests for harden-06-memory-guard.sh functions, against fixtures copied
# from serverk01 (cgroup v1 legacy mode, read-only on 16 Dec 2026), plus a v1
# hybrid fixture. The script is sourced (it stops before MAIN when sourced);
# /sys/fs/cgroup, /proc, httpd.conf and system commands are faked.
# Run: tests/healthcheck/run.sh tests/memory-guard/harden06.bats

SCRIPT="${H06_SCRIPT:-$BATS_TEST_DIRNAME/../../harden-06-memory-guard.sh}"   # H06_SCRIPT: run against another version
LIMIT=5368709120          # 5120 MB
UNLIMITED=9223372036854771712

setup() {
    T="$BATS_TEST_TMPDIR"
    mkdir -p "$T/bin" "$T/proc" "$T/cg/memory/system.slice/httpd.service" "$T/conf"
    CG="$T/cg/memory/system.slice/httpd.service"
    echo "$LIMIT" > "$CG/memory.limit_in_bytes"
    echo "$LIMIT" > "$CG/memory.memsw.limit_in_bytes"
    echo "$UNLIMITED" > "$T/cg/memory/memory.memsw.limit_in_bytes"   # swap accounting ON (server)
    touch "$T/conf/k01-memory-guard.conf"
    echo 100 > "$T/httpd.pid"
    # Apache master 100, cgid 101, php-cgi 102 and 103 (server's legacy v1 format)
    printf '100 1\n101 100\n102 101\n103 101\n' > "$T/ps.out"
    for p in 100 101 102 103; do proc_v1 "$p" /system.slice/httpd.service; done
    printf '102\n103\n' > "$T/phpcgi.pids"

    cat > "$T/bin/systemctl" <<'EOF'
#!/bin/bash
[[ "$*" == *"-p MemoryLimit"* ]] && { cat "$FAKE_MEMLIMIT"; exit 0; }
exit 0
EOF
    cat > "$T/bin/ps" <<'EOF'
#!/bin/bash
cat "$FAKE_PS"
EOF
    cat > "$T/bin/pgrep" <<'EOF'
#!/bin/bash
cat "$FAKE_PHPCGI_PIDS" 2>/dev/null; [[ -s "$FAKE_PHPCGI_PIDS" ]]
EOF
    chmod +x "$T/bin/"*
    echo "$LIMIT" > "$T/memlimit"
    export FAKE_MEMLIMIT="$T/memlimit" FAKE_PS="$T/ps.out" FAKE_PHPCGI_PIDS="$T/phpcgi.pids"
}

# proc_v1 PID MEMORY_PATH [UNIFIED_PATH]  (third arg adds a hybrid-mode 0:: line)
proc_v1() {
    mkdir -p "$T/proc/$1"
    {
        echo "12:pids:$2"
        echo "10:memory:$2"
        echo "4:cpu,cpuacct:$2"
        echo "1:name=systemd:/system.slice/httpd.service"
        [[ -n "${3:-}" ]] && echo "0::$3"
    } > "$T/proc/$1/cgroup"
    echo "php-cgi" > "$T/proc/$1/comm"
}

# Runs a snippet with the script's functions loaded and the fakes wired in.
h6() {
    run env PATH="$T/bin:$PATH" bash -c "
        source '$SCRIPT'
        LOG_FILE=/dev/null CGROUP_ROOT='$T/cg' PROC_ROOT='$T/proc'
        HTTPD_PIDFILE='$T/httpd.pid' DROPIN='$T/conf/k01-memory-guard.conf'
        HTTPD_CONF='$T/conf/httpd.conf' VERIFY_PHP_WAIT=1
        $1"
}

# --- S-1: cgroup membership in legacy and hybrid v1 ----------------------------------

@test "v1 legacy (server format): master, children and php-cgi inside -> verify passes" {
    h6 'verify_cgroup; verify_php_cgi; echo "fails=$VERIFY_FAILS"'
    [[ "$output" == *"fails=0"* ]]
    [[ "$output" == *"3 discendenti"* ]]
}

@test "v1 hybrid, all inside (memory line and 0:: line agree) -> inside" {
    proc_v1 102 /system.slice/httpd.service /system.slice/httpd.service
    h6 'in_httpd_cgroup 102 && echo INSIDE'
    [[ "$output" == *INSIDE* ]]
}

@test "v1 hybrid, memory controller moved to an LVE while 0:: still says httpd.service -> outside" {
    proc_v1 102 /lve/1001 /system.slice/httpd.service
    h6 'in_httpd_cgroup 102 || echo OUTSIDE'
    [[ "$output" == *OUTSIDE* ]]
    h6 'verify_cgroup; echo "fails=$VERIFY_FAILS"'
    [[ "$output" == *"102(php-cgi)"* ]]
    [[ "$output" != *"fails=0"* ]]
}

@test "pure v2 (only 0:: line) still works" {
    mkdir -p "$T/proc/200"; echo "0::/system.slice/httpd.service" > "$T/proc/200/cgroup"
    mkdir -p "$T/proc/201"; echo "0::/user.slice" > "$T/proc/201/cgroup"
    h6 'in_httpd_cgroup 200 && echo A; in_httpd_cgroup 201 || echo B'
    [[ "$output" == *A*B* ]]
}

# --- limit and swap accounting (S-2) ----------------------------------------------------

@test "kernel limit still unlimited (today's server value) -> verify fails" {
    echo "$UNLIMITED" > "$CG/memory.limit_in_bytes"
    h6 'verify_cgroup; echo "fails=$VERIFY_FAILS"'
    [[ "$output" != *"fails=0"* ]]
    [[ "$output" == *"memory.limit_in_bytes"* ]]
}

@test "memsw different from the limit -> verify fails (Apache could swap)" {
    echo "$UNLIMITED" > "$CG/memory.memsw.limit_in_bytes"
    h6 'verify_cgroup; echo "fails=$VERIFY_FAILS"'
    [[ "$output" != *"fails=0"* ]]
    [[ "$output" == *"memsw"* ]]
}

@test "no swap accounting on v1 -> verify fails unless ALLOW_NO_SWAP_ACCOUNTING=1" {
    rm "$CG/memory.memsw.limit_in_bytes" "$T/cg/memory/memory.memsw.limit_in_bytes"
    h6 'verify_cgroup; echo "fails=$VERIFY_FAILS"'
    [[ "$output" != *"fails=0"* ]]
    [[ "$output" == *"ALLOW_NO_SWAP_ACCOUNTING"* ]]
    h6 'ALLOW_NO_SWAP_ACCOUNTING=1; verify_cgroup; echo "fails=$VERIFY_FAILS"'
    [[ "$output" == *"fails=0"* ]]
    [[ "$output" == *"parziale"* ]]
}

@test "phase 2 pre-check refuses v1 without swap accounting unless allowed" {
    rm "$T/cg/memory/memory.memsw.limit_in_bytes"
    h6 'swap_accounting_ok && echo OK || echo REFUSED'
    [[ "$output" == *REFUSED* ]]
    h6 'ALLOW_NO_SWAP_ACCOUNTING=1; swap_accounting_ok && echo OK'
    [[ "$output" == *OK* ]]
}

@test "earlyoom default swap threshold is 50%" {
    h6 'echo "swap=$EARLYOOM_SWAP_PCT"'
    [[ "$output" == *"swap=50"* ]]
}

# --- earlyoom regexes against the exact comm names seen on the server --------------------

@test "earlyoom --avoid matches every protected comm name; --prefer only php-cgi" {
    h6 '
        for n in "cpsrvd (SSL) - " "lfd - sleeping" clamd spamd mariadbd dovecot pdns_server sshd tailwatchd exim httpd crond chkservd systemd; do
            grep -Eq "$EARLYOOM_AVOID" <<<"$n" || echo "NOT-AVOIDED:$n"
        done
        grep -Eq "$EARLYOOM_AVOID" <<<php-cgi && echo "PHP-AVOIDED"
        grep -Eq "$EARLYOOM_PREFER" <<<php-cgi || echo "PHP-NOT-PREFERRED"
        grep -Eq "$EARLYOOM_PREFER" <<<mariadbd && echo "DB-PREFERRED"
        echo done'
    [ "$output" = "done" ]
}

# --- N-2: sizing from the httpd.conf in use -------------------------------------------------

@test "ThreadsPerChild is read from httpd.conf and drives MaxRequestWorkers" {
    printf 'ServerLimit 256\nThreadsPerChild 20\nMaxRequestWorkers 150\n' > "$T/conf/httpd.conf"
    h6 'compute_sizing; echo "tpc=$THREADS_PER_CHILD mrw=$MAX_REQUEST_WORKERS"'
    [[ "$output" == *"tpc=20 mrw=80"* ]]
}

@test "without ThreadsPerChild in httpd.conf the default is 25 (75 workers)" {
    printf 'MaxRequestWorkers 150\n' > "$T/conf/httpd.conf"
    h6 'compute_sizing; echo "tpc=$THREADS_PER_CHILD mrw=$MAX_REQUEST_WORKERS"'
    [[ "$output" == *"tpc=25 mrw=75"* ]]
}

@test "ServerLimit is compared in processes (workers / ThreadsPerChild), not in workers" {
    h6 'THREADS_PER_CHILD=25; MAX_REQUEST_WORKERS=75; serverlimit_ok 3 && echo OK3; serverlimit_ok 2 || echo NO2'
    [[ "$output" == *OK3*NO2* ]]
}

# --- N-3: memory_limit pre-flight -----------------------------------------------------------

@test "memory_limit pre-flight: per-site php.ini/.user.ini, bytes, -1; 512M warns" {
    S="$T/home"
    mkdir -p "$S/u1/public_html" "$S/u2/public_html/app" "$S/u3/public_html" "$S/u4/public_html" "$S/u5/public_html"
    echo "memory_limit = 128M" > "$S/u1/public_html/php.ini"
    echo "memory_limit=512M"   > "$S/u2/public_html/app/.user.ini"
    echo "memory_limit = 134217728" > "$S/u3/public_html/php.ini"
    echo "memory_limit = 805306368" > "$S/u4/public_html/php.ini"
    echo "memory_limit = -1" > "$S/u5/public_html/.user.ini"
    h6 "PHP_INI_GLOBAL=(); SITES_ROOT='$S'; check_memory_limits"
    [[ "$output" == *"u2/public_html/app/.user.ini"*"512M"* ]]
    [[ "$output" == *"u4/public_html/php.ini"* ]]
    [[ "$output" == *"u5/public_html/.user.ini"*"-1"* ]]
    [[ "$output" != *"u1/"* ]]
    [[ "$output" != *"u3/"* ]]
}

@test "PHP virtual overhead defaults to the measured 400 MB: 368M fits RLimitMEM 768, 369M warns" {
    S="$T/home"
    mkdir -p "$S/a/public_html" "$S/b/public_html"
    echo "memory_limit = 368M" > "$S/a/public_html/php.ini"
    echo "memory_limit = 369M" > "$S/b/public_html/php.ini"
    h6 "PHP_INI_GLOBAL=(); SITES_ROOT='$S'; echo overhead=\$PHP_VIRT_OVERHEAD_MB; check_memory_limits"
    [[ "$output" == *"overhead=400"* ]]
    [[ "$output" == *"b/public_html/php.ini"* ]]
    [[ "$output" != *"a/public_html/php.ini"* ]]
}

@test "memory_limit payload PATH[\$(cmd)] does not run as root (set -u does not stop a set name)" {
    S="$T/home"
    mkdir -p "$S/evil/public_html"
    printf 'memory_limit = PATH[$(touch${IFS}%s/pwned-path)]M\n' "$T" > "$S/evil/public_html/.user.ini"
    h6 "PHP_INI_GLOBAL=(); SITES_ROOT='$S'; check_memory_limits; echo rc=\$?"
    [ ! -e "$T/pwned-path" ]
    [[ "$output" == *"rc=0"* ]]
}

@test "memory_limit pre-flight never evaluates file content (site users write .user.ini; we run as root)" {
    S="$T/home"
    mkdir -p "$S/evil/public_html" "$S/ok/public_html"
    printf 'memory_limit = x[$(touch${IFS}%s/pwned-m)]M\n' "$T" > "$S/evil/public_html/.user.ini"
    printf 'memory_limit = y[$(touch${IFS}%s/pwned-g)]G\n' "$T" > "$S/evil/public_html/php.ini"
    mkdir -p "$S/evil2/public_html" "$S/evil3/public_html"
    printf 'memory_limit = z[$(touch${IFS}%s/pwned-b)]\n' "$T" > "$S/evil2/public_html/php.ini"
    printf 'memory_limit = a[$(touch %s/pwned-space)]M\n' "$T" > "$S/evil3/public_html/.user.ini"
    echo "memory_limit = 0x7fffffff" > "$S/ok/public_html/php.ini"
    h6 "PHP_INI_GLOBAL=(); SITES_ROOT='$S'; check_memory_limits; echo rc=\$?"
    [ ! -e "$T/pwned-m" ]
    [ ! -e "$T/pwned-g" ]
    [ ! -e "$T/pwned-b" ]
    [ ! -e "$T/pwned-space" ]
    [[ "$output" == *"rc=0"* ]]
    [[ "$output" == *"evil/public_html/.user.ini"*"non riconosciuto"* ]]
}

@test "memory_limit pre-flight output carries no terminal escapes from site files or paths" {
    S="$T/home"
    mkdir -p "$S/esc/public_html" "$S/d\\033[2J/public_html"
    printf 'memory_limit = \\033]0;pwn\\007\n' > "$S/esc/public_html/.user.ini"
    echo "memory_limit = 512M" > "$S/d\\033[2J/public_html/php.ini"
    h6 "PHP_INI_GLOBAL=(); SITES_ROOT='$S'; check_memory_limits"
    [[ "$output" == *"esc/public_html/.user.ini"* ]]
    [[ "$output" == *"512M"* ]]
    [[ "$output" != *$'\e]0;pwn'* ]]
    [[ "$output" != *$'\e[2J'* ]]
}

@test "D-1: a newline in a site directory name does not make the scan read another path" {
    S="$T/home"
    nl=$'\n'
    abs="/k01d1-$$-$BATS_TEST_NUMBER"
    # directory "x<newline>" containing $abs: find prints ".../x" and "$abs/php.ini"
    mkdir -p "$S/u/public_html/x${nl}${abs}" "$abs"
    echo "memory_limit = 128M" > "$S/u/public_html/x${nl}${abs}/php.ini"     # the real file: fine
    echo "memory_limit = 999G" > "$abs/php.ini"                              # what a line split would read
    h6 "PHP_INI_GLOBAL=(); SITES_ROOT='$S'; check_memory_limits"
    [[ "$output" != *"999G"* ]]
    [[ "$output" != *"$abs/php.ini"* ]]
}

@test "D-2: child process names and log text never become terminal escapes" {
    proc_v1 103 /user.slice                        # php-cgi 103 outside Apache's cgroup
    printf 'a\033[2Jb' > "$T/proc/103/comm"        # raw ESC in the process name
    h6 'verify_cgroup; warn "literal \\033[3J text"'
    [[ "$output" == *"103(a??2Jb)"* ]]
    [[ "$output" != *$'\e[2J'* ]]
    [[ "$output" != *$'\e[3J'* ]]
    [[ "$output" == *'literal \033[3J text'* ]]
}

# --- N-4: module detection must not depend on a SIGPIPE race -------------------------------

@test "mod_cgid detected even when httpd -M prints a lot after it" {
    cat > "$T/bin/httpd" <<'EOF'
#!/bin/bash
echo " cgid_module (shared)"
for i in $(seq 200000); do echo " filler_${i}_module (shared)"; done
EOF
    chmod +x "$T/bin/httpd"
    h6 'set -o pipefail; has_cgid && echo FOUND'
    [[ "$output" == *FOUND* ]]
}
