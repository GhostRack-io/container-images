#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

repo=${AMP_SMOKE_IMAGE_PREFIX:-ghostrack-amp-smoke-$(date +%s)-$$}
orb="$repo-orb:local"
coordinator="$repo-coordinator:local"
context=amp-orbs
source_url=https://github.com/ghostrack-io/container-images
if [[ -n ${GITHUB_SERVER_URL:-} && -n ${GITHUB_REPOSITORY:-} ]]; then
    source_url="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY"
fi
args=(--label "org.opencontainers.image.source=$source_url")
if [[ -n ${AMP_VERSION:-} || -n ${AMP_SHA256:-} ]]; then
    : "${AMP_VERSION:?Set both AMP_VERSION and AMP_SHA256}"
    : "${AMP_SHA256:?Set both AMP_VERSION and AMP_SHA256}"
    args+=(--build-arg "AMP_VERSION=$AMP_VERSION" --build-arg "AMP_SHA256=$AMP_SHA256")
fi

for target in orb coordinator; do
    timeout --kill-after=30s 25m docker build --platform linux/amd64 \
        -f "$context/image/Dockerfile" "${args[@]}" --target "$target" -t "$repo-$target:local" "$context"
done

[[ $(docker image inspect --format '{{.Config.User}} {{json .Config.Entrypoint}}' "$orb") == \
    '1000:1000 ["/usr/local/bin/ghostrack-amp-orb"]' ]]
[[ $(docker image inspect --format '{{.Config.User}} {{json .Config.Entrypoint}}' "$coordinator") == \
    '0:0 ["/usr/local/sbin/ghostrack-amp-start","coordinator"]' ]]

# shellcheck disable=SC2016
timeout 40s docker run --rm --network none --hostname amp-smoke --add-host amp-smoke:127.0.0.1 --entrypoint /bin/bash "$orb" -ec '
    [[ $(id -u) == 1000 && $(id -g) == 1000 && -w /home/user && $HOME == /home/user ]]
    for binary in amp bash ls setpriv git node tmux curl gh rg ssh; do command -v "$binary"; done
    git_version=$(git --version)
    [[ $(printf "%s\n" "git version 2.34" "$git_version" | sort -V | head -n 1) == "git version 2.34" ]]
    [[ $(node -p "parseInt(process.versions.node, 10)") -ge 18 ]]
    sudo -n -- sh -ec "mkdir -p /run/ghostrack
        umask 077
        printf %064d 0 > /run/ghostrack/identity"
    test ! -r /run/ghostrack/identity
    sudo -n test -r /run/ghostrack/identity
