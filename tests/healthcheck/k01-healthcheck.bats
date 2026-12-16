#!/usr/bin/env bats
# Tests for monitor/k01-healthcheck.sh.
# Run inside the test container: tests/healthcheck/run.sh
# Everything the script reads from the system is faked through K01_* variables
# or stub commands placed first in PATH; the HTTP probe and the Healthchecks.io
# ping go to a real local HTTP server (fake_http.py).

SCRIPT="$BATS_TEST_DIRNAME/../../monitor/k01-healthcheck.sh"

setup_file() {
    export FAKE_DIR="$BATS_FILE_TMPDIR/http"
    mkdir -p "$FAKE_DIR"
    python3 "$BATS_TEST_DIRNAME/fake_http.py" "$FAKE_DIR/port" "$FAKE_DIR/hc.log" 3>&- &
    echo $! > "$FAKE_DIR/pid"
    for _ in $(seq 50); do [[ -s "$FAKE_DIR/port" ]] && break; sleep 0.1; done
    [[ -s "$FAKE_DIR/port" ]]
}

teardown_file() {
    kill "$(cat "$FAKE_DIR/pid")" 2>/dev/null || true
}

setup() {
    PORT=$(cat "$FAKE_DIR/port")
    BASE="http://127.0.0.1:$PORT"
    T="$BATS_TEST_TMPDIR"
    : > "$FAKE_DIR/hc.log"
    mkdir -p "$T/bin" "$T/state" "$T/proc/4242"

    # Stub commands --------------------------------------------------------
    cat > "$T/bin/pgrep" <<'EOF'
#!/bin/bash
# pgrep -c -x php-cgi -> fake count; pgrep -x php-cgi -> fake PID list;
# exit 1 when nothing matches, like the real pgrep
if [[ " $* " == *" -c "* ]]; then
    n=$(cat "$FAKE_PHPCGI_FILE" 2>/dev/null || echo 0)
    echo "$n"; [[ "$n" -gt 0 ]]
else
    cat "$FAKE_PHPCGI_PIDS" 2>/dev/null; [[ -s "$FAKE_PHPCGI_PIDS" ]]
fi
EOF
    cat > "$T/bin/journalctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_JOURNAL_ARGS"
cat "$FAKE_JOURNAL" 2>/dev/null || true
EOF
    cat > "$T/bin/fake-sendmail" <<'EOF'
#!/bin/bash
[[ "$(cat "$FAKE_MAIL_EXIT_FILE" 2>/dev/null || echo 0)" == 0 ]] || { cat >/dev/null; exit 75; }
{ cat; echo "=====END====="; } >> "$FAKE_MAIL_LOG"
EOF
    chmod +x "$T/bin/"*
    export PATH="$T/bin:$PATH"
    export FAKE_PHPCGI_FILE="$T/phpcgi" FAKE_PHPCGI_PIDS="$T/phpcgi.pids" FAKE_JOURNAL="$T/journal" FAKE_JOURNAL_ARGS="$T/journal.args"
    export FAKE_MAIL_LOG="$T/mail.log" FAKE_MAIL_EXIT_FILE="$T/mail.exit"
    : > "$FAKE_MAIL_LOG"
    echo 3 > "$FAKE_PHPCGI_FILE"

    # Fake /proc ------------------------------------------------------------
    set_meminfo 8000000 4000000 5000000 5000000
    echo "0.50 0.40 0.30 1/200 4242" > "$T/loadavg"

    # Env file ----------------------------------------------------------------
    cat > "$T/alert.env" <<EOF
ALERT_TO="ops@example.invalid"
ALERT_FROM="k01@example.invalid"
HC_PING_URL="$BASE/hc/test-uuid"
PROBE_URLS="$BASE/ok"
PROBE_TIMEOUT=2
LOAD1_MAX=24
PHPCGI_MAX=100
EOF
    chmod 600 "$T/alert.env"

    export K01_ENV_FILE="$T/alert.env"
    export K01_STATE_DIR="$T/state"
    export K01_PROC_MEMINFO="$T/meminfo"
    export K01_PROC_LOADAVG="$T/loadavg"
    export K01_MAIL_CMD="$T/bin/fake-sendmail"
    export K01_GUARD_DROPIN="$T/no-guard.conf"
    export K01_HTTPD_MEMCG_DIR="$T/memcg"
    export K01_HTTPD_PIDFILE="$T/httpd.pid"
    export K01_PROC_ROOT="$T/proc"
    export K01_NOW=1000000
}

