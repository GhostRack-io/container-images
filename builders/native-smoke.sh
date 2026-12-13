#!/bin/sh
set -eu

# shellcheck source=/dev/null
. /etc/os-release
test "$ID" = "$1"
if [ "$ID" = arch ]; then
    test "$BUILD_ID" = "$2"
else
    test "$VERSION_ID" = "$2" || test "${VERSION_ID%%.*}" = "$2"
fi
test "$(id -u)" = 0
# This script runs through the guest's public TCP sshd service. Its PAM
# session must land in the same root slice as the controller's SSH session.
case "$(cat /proc/self/cgroup)" in
    '0::/user.slice/user-0.slice/'*) ;;
    *) printf '%s\n' 'The TCP SSH session is outside user-0.slice' >&2; exit 1 ;;
esac
test "$(uname -m)" = x86_64
test "$(uname -r)" = "$4"
test "$(systemctl is-system-running --wait)" = running
test -s /etc/ssh/ssh_host_ed25519_key.pub
test ! -e /var/lib/ghostd/host-id

case "$ID" in
    debian|ubuntu)
        for unit in apt-daily.timer apt-daily-upgrade.timer; do
            test "$(systemctl is-enabled "$unit" || :)" = masked
            if systemctl is-active --quiet "$unit"; then exit 1; fi
            printf '%s masked and inactive\n' "$unit"
        done
        test "$(apt-config shell PeriodicEnabled APT::Periodic::Enable)" = "PeriodicEnabled='0'"
        test ! -s /var/log/apt/history.log
        test -z "$(find /var/lib/apt/lists -maxdepth 1 -type f ! -name lock -print)"
        ;;
    arch)
        test "$(systemctl show -p Result --value ghostrack-pacman-init.service)" = success
        gpg --homedir /etc/pacman.d/gnupg --list-secret-keys --with-colons |
            grep '^sec:' >/dev/null
        ;;
esac

for tool in git git-lfs ssh scp rsync curl bash sha256sum find sed grep awk jq file patch \
    tar gzip bzip2 xz zstd zip unzip gcc g++ make pkg-config pkgconf cmake ninja \
    python3 nix nix-build nix-shell ghostd; do
    command -v "$tool"
done
for tool in docker dockerd docker-buildx buildx buildctl buildkitd docker-compose podman buildah crane; do
    if command -v "$tool" >/dev/null; then
        printf 'Unexpected binary: %s\n' "$tool" >&2
        exit 1
    fi
done
for dir in /usr/local/lib /usr/local/libexec /usr/lib /usr/libexec /root/.docker; do
    test ! -e "$dir/docker/cli-plugins/docker-buildx"
    test ! -e "$dir/cli-plugins/docker-buildx"
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
printf '#include <stdio.h>\nint main(void) { return puts("native-c") < 0; }\n' > smoke.c
printf '#include <iostream>\nint main() { std::cout << "native-cxx"; }\n' > smoke.cc
cat > CMakeLists.txt <<'CMAKE'
cmake_minimum_required(VERSION 3.16)
project(renter_smoke C CXX)
add_executable(smoke-c smoke.c)
add_executable(smoke-cxx smoke.cc)
CMAKE
cmake -G Ninja -S . -B build
cmake --build build
test "$(build/smoke-c)" = native-c
test "$(build/smoke-cxx)" = native-cxx
python3 -m venv venv
venv/bin/python -c 'import sys; assert sys.prefix != sys.base_prefix'
venv/bin/python -m pip --version
git init -q
git lfs track '*.bin'
printf 'renter build\n' > fixture.bin
git add .gitattributes fixture.bin
git show :fixture.bin > fixture.pointer
git lfs pointer --check --file=fixture.pointer

nix_version=$(nix --version)
test "$nix_version" = "nix (Nix) $3"
nix --offline store info --store local
nix config show --json | jq -e '."experimental-features".value | index("nix-command") != null and index("flakes") != null' >/dev/null
stored=$(nix --offline store add-file --store local fixture.bin)
nix --offline path-info --store local "$stored"
cmp fixture.bin "$stored"

python3 - <<'PY'
import subprocess
with subprocess.Popen(["ghostd", "stdio", "--client", "image-smoke"],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as relay:
    try:
        assert relay.stdout.read(16) == b"\x00\xffghostd-hello\x00\x01"
    finally:
        relay.terminate()
PY
ghostd status
ghostd stop
git --version
git lfs version
pkgconf --version
ninja --version
nix --version
ghostd --version

if [ "$ID" = rocky ]; then
    mkdir -p rpm/SPECS
    cat > rpm/SPECS/fixture.spec <<'SPEC'
Name: ghostrack-renter-smoke
Version: 1
Release: 1
Summary: Renter builder RPM smoke fixture
License: MIT

%description
A local RPM built and installed in a disposable stock guest.

%build
printf '#include <stdio.h>\nint main(void) { return puts("native-rpm") < 0; }\n' > smoke.c
gcc %{optflags} smoke.c -o ghostrack-renter-smoke

%install
install -D -m 0755 ghostrack-renter-smoke %{buildroot}%{_bindir}/ghostrack-renter-smoke

%files
%{_bindir}/ghostrack-renter-smoke
SPEC
    # No source lives outside the script, and no external repo is needed.
    rpmbuild -bb --define '_build_id_links none' --define 'debug_package %{nil}' \
        --define "_topdir $work/rpm" rpm/SPECS/fixture.spec
    cp rpm/RPMS/x86_64/ghostrack-renter-smoke-1-1.x86_64.rpm /tmp/renter-smoke.rpm
    rpm --version
fi
