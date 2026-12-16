#!/usr/bin/env bash
# Runs INSIDE the memory-guard test container (see run.sh). Prints PASS/FAIL
# lines and exits non-zero if any check fails.
set -uo pipefail
H=/repo/harden-06-memory-guard.sh
HC=/repo/monitor/k01-healthcheck.sh
FAILS=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILS=$((FAILS + 1)); }
check() { local d="$1"; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
step() { echo; echo "=== $1 ==="; }
# /proc/meminfo here is the whole Docker VM (shared with other containers):
# used only for earlyoom's threshold, which reads the same file.
avail_pct() { awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{print int(a*100/t)}' /proc/meminfo; }
# This container's own anonymous memory (cgroup namespace root), in MB.
anon_mb() { awk '$1=="anon"{print int($2/1048576)}' /sys/fs/cgroup/memory.stat; }
memcg=/sys/fs/cgroup/system.slice/httpd.service

snapshot() {
    local f
    for f in /etc/cpanel/ea4/ea4.conf /etc/apache2/conf.d/includes/pre_main_global.conf \
             /etc/apache2/conf.d/includes/pre_virtualhost_global.conf /etc/apache2/conf/httpd.conf \
             /etc/default/earlyoom; do
        if [[ -e "$f" ]]; then sha256sum "$f"; else echo "absent $f"; fi
    done
    find /etc/systemd/system/httpd.service.d -type f 2>/dev/null | sort | xargs -r sha256sum
    rpm -q earlyoom 2>/dev/null || echo "earlyoom not installed"
    systemctl show httpd -p MemoryLimit
}

# Healthcheck wired to a stub mailer so its event mails can be inspected.
HCD=/root/hc-test; mkdir -p "$HCD"
printf 'ALERT_TO=ops@example.invalid\nALERT_FROM=k01@example.invalid\nPROBE_URLS=http://127.0.0.1/cgi-bin/php-cgi?mb=1\\&hold=0\nPHPCGI_MAX=1000\nLOAD1_MAX=1000\nSWAP_USED_MAX_PCT=100\nMEM_AVAIL_MIN_PCT=1\n' > "$HCD/env"
chmod 600 "$HCD/env"
printf '#!/bin/bash\ncat >> %s/mail.log\necho =====END===== >> %s/mail.log\n' "$HCD" "$HCD" > "$HCD/mailer"; chmod +x "$HCD/mailer"
run_hc() { K01_ENV_FILE="$HCD/env" K01_STATE_DIR="$HCD/state" K01_MAIL_CMD="$HCD/mailer" bash "$HC" >> "$HCD/hc.out" 2>&1; }

cp -a /etc/cpanel/ea4/ea4.conf /root/ea4.orig
cp -a /etc/apache2/conf/httpd.conf /root/httpd.conf.orig
BASE_PCT=$(avail_pct)
export HTTPD_MEMORY_LIMIT_MB=512
export EARLYOOM_MEM_PCT=$((BASE_PCT - 15)) EARLYOOM_SWAP_PCT=100
echo "Baseline MemAvailable ${BASE_PCT}% -> test earlyoom threshold ${EARLYOOM_MEM_PCT}% (swap condition disabled with 100)"

step "dry-run changes nothing"
before=$(snapshot)
out=$(bash "$H" --dry-run 2>&1); rc=$?
echo "$out" | tail -5
check "dry-run exit 0" test "$rc" -eq 0
check "dry-run: files, drop-in, packages identical" test "$before" == "$(snapshot)"

step "apply"
bash "$H" --yes > /root/apply.log 2>&1; rc=$?
tail -25 /root/apply.log
check "apply exit 0" test "$rc" -eq 0
check "httpd -t OK" httpd -t
check "httpd active" systemctl is-active -q httpd
check "Timeout 60 in generated httpd.conf" grep -qx 'Timeout 60' /etc/apache2/conf/httpd.conf
check "RLimitMEM in generated httpd.conf" grep -q '^RLimitMEM ' /etc/apache2/conf/httpd.conf
check "CGIDScriptTimeout in EA4 include" grep -q 'CGIDScriptTimeout 60' /etc/apache2/conf.d/includes/pre_virtualhost_global.conf
check "existing include content preserved" grep -q 'LimitRequestBody 12582912' /etc/apache2/conf.d/includes/pre_virtualhost_global.conf
check "systemd MemoryLimit=512M on httpd.service" test "$(systemctl show httpd -p MemoryLimit --value)" == 536870912
check "cgroup memory.max = 512M" test "$(cat $memcg/memory.max)" == 536870912
check "Apache master in httpd.service cgroup" grep -q 'httpd.service$' /proc/$(cat /run/apache2/httpd.pid)/cgroup
check "earlyoom active" systemctl is-active -q earlyoom
check "earlyoom prefers php-cgi" grep -q 'php-cgi' /etc/default/earlyoom
check "earlyoom swap threshold from EARLYOOM_SWAP_PCT (default 50: unit test)" grep -q -- "-s $EARLYOOM_SWAP_PCT " /etc/default/earlyoom
check "ThreadsPerChild read from httpd.conf" grep -q 'ThreadsPerChild: 25' /root/apply.log
check "generated httpd.conf is 0644 (umask restored after backup)" test "$(stat -c %a /etc/apache2/conf/httpd.conf)" == 644
check "drop-in dir is 0755" test "$(stat -c %a /etc/systemd/system/httpd.service.d)" == 755
check "include file is 0644" test "$(stat -c %a /etc/apache2/conf.d/includes/pre_virtualhost_global.conf)" == 644
check "earlyoom started with the php-cgi preference" bash -c "journalctl -u earlyoom -o cat --no-pager | grep -q 'php-cgi'"
check "normal PHP request still served (200)" test "$(curl -s -o /dev/null -w '%{http_code}' -m 30 'http://127.0.0.1/cgi-bin/php-cgi?mb=50&hold=0')" == 200
code=$(curl -s -o /dev/null -w '%{http_code}' -m 30 'http://127.0.0.1/cgi-bin/php-cgi?mb=900&hold=0')
check "RLimitMEM: a 900 MB CGI dies on its own (HTTP $code)" test "$code" == 500

systemd-analyze verify /etc/systemd/system/httpd.service > /root/analyze.out 2>&1; rc=$?
head -5 /root/analyze.out
check "systemd-analyze verify accepts httpd.service + drop-in (exit $rc)" test "$rc" -eq 0

step "--verify: php-cgi children inside the cgroup / one outside"
curl -s -o /dev/null -m 60 "http://127.0.0.1/cgi-bin/php-cgi?mb=10&hold=8" &
VERIFY_PHP_WAIT=10 bash "$H" --verify > /root/verify-ok.log 2>&1; rc=$?
wait
grep -E 'VERIFICA|php-cgi visti|discendenti|limit|memory.max' /root/verify-ok.log | sed 's/\x1b\[[0-9;]*m//g'
check "--verify exit 0 with a live php-cgi under Apache" test "$rc" -eq 0
check "--verify saw the php-cgi inside httpd.service" grep -q 'php-cgi visti' /root/verify-ok.log
/usr/local/bin/php-cgi /usr/local/bin/hog 5 15 & stray=$!
sleep 1
VERIFY_PHP_WAIT=5 bash "$H" --verify > /root/verify-bad.log 2>&1; rc=$?
kill "$stray" 2>/dev/null; wait "$stray" 2>/dev/null
grep -E 'VERIFICA|FATAL' /root/verify-bad.log | sed 's/\x1b\[[0-9;]*m//g'
check "--verify fails explicitly on a php-cgi outside the cgroup" bash -c "test $rc -ne 0 && grep -q \"php-cgi fuori dal cgroup.*$stray\" /root/verify-bad.log"

step "re-apply is idempotent"
bash "$H" --yes > /root/apply2.log 2>&1; rc=$?
check "re-apply exit 0" test "$rc" -eq 0
check "one guard block in include" test "$(grep -c 'BEGIN k01-memory-guard' /etc/apache2/conf.d/includes/pre_virtualhost_global.conf)" -eq 1
check "one drop-in file" test "$(ls /etc/systemd/system/httpd.service.d | wc -l)" -eq 1

step "stress A: CGI pile-up hits the Apache cgroup cap"
systemd-run -q --unit=fake-mariadbd /usr/local/bin/mariadbd /usr/local/bin/hog 300 100000
sleep 3
run_hc   # baseline for the oom_kill counter and the journal cursor
master=$(cat /run/apache2/httpd.pid)
oom0=$(awk '$1=="oom_kill"{print $2}' $memcg/memory.events)
: > /root/stressA.codes
for i in $(seq 60); do
    curl -s -o /dev/null -w '%{http_code}\n' -m 90 "http://127.0.0.1/cgi-bin/php-cgi?mb=50&hold=20" >> /root/stressA.codes &
done
peak=0
for s in $(seq 30); do
    cur=$(cat $memcg/memory.current); (( cur > peak )) && peak=$cur
    sleep 1
done
wait
oom1=$(awk '$1=="oom_kill"{print $2}' $memcg/memory.events)
echo "peak memory.current=$((peak/1048576)) MB, oom_kill $oom0 -> $oom1, codes: $(sort /root/stressA.codes | uniq -c | tr '\n' ' ')"
check "cgroup peak <= 512M" test "$peak" -le 536870912
check "kernel OOM-killed processes inside httpd.service" test "$oom1" -gt "$oom0"
check "protected mariadbd survived" systemctl is-active -q fake-mariadbd
check "Apache master survived (same PID)" test "$(cat /run/apache2/httpd.pid)" == "$master"
check "Apache serves PHP after the wave" test "$(curl -s -o /dev/null -w '%{http_code}' -m 30 'http://127.0.0.1/cgi-bin/php-cgi?mb=1&hold=0')" == 200
run_hc
check "healthcheck mailed the cgroup OOM event" grep -q 'limite memoria Apache' "$HCD/mail.log"

step "stress B: php-cgi outside Apache's cgroup -> earlyoom"
B_ANON=$(anon_mb)
for i in $(seq 40); do /usr/local/bin/php-cgi /usr/local/bin/hog 50 60 2>/dev/null & done
min_pct=100 peak_anon=0
for _ in $(seq 70); do
    p=$(avail_pct); (( p < min_pct )) && min_pct=$p
    a=$(anon_mb); (( a > peak_anon )) && peak_anon=$a
    sleep 1
done
wait   # every stand-in has exited (killed or finished)
t0=$(date +%s); rec=-1
for _ in $(seq 120); do
    if (( $(anon_mb) <= B_ANON + 100 )); then rec=$(( $(date +%s) - t0 )); break; fi
    sleep 1
done
echo "container anon memory: before ${B_ANON} MB, peak ${peak_anon} MB, after $(anon_mb) MB"
journalctl -u earlyoom -o cat --no-pager | grep -E 'sending SIG[A-Z]+ to process' > /root/earlyoom.kills || true
echo "min MemAvailable ${min_pct}%, earlyoom kills: $(wc -l < /root/earlyoom.kills), recovered in ${rec}s"
head -3 /root/earlyoom.kills
check "earlyoom killed php-cgi" grep -q '"php-cgi"' /root/earlyoom.kills
echo "earlyoom kills not of php-cgi:"; grep -v '"php-cgi"' /root/earlyoom.kills || echo "  (none)"
check "earlyoom killed nothing but php-cgi" test -z "$(grep -v '"php-cgi"' /root/earlyoom.kills)"
check "protected mariadbd survived" systemctl is-active -q fake-mariadbd
check "container memory back to baseline (+100 MB) within 120 s" test "$rec" -ge 0
run_hc
check "healthcheck mailed the earlyoom event" grep -q 'earlyoom ha terminato' "$HCD/mail.log"
systemctl stop fake-mariadbd

step "rollback restores everything"
rb=$(ls -d /root/harden-06-backup_* | head -1)/rollback.sh
echo "using $rb"
bash "$rb" > /root/rollback.log 2>&1; rc=$?
tail -8 /root/rollback.log
check "rollback exit 0" test "$rc" -eq 0
after=$(snapshot)
diff <(echo "$before") <(echo "$after") && pass "files byte-identical, earlyoom removed, MemoryLimit back" || fail "snapshot differs after rollback"
check "httpd -t OK after rollback" httpd -t
check "httpd active after rollback" systemctl is-active -q httpd

step "rollback keeps changes made after harden-06 (WHM, other includes)"
bash "$H" --yes > /root/apply3.log 2>&1; rc=$?
check "apply again exit 0" test "$rc" -eq 0
perl -I/usr/local/cpanel -MCpanel::EA4::Conf -e '$c=Cpanel::EA4::Conf->instance; $c->keepalivetimeout(7); $c->save'
echo "# added later by someone else" >> /etc/apache2/conf.d/includes/pre_virtualhost_global.conf
rb2=$(ls -d /root/harden-06-backup_* | tail -1)/rollback.sh
bash "$rb2" > /root/rollback2.log 2>&1; rc=$?
grep '⚠' /root/rollback2.log
ea() { perl -MJSON::PP -e 'local $/; open my $f,"<",$ARGV[0]; print decode_json(<$f>)->{$ARGV[1]}' /etc/cpanel/ea4/ea4.conf "$1"; }
check "rollback 2 exit 0" test "$rc" -eq 0
sed 's/"keepalivetimeout" : 5,/"keepalivetimeout" : 7,/' /root/ea4.orig > /root/ea4.expected
diff /root/ea4.expected /etc/cpanel/ea4/ea4.conf && pass "ea4.conf exactly as before except the later change (blanks stay \"\", 240 stays a number, maxrequestworkers absent)" || fail "ea4.conf not restored exactly"
check "no RLimit lines in httpd.conf after rollback 2" test "$(grep -c '^RLimit' /etc/apache2/conf/httpd.conf)" -eq 0
check "MaxRequestWorkers back to the template default 150" grep -qx 'MaxRequestWorkers 150' /etc/apache2/conf/httpd.conf
check "later ea4 change kept (keepalivetimeout $(ea keepalivetimeout))" test "$(ea keepalivetimeout)" == 7
check "our include block removed" bash -c "! grep -q 'k01-memory-guard' /etc/apache2/conf.d/includes/pre_virtualhost_global.conf"
check "later include line kept" grep -q 'added later by someone else' /etc/apache2/conf.d/includes/pre_virtualhost_global.conf
check "php2shell-like content kept" grep -q 'LimitRequestBody 12582912' /etc/apache2/conf.d/includes/pre_virtualhost_global.conf
check "httpd -t OK after rollback 2" httpd -t
check "httpd active after rollback 2" systemctl is-active -q httpd

step "rollback refuses to report success if httpd.conf still has harden-06 values"
bash "$H" --yes > /root/apply4.log 2>&1; rc=$?
check "apply again exit 0" test "$rc" -eq 0
cp -a /scripts/rebuildhttpdconf /root/rebuild.real
# a template that keeps emitting our RLimit lines whatever ea4.conf says
printf '#!/bin/bash\n/root/rebuild.real\necho "RLimitCPU 60 120" >> /etc/apache2/conf/httpd.conf\n' > /scripts/rebuildhttpdconf
rb3=$(ls -d /root/harden-06-backup_* | tail -1)/rollback.sh
bash "$rb3" > /root/rollback3.log 2>&1; rc=$?
grep -E 'INCOMPLETO|RLimit' /root/rollback3.log | head -4
check "rollback exits non-zero when RLimit survives" test "$rc" -ne 0
check "rollback says it is incomplete" grep -q 'INCOMPLETO' /root/rollback3.log
check "rollback does not claim success" bash -c "! grep -q 'Rollback completato' /root/rollback3.log"
cp -a /root/rebuild.real /scripts/rebuildhttpdconf
bash "$rb3" > /root/rollback3b.log 2>&1; rc=$?
check "same rollback succeeds once the template behaves" test "$rc" -eq 0

step "D-3: rollback stops with manual instructions if save_from_hr fails"
bash "$H" --yes > /root/apply5.log 2>&1; rc=$?
check "apply again exit 0" test "$rc" -eq 0
perl -I/usr/local/cpanel -MCpanel::EA4::Conf -e '$c=Cpanel::EA4::Conf->instance; $c->keepalivetimeout(9); $c->save'
touch /root/k01-fail-save_from_hr
rb5=$(ls -d /root/harden-06-backup_* | tail -1)/rollback.sh
bash "$rb5" > /root/rollback5.log 2>&1; rc=$?
grep -E 'non ripristinato|cp -a|rebuildhttpdconf' /root/rollback5.log | head -4
check "rollback exits non-zero when save_from_hr fails" test "$rc" -ne 0
check "message gives the manual restore (cp -a backup + rebuild)" bash -c "grep -q 'cp -a .*ea4.conf' /root/rollback5.log && grep -q 'rebuildhttpdconf' /root/rollback5.log"
check "rollback does not claim success" bash -c "! grep -q 'Rollback completato' /root/rollback5.log"
# follow the printed manual restore while the API still refuses, then rerun
manual=$(grep -o 'cp -a .* && .*rebuildhttpdconf' /root/rollback5.log | head -1)
echo "manual restore: $manual"
bash -c "$manual" > /dev/null
bash "$rb5" > /root/rollback5b.log 2>&1; rc=$?
check "after the manual restore the rollback completes (no second API call)" test "$rc" -eq 0
rm -f /root/k01-fail-save_from_hr

echo
echo "RESULT: $FAILS failure(s)"
exit $(( FAILS > 0 ))
