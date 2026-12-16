#!/usr/bin/env bats
# Tests for monitor/install-k01-healthcheck.sh, installing into a fake root
# (K01_ROOT) inside the test container. Run: tests/healthcheck/run.sh tests/healthcheck/install.bats

INSTALLER="$BATS_TEST_DIRNAME/../../monitor/install-k01-healthcheck.sh"

setup() {
    R="$BATS_TEST_TMPDIR/root"
    mkdir -p "$R/root" "$R/etc/cron.d" "$R/usr/local/sbin"
    export K01_ROOT="$R"
    export ALERT_TO="ops@example.invalid"
    export ALERT_FROM="k01@example.invalid"
    export HC_PING_URL="https://hc-ping.com/00000000-0000-0000-0000-000000000000"
    export PROBE_URLS="https://site-a.example/index.php https://site-b.example/"
}

tree() { (cd "$R" && find . -type f | sort | xargs -r sha256sum); }

@test "--dry-run writes nothing" {
    before=$(tree)
    run bash "$INSTALLER" --dry-run --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *"DRY-RUN"* ]]
    [ "$(tree)" == "$before" ]
}

@test "install: env file mode 600 with the given values, script and cron in place" {
    run bash "$INSTALLER" --yes
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$R/root/.k01-alert.env")" = 600 ]
    grep -q '^ALERT_TO=ops@example.invalid$' "$R/root/.k01-alert.env"
    grep -q '^HC_PING_URL=https://hc-ping.com/' "$R/root/.k01-alert.env"
    [ -x "$R/usr/local/sbin/k01-healthcheck.sh" ]
    cmp "$R/usr/local/sbin/k01-healthcheck.sh" "$BATS_TEST_DIRNAME/../../monitor/k01-healthcheck.sh"
    [ "$(stat -c %a "$R/etc/cron.d/k01-healthcheck")" = 644 ]
    grep -q '^\* \* \* \* \* root /usr/local/sbin/k01-healthcheck.sh' "$R/etc/cron.d/k01-healthcheck"
}

@test "env file values are shell-quoted (no command injection when sourced)" {
    export PROBE_URLS='https://a.example/x?a=1&b=$(touch /tmp/pwned)'
    run bash "$INSTALLER" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"PROBE_URLS"* ]]
    [ ! -e /tmp/pwned ]
}

@test "query strings with & survive the round trip through the env file" {
    export PROBE_URLS='https://a.example/p.php?a=1&b=2 https://b.example/'
    run bash "$INSTALLER" --yes --reconfigure
    [ "$status" -eq 0 ]
    got=$(bash -c 'source "$1"; printf "%s" "$PROBE_URLS"' _ "$R/root/.k01-alert.env")
    [ "$got" == "$PROBE_URLS" ]
}

@test "invalid recipient or ping URL is rejected" {
    export ALERT_TO="not-an-email"
    run bash "$INSTALLER" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"ALERT_TO"* ]]
    export ALERT_TO="ops@example.invalid" HC_PING_URL="http://insecure.example/x"
    run bash "$INSTALLER" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"HC_PING_URL"* ]]
}

@test "existing env file is kept unless --reconfigure" {
    printf 'ALERT_TO=old@example.invalid\n' > "$R/root/.k01-alert.env"
    chmod 600 "$R/root/.k01-alert.env"
    run bash "$INSTALLER" --yes
    [ "$status" -eq 0 ]
    grep -q 'old@example.invalid' "$R/root/.k01-alert.env"
    run bash "$INSTALLER" --yes --reconfigure
    [ "$status" -eq 0 ]
    grep -q '^ALERT_TO=ops@example.invalid$' "$R/root/.k01-alert.env"
}

@test "generated rollback.sh restores the tree byte-identical" {
    printf 'ALERT_TO=old@example.invalid\n' > "$R/root/.k01-alert.env"
    chmod 600 "$R/root/.k01-alert.env"
    echo "# unrelated" > "$R/etc/cron.d/other"
    before=$(tree)
    run bash "$INSTALLER" --yes --reconfigure
    [ "$status" -eq 0 ]
    rb=$(ls -d "$R"/root/k01-healthcheck-backup_*/rollback.sh)
    run bash "$rb"
    [ "$status" -eq 0 ]
    after=$(cd "$R" && find . -type f -not -path './root/k01-healthcheck-backup_*' | sort | xargs -r sha256sum)
    [ "$after" == "$before" ]
}
