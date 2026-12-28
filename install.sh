#!/usr/bin/env bash
# ==============================================================================
# Hysteria 2 官方标准深度调优与一键自动化管理脚本 (hy2)
# GitHub 官方仓库: https://github.com/apernet/hysteria
# 本项目地址: https://github.com/Ericsunsk/hysteria2-script
# 参照官方最新文档配置 (内置 ACME 证书 / Salamander 混淆 / 原生端口跳跃 / 全动态 QUIC / Cron 自动运维)
# Supported OS: Debian / Ubuntu / CentOS / AlmaLinux / RockyLinux / Arch
# ==============================================================================

export LANG=C.UTF-8
readonly SCRIPT_VERSION=v2.5
readonly HYSTERIA_DOCKER_IMAGE=tobyxdd/hysteria:v2

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
NC='\033[0m' # No Color

# 打印日志函数
log_info() { echo -e "${CYAN}[INFO]${NC} $1"; }
log_success() { echo -e "${GREEN}[SUCCESS]${NC} $1"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1"; }
log_err() { echo -e "${RED}[ERROR]${NC} $1"; }

# 检查是否为 Root 用户
check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_err "该脚本必须以 Root 权限运行！请使用 sudo -i 切换到 root 后再执行。"
        exit 1
    fi
}

