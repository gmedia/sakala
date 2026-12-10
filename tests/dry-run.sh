#!/usr/bin/env bash

# Runs install.sh, upgrade.sh, and uninstall.sh inside throwaway Ubuntu containers
# with SAKALA_DRY_RUN=1. Everything that needs neither a Docker daemon nor systemd
# runs for real: input checks, apt packages including Docker Engine, the gVisor and
# agent downloads with their checksums, the runsc registration in daemon.json,
# generated secrets and their modes, rendered files, the runtime router's trusted
# addresses, and `docker compose config`.
# Starting containers, systemd units, and the steps that need a running API are
# printed instead. It is not a substitute for a full install on a clean VM.
#
# Usage: tests/dry-run.sh [ubuntu:24.04 ubuntu:26.04 ...]   Needs Docker and internet.

set -euo pipefail

cd "$(dirname "$0")/.."
images=("$@")
[ "${#images[@]}" -gt 0 ] || images=(ubuntu:24.04 ubuntu:26.04)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

cat > "$work/inside.sh" <<'INSIDE'
#!/usr/bin/env bash
set -uo pipefail
failures=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; failures=$((failures + 1)); }
expect_fail() {
    local label=$1 pattern=$2 out
    shift 2
    if out=$("$@" 2>&1); then fail "$label: succeeded"; elif grep -qE -- "$pattern" <<< "$out"; then pass "$label"; else fail "$label: $out"; fi
}
mode_is() { [ "$(stat -c %a "$2")" = "$1" ] && pass "mode $1: $2" || fail "mode of $2 is $(stat -c %a "$2" 2>&1), expected $1"; }
contains() { grep -qF -- "$2" "$1" && pass "$1 has $2" || fail "$1 lacks $2"; }
lacks() { grep -qF -- "$2" "$1" && fail "$1 still has $2" || pass "$1 has no $2"; }

export SAKALA_DRY_RUN=1
install=(/opt/sakala/install.sh --yes --skip-resource-check --email admin@example.com)
fake_recipient=age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq

expect_fail "refuses a bad domain" "Not a domain name" "${install[@]}" --domain 'not a domain' --age-recipient "$fake_recipient"
expect_fail "refuses a private age key" "That is a private key" "${install[@]}" --domain sakala.example.com --age-recipient AGE-SECRET-KEY-1QQQ
expect_fail "refuses a malformed age key" "Not an age public key" "${install[@]}" --domain sakala.example.com --age-recipient age1short
expect_fail "refuses an unknown TLS mode" "must be on-demand, dns, or internal" "${install[@]}" --domain sakala.example.com --age-recipient "$fake_recipient" --tls magic
expect_fail "refuses missing input without a terminal" "is required" /opt/sakala/install.sh --yes --skip-resource-check < /dev/null

apt-get update -qq > /dev/null && apt-get install -y -qq age > /dev/null
age-keygen -o /root/test-backup.key 2> /dev/null
recipient=$(age-keygen -y /root/test-backup.key)

if "${install[@]}" --domain sakala.example.com --age-recipient "$recipient" > /root/install.log 2>&1; then
    pass "install.sh dry run on $(. /etc/os-release && echo "$PRETTY_NAME")"
else
    fail "install.sh dry run"; tail -40 /root/install.log
fi

mode_is 700 /etc/sakala/secrets
for file in generated.env api.env database.env storage.env api.local.env agent.local.env console.local.env backup.age-recipients; do
    mode_is 600 "/etc/sakala/secrets/$file"
done
mode_is 640 /etc/sakala/secrets/github-app.pem
contains /etc/sakala/secrets/api.env 'APP_URL=https://api.sakala.example.com'
contains /etc/sakala/secrets/api.env 'SAKALA_PROJECT_DEFAULT_DOMAIN=run.sakala.example.com'
contains /etc/sakala/secrets/api.env 'SAKALA_XSRF_COOKIE_DOMAIN=.sakala.example.com'
lacks /etc/sakala/secrets/api.env '${'
contains /etc/sakala/console.env 'PUBLIC_API_URL=https://api.sakala.example.com'
contains /etc/sakala/console.env 'PUBLIC_APP_URL=https://app.sakala.example.com'
contains /etc/sakala/console.env 'PUBLIC_REVERB_HOST=api.sakala.example.com'
lacks /etc/sakala/console.env 'sakala.dev'
reverb_key=$(sed -n 's/^SAKALA_REVERB_APP_KEY=//p' /etc/sakala/secrets/generated.env)
contains /etc/sakala/console.env "PUBLIC_REVERB_KEY=$reverb_key"
lacks /etc/sakala/console.env 'REVERB_APP_SECRET'
# The abuse address is the admin's, like the API's; the docs and legal links stay unset
# (hosted Sakala's) until the operator sets them, and install.sh says so.
contains /etc/sakala/console.env 'PUBLIC_ABUSE_EMAIL=admin@example.com'
grep -qE '^PUBLIC_(DOCS|TERMS|ACCEPTABLE_USE|PRIVACY)_URL=' /etc/sakala/console.env &&
    fail "console.env sets a docs or legal link" || pass "console.env sets no docs or legal link"
