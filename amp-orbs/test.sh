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
        if test "$1" = coordinator; then
            command -v sshd
            cut -f 1 /usr/local/share/ghostrack-amp/DEBIAN-PACKAGES | grep -qx openssh-server
            test "$(stat -c "%u %a" /etc/ssh/sshd_config.d/ghostrack-amp.conf)" = "0 644"
            # The platform writes the host key: none is built into the image.
            for key in /etc/ssh/ssh_host_*; do test ! -e "$key"; done
            test ! -e /usr/lib/openssh/sftp-server
            for record in /var/log/wtmp /var/log/btmp /var/log/lastlog /var/lib/wtmpdb; do
                test "$(readlink "$record")" = /dev/null
            done
        elif command -v sshd; then
            exit 1
        fi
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
        # Amp's own updater links the canonical path to the orb user's
        # copy. The link survives a restart's install.
        timeout 20s docker exec -i --user 1000:1000 "$sandbox" /bin/sh -es <<'LINK'
install -d "$HOME/.amp/bin"
printf '#!/bin/sh\nprintf "fixture-link\\n"\n' > "$HOME/.amp/bin/amp"
chmod 0755 "$HOME/.amp/bin/amp"
sudo -n ln -sfn "$HOME/.amp/bin/amp" /usr/local/bin/amp
LINK
        # shellcheck disable=SC2016
        timeout 20s docker exec "$sandbox" /bin/sh -ec '
            /usr/local/sbin/ghostrack-amp-install orb
            test "$(readlink /usr/local/bin/amp)" = /home/user/.amp/bin/amp
            test "$(amp --version)" = "fixture-link"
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
    setpriv --pdeathsig KILL -- /bin/true
    case "$(GHOSTRACK_DISPATCH_KEY=fake /usr/local/bin/ghostrack-amp-dispatch 2>&1)" in
        "missing dispatch key") ;;
        *) exit 1 ;;
    esac
    mkdir -p /run/ghostrack
    umask 077
    printf "%064d\n" 0 > /run/ghostrack/identity
    printf "#!/bin/sh\nexit 0\n" > /usr/local/sbin/ghostrack-amp-install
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
# The operator's sshd: key-only root with the platform's host key, up while
# the Amp CLI install fails, and nothing recorded per connection.
timeout 120s docker run --rm -i --network none --entrypoint /bin/bash "$coordinator" -es <<'LOGIN'
# The runtime prefixes each of its lines with the UTC time.
stamp='[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z'
# errexit ignores a command negated with !.
refute() {
    if "$@"; then
        printf 'unexpectedly succeeded: %s\n' "$*" >&2
        exit 1
    fi
}
sshd_running() {
    for comm in /proc/[0-9]*/comm; do
        case "$(cat "$comm" 2>/dev/null)" in sshd*) return 0 ;; esac
    done
    return 1
}
zombie_of() {
    for stat in /proc/[0-9]*/stat; do
        fields=$(cat "$stat" 2>/dev/null) || continue
        read -r state parent _ <<< "${fields##*) }"
        if [[ $state == Z && $parent == "$1" ]]; then return 0; fi
    done
    return 1
}
start() {
    : > /run/install-runs
    /usr/local/sbin/ghostrack-amp-start coordinator > /run/runtime.log 2>&1 &
    runtime=$!
    for tries in {1..50}; do
        test ! -s /run/install-runs || break
        sleep 0.1
    done
    test -s /run/install-runs
}
stop() {
    kill -TERM "$runtime"
    wait "$runtime"
}
login() {
    ssh -n -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=5 \
        -o UserKnownHostsFile=/run/known_hosts -o StrictHostKeyChecking=yes "$@"
}
# No network, so a stub stands in for the failing installer.
cat > /usr/local/sbin/ghostrack-amp-install <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> /run/install-runs
printf '%s\n' 'fixture install failure' >&2
exit 1
STUB
ssh-keygen -q -t ed25519 -N '' -C fixture-host -f /run/host_key
ssh-keygen -q -t ed25519 -N '' -C fixture-operator -f /run/operator
ssh-keygen -q -t ed25519 -N '' -C fixture-other -f /run/other

# Without authorized keys, and without a host key, no sshd starts.
start
sleep 0.5
refute sshd_running
stop
install -d -m 0700 /root/.ssh
install -m 0600 /run/operator.pub /root/.ssh/authorized_keys
start
sleep 0.5
refute sshd_running
grep -Eqx "$stamp SSH keys without a host key, sshd not started" /run/runtime.log
stop