# 注册 hy2 全局命令快捷键
shortcut_register() {
    # 本地开发环境跳过注册
    if [[ "$(uname)" == "Darwin" ]]; then
        return
    fi
    if [[ $EUID -ne 0 || -f "/usr/local/bin/hy2" ]]; then
        return
    fi
    local script_path
    script_path=$(readlink -f "$0" 2>/dev/null || echo "$0")
    # 当通过 bash <(curl ...) 管道执行时，$0 为 /dev/fd/xx，符号链接无法持久化
    # 此时直接从 GitHub 下载一份完整脚本到 /usr/local/bin/hy2
    if [[ "$script_path" == /dev/fd/* || "$script_path" == /proc/* || ! -f "$script_path" ]]; then
        run_config_update replace_management_script /usr/local/bin/hy2 || return 1
    else
        ln -sf "$script_path" /usr/local/bin/hy2 2>/dev/null &&
            chmod +x /usr/local/bin/hy2 2>/dev/null || return 1
    fi
    if [[ -f "/usr/local/bin/hy2" ]]; then
        log_success "已快捷注册系统命令 'hy2'！今后在终端任何位置输入 hy2 即可唤出管理菜单。"
    fi
}

# 检查 UDP 端口是否已被系统进程占用
is_port_occupied() {
    local port=$1
    if command -v ss &>/dev/null; then
        ss -tuln | awk '{print $5}' | grep -E ":${port}$" &>/dev/null
    elif command -v lsof &>/dev/null; then
        lsof "-iUDP:${port}" &>/dev/null
    else
        return 1
    fi
}

# 智能查找未被占用的可用 UDP 端口 (冲突自动递增避让，最多尝试 200 次)
get_free_port() {
    local port=$1
    local max_tries=200
    local tries=0
    while is_port_occupied "$port"; do
        log_warn "检测到 UDP 端口 ${port} 已被系统进程占用，正在智能跳过并切换下一个可用端口..." >&2
        port=$((port + 1))
        tries=$((tries + 1))
        if [ "$port" -gt 65535 ]; then
            port=10000
        fi
        if [ "$tries" -ge "$max_tries" ]; then
            log_err "连续尝试 ${max_tries} 个端口均被占用，请手动指定端口。" >&2
            exit 1
        fi
    done
    echo "$port"
}

# 随机生成一个 10000-60000 范围内的端口
gen_random_port() {
    echo $((10000 + RANDOM % 50000))
}

# 智能检测 VPS 的 IP 协议栈支持情况 (IPv4 / IPv6 双栈)
detect_ip_stack() {
    if ip -6 addr show 2>/dev/null | grep -q "inet6.*global"; then
        echo "dual" # 具有公网 IPv6 地址，使用双栈监听 [::]:port
    else
        echo "ipv4" # 仅支持 IPv4 或 IPv6 未启用，使用 0.0.0.0:port 避免启动失败
    fi
}

# 检查并安装 Docker 环境
install_docker_if_needed() {
    if ! command -v docker &>/dev/null; then
        local installer=$1
        log_info "未检测到 Docker 环境，正在从官方安装 Docker Engine..."
        curl -fsSL https://get.docker.com -o "$installer" &&
            [[ -s "$installer" ]] && bash "$installer" || return 1
        systemctl enable docker &>/dev/null && systemctl start docker &>/dev/null
    fi
}

hysteria_compose() {
    if docker compose version &>/dev/null; then
        docker compose "$@"
    else
        docker-compose "$@"
    fi
}

acquire_hysteria_lock() {
    command -v flock &>/dev/null && exec 9<"$1" && flock -n 9 &&
        [[ ! -d /proc/self/fd || "$1" -ef /proc/self/fd/9 ]]
}

cancel_config_update() {
    cancel_status=$1
    [[ -n "$update_pid" ]] || return 0

    trap '' HUP INT TERM
    kill -TERM "$update_pid" 2>/dev/null
    wait "$update_pid"
    exit "$cancel_status"
}

run_config_update() {
    local update_pid="" cancel_status=0 status
    trap 'cancel_config_update 129' HUP
    trap 'cancel_config_update 130' INT
    trap 'cancel_config_update 143' TERM

    # 保留部署 heredoc 的输入，配置锁及回滚都由该子进程持有。
    {
        trap 'exit 1' HUP TERM
        "$@"
        # Bash 3.2 需要显式退出才会执行函数登记的 EXIT trap。
        exit "$?"
    } <&0 &
    update_pid=$!
    # 启动时收到的信号要等子进程 PID 可用后转发。
    if (( cancel_status )); then
        cancel_config_update "$cancel_status"
    fi
    wait "$update_pid"
    status=$?
    trap - HUP INT TERM
    return "$status"
}

# 检查是否为 Docker 模式部署
is_docker_mode() {
    if [[ -f /etc/hysteria/docker-compose.yml ]]; then
        return 0
    else
        return 1
    fi
}

docker_container_running() {
    local state
    state=$(docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null) || return 1
    case "$state" in
        running) printf 'true\n' ;;
        created|exited) printf 'false\n' ;;
        *) return 1 ;;
    esac
}

# 获取服务运行状态 (自动区分 Systemd 与 Docker)
get_service_status() {
    if is_docker_mode; then
        case "$(docker_container_running hysteria-server)" in
            true) echo -e "${GREEN}🐳 运行中 (Docker 容器)${NC}" ;;
            false) echo -e "${RED}🔴 已停止 (Docker 容器)${NC}" ;;
            *) echo -e "${YELLOW}⚪ 容器状态异常或无法确认${NC}" ;;
        esac
    else
        if ! command -v hysteria &>/dev/null; then
            echo -e "${YELLOW}⚪ 未安装 (Not Installed)${NC}"
        elif systemctl is-active --quiet hysteria-server.service 2>/dev/null; then
            echo -e "${GREEN}🟢 运行中 (Systemd)${NC}"
        else
            echo -e "${RED}🔴 已停止 (Systemd)${NC}"
        fi
    fi
}

# 获取当前已安装的 Hysteria 2 内核版本
read_kernel_version() {
    local output version
    output=$("$@" 2>/dev/null) || return 1
    version=$(awk '$1 == "Version:" && NF == 2 { print $2 }' <<< "$output")
    [[ "$version" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.+-]+)?$ ]] || return 1
    printf 'v%s\n' "${version#v}"
}

systemd_hysteria_binary() {
    local command_line binary_path
    command_line=$(systemctl show -p ExecStart --value hysteria-server.service 2>/dev/null) || return 1
    [[ "$command_line" =~ ^\{[[:space:]]path=(/[^[:space:]\;]+)[[:space:]]\; ]] || return 1
    [[ "${BASH_REMATCH[1]##*/}" == hysteria ]] || return 1
    binary_path=$(readlink -f -- "${BASH_REMATCH[1]}") || return 1
    [[ -f "$binary_path" && -x "$binary_path" ]] || return 1
    printf '%s\n' "$binary_path"
}

docker_kernel_version() {
    if [[ "$2" == true ]]; then
        read_kernel_version docker exec hysteria-server hysteria version
    else
        read_kernel_version docker run --rm --pull=never --network none --entrypoint hysteria "$1" version
    fi
}

get_hysteria_version() {
    local image running binary
    if is_docker_mode; then
        image=$(docker inspect -f '{{.Image}}' hysteria-server 2>/dev/null) &&
            running=$(docker_container_running hysteria-server) &&
            [[ "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
        docker_kernel_version "$image" "$running"
    else
        binary=$(systemd_hysteria_binary) || return 1
        read_kernel_version "$binary" version
    fi
}

show_versions() {
    local version
    printf '管理脚本版本: %s\n' "$SCRIPT_VERSION"
    if ! version=$(get_hysteria_version); then
        printf '内核版本: 无法确认\n'
        return 1
    fi
    printf '内核版本: %s\n' "$version"
}

# 获取当前公网 IP
get_public_ip() {
    local ip=""
    ip=$(curl -s4 --connect-timeout 5 https://api.ipify.org || curl -s4 --connect-timeout 5 https://ifconfig.me/ip || curl -s4 --connect-timeout 5 https://icanhazip.com)
    if [[ -z "$ip" ]]; then
        ip=$(curl -s6 --connect-timeout 5 https://api64.ipify.org || echo "YOUR_SERVER_IP")
    fi
    echo "$ip"
}

# 根据服务器公网 IP 自动获取国家国旗 Icon + 协议名称作为节点默认别名
get_node_remark() {
    local ip="${1:-}"
    if [[ -z "$ip" ]]; then
        ip=$(get_public_ip)
    fi
    local code=""
    code=$(curl -s4 --connect-timeout 3 "http://ip-api.com/json/${ip}?fields=countryCode" 2>/dev/null | grep -o '"countryCode":"[^"]*"' | cut -d'"' -f4)
    if [[ -z "$code" ]]; then
        code=$(curl -s4 --connect-timeout 3 "https://ipinfo.io/${ip}/country" 2>/dev/null | tr -d '\n\r ')
    fi
    code=$(echo "$code" | tr '[:lower:]' '[:upper:]')
    if [[ "$code" =~ ^[A-Z]{2}$ ]]; then
        local c1="${code:0:1}"
        local c2="${code:1:1}"
        local char1 char2 flag
        char1=$(LC_ALL=C printf "%d" "'$c1")
        char2=$(LC_ALL=C printf "%d" "'$c2")
        # 区域指示符的 UTF-8 前三个字节相同，末字节从 0xA6（字母 A）起算。
        printf -v flag '\\360\\237\\207\\%03o\\360\\237\\207\\%03o' "$((char1 + 101))" "$((char2 + 101))"
        printf '%b Hysteria 2\n' "$flag"
    else
        echo "🌐 Hysteria 2"
    fi
}

# 随机密码生成器 (16位强密码)
gen_random_pass() {
    tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 16
}

# 验证并格式化 ACME 域名 (自动剥离前缀/斜杠，校验非纯 IP 与合规格式)
validate_and_clean_domain() {
    local input_domain=$1
    # 剥离 http:// 或 https:// 前缀
    input_domain=$(echo "$input_domain" | sed -E 's#^https?://##i')
    # 剥离尾部斜杠或路径
    input_domain=$(echo "$input_domain" | cut -d/ -f1 | tr -d ' ')
    
    if [[ -z "$input_domain" ]]; then
        echo "ERR_EMPTY"
        return
    fi
    # 校验不能是纯 IPv4
    if echo "$input_domain" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$'; then
        echo "ERR_IP"
        return
    fi
    # 正则格式校验 (最少包含一个点，字符合规)
    if ! echo "$input_domain" | grep -qE '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'; then
        echo "ERR_FORMAT"
        return
    fi

    echo "$input_domain"
}

# 校验单端口合法性 (1-65535 整数)
validate_single_port() {
    local p=$1
    if [[ "$p" =~ ^[0-9]+$ ]] && [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; then
        echo "OK"
    else
        echo "FAIL"
    fi
}

# 校验端口跳跃范围合法性 (格式: START-END，要求 1 <= START < END <= 65535 且差值 >= 5)
validate_hop_range() {
    local range=$1
    if [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        local start="${BASH_REMATCH[1]}"
        local end="${BASH_REMATCH[2]}"
        if [ "$start" -ge 1 ] && [ "$end" -le 65535 ] && [ "$end" -gt "$start" ]; then
            if [ $((end - start)) -ge 5 ]; then
                echo "OK"
                return
            fi
        fi
    fi
    echo "FAIL"
}

# 安装基础依赖
install_dependencies() {
    log_info "正在检查并安装基础依赖 (curl, openssl, tar, diffutils, iptables, nftables, python3, jq, cron)..."
    local dependency
    local -a install_packages packages=(openssl tar diffutils iptables nftables python3 jq util-linux)
    # Rocky Linux 可以通过 curl-minimal 提供 curl。
    command -v curl &>/dev/null || packages+=(curl)
    if command -v apt-get &>/dev/null; then
        apt-get update -y || return 1
        install_packages=(apt-get install -y)
        packages+=(ufw cron)
    elif command -v yum &>/dev/null; then
        install_packages=(yum install -y)
        packages+=(firewalld crontabs)
    elif command -v dnf &>/dev/null; then
        install_packages=(dnf install -y)
        packages+=(firewalld crontabs)
    elif command -v pacman &>/dev/null; then
        install_packages=(pacman -Sy --noconfirm)
        packages+=(cronie)
    else
        log_err "未找到支持的软件包管理器。"
        return 1
    fi
    "${install_packages[@]}" "${packages[@]}" || return 1
    for dependency in curl openssl tar cmp python3 jq flock sha256sum; do
        if ! command -v "$dependency" &>/dev/null; then
            log_err "缺少基础依赖 $dependency。"
            return 1
        fi
    done
    if [[ "${install_packages[0]}" != pacman ]] && ! command -v speedtest-cli &>/dev/null &&
        ! "${install_packages[@]}" speedtest-cli; then
        log_warn "未能安装可选的 speedtest-cli，测速将尝试 Cloudflare。"
    fi
}

# 主机改动和部署使用同一配置锁，所有权记录独立于服务配置。
HY2_HOST_STATE=/etc/hysteria/.hy2/host

owned_directory_mode() {
    [[ -d "$1" && ! -L "$1" && -O "$1" ]] || return 1
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

owned_regular_file() {
    [[ -f "$1" && ! -L "$1" && -O "$1" ]]
}

verify_host_state() {
    local state_parent=${HY2_HOST_STATE%/*}
    [[ ! -L "${state_parent%/*}" ]] || return 1
    if [[ -e "$state_parent" || -L "$state_parent" ]]; then
        [[ "$(owned_directory_mode "$state_parent")" =~ ^[0-7][0145][0145]$ ]] || return 1
    fi
    if [[ -e "$HY2_HOST_STATE" || -L "$HY2_HOST_STATE" ]]; then
        [[ "$(owned_directory_mode "$HY2_HOST_STATE")" == 700 ]] || return 1
    fi
}

prepare_host_state() {
    local state_parent=${HY2_HOST_STATE%/*}
    verify_host_state &&
        { [[ -d "$state_parent" ]] || mkdir -m 700 -- "$state_parent"; } &&
        { [[ -d "$HY2_HOST_STATE" ]] || mkdir -m 700 -- "$HY2_HOST_STATE"; } &&
        verify_host_state
}

kernel_settings() {
    if [[ "$1" == forward ]]; then
        printf '%s\n' 'net.ipv4.ip_forward 1'
    else
        cat <<'SYSCTL'
net.core.rmem_max 33554432
net.core.wmem_max 33554432
net.core.rmem_default 2097152
net.core.wmem_default 2097152
net.core.netdev_max_backlog 10000
net.ipv4.udp_rmem_min 8192
net.ipv4.udp_wmem_min 8192
net.core.default_qdisc fq
net.ipv4.tcp_congestion_control bbr
SYSCTL
    fi
}

# 文件身份与内容同时匹配，才有权删除持久化设置。
kernel_owns_file() {
    local state=$1 file=$2 identity
    [[ -f "$file" && ! -L "$file" ]] &&
        owned_regular_file "$state/identity" && owned_regular_file "$state/sysctl.conf" &&
        identity=$(stat -c '%d:%i' "$file" 2>/dev/null || stat -f '%d:%i' "$file") &&
        [[ "$identity" == "$(cat "$state/identity")" ]] &&
        cmp -s "$file" "$state/sysctl.conf"
}

restore_kernel_profile() {
    local profile=$1 state="$HY2_HOST_STATE/kernel-$1" file="/etc/sysctl.d/99-hy2-$1.conf"
    local settings key target original current record status=0 restore_values=1
    verify_host_state || return 1
    [[ -e "$state" || -L "$state" ]] || return 0
    [[ "$(owned_directory_mode "$state")" == 700 ]] || return 1
    if [[ -e "$file" || -L "$file" ]]; then
        if kernel_owns_file "$state" "$file"; then
            rm -f "$file" || return 1
        elif owned_regular_file "$state/applied"; then
            log_warn "已保留修改过的 $file 及对应运行值。"
            restore_values=0
        elif [[ -e "$state/applied" || -L "$state/applied" ]]; then
            return 1
        fi
    fi

    settings=$(kernel_settings "$profile") || return 1
    while read -r key target; do
        record="$state/$key"
        if [[ -e "$record.pending" || -L "$record.pending" ]]; then
            if [[ -e "$record" || -L "$record" ]]; then
                status=1
                continue
            fi
            record+=.pending
        fi
        [[ -e "$record" || -L "$record" ]] || continue
        if ! owned_regular_file "$record"; then
            status=1
            continue
        fi
        if (( ! restore_values )); then
            rm -f -- "$record" || status=1
            continue
        fi
        if ! original=$(cat "$record") || [[ ! "$original" =~ ^[[:alnum:]_-]+$ ]] ||
            ! current=$(sysctl -n "$key"); then
            log_err "无法读取 $key 的状态或原值，已保留记录。"
            status=1
            continue
        fi
        if [[ "$current" == "$target" ]]; then
            if ! sysctl -w "$key=$original" >/dev/null || [[ "$(sysctl -n "$key")" != "$original" ]]; then
                log_err "无法恢复 $key。"
                status=1
                continue
            fi
        elif [[ "$current" != "$original" ]]; then
            log_warn "已保留 $key 的管理员修改值。"
        fi
        rm -f -- "$record" || status=1
    done <<< "$settings"
    (( status == 0 )) || return 1
    for record in "$state"/{identity,sysctl.conf,applied}; do
        if [[ -e "$record" || -L "$record" ]]; then
            owned_regular_file "$record" && rm -f -- "$record" || return 1
        fi
    done
    rmdir -- "$state" 2>/dev/null || :
}

# 由 EXIT trap 在配置锁持有期间调用。
# shellcheck disable=SC2329
finish_kernel_apply() {
    local status=$?
    trap '' HUP INT TERM
    if [[ -n "$kernel_temp" ]]; then
        rm -f "$kernel_temp" || log_warn "无法清理 $kernel_temp。"
    fi
    if (( status != 0 && ! kernel_committed )) && ! restore_kernel_profile "$kernel_profile"; then
        log_err "内核调优回滚未完成，请重试 hy2 kernel restore $kernel_profile。" >&2
    fi
}

apply_kernel_profile() {
    local profile=$1 state="$HY2_HOST_STATE/kernel-$1" file="/etc/sysctl.d/99-hy2-$1.conf"
    local settings key target original identity
    settings=$(kernel_settings "$profile") || return 1
    if [[ -e "$state" || -L "$state" ]]; then
        if [[ "$(owned_directory_mode "$state")" != 700 ]] || ! owned_regular_file "$state/applied" ||
            ! kernel_owns_file "$state" "$file"; then
            log_err "发现未完成或已修改的内核调优，请先运行 hy2 kernel restore $profile。"
            return 1
        fi
        while read -r key target; do
            if [[ "$(sysctl -n "$key")" != "$target" ]]; then
                log_err "$key 已发生变化，请先运行 hy2 kernel restore $profile。"
                return 1
            fi
        done <<< "$settings"
        log_success "内核调优 ($profile) 已生效。"
        return 0
    fi
    if [[ -e "$file" || -L "$file" ]]; then
        log_err "已存在 $file，请先检查该文件。"
        return 1
    fi
    if [[ -e /etc/sysctl.d/99-hysteria.conf || -L /etc/sysctl.d/99-hysteria.conf ]]; then
        log_err "检测到旧版或手动配置 /etc/sysctl.d/99-hysteria.conf，请先检查该文件。"
        return 1
    fi
    mkdir -m 700 "$state" || return 1
    kernel_temp="" kernel_profile=$profile kernel_committed=0 kernel_interrupted=0
    trap finish_kernel_apply EXIT
    trap 'kernel_interrupted=1' HUP TERM
    while read -r key target; do
        (( ! kernel_interrupted )) || return 1
        if ! original=$(sysctl -n "$key") || [[ ! "$original" =~ ^[[:alnum:]_-]+$ ]]; then
            log_err "无法读取 $key 的原值。"
            return 1
        fi
        [[ "$original" != "$target" ]] || continue
        printf '%s\n' "$original" > "$state/$key" || return 1
        if ! sysctl -w "$key=$target" >/dev/null; then
            log_err "$key 设置失败。"
            return 1
        fi
        if [[ "$(sysctl -n "$key")" != "$target" ]]; then
            log_err "$key 未通过读回验证。"
            return 1
        fi
        printf '%s = %s\n' "$key" "$target" >> "$state/sysctl.conf" || return 1
    done <<< "$settings"
    (( ! kernel_interrupted )) || return 1

    if [[ -s "$state/sysctl.conf" ]]; then
        # 在目标目录创建临时文件。硬链接以原子操作发布，避免覆盖管理员配置。
        kernel_temp=$(mktemp "/etc/sysctl.d/.hy2-$profile.XXXXXX") || return 1
        cp "$state/sysctl.conf" "$kernel_temp" && chmod 644 "$kernel_temp" &&
            identity=$(stat -c '%d:%i' "$kernel_temp" 2>/dev/null || stat -f '%d:%i' "$kernel_temp") &&
            printf '%s\n' "$identity" > "$state/identity" &&
            [[ ! -e "$file" && ! -L "$file" ]] &&
            ln -T -- "$kernel_temp" "$file" && kernel_owns_file "$state" "$file" || return 1
        (( ! kernel_interrupted )) && : > "$state/applied" || return 1
    else
        rmdir "$state" || return 1
    fi
    kernel_committed=1
    log_success "内核调优 ($profile) 已生效。"
}

change_kernel_settings() {
    local action=$1 profile=$2 status=0
    if [[ "$action" == restore && ! -d /etc/hysteria ]]; then
        log_info "没有可恢复的内核调优记录。"
        return 0
    fi
    if ! mkdir -p /etc/hysteria || ! acquire_hysteria_lock /etc/hysteria || ! prepare_host_state; then
        log_err "无法锁定或创建主机调优状态目录。"
        return 1
    fi
    if [[ "$action" == apply ]]; then
        apply_kernel_profile "$profile"
        return $?
    fi
    if [[ "$profile" != forward ]]; then
        restore_kernel_profile network || status=1
    fi
    if [[ "$profile" != network ]]; then
        restore_kernel_profile forward || status=1
    fi
    if (( status == 0 )); then
        log_success "已完成受管内核调优恢复。"
    else
        log_err "部分内核参数恢复失败，请检查后重试。"
    fi
    return "$status"
}

manage_kernel() {
    check_root
    local action=${1:-} profile=${2:-} choice
    if (( $# == 0 )); then
        echo "Linux 内核网络调优"
        echo "  1. 应用 BBR、FQ 与 UDP 缓冲区优化"
        echo "  2. 开启 IPv4 转发"
        echo "  3. 恢复受管内核参数"
        echo "  0. 返回"
        read -rp "请选择 [0-3，默认 0]: " choice || return 0
        case "$choice" in
            1) action=apply profile=network ;;
            2) action=apply profile=forward ;;
            3) action=restore ;;
            ""|0) return 0 ;;
        esac
    fi
    if (( $# <= 2 )); then
        case "$action:$profile" in
            apply:network|apply:forward|restore:|restore:network|restore:forward)
                run_config_update change_kernel_settings "$action" "$profile"
                return $?
                ;;
        esac
    fi
    log_err "用法：hy2 kernel apply network|forward 或 hy2 kernel restore [network|forward]" >&2
    return 1
}

# 根据 VPS 物理内存与实测带宽动态计算 QUIC 接收窗口
calculate_dynamic_quic_windows() {
    local down_mbps=$1
    local total_ram_mb
    total_ram_mb=$(free -m 2>/dev/null | awk '/Mem:/ {print $2}' || echo "1024")

    # 基于 200ms 跨国 RTT 与 2 倍 BDP 安全余量计算 BDP (单位: 字节)
    local bdp_bytes=$(( down_mbps * 1000000 * 2 / (8 * 10) ))

    local init_stream=$(( bdp_bytes / 4 ))
    if [ "$init_stream" -lt 2097152 ]; then init_stream=2097152; fi

    local max_stream=$(( bdp_bytes / 2 ))
    if [ "$max_stream" -lt 8388608 ]; then max_stream=8388608; fi

    local init_conn=$(( bdp_bytes / 2 ))
    if [ "$init_conn" -lt 4194304 ]; then init_conn=4194304; fi

    local max_conn=$bdp_bytes
    if [ "$max_conn" -lt 16777216 ]; then max_conn=16777216; fi

    local max_cap=33554432 # 默认 32MB
    if [ "$total_ram_mb" -le 1024 ]; then
        max_cap=16777216 # 1GB 及以下内存最高限制 16MB 窗口
    elif [ "$total_ram_mb" -le 2048 ]; then
        max_cap=33554432 # 2GB 内存最高限制 32MB 窗口
    else
        max_cap=67108864 # >2GB 内存可放开至 64MB 窗口
    fi

    if [ "$max_stream" -gt "$max_cap" ]; then max_stream=$max_cap; fi
    if [ "$init_stream" -gt "$max_stream" ]; then init_stream=$((max_stream / 2)); fi
    if [ "$max_conn" -gt "$max_cap" ]; then max_conn=$max_cap; fi
    if [ "$init_conn" -gt "$max_conn" ]; then init_conn=$((max_conn / 2)); fi

    echo "${init_stream}:${max_stream}:${init_conn}:${max_conn}"
}

# VPS 测速与带宽分析 (日志输出到 stderr，数据通过 stdout 返回)
run_network_speedtest() {
    log_info "正在针对 VPS 实际网络带宽进行测速分析 (请稍候)..." >&2
    local down_mbps=0 up_mbps=0 down_source=speedtest-cli up_source=实测
    local result rates raw_speed

    if command -v speedtest-cli &>/dev/null &&
        result=$(LC_ALL=C timeout 6 speedtest-cli --simple --secure 2>/dev/null); then
        rates=$(LC_ALL=C awk '$2 ~ /^[0-9]+([.][0-9]+)?$/ && $3 == "Mbit/s" {
            if ($1 == "Download:") down = $2 + 0
            if ($1 == "Upload:") up = $2 + 0
        } END { printf "%.8g %.8g\n", down, up }' <<< "$result")
        read -r down_mbps up_mbps <<< "$rates"
    fi

    if [[ "$down_mbps" == 0 ]]; then
        if ! raw_speed=$(LC_ALL=C curl -fsS -w '%{speed_download}' -o /dev/null -m 6 \
            'https://speed.cloudflare.com/__down?bytes=10485760' 2>/dev/null) ||
            ! down_mbps=$(LC_ALL=C awk '/^[0-9]+([.][0-9]+)?$/ && $0 + 0 > 0 {
                printf "%.8g\n", $0 * 8 / 1000000
                valid = 1
            } END { exit (!valid || NR != 1) }' <<< "$raw_speed"); then
            return 1
        fi
        down_source=Cloudflare
    fi

    if [[ "$up_mbps" == 0 ]]; then
        up_mbps=$(LC_ALL=C awk -v down="$down_mbps" 'BEGIN { printf "%.8g", down * 0.4 }')
        up_source=估算
    fi

    log_success "下行带宽（实测，${down_source}）: ${down_mbps} Mbps | 上行带宽（${up_source}）: ${up_mbps} Mbps" >&2
    LC_ALL=C awk -v up="$up_mbps" -v down="$down_mbps" '
        function limit(mbps,   kbps) {
            mbps *= 0.85
            if (mbps >= 1) return sprintf("%.0f mbps", int(mbps))
            kbps = int(mbps * 1000)
            return sprintf("%d kbps", kbps > 0 ? kbps : 1)
        }
        BEGIN { printf "%s:%s:%.0f\n", limit(up), limit(down), int(down) }
    '
}

# 配置防火墙端口 (支持单端口或端口范围放行)
# 查询端口状态时区分规则不存在和服务/区域查询失败。
firewalld_port() {
    local zone=$1 scope=$2 action=$3 port=$4
    local -a args=("--zone=$zone")
    [[ "$scope" != permanent ]] || args+=(--permanent)
    firewall-cmd "${args[@]}" "--$action-port=$port/udp"
}

firewalld_has_port() {
    local result status=0
    result=$(firewalld_port "$1" "$2" query "$3") || status=$?
    case "$status:$result" in
        0:yes) return 0 ;;
        1:no) return 1 ;;
        *) return 2 ;;
    esac
}

open_firewalld_port() {
    local port=$1 zone scope record status message
    zone=$(firewall-cmd --get-default-zone) && [[ "$zone" =~ ^[[:alnum:]_-]+$ ]] || return 1
    for scope in permanent runtime; do
        (( ! firewall_interrupted )) || return 1
        status=0
        firewalld_has_port "$zone" "$scope" "$port" || status=$?
        case "$status" in
            0) continue ;;
            1) ;;
            *) return 1 ;;
        esac
        record="$HY2_HOST_STATE/firewalld.$zone.$scope.$port"
        if [[ -e "$record" || -L "$record" ]]; then
            owned_regular_file "$record" && rm -f -- "$record" || return 1
        fi
        if ! message=$(firewalld_port "$zone" "$scope" add "$port" 2>&1); then
            return 1
        fi
        if [[ "$message" == success ]]; then
            if ! (set -C; : > "$record"); then
                firewalld_port "$zone" "$scope" remove "$port" >/dev/null
                return 1
            fi
        elif [[ "$message" != *ALREADY_ENABLED* ]]; then
            return 1
        fi
        firewalld_has_port "$zone" "$scope" "$port" || return 1
    done
}

# UFW 规则编号会随删除变化。只匹配完整的入站 UDP 规则及其独立注释。
ufw_port_numbers() {
    awk -v port="$1/udp" -v owner="${2:-}" '
        /^\[[ 0-9]+\]/ {
            number = $0
            sub(/\].*/, "", number)
            gsub(/[^0-9]/, "", number)
            rule = $0
            sub(/^\[[ 0-9]+\][[:space:]]*/, "", rule)
            comment = rule
            if (!sub(/^.*#[[:space:]]*/, "", comment)) comment = ""
            sub(/[[:space:]]+#.*/, "", rule)
            gsub(/[[:space:]]+/, " ", rule)
            sub(/ $/, "", rule)
            if ((owner == "" || owner == comment) &&
                (rule == port " ALLOW IN Anywhere" ||
                 rule == port " (v6) ALLOW IN Anywhere (v6)")) print number
        }
    '
}

open_ufw_port() {
    local port=${1//-/:} rules numbers record owner
    rules=$(LC_ALL=C ufw status numbered) || return 1
    if grep -qx 'Status: inactive' <<< "$rules"; then
        return 0
    fi
    grep -qx 'Status: active' <<< "$rules" || return 1
    numbers=$(ufw_port_numbers "$port" <<< "$rules") || return 1
    if [[ -n "$numbers" ]]; then
        log_info "UFW 已存在 UDP $1 放行规则。"
        return 0
    fi
    # 先记录唯一注释，安装中断后也可识别已写入的规则。
    record=$(mktemp "$HY2_HOST_STATE/ufw.$1.XXXXXX") || return 1
    owner="hy2-${record##*/}"
    LC_ALL=C ufw allow "$port/udp" comment "$owner" >/dev/null &&
        rules=$(LC_ALL=C ufw status numbered) &&
        numbers=$(ufw_port_numbers "$port" "$owner" <<< "$rules") &&
        [[ -n "$numbers" ]] || return 1
    log_success "UFW 防火墙已放行 UDP $1"
}

configure_firewall() {
    local port=$1 status=0
    if ! prepare_host_state; then
        log_err "无法创建主机状态目录，无法放行 UDP $port。" >&2
        return 1
    fi
    if command -v ufw &>/dev/null && ! open_ufw_port "$port"; then
        log_err "无法确认 UFW 已放行 UDP $port。" >&2
        status=1
    fi
    if (( ! firewall_interrupted )) && command -v firewall-cmd &>/dev/null &&
        systemctl is-active --quiet firewalld; then
        if open_firewalld_port "$port"; then
            log_success "Firewalld 防火墙已放行 UDP $port"
        else
            log_err "无法确认 Firewalld 已放行 UDP $port。" >&2
            status=1
        fi
    fi
    log_warn "提示：请在云服务商的安全组中放行 UDP $port。"
    (( status == 0 && ! firewall_interrupted ))
}

remove_ufw_port() {
    local record=$1 port=${2//-/:} owner=$3 rules numbers previous=""
    while true; do
        rules=$(LC_ALL=C ufw status numbered) && grep -qx 'Status: active' <<< "$rules" || return 1
        numbers=$(ufw_port_numbers "$port" "$owner" <<< "$rules") || return 1
        [[ -n "$numbers" ]] || break
        [[ "$numbers" != "$previous" ]] &&
            LC_ALL=C ufw --force delete "${numbers%%$'\n'*}" >/dev/null || return 1
        previous=$numbers
    done
    rm -f "$record"
}

restore_firewall() {
    local record zone scope port name token result status=0
    verify_host_state || return 1
    [[ -e "$HY2_HOST_STATE" || -L "$HY2_HOST_STATE" ]] || return 0
    for record in "$HY2_HOST_STATE"/firewalld.* "$HY2_HOST_STATE"/ufw.*; do
        [[ -e "$record" || -L "$record" ]] || continue
        if ! owned_regular_file "$record"; then
            status=1
            continue
        fi
        name=${record##*/}
        case "$name" in
            firewalld.*)
                IFS=. read -r _ zone scope port <<< "$name"
                if [[ ! "$zone" =~ ^[[:alnum:]_-]+$ || ! "$port" =~ ^[0-9]+(-[0-9]+)?$ ||
                    ( "$scope" != runtime && "$scope" != permanent ) ]]; then
                    status=1
                    continue
                fi
                result=0
                firewalld_has_port "$zone" "$scope" "$port" || result=$?
                if (( result == 0 )); then
                    firewalld_port "$zone" "$scope" remove "$port" >/dev/null || { status=1; continue; }
                    firewalld_has_port "$zone" "$scope" "$port" || result=$?
                fi
                if (( result == 1 )); then
                    rm -f "$record" || status=1
                else
                    status=1
                fi
                ;;
            ufw.*)
                IFS=. read -r _ port token <<< "$name"
                if [[ "$port" =~ ^[0-9]+(-[0-9]+)?$ && "$token" =~ ^[[:alnum:]]+$ ]]; then
                    remove_ufw_port "$record" "$port" "hy2-$name" || status=1
                else
                    status=1
                fi
                ;;
        esac
    done
    return "$status"
}

# Cron 只处理本脚本定义的任务，路径隐藏的禁用标记由 Cron 忽略。
maintain_cron_on_write() (
    local intent=${1:-preserve} cron_dir=/etc/cron.d
    local cron_file="$cron_dir/hysteria-maintenance" disabled="$cron_dir/.hysteria-maintenance-disabled"
    local job='0 3 * * 0 root /usr/local/bin/hy2 update'
    local legacy='0 3 * * 0 root journalctl --vacuum-time=3d &>/dev/null && /usr/local/bin/hy2 update &>/dev/null'
    local title='# Hysteria 2 自动化运维任务 (每周日凌晨 3 点检查内核升级)'
    local legacy_title='# Hysteria 2 自动化运维任务 (每周日凌晨 3 点执行日志清理与平滑升级)'
    local cron_path='PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
    local source=/dev/null stage match_status=0 enabled=1 fresh=0

    if [[ ( "$intent" == preserve || "$intent" == uninstall ) &&
        ! -e "$cron_file" && ! -L "$cron_file" ]]; then return 0; fi
    if ! acquire_hysteria_lock "$cron_dir"; then
        log_err "无法获取 Cron 任务锁。"
        return 1
    fi
    if [[ -L "$disabled" || ( -e "$disabled" && ! -f "$disabled" ) ||
        -L "$cron_file" || ( -e "$cron_file" && ! -f "$cron_file" ) ]]; then
        log_err "Cron 维护路径需要使用普通文件。"
        return 1
    fi
    if [[ "$intent" == disable ]] && ! : > "$disabled"; then
        log_err "无法记录 Cron 禁用状态。"
        return 1
    fi
    if [[ "$intent" == uninstall || ( "$intent" != enable && -e "$disabled" ) ]]; then enabled=0; fi
    if [[ -f "$cron_file" ]]; then
        source=$cron_file
        if [[ "$intent" != enable ]]; then
            local -a match_jobs=(-e "$legacy")
            if (( ! enabled )); then match_jobs+=(-e "$job"); fi
            grep -Fxq "${match_jobs[@]}" -- "$source" || match_status=$?
            if (( match_status == 1 )); then return 0; fi
            if (( match_status != 0 )); then
                log_err "无法读取 Cron 定时运维文件。"
                return 1
            fi
        fi
    elif [[ "$intent" == preserve ]] || (( ! enabled )); then
        return 0
    else
        fresh=1
    fi

    if ! stage=$(mktemp "$cron_dir/.hysteria-maintenance.XXXXXX"); then
        log_err "无法创建 Cron 定时运维暂存文件。"
        return 1
    fi
    trap 'rm -f -- "$stage"' EXIT
    if ! awk -v job="$job" -v legacy="$legacy" -v fresh="$fresh" -v enabled="$enabled" \
        -v title="$title" -v legacy_title="$legacy_title" -v cron_path="$cron_path" '
        BEGIN {
            if (fresh) {
                print title
                print cron_path
            }
        }
        enabled && $0 == legacy_title { print title; next }
        $0 == legacy || $0 == job { if (enabled && !written++) print job; next }
        { print }
        END { if (enabled && !written) print job }
    ' "$source" > "$stage"; then
        log_err "写入 Cron 定时运维失败。"
        return 1
    fi
    if (( ! enabled )); then
        match_status=0
        grep -Fxvq -e "$title" -e "$legacy_title" -e "$cron_path" -e '' -- "$stage" || match_status=$?
        if (( match_status == 1 )) && rm -f -- "$cron_file"; then return 0; fi
        if (( match_status != 0 )); then
            log_err "无法移除 Cron 定时运维任务。"
            return 1
        fi
    fi
    if ! chmod 644 "$stage" || ! mv -f -- "$stage" "$cron_file"; then
        log_err "写入 Cron 定时运维失败。"
        return 1
    fi
    if [[ "$intent" == enable ]] && ! rm -f -- "$disabled"; then
        log_err "无法清除 Cron 禁用标记。"
        return 1
    fi
    if (( enabled )); then
        log_success "已配置每周日凌晨 3 点检查内核升级的 Cron 任务。"
    fi
)

setup_cron_maintenance() {
    check_root
    local cron_choice
    echo -e "\n${CYAN}Cron 自动化运维配置:${NC}"
    echo -e " 1) 开启每周日凌晨 3 点检查内核升级"
    echo -e " 2) 关闭 Hysteria 2 定时运维任务"
    if ! read -rp "请选择操作 [默认: 1]: " cron_choice; then return 1; fi
    case "${cron_choice:-1}" in
        1) maintain_cron_on_write enable ;;
        2) maintain_cron_on_write disable && log_success "已关闭 Cron 定时运维。" ;;
        *) log_err "无效的 Cron 运维选项。"; return 1 ;;
    esac
}

configure_deployment_host() {
    local port=$1 cron_intent=$2 firewall_interrupted=0 status=0
    trap 'firewall_interrupted=1' HUP TERM
    configure_firewall "$port" || status=1
    if (( firewall_interrupted )) || ! maintain_cron_on_write "$cron_intent"; then
        status=$((status | 2))
    fi
    trap 'exit 1' HUP TERM
    return "$status"
}

# 始终在私有目录内写入回退状态。配置目录本身可能由 hysteria 用户持有。
enter_release_store() {
    local directory
    cd -P -- "$1" || return 1
    directory=$PWD/.hy2
    [[ ! -L "$directory" ]] && { [[ -d "$directory" ]] || mkdir -m 700 -- "$directory"; } &&
        cd -P -- "$directory" && [[ "$(pwd -P)" == "$directory" && -O . ]] || return 1
    [[ "$(owned_directory_mode "$directory")" =~ ^[0-7][0145][0145]$ ]] || return 1
    [[ ! -L releases ]] && { [[ -d releases ]] || mkdir -m 700 -- releases; } &&
        cd -P -- releases && [[ "$(pwd -P)" == "$directory/releases" && -O . ]] || return 1
    [[ "$(owned_directory_mode "$directory/releases")" == 700 ]]
}

read_release_checkpoint() {
    local checkpoint="$1.previous" stage
    owned_regular_file "$checkpoint" && stage=$(cat -- "$checkpoint") &&
        [[ "$stage" =~ ^\.release\.[[:alnum:]]{6}$ ]] || return 1
    if [[ -e "$stage" || -L "$stage" ]]; then
        [[ "$(owned_directory_mode "$stage")" == 700 ]] || return 1
    fi
    printf '%s\n' "$stage"
}

retire_release_checkpoint() (
    local mode=$1 stage=$2 file
    [[ "$(owned_directory_mode "$stage")" == 700 ]] || return 1
    local directory="$PWD/$stage"
    cd -P -- "$stage" && [[ "$PWD" == "$directory" ]] || return 1
    case "$mode" in
        systemd) set -- binary ;;
        docker) set -- image.id image.tar image.yml compose ;;
        *) return 1 ;;
    esac
    for file in "$@"; do
        if owned_regular_file "$file" && ! rm -f -- "$file"; then return 1; fi
    done
    cd -P -- .. && { rmdir -- "$directory" 2>/dev/null || :; }
)

systemd_kernel_running() {
    local state
    state=$(systemctl show -p ActiveState --value hysteria-server.service) || return 1
    case "$state" in
        active) printf 'true\n' ;;
        inactive|failed) printf 'false\n' ;;
        *) return 1 ;;
    esac
}

release_asset() {
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64 ;;
        i[3-6]86) arch=386 ;;
        aarch64|arm64) arch=arm64 ;;
        armv[5-8]*|armhf) arch=arm ;;
        loongarch64) arch=loong64 ;;
        ppc64le|riscv64|s390x) arch=$(uname -m) ;;
        mips64el) arch=mips64le ;;
        mipsel) arch=mipsle ;;
        *) return 1 ;;
    esac
    printf 'hysteria-linux-%s\n' "$arch"
}

