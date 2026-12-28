#!/usr/bin/env bash

set -u
umask 077

script_dir=$(cd -- "$(dirname -- "$0")" && pwd) || exit 1
candidate=${1:-"$script_dir/../install.sh"}
if [[ ! -r "$candidate" ]]; then
    printf '无法读取待测脚本 %s\n' "$candidate" >&2
    exit 1
fi
workdir=$(mktemp -d /tmp/hy2-regression.XXXXXX) || exit 1
workdir=$(cd -P -- "$workdir" && pwd) || exit 1
trap 'rm -rf -- "$workdir"' EXIT
trap 'exit 1' HUP INT TERM

# 只给被测脚本提供白名单中的本地工具。服务、网络和安装命令均使用桩。
bin="$workdir/bin"
mkdir "$bin" || exit 1
for tool in awk cat chmod cmp cp cut date dirname grep head jq ln mkdir mktemp mv python3 readlink rm rmdir sed sha256sum stat tar tr; do
    tool_path=$(command -v "$tool") && ln -s "$tool_path" "$bin/$tool" || exit 1
done
ln -s /bin/bash "$bin/bash" || exit 1
ln -s "$(command -v openssl)" "$bin/real-openssl" || exit 1
mv "$bin/cat" "$bin/real-cat" || exit 1
mv "$bin/ln" "$bin/real-ln" || exit 1

cat > "$bin/stub" <<'STUB' || exit 1
#!/bin/bash

log() { printf '%s\n' "$*" >> "$SANDBOX/trace"; }
kernel_asset() {
    printf '%s\n' '#!/bin/bash' '[[ "$1" == version ]] || exit 1' "printf 'Version: %s\\n' '$release_version'"
}
config="$SANDBOX/etc/hysteria/config.yaml"
unit="$SANDBOX/etc/systemd/system/hysteria-server.service"
release_version=v2.7.0
if [[ -f "$SANDBOX/release-version" ]]; then release_version=$(real-cat "$SANDBOX/release-version"); fi
if cmp -s "$SANDBOX/old-config" "$config" 2>/dev/null; then
    revision=old
else
    revision=new
fi