'
install_containers=()
fixture_volume=
cleanup() {
    for sandbox in "${install_containers[@]}"; do
        timeout 10s docker stop --time 1 "$sandbox" >/dev/null 2>&1 || true
    done
    if [[ -n $fixture_volume ]]; then
        timeout 10s docker volume rm "$fixture_volume" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
for role in orb coordinator; do
    image="$repo-$role:local"
    # shellcheck disable=SC2016
    timeout 40s docker run --rm --network none --user 0:0 --entrypoint /bin/sh "$image" -ec '
        if test "$1" = orb; then
            test -x /usr/local/bin/amp
            . /usr/local/share/ghostrack-amp/amp-pin.env
            printf "%s  %s\n" "$AMP_SHA256" /usr/local/bin/amp | sha256sum --strict --status --check
            test "$(stat -c "%u %a" /usr/local/lib/ghostrack-amp)" = "0 700"
            test "$(stat -c "%u %a" /usr/local/lib/ghostrack-amp/orb-ready)" = "0 600"
            test ! -e /usr/local/lib/ghostrack-amp/amp
        else
            test ! -e /usr/local/bin/amp
        fi
        test -s /etc/ssl/certs/ca-certificates.crt
        test -f /usr/share/doc/bash/copyright
        grep -q "snapshot.debian.org/package/" /usr/local/share/ghostrack-amp/SOURCES
        ldd /usr/local/bin/ghostrack-amp-runtime 2>&1 | grep -q "statically linked"
    ' fixture "$role"
    network=none
    if [[ $role == coordinator ]]; then network=bridge; fi
    sandbox="ghostrack-amp-install-$role-$$-$(date +%s)"
    install_containers+=("$sandbox")
    timeout 20s docker run --detach --rm --name "$sandbox" --network "$network" \
        --hostname amp-smoke --add-host amp-smoke:127.0.0.1 --entrypoint /bin/sleep --user 0:0 "$image" 180 >/dev/null
    if [[ $role == coordinator ]]; then
        start=$(date +%s%3N)
        timeout 90s docker exec "$sandbox" timeout --kill-after=2s 85s /usr/local/sbin/ghostrack-amp-install "$role"
        printf '%s Amp cold download and install took %s ms\n' "$role" "$(( $(date +%s%3N) - start ))"
        timeout 15s docker network disconnect bridge "$sandbox"
    fi
    start=$(date +%s%3N)
    timeout 20s docker exec "$sandbox" /usr/local/sbin/ghostrack-amp-install "$role"
    printf '%s CLI preparation completed offline in %s ms\n' "$role" "$(( $(date +%s%3N) - start ))"
    # shellcheck disable=SC2016
    timeout 30s docker exec "$sandbox" /bin/sh -ec '
        export AMP_SKIP_UPDATE_CHECK=1
        version=$(head -n 1 /usr/local/share/ghostrack-amp/AMP | cut -d " " -f 2)
        test "$(amp --version | cut -d " " -f 1)" = "$version"
        amp orb bootstrap --help | grep -q "Reads ORB_TOKEN"
        amp orb provider --help | grep -q "AMP_ORB_PROVIDER_TOKEN"
        LC_ALL=C grep -aFq "Orb provider started" /usr/local/bin/amp
    '
    if [[ $role == orb ]]; then
        # Atomically replace the canonical executable through the orb
        # account's sudo rule and verify the update survives offline.
        timeout 20s docker exec -i --user 1000:1000 "$sandbox" /bin/sh -es <<'UPDATE'
update=$(mktemp)
printf '#!/bin/sh\nprintf "fixture-update\\n"\n' > "$update"
sudo -n install -m 0755 "$update" /usr/local/bin/amp.new
sudo -n mv -fT /usr/local/bin/amp.new /usr/local/bin/amp
UPDATE
        # shellcheck disable=SC2016
        timeout 20s docker exec "$sandbox" /bin/sh -ec '
            test "$(stat -c "%u %a" /usr/local/lib/ghostrack-amp/orb-ready)" = "0 600"
            /usr/local/sbin/ghostrack-amp-install orb
            test "$(amp --version)" = "fixture-update"
        '
        # shellcheck disable=SC2016
        timeout 20s docker exec --user 1000:1000 --env GHOSTRACK_CORE_ORIGIN=invalid "$sandbox" /bin/sh -ec '
            status=0
            answer=$(/usr/local/bin/ghostrack-amp-orb 2>&1) || status=$?
            test "$status" = 1
            test "$answer" = "invalid GhostRack core HTTPS origin"
        '
    else
        # shellcheck disable=SC2016
        timeout 20s docker exec "$sandbox" /bin/sh -ec '
            printf "# offline replacement fixture\n" > /usr/local/bin/amp
            /usr/local/sbin/ghostrack-amp-install coordinator
            export AMP_SKIP_UPDATE_CHECK=1
            version=$(head -n 1 /usr/local/share/ghostrack-amp/AMP | cut -d " " -f 2)
            test "$(amp --version | cut -d " " -f 1)" = "$version"
        '
    fi
    timeout 10s docker stop --time 1 "$sandbox" >/dev/null
done
# shellcheck disable=SC2016
timeout 40s docker run --rm --network none --entrypoint /bin/sh "$coordinator" -ec '
    test "$(id -u)" = 0
    ! command -v sshd
    setpriv --pdeathsig KILL -- /bin/true
    case "$(GHOSTRACK_DISPATCH_KEY=fake /usr/local/bin/ghostrack-amp-dispatch 2>&1)" in
        "missing dispatch key") ;;
        *) exit 1 ;;
    esac
    mkdir -p /run/ghostrack
    umask 077
    printf "%064d\n" 0 > /run/ghostrack/identity
    GHOSTRACK_CORE_ORIGIN=https://127.0.0.1:1 /usr/local/bin/ghostrack-amp-runtime coordinator &
    supervisor=$!
    for tries in 1 2 3 4 5; do
        test ! -S /run/ghostrack-amp/dispatch.sock || break
        sleep 1
    done
    test "$(stat -c "%u %a" /run/ghostrack-amp)" = "0 711"
    test "$(stat -c "%u %a" /run/ghostrack-amp/dispatch.sock)" = "0 622"
    test -S /run/ghostrack-amp/dispatch.sock
    kill -TERM "$supervisor"
    wait "$supervisor"
    test ! -S /run/ghostrack-amp/dispatch.sock
'
# Exercise both final images against a disposable TLS core. The isolated
# containers share loopback and fixture markers, each with its own PID and
# filesystem namespaces and with no external network.
fixture="ghostrack-amp-fixture-$$-$(date +%s)"
fixture_volume="$fixture"
orb_fixture="$fixture-orb"
coordinator_fixture="$fixture-coordinator"
install_containers+=("$orb_fixture" "$coordinator_fixture")
timeout 15s docker volume create "$fixture_volume" >/dev/null
mount="type=volume,src=$fixture_volume,dst=/tmp/amp-smoke"
timeout 20s docker run --detach --rm --network none --name "$orb_fixture" --user 0:0 \
    --mount "$mount" --mount "type=bind,src=$PWD/amp-orbs/test-fixture.mjs,dst=/tmp/mock.mjs,readonly" \
    --entrypoint /bin/sleep "$orb" 150 >/dev/null