install -m 0600 /run/host_key /etc/ssh/ssh_host_ed25519_key
install -m 0644 /run/host_key.pub /etc/ssh/ssh_host_ed25519_key.pub
install -d -m 0755 /run/sshd
sshd -t
sshd -T > /run/effective
for setting in 'hostkey /etc/ssh/ssh_host_ed25519_key' 'permitrootlogin without-password' \
    'authenticationmethods publickey' 'passwordauthentication no' 'kbdinteractiveauthentication no' \
    'allowusers root' 'disableforwarding yes' 'permittunnel no' 'printlastlog no' \
    'logingracetime 20' 'maxauthtries 6' 'loglevel ERROR'; do
    grep -qix "$setting" /run/effective
done
test "$(grep -ci '^hostkey ' /run/effective)" = 1
printf '127.0.0.1 %s\n' "$(cut -d ' ' -f 1,2 /run/host_key.pub)" > /run/known_hosts
find /var/log /var/lib -printf '%p %y %s %T@\n' | sort > /run/records-before

start
for tries in {1..50}; do
    if login -i /run/operator root@127.0.0.1 true 2>/dev/null; then break; fi
    sleep 0.2
done
test "$(login -i /run/operator root@127.0.0.1 id -u)" = 0
refute login -i /run/other root@127.0.0.1 true 2>/dev/null
refute login -i /run/operator -o ExitOnForwardFailure=yes -R 0:127.0.0.1:22 root@127.0.0.1 true 2>/dev/null
status=0
answer=$(login -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive \
    root@127.0.0.1 true 2>&1) || status=$?
test "$status" = 255
[[ $answer == *'Permission denied (publickey).'* ]]
# A login's leftover process is adopted and reaped by the runtime.
leftover=$(login -i /run/operator root@127.0.0.1 'setsid sleep 1.5 < /dev/null > /dev/null 2>&1 & echo $!')
sleep 0.5
fields=$(cat "/proc/$leftover/stat")
read -r _ parent _ <<< "${fields##*) }"
test "$parent" = "$runtime"
sleep 1.5
test ! -e "/proc/$leftover"
refute zombie_of "$runtime"
# A crashed sshd is restarted.
pkill -KILL -x sshd
sleep 0.5
for tries in {1..50}; do
    if login -i /run/operator root@127.0.0.1 true 2>/dev/null; then break; fi
    sleep 0.2
done
login -i /run/operator root@127.0.0.1 true
# The installer keeps being retried while logins work.
for tries in {1..100}; do
    test "$(wc -l < /run/install-runs)" -lt 2 || break
    sleep 0.1
done
test "$(sort -u /run/install-runs)" = coordinator
test "$(wc -l < /run/install-runs)" -ge 2
kill -0 "$runtime"
grep -Eqx "$stamp Amp CLI installation failed, retrying in 5 s" /run/runtime.log
grep -qx 'fixture install failure' /run/runtime.log
find /var/log /var/lib -printf '%p %y %s %T@\n' | sort > /run/records-after
diff /run/records-before /run/records-after
refute grep -Eqi 'accepted|failed (publickey|password)|invalid user|preauth|disconnect' /run/runtime.log
# An agent that offers other keys before the operator's still logs in.
eval "$(ssh-agent -s)" > /dev/null
for key in a b c d; do ssh-keygen -q -t ed25519 -N '' -C "fixture-$key" -f "/run/agent-$key"; done
ssh-add -q /run/agent-a /run/agent-b /run/agent-c /run/agent-d /run/operator
test "$(ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o UserKnownHostsFile=/run/known_hosts \
    -o StrictHostKeyChecking=yes root@127.0.0.1 id -u)" = 0
ssh-agent -k > /dev/null
# A login still open when the runtime stops ends with it.
: > /run/held
login -i /run/operator root@127.0.0.1 'echo $$ > /run/held; exec sleep 30' &
client=$!
for tries in {1..50}; do
    test ! -s /run/held || break
    sleep 0.1
done
held=$(cat /run/held)
kill -0 "$held"
stop
test ! -e "/proc/$held"
refute sshd_running
wait "$client" || true
refute zombie_of 1
LOGIN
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