# MemTotal, MemAvailable, SwapTotal, SwapFree (kB)
set_meminfo() {
    cat > "$T/meminfo" <<EOF
MemTotal:       $1 kB
MemFree:          100000 kB
MemAvailable:   $2 kB
SwapTotal:      $3 kB
SwapFree:       $4 kB
EOF
}

run_hc() { run bash "$SCRIPT" "$@"; }
at() { export K01_NOW=$((1000000 + $1 * 60)); }   # minutes after t0
mails() { grep -c '=====END=====' "$FAKE_MAIL_LOG" || true; }
last_subject() { grep '^Subject:' "$FAKE_MAIL_LOG" | tail -1; }
hc_lines() { cat "$FAKE_DIR/hc.log"; }

# --- configuration ------------------------------------------------------------

@test "env file missing: refuses to run, exit 2, no mail, no ping" {
    rm -f "$T/alert.env"
    run_hc
    [ "$status" -eq 2 ]
    [[ "$output" == *"non trovato"* ]]
    [ "$(mails)" -eq 0 ]
    [ -z "$(hc_lines)" ]
}

@test "env file readable by others: refuses to run, exit 2" {
    chmod 644 "$T/alert.env"
    run_hc
    [ "$status" -eq 2 ]
    [[ "$output" == *"permessi"* ]]
    [ "$(mails)" -eq 0 ]
    [ -z "$(hc_lines)" ]
}

@test "env file without ALERT_TO: refuses to run, exit 2" {
    sed -i '/^ALERT_TO=/d' "$T/alert.env"
    run_hc
    [ "$status" -eq 2 ]
    [[ "$output" == *"ALERT_TO"* ]]
}

# --- healthy path -------------------------------------------------------------

@test "healthy: no mail, success ping to Healthchecks, state ok" {
    run_hc
    [ "$status" -eq 0 ]
    [ "$(mails)" -eq 0 ]
    grep -q "^POST /hc/test-uuid " "$FAKE_DIR/hc.log"
    ! grep -q "/fail" "$FAKE_DIR/hc.log"
    grep -q '^status=ok$' "$T/state/state"
}

# --- state machine: start -> reminder every 30 min -> recovered ----------------

@test "low MemAvailable: one alert, then quiet, reminder at 30 min, recovered once" {
    set_meminfo 8000000 400000 5000000 5000000     # 5 % available
    at 0; run_hc
    [ "$status" -eq 0 ]
    [ "$(mails)" -eq 1 ]
    [[ "$(last_subject)" == *"ALLARME"* ]]
    grep -q "MemAvailable" "$FAKE_MAIL_LOG"
    grep -q "^To: ops@example.invalid" "$FAKE_MAIL_LOG"
    grep -q "^From: k01@example.invalid" "$FAKE_MAIL_LOG"
    grep -q "^POST /hc/test-uuid/fail " "$FAKE_DIR/hc.log"

    at 1;  run_hc; [ "$(mails)" -eq 1 ]
    at 29; run_hc; [ "$(mails)" -eq 1 ]
    at 30; run_hc; [ "$(mails)" -eq 2 ]
    [[ "$(last_subject)" == *"PROMEMORIA"* ]]
    at 45; run_hc; [ "$(mails)" -eq 2 ]
    at 60; run_hc; [ "$(mails)" -eq 3 ]

    set_meminfo 8000000 4000000 5000000 5000000
    : > "$FAKE_DIR/hc.log"
    at 61; run_hc
    [ "$(mails)" -eq 4 ]
    [[ "$(last_subject)" == *"RISOLTO"* ]]
    grep -q "^POST /hc/test-uuid " "$FAKE_DIR/hc.log"
    ! grep -q "/fail" "$FAKE_DIR/hc.log"
    at 62; run_hc; [ "$(mails)" -eq 4 ]
}