case ${0##*/} in
    ln)
        if [[ "$1" == -T ]] && ! real-ln --version >/dev/null 2>&1; then
            shift 2
            [[ ! -d "$2" ]] || exit 1
        fi
        exec real-ln "$@"
        ;;
    flock)
        [[ "$*" == '-n 9' ]] || exit 1
        exec python3 -c 'import fcntl; fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null
        ;;
    cat)
        if [[ "$FAULT" == config-write && $# -eq 0 ]]; then
            content=$(real-cat)
            if [[ "$content" == listen:* ]]; then
                log 'config write failed'
                printf '%s\n' "${content%%$'\n'*}"
                exit 1
            fi
            printf '%s\n' "$content"
        else
            exec real-cat "$@"
        fi
        ;;
    curl)
        case "$*" in
            *api.github.com/repos/apernet/hysteria/releases/latest*)
                digest=$(kernel_asset | sha256sum)
                printf '{"tag_name":"app/%s","assets":[{"name":"hysteria-linux-amd64","digest":"sha256:%s"}]}\n' \
                    "$release_version" "${digest%% *}"
                ;;
            *github.com/apernet/hysteria/releases/download/*)
                while [[ $# -gt 1 && "$1" != -o ]]; do shift; done
                [[ "$1" == -o && "$2" == "$SANDBOX/"* ]] || exit 1
                if [[ "$FAULT" == kernel-download ]]; then
                    printf 'partial-download\n' > "$2"
                    exit 1
                fi
                kernel_asset > "$2"
                ;;
            *raw.githubusercontent.com/Ericsunsk/hysteria2-script/main/install.sh*)
                while [[ $# -gt 1 && "$1" != -o ]]; do shift; done
                [[ "$1" == -o && "$2" == "$SANDBOX/"* ]] || exit 1
                if [[ "$FAULT" == script-good ]]; then
                    printf '%s\n' '#!/bin/bash' 'shortcut_register() { :; }' 'case "${1:-}" in' \
                        '    version) printf "fixture-script-version\n" ;;' 'esac' > "$2"
                else
                    printf '#!/bin/bash\ninvalid(\n' > "$2"
                fi
                ;;
            *get.hy2.sh*)
                while [[ $# -gt 1 && "$1" != -o ]]; do shift; done
                [[ "$1" == -o && "$2" == "$SANDBOX/"* ]] || exit 1
                printf '%s\n' \
                    'printf "installer\n" >> "$SANDBOX/trace"' \
                    'printf "[Service]\nExecStart=%s/usr/local/bin/hysteria server --config %s/etc/hysteria/config.yaml\nAmbientCapabilities=CAP_NET_ADMIN\n" "$SANDBOX" "$SANDBOX" > "$SANDBOX/etc/systemd/system/hysteria-server.service"' > "$2"
                ;;
            *api.ipify.org*)
                [[ "$FAULT" != ipv6-only ]] || exit 7
                printf '192.0.2.1\n'
                ;;
            *api64.ipify.org*) printf '2001:db8::1\n' ;;
            *ip-api.com*)
                if [[ "$FAULT" == overlapping-install && ! -e "$SANDBOX/second-status" ]]; then
                    FAULT=none bash "$SANDBOX/install.sh" install < "$SANDBOX/second-input" \
                        > "$SANDBOX/second-output" 2>&1
                    printf '%s\n' "$?" > "$SANDBOX/second-status"
                fi
                printf '{"countryCode":"CN"}\n'
                ;;
            *speed.cloudflare.com*)
                if [[ "$FAULT" == speedtest-racing-install ]]; then
                    cp "$SANDBOX/old-config" "$config"
                    exit 1
                fi
                printf '12500000\n'
                [[ "$FAULT" != speedtest-failed ]]
                ;;
            *) exit 1 ;;
        esac
        ;;
    dnf)
        [[ "$FAULT" != dependencies-failed ]] || exit 1
        if [[ "$FAULT" == speedtest-package-unavailable ]]; then
            [[ " $* " == *' diffutils '* && " $* " != *' speedtest-cli '* ]]
        fi
        ;;
    openssl)
        if [[ -f "$SANDBOX/real-tls" ]]; then
            exec real-openssl "$@"
        fi
        case "$1" in
            req)
                while [[ $# -gt 0 ]]; do
                    case "$1" in
                        -keyout)
                            [[ "$2" == "$SANDBOX/"* ]] || exit 1
                            printf 'new key\n' > "$2"; shift ;;
                        -out)
                            [[ "$2" == "$SANDBOX/"* ]] || exit 1
                            if [[ "$FAULT" == certificate ]]; then
                                log 'certificate generation failed'
                                exit 1
                            fi
                            printf 'new cert\n' > "$2"; shift ;;
                    esac
                    shift
                done
                ;;
            x509) printf 'subject=CN = bing.com\n' ;;
            *) exit 1 ;;
        esac
        ;;
    timeout)
        [[ "$1" == 6 ]] || exit 1
        shift
        exec "$@"
        ;;
    speedtest-cli)
        [[ "$FAULT" == speedtest-low && "$*" == '--simple --secure' ]] || exit 1
        printf 'Ping: 31.08 ms\nDownload: 6.25 Mbit/s\nUpload: 0.80 Mbit/s\n'
        ;;
    docker|docker-compose)
        old_image=$(real-cat "$SANDBOX/old-image")
        new_image=$(real-cat "$SANDBOX/new-image" 2>/dev/null)
        running=false
        container_state=exited
        if [[ -f "$SANDBOX/docker-active" ]]; then
            running=true
            container_state=running
            if [[ -f "$SANDBOX/docker-restarting" ]]; then container_state=restarting; fi
            if [[ "$FAULT" == docker-candidate-paused && "$(real-cat "$SANDBOX/docker-image")" == "$new_image" ]]; then
                container_state=paused
            fi
        fi
        case " $* " in
            ' compose version ') [[ "$COMPOSE" == modern ]] ;;
            ' pull '*)
                log "docker pull $2"
                [[ -n "$new_image" && "$FAULT" != docker-pull ]] || exit 1
                : > "$SANDBOX/image-pulled"
                ;;
            ' image inspect --format '*)
                [[ -f "$SANDBOX/image-pulled" ]] && printf '%s\n' "$new_image"
                ;;
            ' image inspect '*)
                [[ ( "$3" == "$old_image" && ! -f "$SANDBOX/image-pruned" ) ||
                    ( "$3" == "$new_image" && -f "$SANDBOX/image-pulled" ) ]]
                ;;
            ' image save -o '*)
                [[ "$PWD" == "$SANDBOX/"* && "$4" == .release.*/* ]] || exit 1
                printf '%s\n' "$5" > "$4"
                ;;
            ' image load -i '*)
                [[ "$PWD" == "$SANDBOX/"* && "$4" == .release.*/* ]] || exit 1
                [[ "$(real-cat "$4")" == "$old_image" ]] || exit 1
                rm -f "$SANDBOX/image-pruned"
                ;;
            ' run --rm --pull=never --network none --entrypoint hysteria '*)
                case "$8" in
                    "$old_image") printf 'Version:\tv2.6.0\n' ;;
                    "$new_image") printf 'Version:\tv2.7.0\n' ;;
                    *) exit 1 ;;
                esac
                ;;
            ' exec hysteria-server hysteria version ')
                [[ "$running" == true ]] || exit 1
                if [[ "$FAULT" == no-host-kernel ]]; then printf 'Version: v2.14.1\n'; exit 0; fi
                case "$(real-cat "$SANDBOX/docker-image")" in
                    "$old_image") printf 'Version:\tv2.6.0\n' ;;
                    "$new_image")
                        if [[ "$FAULT" == docker-verify ]]; then printf 'Version:\tv2.0.0\n'; else printf 'Version:\tv2.7.0\n'; fi
                        ;;
                    *) exit 1 ;;
                esac
                ;;
            ' logs --tail 50 -f hysteria-server ')
                [[ "$FAULT" != logs-unavailable ]] || exit 1
                printf 'fixture Docker logs\n'
                ;;
            *' down '*)
                compose_file="$SANDBOX/etc/hysteria/docker-compose.yml"
                [[ " $* " == *" -f $compose_file "* && -f "$compose_file" ]] || exit 1
                log "${0##*/} down with compose file: $*"
                [[ "$FAULT" != compose-down ]] || exit 1
                rm -f -- "$SANDBOX/docker-active"
                [[ "$FAULT" != container-remains ]] || exit 0
                rm -f -- "$SANDBOX/docker-id" "$SANDBOX/docker-image"
                ;;
            *' config '*)
                [[ -n "$new_image" ]] || exit 0
                while [[ $# -gt 1 && "$1" != -f ]]; do shift; done
                [[ "$2" == "$SANDBOX/"* ]] || exit 1
                real-cat "$2"
                ;;
            ' exec hysteria-server hysteria check '*)
                [[ "$running" == true && "$FAULT" != no-host-kernel ]]
                ;;
            *' restart '*)
                if [[ "$1" == restart ]]; then
                    log "docker restart $revision: $*"
                else
                    log "compose restart $revision: $*"
                fi
                [[ -f "$SANDBOX/docker-id" ]] || exit 1
                [[ "$FAULT" != manual-service-command ]] || exit 1
                if [[ "$FAULT" == manual-service-state ]]; then
                    rm -f -- "$SANDBOX/docker-active"
                    exit 0
                fi
                if [[ "$FAULT" == service-start && "$revision" == new ]]; then
                    rm -f -- "$SANDBOX/docker-active"
                    exit 1
                fi
                : > "$SANDBOX/docker-active"
                if [[ "$FAULT" == docker-restart-loop ]]; then : > "$SANDBOX/docker-restarting"; fi
                ;;
            *' -f '*' stop '*)
                [[ -f "$SANDBOX/docker-id" && "$FAULT" != manual-service-command ]] || exit 1
                [[ "$FAULT" == manual-service-state ]] || rm -f -- "$SANDBOX/docker-active"
                ;;
            *' up '*|*' create '*)
                log "compose up $revision: $*"
                printf 'aabbccddeeff\n' > "$SANDBOX/docker-id"
                printf 'latest\n' > "$SANDBOX/docker-image"
                for arg in "$@"; do
                    if [[ "$arg" == "$SANDBOX/"* && -f "$arg" ]] &&
                        grep -Eq "^[[:space:]]*image: [\"']?$old_image[\"']?[[:space:]]*$" "$arg"; then
                        printf '%s\n' "$old_image" > "$SANDBOX/docker-image"
                    fi
                    if [[ -n "$new_image" && "$arg" == "$SANDBOX/"* && -f "$arg" ]] &&
                        grep -Eq "^[[:space:]]*image: [\"']?$new_image[\"']?[[:space:]]*$" "$arg"; then
                        printf '%s\n' "$new_image" > "$SANDBOX/docker-image"
                    fi
                done
                [[ "$FAULT" != service-start || "$revision" == old ]] || exit 1
                if [[ " $* " == *' up '* ]]; then : > "$SANDBOX/docker-active"; else rm -f "$SANDBOX/docker-active"; fi
                ;;
            ' ps '*)
                [[ -f "$SANDBOX/docker-id" ]] || exit 0
                container_id=$(real-cat "$SANDBOX/docker-id")
                if [[ " $* " != *' id='* || " $* " == *" id=$container_id "* ]]; then
                    printf '%s\n' "$container_id"
                fi
                ;;
            ' inspect '*)
                [[ -f "$SANDBOX/docker-id" ]] || exit 1
                log "docker inspect $3"
                case "$3" in
                    '{{.State.Status}}') printf '%s\n' "$container_state" ;;
                    '{{.State.Status}} {{.Image}}')
                        printf '%s %s\n' "$container_state" "$(real-cat "$SANDBOX/docker-image")" ;;
                    *com.docker.compose.project.config_files*'.Mounts'*)
                        compose_path="$SANDBOX/etc/hysteria/docker-compose.yml"
                        mount=managed
                        if [[ "$FAULT" == foreign-container-compose ]]; then compose_path="$SANDBOX/foreign/docker-compose.yml"; fi
                        if [[ "$FAULT" == foreign-container-mount ]]; then mount=''; fi
                        printf 'old-project|hysteria|%s|%s\n' "$compose_path" "$mount"
                        ;;
                    *com.docker.compose.project*'{{.Image}}'*)
                        printf 'old-project hysteria %s\n' "$(real-cat "$SANDBOX/docker-image")" ;;
                    *com.docker.compose.project*) printf 'old-project\n' ;;
                    '{{.Image}}') real-cat "$SANDBOX/docker-image" ;;
                    *) exit 1 ;;
                esac
                ;;
            ' start '*)
                [[ "$2" == "$(real-cat "$SANDBOX/docker-id")" ]] || exit 1
                log 'docker start old container'
                : > "$SANDBOX/docker-active"
                ;;
            ' stop '*)
                [[ ( "$2" == "$(real-cat "$SANDBOX/docker-id")" || "$2" == hysteria-server ) &&
                    "$FAULT" != docker-stop ]] || exit 1
                rm -f "$SANDBOX/docker-active" "$SANDBOX/docker-restarting"
                ;;
            ' rm '*)
                [[ "$2" == "$(real-cat "$SANDBOX/docker-id")" && ! -f "$SANDBOX/docker-active" ]] || exit 1
                rm -f "$SANDBOX/docker-id"
                ;;
            *) exit 1 ;;
        esac
        ;;
    systemctl)
        case "$*" in
            'show '*ActiveState*UnitFileState*)
                if [[ -f "$unit" ]]; then printf 'LoadState=loaded\n'; else printf 'LoadState=not-found\n'; fi
                if [[ -f "$SANDBOX/systemd-active" ]]; then printf 'ActiveState=active\n'; else printf 'ActiveState=inactive\n'; fi
                if [[ -f "$SANDBOX/systemd-enabled" ]]; then printf 'UnitFileState=enabled\n'; else printf 'UnitFileState=disabled\n'; fi
                ;;
            'show -p ExecStart --value '*)
                [[ -f "$unit" ]] || exit 1
                command_line=$(sed -n 's/^ExecStart=//p' "$unit")
                if [[ "$FAULT" == foreign-unit-override ]]; then
                    command_line="$SANDBOX/usr/local/bin/hysteria server -c $SANDBOX/foreign/config.yaml"
                fi
                printf '{ path=%s ; argv[]=%s ; ignore_errors=no ; }\n' "${command_line%% *}" "$command_line"
                ;;
            'show -p FragmentPath --value '*) [[ ! -f "$unit" ]] || printf '%s\n' "$unit" ;;
            'show -p MainPID --value '*) printf '123\n' ;;
            'list-units --all --plain --no-legend hysteria-server@*.service') ;;
            'list-unit-files --no-legend hysteria-server@*.service')
                for instance in "$SANDBOX/etc/systemd/system"/hysteria-server@*.service; do
                    [[ ! -f "$instance" ]] || printf '%s disabled\n' "${instance##*/}"
                done
                ;;
            'show -p ActiveState --value '*)
                if [[ -f "$SANDBOX/systemd-active" ]]; then printf 'active\n'; else printf 'inactive\n'; fi
                ;;
            'show '*)
                [[ " $* " == *' --value '* ]] || printf 'LoadState='
                if [[ -f "$unit" ]]; then printf 'loaded\n'; else printf 'not-found\n'; fi
                ;;
            'is-active '*firewalld*) [[ "$FIREWALL" == yes ]] ;;
            'is-active '*) [[ -f "$SANDBOX/systemd-active" ]] || exit 3 ;;
            'is-enabled '*)
                if [[ -f "$SANDBOX/systemd-enabled" ]]; then printf 'enabled\n'; else printf 'disabled\n'; exit 1; fi
                ;;
            'enable '*) : > "$SANDBOX/systemd-enabled" ;;
            'disable '*)
                [[ "$FAULT" != service-disable ]] || exit 1
                rm -f -- "$SANDBOX/systemd-enabled"
                ;;
            'start '*|'restart '*|'reload '*)
                log "$1 $revision"
                [[ ! -f "$SANDBOX/docker-active" ]] || exit 1
                [[ "$FAULT" != manual-service-command ]] || exit 1
                if [[ "$FAULT" == manual-service-state ]]; then
                    rm -f -- "$SANDBOX/systemd-active"
                    exit 0
                fi
                if [[ "$FAULT" == kernel-start && -x "$SANDBOX/usr/local/bin/hysteria" &&
                    "$("$SANDBOX/usr/local/bin/hysteria" version)" == 'Version: v2.7.0' ]]; then
                    rm -f -- "$SANDBOX/systemd-active"
                    exit 1
                fi
                if [[ "$FAULT" == service-start && "$revision" == new ]]; then
                    [[ "$1" == reload ]] || rm -f -- "$SANDBOX/systemd-active"
                    exit 1
                fi
                if [[ "$FAULT" == cli-term && "$revision" == new && ! -e "$SANDBOX/term-sent" &&
                    ( "$1" == reload || "$1" == restart ) ]]; then
                    [[ "$TEST_CLI_PID" =~ ^[0-9]+$ && "$TEST_CLI_PID" -gt 1 ]] || exit 1
                    kill -TERM "$TEST_CLI_PID" || exit 1
                    : > "$SANDBOX/term-sent"
                    /bin/sleep 0.4
                fi
                if [[ "$FAULT" == kernel-term && ! -e "$SANDBOX/term-sent" &&
                    "$("$SANDBOX/usr/local/bin/hysteria" version)" == 'Version: v2.7.0' ]]; then
                    [[ "$TEST_CLI_PID" =~ ^[0-9]+$ && "$TEST_CLI_PID" -gt 1 ]] || exit 1
                    kill -TERM "$TEST_CLI_PID" || exit 1
                    : > "$SANDBOX/term-sent"
                    /bin/sleep 0.4
                fi
                : > "$SANDBOX/systemd-active"
                if [[ -x "$SANDBOX/usr/local/bin/hysteria" ]]; then
                    cp "$SANDBOX/usr/local/bin/hysteria" "$SANDBOX/proc/123/exe" || exit 1
                    if [[ "$FAULT" == kernel-same-version && "$1" == restart ]] &&
                        grep -Fxq '# old build with same version' "$SANDBOX/proc/123/exe"; then
                        exit 1
                    fi
                fi
                ;;
            'stop '*)
                [[ "$FAULT" != service-stop && "$FAULT" != manual-service-command ]] || exit 1
                [[ "$FAULT" == service-remains || "$FAULT" == manual-service-state ]] ||
                    rm -f -- "$SANDBOX/systemd-active"
                ;;
            daemon-reload) ;;
            *) exit 1 ;;
        esac
        ;;
    journalctl)
        [[ "$*" == '-u hysteria-server.service -n 50 -f --no-hostname' && "$FAULT" != logs-unavailable ]] || exit 1
        printf 'fixture Systemd logs\n'
        ;;
    firewall-cmd)
        log "firewall-cmd $*"
        if [[ "$1" == --get-default-zone ]]; then printf 'public\n'; exit 0; fi
        scope=runtime
        zone=public
        for arg in "$@"; do
            case "$arg" in
                --permanent) scope=permanent ;;
                --zone=*) zone=${arg#*=} ;;
                --*-port=*) operation=${arg%%=*}; port=${arg#*=} ;;
                *) exit 1 ;;
            esac
        done
        rule="$SANDBOX/firewall-$zone-$scope-${port%/udp}"
        case "$operation" in
            --query-port)
                if [[ -f "$rule" ]]; then printf 'yes\n'; else printf 'no\n'; exit 1; fi ;;
            --add-port)
                [[ "$FAULT" != firewall-add ]] || exit 1
                [[ "$FAULT:$scope" != firewall-runtime:runtime ]] || exit 1
                if [[ -f "$rule" ]]; then printf 'Warning: ALREADY_ENABLED\n' >&2; fi
                : > "$rule"
                printf 'success\n' ;;
            --remove-port)
                rm -f "$rule"
                printf 'success\n' ;;
            *) exit 1 ;;
        esac
        ;;
    ufw)
        rules="$SANDBOX/ufw-rules"
        case "$1" in
            status)
                if [[ ! -f "$rules" ]]; then printf 'Status: inactive\n'; exit 0; fi
                printf 'Status: active\n\n'
                awk '{ printf "[%2d] %s\n", NR, $0 }' "$rules"
                ;;
            allow)
                [[ "$3" == comment && -f "$rules" ]] || exit 1
                printf '%s ALLOW IN Anywhere # %s\n%s (v6) ALLOW IN Anywhere (v6) # %s\n' \
                    "$2" "$4" "$2" "$4" >> "$rules"
                ;;
            --force)
                [[ "$2" == delete && "$3" =~ ^[0-9]+$ ]] || exit 1
                awk -v number="$3" 'NR != number' "$rules" > "$rules.tmp" && mv "$rules.tmp" "$rules"
                ;;
            *) exit 1 ;;
        esac
        ;;
    free) printf 'Mem: 2048\n' ;;
    hysteria)
        [[ "$FAULT" != no-host-kernel ]] || exit 127
        case "$1" in
            version) printf 'Version: v2.14.1\n' ;;
            check) [[ "$FAULT" != no-check ]] ;;
            *) exit 1 ;;
        esac
        ;;
    clear) log menu ;;
    uname) if [[ "${1:-}" == -m ]]; then printf 'x86_64\n'; else printf 'Linux\n'; fi ;;
    sysctl)
        log "sysctl $*"
        case "$1" in
            -n)
                [[ "$FAULT:$2" != kernel-read:net.core.rmem_max ]] || exit 1
                real-cat "$SANDBOX/sysctl/$2"
                ;;
            -w)
                key=${2%%=*}
                value=${2#*=}
                [[ -f "$SANDBOX/sysctl/$key" ]] || exit 1
                [[ "$FAULT:$key:$value" != kernel-write:net.ipv4.tcp_congestion_control:bbr ]] || exit 1
                printf '%s\n' "$value" > "$SANDBOX/sysctl/$key"
                if [[ "$FAULT:$key:$value" == kernel-term:net.core.wmem_max:33554432 ]]; then
                    [[ "$TEST_CLI_PID" =~ ^[0-9]+$ && "$TEST_CLI_PID" -gt 1 ]] || exit 1
                    kill -TERM "$TEST_CLI_PID" || exit 1
                    /bin/sleep 0.4
                fi
                ;;
            *) exit 1 ;;
        esac
        ;;
    ip)
        if [[ "$FAULT" == ipv6-only && "$*" == '-6 addr show' ]]; then
            printf 'inet6 2001:db8::1/64 scope global\n'
        fi
        ;;
    ss|sleep|chown) exit 0 ;;
    id) [[ "$1" == hysteria ]] ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$bin/stub" || exit 1