compose_kernel_image() {
    local config image
    config=$(hysteria_compose "$@" config) || return 1
    image=$(awk '
        /^services:[[:space:]]*$/ { services=1; next }
        services && /^[^[:space:]]/ { exit }
        services && /^  hysteria:[[:space:]]*$/ { service=1; next }
        service && /^  [^[:space:]]/ { exit }
        service && /^    image:[[:space:]]+/ { print $2; exit }
    ' <<< "$config")
    image=${image%\"}
    image=${image#\"}
    image=${image%\'}
    image=${image#\'}
    [[ "$image" =~ ^[[:alnum:]][[:alnum:]_./:@-]*$ ]] || return 1
    printf '%s\n' "$image"
}

change_hysteria_version() {
    local operation=$1 config_dir=/etc/hysteria
    local mode=systemd stage="" previous="" changed=0 compose_changed=0
    local binary binary_tmp="" running old_version new_version
    local old_image new_image compose_file="$config_dir/docker-compose.yml" compose_tmp=""
    local project service labels configured_image compose_override config_device release_device
    local asset release version digest actual_digest
    local -a compose_args=()

    fail_kernel_change() {
        log_err "$1"
        exit 1
    }

    verify_systemd_kernel() {
        local expected_version=$1 pid
        [[ "$(systemd_kernel_running)" == "$running" &&
            "$(read_kernel_version "$binary" version)" == "$expected_version" ]] || return 1
        if [[ "$running" == true ]]; then
            pid=$(systemctl show -p MainPID --value hysteria-server.service) &&
                [[ "$pid" =~ ^[1-9][0-9]*$ ]] && cmp -s "$binary" "/proc/$pid/exe"
        fi
    }

    apply_docker_kernel() {
        local image=$1 expected_version=$2
        cat > "$compose_override" <<EOF || return 1
version: '3.8'
services:
  hysteria:
    image: "$image"
EOF
        if [[ "$running" == true ]]; then
            hysteria_compose "${compose_args[@]}" -f "$compose_override" up -d --no-build --force-recreate hysteria ||
                return 1
            sleep 2
        else
            hysteria_compose "${compose_args[@]}" -f "$compose_override" create --no-build --force-recreate hysteria ||
                return 1
        fi
        [[ "$(docker inspect -f '{{.Image}}' hysteria-server)" == "$image" &&
            "$(docker_container_running hysteria-server)" == "$running" &&
            "$(docker_kernel_version "$image" "$running")" == "$expected_version" ]]
    }

    # 由 EXIT trap 中的 finish_kernel_change 调用。
    # shellcheck disable=SC2329
    restore_original_kernel() {
        if [[ "$mode" == docker ]]; then
            if (( compose_changed )); then
                cp -p -- "$stage/compose" "$compose_tmp" &&
                    mv -f -- "$compose_tmp" "$compose_file" || return 1
            fi
            (( changed )) || return 0
            docker image inspect "$old_image" &>/dev/null ||
                docker image load -i "$stage/image.tar" || return 1
            apply_docker_kernel "$old_image" "$old_version"
        else
            if cmp -s "$stage/binary" "$binary" && verify_systemd_kernel "$old_version"; then
                return 0
            fi
            cp -p -- "$stage/binary" "$binary_tmp" && mv -f -- "$binary_tmp" "$binary" || return 1
            if [[ "$running" == true ]]; then
                systemctl restart hysteria-server.service || return 1
                sleep 2
            fi
            verify_systemd_kernel "$old_version"
        fi
    }

    # Bash 在 EXIT trap 中提交检查点，收到取消时先恢复旧内核。
    # shellcheck disable=SC2329
    finish_kernel_change() {
        local status=$? retained=0
        trap '' HUP INT TERM
        if (( status == 0 && changed )) && [[ "$operation" == update ]]; then
            if printf '%s\n' "$stage" > "$stage/checkpoint" &&
                mv -f -- "$stage/checkpoint" "$mode.previous"; then
                retained=1
                if [[ -n "$previous" ]]; then
                    retire_release_checkpoint "$mode" "$previous" ||
                        log_warn "无法清理旧内核检查点：$PWD/$previous"
                fi
            else
                log_err "无法提交内核回退检查点。"
                status=1
            fi
        fi
        if (( status != 0 && (changed || compose_changed) )); then
            if restore_original_kernel; then
                log_warn "已恢复原 Hysteria 2 内核 $old_version。"
            else
                retained=1
                log_err "恢复原内核失败，备份在 $PWD/$stage。"
            fi
        elif (( changed )); then
            log_success "Hysteria 2 内核版本已从 $old_version 切换为 $new_version。"
        fi
        if (( status == 0 && compose_changed )); then
            log_success "Compose 已使用 Hysteria 2 官方镜像 $HYSTERIA_DOCKER_IMAGE。"
        fi
        [[ -z "$binary_tmp" ]] || rm -f -- "$binary_tmp"
        [[ -z "$compose_tmp" ]] || rm -f -- "$compose_tmp"
        if (( ! retained )) && [[ -n "$stage" ]]; then
            rm -rf -- "$stage"
        fi
        exit "$status"
    }

    acquire_hysteria_lock "$config_dir" || fail_kernel_change "无法获取 Hysteria 配置锁。"
    umask 077
    enter_release_store "$config_dir" || fail_kernel_change "无法安全写入 Hysteria 内核回退目录。"
    if is_docker_mode; then
        mode=docker
    fi
    if [[ -e "$mode.previous" || -L "$mode.previous" ]]; then
        previous=$(read_release_checkpoint "$mode") && [[ -d "$previous" ]] ||
            fail_kernel_change "内核回退检查点无效。"
    elif [[ "$operation" == rollback ]]; then
        fail_kernel_change "没有可回退的 Hysteria 2 内核版本。"
    fi
    trap finish_kernel_change EXIT
    stage=$(mktemp -d .release.XXXXXX) || fail_kernel_change "无法创建内核暂存目录。"

    if [[ "$mode" == docker ]]; then
        labels='{{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}}'
        if ! version=$(docker inspect -f "$labels {{.Image}}" hysteria-server) ||
            ! running=$(docker_container_running hysteria-server); then
            fail_kernel_change "无法读取现有 Docker 容器。"
        fi
        read -r project service old_image <<< "$version"
        [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ && "$service" == hysteria &&
            "$old_image" =~ ^sha256:[0-9a-f]{64}$ ]] ||
            fail_kernel_change "无法确认现有 Docker 项目、镜像或运行状态。"
        compose_args=(-p "$project" -f "$compose_file")
        compose_override="$PWD/$stage/image.yml"
        old_version=$(docker_kernel_version "$old_image" "$running") ||
            fail_kernel_change "无法确认现有 Docker 内核版本。"
        if [[ "$operation" == update ]]; then
            configured_image=$(compose_kernel_image "${compose_args[@]}") ||
                fail_kernel_change "无法确认 Compose 中配置的 Hysteria 镜像。"
            case "$configured_image" in
                apernet/hysteria:latest|docker.io/apernet/hysteria:latest)
                    configured_image=$HYSTERIA_DOCKER_IMAGE
                    config_device=$(stat -c '%d' "$config_dir" 2>/dev/null || stat -f '%d' "$config_dir") &&
                        release_device=$(stat -c '%d' "$stage" 2>/dev/null || stat -f '%d' "$stage") &&
                        [[ "$config_device" == "$release_device" ]] ||
                        fail_kernel_change "Compose 配置与内核暂存目录无法原子替换。"
                    compose_tmp="$stage/compose.new"
                    cp -p -- "$compose_file" "$stage/compose" &&
                        cp -p -- "$compose_file" "$compose_tmp" &&
                        awk -v image="$HYSTERIA_DOCKER_IMAGE" '
                            /^[^[:space:]]/ { services=($0 ~ /^services:[[:space:]]*$/) }
                            /^  [^[:space:]]/ { hysteria=services && ($0 ~ /^  hysteria:[[:space:]]*$/) }
                            hysteria && /^    image: (docker\.io\/)?apernet\/hysteria:latest[[:space:]]*$/ {
                                $0="    image: " image
                                replacements++
                            }
                            { print }
                            END { if (replacements != 1) exit 1 }
                        ' "$stage/compose" > "$compose_tmp" &&
                        [[ -f "$compose_file" && ! -L "$compose_file" ]] &&
                        [[ "$(compose_kernel_image --project-directory "$config_dir" -p "$project" \
                            -f "$PWD/$compose_tmp")" == "$HYSTERIA_DOCKER_IMAGE" ]] ||
                        fail_kernel_change "无法安全迁移旧 Compose 镜像引用。"
                    ;;
            esac
            docker pull "$configured_image" || fail_kernel_change "无法取得 Compose 中指定的 Hysteria 镜像。"
            new_image=$(docker image inspect --format '{{.Id}}' "$configured_image") ||
                fail_kernel_change "无法确认候选 Docker 镜像 ID。"
        else
            owned_regular_file "$previous/image.id" && read -r new_image < "$previous/image.id" &&
                [[ "$new_image" =~ ^sha256:[0-9a-f]{64}$ ]] ||
                fail_kernel_change "Docker 内核回退镜像记录无效。"
            docker image inspect "$new_image" &>/dev/null ||
                { owned_regular_file "$previous/image.tar" && docker image load -i "$previous/image.tar"; } ||
                fail_kernel_change "无法载入回退镜像。"
        fi
        [[ "$new_image" =~ ^sha256:[0-9a-f]{64}$ ]] ||
            fail_kernel_change "候选 Docker 镜像 ID 无效。"
        new_version=$(docker_kernel_version "$new_image" false) ||
            fail_kernel_change "无法确认候选 Docker 内核版本。"
        if [[ "$new_image" == "$old_image" ]]; then
            [[ "$old_version" == "$new_version" ]] || fail_kernel_change "Docker 容器与本地镜像的版本不一致。"
            log_info "Hysteria 2 已运行所选镜像（$old_version）。"
        else
            [[ "$(docker_kernel_version "$old_image" false)" == "$old_version" ]] ||
                fail_kernel_change "原容器和镜像的内核版本不一致，无法安全回退。"
            if ! docker image save -o "$stage/image.tar" "$old_image" || [[ ! -s "$stage/image.tar" ]] ||
                ! printf '%s\n' "$old_image" > "$stage/image.id"; then
                fail_kernel_change "无法保存旧 Docker 镜像。"
            fi
            changed=1
            apply_docker_kernel "$new_image" "$new_version" ||
                fail_kernel_change "Docker 内核切换后镜像、版本或运行状态检查失败。"
        fi
        if [[ -n "$compose_tmp" ]]; then
            compose_changed=1
            mv -f -- "$compose_tmp" "$compose_file" ||
                fail_kernel_change "无法提交新的 Compose 镜像引用。"
        fi
    else
        if ! binary=$(systemd_hysteria_binary) || ! running=$(systemd_kernel_running) ||
            ! old_version=$(read_kernel_version "$binary" version) || ! verify_systemd_kernel "$old_version"; then
            fail_kernel_change "无法确认现有 Systemd 内核路径、版本或运行状态。"
        fi
        binary_tmp=$(mktemp "${binary%/*}/.hy2-kernel.XXXXXX") ||
            fail_kernel_change "无法在内核目录暂存候选二进制。"
        if [[ "$operation" == update ]]; then
            asset=$(release_asset) || fail_kernel_change "当前 CPU 架构没有可确认的官方 Hysteria 内核。"
            release=$(curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 \
                https://api.github.com/repos/apernet/hysteria/releases/latest) ||
                fail_kernel_change "无法获取 Hysteria 2 官方 Release。"
            version=$(jq -er '.tag_name' <<< "$release") &&
                [[ "$version" =~ ^app/v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
                fail_kernel_change "无法确认 Hysteria 2 官方 Release 版本，请检查 jq 是否可用。"
            version=${version#app/}
            if [[ "$version" == "$old_version" ]]; then
                log_info "Hysteria 2 已是当前官方版本（$old_version）。"
                exit 0
            fi
            digest=$(jq -er --arg name "$asset" '.assets[] | select(.name == $name) | .digest' <<< "$release") &&
                [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] ||
                fail_kernel_change "官方 Release 缺少此架构内核的 SHA-256 摘要。"
            if ! curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
                "https://github.com/apernet/hysteria/releases/download/app%2F$version/$asset" -o "$binary_tmp" ||
                ! actual_digest=$(sha256sum < "$binary_tmp") ||
                [[ "${actual_digest%% *}" != "${digest#sha256:}" ]] || ! chmod 755 "$binary_tmp"; then
                fail_kernel_change "官方 Hysteria 2 内核下载或摘要校验失败。"
            fi
            new_version=$(read_kernel_version "$binary_tmp" version) && [[ "$new_version" == "$version" ]] ||
                fail_kernel_change "候选二进制无法运行或与官方 Release 版本不一致。"
        else
            if ! owned_regular_file "$previous/binary" || ! cp -p -- "$previous/binary" "$binary_tmp" ||
                ! new_version=$(read_kernel_version "$binary_tmp" version); then
                fail_kernel_change "无法读取回退内核的版本。"
            fi
            if cmp -s "$binary" "$binary_tmp"; then
                log_info "Hysteria 2 已运行回退版本（$old_version）。"
                exit 0
            fi
        fi
        cp -p -- "$binary" "$stage/binary" || fail_kernel_change "无法保存旧内核。"
        changed=1
        mv -f -- "$binary_tmp" "$binary" || fail_kernel_change "无法安装候选内核。"
        if [[ "$running" == true ]]; then
            systemctl restart hysteria-server.service || fail_kernel_change "Systemd 服务重启失败。"
            sleep 2
        fi
        verify_systemd_kernel "$new_version" ||
            fail_kernel_change "Systemd 内核切换后二进制、版本或运行状态检查失败。"
    fi
    exit 0
}

update_hysteria_binary() {
    check_root
    maintain_cron_on_write || return 1
    run_config_update change_hysteria_version update
}

rollback_hysteria_binary() {
    check_root
    run_config_update change_hysteria_version rollback
}

download_management_script() {
    curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 \
        -H 'Cache-Control: no-cache, no-store' \
        "https://raw.githubusercontent.com/Ericsunsk/hysteria2-script/main/install.sh?v=$(date +%s)" -o "$1" &&
        bash -n "$1" && awk '
            NR == 1 && /^#!.*bash[[:space:]]*$/ { bash_script=1 }
            /^shortcut_register\(\)[[:space:]]*\{/ { shortcut=1 }
            /^case .* in[[:space:]]*$/ { entry=1 }
            NF { last=$0 }
            END { exit !(bash_script && shortcut && entry && last == "esac") }
        ' "$1" && chmod 755 "$1"
}

replace_management_script() {
    local lock_dir=/etc/hysteria path index attempted=0 directory
    local -a destinations=("$@") staged=()
    [[ -d "$lock_dir" ]] || lock_dir=/usr/local/bin
    if ! acquire_hysteria_lock "$lock_dir"; then
        log_err "无法获取管理脚本更新锁。"
        return 1
    fi

    # shellcheck disable=SC2329
    finish_script_update() {
        local status=$? index path directory
        trap '' HUP INT TERM
        for index in "${!staged[@]}"; do
            path=${destinations[index]}
            directory=${staged[index]}
            if (( status != 0 && index < attempted )); then
                if [[ -e "$directory/original" || -L "$directory/original" ]]; then
                    if ! mv -f -- "$directory/original" "$path"; then
                        log_err "无法恢复 $path，原文件保留在 $directory。"
                        continue
                    fi
                else
                    rm -f -- "$path" || log_err "无法移除新写入的 $path。"
                fi
            fi
            rm -rf -- "$directory"
        done
        exit "$status"
    }

    trap finish_script_update EXIT
    for path in "${destinations[@]}"; do
        if [[ -d "$path" ]] || ! directory=$(mktemp -d "${path%/*}/.hy2-script.XXXXXX"); then
            log_err "无法为 $path 创建管理脚本暂存目录。"
            exit 1
        fi
        staged+=("$directory")
        if [[ -e "$path" || -L "$path" ]] && ! cp -a -- "$path" "$directory/original"; then
            log_err "无法备份管理脚本 $path。"
            exit 1
        fi
    done

    if ! download_management_script "${staged[0]}/script"; then
        log_err "管理脚本下载失败或内容校验未通过。"
        exit 1
    fi
    for index in "${!staged[@]}"; do
        if (( index != 0 )) && ! cp -p -- "${staged[0]}/script" "${staged[index]}/script"; then
            log_err "无法暂存管理脚本 ${destinations[index]}。"
            exit 1
        fi
    done
    for index in "${!staged[@]}"; do
        attempted=$((index + 1))
        if ! mv -f -- "${staged[index]}/script" "${destinations[index]}"; then
            log_err "无法安装管理脚本 ${destinations[index]}。"
            exit 1
        fi
    done
    exit 0
}

# 升级管理脚本
update_script() {
    check_root
    maintain_cron_on_write || return 1
    local shortcut=/usr/local/bin/hy2 script_path shortcut_target
    local -a targets=()
    script_path=$(readlink -f -- "$0" 2>/dev/null)
    shortcut_target=$(readlink -f -- "$shortcut" 2>/dev/null)
    if [[ -f "$script_path" && "$script_path" != /proc/* && "$script_path" != /dev/fd/* ]]; then
        targets+=("$script_path")
    fi
    if [[ ${#targets[@]} -eq 0 || "$shortcut_target" != "$script_path" ]]; then
        targets+=("$shortcut")
    fi
    run_config_update replace_management_script "${targets[@]}" || return 1
    log_success "管理脚本已成功升级至 GitHub 最新版本！"
    exit 0
}

yaml_quote() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\t'/\\t}
    value=${value//$'\r'/\\r}
    value=${value//$'\n'/\\n}
    printf '"%s"' "$value"
}

uri_encode() {
    local LC_ALL=C value=$1 byte code i
    for ((i = 0; i < ${#value}; i++)); do
        byte=${value:i:1}
        case "$byte" in
            [a-zA-Z0-9._~-]) printf '%s' "$byte" ;;
            *) printf -v code '%d' "'$byte"; printf '%%%02X' "$((code & 255))" ;;
        esac
    done
}

# 暂存配置并在新实例运行检查通过后提交部署
deploy_hysteria2() {
    local mode=$1 cert_domain=$2 bandwidth_source=$3
    local port=$4 up_limit=$5 down_limit=$6 cron_intent=preserve host_status=0
    local image=$HYSTERIA_DOCKER_IMAGE file state old_docker_project old_docker_service

    # 保留在 run_config_update 的子进程作用域中，供 EXIT trap 恢复配置。
    config_dir=/etc/hysteria unit=hysteria-server.service
    compose_file=/etc/hysteria/docker-compose.yml
    unit_file=/etc/systemd/system/hysteria-server.service
    config_files=(config.yaml server.key server.crt docker-compose.yml)
    compose_args=(-f "$compose_file")
    work_dir="" backup="" directory_permissions=""
    old_docker_id="" old_docker_image="" old_docker_running=""
    old_unit_running=0 old_unit_enabled=""
    restore_docker=0 restore_systemd=0 starting=""
    files_changed=0 unit_changed=0 enablement_changed=0 deployment_committed=0

    fail_deployment() {
        log_err "$1"
        exit 1
    }

    # 由 EXIT trap 中的 finish_deployment 调用。
    # shellcheck disable=SC2329
    restore_old_docker() {
        local container_id running
        container_id=$(docker ps --all --quiet --filter 'name=^/hysteria-server$') || return 1
        if [[ "$container_id" == "$old_docker_id" ]]; then
            running=$(docker_container_running "$old_docker_id") || return 1
            if [[ "$running" == "$old_docker_running" ]]; then
                return 0
            fi
            if [[ "$old_docker_running" == false ]]; then
                docker stop "$old_docker_id"
                return $?
            fi
            docker start "$old_docker_id" || return 1
        elif [[ -z "$container_id" ]]; then
            docker image inspect "$old_docker_image" &>/dev/null || return 1
            local -a restore_args=("${compose_args[@]}" -f "$work_dir/rollback-image.yml")
            if [[ "$old_docker_running" == false ]]; then
                hysteria_compose "${restore_args[@]}" create || return 1
            else
                hysteria_compose "${restore_args[@]}" up -d || return 1
            fi
        else
            return 1
        fi
        if [[ "$old_docker_running" == true ]]; then
            sleep 2
        fi
        [[ "$(docker inspect -f '{{.Image}}' hysteria-server)" == "$old_docker_image" &&
            "$(docker_container_running hysteria-server)" == "$old_docker_running" ]]
    }

    systemd_load_state() {
        local load_state
        if ! load_state=$(systemctl show -p LoadState "$unit" 2>/dev/null); then
            [[ "$load_state" == LoadState=not-found ]] || return 1
        fi
        printf '%s\n' "${load_state#LoadState=}"
    }

    validate_systemd_candidate() {
        if hysteria check --help &>/dev/null; then
            sed -e "s|^  cert: $config_dir/server.crt$|  cert: $work_dir/server.crt|" \
                -e "s|^  key: $config_dir/server.key$|  key: $work_dir/server.key|" \
                "$work_dir/config.yaml" > "$work_dir/check.yaml" ||
                fail_deployment "无法写入 Hysteria 配置校验文件。"
            hysteria check -c "$work_dir/check.yaml" ||
                fail_deployment "候选 Hysteria 配置校验失败。"
        fi
    }

    # ShellCheck 无法识别 EXIT trap 对嵌套函数的调用。
    # shellcheck disable=SC2329
    finish_deployment() {
        local status=$? restored=1 files_restored=1 file
        trap '' HUP INT TERM
        [[ -n "$work_dir" ]] || return 0
        if (( status != 0 && ! deployment_committed )); then
            if [[ "$starting" == docker ]]; then
                hysteria_compose "${compose_args[@]}" down || restored=0
            fi
            if [[ "$starting" == systemd && "$(systemd_load_state)" != not-found ]]; then
                systemctl stop "$unit" || restored=0
            fi
            if (( enablement_changed )) &&
                [[ "$old_unit_enabled" != enabled && "$(systemd_load_state)" != not-found ]]; then
                systemctl disable "$unit" || restored=0
            fi
            if (( files_changed )); then
                for file in "${config_files[@]}"; do
                    if [[ -e "$backup/$file" || -L "$backup/$file" ]]; then
                        cp -a "$backup/$file" "$work_dir/$file.restore" &&
                            mv -f "$work_dir/$file.restore" "$config_dir/$file" || files_restored=0
                    else
                        rm -f "$config_dir/$file" || files_restored=0
                    fi
                done
                if [[ -n "$directory_permissions" ]]; then
                    chown "${directory_permissions% *}" "$config_dir" || files_restored=0
                    chmod "${directory_permissions#* }" "$config_dir" || files_restored=0
                fi
            fi
            if (( unit_changed )); then
                if [[ -e "$backup/$unit" || -L "$backup/$unit" ]]; then
                    rm -f "$unit_file" && cp -a "$backup/$unit" "$unit_file" || restored=0
                else
                    rm -f "$unit_file" || restored=0
                fi
                systemctl daemon-reload || restored=0
            fi
            if (( enablement_changed )); then
                case "$old_unit_enabled" in
                    enabled) systemctl enable "$unit" || restored=0 ;;
                    enabled-runtime) systemctl enable --runtime "$unit" || restored=0 ;;
                esac
            fi
            if (( ! files_restored )); then
                restored=0
            fi
            if (( files_restored && restore_systemd )) &&
                { (( files_changed )) || ! systemctl is-active --quiet "$unit"; }; then
                if systemctl start "$unit"; then
                    sleep 2
                    systemctl is-active --quiet "$unit" || restored=0
                else
                    restored=0
                fi
            fi
            if (( files_restored && restore_docker )); then
                restore_old_docker || restored=0
            fi
        fi
        if (( restored )); then
            rm -rf "$work_dir" || log_warn "无法清理部署暂存目录：$work_dir"
        else
            log_err "恢复原部署失败，备份已保留在 $backup"
        fi
    }

    mkdir -p "$config_dir" || fail_deployment "无法创建 Hysteria 配置目录。"
    acquire_hysteria_lock "$config_dir" || fail_deployment "无法获取部署锁，请检查是否已有部署正在运行。"
    if [[ ! -e "$config_dir/config.yaml" && ! -L "$config_dir/config.yaml" ]]; then
        cron_intent=initial-install
    fi
    if [[ "$bandwidth_source" == fallback ]]; then
        if [[ -e "$config_dir/config.yaml" || -L "$config_dir/config.yaml" ]]; then
            fail_deployment "测速失败，已保留现有配置。"
        fi
        log_warn "测速失败，使用默认带宽。"
    fi
    log_info "正在生成官方标准 Hysteria 2 配置文件 $config_dir/config.yaml..."
    trap finish_deployment EXIT
    work_dir=$(mktemp -d "$config_dir/.deploy.XXXXXX") || fail_deployment "无法创建部署暂存目录。"
    backup="$work_dir/backup"

    if [[ -n "$cert_domain" ]]; then
        log_info "正在生成 EC 自签名 TLS 证书..."
        if ! openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout "$work_dir/server.key" -out "$work_dir/server.crt" \
            -subj "/CN=$cert_domain" -days 36500 &>/dev/null ||
            [[ ! -s "$work_dir/server.key" || ! -s "$work_dir/server.crt" ]] ||
            ! chmod 644 "$work_dir/server.key" "$work_dir/server.crt"; then
            fail_deployment "无法生成自签名证书和私钥。"
        fi
    fi
    cat > "$work_dir/config.yaml" || fail_deployment "无法写入候选 Hysteria 配置。"

    if [[ "$mode" == 2 ]]; then
        install_docker_if_needed "$work_dir/install-docker.sh" || fail_deployment "无法安装或启动 Docker。"
        if ! cat > "$work_dir/docker-compose.yml" << EOF
version: '3.8'
services:
  hysteria:
    image: $image
    container_name: hysteria-server
    restart: always
    network_mode: host
    cap_add:
      - NET_ADMIN
    volumes:
      - /etc/hysteria:/etc/hysteria
    command: ["server", "-c", "/etc/hysteria/config.yaml"]
EOF
        then
            fail_deployment "无法写入候选 Docker Compose 配置。"
        fi
        hysteria_compose -f "$work_dir/docker-compose.yml" config --quiet ||
            fail_deployment "候选 Docker Compose 配置校验失败。"
        if docker image inspect "$image" &>/dev/null &&
            docker run --rm --network none --entrypoint hysteria "$image" check --help &>/dev/null; then
            docker run --rm --network none --entrypoint hysteria \
                -v "$work_dir:/etc/hysteria:ro" "$image" check -c /etc/hysteria/config.yaml ||
                fail_deployment "候选 Hysteria 配置校验失败。"
        fi
    fi

    if [[ "$mode" == 2 ]] || is_docker_mode; then
        old_docker_id=$(docker ps --all --quiet --filter 'name=^/hysteria-server$') ||
            fail_deployment "无法读取旧容器状态。"
        if [[ -n "$old_docker_id" ]]; then
            is_docker_mode || fail_deployment "已有同名容器，但当前部署缺少 Docker Compose 清单。"
            local inspect_format='{{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}}'
            if ! state=$(docker inspect -f "$inspect_format {{.Image}}" "$old_docker_id") ||
                ! old_docker_running=$(docker_container_running "$old_docker_id"); then
                fail_deployment "无法读取旧容器状态。"
            fi
            read -r old_docker_project old_docker_service old_docker_image <<< "$state"
            if [[ ! "$old_docker_project" =~ ^[a-z0-9][a-z0-9_-]*$ ||
                "$old_docker_service" != hysteria ||
                ! "$old_docker_image" =~ ^sha256:[0-9a-f]{64}$ ||
                -z "$old_docker_running" ]]; then
                fail_deployment "无法识别旧容器的 Compose 项目、镜像或运行状态。"
            fi
            compose_args=(-p "$old_docker_project" "${compose_args[@]}")
            if ! cat > "$work_dir/rollback-image.yml" << EOF
version: '3.8'
services:
  hysteria:
    image: "$old_docker_image"
EOF
            then
                fail_deployment "无法写入旧镜像的 Compose 覆盖清单。"
            fi
        fi
    fi
    state=$(systemd_load_state)
    if [[ -n "$state" && "$state" != not-found ]]; then
        if systemctl is-active --quiet "$unit"; then
            old_unit_running=1
        elif [[ $? != 3 ]]; then
            fail_deployment "无法读取旧 Systemd 服务状态。"
        fi
        old_unit_enabled=$(systemctl is-enabled "$unit" 2>/dev/null)
        [[ -n "$old_unit_enabled" ]] || fail_deployment "无法读取旧 Systemd 服务开机状态。"
    elif [[ -z "$state" && ( "$mode" != 2 || -e "$unit_file" ) ]]; then
        fail_deployment "无法连接 Systemd。"
    fi

    local installer_needed=0
    if [[ "$mode" != 2 ]]; then
        if [[ "$state" == not-found ]] || ! command -v hysteria &>/dev/null; then
            installer_needed=1
            curl -fsSL https://get.hy2.sh/ -o "$work_dir/install.sh" &&
                [[ -s "$work_dir/install.sh" ]] || fail_deployment "无法下载 Hysteria 2 官方安装脚本。"
        fi
        directory_permissions=$(stat -c '%u:%g %a' "$config_dir" 2>/dev/null ||
            stat -f '%u:%g %Lp' "$config_dir") || fail_deployment "无法读取 Hysteria 配置目录权限。"
    fi

    mkdir "$backup" || fail_deployment "无法创建备份目录。"
    for file in "${config_files[@]}"; do
        if [[ -d "$config_dir/$file" ]]; then
            fail_deployment "Hysteria 配置路径是目录：$config_dir/$file"
        fi
        if [[ -e "$config_dir/$file" || -L "$config_dir/$file" ]]; then
            cp -a "$config_dir/$file" "$backup/$file" || fail_deployment "无法备份 $file。"
        fi
    done
    if [[ -e "$unit_file" || -L "$unit_file" ]]; then
        cp -a "$unit_file" "$backup/$unit" || fail_deployment "无法备份 Systemd 服务单元。"
    fi

    if [[ "$mode" != 2 ]] && (( ! installer_needed )); then
        validate_systemd_candidate
    fi

    if [[ -n "$old_docker_id" ]]; then
        restore_docker=1
        hysteria_compose "${compose_args[@]}" down ||
            fail_deployment "无法清理旧的 Docker 容器，已中止切换。"
        state=$(docker ps --all --quiet --filter "id=$old_docker_id") ||
            fail_deployment "无法确认旧 Docker 容器已经移除。"
        [[ -z "$state" ]] || fail_deployment "旧 Docker 容器仍然存在，已中止切换。"
    fi
    if (( old_unit_running )); then
        restore_systemd=1
        systemctl stop "$unit" ||
            fail_deployment "无法停止旧的 Systemd 服务。"
    fi

    files_changed=1
    if [[ "$mode" != 2 ]]; then
        rm -f "$compose_file" || fail_deployment "无法移除旧的 Docker Compose 配置。"
    fi
    if (( installer_needed )); then
        unit_changed=1
        enablement_changed=1
        starting=systemd
        bash "$work_dir/install.sh" || fail_deployment "Hysteria 2 官方脚本安装失败。"
        validate_systemd_candidate
    fi

    for file in "${config_files[@]}"; do
        if [[ -f "$work_dir/$file" ]]; then
            if [[ "$mode" != 2 ]] && id hysteria &>/dev/null; then
                chown hysteria:hysteria "$work_dir/$file" || fail_deployment "无法设置 $file 的所有者。"
            fi
            mv -f "$work_dir/$file" "$config_dir/$file" || fail_deployment "无法部署 $file。"
        fi
    done

    if [[ "$mode" == 2 ]]; then
        starting=docker
        hysteria_compose "${compose_args[@]}" up -d --force-recreate ||
            fail_deployment "无法启动 Docker 版 Hysteria 2。"
        sleep 2
        [[ "$(docker_container_running hysteria-server)" == true ]] || fail_deployment "Docker 容器运行检查失败。"
        if [[ "$old_unit_enabled" == enabled || "$old_unit_enabled" == enabled-runtime ]]; then
            enablement_changed=1
            systemctl disable "$unit" || fail_deployment "无法关闭旧 Systemd 服务的开机启动。"
        fi
        log_success "Docker 版 Hysteria 2 容器已成功运行！"
    else
        if [[ -f "$unit_file" ]] && ! grep -q "CAP_NET_ADMIN" "$unit_file"; then
            unit_changed=1
            sed -i '/\[Service\]/a AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE\nLimitNOFILE=1048576\nMemoryMax=85%' \
                "$unit_file" || fail_deployment "无法配置 Systemd 服务单元。"
        fi
        if id hysteria &>/dev/null; then
            chown hysteria:hysteria "$config_dir" || fail_deployment "无法设置 Hysteria 配置目录的所有者。"
        fi
        chmod 755 "$config_dir" || fail_deployment "无法设置 Hysteria 配置目录权限。"
        systemctl daemon-reload || fail_deployment "无法重新加载 Systemd 服务单元。"
        starting=systemd
        systemctl restart "$unit" || fail_deployment "无法启动 Systemd Hysteria 2 服务。"
        sleep 2
        systemctl is-active --quiet "$unit" || fail_deployment "Systemd Hysteria 2 服务运行检查失败。"
        enablement_changed=1
        systemctl enable "$unit" || fail_deployment "无法开启 Systemd Hysteria 2 服务的开机启动。"
        log_success "Systemd Hysteria 2 服务已成功运行！"
    fi

    # 服务已验证并提交。主机设置失败仍显示当前部署的节点，配置锁持有至输出结束。
    deployment_committed=1
    configure_deployment_host "$port" "$cron_intent" || host_status=$?
    echo -e "\n${GREEN}====================================================${NC}"
    if (( host_status & 1 )); then
        echo -e "${YELLOW}      Hysteria 2 服务已启动，防火墙放行 UDP ${port} 未完成。${NC}"
    fi
    if (( host_status & 2 )); then
        echo -e "${YELLOW}      Hysteria 2 服务已启动，Cron 定时运维配置失败。${NC}"
    fi
    if (( host_status == 0 )); then
        echo -e "${GREEN}      🎉 Hysteria 2 官方深度调优部署完成！           ${NC}"
    fi
    echo -e "${GREEN}====================================================${NC}"
    echo -e "${CYAN}动态带宽限制       :${NC} 上行 ${up_limit} | 下行 ${down_limit}"
    echo -e "${CYAN}内网 ACL 防护      :${NC} 已启用 (自动拒绝内网与私有 IP 扫描)"
    show_node_info || return 1
    (( host_status == 0 ))
}

install_hysteria2() {
    check_root
    if ! install_dependencies; then
        log_err "基础依赖安装失败，已中止安装。"
        return 1
    fi
    if ! shortcut_register || [[ ! -f /usr/local/bin/hy2 || ! -x /usr/local/bin/hy2 ]]; then
        log_err "无法注册可执行的 hy2 快捷命令，已中止安装。"
        return 1
    fi

    echo -e "\n${PURPLE}====================================================${NC}"
    echo -e "${PURPLE}     Hysteria 2 服务端配置与智能部署                ${NC}"
    echo -e "${PURPLE}====================================================${NC}\n"

    # 0. 部署模式选择 (Systemd vs Docker Compose 容器)
    echo -e "${CYAN}请选择安装与运行模式 (Deployment Mode):${NC}"
    echo -e " 1) Systemd 本地部署 (性能极佳，适合大部分 VPS)"
    echo -e " 2) Docker Compose 容器化部署 (环境彻底隔离，全自动守护更新)"
    read -rp "请选择部署模式 [默认: 1]: " DEPLOY_MODE
    DEPLOY_MODE=${DEPLOY_MODE:-1}

    # 1. 证书模式选择 (自签证书 vs 内置 ACME 官方申请)
    echo -e "\n${CYAN}请选择 TLS 证书模式 (TLS Certificate Mode):${NC}"
    echo -e " 1) 自签名证书模式 (Self-Signed Cert, 免域名)"
    echo -e " 2) ACME 自动申请模式 (Let's Encrypt, 需真实域名)"
    read -rp "请选择证书模式 [默认: 1]: " CERT_MODE
    CERT_MODE=${CERT_MODE:-1}

    local domain_name="bing.com"
    local acme_email=""

    if [[ "$CERT_MODE" == "2" ]]; then
        while true; do
            read -rp "请输入解析到本机 IP 的真实域名: " domain_name
            local clean_d
            clean_d=$(validate_and_clean_domain "$domain_name")
            if [[ "$clean_d" == "ERR_EMPTY" ]]; then
                log_err "域名不能为空，请重新输入！"
            elif [[ "$clean_d" == "ERR_IP" ]]; then
                log_err "Let's Encrypt 证书申请不支持纯 IP 地址（${domain_name}），请输入关联解析的域名！"
            elif [[ "$clean_d" == "ERR_FORMAT" ]]; then
                log_err "域名格式不正确（${domain_name}），正确示例: sub.example.com，请重新输入！"
            else
                domain_name="$clean_d"
                log_success "域名格式校验通过: ${domain_name}"
                break
            fi
        done
        read -rp "请输入联系邮箱 (用于 Let's Encrypt 通知): " acme_email
        acme_email=${acme_email:-"admin@${domain_name}"}
    fi

    # 2. Salamander 混淆加密配置 (官方混淆抗 DPI)
    read -rp "是否开启 Hysteria 2 官方 Salamander QUIC 报文混淆加密？(y/N) [默认: n]: " ENABLE_OBFS
    ENABLE_OBFS=${ENABLE_OBFS:-"n"}
    local OBFS_PASS=""
    if [[ "$ENABLE_OBFS" =~ ^[Yy]$ ]]; then
        local default_obfs_pass
        default_obfs_pass=$(gen_random_pass)
        IFS= read -rp "请输入 Salamander 混淆密钥 [默认随机: ${default_obfs_pass}]: " OBFS_PASS
        OBFS_PASS=${OBFS_PASS:-$default_obfs_pass}
    fi

    # 智能协议栈识别与端口冲突检测避让
    local ip_stack
    ip_stack=$(detect_ip_stack)
    local listen_prefix=""
    if [[ "$ip_stack" == "dual" ]]; then
        listen_prefix=":" # 监听 [::]:port (双栈)
        log_info "检测到系统支持公网 IPv6，自动开启 IPv4/IPv6 双栈监听支持！"
    else
        listen_prefix="0.0.0.0:" # 仅指定 IPv4
        log_info "检测到系统单栈 IPv4 环境，配置 0.0.0.0 监听。"
    fi

    # 3. 端口模式选择 (单端口 vs 官方原生端口跳跃 Port Hopping)
    local default_p
    default_p=$(gen_random_port)
    default_p=$(get_free_port "$default_p")

    echo -e "\n${CYAN}请选择监听端口模式 (Port Listening Mode):${NC}"
    echo -e " 1) 标准单端口模式 (Single Port: ${default_p})"
    echo -e " 2) 官方原生端口跳跃模式 (Port Hopping: 10000-50000)"
    read -rp "请选择端口模式 [默认: 1]: " PORT_MODE
    PORT_MODE=${PORT_MODE:-1}

    local LISTEN_CONFIG=""
    local PORT_SHOW=""
    local HOP_RANGE=""

    if [[ "$PORT_MODE" == "2" ]]; then
        local hop_start=$((10000 + RANDOM % 20000))
        hop_start=$(get_free_port "$hop_start")
        local hop_end=$((hop_start + 10000))
        while true; do
            read -rp "请输入端口跳跃范围 [默认随机: ${hop_start}-${hop_end}]: " HOP_RANGE
            HOP_RANGE=${HOP_RANGE:-"${hop_start}-${hop_end}"}
            if [[ "$(validate_hop_range "$HOP_RANGE")" == "OK" ]]; then
                LISTEN_CONFIG="${listen_prefix}${HOP_RANGE}"
                PORT_SHOW="${HOP_RANGE}"
                break
            else
                log_err "端口跳跃范围格式不正确 (${HOP_RANGE})！正确格式示例: 10000-20000（必须 1-65535 且跨度 >= 5），请重新输入！"
            fi
        done
    else
        while true; do
            read -rp "请输入 Hysteria 2 监听端口 [默认随机可用端口: ${default_p}]: " PORT_INPUT
            PORT_INPUT=${PORT_INPUT:-$default_p}
            if [[ "$(validate_single_port "$PORT_INPUT")" == "OK" ]]; then
                PORT_INPUT=$(get_free_port "$PORT_INPUT")
                LISTEN_CONFIG="${listen_prefix}${PORT_INPUT}"
                PORT_SHOW="${PORT_INPUT}"
                break
            else
                log_err "端口号不正确 (${PORT_INPUT})！端口必须为 1-65535 之间的纯数字，请重新输入！"
            fi
        done
    fi

    # 4. 认证密码
    local default_pass
    default_pass=$(gen_random_pass)
    IFS= read -rp "请输入认证密码 [默认随机: ${default_pass}]: " PASSWORD
    PASSWORD=${PASSWORD:-$default_pass}

    # 5. 伪装网址
    read -rp "请输入 HTTP 伪装网址 [默认: https://bing.com]: " MASQ_URL
    MASQ_URL=${MASQ_URL:-"https://bing.com"}

    # 6. 网络实测
    read -rp "是否开启网络实测 + QUIC 动态接收窗口优化？(Y/n) [默认: Y]: " ENABLE_TUNE
    ENABLE_TUNE=${ENABLE_TUNE:-"Y"}

    local up_limit="200 mbps"
    local down_limit="500 mbps"
    local raw_down=500

    local tune_result bandwidth_source=default
    if [[ "$ENABLE_TUNE" =~ ^[Yy]$ ]] && tune_result=$(run_network_speedtest); then
        IFS=: read -r up_limit down_limit raw_down <<< "$tune_result"
        bandwidth_source=measured
    elif [[ "$ENABLE_TUNE" =~ ^[Yy]$ ]]; then
        bandwidth_source=fallback
    else
        log_info "使用默认带宽: 上行 ${up_limit} | 下行 ${down_limit}"
    fi

    # 动态计算 QUIC 4 项窗口参数
    local quic_wins
    quic_wins=$(calculate_dynamic_quic_windows "$raw_down")
    local init_str
    init_str=$(echo "$quic_wins" | cut -d: -f1)
    local max_str
    max_str=$(echo "$quic_wins" | cut -d: -f2)
    local init_cn
    init_cn=$(echo "$quic_wins" | cut -d: -f3)
    local max_cn
    max_cn=$(echo "$quic_wins" | cut -d: -f4)

    local obfs_yaml=""
    if [[ -n "$OBFS_PASS" ]]; then
        obfs_yaml="obfs:
  type: salamander
  salamander:
    password: $(yaml_quote "$OBFS_PASS")"
    fi

    local tls_yaml cert_domain=""
    if [[ "$CERT_MODE" == "2" ]]; then
        tls_yaml="acme:
  domains:
    - ${domain_name}
  email: $(yaml_quote "$acme_email")"
    else
        cert_domain="$domain_name"
        tls_yaml="tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key"
    fi

    run_config_update deploy_hysteria2 "$DEPLOY_MODE" "$cert_domain" "$bandwidth_source" \
        "$PORT_SHOW" "$up_limit" "$down_limit" << EOF
listen: ${LISTEN_CONFIG}

${tls_yaml}

auth:
  type: password
  password: $(yaml_quote "$PASSWORD")

${obfs_yaml}

masquerade:
  type: proxy
  proxy:
    url: $(yaml_quote "$MASQ_URL")
    rewriteHost: true

bandwidth:
  up: ${up_limit}
  down: ${down_limit}

quic:
  initStreamReceiveWindow: ${init_str}
  maxStreamReceiveWindow: ${max_str}
  initConnReceiveWindow: ${init_cn}
  maxConnReceiveWindow: ${max_cn}
  maxIdleTimeout: 30s
  keepAliveInterval: 10s
  disablePathMTUDiscovery: false

sniff:
  enable: true

acl:
  inline:
    - reject(10.0.0.0/8)
    - reject(172.16.0.0/12)
    - reject(192.168.0.0/16)
    - reject(127.0.0.0/8)
EOF
}

# 只编辑普通 YAML 块映射中的六个直属标量，保留其他内容及行尾注释。
write_tuned_config() {
    local source=$1 original final_newline=0
    shift
    if IFS= read -r -d '' original < "$source"; then
        log_err "配置文件包含 NUL 字节。" >&2
        return 1
    fi
    [[ "$original" != *$'\n' ]] || final_newline=1

    LC_ALL=C awk -v up="$1" -v down="$2" -v init_stream="$3" -v max_stream="$4" \
        -v init_conn="$5" -v max_conn="$6" -v final_newline="$final_newline" '
        function reject(message) {
            print message > "/dev/stderr"
            failed = 1
            exit 1
        }
        function check_line_value(value) {
            sub(/^ *(-[ \t]+)?/, "", value)
            sub(/^[A-Za-z0-9_-]+[ \t]*:([ \t]+|$)/, "", value)
            if (value ~ /^([[]|[{&*!?]|-[ \t])/ ||
                (value ~ /^"/ && value !~ /^"([^"\\]|\\.)*"([ \t]*|[ \t]+#.*)$/) ||
                (value ~ /^\047/ && value !~ /^\047([^\047]|\047\047)*\047([ \t]*|[ \t]+#.*)$/))
                reject("第 " NR " 行使用了不支持的 YAML 值格式。")
        }
        function tuned_line(tail,   prefix, value, quote, scalar, suffix) {
            match(tail, /^[ \t]+/)
            prefix = substr(line, 1, length(line) - length(tail) + RLENGTH)
            value = substr(tail, RLENGTH + 1)
            quote = substr(value, 1, 1)
            if (quote != "\"" && quote != "\047") quote = ""
            scalar = section == "bandwidth" ? "[0-9]+([.][0-9]+)?[ \t]*[A-Za-z]+" : "[0-9]+"
            if (++seen[field] != 1 || !match(value, "^" quote scalar quote))
                reject("第 " NR " 行的 " field " 重复或不是受支持的标量。")
            suffix = substr(value, RLENGTH + 1)
            if (suffix !~ /^([ \t]*|[ \t]+#.*)$/)
                reject("第 " NR " 行的 " field " 不是受支持的标量。")
            return prefix quote updates[field] quote suffix carriage_return
        }
        BEGIN {
            updates["bandwidth.up"] = up
            updates["bandwidth.down"] = down
            updates["quic.initStreamReceiveWindow"] = init_stream
            updates["quic.maxStreamReceiveWindow"] = max_stream
            updates["quic.initConnReceiveWindow"] = init_conn
            updates["quic.maxConnReceiveWindow"] = max_conn
        }
        {
            line = $0
            carriage_return = sub(/\r$/, "", line) ? "\r" : ""
            match(line, /^ */)
            indent = RLENGTH
            if (line !~ /^[ \t]*(#|$)/) check_line_value(line)
            if (line !~ /^[ \t]*(#|$)/ && (indent == 0 || section != "")) {
                if (indent > 0 && child_indent && indent > child_indent) {
                    if (target) reject("第 " NR " 行的 " field " 使用了多行值。")
                } else {
                    entry = substr(line, indent + 1)
                    if (entry !~ /^[A-Za-z0-9_-]+[ \t]*:([ \t]|$)/)
                        reject("第 " NR " 行使用了不支持的 YAML 键格式。")
                    colon = index(entry, ":")
                    key = substr(entry, 1, colon - 1)
                    sub(/[ \t]+$/, "", key)
                    tail = substr(entry, colon + 1)
                    if (indent == 0) {
                        section = ""
                        child_indent = 0
                        target = 0
                        if (key == "bandwidth" || key == "quic") {
                            if (++sections[key] != 1 || tail !~ /^([ \t]*|[ \t]+#.*)$/)
                                reject("第 " NR " 行有重复的 " key " 段或使用了不支持的格式。")
                            section = key
                        }
                    } else {
                        if (child_indent && indent != child_indent)
                            reject("第 " NR " 行的 " section " 字段缩进不一致。")
                        child_indent = indent
                        field = section "." key
                        target = (field in updates)
                        if (target) $0 = tuned_line(tail)
                    }
                }
            }
            printf "%s%s", (NR > 1 ? "\n" : ""), $0
        }
        END {
            if (failed) exit 1
            for (field in updates)
                if (!(field in seen)) reject("缺少配置字段 " field "。")
            if (final_newline) printf "\n"
        }
    ' "$source"
}

# 独立运行网络优化与配置更新 (带平滑热重载)
tune_existing_config() {
    check_root
    # 保留在 run_config_update 的子进程作用域中，供 EXIT trap 恢复配置。
    config_dir=/etc/hysteria unit=hysteria-server.service
    config_file="$config_dir/config.yaml" compose_file="$config_dir/docker-compose.yml"
    work_dir="" candidate="" backup="" old_running="" compose_project=""
    docker_mode=0 installing=0 service_touched=0

    # 通过 EXIT trap 进入回滚。
    # shellcheck disable=SC2329
    restore_tuned_service() {
        if (( docker_mode )); then
            if [[ "$old_running" == true ]]; then
                hysteria_compose -p "$compose_project" -f "$compose_file" restart hysteria || return 1
            else
                hysteria_compose -p "$compose_project" -f "$compose_file" stop hysteria || return 1
            fi
        elif [[ "$old_running" == true ]]; then
            systemctl restart "$unit" || return 1
        else
            systemctl stop "$unit" || return 1
        fi
        sleep 2
        [[ "$(hysteria_service_state "$docker_mode")" == "$old_running" ]]
    }

    # shellcheck disable=SC2329
    finish_tune() {
        local status=$?
        trap '' HUP INT TERM
        [[ -n "$work_dir" ]] || return 0
        if (( status != 0 && installing )) && [[ ! -e "$candidate" ]]; then
            log_warn "正在恢复调优前的 Hysteria 配置与服务状态。"
            if ! cp -p "$backup" "$candidate" || ! mv -f "$candidate" "$config_file" ||
                { (( service_touched )) && ! restore_tuned_service; }; then
                log_err "恢复原配置或服务失败，备份已保留在 $backup"
                return
            fi
        fi
        rm -rf "$work_dir" || log_warn "无法清理调优暂存目录 $work_dir"
    }

    if [[ ! -d "$config_dir" ]]; then
        log_err "未找到 Hysteria 配置目录 $config_dir，请先安装！"
        return 1
    fi
    if ! acquire_hysteria_lock "$config_dir"; then
        log_err "无法获取部署锁，请检查是否已有部署或调优正在运行。"
        return 1
    fi
    if [[ ! -f "$config_file" || -L "$config_file" ]]; then
        log_err "调优需要普通 Hysteria 配置文件 $config_file"
        return 1
    fi

    local tune_result tuned_u tuned_d raw_d
    if ! tune_result=$(run_network_speedtest); then
        log_err "测速失败，已保留原调优配置。"
        return 1
    fi
    IFS=: read -r tuned_u tuned_d raw_d <<< "$tune_result"

    local quic_wins init_str max_str init_cn max_cn
    if ! quic_wins=$(calculate_dynamic_quic_windows "$raw_d") ||
        [[ ! "$quic_wins" =~ ^[0-9]+:[0-9]+:[0-9]+:[0-9]+$ ]]; then
        log_err "无法计算 QUIC 窗口，已中止调优。"
        return 1
    fi
    IFS=: read -r init_str max_str init_cn max_cn <<< "$quic_wins"

    log_info "正在根据测速结果重新计算并更新 $config_file..."
    log_info "动态带宽: 上行 ${tuned_u} / 下行 ${tuned_d}"
    log_info "QUIC 窗口: initStream=${init_str} maxStream=${max_str} initConn=${init_cn} maxConn=${max_cn}"

    trap finish_tune EXIT
    if ! work_dir=$(mktemp -d "$config_dir/.tune.XXXXXX"); then
        log_err "无法创建调优暂存目录。"
        return 1
    fi
    candidate="$work_dir/config.yaml"
    backup="$work_dir/config.yaml.bak"

    if ! cp -p "$config_file" "$backup" || ! cp -p "$backup" "$candidate" ||
        ! write_tuned_config "$backup" "$tuned_u" "$tuned_d" "$init_str" "$max_str" \
            "$init_cn" "$max_cn" > "$candidate"; then
        log_err "无法暂存调优后的 Hysteria 配置。"
        return 1
    fi

    if is_docker_mode; then
        docker_mode=1
        if ! compose_project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' hysteria-server) ||
            [[ ! "$compose_project" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
            log_err "无法识别运行 Hysteria 容器的 Docker Compose 项目。"
            return 1
        fi
    fi
    if ! old_running=$(hysteria_service_state "$docker_mode"); then
        log_err "无法读取调优前的 Hysteria 服务状态。"
        return 1
    fi
    if (( docker_mode )) && [[ "$old_running" == true ]] &&
        docker exec hysteria-server hysteria check --help &>/dev/null; then
        if ! docker exec hysteria-server hysteria check -c "$candidate" &>/dev/null; then
            log_err "候选 Hysteria 配置校验失败。"
            return 1
        fi
    elif command -v hysteria &>/dev/null && hysteria check --help &>/dev/null; then
        if ! hysteria check -c "$candidate" &>/dev/null; then
            log_err "候选 Hysteria 配置校验失败。"
            return 1
        fi
    fi

    installing=1
    if ! mv -f "$candidate" "$config_file"; then
        log_err "无法安装调优后的 Hysteria 配置。"
        return 1
    fi
    service_touched=1
    if (( docker_mode )); then
        if ! hysteria_compose -p "$compose_project" -f "$compose_file" restart hysteria; then
            log_err "Docker Compose 重启失败。"
            return 1
        fi
    elif ! systemctl reload "$unit" 2>/dev/null && ! systemctl restart "$unit"; then
        log_err "Systemd 重载及重启 Hysteria 失败。"
        return 1
    fi
    sleep 2
    if [[ "$(hysteria_service_state "$docker_mode")" != true ]]; then
        log_err "调优后的 Hysteria 服务运行检查失败。"
        return 1
    fi
    log_success "网络跑分优化完成！已应用配置更新。"
    log_info "已更新动态带宽: 上行 ${tuned_u} / 下行 ${tuned_d}"
}

# 只输出检查结果，避免配置解析器或 OpenSSL 的错误泄露凭据。
maintenance_data() {
    python3 -I - "$@" <<'PY'
import io
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import zipfile
from datetime import datetime, timezone


class InvalidMaintenanceData(Exception):
    pass


MAX_FILE = 8 * 1024 * 1024
CONFIG_NAME = "config.yaml"
CERT_NAMES = ("server.crt", "server.key")
BACKUP_FORMAT = b"hy2-backup-v1"


def read_file(path, allow_symlink=False, limit=MAX_FILE):
    flags = os.O_RDONLY | os.O_NONBLOCK
    if not allow_symlink:
        flags |= os.O_NOFOLLOW
    with os.fdopen(os.open(path, flags), "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise InvalidMaintenanceData("需要普通配置、证书或备份文件。")
        data = stream.read(limit + 1)
    if not data or len(data) > limit:
        raise InvalidMaintenanceData("配置、证书或备份文件为空或超出大小限制。")
    return data


def scalar(value):
    value = value.strip()
    quoted = re.fullmatch(r"""("(?:\\.|[^"\\])*"|'(?:''|[^'])*')\s*(?:#.*)?""", value)
    if quoted:
        value = quoted[1]
        return json.loads(value) if value[0] == '"' else value[1:-1].replace("''", "'")
    return re.split(r"\s+#", value, maxsplit=1)[0] if not value.startswith("#") else ""


def flow_items(value):
    start = 0
    closing = []
    tokens = r""""(?:\\.|[^"\\])*"|'(?:''|[^'])*'|[][{},'\"]"""
    for match in re.finditer(tokens, value):
        token = match[0]
        if token in ("[", "{"):
            closing.append("]" if token == "[" else "}")
        elif token in ("]", "}"):
            if not closing or closing.pop() != token:
                raise InvalidMaintenanceData("无法识别内联 TLS 或 ACME 配置。")
        elif token in ('"', "'"):
            raise InvalidMaintenanceData("无法识别内联 TLS 或 ACME 配置。")
        elif token == "," and not closing:
            yield value[start:match.start()]
            start = match.end()
    if closing:
        raise InvalidMaintenanceData("无法识别内联 TLS 或 ACME 配置。")
    if value[start:].strip():
        yield value[start:]


def flow_mapping(value):
    if not (value.startswith("{") and value.endswith("}")):
        return value
    result = {}
    for part in flow_items(value[1:-1]):
        name, colon, data = part.strip().partition(":")
        name = scalar(name)
        if not colon or not name or name in result:
            raise InvalidMaintenanceData("无法识别内联 TLS 或 ACME 配置。")
        result[name] = field_value(name, data)
    return result


def field_value(name, raw):
    value = scalar(raw)
    if name == "domains" and raw.lstrip().startswith("["):
        if not value.endswith("]"):
            raise InvalidMaintenanceData("无法识别内联 ACME 域名列表。")
        return [scalar(item) for item in flow_items(value[1:-1])]
    if name == "salamander" and raw.lstrip().startswith("{"):
        return flow_mapping(value)
    return value


def config_sections(data):
    source = data.decode("utf-8-sig")
    if source.lstrip().startswith("{"):
        config = json.loads(source)
        if not isinstance(config, dict):
            raise InvalidMaintenanceData("未能识别 Hysteria 配置映射。")
        return config
    sections = {}
    current = None
    section_indent = None
    field = None
    mappings = ("tls", "acme", "auth", "obfs")
    for line in source.splitlines():
        if not line.strip() or line.lstrip().startswith("#") or line in ("---", "..."):
            continue
        indent = len(line) - len(line.lstrip(" "))
        mapping = re.fullmatch(r"""([A-Za-z][\w-]*|"[\w-]+"|'[\w-]+'):\s*(.*)""", line.strip())
        if indent == 0 and mapping:
            current, value = scalar(mapping[1]), scalar(mapping[2])
            if current in sections:
                raise InvalidMaintenanceData("配置中有重复的顶层项。")
            sections[current] = (flow_mapping(value) if current in mappings else value) or {}
            section_indent = None
            field = None
        elif indent == 0 and not line.startswith("- "):
            raise InvalidMaintenanceData("未能识别常规 YAML 配置。")
        elif mapping and current in mappings and isinstance(sections[current], dict):
            if section_indent is None:
                section_indent = indent
            name = scalar(mapping[1])
            if indent == section_indent:
                field = name
                value = field_value(name, mapping[2])
                if name in sections[current]:
                    raise InvalidMaintenanceData("Hysteria 配置中有重复项。")
                if value == "" and current == "acme" and name == "domains":
                    value = []
                if value == "" and current == "obfs" and name == "salamander":
                    value = {}
                sections[current][name] = value
            elif current == "obfs" and field == "salamander" and name == "password":
                salamander = sections[current][field]
                if isinstance(salamander, dict):
                    salamander[name] = scalar(mapping[2])
        elif current == "acme" and field == "domains" and line.lstrip().startswith("- "):
            domains = sections[current][field]
            if isinstance(domains, list):
                domains.append(scalar(line.lstrip()[2:]))
    return sections


def acme_domains(acme):
    domains = acme.get("domains") if isinstance(acme, dict) else None
    if isinstance(domains, list) and all(
        isinstance(domain, str) and re.fullmatch(r"[\w.*-]+", domain) for domain in domains
    ):
        return domains
    return []


def listen_ports(config):
    listen = config.get("listen", ":443")
    if not isinstance(listen, str) or ":" not in listen:
        raise InvalidMaintenanceData("无法识别 UDP 监听配置。")
    ports = listen.rsplit(":", 1)[1]
    for interval in ports.split(","):
        if not re.fullmatch(r"\d{1,5}(-\d{1,5})?", interval):
            raise InvalidMaintenanceData("UDP 端口格式无效。")
        bounds = [int(port) for port in interval.split("-")]
        if not 1 <= bounds[0] <= bounds[-1] <= 65535:
            raise InvalidMaintenanceData("UDP 端口或端口范围无效。")
    return ports


def describe_node(config):
    ports = listen_ports(config)
    auth, obfs = config.get("auth"), config.get("obfs")
    password = auth.get("password") if isinstance(auth, dict) else None
    salamander = obfs.get("salamander") if isinstance(obfs, dict) else None
    obfs_password = salamander.get("password", "") if isinstance(salamander, dict) else ""
    domains = acme_domains(config.get("acme"))
    fields = (ports, password, obfs_password, domains[0] if domains else "")
    if "," in ports or not password or ("acme" in config and not domains) or any(
        not isinstance(value, str) or "\x00" in value for value in fields
    ):
        raise InvalidMaintenanceData("无法从配置生成单端口或单端口范围的节点信息。")
    sys.stdout.buffer.write(("\x00".join(fields) + "\x00").encode("utf-8"))


def config_tls(data):
    config = config_sections(data)
    if not isinstance(config, dict) or not config:
        raise InvalidMaintenanceData("未能识别常规 YAML 配置。")
    listen_ports(config)
    tls, acme = config.get("tls"), config.get("acme")
    if tls is None and acme_domains(acme):
        return None
    if acme is not None or not isinstance(tls, dict):
        raise InvalidMaintenanceData("需要可识别的 TLS 证书对或 ACME 域名配置。")
    paths = [tls.get(name) for name in ("cert", "key")]
    if any(not isinstance(path, str) or not path or "\x00" in path for path in paths):
        raise InvalidMaintenanceData("TLS 配置需要证书和私钥路径。")
    return paths


def verify_tls(cert, key):
    def openssl(data, *args):
        return subprocess.run(
            ["openssl", *args], input=data, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, check=True, timeout=5,
        ).stdout

    try:
        openssl(cert, "x509", "-noout", "-checkend", "0")
        cert_key = openssl(cert, "x509", "-pubkey", "-noout")
        private_key = openssl(key, "pkey", "-pubout", "-passin", "pass:")
        if not cert_key or cert_key != private_key:
            raise InvalidMaintenanceData("TLS 证书与私钥不匹配。")
    except (OSError, subprocess.SubprocessError):
        raise InvalidMaintenanceData("TLS 证书已过期、格式无效或无法读取私钥。") from None


def tls_paths(data, config_dir):
    paths = config_tls(data)
    if paths is None:
        return None, False
    paths = [os.path.abspath(os.path.join(config_dir, path)) for path in paths]
    managed = tuple(os.path.join(config_dir, name) for name in CERT_NAMES)
    if any(path in managed for path in paths) and tuple(paths) != managed:
        raise InvalidMaintenanceData("受管 TLS 证书和私钥需要成对使用。")
    return paths, tuple(paths) == managed


def check_config(files, config_dir):
    paths, managed = tls_paths(files[CONFIG_NAME], config_dir)
    if paths is None:
        print("ACME 域名配置通过静态检查。证书缓存及签发状态由内核管理。")
        return
    if all(name in files for name in CERT_NAMES):
        cert, key = [files[name] for name in CERT_NAMES]
    else:
        cert, key = [read_file(path, allow_symlink=not managed) for path in paths]
    verify_tls(cert, key)
    print("TLS 证书与私钥匹配，证书尚未过期。")


def create_backup(files, config_dir, default_dir, destination):
    paths, managed = tls_paths(files[CONFIG_NAME], config_dir)
    if managed:
        files.update((name, read_file(path)) for name, path in zip(CERT_NAMES, paths))
    if destination:
        if destination.endswith(os.sep) or os.path.basename(destination) in (".", ".."):
            raise InvalidMaintenanceData("备份目标必须是文件路径。")
        requested = os.path.abspath(destination)
        directory, filename = os.path.split(requested)
        directory = os.path.realpath(directory)
        destination = os.path.join(directory, filename)
        for path, root in ((requested, config_dir), (destination, os.path.realpath(config_dir))):
            entry = os.path.relpath(path, root).split(os.sep, 1)[0]
            if entry in (CONFIG_NAME, *CERT_NAMES, "docker-compose.yml", ".hy2") or entry.startswith(
                (".deploy.", ".tune.", ".restore.")
            ):
                raise InvalidMaintenanceData("备份目标不能占用 Hysteria 受管文件或状态路径。")
    else:
        directory = default_dir
        os.makedirs(directory, mode=0o700, exist_ok=True)
        info = os.lstat(directory)
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o077:
            raise InvalidMaintenanceData("默认备份目录需属于当前用户且仅所有者可访问。")
        filename = datetime.now(timezone.utc).strftime("hy2-%Y%m%dT%H%M%S%fZ.zip")
        destination = os.path.join(directory, filename)

    fd, temporary = tempfile.mkstemp(prefix=".hy2-backup-", dir=directory)
    try:
        with os.fdopen(fd, "wb") as output:
            with zipfile.ZipFile(output, "w") as archive:
                archive.comment = BACKUP_FORMAT
                for name, data in files.items():
                    entry = zipfile.ZipInfo(name)
                    entry.external_attr = (stat.S_IFREG | 0o600) << 16
                    archive.writestr(entry, data)
            output.flush()
            os.fsync(output.fileno())
        try:
            os.link(temporary, destination)
        except FileExistsError:
            raise InvalidMaintenanceData("备份目标已存在，原文件已保留。") from None
    finally:
        os.unlink(temporary)
    print("备份已保存到 " + repr(destination))
    if paths is None:
        print("ACME 备份包含声明配置。证书缓存由内核管理。")
    elif not managed:
        print("外部 TLS 证书和私钥留在原路径，恢复时需要原证书对。")


def stage_restore(config_dir, source, stage):
    blob = read_file(source, limit=3 * MAX_FILE + 4096)
    allowed = {CONFIG_NAME, *CERT_NAMES}
    with zipfile.ZipFile(io.BytesIO(blob)) as archive:
        files = {}
        if archive.comment != BACKUP_FORMAT:
            raise InvalidMaintenanceData("无法识别 hy2 备份格式。")
        for entry in archive.infolist():
            name = entry.filename
            if (
                name not in allowed or name != entry.orig_filename or name in files
                or stat.S_IFMT(entry.external_attr >> 16) != stat.S_IFREG
                or entry.compress_type != zipfile.ZIP_STORED
                or not 0 < entry.file_size <= MAX_FILE
            ):
                raise InvalidMaintenanceData("备份包含意外路径、重复文件或异常文件类型。")
            files[name] = archive.read(entry)
    if CONFIG_NAME not in files:
        raise InvalidMaintenanceData("备份缺少 Hysteria 配置文件。")
    _, managed = tls_paths(files[CONFIG_NAME], config_dir)
    if set(files) != (allowed if managed else {CONFIG_NAME}):
        raise InvalidMaintenanceData("备份内容与配置引用的证书范围不一致。")
    check_config(files, config_dir)

    directory_owner = os.stat(config_dir)
    for name, data in files.items():
        live = os.path.join(config_dir, name)
        info = os.lstat(live) if os.path.lexists(live) else None
        if info and not stat.S_ISREG(info.st_mode):
            raise InvalidMaintenanceData("恢复目标已有符号链接或其他非普通文件。")
        owner = info or directory_owner
        mode = 0o600 | (info.st_mode & 0o040 if info else 0)
        with open(os.path.join(stage, name), "xb") as output:
            if (owner.st_uid, owner.st_gid) != (os.geteuid(), os.getegid()):
                os.fchown(output.fileno(), owner.st_uid, owner.st_gid)
            os.fchmod(output.fileno(), mode)
            output.write(data)
            output.flush()
            os.fsync(output.fileno())


try:
    action, config_dir = sys.argv[1:3]
    if action != "node" and os.path.islink(config_dir):
        raise InvalidMaintenanceData("Hysteria 配置目录不能是符号链接。")
    if action == "restore":
        stage_restore(config_dir, *sys.argv[3:])
    else:
        files = {CONFIG_NAME: read_file(os.path.join(config_dir, CONFIG_NAME), allow_symlink=action == "node")}
        if action == "node":
            describe_node(config_sections(files[CONFIG_NAME]))
        elif action == "check":
            check_config(files, config_dir)
        else:
            create_backup(files, config_dir, *sys.argv[3:])
except InvalidMaintenanceData as error:
    print(str(error), file=sys.stderr)
    sys.exit(1)
except (OSError, ValueError, TypeError, zipfile.BadZipFile, RuntimeError):
    print("无法读取或识别 Hysteria 配置、证书或备份。", file=sys.stderr)
    sys.exit(1)
PY
}

hysteria_service_state() {
    local docker_mode=$1 status=0
    if (( docker_mode )); then
        docker_container_running hysteria-server
    else
        systemctl is-active --quiet hysteria-server.service 2>/dev/null || status=$?
        case "$status" in
            0) printf 'true\n' ;;
            3) printf 'false\n' ;;
            *) return 1 ;;
        esac
    fi
}

maintenance_kernel_check() {
    local config_file=$1
    shift
    if ! "$@" check --help &>/dev/null; then
        log_info "内核未提供可用的 check 子命令，采用常规配置和 TLS 静态检查。"
    elif "$@" check -c "$config_file" &>/dev/null; then
        log_success "内核配置检查通过。"
    else
        log_err "内核配置检查失败。"
        return 1
    fi
}

doctor_hysteria() {
    if [[ $# -ne 0 ]]; then
        log_err "用法：hy2 doctor"
        return 1
    fi
    local config_dir=/etc/hysteria docker_mode=0 dependency state version status=0 have_python=1 binary
    local -a kernel=()
    if is_docker_mode; then
        docker_mode=1
        kernel=(docker exec hysteria-server hysteria)
        log_info "部署方式：Docker"
    else
        log_info "部署方式：Systemd"
        if binary=$(systemd_hysteria_binary); then
            kernel=("$binary")
        else
            log_err "无法确认 Systemd 服务的 Hysteria 内核。"
            status=1
        fi
    fi
    for dependency in python3 openssl flock; do
        if ! command -v "$dependency" &>/dev/null; then
            log_err "缺少维护依赖 $dependency。"
            status=1
            if [[ "$dependency" == python3 ]]; then have_python=0; fi
        fi
    done
    if state=$(hysteria_service_state "$docker_mode"); then
        if [[ "$state" == true ]]; then
            log_success "Hysteria 服务正在运行。"
        else
            log_err "Hysteria 服务已停止。"
            status=1
        fi
    else
        log_err "无法读取 Hysteria 服务状态，请检查当前服务管理器和依赖。"
        status=1
    fi
    if (( ${#kernel[@]} )); then
        if version=$(read_kernel_version "${kernel[@]}" version); then
            log_info "Version: $version"
        else
            log_err "无法读取 Hysteria 内核版本。"
            status=1
        fi
    fi
    if (( have_python )) && maintenance_data check "$config_dir"; then
        if [[ -n "$version" ]]; then
            maintenance_kernel_check "$config_dir/config.yaml" "${kernel[@]}" || status=1
        fi
    else
        status=1
    fi
    log_info "诊断检查本机运行状态，不测试远程 QUIC 连通性。"
    return "$status"
}

maintenance_lock() {
    if [[ ! -d "$1" || -L "$1" ]]; then
        log_err "需要已安装的 Hysteria 配置目录，目录不能是符号链接。"
        return 1
    fi
    if ! acquire_hysteria_lock "$1"; then
        log_err "无法获取 Hysteria 配置锁，请检查 flock 和正在运行的维护任务。"
        return 1
    fi
}

backup_hysteria() {
    if [[ $# -gt 1 || ( $# -eq 1 && -z "$1" ) ]]; then
        log_err "用法：hy2 backup [备份文件]，默认保存在 /var/backups/hysteria"
        return 1
    fi
    check_root
    local config_dir=/etc/hysteria
    maintenance_lock "$config_dir" || return 1
    umask 077
    maintenance_data backup "$config_dir" /var/backups/hysteria "${1:-}"
}

restore_hysteria() {
    if [[ $# -ne 1 || -z "$1" ]]; then
        log_err "用法：hy2 restore <备份文件>"
        return 1
    fi
    check_root
    # 这些变量由 run_config_update 的子进程持有，EXIT trap 在函数返回后仍可读取。
    restore_dir=/etc/hysteria restore_stage="" restore_running="" restore_docker=0
    restore_installing=0 restore_service_touched=0
    restore_names=()
    restore_manager=(systemctl)
    restore_target=hysteria-server.service
    local -a kernel
    local file binary

    replace_restore_file() {
        python3 -I -c 'import os, sys; os.replace(sys.argv[1], sys.argv[2])' "$@" 2>/dev/null
    }

    # 由 EXIT trap 调用。
    # shellcheck disable=SC2329
    finish_restore() {
        local status=$? file repaired=1
        trap '' HUP INT TERM
        [[ -n "$restore_stage" ]] || return 0
        if (( status != 0 && restore_installing )); then
            log_warn "正在恢复操作前的 Hysteria 文件和服务状态。"
            for file in "${restore_names[@]}"; do
                # 落盘后候选文件已移走。
                [[ -e "$restore_stage/new/$file" ]] && continue
                if [[ -e "$restore_stage/old/$file" ]]; then
                    if ! cp -p -- "$restore_stage/old/$file" "$restore_stage/new/$file" ||
                        ! replace_restore_file "$restore_stage/new/$file" "$restore_dir/$file"; then
                        repaired=0
                    fi
                else
                    rm -f -- "$restore_dir/$file" || repaired=0
                fi
            done
            if (( repaired && restore_service_touched )); then
                if [[ "$restore_running" == true ]]; then
                    "${restore_manager[@]}" restart "$restore_target" &>/dev/null || repaired=0
                    sleep 2
                else
                    "${restore_manager[@]}" stop "$restore_target" &>/dev/null || repaired=0
                fi
                [[ "$(hysteria_service_state "$restore_docker")" == "$restore_running" ]] || repaired=0
            fi
        fi
        if (( repaired )); then
            rm -rf -- "$restore_stage" || log_warn "无法清理恢复暂存目录 $restore_stage"
        else
            log_err "恢复操作前的文件或服务失败，已保留暂存目录 $restore_stage"
        fi
    }

    maintenance_lock "$restore_dir" || return 1
    if is_docker_mode; then
        restore_docker=1
        restore_manager=(docker)
        restore_target=hysteria-server
        kernel=(docker exec hysteria-server hysteria)
    elif [[ "$(systemctl show -p LoadState --value "$restore_target" 2>/dev/null)" != loaded ]]; then
        log_err "恢复需要已安装的 Hysteria Systemd 服务单元。"
        return 1
    elif binary=$(systemd_hysteria_binary); then
        kernel=("$binary")
    else
        log_err "无法确认 Systemd 服务的 Hysteria 内核，已保留现有配置。"
        return 1
    fi
    if ! restore_running=$(hysteria_service_state "$restore_docker"); then
        log_err "无法读取恢复前的 Hysteria 服务状态。"
        return 1
    fi
    umask 077
    trap finish_restore EXIT
    if ! restore_stage=$(mktemp -d "$restore_dir/.restore.XXXXXX") ||
        ! mkdir "$restore_stage"/{new,old}; then
        log_err "无法创建恢复暂存目录。"
        return 1
    fi
    maintenance_data restore "$restore_dir" "$1" "$restore_stage/new" || return 1
    for file in server.crt server.key config.yaml; do
        [[ -f "$restore_stage/new/$file" ]] || continue
        restore_names+=("$file")
        if [[ -e "$restore_dir/$file" ]] && ! cp -p -- "$restore_dir/$file" "$restore_stage/old/$file"; then
            log_err "无法保存恢复前的 Hysteria 文件。"
            return 1
        fi
    done

    restore_installing=1
    for file in "${restore_names[@]}"; do
        if ! replace_restore_file "$restore_stage/new/$file" "$restore_dir/$file"; then
            log_err "无法落盘 Hysteria 文件。"
            return 1
        fi
    done
    if (( ! restore_docker )); then
        maintenance_kernel_check "$restore_dir/config.yaml" "${kernel[@]}" || return 1
    fi
    restore_service_touched=1
    if ! "${restore_manager[@]}" restart "$restore_target" &>/dev/null; then
        log_err "恢复后重启 Hysteria 服务失败。"
        return 1
    fi
    sleep 2
    if [[ "$(hysteria_service_state "$restore_docker")" != true ]]; then
        log_err "恢复后 Hysteria 服务未保持运行。"
        return 1
    fi
    if (( restore_docker )); then
        maintenance_kernel_check "$restore_dir/config.yaml" "${kernel[@]}" || return 1
    fi
    if [[ "$restore_running" == false ]]; then
        if ! "${restore_manager[@]}" stop "$restore_target" &>/dev/null ||
            [[ "$(hysteria_service_state "$restore_docker")" != false ]]; then
            log_err "无法恢复 Hysteria 服务原有的停止状态。"
            return 1
        fi
    fi
    log_success "Hysteria 配置恢复并通过服务重启验证。"
}

# 查看运行日志 (捕获 Ctrl+C，防止退出日志时强退脚本)
view_logs() {
    local status=0
    # 捕获 SIGINT (Ctrl+C)，防止 Ctrl+C 退出日志时终止整个脚本进程
    trap 'trap - INT; echo -e "\n${CYAN}[INFO]${NC} 已退出日志实时查看。"' INT

    if is_docker_mode; then
        log_info "正在查看 Hysteria 2 Docker 容器日志 (按 Ctrl+C 退出并返回主菜单)..."
        docker logs --tail 50 -f hysteria-server || status=$?
    else
        log_info "正在查看 Hysteria 2 Systemd 实时日志 (按 Ctrl+C 退出并返回主菜单)..."
        journalctl -u hysteria-server.service -n 50 -f --no-hostname || status=$?
    fi

    # 还原 INT 信号处理
    trap - INT
    return "$status"
}

change_service_state() {
    local action=$1 expected operation docker_mode=0 compose_project
    local -a manager=(systemctl "$action" hysteria-server.service)
    case "$action" in
        restart) expected=true; operation=重启 ;;
        stop) expected=false; operation=停止 ;;
    esac
    log_info "正在${operation} Hysteria 2 服务..."
    if is_docker_mode; then
        docker_mode=1
        if ! compose_project=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' hysteria-server) ||
            [[ ! "$compose_project" =~ ^[a-z0-9][a-z0-9_-]*$ ]]; then
            log_err "无法识别 Hysteria 容器的 Docker Compose 项目。"
            return 1
        fi
        manager=(hysteria_compose -p "$compose_project" -f /etc/hysteria/docker-compose.yml "$action" hysteria)
    fi
    if ! "${manager[@]}"; then
        log_err "Hysteria 2 服务${operation}命令失败。"
        return 1
    fi
    if [[ "$action" == restart ]]; then sleep 2; fi
    if [[ "$(hysteria_service_state "$docker_mode")" != "$expected" ]]; then
        log_err "无法确认 Hysteria 2 服务已${operation}，请检查日志。"
        return 1
    fi
    log_success "已确认 Hysteria 2 服务${operation}。"
}

# 卸载 Hysteria 2
remove_hysteria_container() {
    local config_dir=$1 container info project service compose_files mount running
    local compose_file="$config_dir/docker-compose.yml"
    local format='{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.project.config_files"}}|'
    format+="{{range .Mounts}}{{if and (eq .Type \"bind\") (eq .Source \"$config_dir\") (eq .Destination \"$config_dir\")}}managed{{end}}{{end}}"
    if ! command -v docker &>/dev/null; then
        [[ ! -e "$compose_file" && ! -L "$compose_file" ]]
        return $?
    fi
    local -a filter=(--all --quiet --filter 'name=^/hysteria-server$')
    container=$(docker ps "${filter[@]}") || return 1
    [[ -n "$container" ]] || return 0
    [[ "$container" =~ ^[0-9a-f]{12,64}$ ]] &&
        info=$(docker inspect -f "$format" "$container") || return 1
    IFS='|' read -r project service compose_files mount <<< "$info"
    [[ "$project" =~ ^[a-z0-9][a-z0-9_-]*$ && "$service" == hysteria && "$mount" == managed &&
        ( -z "$compose_files" || "${compose_files%%,*}" == "$compose_file" ) ]] || return 1
    running=$(docker_container_running "$container") || return 1
    case "$running" in
        true) docker stop "$container" >/dev/null || return 1 ;;
        false) ;;
        *) return 1 ;;
    esac
    # 不使用强制删除。若容器仍在运行，Docker 会拒绝删除。
    docker rm "$container" >/dev/null &&
        container=$(docker ps "${filter[@]}") && [[ -z "$container" ]]
}

remove_hysteria_service_binary() {
    local config_dir=$1 binary=/usr/local/bin/hysteria
    local bin_dir=${binary%/*} entry instances
    [[ ! -L "${bin_dir%/*}" && ! -L "$bin_dir" && -f "$binary" && ! -L "$binary" ]] || return 0
    # 默认服务和配置的归属已确认。旧版部署没有独立的二进制所有权记录。
    [[ "$(systemd_hysteria_binary)" == "$binary" ]] || return 0

    # 其他配置和实例可能共用这个二进制。模板本身由官方安装器默认创建。
    for entry in "$config_dir"/* "$config_dir"/.[!.]* "$config_dir"/..?*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        case ${entry##*/} in
            config.yaml|server.key|server.crt|docker-compose.yml|.hy2) ;;
            *) return 0 ;;
        esac
    done
    instances=$(systemctl list-units --all --plain --no-legend 'hysteria-server@*.service' &&
        systemctl list-unit-files --no-legend 'hysteria-server@*.service') || return 0
    if [[ "$instances" =~ hysteria-server@[^[:space:]]+\.service ]]; then
        return 0
    fi
    rm -f -- "$binary"
}

remove_hysteria_unit() {
    local config_dir=$1 unit=hysteria-server.service unit_file=/etc/systemd/system/hysteria-server.service
    local unit_dir=${unit_file%/*} state load active enabled command_line
    local binary=/usr/local/bin/hysteria config_file="$config_dir/config.yaml"

    read_uninstall_unit() {
        local key value
        state=$(systemctl show -p LoadState -p ActiveState -p UnitFileState "$unit" 2>/dev/null) || return 1
        load="" active="" enabled=""
        while IFS='=' read -r key value; do
            case "$key" in
                LoadState) load=$value ;;
                ActiveState) active=$value ;;
                UnitFileState) enabled=$value ;;
            esac
        done <<< "$state"
        [[ -n "$load" && -n "$active" ]]
    }

    if [[ -L "${unit_dir%/*}" || -L "$unit_dir" || -L "$unit_file" ||
        ( -e "$unit_file" && ! -f "$unit_file" ) ]]; then
        return 1
    fi
    if ! read_uninstall_unit; then
        [[ ! -d /run/systemd/system && ! -e "$unit_file" && ! -L "$unit_file" ]]
        return $?
    fi
    if [[ "$load" == not-found && ! -e "$unit_file" ]]; then
        [[ "$active" == inactive || "$active" == failed ]]
        return $?
    fi
    if [[ "$load" != loaded || ! -f "$unit_file" ||
        "$(systemctl show -p FragmentPath --value "$unit" 2>/dev/null)" != "$unit_file" ]] ||
        ! grep -Fxq -e "ExecStart=$binary server --config $config_file" \
            -e "ExecStart=$binary server -c $config_file" "$unit_file" ||
        ! command_line=$(systemctl show -p ExecStart --value "$unit" 2>/dev/null) ||
        [[ "$command_line" != "{ path=$binary ; argv[]=$binary server --config $config_file ;"* &&
            "$command_line" != "{ path=$binary ; argv[]=$binary server -c $config_file ;"* ]]; then
        return 1
    fi
    case "$active" in
        inactive|failed) ;;
        *) systemctl stop "$unit" &&
            read_uninstall_unit && [[ "$active" == inactive || "$active" == failed ]] || return 1 ;;
    esac
    case "$enabled" in
        enabled|linked|alias) systemctl disable "$unit" || return 1 ;;
        enabled-runtime|linked-runtime) systemctl disable --runtime "$unit" || return 1 ;;
    esac
    read_uninstall_unit || return 1
    case "$enabled" in
        ''|disabled|static|indirect|masked|masked-runtime|not-found) ;;
        *) return 1 ;;
    esac
    remove_hysteria_service_binary "$config_dir" || return 1
    rm -f -- "$unit_file" && systemctl daemon-reload && read_uninstall_unit || return 1
    [[ "$load" == not-found && ( "$active" == inactive || "$active" == failed ) ]]
}

remove_hysteria_shortcut() {
    local script_path=$1 shortcut=/usr/local/bin/hy2 bin_dir
    bin_dir=${shortcut%/*}
    [[ ! -L "${bin_dir%/*}" && ! -L "$bin_dir" && -f "$shortcut" ]] || return 0
    if [[ -n "$script_path" && "$shortcut" -ef "$script_path" ]] || awk '
        NR == 1 && /^#!.*bash[[:space:]]*$/ { bash_script=1 }
        NR <= 10 && $0 == "# 本项目地址: https://github.com/Ericsunsk/hysteria2-script" { project=1 }
        /^shortcut_register\(\)[[:space:]]*\{/ { shortcut=1 }
        END { exit !(bash_script && project && shortcut) }
    ' "$shortcut"; then
        # 快捷命令可能是链接，只删除这个目录项。
        rm -f -- "$shortcut"
    fi
}

remove_hysteria_release_checkpoints() (
    local store="$1/.hy2/releases" mode stage
    [[ "$(owned_directory_mode "$store")" == 700 ]] || return 0
    cd -P -- "$store" || return 1
    [[ "$PWD" == "$store" ]] || return 0
    for mode in systemd docker; do
        stage=$(read_release_checkpoint "$mode") || continue
        if [[ -d "$stage" ]]; then
            retire_release_checkpoint "$mode" "$stage" || return 1
        fi
        rm -f -- "$mode.previous" || return 1
    done
)

remove_hysteria_deployment() {
    local config_dir=/etc/hysteria file script_path
    if ! verify_host_state; then
        log_err "无法确认 Hysteria 配置或主机状态目录的归属，已保留部署。"
        return 1
    fi
    script_path=$(readlink -f -- "$0" 2>/dev/null)
    if ! mkdir -p "$config_dir" || ! cd -P -- "$config_dir" ||
        [[ "$PWD" != "$config_dir" ]] || ! acquire_hysteria_lock .; then
        log_err "无法获取部署锁，请在配置操作结束后重试卸载。"
        return 1
    fi
    if ! remove_hysteria_container "$config_dir"; then
        log_err "无法确认 Hysteria 容器已停止和清理，配置与证书已保留。"
        return 1
    fi
    if ! remove_hysteria_unit "$config_dir"; then
        log_err "无法确认 Systemd 服务已停止和禁用自启，配置与证书已保留。"
        return 1
    fi
    if ! maintain_cron_on_write uninstall; then
        log_err "无法移除 Cron 定时运维任务，配置与证书已保留。"
        return 1
    fi
    if ! restore_firewall; then
        log_err "防火墙规则清理未完成，配置、证书和可重试的规则记录已保留。"
        return 1
    fi
    if ! restore_kernel_profile network || ! restore_kernel_profile forward; then
        log_err "内核参数恢复未完成，配置与证书已保留。"
        return 1
    fi
    if [[ -e /etc/sysctl.d/99-hysteria.conf || -L /etc/sysctl.d/99-hysteria.conf ]]; then
        log_warn "已保留无本脚本所有权记录的 /etc/sysctl.d/99-hysteria.conf。"
    fi
    if ! remove_hysteria_release_checkpoints "$config_dir"; then
        log_err "无法清理内核回退记录，配置与证书已保留。"
        return 1
    fi
    for file in config.yaml server.key server.crt docker-compose.yml; do
        if [[ -f "$file" && ! -L "$file" ]] && ! rm -f -- "$file"; then
            log_err "无法删除 $config_dir/$file，请检查后重试。"
            return 1
        fi
    done
    if ! remove_hysteria_shortcut "$script_path"; then
        log_err "无法删除 hy2 快捷命令，请检查后重试。"
        return 1
    fi
    if [[ "$(owned_directory_mode .hy2)" =~ ^[0-7][0145][0145]$ ]]; then
        (
            cd -P -- .hy2 && [[ "$PWD" == "$config_dir/.hy2" ]] || exit 1
            for file in releases host; do
                if [[ "$(owned_directory_mode "$file")" == 700 ]]; then rmdir -- "$file"; fi
            done
        ) 2>/dev/null || :
        rmdir -- .hy2 2>/dev/null || :
    fi
    rmdir -- "$config_dir" 2>/dev/null || :
    log_success "已卸载脚本管理的 Hysteria 2 部署。"
}

uninstall_hysteria2() {
    check_root
    local confirm
    echo -e "\n${RED}即将卸载脚本管理的 Hysteria 2 部署，清理服务、配置、证书、Cron 定时运维任务和受管主机改动。${NC}"
    if ! read -rp "确定要卸载 Hysteria 2 吗？(y/N) [默认: N]: " confirm ||
        [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        log_info "已取消卸载操作。"
        return 0
    fi
    run_config_update remove_hysteria_deployment
}

# 查看当前节点配置与分享链接
show_node_info() {
    if [[ ! -f /etc/hysteria/config.yaml ]]; then
        log_err "未找到配置文件 /etc/hysteria/config.yaml，请先安装！"
        return 1
    fi

    local port_spec pass obfs sni
    if ! {
        IFS= read -r -d '' port_spec && IFS= read -r -d '' pass &&
            IFS= read -r -d '' obfs && IFS= read -r -d '' sni
    } < <(maintenance_data node /etc/hysteria 2>/dev/null); then
        log_err "无法读取节点信息，请检查 Hysteria 配置。"
        return 1
    fi

    local public_ip server_host insecure=1 skip_cert_verify=true
    public_ip=$(get_public_ip)
    if [[ -n "$sni" ]]; then
        server_host=$sni insecure=0 skip_cert_verify=false
    else
        server_host=$public_ip
        if [[ -f /etc/hysteria/server.crt ]]; then
            sni=$(openssl x509 -noout -subject -in /etc/hysteria/server.crt 2>/dev/null |
                sed -n 's/.*CN *= *//p')
        fi
        sni=${sni:-bing.com}
    fi
    local uri_host=$server_host main_port=${port_spec%%-*} mport_query='' obfs_query=''
    if [[ "$uri_host" == *:* ]]; then uri_host="[$uri_host]"; fi
    if [[ "$port_spec" == *-* ]]; then mport_query="&mport=$port_spec"; fi
    if [[ -n "$obfs" ]]; then obfs_query="&obfs=salamander&obfs-password=$(uri_encode "$obfs")"; fi

    local node_remark uri_sni share_link
    node_remark=$(get_node_remark "$public_ip")
    uri_sni=$(uri_encode "$sni")
    share_link="hysteria2://$(uri_encode "$pass")@${uri_host}:${main_port}?insecure=${insecure}&peer=${uri_sni}&sni=${uri_sni}&alpn=h3${obfs_query}${mport_query}#$(uri_encode "$node_remark")"

    printf '\n%b================ 当前节点配置信息 ================%b\n' "$GREEN" "$NC"
    printf '%b运行模式       :%b %s\n' "$CYAN" "$NC" "$(is_docker_mode && echo 'Docker Compose 容器' || echo Systemd)"
    printf '%b服务器地址     :%b %s\n' "$CYAN" "$NC" "$server_host"
    printf '%b监听端口 / 范围:%b UDP %s\n' "$CYAN" "$NC" "$port_spec"
    printf '%b认证密码       :%b %s\n' "$CYAN" "$NC" "$pass"
    if [[ -n "$obfs" ]]; then
        printf '%bSalamander 混淆:%b 已开启 (密钥: %s)\n' "$CYAN" "$NC" "$obfs"
    else
        printf '%bSalamander 混淆:%b 未启用\n' "$CYAN" "$NC"
    fi
    printf '%bSNI 域名       :%b %s\n' "$CYAN" "$NC" "$sni"
    printf '%b节点链接       :%b %s\n' "$CYAN" "$NC" "$share_link"
    printf '%b--------------------------------------------------%b\n' "$GREEN" "$NC"
    printf '%b📄 Clash Meta / Mihomo 客户端配置参考片段:%b\n' "$CYAN" "$NC"
    cat << EOF
proxies:
  - name: $(yaml_quote "$node_remark")
    type: hysteria2
    server: $(yaml_quote "$server_host")
    port: ${main_port}
EOF
    if [[ "$port_spec" == *-* ]]; then printf '    ports: %s\n' "$(yaml_quote "$port_spec")"; fi
    printf '    password: %s\n' "$(yaml_quote "$pass")"
    if [[ -n "$obfs" ]]; then
        printf '    obfs: salamander\n    obfs-password: %s\n' "$(yaml_quote "$obfs")"
    fi
    printf '    sni: %s\n    skip-cert-verify: %s\n' "$(yaml_quote "$sni")" "$skip_cert_verify"
    printf '%b==================================================%b\n\n' "$GREEN" "$NC"
}

# 主菜单 (标准化控制台，循环交互)
show_menu() {
    while true; do
        clear
        local service_stat
        service_stat=$(get_service_status)
        local current_ver
        current_ver=$(get_hysteria_version) || current_ver=未知

        local listen_info="${NC}⚪ 未配置"
        local obfs_info="${NC}⚪ 未启用"
        if [[ -f /etc/hysteria/config.yaml ]]; then
            local raw_listen
            raw_listen=$(grep 'listen:' /etc/hysteria/config.yaml | head -n1 | awk '{print $2}')
            listen_info="${PURPLE}🌐 UDP ${raw_listen}${NC}"
            if grep -q "salamander" /etc/hysteria/config.yaml 2>/dev/null; then
                obfs_info="${YELLOW}🔒 Salamander 混淆${NC}"
            fi
        fi

        local ver_show="${GREEN}⚡ ${current_ver}${NC}"
        if [[ "$current_ver" == "无" ]]; then
            ver_show="${NC}⚪ 无"
        fi

        echo -e "${CYAN}================================================================${NC}"
        echo -e "${CYAN}             Hysteria 2 自动化管理面板 (${SCRIPT_VERSION})                   ${NC}"
        echo -e "${CYAN}  官方项目: https://github.com/apernet/hysteria                 ${NC}"
        echo -e "${CYAN}  开源脚本: https://github.com/Ericsunsk/hysteria2-script       ${NC}"
        echo -e "${CYAN}================================================================${NC}"
        echo -e "  服务状态 (Status)  : ${service_stat}"
        echo -e "  内核版本 (Version) : ${ver_show}"
        echo -e "  监听配置 (Listen)  : ${listen_info}"
        echo -e "  报文混淆 (Obfs)    : ${obfs_info}"
        echo -e "${CYAN}================================================================${NC}"
        echo -e "  ${GREEN}1.${NC} 安装 / 重新配置服务"
        echo -e "  ${GREEN}2.${NC} 测速与网络优化"
        echo -e "  ${GREEN}3.${NC} 检查与升级内核"
        echo -e "  ${GREEN}4.${NC} 配置 Cron 定时运维"
        echo -e "  ${GREEN}5.${NC} 查看服务日志"
        echo -e "  ${GREEN}6.${NC} 重启服务"
        echo -e "  ${GREEN}7.${NC} 停止服务"
        echo -e "  ${GREEN}8.${NC} 查看节点与配置"
        echo -e "  ${GREEN}9.${NC} 卸载服务"
        echo -e " ${GREEN}11.${NC} 诊断服务"
        echo -e " ${GREEN}12.${NC} 备份配置与证书"
        echo -e " ${GREEN}13.${NC} 从备份恢复"
        echo -e " ${GREEN}14.${NC} 回退内核版本"
        echo -e " ${GREEN}15.${NC} 查看版本"
        echo -e " ${GREEN}16.${NC} Linux 内核网络调优"
        echo -e " ${GREEN}00.${NC} 升级管理脚本"
        echo -e "  ${GREEN}0.${NC} 退出"
        echo -e "${CYAN}================================================================${NC}"
        read -rp "请输入选项 [0-9, 11-16, 00]: " choice || return 0

        case "$choice" in
            1) install_hysteria2 ;;
            2) run_config_update tune_existing_config ;;
            3) update_hysteria_binary ;;
            4) setup_cron_maintenance ;;
            5) view_logs ;;
            6) change_service_state restart ;;
            7) change_service_state stop ;;
            8) show_node_info ;;
            9) uninstall_hysteria2 ;;
            11) doctor_hysteria ;;
            12) run_config_update backup_hysteria ;;
            13)
                read -rp "请输入备份文件路径：" backup_path || return 0
                run_config_update restore_hysteria "$backup_path"
                ;;
            14) rollback_hysteria_binary ;;
            15) show_versions ;;
            16) manage_kernel ;;
            00) update_script ;;
            0) exit 0 ;;
            *) log_err "无效选项，请重新输入！" ;;
        esac

        echo ""
        read -rp "按 Enter 键返回主菜单..." _ || return 0
    done
}

# 入口
case "${1:-}" in
    install)
        install_hysteria2
        ;;
    tune)
        run_config_update tune_existing_config
        ;;
    kernel)
        shift
        manage_kernel "$@"
        ;;
    cron)
        setup_cron_maintenance
        ;;
    update)
        update_hysteria_binary
        ;;
    rollback)
        rollback_hysteria_binary
        ;;
    version)
        show_versions
        ;;
    00|update-script|upgrade|self-update)
        update_script
        ;;
    uninstall)
        uninstall_hysteria2
        ;;
    restart|stop)
        change_service_state "$1"
        ;;
    status|log|logs)
        view_logs
        ;;
    info|node)
        show_node_info
        ;;
    doctor)
        doctor_hysteria "${@:2}"
        ;;
    backup)
        run_config_update backup_hysteria "${@:2}"
        ;;
    restore)
        run_config_update restore_hysteria "${@:2}"
        ;;
    "")
        shortcut_register
        show_menu
        ;;
    *)
        show_menu
        ;;
esac