@test "swap used above threshold raises an alert" {
    set_meminfo 8000000 4000000 5000000 1000000    # 80 % swap used
    run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "Swap" "$FAKE_MAIL_LOG"
}

@test "load above threshold raises an alert" {
    echo "30.00 10.00 5.00 1/200 4242" > "$T/loadavg"
    run_hc
    [ "$(mails)" -eq 1 ]
    grep -qi "load" "$FAKE_MAIL_LOG"
}

@test "too many php-cgi processes raises an alert" {
    echo 150 > "$FAKE_PHPCGI_FILE"
    run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "php-cgi" "$FAKE_MAIL_LOG"
}

# --- HTTP probe -----------------------------------------------------------------

@test "probe HTTP 500: alert only at the 3rd consecutive failure" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/ok $BASE/err\"|" "$T/alert.env"
    at 0; run_hc; [ "$(mails)" -eq 0 ]
    at 1; run_hc; [ "$(mails)" -eq 0 ]
    at 2; run_hc; [ "$(mails)" -eq 1 ]
    grep -q "$BASE/err" "$FAKE_MAIL_LOG"
    ! grep -q "$BASE/ok:" "$FAKE_MAIL_LOG"
}

@test "Healthchecks /fail body never contains the probe URLs (client domains)" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/ok $BASE/err\"|" "$T/alert.env"
    at 0; run_hc
    at 1; run_hc
    : > "$FAKE_DIR/hc.log"
    at 2; run_hc
    grep -q "^POST /hc/test-uuid/fail .*Probe #2" "$FAKE_DIR/hc.log"
    ! grep -q "/err" "$FAKE_DIR/hc.log"
    grep -q "$BASE/err" "$FAKE_MAIL_LOG"      # the email (to the admin) keeps the URL
}

@test "probe success resets the consecutive failure counter" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/flaky\"|" "$T/alert.env"
    echo 500 > "$FAKE_DIR/flaky"
    at 0; run_hc
    at 1; run_hc
    echo 200 > "$FAKE_DIR/flaky"
    at 2; run_hc
    echo 500 > "$FAKE_DIR/flaky"
    at 3; run_hc
    at 4; run_hc
    [ "$(mails)" -eq 0 ]
    at 5; run_hc
    [ "$(mails)" -eq 1 ]
}

@test "probe URL removed from config: its failure counter is dropped" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/err\"|" "$T/alert.env"
    at 0; run_hc
    at 1; run_hc
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/ok\"|" "$T/alert.env"
    at 2; run_hc
    [ "$(grep -c '^probe_' "$T/state/state")" -eq 1 ]
}

@test "probe timeout counts as failure" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/slow\"|; s|^PROBE_TIMEOUT=.*|PROBE_TIMEOUT=1|" "$T/alert.env"
    at 0; run_hc
    at 1; run_hc
    at 2; run_hc
    [ "$(mails)" -eq 1 ]
    grep -qi "timeout" "$FAKE_MAIL_LOG"
}

@test "probe DNS failure counts as failure" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"http://k01-test.invalid/\"|" "$T/alert.env"
    at 0; run_hc
    at 1; run_hc
    at 2; run_hc
    [ "$(mails)" -eq 1 ]
    grep -qi "DNS" "$FAKE_MAIL_LOG"
}

# --- unhappy paths of the alert channels -----------------------------------------