for tool in cat curl dnf openssl timeout speedtest-cli docker docker-compose systemctl journalctl firewall-cmd ufw free hysteria clear uname ss ip sysctl sleep chown id ln; do
    ln -s stub "$bin/$tool" || exit 1
done
if tool_path=$(command -v flock); then
    ln -s "$tool_path" "$bin/flock" || exit 1
else
    ln -s stub "$bin/flock" || exit 1
fi

fixture() {
    sandbox="$workdir/$case_number"
    config="$sandbox/etc/hysteria/config.yaml"
    compose="$sandbox/etc/hysteria/docker-compose.yml"
    fault=none compose_tool=modern firewall=no
    mkdir -p "$sandbox"/{etc/{hysteria,cron.d,sysctl.d,systemd/system},usr/local/bin,var/backups,tmp,sysctl}
    local key value
    while read -r key value; do
        printf '%s\n' "$value" > "$sandbox/sysctl/$key"
    done <<'SYSCTL'
net.core.rmem_max 212992
net.core.wmem_max 212992
net.core.rmem_default 212992
net.core.wmem_default 212992
net.core.netdev_max_backlog 1000
net.ipv4.udp_rmem_min 4096
net.ipv4.udp_wmem_min 4096
net.core.default_qdisc fq_codel
net.ipv4.tcp_congestion_control cubic
net.ipv4.ip_forward 0
SYSCTL
    : > "$sandbox/usr/local/bin/hy2"
    chmod +x "$sandbox/usr/local/bin/hy2"
    : > "$sandbox/trace"
    printf '[Service]\nExecStart=%s/usr/local/bin/hysteria server --config %s\nAmbientCapabilities=CAP_NET_ADMIN\n' \
        "$sandbox" "$config" > "$sandbox/etc/systemd/system/hysteria-server.service"
    cp "$sandbox/etc/systemd/system/hysteria-server.service" "$sandbox/old-unit"

    # 仅在临时副本中重定位系统路径并跳过 UID 检查，保留命令行入口。
    # shellcheck disable=SC2016
    sed -e 's/if \[\[ \$EUID -ne 0 \]\]; then/if false; then/' \
        -e "s|/tmp/|$sandbox/tmp/|g" \
        -e "s|/etc/|$sandbox/etc/|g" \
        -e "s|/var/backups/|$sandbox/var/backups/|g" \
        -e "s|/proc/\$pid/exe|$sandbox/proc/\$pid/exe|g" \
        -e "s|/usr/local/bin/|$sandbox/usr/local/bin/|g" \
        "$candidate" > "$sandbox/install.sh"
    cat > "$config" <<'YAML'
listen: :24442
auth:
  type: password
  password: old-password
bandwidth:
  up: 10 mbps
  down: 20 mbps
quic:
  initStreamReceiveWindow: 123
  maxStreamReceiveWindow: 234
  initConnReceiveWindow: 345
  maxConnReceiveWindow: 456
YAML
    printf 'old key\n' > "$sandbox/old-key"
    printf 'old cert\n' > "$sandbox/old-cert"
    printf 'sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n' > "$sandbox/old-image"
    cp "$config" "$sandbox/old-config"
    cp "$sandbox/old-key" "$sandbox/etc/hysteria/server.key"
    cp "$sandbox/old-cert" "$sandbox/etc/hysteria/server.crt"
    : > "$sandbox/systemd-active"
    : > "$sandbox/systemd-enabled"
}

run_cli() {
    local input=$1 timeout=${HY2_TEST_CLI_TIMEOUT:-15} child watchdog
    shift
    printf '%s' "$input" > "$sandbox/input"
    # 独立进程组让 watchdog 能清理 CLI 及测试命令桩。
    set -m
    (
        cd "$sandbox"
        # 在 exec 前记录真正的 CLI PID，供取消用例的 systemctl 桩使用。
        # shellcheck disable=SC2016
        exec env -i LC_ALL=C PATH="${cli_path:-$bin}" TMPDIR="$sandbox/tmp" \
            SANDBOX="$sandbox" FAULT="$fault" COMPOSE="$compose_tool" FIREWALL="$firewall" \
            /bin/bash -c 'export TEST_CLI_PID=$$; exec /bin/bash "$@"' bash "$sandbox/install.sh" "$@"
    ) < "$sandbox/input" > "$sandbox/output" 2>&1 &
    child=$!
    (
        set +m
        sleep "$timeout"
        printf '%s\n' "$timeout" > "$sandbox/timed-out"
        kill -TERM -- "-$child" 2>/dev/null || exit 0
        sleep 1
        kill -KILL -- "-$child" 2>/dev/null || :
    ) >/dev/null 2>&1 &
    watchdog=$!
    set +m
    status=0
    wait "$child" 2>/dev/null || status=$?
    if [[ ! -e "$sandbox/timed-out" ]]; then
        kill -TERM -- "-$watchdog" 2>/dev/null || :
    fi
    wait "$watchdog" 2>/dev/null || :
    [[ ! -e "$sandbox/timed-out" ]]
}

has() { grep -Fq -- "$1" "$2"; }
no() { if has "$@"; then return 1; fi; }
kernel_opt_in() {
    run_cli "$install_input" install
    [[ "$status" -eq 0 ]]
    run_cli '' tune
    [[ "$status" -eq 0 ]]
    no 'sysctl ' "$sandbox/trace"
    run_cli $'16\n0\n\n0\n'
    [[ "$status" -eq 0 ]]
    has 'Linux 内核网络调优' "$sandbox/output"
    no 'sysctl ' "$sandbox/trace"
    run_cli '' kernel apply network
    [[ "$status" -eq 0 ]]
    [[ "$(cat "$sandbox/sysctl/net.ipv4.tcp_congestion_control")" == bbr ]]
    [[ "$(cat "$sandbox/sysctl/net.ipv4.ip_forward")" == 0 ]]
    run_cli '' kernel apply forward
    [[ "$status" -eq 0 && "$(cat "$sandbox/sysctl/net.ipv4.ip_forward")" == 1 ]]
    run_cli '' kernel apply network
    [[ "$status" -eq 0 ]]
    printf 'cake\n' > "$sandbox/sysctl/net.core.default_qdisc"
    run_cli '' kernel restore
    [[ "$status" -eq 0 ]]
    [[ "$(cat "$sandbox/sysctl/net.core.default_qdisc")" == cake ]]
    [[ "$(cat "$sandbox/sysctl/net.ipv4.tcp_congestion_control")" == cubic ]]
    [[ "$(cat "$sandbox/sysctl/net.ipv4.ip_forward")" == 0 ]]
}

kernel_apply_retry() {
    fault=$1
    run_cli '' kernel apply network
    [[ "$status" -ne 0 ]] || return 1
    if [[ "$fault" == kernel-term ]]; then [[ "$status" -eq 143 ]] || return 1; fi
    no '已生效' "$sandbox/output"
    [[ "$(cat "$sandbox/sysctl/net.core.rmem_max")" == 212992 ]]
    [[ "$(cat "$sandbox/sysctl/net.core.default_qdisc")" == fq_codel ]]
    [[ ! -e "$sandbox/etc/sysctl.d/99-hy2-network.conf" ]] || return 1
    fault=none
    run_cli '' kernel apply network
    [[ "$status" -eq 0 && "$(cat "$sandbox/sysctl/net.core.rmem_max")" == 33554432 ]]
    has 'net.core.rmem_max = 33554432' "$sandbox/etc/sysctl.d/99-hy2-network.conf"
    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && "$(cat "$sandbox/sysctl/net.core.rmem_max")" == 212992 &&
        ! -e "$sandbox/etc/sysctl.d/99-hy2-network.conf" ]]
}

kernel_rejects_untrusted_state_directory() {
    local state="${config%/*}/.hy2/host" target="${config%/*}/.hy2"
    mkdir -p "$state"
    if [[ "$1" == host ]]; then target=$state; fi
    chmod 777 "$target"
    run_cli '' kernel apply forward
    [[ "$status" -ne 0 && ! -e "$state/kernel-forward" ]]
    [[ "$(cat "$sandbox/sysctl/net.ipv4.ip_forward")" == 0 ]]
    no 'sysctl -w' "$sandbox/trace"
}

kernel_restores_interrupted_pending_value() {
    local state="${config%/*}/.hy2/host/kernel-network"
    mkdir -p "$state"
    printf '212992\n' > "$state/net.core.rmem_max.pending"
    printf '33554432\n' > "$sandbox/sysctl/net.core.rmem_max"
    fault=kernel-read
    run_cli '' kernel restore network
    [[ "$status" -ne 0 && -f "$state/net.core.rmem_max.pending" ]]
    fault=none
    run_cli '' kernel restore network
    [[ "$status" -eq 0 && ! -e "$state/net.core.rmem_max.pending" ]]
    [[ "$(cat "$sandbox/sysctl/net.core.rmem_max")" == 212992 ]]
}
old_files() {
    cmp "$sandbox/old-config" "$config"
    cmp "$sandbox/old-key" "$sandbox/etc/hysteria/server.key"
    cmp "$sandbox/old-cert" "$sandbox/etc/hysteria/server.crt"
}

cancel_systemd_transaction() {
    fault=cli-term
    run_cli "$1" "$2"
    [[ "$status" -ne 0 && -f "$sandbox/term-sent" ]] || return 1
    old_files
    [[ -f "$sandbox/systemd-active" && -f "$sandbox/systemd-enabled" ]] || return 1
    cmp "$sandbox/old-unit" "$sandbox/etc/systemd/system/hysteria-server.service"
    grep -Eq '^(start|restart|reload) old$' "$sandbox/trace"
    no 'Systemd Hysteria 2 服务已成功运行' "$sandbox/output"
    no '部署完成' "$sandbox/output"
    no '已应用配置更新' "$sandbox/output"
}

