# GhostRack login banner. Sourced by /etc/profile on interactive logins.
# shellcheck shell=sh

case $- in
    *i*) ;;
    *) return 0 ;;
esac

# Bash reads user startup files after this profile. Check the prompt after
# those files have run. Leave any prompt hook installed by them in charge.
ghostrack_default_bash_prompt() {
    [ "${PROMPT_COMMAND-}" = ghostrack_default_bash_prompt ] || return 0
    unset 'PROMPT_COMMAND[0]' 2>/dev/null || return 0
    # Startup files can append to the scalar hook, making it an array.
    # Leave the remaining commands in charge in that case.
    # shellcheck disable=SC3044 # This function is only installed by Bash.
    if declare -p PROMPT_COMMAND >/dev/null 2>&1; then
        return 0
    fi
    [ -t 1 ] && [ -t 2 ] && [ "${NO_COLOR+x}" != x ] && [ -n "${TERM:-}" ] && [ "$TERM" != dumb ] || return 0
    # Compare Bash's literal prompt, including its deferred expansion.
    # shellcheck disable=SC2016
    case ${PS1-} in
        '\s-\v\$ ' | '[\u@\h \W]\$ ' | '\u@\h:\w\$ ')
            PS1='\[\033[1;95m\]\u@\h\[\033[0m\]:\[\033[36m\]\w\[\033[0m\]\$ '
            ;;
        '${debian_chroot:+($debian_chroot)}\u@\h:\w\$ ' | '\[\e]0;\u@\h: \w\a\]${debian_chroot:+($debian_chroot)}\u@\h:\w\$ ')
            PS1=${PS1%'\u@\h:\w\$ '}'\[\033[1;95m\]\u@\h\[\033[0m\]:\[\033[36m\]\w\[\033[0m\]\$ '
            ;;
    esac
}

if [ -t 1 ] && [ -t 2 ] && [ "${NO_COLOR+x}" != x ] && [ -n "${TERM:-}" ] && [ "$TERM" != dumb ]; then
    if [ -n "${BASH_VERSION:-}" ]; then
        # shellcheck disable=SC3044 # Bash-only branch.
        if ! declare -p PROMPT_COMMAND >/dev/null 2>&1; then
            PROMPT_COMMAND=ghostrack_default_bash_prompt
        fi
    else
        case ${PS1-} in
            '\w \$ ' | '\h:\w\$ ')
                case $(readlink "/proc/$$/exe" 2>/dev/null) in
                    */busybox | */busybox.static)
                        PS1='\[\033[1;95m\]\h\[\033[0m\]:\[\033[36m\]\w\[\033[0m\]\$ '
                        ;;
                esac
                ;;
        esac
    fi
fi