@test "mailer fails: state not advanced, retried next run, Healthchecks still told" {
    set_meminfo 8000000 400000 5000000 5000000
    echo 75 > "$FAKE_MAIL_EXIT_FILE"
    at 0; run_hc
    [ "$status" -eq 0 ]
    [ "$(mails)" -eq 0 ]
    [[ "$output" == *"invio email fallito"* ]]
    grep -q "^POST /hc/test-uuid/fail " "$FAKE_DIR/hc.log"
    echo 0 > "$FAKE_MAIL_EXIT_FILE"
    at 1; run_hc
    [ "$(mails)" -eq 1 ]
    [[ "$(last_subject)" == *"ALLARME"* ]]
}

@test "recovered mail fails: retried on the next run" {
    set_meminfo 8000000 400000 5000000 5000000
    at 0; run_hc; [ "$(mails)" -eq 1 ]
    set_meminfo 8000000 4000000 5000000 5000000
    echo 75 > "$FAKE_MAIL_EXIT_FILE"
    at 1; run_hc; [ "$(mails)" -eq 1 ]
    echo 0 > "$FAKE_MAIL_EXIT_FILE"
    at 2; run_hc; [ "$(mails)" -eq 2 ]
    [[ "$(last_subject)" == *"RISOLTO"* ]]
}

@test "Healthchecks unreachable: run completes, alert mail still sent" {
    sed -i "s|^HC_PING_URL=.*|HC_PING_URL=\"http://127.0.0.1:9/hc/x\"|" "$T/alert.env"
    set_meminfo 8000000 400000 5000000 5000000
    run_hc
    [ "$status" -eq 0 ]
    [ "$(mails)" -eq 1 ]
    [[ "$output" == *"ping Healthchecks fallito"* ]]
}

@test "concurrent run: second instance exits quietly when the lock is held" {
    set_meminfo 8000000 400000 5000000 5000000
    exec 9>"$T/state/lock"
    flock -n 9
    run_hc
    [ "$status" -eq 0 ]
    [ "$(mails)" -eq 0 ]
    [ -z "$(hc_lines)" ]
    exec 9>&-
}

# --- containment events -------------------------------------------------------------

@test "earlyoom kill in the journal: one event mail, not repeated" {
    cat > "$FAKE_JOURNAL" <<'EOF'
sending SIGTERM to process 3101 uid 99 "php-cgi": badness 912, VmRSS 51 MiB
EOF
    at 0; run_hc
    [ "$(mails)" -eq 1 ]
    [[ "$(last_subject)" == *"earlyoom"* ]]
    grep -q 'php-cgi' "$FAKE_MAIL_LOG"
    : > "$FAKE_JOURNAL"
    at 1; run_hc
    [ "$(mails)" -eq 1 ]
    # the second query starts where the first one stopped
    tail -1 "$FAKE_JOURNAL_ARGS" | grep -q -- "--since @1000000"
}

@test "earlyoom startup lines (thresholds) are not reported as kills" {
    # real earlyoom 1.6.2 startup output, captured in the container test
    cat > "$FAKE_JOURNAL" <<'EOF'
earlyoom 1.6.2
mem total: 7937 MiB, swap total:    0 MiB
sending SIGTERM when mem <= 10.00% and swap <= 10.00%,
        SIGKILL when mem <=  5.00% and swap <=  5.00%
Preferring to kill process names that match regex '^php-cgi$'
EOF
    run_hc
    [ "$(mails)" -eq 0 ]
}

@test "Apache cgroup OOM kills: baseline silent, increase mails once" {
    mkdir -p "$T/memcg"
    printf 'oom_kill_disable 0\nunder_oom 0\noom_kill 4\n' > "$T/memcg/memory.oom_control"
    at 0; run_hc; [ "$(mails)" -eq 0 ]
    printf 'oom_kill_disable 0\nunder_oom 0\noom_kill 9\n' > "$T/memcg/memory.oom_control"
    at 1; run_hc; [ "$(mails)" -eq 1 ]
    [[ "$(last_subject)" == *"limite memoria Apache"* ]]
    grep -q '5 process' "$FAKE_MAIL_LOG"
    at 2; run_hc; [ "$(mails)" -eq 1 ]
}