docker_fixture() {
    printf 'old compose\n' > "$compose"
    : > "$sandbox/docker-active"
    printf '111122223333\n' > "$sandbox/docker-id"
    cp "$sandbox/old-image" "$sandbox/docker-image"
    rm "$sandbox/systemd-active" "$sandbox/systemd-enabled" "$sandbox/etc/systemd/system/hysteria-server.service"
}

switch_to_systemd() {
    compose_tool=$1 fault=$2
    local backend=docker
    [[ "$compose_tool" == modern ]] || backend=docker-compose
    docker_fixture
    run_cli "$install_input" install
    has "$backend down with compose file" "$sandbox/trace"
    has '-p old-project' "$sandbox/trace"
    if [[ "$fault" == none ]]; then
        [[ "$status" -eq 0 && ! -e "$compose" && ! -e "$sandbox/docker-id" ]] || return 1
        [[ -f "$sandbox/systemd-active" && -f "$sandbox/systemd-enabled" ]]
    else
        [[ "$status" -ne 0 && "$(cat "$compose")" == 'old compose' ]] || return 1
        [[ -f "$sandbox/docker-active" && ! -e "$sandbox/systemd-active" ]] || return 1
        [[ ! -e "$sandbox/systemd-enabled" && ! -e "$sandbox/etc/systemd/system/hysteria-server.service" ]] || return 1
        old_files
        cmp "$sandbox/old-image" "$sandbox/docker-image"
        if [[ "$fault" != service-start ]]; then
            no installer "$sandbox/trace"
            no 'restart new' "$sandbox/trace"
            [[ "$(cat "$sandbox/docker-id")" == 111122223333 ]] || return 1
            if [[ "$fault" == container-remains ]]; then
                has 'docker start old container' "$sandbox/trace"
            fi
        else
            grep -Eq '^(start|restart) new$' "$sandbox/trace"
            grep -Eq 'compose up old:.* -p old-project( |$)' "$sandbox/trace"
        fi
    fi
}

reconfigure_failure() {
    local input=${2:-$install_input}
    fault=$1
    run_cli "$input" install
    [[ "$status" -ne 0 ]] || return 1
    old_files
    [[ -f "$sandbox/systemd-active" && -f "$sandbox/systemd-enabled" ]] || return 1
    cmp "$sandbox/old-unit" "$sandbox/etc/systemd/system/hysteria-server.service"
    no '部署完成' "$sandbox/output"
    case "$fault" in
        certificate) has 'certificate generation failed' "$sandbox/trace" ;;
        config-write) has 'config write failed' "$sandbox/trace" ;;
        service-start)
            if [[ "$input" == "$docker_input" ]]; then
                has 'compose up new' "$sandbox/trace"
                [[ ! -e "$compose" && ! -e "$sandbox/docker-id" ]]
            else
                grep -Eq '^(start|restart) new$' "$sandbox/trace"
            fi
            ;;
    esac
}

firewall_range() {
    firewall=yes fault=$1
    run_cli "$range_input" install
    has '--add-port=20000-30000/udp' "$sandbox/trace"
    grep -Eq '^(start|restart) new$' "$sandbox/trace"
    [[ -f "$sandbox/systemd-active" ]] || return 1
    if [[ "$fault" == none ]]; then
        [[ "$status" -eq 0 ]] || return 1
        has 'Firewalld 防火墙已放行' "$sandbox/output"
    else
        [[ "$status" -ne 0 ]] || return 1
        has 'hysteria2://test-password@192.0.2.1:20000' "$sandbox/output"
        no 'Firewalld 防火墙已放行' "$sandbox/output"
    fi
    no 'firewall-cmd --reload' "$sandbox/trace"
}

firewalld_owned_rules() {
    firewall=yes
    : > "$sandbox/firewall-public-permanent-20000-30000"
    : > "$sandbox/firewall-public-runtime-55555"
    run_cli "$range_input" install
    [[ "$status" -eq 0 && -f "$sandbox/firewall-public-runtime-20000-30000" ]]
    run_cli "$range_input" install
    [[ "$status" -eq 0 ]]
    run_cli "$install_input" install
    [[ "$status" -eq 0 && -f "$sandbox/firewall-public-permanent-24443" &&
        -f "$sandbox/firewall-public-runtime-24443" ]]
    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$config" && ! -e "$sandbox/firewall-public-permanent-24443" &&
        ! -e "$sandbox/firewall-public-runtime-24443" ]]
    [[ ! -e "$sandbox/firewall-public-runtime-20000-30000" ]] || return 1
    [[ -f "$sandbox/firewall-public-permanent-20000-30000" ]]
    [[ -f "$sandbox/firewall-public-runtime-55555" ]]
}

ufw_owned_rules() {
    printf '%s\n' '24442/udp ALLOW IN Anywhere # administrator' > "$sandbox/ufw-rules"
    run_cli "$range_input" install
    [[ "$status" -eq 0 ]]
    has '20000:30000/udp ALLOW IN Anywhere # hy2-' "$sandbox/ufw-rules"
    printf '15 4 * * * root /usr/local/bin/admin-task\n' > "$sandbox/etc/cron.d/hysteria-maintenance"
    : > "$sandbox/etc/cron.d/.hysteria-maintenance-disabled"
    sed 's/(v6) # hy2-.*/(v6) # changed by administrator/' "$sandbox/ufw-rules" > "$sandbox/ufw-edited"
    mv "$sandbox/ufw-edited" "$sandbox/ufw-rules"
    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 ]]
    no '# hy2-' "$sandbox/ufw-rules"
    has '/usr/local/bin/admin-task' "$sandbox/etc/cron.d/hysteria-maintenance"
    [[ -f "$sandbox/etc/cron.d/.hysteria-maintenance-disabled" ]]
    has '24442/udp ALLOW IN Anywhere # administrator' "$sandbox/ufw-rules"
    has '20000:30000/udp (v6) ALLOW IN Anywhere (v6) # changed by administrator' "$sandbox/ufw-rules"
}

uninstall_retry() {
    fault=$1
    if [[ "$fault" == docker-* ]]; then
        docker_fixture
        rm "$compose"
    fi
    printf '99-hysteria.conf from earlier deployment\n' > "$sandbox/etc/sysctl.d/99-hysteria.conf"
    printf '0 3 * * 0 root %s/usr/local/bin/hy2 update\n' "$sandbox" > "$sandbox/etc/cron.d/hysteria-maintenance"
    run_cli $'y\n' uninstall
    [[ "$status" -ne 0 ]] || return 1
    old_files
    no '已卸载脚本管理的 Hysteria 2 部署' "$sandbox/output"
    fault=none
    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$config" && ! -e "$sandbox/docker-id" &&
        ! -e "$sandbox/systemd-active" && ! -e "$sandbox/systemd-enabled" &&
        ! -e "$sandbox/etc/cron.d/hysteria-maintenance" ]]
    has '99-hysteria.conf from earlier deployment' "$sandbox/etc/sysctl.d/99-hysteria.conf"
}

uninstall_rejects_foreign_instance() {
    fault=$1
    if [[ "$fault" == foreign-container-* ]]; then
        docker_fixture
    elif [[ "$fault" == foreign-unit-file ]]; then
        printf '[Service]\nExecStart=%s/usr/local/bin/hysteria server -c %s/foreign/config.yaml\n' \
            "$sandbox" "$sandbox" > "$sandbox/etc/systemd/system/hysteria-server.service"
    fi
    run_cli $'y\n' uninstall
    [[ "$status" -ne 0 ]]
    old_files
    if [[ "$fault" == foreign-container-* ]]; then
        [[ -f "$sandbox/docker-id" && -f "$sandbox/docker-active" && -f "$compose" ]]
    else
        [[ -f "$sandbox/systemd-active" && -f "$sandbox/systemd-enabled" &&
            -f "$sandbox/etc/systemd/system/hysteria-server.service" ]]
    fi
}