grep -q '^PUBLIC_' /etc/sakala/secrets/console.local.env && fail "console.local.env sets a value by default" || pass "console.local.env sets nothing by default"
grep -q "links hosted Sakala's legal documents.*PUBLIC_TERMS_URL PUBLIC_ACCEPTABLE_USE_URL PUBLIC_PRIVACY_URL" /root/install.log &&
    pass "install.sh warns that the legal links are hosted Sakala's" || fail "no warning about the legal links"
contains /etc/sakala/agent.env 'SAKALA_CONTAINER_RUNTIME=runsc'
contains /etc/sakala/agent.env 'SAKALA_API_URL=http://127.0.0.1:8100'
contains /etc/sakala/agent.env 'SAKALA_PROJECT_DOMAIN_SUFFIXES=run.sakala.example.com'
contains /etc/sakala/agent.env 'SAKALA_PUBLIC_API_URL=https://api.sakala.example.com'
contains /etc/sakala/secrets/api.env 'SAKALA_PROJECT_MAX_BUILDS_PER_HOUR=20'
contains /etc/sakala/secrets/api.env 'SAKALA_DATABASE_DEFAULT_MAX_COUNT=0'
lacks /etc/sakala/agent.env 'SAKALA_DATABASE_DRIVER'
grep -q '^SAKALA_' /etc/sakala/secrets/agent.local.env && fail "agent.local.env sets a value by default" || pass "agent.local.env sets nothing by default"
contains /etc/systemd/system/sakala-agent.service 'EnvironmentFile=-/etc/sakala/secrets/agent.local.env'
lacks /etc/sakala/agent.env '${'
contains /etc/sakala/edge/run-tls.caddy 'on_demand'
contains /etc/docker/daemon.json '"runsc"'
contains /etc/docker/daemon.json 'default-address-pools'
jq -e '.runtimes.runsc.runtimeArgs == ["--platform=systrap", "--overlay2=root:self,size=1g"]' /etc/docker/daemon.json > /dev/null &&
    pass "runsc caps root filesystem writes at 1g by default" || fail "runsc arguments: $(jq -c '.runtimes.runsc' /etc/docker/daemon.json)"
contains /etc/sakala/sakala.env 'SAKALA_GVISOR_OVERLAY_SIZE=1g'
grep -q '^SAKALA_IMAGE_GC_MAX_AGE_SECONDS=' /etc/sakala/agent.env && fail "agent.env still sets SAKALA_IMAGE_GC_MAX_AGE_SECONDS" || pass "agent.env does not set SAKALA_IMAGE_GC_MAX_AGE_SECONDS (ignored since agent v0.16.0)"
contains /etc/sakala/agent.env 'SAKALA_PUBLIC_CONSOLE_URL=https://app.sakala.example.com'
# Hosted Sakala's privacy notice dates (privasi-v2, privasi-v3, privasi-v4) do not reach a self-hosted installation.
contains /etc/sakala/secrets/api.env 'SAKALA_LEGAL_PRIVACY_NOTICE_VERSION=privasi-v1'
grep -qx 'SAKALA_LEGAL_PRIVACY_NOTICE_EFFECTIVE_AT=' /etc/sakala/secrets/api.env &&
    pass "api.env sets no effective date for the privacy notice" || fail "api.env has another privacy notice effective date"