@test "Apache cgroup OOM kills on cgroup v2 (memory.events)" {
    mkdir -p "$T/memcg"
    printf 'low 0\nhigh 0\nmax 3\noom 1\noom_kill 1\n' > "$T/memcg/memory.events"
    at 0; run_hc
    printf 'low 0\nhigh 0\nmax 9\noom 3\noom_kill 3\n' > "$T/memcg/memory.events"
    at 1; run_hc
    [ "$(mails)" -eq 1 ]
    grep -q '2 process' "$FAKE_MAIL_LOG"
}

@test "guard installed and Apache master outside httpd.service: alert" {
    touch "$T/guard.conf"
    export K01_GUARD_DROPIN="$T/guard.conf"
    echo 4242 > "$T/httpd.pid"
    printf '11:memory:/user.slice\n1:name=systemd:/user.slice\n' > "$T/proc/4242/cgroup"
    run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "httpd.service" "$FAKE_MAIL_LOG"
}

@test "guard installed and a php-cgi outside httpd.service: alert" {
    touch "$T/guard.conf"
    export K01_GUARD_DROPIN="$T/guard.conf"
    echo 4242 > "$T/httpd.pid"
    printf '11:memory:/system.slice/httpd.service\n' > "$T/proc/4242/cgroup"
    mkdir -p "$T/proc/5001" "$T/proc/5002"
    printf '11:memory:/system.slice/httpd.service\n' > "$T/proc/5001/cgroup"
    printf '11:memory:/user.slice/user-0.slice\n' > "$T/proc/5002/cgroup"
    printf '5001\n5002\n' > "$FAKE_PHPCGI_PIDS"
    run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "php-cgi.*5002" "$FAKE_MAIL_LOG"
    ! grep -q "5001" "$FAKE_MAIL_LOG"
}

@test "guard installed and Apache master inside httpd.service: no alert" {
    touch "$T/guard.conf"
    export K01_GUARD_DROPIN="$T/guard.conf"
    echo 4242 > "$T/httpd.pid"
    printf '11:memory:/system.slice/httpd.service\n1:name=systemd:/system.slice/httpd.service\n' > "$T/proc/4242/cgroup"
    run_hc
    [ "$(mails)" -eq 0 ]
}

# --- S-1: hybrid cgroup v1 ------------------------------------------------------------

@test "hybrid v1: php-cgi memory moved to an LVE while 0:: says httpd.service -> alert" {
    touch "$T/guard.conf"; export K01_GUARD_DROPIN="$T/guard.conf"
    echo 4242 > "$T/httpd.pid"
    printf '10:memory:/system.slice/httpd.service\n1:name=systemd:/system.slice/httpd.service\n0::/system.slice/httpd.service\n' > "$T/proc/4242/cgroup"
    mkdir -p "$T/proc/5002"
    printf '10:memory:/lve/1001\n1:name=systemd:/system.slice/httpd.service\n0::/system.slice/httpd.service\n' > "$T/proc/5002/cgroup"
    echo 5002 > "$FAKE_PHPCGI_PIDS"
    run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "php-cgi.*5002" "$FAKE_MAIL_LOG"
}

# --- S-3: event mails at most once per REMIND_MIN ---------------------------------------

@test "earlyoom kills on 5 consecutive runs: 1 mail, then 1 more after 30 min with the count" {
    for m in 0 1 2 3 4; do
        echo "sending SIGTERM to process 31$m uid 99 \"php-cgi\": badness 900, VmRSS 50 MiB" > "$FAKE_JOURNAL"
        at $m; run_hc
    done
    [ "$(mails)" -eq 1 ]
    : > "$FAKE_JOURNAL"
    at 20; run_hc
    [ "$(mails)" -eq 1 ]
    echo "sending SIGTERM to process 3199 uid 99 \"php-cgi\": badness 900, VmRSS 50 MiB" > "$FAKE_JOURNAL"
    at 30; run_hc
    [ "$(mails)" -eq 2 ]
    tail -40 "$FAKE_MAIL_LOG" | grep -q "5 process"     # 4 kills at min 1-4 + 1 at min 30
}