uninstall_preserves_extra_files() {
    local directory=${config%/*}
    mkdir -p "$directory/acme" "$directory/other-instance"
    printf 'administrator backup\n' > "$directory/config.yaml.bak"
    printf 'ACME cache\n' > "$directory/acme/account.json"
    printf 'another instance\n' > "$directory/other-instance/config.yaml"
    printf 'manually saved state\n' > "$sandbox/elsewhere"
    ln -s "$sandbox/elsewhere" "$directory/local-link"

    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$config" && ! -e "$directory/server.crt" && ! -e "$directory/server.key" ]] || return 1
    has 'administrator backup' "$directory/config.yaml.bak"
    has 'ACME cache' "$directory/acme/account.json"
    has 'another instance' "$directory/other-instance/config.yaml"
    [[ -L "$directory/local-link" ]] || return 1
    has 'manually saved state' "$sandbox/elsewhere"
}

uninstall_docker_preserves_host_commands() {
    docker_fixture
    local bin_dir="$sandbox/usr/local/bin"
    printf 'externally installed Hysteria binary\n' > "$bin_dir/hysteria"
    printf '#!/bin/bash\nprintf "other hy2 command\\n"\n' > "$bin_dir/hy2"

    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$config" && ! -e "$compose" && ! -e "$sandbox/docker-id" ]] || return 1
    has 'externally installed Hysteria binary' "$bin_dir/hysteria"
    has 'other hy2 command' "$bin_dir/hy2"
}

uninstall_native_commands() {
    local mode=$1 bin_dir="$sandbox/usr/local/bin" unit_dir="$sandbox/etc/systemd/system"
    local unit="$sandbox/etc/systemd/system/hysteria-server.service"
    printf 'native Hysteria binary\n' > "$bin_dir/hysteria"
    chmod +x "$bin_dir/hysteria"
    : > "$unit_dir/hysteria-server@.service"
    if [[ "$mode" == shared ]]; then
        printf 'another Hysteria instance\n' > "$unit_dir/hysteria-server@second.service"
        cp "$sandbox/install.sh" "$sandbox/management-script"
        ln -sf "$sandbox/management-script" "$bin_dir/hy2"
    else
        cp "$sandbox/install.sh" "$bin_dir/hy2"
    fi

    fault=service-disable
    run_cli $'y\n' uninstall
    [[ "$status" -ne 0 && -f "$config" && -f "$unit" && -f "$bin_dir/hysteria" && -f "$bin_dir/hy2" ]] || return 1
    fault=none
    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$config" && ! -e "$unit" && ! -e "$bin_dir/hy2" &&
        ! -L "$bin_dir/hy2" && -f "$unit_dir/hysteria-server@.service" ]] || return 1
    if [[ "$mode" == shared ]]; then
        has 'native Hysteria binary' "$bin_dir/hysteria"
        has 'another Hysteria instance' "$unit_dir/hysteria-server@second.service"
        cmp "$sandbox/install.sh" "$sandbox/management-script"
    else
        [[ ! -e "$bin_dir/hysteria" && ! -d "${config%/*}" ]]
    fi
}

uninstall_preserves_link_targets() {
    local directory=${config%/*} bin_dir="$sandbox/usr/local/bin"
    mv "$config" "$sandbox/external-config"
    ln -s "$sandbox/external-config" "$config"
    rm "$directory/server.crt"
    mkdir "$directory/server.crt"
    printf 'admin file\n' > "$directory/server.crt/kept"
    ln -s "$sandbox/external-config" "$bin_dir/hysteria"
    ln -sf "$sandbox/external-config" "$bin_dir/hy2"

    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && -L "$config" && -L "$bin_dir/hysteria" && -L "$bin_dir/hy2" ]] || return 1
    cmp "$sandbox/old-config" "$sandbox/external-config"
    has 'admin file' "$directory/server.crt/kept"
}

uninstall_linked_deployment_directory() {
    local directory=${config%/*}
    if [[ "$1" == state ]]; then
        directory+=/.hy2
        mkdir -p "$sandbox/external-directory/host"
    else
        mv "$directory" "$sandbox/external-directory"
    fi
    ln -s "$sandbox/external-directory" "$directory"

    run_cli $'y\n' uninstall
    [[ "$status" -ne 0 && -L "$directory" && -f "$sandbox/systemd-active" ]] || return 1
    old_files
}

uninstall_preserves_untracked_state() {
    local state_dir="${config%/*}/.hy2" releases="${config%/*}/.hy2/releases"
    mkdir -p "$releases/.release.Abc123" "$releases/.release.Def456" "$state_dir/host"
    printf '.release.Abc123\n' > "$releases/systemd.previous"
    printf 'previous Hysteria binary\n' > "$releases/.release.Abc123/binary"
    printf 'administrator note\n' > "$releases/.release.Abc123/notes"
    printf 'unreferenced checkpoint\n' > "$releases/.release.Def456/binary"
    printf 'administrator host note\n' > "$state_dir/host/notes"
    ln -s "$sandbox" "$releases/.release.Ghi789"
    printf '.release.Ghi789\n' > "$releases/docker.previous"

    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$releases/systemd.previous" && ! -e "$releases/.release.Abc123/binary" ]] || return 1
    has 'administrator note' "$releases/.release.Abc123/notes"
    has 'unreferenced checkpoint' "$releases/.release.Def456/binary"
    has 'administrator host note' "$state_dir/host/notes"
    [[ -L "$releases/.release.Ghi789" && -f "$releases/docker.previous" ]] || return 1
    cmp "$sandbox/old-config" "$releases/.release.Ghi789/old-config"
}

tune_missing_targets() {
    sed '/^  initConnReceiveWindow:/d' "$sandbox/old-config" > "$config"
    cp "$config" "$sandbox/old-config"
    run_cli '' tune
    [[ "$status" -ne 0 ]] || return 1
    has '[ERROR]' "$sandbox/output"
    has '缺少配置字段 quic.initConnReceiveWindow' "$sandbox/output"
    no '已应用配置更新' "$sandbox/output"
    no 'reload' "$sandbox/trace"
    no 'restart' "$sandbox/trace"
    cmp "$sandbox/old-config" "$config"
}

tune_failed_restart() {
    local mode=$1
    fault=service-start
    if [[ "$mode" == docker ]]; then docker_fixture; fi
    run_cli '' tune
    [[ "$status" -ne 0 ]] || return 1
    old_files
    no '已应用配置更新' "$sandbox/output"
    if [[ "$mode" == docker ]]; then
        [[ -f "$sandbox/docker-active" && ! -e "$sandbox/systemd-active" ]] || return 1
        grep -Eq 'compose restart new:.* -p old-project( |$)' "$sandbox/trace"
        grep -Eq 'compose restart old:.* -p old-project( |$)' "$sandbox/trace"
        cmp "$sandbox/old-image" "$sandbox/docker-image"
        [[ "$(cat "$compose")" == 'old compose' ]]
    else
        [[ -f "$sandbox/systemd-active" ]] || return 1
        has 'restart new' "$sandbox/trace"
        has 'restart old' "$sandbox/trace"
    fi
}

tune_success() {
    run_cli '' tune
    [[ "$status" -eq 0 ]] || return 1
    has 'reload new' "$sandbox/trace"
    has '下行带宽（实测，Cloudflare）' "$sandbox/output"
    has '上行带宽（估算）' "$sandbox/output"
    sed -e 's/up: 10 mbps/up: 34 mbps/' -e 's/down: 20 mbps/down: 85 mbps/' \
        -e 's/initStreamReceiveWindow: 123/initStreamReceiveWindow: 2097152/' \
        -e 's/maxStreamReceiveWindow: 234/maxStreamReceiveWindow: 8388608/' \
        -e 's/initConnReceiveWindow: 345/initConnReceiveWindow: 4194304/' \
        -e 's/maxConnReceiveWindow: 456/maxConnReceiveWindow: 16777216/' \
        "$sandbox/old-config" > "$sandbox/tuned-config"
    cmp "$sandbox/tuned-config" "$config"
}

acme_sni() {
    cat >> "$config" <<'YAML'
acme:
  domains:
    - node-a.example
YAML
    run_cli '' info
    [[ "$status" -eq 0 ]] || return 1
    has '&peer=node-a.example&sni=node-a.example&' "$sandbox/output"
    has 'sni: "node-a.example"' "$sandbox/output"
}

menu_eof() {
    HY2_TEST_CLI_TIMEOUT=5 run_cli "$1"
    [[ "$status" -eq 0 && "$(grep -cx menu "$sandbox/trace")" -eq 1 ]] || return 1
    no '无效选项' "$sandbox/output"
    if [[ -n "$1" ]]; then
        has '当前节点配置信息' "$sandbox/output"
    fi
}

no_staging_dirs() {
    local stage
    for stage in "$sandbox/etc/hysteria"/.deploy.* "$sandbox/etc/hysteria"/.tune.* "$sandbox/etc/hysteria"/.restore.*; do
        if [[ -e "$stage" || -L "$stage" ]]; then
            printf '残留暂存路径 %s\n' "$stage" >&2
            return 1
        fi
    done
}

kernel_fixture() {
    mkdir -p "$sandbox/proc/123"
    printf '#!/bin/bash\nprintf "Version: v2.6.0\\n"\n' > "$sandbox/usr/local/bin/hysteria"
    chmod +x "$sandbox/usr/local/bin/hysteria"
    cp "$sandbox/usr/local/bin/hysteria" "$sandbox/proc/123/exe"
}

systemd_kernel_upgrade() {
    kernel_fixture
    run_cli '' update
    [[ "$status" -eq 0 && -f "$sandbox/systemd-active" ]] || return 1
    [[ "$("$sandbox/usr/local/bin/hysteria" version)" == 'Version: v2.7.0' ]] || return 1
    cmp "$sandbox/usr/local/bin/hysteria" "$sandbox/proc/123/exe"
    old_files
}

systemd_stopped_rollback() {
    kernel_fixture
    rm "$sandbox/systemd-active" "$sandbox/usr/local/bin/hy2"
    run_cli '' update
    [[ "$status" -eq 0 && ! -e "$sandbox/systemd-active" ]] || return 1
    run_cli '' update
    [[ "$status" -eq 0 && ! -e "$sandbox/systemd-active" ]] || return 1
    run_cli '' version
    [[ "$status" -eq 0 && ! -e "$sandbox/usr/local/bin/hy2" ]] || return 1
    has '管理脚本版本: v2.5' "$sandbox/output"
    has '内核版本: v2.7.0' "$sandbox/output"
    run_cli '' rollback
    [[ "$status" -eq 0 && ! -e "$sandbox/systemd-active" ]] || return 1
    [[ "$("$sandbox/usr/local/bin/hysteria" version)" == 'Version: v2.6.0' ]] || return 1
    old_files
}

systemd_retired_checkpoint_keeps_admin_notes() {
    local store="${config%/*}/.hy2/releases" stage
    kernel_fixture
    run_cli '' update
    [[ "$status" -eq 0 ]]
    stage="$store/$(cat "$store/systemd.previous")"
    printf 'administrator note\n' > "$stage/notes.txt"
    printf 'v2.8.0\n' > "$sandbox/release-version"
    run_cli '' update
    [[ "$status" -eq 0 && ! -e "$stage/binary" ]]
    has 'administrator note' "$stage/notes.txt"
    [[ "$("$sandbox/usr/local/bin/hysteria" version)" == 'Version: v2.8.0' ]]
    run_cli '' rollback
    [[ "$status" -eq 0 && "$("$sandbox/usr/local/bin/hysteria" version)" == 'Version: v2.7.0' ]]
}

systemd_failed_same_version_rollback_restores_bytes() {
    local store="${config%/*}/.hy2/releases" stage binary="$sandbox/usr/local/bin/hysteria"
    kernel_fixture
    run_cli '' update
    [[ "$status" -eq 0 ]]
    cp "$binary" "$sandbox/current-binary"
    stage="$store/$(cat "$store/systemd.previous")"
    cp "$binary" "$stage/binary"
    printf '# old build with same version\n' >> "$stage/binary"
    fault=kernel-same-version
    run_cli '' rollback
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
    cmp "$binary" "$sandbox/current-binary"
    cmp "$binary" "$sandbox/proc/123/exe"
}

systemd_kernel_failure() {
    kernel_fixture
    fault=$1
    run_cli '' update
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]] || return 1
    [[ "$("$sandbox/usr/local/bin/hysteria" version)" == 'Version: v2.6.0' ]] || return 1
    cmp "$sandbox/usr/local/bin/hysteria" "$sandbox/proc/123/exe"
    if [[ "$fault" == kernel-term ]]; then
        [[ "$status" -eq 143 && -f "$sandbox/term-sent" ]] || return 1
    fi
    no '内核版本已从' "$sandbox/output"
    old_files
    run_cli '' rollback
    [[ "$status" -ne 0 ]] || return 1
    has '没有可回退' "$sandbox/output"
}

docker_kernel_fixture() {
    docker_fixture
    printf 'services:\n  hysteria:\n    image: %s\n' "$1" > "$compose"
    cp "$compose" "$sandbox/old-compose"
    printf 'sha256:%064d\n' 1 > "$sandbox/new-image"
}

docker_stopped_rollback() {
    compose_tool=$1
    docker_kernel_fixture apernet/hysteria:latest
    rm "$sandbox/docker-active"
    run_cli '' update
    [[ "$status" -eq 0 && ! -e "$sandbox/docker-active" ]] || return 1
    cmp "$sandbox/new-image" "$sandbox/docker-image"
    has 'image: tobyxdd/hysteria:v2' "$compose"
    has 'docker pull tobyxdd/hysteria:v2' "$sandbox/trace"
    has '-p old-project' "$sandbox/trace"
    : > "$sandbox/image-pruned"
    run_cli '' rollback
    [[ "$status" -eq 0 && ! -e "$sandbox/docker-active" && ! -e "$sandbox/image-pruned" ]] || return 1
    cmp "$sandbox/old-image" "$sandbox/docker-image"
    old_files
}

docker_kernel_failure() {
    docker_kernel_fixture apernet/hysteria:latest
    fault=$1
    run_cli '' update
    [[ "$status" -ne 0 && -f "$sandbox/docker-active" ]] || return 1
    cmp "$sandbox/old-image" "$sandbox/docker-image"
    cmp "$sandbox/old-compose" "$compose"
    no '内核版本已从' "$sandbox/output"
    old_files
}

docker_custom_image() {
    docker_kernel_fixture registry.example.test/team/hysteria:stable
    run_cli '' update
    [[ "$status" -eq 0 && -f "$sandbox/docker-active" ]] || return 1
    cmp "$sandbox/new-image" "$sandbox/docker-image"
    cmp "$sandbox/old-compose" "$compose"
    has 'docker pull registry.example.test/team/hysteria:stable' "$sandbox/trace"
}

reject_invalid_script_update() {
    cp "$sandbox/install.sh" "$sandbox/old-script"
    printf 'old installed shortcut\n' > "$sandbox/usr/local/bin/hy2"
    cp "$sandbox/usr/local/bin/hy2" "$sandbox/old-shortcut"
    run_cli '' self-update
    [[ "$status" -ne 0 ]] || return 1
    cmp "$sandbox/old-script" "$sandbox/install.sh"
    cmp "$sandbox/old-shortcut" "$sandbox/usr/local/bin/hy2"
}

update_linked_script() {
    rm "$sandbox/usr/local/bin/hy2"
    ln -s "$sandbox/install.sh" "$sandbox/usr/local/bin/hy2"
    fault=script-good
    run_cli '' self-update
    [[ "$status" -eq 0 && -L "$sandbox/usr/local/bin/hy2" ]] || return 1
    [[ "$("$sandbox/usr/local/bin/hy2" version)" == 'fixture-script-version' ]] || return 1
    has '已成功升级' "$sandbox/output"
}

case_number=0
failures=0
test_case() {
    local name=$1 outcome
    shift
    case_number=$((case_number + 1))
    ( set -e; fixture; "$@"; no_staging_dirs )
    outcome=$?
    if [[ "$outcome" -eq 0 ]]; then
        printf '通过 %s\n' "$name"
    else
        failures=$((failures + 1))
        printf '失败 %s\n' "$name" >&2
        local case_dir="$workdir/$case_number"
        if [[ -e "$case_dir/timed-out" ]]; then
            printf '脚本在 %s 秒内未退出\n' "$(<"$case_dir/timed-out")" >&2
        fi
        tail -n 12 "$case_dir/output" >&2
        tail -n 12 "$case_dir/trace" >&2
    fi
}

install_input=$'1\n1\nn\n1\n24443\ntest-password\n\nn\n'

install_keeps_deployment_lock_until_node_output() {
    fault=overlapping-install
    printf '%s' "${install_input/test-password/second-password}" > "$sandbox/second-input"
    run_cli "$install_input" install
    [[ "$status" -eq 0 && "$(cat "$sandbox/second-status")" -ne 0 ]]
    has '无法获取部署锁' "$sandbox/second-output"
    has 'hysteria2://test-password@' "$sandbox/output"
    has 'test-password' "$config"
    no 'second-password' "$config"
}

install_rejects_unusable_shortcut() {
    rm "$config"
    chmod -x "$sandbox/usr/local/bin/hy2"
    run_cli "$install_input" install
    [[ "$status" -ne 0 && ! -e "$config" && ! -e "$sandbox/etc/cron.d/hysteria-maintenance" ]]
    has '无法注册可执行的 hy2 快捷命令' "$sandbox/output"
    no 'restart' "$sandbox/trace"
}

test_case '部署锁持有至节点输出，拦截同端口并发重装' install_keeps_deployment_lock_until_node_output
test_case '安装在服务和首次 Cron 写入前拒绝不可用的快捷命令' install_rejects_unusable_shortcut
docker_input=$'2\n1\nn\n1\n24443\ntest-password\n\nn\n'
range_input=$'1\n1\nn\n2\n20000-30000\ntest-password\n\nn\n'
test_case 'Docker 切换 Systemd 时先停止容器' switch_to_systemd modern none
test_case 'Docker Compose 停止失败时保留部署' switch_to_systemd legacy compose-down
test_case 'Docker Compose 停止后容器仍存在时中止切换' switch_to_systemd modern container-remains
test_case '证书生成失败时保留旧部署' reconfigure_failure certificate
test_case '配置写入失败时保留旧部署' reconfigure_failure config-write
test_case '重新配置后启动失败时恢复旧部署' reconfigure_failure service-start
test_case '安装时收到 SIGTERM 后恢复旧部署' cancel_systemd_transaction "$install_input" install
test_case '切换至 Systemd 启动失败时恢复 Docker' switch_to_systemd modern service-start
test_case '切换至 Docker 启动失败时恢复 Systemd' reconfigure_failure service-start "$docker_input"
test_case 'Firewalld 使用连字符登记 UDP 端口范围' firewall_range none
test_case 'Firewalld 登记失败时不报告放行成功' firewall_range firewall-add
test_case 'Firewalld 运行时规则写入失败时不报告放行成功' firewall_range firewall-runtime
test_case '调优处理缺失的带宽和 QUIC 配置' tune_missing_targets
test_case '调优后 Systemd 重启失败时还原配置和服务' tune_failed_restart systemd
test_case '调优后 Docker 重启失败时还原配置和容器' tune_failed_restart docker
test_case '调优时收到 SIGTERM 后恢复旧配置和服务' cancel_systemd_transaction '' tune
test_case '调优成功时仅更新带宽和 QUIC 目标字段' tune_success
test_case 'ACME SNI 保留域名连字符' acme_sni
test_case '主菜单读到 EOF 时退出' menu_eof ''
test_case '菜单操作完成后读到 EOF 时退出' menu_eof $'8\n'
test_case '内核调优按项选择并保留管理员后续改动' kernel_opt_in
test_case '内核写入失败时回退已改参数，可重试并通过卸载恢复' kernel_apply_retry kernel-write
test_case '内核调优收到 SIGTERM 时回退已改参数，可重试' kernel_apply_retry kernel-term
test_case '主机状态上级目录可由其他用户写入时拒绝内核调优' kernel_rejects_untrusted_state_directory parent
test_case '主机状态目录可由其他用户写入时拒绝内核调优' kernel_rejects_untrusted_state_directory host
test_case '旧版内核记录在写入后中断时可恢复 pending 对应原值' kernel_restores_interrupted_pending_value
test_case '重新安装后只卸载脚本新增的 Firewalld 规则' firewalld_owned_rules
test_case '仅卸载 UFW 中仍匹配脚本注释的规则' ufw_owned_rules
test_case '卸载保留同名同标签但配置挂载不同的 Docker 容器' uninstall_rejects_foreign_instance foreign-container-mount
test_case '卸载保留 Compose 配置路径不同的同名 Docker 容器' uninstall_rejects_foreign_instance foreign-container-compose
test_case '卸载保留声明使用其他配置文件的同名 Systemd 单元' uninstall_rejects_foreign_instance foreign-unit-file
test_case '卸载保留有效 ExecStart 使用其他配置文件的同名 Systemd 单元' uninstall_rejects_foreign_instance foreign-unit-override
test_case 'Systemd 停机失败时保留配置和证书，可重试卸载' uninstall_retry service-stop
test_case 'Systemd 未实际停机时保留配置和证书' uninstall_retry service-remains
test_case 'Systemd 禁用自启失败时保留配置和证书' uninstall_retry service-disable
test_case 'Docker Compose 清单缺失时检查实际容器并处理停机失败' uninstall_retry docker-stop
test_case '卸载服务文件后保留管理员备份、ACME 缓存和其他实例' uninstall_preserves_extra_files
test_case 'Docker 卸载保留外部 Hysteria 二进制和同名快捷命令' uninstall_docker_preserves_host_commands
test_case '旧版原生卸载可重试并清理服务关联内核和管理快捷命令' uninstall_native_commands standalone
test_case '卸载保留其他原生实例共用的内核和快捷命令的链接目标' uninstall_native_commands shared
test_case '卸载保留服务文件路径上的外部链接和管理员目录' uninstall_preserves_link_targets
test_case '配置目录为符号链接时卸载保留配置和运行状态' uninstall_linked_deployment_directory config
test_case '主机状态目录的上级为符号链接时卸载保留配置和运行状态' uninstall_linked_deployment_directory state
test_case '卸载清理受管回退检查点并保留未知状态与外部链接' uninstall_preserves_untracked_state
test_case 'Systemd 内核升级后核对运行中的二进制且保留配置' systemd_kernel_upgrade
test_case 'Systemd 停止状态下重复更新并回退' systemd_stopped_rollback
test_case '连续内核升级后淘汰旧检查点的受管文件并保留管理员备注' systemd_retired_checkpoint_keeps_admin_notes
test_case '相同版本的 Systemd 内核回退失败时恢复原二进制内容' systemd_failed_same_version_rollback_restores_bytes
test_case 'Systemd 下载失败保留旧内核' systemd_kernel_failure kernel-download
test_case 'Systemd 启动失败后恢复旧内核和运行状态' systemd_kernel_failure kernel-start
test_case 'Systemd 升级时收到 SIGTERM 后恢复旧内核' systemd_kernel_failure kernel-term
test_case 'Compose v2 迁移旧镜像引用后可离线回退到旧镜像' docker_stopped_rollback modern
test_case 'Compose v1 迁移和回退保持停止状态' docker_stopped_rollback legacy
test_case 'Docker 镜像拉取失败后保留旧部署' docker_kernel_failure docker-pull
test_case 'Docker 容器版本校验失败后恢复旧镜像和配置' docker_kernel_failure docker-verify
test_case 'Docker 候选容器暂停时升级回滚旧镜像和配置' docker_kernel_failure docker-candidate-paused
test_case 'Docker 更新使用用户配置的镜像' docker_custom_image
test_case '无效管理脚本下载保留原文件和快捷命令' reject_invalid_script_update
test_case '管理脚本原子更新保留 hy2 符号链接' update_linked_script

tune_speedtest_failure() {
    fault=speedtest-failed
    run_cli '' tune
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
    has '测速失败' "$sandbox/output"
    no '已应用配置更新' "$sandbox/output"
    no 'reload' "$sandbox/trace"
    no 'restart' "$sandbox/trace"
    old_files
}

test_case '测速命令失败时保留原调优配置和服务状态' tune_speedtest_failure

tune_low_speed() {
    fault=speedtest-low
    run_cli '' tune
    [[ "$status" -eq 0 ]]
    has '下行带宽（实测，speedtest-cli）: 6.25 Mbps' "$sandbox/output"
    has '上行带宽（实测）: 0.8 Mbps' "$sandbox/output"
    has 'up: 680 kbps' "$config"
    has 'down: 5 mbps' "$config"
}

auto_speed_input=$'1\n1\nn\n1\n24443\ntest-password\n\ny\n'

install_default_speed() {
    fault=speedtest-failed
    rm "$config"
    run_cli "$auto_speed_input" install
    [[ "$status" -eq 0 ]]
    has '测速失败，使用默认带宽' "$sandbox/output"
    has 'up: 200 mbps' "$config"
    has 'down: 500 mbps' "$config"
}

reconfigure_speedtest_failure() {
    fault=$1
    if [[ "$fault" == speedtest-racing-install ]]; then rm "$config"; fi
    run_cli "$auto_speed_input" install
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
    has '测速失败' "$sandbox/output"
    has '保留现有配置' "$sandbox/output"
    no 'restart' "$sandbox/trace"
    old_files
}

test_case '低速实测保留真实量级和上下行来源' tune_low_speed
test_case '首次安装测速失败时明确使用默认带宽' install_default_speed
test_case '重新配置时测速失败保留原带宽、证书及运行状态' reconfigure_speedtest_failure speedtest-failed
test_case '测速期间已有其他安装完成时保留其配置' reconfigure_speedtest_failure speedtest-racing-install

install_required_dependencies_failure() {
    fault=dependencies-failed
    run_cli "$install_input" install
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
    has '基础依赖安装失败' "$sandbox/output"
    no '部署模式' "$sandbox/output"
    no 'restart' "$sandbox/trace"
    old_files
}

test_case '必需依赖安装失败时中止配置并保留现有服务' install_required_dependencies_failure

install_required_tool_missing() {
    local cli_path="$sandbox/bin"
    cp -R "$bin" "$cli_path"
    rm "$cli_path/cmp"
    run_cli "$install_input" install
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
    has '缺少基础依赖 cmp' "$sandbox/output"
    no '部署模式' "$sandbox/output"
    no 'restart' "$sandbox/trace"
    old_files
}

test_case '包管理器返回成功但必需命令仍缺失时中止配置' install_required_tool_missing

install_optional_speedtest_unavailable() {
    local cli_path="$sandbox/bin"
    cp -R "$bin" "$cli_path"
    rm "$cli_path/speedtest-cli"
    fault=speedtest-package-unavailable
    run_cli "$auto_speed_input" install
    [[ "$status" -eq 0 && -f "$sandbox/systemd-active" ]]
    has '未能安装可选的 speedtest-cli' "$sandbox/output"
    has '下行带宽（实测，Cloudflare）' "$sandbox/output"
    has '上行带宽（估算）' "$sandbox/output"
    has 'down: 85 mbps' "$config"
}

test_case '软件仓库缺少可选测速包时仍可安装并使用备用测速' install_optional_speedtest_unavailable

service_action_checks_result() {
    local mode=$1 action=$2 label=$3
    local active="$sandbox/systemd-active"
    if [[ "$mode" == docker ]]; then
        docker_fixture
        active="$sandbox/docker-active"
    fi

    fault=manual-service-command
    run_cli '' "$action"
    [[ "$status" -ne 0 && -f "$active" ]]
    has "${label}命令失败" "$sandbox/output"
    no '[SUCCESS]' "$sandbox/output"

    fault=manual-service-state
    run_cli '' "$action"
    [[ "$status" -ne 0 ]]
    has "无法确认 Hysteria 2 服务已${label}" "$sandbox/output"
    no '[SUCCESS]' "$sandbox/output"

    fault=none
    run_cli '' "$action"
    [[ "$status" -eq 0 ]]
    has "已确认 Hysteria 2 服务${label}" "$sandbox/output"
    if [[ "$action" == restart ]]; then [[ -f "$active" ]]; else [[ ! -f "$active" ]]; fi
}

test_case '公开命令重启 Systemd 时检查执行结果和运行状态' service_action_checks_result systemd restart 重启
test_case '公开命令停止 Systemd 时检查执行结果和运行状态' service_action_checks_result systemd stop 停止
test_case '公开命令重启 Compose 时检查执行结果和运行状态' service_action_checks_result docker restart 重启
test_case '公开命令停止 Compose 时检查执行结果和运行状态' service_action_checks_result docker stop 停止

log_alias_result() {
    local mode=$1 alias=$2
    if [[ "$mode" == Docker ]]; then docker_fixture; fi
    run_cli '' "$alias"
    [[ "$status" -eq 0 ]]
    has "fixture $mode logs" "$sandbox/output"
    fault=logs-unavailable
    run_cli '' "$alias"
    [[ "$status" -ne 0 ]]
}

test_case 'status 跟踪 Systemd 日志并报告日志命令失败' log_alias_result Systemd status
test_case 'log 跟踪 Docker 日志并报告日志命令失败' log_alias_result Docker log

version_without_kernel() {
    rm "$sandbox/etc/systemd/system/hysteria-server.service"
    fault=no-host-kernel
    run_cli '' version
    [[ "$status" -ne 0 ]]
    grep -Eq '^管理脚本版本: v[0-9]+\.[0-9]+' "$sandbox/output"
    has '内核版本: 无法确认' "$sandbox/output"
}

test_case '未安装 Hysteria 时 version 仍明确输出管理脚本版本' version_without_kernel

docker_version_snapshot() {
    local expected_status=$1 inspect='docker inspect {{.State.Status}} {{.Image}}'
    docker_fixture
    if [[ "$expected_status" == 已停止 ]]; then rm "$sandbox/docker-active"; fi
    run_cli ''
    [[ "$status" -eq 0 ]]
    has "$expected_status (Docker 容器)" "$sandbox/output"
    grep -Eq '^  内核版本 \(Version\) : .*v2\.6\.0' "$sandbox/output"
    [[ "$(grep '^docker inspect ' "$sandbox/trace")" == "$inspect" ]]

    : > "$sandbox/trace"
    run_cli '' version
    [[ "$status" -eq 0 ]]
    has '内核版本: v2.6.0' "$sandbox/output"
    [[ "$(grep '^docker inspect ' "$sandbox/trace")" == "$inspect" ]]
}

unknown_cli_uses_numeric_menu() {
    rm "$sandbox/usr/local/bin/hy2"
    run_cli $'version\n' unknown-command
    [[ "$status" -eq 0 ]]
    has 'Hysteria 2 自动化管理面板' "$sandbox/output"
    has '无效选项' "$sandbox/output"
    no '管理脚本版本:' "$sandbox/output"
    [[ ! -e "$sandbox/usr/local/bin/hy2" && ! -L "$sandbox/usr/local/bin/hy2" ]]
}

test_case 'Docker 运行时菜单和 version 各查询一次容器并显示内核版本' docker_version_snapshot 运行中
test_case 'Docker 停止时菜单和 version 各查询一次容器并显示内核版本' docker_version_snapshot 已停止
test_case '未知命令进入菜单，菜单拒绝 version 文本选项' unknown_cli_uses_numeric_menu

client_output() {
    local mode=$1 tls_input expected_host expected_yaml_host expected_cert
    case "$mode" in
        acme)
            tls_input=$'2\nnode-a.example\n\n'
            expected_host=node-a.example:20000
            expected_yaml_host=node-a.example
            expected_cert=0
            ;;
        ipv6)
            fault=ipv6-only
            tls_input=$'1\n'
            expected_host='[2001:db8::1]:20000'
            expected_yaml_host=2001:db8::1
            expected_cert=1
            ;;
    esac
    run_cli $'1\n'"$tls_input"$'y\nob fs&\\\'"\n2\n20000-30000\np@ ss:#\\\'"\n\nn\n' install
    [[ "$status" -eq 0 ]]
    grep 'hysteria2://' "$sandbox/output" > "$sandbox/install-link"
    sed -n '/^proxies:/,/^[^ ]/{ /^proxies:/p; /^ /p; }' "$sandbox/output" > "$sandbox/install-client"
    run_cli '' info
    [[ "$status" -eq 0 ]]
    grep 'hysteria2://' "$sandbox/output" > "$sandbox/info-link"
    sed -n '/^proxies:/,/^[^ ]/{ /^proxies:/p; /^ /p; }' "$sandbox/output" > "$sandbox/info-client"
    cmp "$sandbox/install-link" "$sandbox/info-link"
    cmp "$sandbox/install-client" "$sandbox/info-client"
    has "hysteria2://p%40%20ss%3A%23%5C%27%22@${expected_host}?insecure=${expected_cert}&" "$sandbox/info-link"
    has '&obfs=salamander&obfs-password=ob%20fs%26%5C%27%22&mport=20000-30000#' "$sandbox/info-link"
    has '#%F0%9F%87%A8%F0%9F%87%B3%20Hysteria%202' "$sandbox/info-link"
    has "server: \"$expected_yaml_host\"" "$sandbox/info-client"
    has 'ports: "20000-30000"' "$sandbox/info-client"
    has $'password: "p@ ss:#\\\\\'\\\""' "$sandbox/info-client"
    has $'obfs-password: "ob fs&\\\\\'\\\""' "$sandbox/info-client"
    if [[ "$mode" == acme ]]; then
        has 'skip-cert-verify: false' "$sandbox/info-client"
    else
        has 'skip-cert-verify: true' "$sandbox/info-client"
    fi
}

test_case '安装和 info 对 ACME 使用域名与同一份客户端配置' client_output acme
test_case '安装和 info 的 IPv6 链接括住地址并编码特殊字符' client_output ipv6

cron_reinstall() {
    local schedule="$sandbox/etc/cron.d/hysteria-maintenance"
    run_cli "$install_input" install
    [[ "$status" -eq 0 && ! -e "$schedule" ]]

    rm "$config"
    run_cli "$install_input" install
    [[ "$status" -eq 0 ]]
    has "0 3 * * 0 root $sandbox/usr/local/bin/hy2 update" "$schedule"
    no 'journalctl' "$schedule"
    no '&>' "$schedule"
    run_cli $'2\n' cron
    [[ "$status" -eq 0 && ! -e "$schedule" ]]

    rm "$config"
    run_cli "$install_input" install
    [[ "$status" -eq 0 && ! -e "$schedule" ]]
    run_cli $'1\n' cron
    [[ "$status" -eq 0 ]]
    has "0 3 * * 0 root $sandbox/usr/local/bin/hy2 update" "$schedule"
}

cron_migrate_legacy() {
    local schedule="$sandbox/etc/cron.d/hysteria-maintenance"
    printf '%s\n' '# local note' '17 2 * * 0 root /bin/true' \
        "0 3 * * 0 root journalctl --vacuum-time=3d &>/dev/null && $sandbox/usr/local/bin/hy2 update &>/dev/null" > "$schedule"
    cp "$schedule" "$sandbox/old-schedule"
    run_cli '' info
    cmp "$schedule" "$sandbox/old-schedule"
    kernel_fixture
    run_cli "$install_input" install
    [[ "$status" -eq 0 ]]
    has '17 2 * * 0 root /bin/true' "$schedule"
    has "0 3 * * 0 root $sandbox/usr/local/bin/hy2 update" "$schedule"
    no 'journalctl' "$schedule"
}

cron_write_failure() {
    mkdir "$sandbox/etc/cron.d/hysteria-maintenance"
    run_cli $'1\n' cron
    [[ "$status" -ne 0 ]]
    has 'Cron' "$sandbox/output"
    no '已成功配置 Cron' "$sandbox/output"
}

cron_disable_preserves_foreign_jobs() {
    local schedule="$sandbox/etc/cron.d/hysteria-maintenance"
    run_cli $'1\n' cron
    [[ "$status" -eq 0 ]]
    printf '%s\n' '# local note' '17 2 * * 0 root /bin/true' >> "$schedule"
    run_cli $'2\n' cron
    [[ "$status" -eq 0 ]]
    has '# local note' "$schedule"
    has '17 2 * * 0 root /bin/true' "$schedule"
    no 'hy2 update' "$schedule"
    no 'journalctl' "$schedule"
}

test_case '重新安装保留 Cron 禁用意图并维持首次安装默认值' cron_reinstall
test_case '只在写入操作时迁移旧维护任务并保留其他条目' cron_migrate_legacy
test_case 'Cron 写入失败返回非零' cron_write_failure
test_case '关闭定时运维时保留管理员的任务和注释' cron_disable_preserves_foreign_jobs

maintenance_acme_config() {
    cat > "$config" <<'YAML'
listen: ':24443'
auth:
  type: password
  password: private-auth-value
obfs:
  type: salamander
  salamander:
    password: private-obfs-value
acme:
  domains:
    - private.example.org
  email: private@example.org
YAML
}

maintenance_systemd_kernel() {
    local binary="$sandbox/usr/local/bin/hysteria"
    mkdir -p "$sandbox/proc/123"
    printf '#!/bin/bash\nexec hysteria "$@"\n' > "$binary"
    chmod +x "$binary"
}

maintenance_requires_service_binary() {
    local saved="$sandbox/maintenance.zip"
    maintenance_acme_config
    run_cli '' doctor
    [[ "$status" -ne 0 ]]
    has '无法确认 Systemd 服务的 Hysteria 内核' "$sandbox/output"
    no 'Version: v2.14.1' "$sandbox/output"
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 ]]
    printf '# local configuration\n' >> "$config"
    cp "$config" "$sandbox/before-restore"
    run_cli '' restore "$saved"
    [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
    cmp "$config" "$sandbox/before-restore"
    [[ ! -s "$sandbox/trace" ]]
}

test_case '内核路径缺失时诊断和恢复拒绝使用 PATH 上的其他内核' maintenance_requires_service_binary

doctor_summary_is_read_only() {
    maintenance_systemd_kernel
    maintenance_acme_config
    cp "$config" "$sandbox/before-doctor"
    rm "$sandbox/usr/local/bin/hy2"
    fault=no-check
    run_cli '' doctor
    [[ "$status" -eq 0 ]]
    has 'ACME' "$sandbox/output"
    has 'Version: v2.14.1' "$sandbox/output"
    has '静态检查' "$sandbox/output"
    no 'private' "$sandbox/output"
    cmp "$sandbox/before-doctor" "$config"
    [[ ! -e "$sandbox/usr/local/bin/hy2" && ! -L "$sandbox/usr/local/bin/hy2" ]]
    [[ ! -s "$sandbox/trace" ]]
    rm "$sandbox/systemd-active"
    run_cli '' doctor
    [[ "$status" -ne 0 ]]
    has '已停止' "$sandbox/output"
    no 'private' "$sandbox/output"
}

test_case '诊断在内核没有 check 时脱敏报告配置、版本与服务状态' doctor_summary_is_read_only

backup_private_and_no_clobber() {
    local saved="$sandbox/shared backup.zip"
    maintenance_acme_config
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 && -f "$saved" ]]
    python3 - "$saved" <<'PY'
import stat
import sys
import zipfile
from pathlib import Path

path = Path(sys.argv[1])
assert stat.S_IMODE(path.stat().st_mode) == 0o600
with zipfile.ZipFile(path) as archive:
    assert archive.namelist() == ["config.yaml"]
    assert b"private-auth-value" in archive.read("config.yaml")
PY
    cp "$saved" "$sandbox/original-backup"
    printf '# newer config\n' >> "$config"
    run_cli '' backup "$saved"
    [[ "$status" -ne 0 ]]
    cmp "$saved" "$sandbox/original-backup"
    run_cli '' backup
    [[ "$status" -eq 0 ]]
    local backups=("$sandbox"/var/backups/hysteria/*.zip)
    [[ "${#backups[@]}" -eq 1 && -f "${backups[0]}" ]]
    no 'private-auth-value' "$sandbox/output"
    no 'private@example.org' "$sandbox/output"
    has 'ACME' "$sandbox/output"
}

test_case '备份默认保存在卸载目录外，文件仅所有者可访问且拒绝覆盖' backup_private_and_no_clobber

backup_explicit_local_destination() {
    local directory=${config%/*} saved="${config%/*}/manual.zip"
    maintenance_acme_config
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 && -f "$saved" ]]
    cp "$saved" "$sandbox/original-backup"
    mkdir -p "$directory/.hy2/host"
    run_cli '' backup "$directory/.hy2/host/manual.zip"
    [[ "$status" -ne 0 && ! -e "$directory/.hy2/host/manual.zip" ]]
    run_cli '' backup "$compose"
    [[ "$status" -ne 0 && ! -e "$compose" ]]
    printf 'untouched\n' > "$sandbox/external-archive"
    ln -s "$sandbox/external-archive" "$directory/archive-link.zip"
    run_cli '' backup "$directory/archive-link.zip"
    [[ "$status" -ne 0 && -L "$directory/archive-link.zip" ]]
    has 'untouched' "$sandbox/external-archive"
    run_cli $'y\n' uninstall
    [[ "$status" -eq 0 && ! -e "$config" ]]
    cmp "$sandbox/original-backup" "$saved"
}

test_case '显式备份可写入配置目录并由卸载保留，同时保护受管文件和链接' backup_explicit_local_destination

inline_acme_maintenance() {
    local saved="$sandbox/legacy.zip"
    maintenance_systemd_kernel
    printf '%s\n' "listen: ':24443'" "acme: $1" 'auth:' '  type: password' '  password: private-auth-value' > "$config"
    cp "$config" "$sandbox/legacy-config"
    fault=no-check
    run_cli '' doctor
    [[ "$status" -eq 0 ]]
    has 'ACME 域名配置通过静态检查' "$sandbox/output"
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 && -f "$saved" ]]
    maintenance_acme_config
    run_cli '' restore "$saved"
    [[ "$status" -eq 0 ]]
    cmp "$config" "$sandbox/legacy-config"
    [[ -f "$sandbox/systemd-active" ]]
    run_cli '' info
    [[ "$status" -eq 0 ]]
    has "hysteria2://private-auth-value@$2:24443?insecure=0" "$sandbox/output"
}

test_case '内联 ACME 单域名配置可诊断、备份和恢复' inline_acme_maintenance \
    '{domains: [example.com], email: admin@example.com}' example.com
test_case '内联 ACME 多域名配置可诊断、备份和恢复' inline_acme_maintenance \
    "{domains: ['private.example.org', \"second.example.org\"], email: 'private@example.org'}" private.example.org

maintenance_rejects_scalar_acme_domains() {
    maintenance_systemd_kernel
    printf '%s\n' 'acme:' '  domains: definitely-not-an-array' > "$config"
    run_cli '' doctor
    [[ "$status" -ne 0 ]]
    has '需要可识别的 TLS 证书对或 ACME 域名配置' "$sandbox/output"
    run_cli '' backup "$sandbox/invalid.zip"
    [[ "$status" -ne 0 && ! -e "$sandbox/invalid.zip" ]]
}

test_case '静态检查拒绝标量而非列表的 ACME domains' maintenance_rejects_scalar_acme_domains

restore_reinstates_tls_pair() {
    local cert="$sandbox/etc/hysteria/server.crt" key="$sandbox/etc/hysteria/server.key"
    local saved="$sandbox/managed.zip"
    maintenance_systemd_kernel
    : > "$sandbox/real-tls"
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
        -keyout "$key" -out "$cert" -subj /CN=backup.example.org -days 1 >/dev/null 2>&1
    cat > "$config" <<YAML
listen: :24443
tls:
  cert: "$cert"
  key: "$key"
auth:
  type: password
  password: private-auth-value
YAML
    cp "$config" "$sandbox/saved-config"
    cp "$cert" "$sandbox/saved-cert"
    cp "$key" "$sandbox/saved-key"
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 ]]
    if [[ $# -ne 0 ]]; then
        cp "$sandbox/old-config" "$config"
        cp "$sandbox/old-cert" "$cert"
        cp "$sandbox/old-key" "$key"
        fault=$1
        run_cli '' restore "$saved"
        [[ "$status" -ne 0 && -f "$sandbox/systemd-active" ]]
        old_files
        has 'restart new' "$sandbox/trace"
        has 'restart old' "$sandbox/trace"
        [[ "$fault" != cli-term || ( "$status" -eq 143 && -f "$sandbox/term-sent" ) ]]
        no 'private' "$sandbox/output"
        return
    fi
    maintenance_acme_config
    rm "$cert" "$key"
    fault=no-check
    run_cli '' restore "$saved"
    [[ "$status" -eq 0 ]]
    cmp "$config" "$sandbox/saved-config"
    cmp "$cert" "$sandbox/saved-cert"
    cmp "$key" "$sandbox/saved-key"
    [[ -f "$sandbox/systemd-active" && ! -e "$compose" ]]
    has 'restart new' "$sandbox/trace"
    no 'private' "$sandbox/output"
    python3 - "$key" <<'PY'
import os
import stat
import sys
assert stat.S_IMODE(os.stat(sys.argv[1]).st_mode) == 0o600
PY
}

test_case '恢复替换配置及完整 TLS 证书对，再验证当前 Systemd 服务' restore_reinstates_tls_pair
test_case '恢复后重启失败时还原原配置、证书和运行状态' restore_reinstates_tls_pair service-start
test_case '恢复时收到 SIGTERM 后等待文件和服务回滚' restore_reinstates_tls_pair cli-term

restore_rejects_unsafe_backup() {
    local saved="$sandbox/managed.zip" variant
    maintenance_systemd_kernel
    maintenance_acme_config
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 ]]
    cp "$config" "$sandbox/before-restore"
    python3 - "$sandbox" <<'PY'
import stat
import sys
import zipfile
from pathlib import Path

directory = Path(sys.argv[1])
saved = directory / "managed.zip"
with zipfile.ZipFile(saved) as original:
    for path, name, kind in (
        ("traversal.zip", "../outside.conf", stat.S_IFREG),
        ("link-member.zip", "server.key", stat.S_IFLNK),
    ):
        with zipfile.ZipFile(directory / path, "w") as modified:
            modified.comment = original.comment
            modified.writestr(original.getinfo("config.yaml"), original.read("config.yaml"))
            entry = zipfile.ZipInfo(name)
            entry.external_attr = (kind | 0o600) << 16
            modified.writestr(entry, "private-auth-value")
(directory / "corrupt.zip").write_bytes(
    saved.read_bytes().replace(b"private-auth-value", b"corrupt-auth-value")
)
PY
    ln -s "$saved" "$sandbox/link-source.zip"
    for variant in traversal link-member corrupt link-source; do
        run_cli '' restore "$sandbox/$variant.zip"
        [[ "$status" -ne 0 ]]
        cmp "$config" "$sandbox/before-restore"
        no 'private-auth-value' "$sandbox/output"
    done
    mv "$config" "$sandbox/untouched-config"
    ln -s "$sandbox/untouched-config" "$config"
    run_cli '' restore "$saved"
    [[ "$status" -ne 0 && -L "$config" && -f "$sandbox/systemd-active" ]]
    cmp "$sandbox/before-restore" "$sandbox/untouched-config"
    [[ ! -e "$sandbox/outside.conf" && ! -s "$sandbox/trace" ]]
}

docker_maintenance_menu() {
    docker_fixture
    cp "$compose" "$sandbox/before-compose"
    maintenance_acme_config
    cp "$config" "$sandbox/menu-config"
    fault=${1:-no-host-kernel}
    run_cli '' doctor
    [[ "$status" -eq 0 ]]
    if [[ "$fault" == no-host-kernel ]]; then
        has 'Version: v2.14.1' "$sandbox/output"
    else
        has 'Version: v2.6.0' "$sandbox/output"
    fi
    has 'Docker' "$sandbox/output"
    no 'private' "$sandbox/output"
    run_cli $'12\n'
    local backups=("$sandbox"/var/backups/hysteria/*.zip)
    [[ "${#backups[@]}" -eq 1 && -f "${backups[0]}" ]]
    printf '# updated after backup\n' >> "$config"
    rm "$sandbox/docker-active"
    run_cli "$(printf '13\n%s\n' "${backups[0]}")"$'\n'
    has '配置恢复并通过服务重启验证' "$sandbox/output"
    if [[ "$fault" != no-host-kernel ]]; then
        has '内核配置检查通过' "$sandbox/output"
    fi
    has 'docker restart new' "$sandbox/trace"
    cmp "$config" "$sandbox/menu-config"
    cmp "$compose" "$sandbox/before-compose"
    [[ ! -f "$sandbox/systemd-active" && ! -f "$sandbox/docker-active" ]]
    no 'private-auth-value' "$sandbox/output"
}

docker_restore_rejects_restart_loop() {
    local saved="$sandbox/managed.zip"
    docker_fixture
    maintenance_acme_config
    run_cli '' backup "$saved"
    [[ "$status" -eq 0 ]]
    printf '# local configuration\n' >> "$config"
    cp "$config" "$sandbox/before-restore"
    rm "$sandbox/docker-active"
    fault=docker-restart-loop
    run_cli '' restore "$saved"
    [[ "$status" -ne 0 && ! -e "$sandbox/docker-active" ]]
    cmp "$config" "$sandbox/before-restore"
    has '恢复后 Hysteria 服务未保持运行' "$sandbox/output"
}

test_case '恢复拒绝损坏备份、越界成员、符号链接及符号链接目标' restore_rejects_unsafe_backup
test_case 'Docker 可诊断容器内核，菜单备份恢复后保持容器原有停止状态' docker_maintenance_menu
test_case '停止的 Docker 容器恢复时实际执行内核配置检查' docker_maintenance_menu none
test_case 'Docker 恢复拒绝重启循环并还原原配置和停止状态' docker_restore_rejects_restart_loop

[[ "$failures" -eq 0 ]]