# Some distributions also source /etc/profile.d from an interactive bashrc.
# Print and ask once per login, even if the network answer is unavailable.
if [ -z "${GHOSTRACK_NETWORK_SHOWN:-}" ]; then
    GHOSTRACK_NETWORK_SHOWN=1
    export GHOSTRACK_NETWORK_SHOWN
    (
        ghost='' rack='' reset=''
        if [ -t 1 ] && [ "${NO_COLOR+x}" != x ] && [ -n "${TERM:-}" ] && [ "$TERM" != dumb ]; then
            ghost=$(printf '\033[1;95m')
            rack=$(printf '\033[1m')
            reset=$(printf '\033[0m')
        fi
        # Match the wordmark in deploy/install/install.sh.
        wordmark() {
            printf '  %s%s%s%s%s%s\n' "$ghost" "$1" "$reset" "$rack" "$2" "$reset"
        }
        printf '\n'
        wordmark '  _____ _    _  ____   _____ _______' ' _____             _____ _  __'
        wordmark ' / ____| |  | |/ __ \ / ____|__   __' '|  __ \     /\    / ____| |/ /'
        wordmark '| |  __| |__| | |  | | (___    | |  ' '| |__) |   /  \  | |    | '\'' /'
        wordmark '| | |_ |  __  | |  | |\___ \   | |  ' '|  _  /   / /\ \ | |    |  <'
        wordmark '| |__| | |  | | |__| |____) |  | |  ' "| | \\ \\  / ____ \\| |____| . \\"
        wordmark ' \_____|_|  |_|\____/|_____/   |_|  ' "|_|  \\_\\/_/    \\_\\\\_____|_|\\_\\"
        printf '\n'

        guest_uuid() {
            head -c 38 "$1" 2>/dev/null | LC_ALL=C awk '
                NR == 1 && length($0) == 36 && /^[[:xdigit:]-]+$/ &&
                    split($0, part, "-") == 5 &&
                    length(part[1]) == 8 && length(part[2]) == 4 &&
                    length(part[3]) == 4 && length(part[4]) == 4 &&
                    length(part[5]) == 12 { uuid=tolower($0) }
                END { if (NR == 1 && uuid != "") print uuid }
            '
        }

        # Allow extra time for HTTPS setup on the public request.
        guest_network() {
            url='http://169.254.169.42/v1/network.txt?view=login'
            if command -v curl >/dev/null 2>&1; then
                if [ "$(uname -s)" = FreeBSD ]; then
                    uuid=$(kenv -q smbios.system.uuid 2>/dev/null | guest_uuid /dev/stdin)
                else
                    uuid=$(guest_uuid /run/ghostrack-instance-id)
                    [ -n "$uuid" ] || uuid=$(guest_uuid /sys/class/dmi/id/product_uuid)
                fi
                if [ -n "$uuid" ]; then
                    # Only pass a complete successful body to the banner.
                    # Cap the pipe too, for curl versions whose filesize
                    # check needs Content-Length.
                    done_marker=$(printf '\n:ok:')
                    response=$(
                        {
                            curl -q --noproxy '*' --proto '=https' --max-filesize 2048 -fsm 3 \
                                "https://api.ghostrack.io/v1/guest-info/$uuid/login" 2>/dev/null &&
                                printf '%s' "$done_marker"
                        } | head -c 2053
                    )
                    case "$response" in
                        *"$done_marker") printf '%s' "${response%"$done_marker"}" ;;
                    esac
                    return
                fi
                curl --noproxy '*' -fsm 1 "$url" 2>/dev/null
            elif [ "$(uname -s)" = FreeBSD ] && command -v fetch >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
                env -i PATH=/bin:/usr/bin timeout 2 fetch -q -A -T 1 -o - "$url" 2>/dev/null
            elif command -v wget >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
                timeout 1 env -u http_proxy -u HTTP_PROXY -u all_proxy -u ALL_PROXY wget -qT 1 -O - "$url" 2>/dev/null
            fi
        }

        guest_cpu() {
            LC_ALL=C awk -F ':[[:space:]]*' '
                /^model name[[:space:]]*:/ { print $2; found=1; exit }
                /^(Hardware|Processor)[[:space:]]*:/ && $2 !~ /^[0-9]+$/ { fallback=$2 }
                END { if (!found && fallback != "") print fallback }
            '
        }

        guest_os() {
            LC_ALL=C awk -v apostrophe="'" '
                /^PRETTY_NAME=/ {
                    sub(/^PRETTY_NAME=/, "")
                    quote = substr($0, 1, 1)
                    if (length($0) >= 2 && (quote == "\"" || quote == apostrophe) &&
                        substr($0, length($0), 1) == quote)
                        $0 = substr($0, 2, length($0) - 2)
                    print
                    exit
                }
            '
        }

        release=/etc/os-release
        [ -r "$release" ] || release=/usr/lib/os-release
        {
            if [ "$(uname -s)" = FreeBSD ]; then
                sysctl -n hw.model 2>/dev/null || printf '\n'
                printf 'FreeBSD %s\n' "$(freebsd-version -u)"
            else
                printf '%s\n' "$(head -c 4096 /proc/cpuinfo 2>/dev/null | guest_cpu)"
                printf '%s\n' "$(head -c 4096 "$release" 2>/dev/null | guest_os)"
            fi
            guest_network | head -c 2048
        } | LC_ALL=C awk '
            function detail(label, value, limit, end) {
                # Remove terminal controls and bidirectional formatting.
                gsub(/[\001-\037\177]/, "", value)
                gsub(/\302[\200-\237]|\330\234|\342\200[\216\217\250-\256]|\342\201[\246-\257]/, "", value)
                limit=(label == "Forwards") ? 2048 : 256
                if (length(value) > limit) {
                    end=limit
                    while (substr(value, end+1, 1) ~ /[\200-\277]/) end--
                    value=substr(value, 1, end)
                }
                if (value != "") printf "  %-16s%s\n", label, value
            }
            NR <= 2 { field[NR]=$0; next }
            !network_read {
                network_read=1
                if ($0 == "GhostRack login 1") {
                    login=1
                } else if (/^Dedicated IP /) {
                    row["Dedicated IP"]=substr($0, 14)
                } else if (/^Shared IP /) {
                    shared=substr($0, 11)
                    if (match(shared, /; outgoing ports? /)) {
                        row["Outgoing ports"]=substr(shared, RSTART+RLENGTH)
                        shared=substr(shared, 1, RSTART-1)
                    }
                    if (match(shared, /, ports /)) {
                        row["Forwards"]=substr(shared, RSTART+RLENGTH)
                        shared=substr(shared, 1, RSTART-1)
                    }
                    row["Shared IP"]=shared
                } else if ($0 == "Address not known yet.") {
                    row["Network"]=$0
                }
                next
            }
            login && index($0, "\t") {
                tab=index($0, "\t")
                label=substr($0, 1, tab-1)
                row[label]=substr($0, tab+1)
            }
            END {
                detail("Size", row["Size"])
                detail("CPU", field[1])
                detail("Root disk", row["Root disk"])
                if (row["Disk IOPS"] != "" || row["Disk write"] != "") {
                    detail("Disk IOPS", row["Disk IOPS"])
                    detail("Disk write", row["Disk write"])
                } else {
                    detail("Disk I/O", row["Disk I/O"])
                }
                detail("Host bandwidth", row["Host bandwidth"])
                detail("OS", field[2])
                detail("Image", row["Image"])
                detail("Digest", row["Digest"])
                detail("Dedicated IP", row["Dedicated IP"])
                detail("Shared IP", row["Shared IP"])
                detail("Forwards", row["Forwards"])
                detail("Outgoing ports", row["Outgoing ports"])
                if (sub(/^IPv6 /, "", row["Network"])) detail("IPv6", row["Network"])
                else detail("Network", row["Network"])
            }
        '
        printf '\n'
    )
fi