contains /etc/systemd/system/sakala-backup.service 'ExecStart=/opt/sakala/scripts/backup.sh'
grep -q 'gvisor.tar.zstd: OK' /root/install.log && pass "gVisor archive matched its .sha512" || fail "gVisor checksum line missing"
/usr/local/bin/runsc --version | grep -q 'release-' && pass "runsc installed: $(/usr/local/bin/runsc --version | head -n 1)" || fail "runsc not installed"
pin=$(sed -n 's/^SAKALA_AGENT_SHA256=//p' /opt/sakala/versions.env)
[ "$(sha256sum /usr/local/bin/sakala-agent | cut -d' ' -f1)" = "$pin" ] && pass "agent binary matches the pin" || fail "agent binary does not match the pin"
grep -q 'compose up -d --wait postgres' /root/install.log && pass "starting the stack is printed, not run" || fail "no dry-run compose line"
[ -x /usr/local/bin/sakala-compose ] && pass "sakala-compose helper installed" || fail "no sakala-compose"
# No daemon here, so sakala-runtime has no subnet to read and the dry run uses a documentation range.
grep -qF '[dry-run] docker network create sakala-runtime' /root/install.log && pass "creating sakala-runtime is printed, not run" || fail "no dry-run line for sakala-runtime"
contains /etc/sakala/sakala.env 'SAKALA_RUNTIME_TRUSTED_PROXIES=192.0.2.0/24'
grep -qx 'SAKALA_RUNTIME_TRUSTED_PROXIES_OVERRIDE=' /etc/sakala/sakala.env && pass "no trusted proxies override by default" || fail "unexpected override in sakala.env"

before=$(sha256sum /etc/sakala/secrets/generated.env)
if "${install[@]}" --domain sakala.example.com --age-recipient "$recipient" > /root/rerun.log 2>&1; then pass "second run succeeds"; else fail "second run"; tail -20 /root/rerun.log; fi
[ "$before" = "$(sha256sum /etc/sakala/secrets/generated.env)" ] && pass "second run keeps the generated secrets" || fail "second run changed generated.env"
grep -q 'release-.* is already installed' /root/rerun.log && pass "second run skips gVisor" || fail "second run reinstalled gVisor"
grep -q 'Reusing the installed Docker Engine' /root/rerun.log && pass "second run reuses the installed Docker Engine" || fail "second run did not detect the installed Docker Engine"
expect_fail "refuses to change the domain" "installed for sakala.example.com" "${install[@]}" --domain other.example.com

# An existing daemon.json without address pools, as on a server that already ran Docker.
jq 'del(."default-address-pools") | ."log-driver" = "json-file"' /etc/docker/daemon.json > /root/daemon.json
cp /root/daemon.json /etc/docker/daemon.json
if "${install[@]}" > /root/merge.log 2>&1; then pass "rerun with a daemon.json lacking address pools"; else fail "rerun with an existing daemon.json"; tail -20 /root/merge.log; fi
jq -e '."default-address-pools" and ."log-driver" == "json-file" and .runtimes.runsc' /etc/docker/daemon.json > /dev/null &&
    pass "daemon.json gains address pools and keeps its own settings" || fail "daemon.json after merge: $(cat /etc/docker/daemon.json)"
ls /etc/docker/daemon.json.bak-* > /dev/null 2>&1 && pass "the previous daemon.json is kept as a backup" || fail "no daemon.json backup"

# An operator override replaces the computed subnet and survives reruns; broad ranges are refused.
set_override() { sed -i "s|^SAKALA_RUNTIME_TRUSTED_PROXIES_OVERRIDE=.*|SAKALA_RUNTIME_TRUSTED_PROXIES_OVERRIDE=$1|" /etc/sakala/sakala.env; }
set_override '10.20.30.0/24 fd00:5ac::/64'
if "${install[@]}" > /root/override.log 2>&1; then pass "rerun with a trusted proxies override"; else fail "rerun with a trusted proxies override"; tail -20 /root/override.log; fi
contains /etc/sakala/sakala.env 'SAKALA_RUNTIME_TRUSTED_PROXIES=10.20.30.0/24 fd00:5ac::/64'
contains /etc/sakala/sakala.env 'SAKALA_RUNTIME_TRUSTED_PROXIES_OVERRIDE=10.20.30.0/24 fd00:5ac::/64'
for bad in private_ranges 0.0.0.0/0 ::/0; do
    set_override "$bad"
    expect_fail "refuses the trusted proxies override $bad" 'TRUSTED_PROXIES_OVERRIDE in .* must be' "${install[@]}"
done
set_override ''