timeout 100s docker exec -i "$orb_fixture" /bin/bash -es <<'ORB' &
cd /tmp/amp-smoke
mkdir -m 1777 provider
umask 077
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=amp-smoke-ca \
    -addext basicConstraints=critical,CA:TRUE -keyout ca.key -out ca.crt > tls.log 2>&1
openssl req -newkey rsa:2048 -nodes -subj /CN=127.0.0.1 \
    -keyout site.key -out site.csr >> tls.log 2>&1
printf 'basicConstraints=critical,CA:FALSE\nsubjectAltName=IP:127.0.0.1\n' > extensions
openssl x509 -req -CA ca.crt -CAkey ca.key -CAcreateserial -days 1 -sha256 \
    -in site.csr -out site.crt -extfile extensions >> tls.log 2>&1
install -m 0644 ca.crt /usr/local/share/ca-certificates/amp-smoke.crt
update-ca-certificates > /dev/null 2>&1
install -d -m 0700 /run/ghostrack
printf '%064d\n' 0 > identity
install -m 0400 identity /run/ghostrack/identity

# Replace the bundled CLI with a fixture for the isolated TLS smoke. The
# real entrypoint preserves it and drops to the image's orb account.
cat > /usr/local/bin/amp <<'STUB'
#!/bin/sh
set -eu
test "$*" = "orb bootstrap --log-file /home/user/.cache/amp/logs/bootstrap.log"
test "$(id -u):$(id -g)" = 1000:1000
test "$HOME" = /home/user
test "$PWD" = /home/user
test "$ORB_TOKEN" = fixture-orb-secret
test -z "${AMP_ORB_PROVIDER_TOKEN:-}"
test -z "${AMP_URL:-}"
test "$(stat -c '%u %a' /home/user/.cache/amp/logs/bootstrap.log)" = "1000 600"
printf '%s\n' 'fixture bootstrap output'
printf '%s\n' ok > /home/user/bootstrap-ok
exec sleep 120
STUB
node /tmp/mock.mjs &
mock=$!
export GHOSTRACK_CORE_ORIGIN=https://127.0.0.1:8443
runuser -u user --preserve-environment -- /usr/local/bin/ghostrack-amp-orb > orb.log 2>&1 &
agent=$!
trap 'kill -TERM "$agent" "$mock" 2>/dev/null || true' EXIT
for attempt in {1..360}; do
    if test -f coordinator-ok && test -f /home/user/bootstrap-ok; then
        ! grep -Eq 'fixture-instance-bearer|fixture-orb-secret' orb.log
        grep -qx 'fixture bootstrap output' /home/user/.cache/amp/logs/bootstrap.log
        exit 0
    fi
    kill -0 "$mock" && kill -0 "$agent" || break
    sleep 0.2
done
cat orb.log
exit 1
ORB
orb_check=$!
for _ in {1..40}; do
    if timeout 5s docker exec "$orb_fixture" test -f /tmp/amp-smoke/listening; then break; fi
    sleep 0.25
done
timeout 5s docker exec "$orb_fixture" test -f /tmp/amp-smoke/listening
timeout 20s docker run --detach --rm --name "$coordinator_fixture" \
    --network "container:$orb_fixture" --mount "$mount" --entrypoint /bin/sleep "$coordinator" 120 >/dev/null

timeout 75s docker exec -i "$coordinator_fixture" /bin/bash -es <<'COORDINATOR'
cd /tmp/amp-smoke
install -m 0644 ca.crt /usr/local/share/ca-certificates/amp-smoke.crt
update-ca-certificates > /dev/null 2>&1
install -d -m 0700 /run/ghostrack
install -m 0400 identity /run/ghostrack/identity
cat > /usr/local/bin/amp <<'STUB'
#!/bin/sh
set -eu
fixture=/tmp/amp-smoke/provider
test "$1:$2:$3:$4:$5" = "orb:provider:/usr/local/bin/ghostrack-amp-dispatch:--log-file:/dev/null"
test "$AMP_SKIP_UPDATE_CHECK" = 1
test -z "${ORB_TOKEN:-}"
uid=$(id -u)
test "$uid" -ge 20000
test "$(id -G)" = "$uid"
test "$PWD" = "$HOME"
test "$(stat -c '%u %a' "$HOME")" = "$uid 700"
test "$TMPDIR" = "$HOME"
test ! -r /run/ghostrack/identity
grep -q '^NoNewPrivs:[[:space:]]*1$' /proc/self/status
case "$AMP_ORB_PROVIDER_TOKEN" in
    fixture-moving-provider)
        test "$#" = 7
        test "$6" = --amp-url
        case "$7" in
            https://old.ampcode.com) tag=old ;;
            https://new.ampcode.com)
                tag=new
                test ! -e "/proc/$(cat "$fixture/old.pid")"
                test ! -e "/proc/$(cat "$fixture/old.child")"
                ;;
            *) exit 1 ;;
        esac
        ;;
    fixture-other-provider)
        tag=other
        test "$#" = 5
        ;;
    *) exit 1 ;;