@test "cgroup OOM kills on 5 consecutive runs: 1 mail, then 1 more after 30 min with the count" {
    mkdir -p "$T/memcg"
    for m in 0 1 2 3 4 5; do
        printf 'oom_kill %s\n' "$((m * 10))" > "$T/memcg/memory.oom_control"
        at $m; run_hc
    done
    [ "$(mails)" -eq 1 ]
    printf 'oom_kill 70\n' > "$T/memcg/memory.oom_control"
    at 31; run_hc
    [ "$(mails)" -eq 2 ]
    tail -40 "$FAKE_MAIL_LOG" | grep -q "60 process"    # 10 -> 70 since the first mail (min 1)
}

@test "event mail that fails is retried next run with the accumulated count" {
    echo 75 > "$FAKE_MAIL_EXIT_FILE"
    echo 'sending SIGTERM to process 3101 uid 99 "php-cgi": badness 900, VmRSS 50 MiB' > "$FAKE_JOURNAL"
    at 0; run_hc
    [ "$(mails)" -eq 0 ]
    echo 0 > "$FAKE_MAIL_EXIT_FILE"
    echo 'sending SIGTERM to process 3102 uid 99 "php-cgi": badness 900, VmRSS 50 MiB' > "$FAKE_JOURNAL"
    at 1; run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "2 process" "$FAKE_MAIL_LOG"
}

# --- S-4: php-cgi threshold follows MaxRequestWorkers -----------------------------------

@test "PHPCGI_MAX default = 80% of MaxRequestWorkers in httpd.conf" {
    sed -i '/^PHPCGI_MAX=/d' "$T/alert.env"
    printf 'ServerLimit 256\nMaxRequestWorkers 75\n' > "$T/httpd.conf"
    export K01_HTTPD_CONF="$T/httpd.conf"
    echo 60 > "$FAKE_PHPCGI_FILE"; at 0; run_hc; [ "$(mails)" -eq 0 ]
    echo 61 > "$FAKE_PHPCGI_FILE"; at 1; run_hc; [ "$(mails)" -eq 1 ]
    grep -q "php-cgi: 61 processi (soglia 60)" "$FAKE_MAIL_LOG"
}

@test "PHPCGI_MAX default falls back to 60 without httpd.conf" {
    sed -i '/^PHPCGI_MAX=/d' "$T/alert.env"
    export K01_HTTPD_CONF="$T/missing.conf"
    echo 61 > "$FAKE_PHPCGI_FILE"; run_hc
    grep -q "soglia 60" "$FAKE_MAIL_LOG"
}

# --- N-7: probe URL handling ----------------------------------------------------------------

@test "probe follows redirects and needs a final 2xx" {
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/redir-ok $BASE/redir-err\"|" "$T/alert.env"
    at 0; run_hc; at 1; run_hc; at 2; run_hc
    [ "$(mails)" -eq 1 ]
    grep -q "$BASE/redir-err: HTTP 500" "$FAKE_MAIL_LOG"
    ! grep -q "$BASE/redir-ok:" "$FAKE_MAIL_LOG"
}

@test "probe URLs are not glob-expanded" {
    mkdir -p "$T/cwd/http:/127.0.0.1:$PORT"
    touch "$T/cwd/http:/127.0.0.1:$PORT/ok_x=1"
    sed -i "s|^PROBE_URLS=.*|PROBE_URLS=\"$BASE/ok?x=1\"|" "$T/alert.env"
    cd "$T/cwd"
    at 0; run_hc; at 1; run_hc; at 2; run_hc
    [ "$(mails)" -eq 0 ]
}

# --- manual test -------------------------------------------------------------------

@test "--test sends a test mail and a success ping" {
    run_hc --test
    [ "$status" -eq 0 ]
    [ "$(mails)" -eq 1 ]
    [[ "$(last_subject)" == *"TEST"* ]]
    grep -q "^POST /hc/test-uuid " "$FAKE_DIR/hc.log"
}