# The overlay cap follows sakala.env: another size, none for no cap, and a malformed value refused up front.
set_overlay() { sed -i "s|^SAKALA_GVISOR_OVERLAY_SIZE=.*|SAKALA_GVISOR_OVERLAY_SIZE=$1|" /etc/sakala/sakala.env; }
runsc_args() { jq -c '.runtimes.runsc.runtimeArgs' /etc/docker/daemon.json; }
set_overlay 2g
if "${install[@]}" > /root/overlay.log 2>&1; then pass "rerun with SAKALA_GVISOR_OVERLAY_SIZE=2g"; else fail "rerun with an overlay size"; tail -20 /root/overlay.log; fi
[ "$(runsc_args)" = '["--platform=systrap","--overlay2=root:self,size=2g"]' ] && pass "runsc registered again with size=2g" || fail "runsc arguments after 2g: $(runsc_args)"
contains /etc/sakala/sakala.env 'SAKALA_GVISOR_OVERLAY_SIZE=2g'
set_overlay none
if "${install[@]}" > /root/overlay.log 2>&1; then pass "rerun with SAKALA_GVISOR_OVERLAY_SIZE=none"; else fail "rerun without an overlay cap"; tail -20 /root/overlay.log; fi
[ "$(runsc_args)" = '["--platform=systrap"]' ] && pass "none registers runsc without a cap" || fail "runsc arguments after none: $(runsc_args)"
for bad in 1 1gb -1g '1g,root:memory'; do
    set_overlay "$bad"
    before_daemon=$(sha256sum /etc/docker/daemon.json)
    expect_fail "refuses SAKALA_GVISOR_OVERLAY_SIZE=$bad" 'SAKALA_GVISOR_OVERLAY_SIZE must be' "${install[@]}"
    [ "$before_daemon" = "$(sha256sum /etc/docker/daemon.json)" ] || fail "a refused overlay size $bad changed daemon.json"
done
set_overlay 1g
if "${install[@]}" > /root/overlay.log 2>&1; then pass "rerun back to SAKALA_GVISOR_OVERLAY_SIZE=1g"; else fail "rerun back to 1g"; tail -20 /root/overlay.log; fi
[ "$(runsc_args)" = '["--platform=systrap","--overlay2=root:self,size=1g"]' ] && pass "runsc back at size=1g" || fail "runsc arguments after 1g: $(runsc_args)"

# The Console's links in console.local.env: values its entrypoint would refuse stop
# install.sh before anything changes, valid ones (quoted or not) silence the warning.
console_local=/etc/sakala/secrets/console.local.env
cp "$console_local" /root/console.local.env.orig
for bad in 'PUBLIC_TERMS_URL=example.com/syarat' 'PUBLIC_PRIVACY_URL=https://example.com/a b' \
    'PUBLIC_ACCEPTABLE_USE_URL=ftp://example.com/aup' 'PUBLIC_DOCS_URL=https://example.com/docs?x=1' \
    'PUBLIC_TERMS_URL=https://example.com:99999/syarat' 'PUBLIC_ABUSE_EMAIL=abuse'; do
    printf '%s\n' "$bad" > "$console_local"
    expect_fail "refuses ${bad%%=*} ${bad#*=}" "${bad%%=*} in .* is not valid" "${install[@]}"
done
printf '%s\n' 'PUBLIC_TERMS_URL=https://example.com/syarat?v=1#pasal-2' \
    'PUBLIC_ACCEPTABLE_USE_URL="https://example.com:8443/penggunaan-wajar"' "PUBLIC_PRIVACY_URL='https://example.com/privasi'" \
    'PUBLIC_DOCS_URL=https://docs.example.com/sakala' 'PUBLIC_ABUSE_EMAIL=abuse@example.com' > "$console_local"
if "${install[@]}" > /root/links.log 2>&1; then pass "rerun with the Console's links set"; else fail "rerun with the Console's links set"; tail -20 /root/links.log; fi
grep -q "legal documents" /root/links.log && fail "still warns with every legal link set" || pass "no legal link warning once all three are set"
contains "$console_local" 'PUBLIC_TERMS_URL=https://example.com/syarat?v=1#pasal-2'
printf 'PUBLIC_TERMS_URL=https://example.com/syarat\nPUBLIC_PRIVACY_URL=\n' > "$console_local"
if "${install[@]}" > /root/links.log 2>&1; then pass "rerun with an empty legal link"; else fail "rerun with an empty legal link"; tail -20 /root/links.log; fi
grep -q "legal documents.*for: PUBLIC_ACCEPTABLE_USE_URL PUBLIC_PRIVACY_URL\.$" /root/links.log &&
    pass "the warning names only the unset and empty legal links" || fail "warning for a partial set: $(grep 'legal documents' /root/links.log)"