esac
printf '%s\n' "$$" > "$fixture/$tag.pid"
printf '%s\n' "$uid" > "$fixture/$tag.uid"
# Deliberately share only synthetic local keys so the fixture can prove
# that knowing another provider's key is insufficient to submit its jobs.
printf '%s\n' "$GHOSTRACK_DISPATCH_KEY" > "$fixture/$tag.key"
printf '%s\n' 'Orb provider started'
trap 'exit 0' TERM
if test "$tag" = old; then
    sleep 120 &
    printf '%s\n' "$!" > "$fixture/old.child"
    ORB_OPERATION=spawn ORB_ID=fixture-one ORB_TOKEN=fixture-job-token "$3" > "$fixture/one.log" &
    first=$!
    ORB_OPERATION=pause ORB_ID=fixture-two ORB_SNAPSHOT_ID=fixture-snapshot "$3" > "$fixture/two.log" &
    second=$!
    wait "$first"
    wait "$second"
    grep -qx 'fixture first line' "$fixture/one.log"
    grep -qx 'fixture second line' "$fixture/two.log"
    touch "$fixture/jobs-ok"
fi
while :; do sleep 1; done
STUB
chmod 0755 /usr/local/bin/amp
sha=$(sha256sum /usr/local/bin/amp | cut -d ' ' -f 1)
printf 'AMP_VERSION=fixture\nAMP_SHA256=%s\n' "$sha" > /usr/local/share/ghostrack-amp/amp-pin.env
export GHOSTRACK_CORE_ORIGIN=https://127.0.0.1:8443
/usr/local/sbin/ghostrack-amp-start coordinator > coordinator.log 2>&1 &
agent=$!
trap 'kill -TERM "$agent" 2>/dev/null || true; cat coordinator.log' EXIT
for tries in {1..80}; do
    if test -s provider/old.key && test -s provider/other.key && test -f provider/jobs-ok; then break; fi
    sleep 0.2
done
test -f provider/jobs-ok
old_pid=$(cat provider/old.pid)
old_uid=$(cat provider/old.uid)
other_pid=$(cat provider/other.pid)
other_uid=$(cat provider/other.uid)
test "$old_uid" != "$other_uid"
setpriv --reuid "$other_uid" --regid "$other_uid" --clear-groups --no-new-privs -- /bin/sh -ec '
    test ! -r "/proc/$1/environ"
    test ! -x "/run/ghostrack-amp/$2"
    test ! -r /run/ghostrack/identity
' fixture "$old_pid" "$old_uid"
status=0
result=$(timeout 5s setpriv --reuid "$other_uid" --regid "$other_uid" --clear-groups --no-new-privs -- env \
    GHOSTRACK_DISPATCH_KEY="$(cat provider/old.key)" GHOSTRACK_DISPATCH_SOCKET=/run/ghostrack-amp/dispatch.sock \
    ORB_OPERATION=pause ORB_ID=cross-peer /usr/local/bin/ghostrack-amp-dispatch 2>&1) || status=$?
test "$status" = 1
test "$result" = "the orb job was refused"
touch provider/isolation-ok
for tries in {1..40}; do
    test ! -f poll-failed || break
    sleep 0.2
done
test -f poll-failed
kill -0 "$old_pid" "$other_pid"
test ! -e provider/new.pid
touch provider/transient-ok
for tries in {1..80}; do
    test ! -f reports-ok || break
    sleep 0.2
done
test -f reports-ok
kill -0 "$other_pid" "$(cat provider/new.pid)"
test "$(cat provider/other.pid)" = "$other_pid"
kill -TERM "$agent"
wait "$agent"
test ! -e "/proc/$other_pid"
test ! -S /run/ghostrack-amp/dispatch.sock
! grep -Eq 'fixture-instance-bearer|fixture-(moving|other)-provider|fixture-job-token' coordinator.log
touch coordinator-ok
trap - EXIT
COORDINATOR
wait "$orb_check"

printf 'Built and checked %s and %s\n' "$orb" "$coordinator"
if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    printf 'orb=%s\ncoordinator=%s\n' "$orb" "$coordinator" >> "$GITHUB_OUTPUT"
fi