cp /root/console.local.env.orig "$console_local"

if SAKALA_DNS_API_TOKEN=test-token-123 "${install[@]}" --tls dns --dns-provider cloudflare > /root/dns.log 2>&1; then pass "DNS mode dry run"; else fail "DNS mode dry run"; tail -20 /root/dns.log; fi
mode_is 600 /etc/sakala/secrets/dns.env
contains /etc/sakala/edge/run-tls.caddy 'dns cloudflare {env.SAKALA_DNS_API_TOKEN}'
contains /etc/sakala/sakala.env 'SAKALA_DNS_MODULE=github.com/caddy-dns/cloudflare@v0.2.4'
grep -q '^SAKALA_EDGE_IMAGE=sakala-edge-dns:' /etc/sakala/sakala.env && pass "DNS mode selects the locally built edge" || fail "no edge image in DNS mode"
grep -q 'docker build --pull -f /opt/sakala/caddy/Dockerfile.dns' /root/dns.log && pass "DNS mode builds the edge" || fail "DNS mode build line missing"
lacks /root/dns.log 'test-token-123'

if "${install[@]}" --tls internal > /root/internal.log 2>&1; then pass "internal TLS mode dry run"; else fail "internal TLS mode dry run"; tail -20 /root/internal.log; fi
contains /etc/sakala/edge/run-tls.caddy 'tls internal'
contains /etc/sakala/edge/global.d/00-sakala-tls-internal.caddy 'local_certs'
contains /etc/sakala/sakala.env 'SAKALA_TLS_MODE=internal'
grep -q '^SAKALA_EDGE_IMAGE=$' /etc/sakala/sakala.env && pass "internal mode uses the stock edge image" || fail "internal mode kept a DNS edge image"
[ ! -e /etc/sakala/secrets/dns.env ] && pass "internal mode removes the DNS token" || fail "dns.env remains in internal mode"
contains /etc/sakala/sakala.env 'SAKALA_RUNTIME_TRUSTED_PROXIES=192.0.2.0/24'
grep -q 'compose restart edge' /root/internal.log && pass "a TLS mode change restarts the edge" || fail "no edge restart after the TLS mode change"
grep -q 'only for tests and private networks' /root/internal.log && pass "internal mode warns that it is not for public installs" || fail "no internal-mode warning"

if /opt/sakala/upgrade.sh > /root/upgrade.log 2>&1; then pass "upgrade.sh dry run"; else fail "upgrade.sh"; tail -20 /root/upgrade.log; fi
grep -q 'systemctl start sakala-backup.service' /root/upgrade.log && pass "upgrade backs up first" || fail "upgrade did not back up first"

mkdir -p /var/lib/sakala/backups/20260101T000000Z
if /opt/sakala/uninstall.sh --yes > /root/uninstall.log 2>&1; then pass "uninstall.sh dry run"; else fail "uninstall.sh"; tail -20 /root/uninstall.log; fi
[ ! -e /etc/sakala ] && pass "uninstall removes /etc/sakala" || fail "/etc/sakala remains"
[ -d /var/lib/sakala/backups/20260101T000000Z ] && pass "uninstall keeps the backups" || fail "backups were deleted"
[ ! -e /var/lib/sakala/builds ] && pass "uninstall removes the rest of /var/lib/sakala" || fail "/var/lib/sakala/builds remains"

exit "$failures"
INSIDE
chmod +x "$work/inside.sh"

failures=0
for image in "${images[@]}"; do
    printf '\n== %s\n' "$image"
    if ! timeout 1200 docker run --rm --network host -v "$PWD:/opt/sakala:ro" -v "$work/inside.sh:/inside.sh:ro" \
        "$image" /inside.sh; then
        failures=$((failures + 1))
    fi
done

printf '\n== ubuntu:22.04 (unsupported)\n'
out=$(docker run --rm -v "$PWD:/opt/sakala:ro" ubuntu:22.04 \
    env SAKALA_DRY_RUN=1 /opt/sakala/install.sh --yes 2>&1 || true)
if grep -q 'Unsupported system: Ubuntu 22.04' <<< "$out"; then
    printf 'ok   refuses Ubuntu 22.04\n'
else
    printf 'FAIL ubuntu:22.04 was not refused: %s\n' "$out"
    failures=$((failures + 1))
fi

if [ "$failures" -gt 0 ]; then
    printf '\n%s check group(s) had failures.\n' "$failures"
    exit 1
fi
printf '\nAll dry-run checks passed.\n'
