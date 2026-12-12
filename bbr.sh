#!/usr/bin/env bash
PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
export PATH
sh_ver="3.5.0"

# 只在启动和终端尺寸变化后读取宽度。
ui_size() {
    local columns
    UI_COLUMNS=${COLUMNS:-80}
    if [[ -t 0 && -t 1 ]] && command -v stty &>/dev/null &&
       read -r _ columns < <(stty size 2>/dev/null) && [[ $columns =~ ^[1-9][0-9]{1,3}$ ]]; then
        UI_COLUMNS=$columns
    fi
    [[ $UI_COLUMNS =~ ^[1-9][0-9]{1,3}$ ]] || UI_COLUMNS=80
    local width=$((UI_COLUMNS - 4))
    (( width <= 58 )) || width=58
    printf -v UI_RULE '%*s' "$width" ''
    UI_RULE=${UI_RULE// /─}
}

ui_init() {
    RED='' GREEN='' YELLOW='' CYAN='' BOLD='' DIM='' PLAIN=''
    if [[ -z ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]] &&
       { [[ -t 1 ]] || [[ ${BBR_COLOR:-auto} == always ]]; }; then
        RED=$'\033[31m' GREEN=$'\033[32m' YELLOW=$'\033[33m'
        CYAN=$'\033[96m' BOLD=$'\033[1m' DIM=$'\033[90m' PLAIN=$'\033[0m'
    fi
    ui_size
}
ui_init

ui_log() { printf '  %s[%s]%s %s\n' "$1" "$2" "$PLAIN" "$3"; }
info()  { ui_log "$CYAN" '信息' "$*"; }
ok()    { ui_log "$GREEN" '完成' "$*"; }
warn()  { ui_log "$YELLOW" '提醒' "$*"; }
skip()  { ui_log "$YELLOW" '跳过' "$*"; }
error() { ui_log "$RED" '失败' "$*"; }
die()   { error "$*"; exit 1; }
hr() { printf '  %s%s%s\n' "$DIM" "$UI_RULE" "$PLAIN"; }
ui_detail() { printf '         %s\n' "$*"; }
ui_kv() { printf '  %s%s%s  %s\n' "$DIM" "$1" "$PLAIN" "$2"; }
ui_section() { printf '\n  %s%s%s\n' "$BOLD$CYAN" "$1" "$PLAIN"; hr; }
ui_prompt() { printf '\n  %s›%s %s ' "$CYAN" "$PLAIN" "$1"; }

banner() {
    printf '\n  %sDebian BBR%s  %sv%s%s\n' "$BOLD$CYAN" "$PLAIN" "$DIM" "$sh_ver" "$PLAIN"
    if (( UI_COLUMNS >= 54 )); then
        printf '  Debian %s · %s · %s\n' "${VER:-未知}" "${ARCH:-未知}" "${KERNEL_RELEASE:-未知}"
    else
        printf '  Debian %s · %s\n  %s\n' "${VER:-未知}" "${ARCH:-未知}" "${KERNEL_RELEASE:-未知}"
    fi
    hr
}

is_supported_system() {
    local id="$1" major="${2%%.*}"
    [[ $id == debian && $2 =~ ^[0-9]+([.][0-9]+)*$ ]] || return 1
    (( 10#$major >= 12 ))
}

check_system() {
    [[ -r /etc/os-release ]] || die '无法识别系统，仅支持 Debian 12 及以上'
    local ID='' VERSION_ID=''
    # shellcheck source=/dev/null
    . /etc/os-release
    is_supported_system "$ID" "$VERSION_ID" || die "当前系统 $ID $VERSION_ID 不支持，仅支持 Debian 12 及以上"
    VER=$VERSION_ID
    ARCH=$(uname -m) || ARCH=未知
    IFS= read -r KERNEL_RELEASE < /proc/sys/kernel/osrelease || KERNEL_RELEASE=$(uname -r)
}

# 打开菜单只读本地信息。进入对应操作后才处理缺失的命令。
ensure_tools() {
    local deps=()
    case "$1" in
        write)
            command -v sysctl &>/dev/null || deps+=(procps)
            command -v flock &>/dev/null || deps+=(util-linux)
            ;;
        diagnostics)
            if ! command -v ip &>/dev/null || ! command -v ss &>/dev/null || ! command -v tc &>/dev/null; then
                deps+=(iproute2)
            fi
            ;;
    esac
    (( ${#deps[@]} )) || return 0
    info "正在安装所需依赖：${deps[*]}"
    apt-get update && apt-get install -y "${deps[@]}" || {
        error '依赖安装失败，可返回菜单继续使用其他功能。'
        return 1
    }
}

with_sysctl_lock() (
    local lock_fd
    ensure_tools write || return 1
    exec {lock_fd}>>/run/debian-bbr-sysctl.lock || { error '无法打开配置锁'; return 1; }
    flock -n "$lock_fd" || { warn '另一项配置操作正在进行，请稍后再试。'; return 1; }
    "$@"
)

# 一次读取 systemd 的配置顺序，查找已保存项目之后的最后一条同名规则。
warn_sysctl_conflicts() {
    local conf_file=$1 results rule
    shift
    [[ -x /lib/systemd/systemd-sysctl ]] || return 0
    results=$(
        set -o pipefail
        /lib/systemd/systemd-sysctl --cat-config --no-pager 2>/dev/null |
        LC_ALL=C awk -v target="${conf_file##*/}" -v pairs="$*" '
            BEGIN {
                count=split(pairs, entries, " ")
                for (i=1; i<=count; i++) {
                    split(entries[i], pair, "=")
                    expected[pair[1]]=pair[2]
                }
            }
            /^# \// {file=substr($0,3); name=file; sub(/^.*\//,"",name); next}
            name > target && index($0,"=") {
                split_at=index($0,"=")
                key=substr($0,1,split_at-1)
                value=substr($0,split_at+1)
                gsub(/[[:space:]]/,"",key)
                sub(/^-/,"",key)
                gsub(/\//,".",key)
                gsub(/^[[:space:]]+|[[:space:]]+$/,"",value)
                if (key in expected) {path[key]=file; last[key]=value}
            }
            END {
                for (key in last) if (last[key]!=expected[key])
                    print key " = " last[key] "  (" path[key] ")"
            }'
    ) || return 0
    if [[ -n $results ]]; then
        warn '启动时以下配置可能覆盖本次设置'
        while IFS= read -r rule; do ui_detail "$rule"; done <<< "$results"
    fi
}

cc_key=net.ipv4.tcp_congestion_control
qdisc_key=net.core.default_qdisc
auto_key=net.ipv4.tcp_moderate_rcvbuf

# 读取本工具管理的文件，采用同名配置最后一次赋值。空值和缺失分开处理。
read_saved_settings() {
    local file=$1 key value
    saved_cc='' saved_qdisc='' saved_auto=''
    if [[ -L $file || ( -e $file && ( ! -f $file || ! -r $file ) ) ]]; then
        saved_cc='?' saved_qdisc='?' saved_auto='?'
        return 0
    fi
    [[ -f $file ]] || return 0
    while IFS='=' read -r key value || [[ -n $key ]]; do
        key=${key//[[:space:]]/}
        key=${key#-}
        key=${key//\//.}
        value=${value#"${value%%[![:space:]]*}"}
        value=${value%"${value##*[![:space:]]}"}
        [[ $value =~ ^[a-zA-Z0-9_-]+$ ]] || value='?'
        case "$key" in
            "$cc_key") saved_cc=$value ;;
            "$qdisc_key") saved_qdisc=$value ;;
            "$auto_key") saved_auto=$value ;;
        esac
    done < "$file"
}

restore_setting() {
    local key=$1 before=$2 current
    current=$(sysctl -n "$key" 2>/dev/null) || current=''
    [[ $current == "$before" ]] && return 0
    if ! sysctl -w "$key=$before" >/dev/null 2>&1 ||
       [[ $(sysctl -n "$key" 2>/dev/null) != "$before" ]]; then
        error "恢复 $key 失败，请检查运行值。"
        return 1
    fi
}

apply_verified() {
    local key=$1 target=$2 message
    if ! message=$(sysctl -w "$key=$target" 2>&1); then
        [[ -z $message ]] || ui_detail "$message"
        return 1
    fi
    [[ $(sysctl -n "$key" 2>/dev/null) == "$target" ]]
}

# 仅重写验证成功的项目，保留注释、其他设置以及未能启用的队列规则。
stage_settings() {
    local file=$1 staged=$2 first=$3 second=${4:-}
    if [[ -f $file ]]; then
        awk -v first="${first%%=*}" -v second="${second%%=*}" '
            {
                key=$0
                if (sub(/=.*/, "", key)) {
                    gsub(/[[:space:]]/, "", key)
                    sub(/^-/,"",key)
                    gsub(/\//,".",key)
                    if (key==first || (second!="" && key==second)) next
                }
                print
            }' "$file" > "$staged" || return 1
        chown --reference="$file" -- "$staged" && chmod --reference="$file" -- "$staged" || return 1
    else
        printf '# Managed by Debian BBR\n' > "$staged" || return 1
        chmod 644 -- "$staged" || return 1
    fi
    printf '%s = %s\n' "${first%%=*}" "${first#*=}" >> "$staged" || return 1
    if [[ -n $second ]]; then
        printf '%s = %s\n' "${second%%=*}" "${second#*=}" >> "$staged" || return 1
    fi
}

# 两类配置在独立子 shell 中共用备份、回读、原子提交和中断回滚。
configure_settings() (
    local mode=$1 file=$2 root=$3 key target before saved prefix previous
    local before_queue='' queue_saved='' staged='' state_dir='' directory
    local changed=0 queue_changed=0 queue_ok=0 committed=0 replacing=0
    local saved_cc saved_qdisc saved_auto
    local -a rules=()
    if [[ $mode == bbr ]]; then
        key=$cc_key target=bbr prefix=debian-bbr previous=${file##*/}
    else
        key=$auto_key target=1 prefix=debian-bbr-auto previous=previous.conf
    fi
    before=$(sysctl -n "$key" 2>/dev/null) || before=''
    if [[ $mode == auto && $before != 0 ]]; then
        skip '接收调节已开启或当前值不可确认，已跳过。'
        return 0
    fi
    [[ -n $before ]] || { error "无法读取 $key，已停止。"; return 1; }
    if [[ -L $file || ( -e $file && ! -f $file ) ]]; then
        error "配置路径不是普通文件：$file"
        return 1
    fi

    read_saved_settings "$file" || return 1
    saved=$saved_auto
    rules=("$key=$target")
    if [[ $mode == bbr ]]; then
        saved=$saved_cc queue_saved=$saved_qdisc
        before_queue=$(sysctl -n "$qdisc_key" 2>/dev/null) || before_queue=''
        if [[ $before_queue == fq ]]; then queue_ok=1; fi
        if [[ $before == bbr && $saved == bbr ]] &&
           [[ -z $before_queue || ( $before_queue == fq && $queue_saved == fq ) ]]; then
            ok 'BBR 已启用，持久配置无需更新。'
            if (( queue_ok )); then
                ok '默认队列已设置为 fq。'
                rules+=("$qdisc_key=fq")
            else
                skip '默认队列不可读，已保留原配置。'
            fi
            warn_sysctl_conflicts "$file" "${rules[@]}"
            return 0
        fi
    fi

    directory=${file%/*}
    [[ $directory != "$file" ]] || directory=.
    mkdir -p -- "$directory" "$root" || return 1
    staged=$(mktemp -- "$directory/.debian-bbr.XXXXXXXX") || exit 1
    # mv 成功后临时文件消失，即使信号在下一条命令前到达也视为已提交。
    finish_config() {
        trap '' HUP INT TERM
        if (( ! committed )) && ! { (( replacing )) && [[ ! -e $staged ]]; }; then
            if (( queue_changed )); then restore_setting "$qdisc_key" "$before_queue" || true; fi
            if (( changed )); then restore_setting "$key" "$before" || true; fi
            if [[ -n $state_dir ]]; then ui_detail "备份：$state_dir"; fi
        fi
        if [[ -e $staged ]]; then rm -f -- "$staged"; fi
    }
    trap finish_config EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    state_dir=$(mktemp -d -- "$root/$prefix.XXXXXXXX") || exit 1
    if [[ -f $file ]]; then
        cp -a -- "$file" "$state_dir/$previous" || exit 1
    else
        touch -- "$state_dir/no-previous-config" || exit 1
    fi
    printf '%s = %s\n' "$key" "$before" > "$state_dir/runtime-before.conf" || exit 1
    if [[ -n $before_queue ]]; then
        printf '%s = %s\n' "$qdisc_key" "$before_queue" >> "$state_dir/runtime-before.conf" || exit 1
    fi

    if [[ $before != "$target" ]]; then
        changed=1
        if ! apply_verified "$key" "$target"; then
            error "无法启用或验证 $key，正在恢复运行值。"
            exit 1
        fi
    fi
    if [[ $mode == bbr ]]; then
        if [[ -z $before_queue ]]; then
            skip '默认队列不可读，已保留原配置。'
        elif [[ $before_queue != fq ]]; then
            queue_changed=1
            if apply_verified "$qdisc_key" fq; then
                queue_ok=1
            else
                restore_setting "$qdisc_key" "$before_queue" || exit 1
                queue_changed=0
                skip 'fq 未能生效，已保留原队列及其配置。'
            fi
        fi
        if (( queue_ok )); then rules+=("$qdisc_key=fq"); fi
    fi

    if [[ $saved != "$target" ]] || { (( queue_ok )) && [[ $queue_saved != fq ]]; }; then
        stage_settings "$file" "$staged" "${rules[@]}" || { error '生成配置失败，正在恢复运行值。'; exit 1; }
        replacing=1
        if ! mv -fT -- "$staged" "$file"; then
            error '保存配置失败，正在恢复运行值。'
            exit 1
        fi
    elif (( ! changed && ! queue_changed )); then
        committed=1
        rm -f -- "$state_dir/$previous" "$state_dir/runtime-before.conf" &&
            rmdir -- "$state_dir" || warn "未能清理空操作的备份：$state_dir"
        ok '运行值和配置均无需更新。'
        warn_sysctl_conflicts "$file" "${rules[@]}"
        exit 0
    fi
    committed=1
    if [[ $mode == bbr ]]; then
        ok 'BBR 已启用并保存。'
        if (( queue_ok )); then ok '默认队列已设置为 fq，实际网卡队列见选项 5。'; fi
    else
        ok '已开启接收缓冲区自动调节。'
    fi
    ui_detail "配置：$file"
    ui_detail "备份：$state_dir"
    warn_sysctl_conflicts "$file" "${rules[@]}"
    exit 0
)

enable_bbr() {
    configure_settings bbr "${1:-/etc/sysctl.d/99-bbr.conf}" "${2:-/var/backups}"
}

# 只读诊断：不测速、不扫描第三方节点、不读取代理账号或证书。
parse_socket_rtts() {
    awk -v limit="$1" '
        /^[^ \t]/ && !/rtt:/ {
            skip = ($0 ~ /(^|[ \t])(127\.|\[?::1\]?:|\[?::ffff:127\.)/)
            next
        }
        !skip && count < limit {
            for (i=1; i<=NF; i++) if ($i ~ /^rtt:[0-9]/) {
                split($i, p, ":"); split(p[2], r, "/")
                if (r[1]+0 > 0) {
                    print r[1]+0
                    if (++count >= limit) exit
                    break
                }
            }
        }'
}

rtt_summary() {
    sort -n | awk '{a[NR]=$1} END {
        if (NR) {
            middle = (a[int((NR+1)/2)] + a[int(NR/2)+1])/2
            printf "%d %.3f %.3f\n", NR, middle, a[int((NR*3+3)/4)]
        } else print "0 0 0"
    }'
}

effective_memory() {
    local total available limit used f
    read -r total available < <(awk '
        /^MemTotal:/ {t=int($2/1024)} /^MemAvailable:/ {a=int($2/1024)}
        END {print t+0, a+0}' /proc/meminfo)
    # 容器内 /proc/meminfo 可能显示宿主机内存，优先收紧到可读的 cgroup 限制。
    for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
        [[ -r "$f" ]] || continue
        read -r limit < "$f"
        [[ "$limit" =~ ^[0-9]+$ ]] || continue
        # 使用 awk 避免 v1 的超大 unlimited 值溢出 shell 算术。
        if awk -v l="$limit" -v t="$total" 'BEGIN {exit !(l>0 && l/1048576<t)}'; then
            used=0
            if [[ "$f" == */memory.max && -r /sys/fs/cgroup/memory.current ]]; then
                read -r used < /sys/fs/cgroup/memory.current
            elif [[ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]]; then
                read -r used < /sys/fs/cgroup/memory/memory.usage_in_bytes
            fi
            read -r total available < <(awk -v l="$limit" -v u="$used" -v a="$available" 'BEGIN {
                t=int(l/1048576); free=int((l-u)/1048576); if(free<0) free=0
                if(free<a) a=free; print t,a
            }')
        fi
    done
    printf '%s %s\n' "$total" "$available"
}

read_socket_details() {
    timeout --kill-after=1s 3s ss -Htin state established
}

# 收齐样本后 awk 会主动关闭管道。仅允许上游 ss 的 SIGPIPE，其他失败仍上报。
socket_summary() (
    set -o pipefail
    export LC_ALL=C
    local -a status
    read_socket_details 2>/dev/null | parse_socket_rtts "$1" | rtt_summary || {
        status=("${PIPESTATUS[@]}")
        (( status[0] == 141 && status[1] == 0 && status[2] == 0 )) || exit 1
        exit 141
    }
)

detect_network() {
    local dev="" speed="" summary queues rxdrop txdrop
    local max_samples=512 result=0
    ensure_tools diagnostics || return 1
    read -r DETECT_TOTAL_MIB DETECT_FREE_MIB < <(effective_memory)
    ui_kv '有效内存' "${DETECT_TOTAL_MIB} MiB（当前可用约 ${DETECT_FREE_MIB} MiB）"
    ui_kv 'CPU 核心' "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 未知)"
    ui_kv '当前内核' "${KERNEL_RELEASE:-未知}"
    dev=$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
    [[ -n "$dev" ]] || dev=$(ip -o -6 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
    if [[ -n "$dev" ]]; then
        ui_kv '默认出口' "$dev"
        if [[ -r "/sys/class/net/$dev/speed" ]]; then
            IFS= read -r speed 2>/dev/null < "/sys/class/net/$dev/speed" || speed=""
            if [[ "$speed" =~ ^[0-9]+$ ]]; then
                ui_kv '网卡速率' "$speed Mbps（报告值，不代表实际带宽）"
            fi
        fi
        queues=$(tc qdisc show dev "$dev" 2>/dev/null | awk '$1=="qdisc" && !seen[$2]++ {printf "%s%s",sep,$2; sep=" / "} END {print ""}')
        ui_kv '网卡队列' "${queues:-不可读取}（保持现状）"
        if [[ -r "/sys/class/net/$dev/statistics/rx_dropped" && -r "/sys/class/net/$dev/statistics/tx_dropped" ]]; then
            read -r rxdrop < "/sys/class/net/$dev/statistics/rx_dropped"
            read -r txdrop < "/sys/class/net/$dev/statistics/tx_dropped"
            ui_kv '累计丢弃' "网卡接收 ${rxdrop:-未知} / 发送 ${txdrop:-未知}（非线路丢包率）"
        fi
    else
        skip '未检测到默认出口，略过网卡信息'
    fi
    printf '\n'
    info '读取现有 TCP 连接摘要'
    summary=$(socket_summary "$max_samples") || result=$?
    if (( result == 0 )) || { (( result == 141 )) && [[ $summary == "$max_samples "* ]]; }; then
        read -r DETECT_SAMPLES DETECT_MEDIAN_MS DETECT_P75_MS <<< "$summary"
    else
        DETECT_SAMPLES=0 DETECT_MEDIAN_MS=0 DETECT_P75_MS=0
        warn 'TCP 连接读取超时或失败，略过 RTT 摘要'
        return 0
    fi
    if (( DETECT_SAMPLES > 0 )); then
        ui_kv '连接样本' "${DETECT_SAMPLES} 个（排除回环）"
        ui_kv 'RTT 摘要' "中位数 ${DETECT_MEDIAN_MS} ms / P75 ${DETECT_P75_MS} ms"
        if (( DETECT_SAMPLES == max_samples )); then
            ui_detail "显示前 $max_samples 个有效样本。"
        fi
        ui_detail '全机连接快照，仅作诊断。'
    else
        skip '暂无可用 RTT 样本。'
    fi
}

# 只在明确关闭时写入。锁内通过 sysctl 再次确认，防止覆盖并发修改。
read_tcp_auto() {
    IFS= read -r tcp_auto 2>/dev/null < /proc/sys/net/ipv4/tcp_moderate_rcvbuf || tcp_auto=''
}

apply_auto_tcp_plan() {
    [[ $1 == "$auto_key = 1" ]] || { error '自动调优项无效。'; return 1; }
    configure_settings auto "$2" "$3"
}

tcp_tune() {
    local tcp_auto=''
    read_tcp_auto
    case "$tcp_auto" in
        1) last_result='接收调节已开启，无需调整。' ;;
        0)
            ui_section 'TCP 自动调优'
            if with_sysctl_lock apply_auto_tcp_plan "$auto_key = 1" /etc/sysctl.d/99-tcp-auto.conf /var/backups; then
                read_tcp_auto
                if [[ $tcp_auto == 1 ]]; then
                    last_result='接收调节已开启。'
                else
                    last_result='当前值无法确认，已跳过。'
                fi
            else
                last_result='TCP 调优未完成，请查看上方提示。'
                return 1
            fi
            ;;
        *) last_result='接收调节不可读取，已跳过。' ;;
    esac
}

# Debian 内核维护。只有能识别正在运行的 Debian 内核包时才操作。
kernel_maintenance_available() {
    local virt_type=''
    if command -v systemd-detect-virt &>/dev/null; then
        if systemd-detect-virt --container --quiet; then
            warn '容器共享宿主机内核，跳过内核维护。'
            return 1
        fi
    elif command -v virt-what &>/dev/null; then
        virt_type=$(virt-what 2>/dev/null) || virt_type=''
        virt_type=${virt_type%%$'\n'*}
    elif [[ -e /proc/vz/version ]] || grep -qi openvz /proc/cpuinfo 2>/dev/null; then
        virt_type=openvz
    fi
    case "$virt_type" in
        openvz|lxc|lxc-libvirt|docker|podman|systemd-nspawn|wsl|proot|rkt|pouch)
            warn '容器共享宿主机内核，跳过内核维护。'
            return 1
            ;;
    esac
    return 0
}

kernel_current_package() {
    local release image owner
    release=$(uname -r) || return 1
    image="/boot/vmlinuz-$release"
    owner=$(dpkg-query -S -- "$image" 2>/dev/null) || return 1
    # Reject multiple owners/diversions and require an exact path match.
    [[ "$owner" != *$'\n'* && "$owner" != *,* && "$owner" == *": $image" ]] || return 1
    owner="${owner%": $image"}"
    owner="${owner%%:*}"
    case "$owner" in
        "linux-image-$release"|"linux-image-$release-unsigned") printf '%s\n' "$owner" ;;
        *) return 1 ;;
    esac
}

kernel_package_flavour() {
    local name="${1%-unsigned}"
    # Debian 12: 6.1.0-34-amd64. Debian 13: 6.12.86+deb13-cloud-amd64.
    [[ "$name" =~ ^linux-image-[0-9]+(\.[0-9]+)+(-[0-9]+|\+deb[0-9]+(\.[0-9]+)*)?-(.+)$ ]] || return 1
    case "${BASH_REMATCH[4]}" in
        amd64|cloud-amd64|rt-amd64|arm64|arm64-16k|cloud-arm64|rt-arm64|armmp|armmp-lpae|rt-armmp|686|686-pae|riscv64|s390x|powerpc64le|powerpc64le-64k)
            printf '%s\n' "${BASH_REMATCH[4]}"
            ;;
        *) return 1 ;;
    esac
}

kernel_check_boot_space() {
    local space mib inodes
    if ! space=$(LC_ALL=C df -m --output=avail,iavail /boot 2>/dev/null); then
        error '无法读取 /boot 的剩余空间，本次升级已停止。'
        return 1
    fi
    read -r mib inodes < <(printf '%s\n' "$space" | awk 'NR == 2 { print $1, $2 }')
    if [[ ! "$mib" =~ ^[0-9]+$ || ! "$inodes" =~ ^[0-9]+$ ]]; then
        error '无法确认 /boot 剩余空间或 inode，本次升级已停止。'
        return 1
    fi
    info "/boot 当前可用 ${mib} MiB，剩余 inode ${inodes}。"
    if (( mib < 100 || inodes == 0 )); then
        warn '/boot 可用空间不足，本次升级已停止。'
        return 1
    fi
}

upgrade_kernel_debian() {
    local current flavour package confirm
    kernel_maintenance_available || return 0
    if ! current=$(kernel_current_package) || ! flavour=$(kernel_package_flavour "$current"); then
        warn '无法识别当前内核类型，跳过自动升级。'
        return 0
    fi
    package="linux-image-$flavour"
    if [[ "$current" == *-unsigned ||
          $(dpkg-query -W -f='${db:Status-Status}' -- "$package" 2>/dev/null) != installed ]]; then
        warn '无法确认已安装、且与当前内核匹配的升级元包，跳过自动升级。'
        return 0
    fi
    info "将通过当前软件源更新已安装的 $package。"
    read -rp "$(ui_prompt '确认更新内核？[y/N]：')" confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    kernel_check_boot_space || return 1
    apt-get update && apt-get --no-remove install -y -- "$package" || { error '内核更新失败。'; return 1; }
    ok '内核包处理完成。如安装了新内核，请安排重启后检查。'
}

kernel_has_boot_files() {
    local release="${1#linux-image-}"
    release="${release%-unsigned}"
    [[ -s "/boot/vmlinuz-$release" && -s "/boot/initrd.img-$release" ]]
}

kernel_simulate_purge() {
    local simulation action package
    local -A expected=() planned=()
    for package in "$@"; do expected["$package"]=1; done
    if ! simulation=$(LC_ALL=C apt-get -s -o APT::Get::AutomaticRemove=false purge -- "$@" 2>&1); then
        error 'APT 清理预检失败。'
        ui_detail "$simulation"
        return 1
    fi
    while read -r action package _; do
        case "$action" in
            Remv|Purg)
                package="${package%%:*}"
                if [[ -z "$package" || ! ${expected[$package]+present} ]]; then
                    error "APT 计划额外删除 ${package:-未知包}，清理已停止。"
                    return 1
                fi
                planned["$package"]=1
                ;;
            Conf|Inst)
                error "APT 计划安装或配置 ${package:-未知包}，清理已停止。"
                return 1
                ;;
        esac
    done <<< "$simulation"
    for package in "$@"; do
        if [[ ! ${planned[$package]+present} ]]; then
            error "无法确认 APT 会清理 $package，清理已停止。"
            return 1
        fi
    done
}

remove_old_kernels() {
    local current flavour package package_flavour installed state confirm fallback='' found_current=0
    local -a kernels=() remove=()
    kernel_maintenance_available || return 0
    if ! current=$(kernel_current_package) || ! flavour=$(kernel_package_flavour "$current"); then
        warn '无法确认当前内核对应的 Debian 软件包，跳过清理。'
        return 0
    fi
    if ! installed=$(dpkg-query -W -f='${db:Status-Status} ${binary:Package}\n' 'linux-image-[0-9]*' 2>/dev/null); then
        warn '无法读取已安装的内核包，跳过清理。'
        return 0
    fi
    while read -r state package; do
        [[ "$state" == installed ]] || continue
        package="${package%%:*}"
        package_flavour=$(kernel_package_flavour "$package") || continue
        [[ "$package_flavour" == "$flavour" ]] || continue
        # Preserve other kernel variants, including a different signing type.
        if [[ "$current" == *-unsigned ]]; then
            [[ "$package" == *-unsigned ]] || continue
        else
            [[ "$package" != *-unsigned ]] || continue
        fi
        [[ "$package" != "$current" ]] || found_current=1
        kernels+=("$package")
    done <<< "$installed"
    if (( ! found_current )); then
        warn '运行内核的软件包未处于已安装状态，跳过清理。'
        return 0
    fi
    if (( ${#kernels[@]} <= 2 )); then
        info '当前内核类型没有足够的版本可清理。'
        return 0
    fi
    local -a sorted=()
    mapfile -t sorted < <(printf '%s\n' "${kernels[@]}" | LC_ALL=C sort -Vu)
    local index keep_from
    keep_from=$(( ${#sorted[@]} - 2 ))
    for (( index=0; index<${#sorted[@]}; ++index )); do
        package="${sorted[index]}"
        [[ "$package" == "$current" ]] && continue
        if (( index >= keep_from )); then
            if kernel_has_boot_files "$package"; then fallback="$package"; fi
        else
            remove+=("$package")
        fi
    done
    if (( ! ${#remove[@]} )); then
        info '没有需要清理的内核包。'
        return 0
    fi
    if [[ -z "$fallback" ]]; then
        warn '在保留的内核中未找到完整的备用镜像和 initramfs，跳过清理。'
        return 0
    fi
    kernel_simulate_purge "${remove[@]}" || return 1
    info "保留当前内核 $current 及配有启动文件的备用内核 $fallback。"
    info 'APT 预检通过，待清理软件包如下。'
    printf '  %s\n' "${remove[@]}"
    read -rp "$(ui_prompt '进入 APT 删除确认？[y/N]：')" confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || return 0
    # Prompt again using the actual plan, since the simulation held no package lock.
    apt-get -o APT::Get::AutomaticRemove=false -o APT::Get::Assume-Yes=false -o quiet=0 purge -- "${remove[@]}" ||
        { error '内核清理已取消或失败。'; return 1; }
    ok '内核清理完成。'
}

status_row() {
    local label=$1 current=$2 saved=$3 color=$4 mark='' width=16
    if [[ -n $saved && $saved != '?' && $current != '?' && $saved != "$current" ]]; then
        mark="  ${YELLOW}不一致${PLAIN}"
    fi
    if [[ $label == 接收调节 ]]; then
        case $current in 1) current=开启 ;; 0) current=关闭 ;; *) current='?' ;; esac
        case $saved in 1) saved=开启 ;; 0) saved=关闭 ;; esac
    fi
    if [[ $current == '?' ]]; then current=未知; color=$YELLOW; fi
    case $current in 开启|关闭|未知) width=12 ;; *) width=$((width - ${#current})) ;; esac
    [[ $saved != '?' ]] || saved=未知
    if (( UI_COLUMNS >= 46 )); then
        printf '  %s    %s%s%s%*s%s%s\n' "$label" "$color" "$current" "$PLAIN" "$width" '' "${saved:-未设置}" "$mark"
    else
        printf '  %s  %s%s%s\n' "$label" "$color" "$current" "$PLAIN"
        if [[ -n $saved ]]; then printf '    %s配置%s  %s%s\n' "$DIM" "$PLAIN" "$saved" "$mark"; fi
    fi
}

show_status() {
    local dir=${1:-/etc/sysctl.d} proc=${2:-/proc/sys}
    local cc queue auto persisted_cc persisted_queue cc_color=$YELLOW queue_color='' auto_color=$YELLOW
    local saved_cc saved_qdisc saved_auto
    IFS= read -r cc 2>/dev/null < "$proc/net/ipv4/tcp_congestion_control" || cc='?'
    IFS= read -r queue 2>/dev/null < "$proc/net/core/default_qdisc" || queue='?'
    IFS= read -r auto 2>/dev/null < "$proc/net/ipv4/tcp_moderate_rcvbuf" || auto='?'
    read_saved_settings "$dir/99-bbr.conf"
    persisted_cc=$saved_cc persisted_queue=$saved_qdisc
    read_saved_settings "$dir/99-tcp-auto.conf"
    if [[ $cc == bbr ]]; then
        cc_color=$GREEN
        printf '  %sBBR 已启用%s\n' "$GREEN" "$PLAIN"
    elif [[ $cc == '?' ]]; then
        warn 'BBR 状态未知'
    else
        printf '  %sBBR 未启用%s\n' "$YELLOW" "$PLAIN"
    fi
    if [[ $queue == fq ]]; then queue_color=$GREEN; fi
    if [[ $auto == 1 ]]; then auto_color=$GREEN; fi
    if (( UI_COLUMNS >= 46 )); then
        printf '  %s项目        当前值          脚本配置%s\n' "$DIM" "$PLAIN"
    fi
    status_row '拥塞控制' "$cc" "$persisted_cc" "$cc_color"
    status_row '默认队列' "$queue" "$persisted_queue" "$queue_color"
    status_row '接收调节' "$auto" "$saved_auto" "$auto_color"
    if [[ -f $dir/99-tcp-tune.conf ]]; then warn '检测到旧版 TCP 配置，历史设置仍保留。'; fi
}

render_menu() {
    banner
    show_status
    hr
    if (( UI_COLUMNS >= 54 )); then
        printf '  %s1%s  启用 BBR + fq          %s3%s  更新系统内核\n' "$CYAN" "$PLAIN" "$CYAN" "$PLAIN"
        printf '  %s2%s  TCP 自动调优           %s4%s  清理旧内核\n' "$CYAN" "$PLAIN" "$CYAN" "$PLAIN"
        printf '  %s5%s  刷新状态与网络诊断     %s0%s  退出\n' "$CYAN" "$PLAIN" "$CYAN" "$PLAIN"
    else
        printf '  %s1%s  启用 BBR + fq\n  %s2%s  TCP 自动调优\n' "$CYAN" "$PLAIN" "$CYAN" "$PLAIN"
        printf '  %s3%s  更新系统内核\n  %s4%s  清理旧内核\n' "$CYAN" "$PLAIN" "$CYAN" "$PLAIN"
        printf '  %s5%s  刷新状态与网络诊断\n  %s0%s  退出\n' "$CYAN" "$PLAIN" "$CYAN" "$PLAIN"
    fi
}

show_menu() {
    local choice menu='' last_result='' feedback_color='' action feedback
    while true; do
        if (( ${resize_pending:-0} )); then
            ui_size
            resize_pending=0
            menu=''
        fi
        if [[ -z $menu ]]; then menu=$(render_menu) || return 1; fi
        feedback=''
        if [[ -n $last_result ]]; then
            printf -v feedback '  %s%s%s\n' "$feedback_color" "$last_result" "$PLAIN"
        fi
        printf '%s\n%s  %s›%s 请选择 [0-5] ' "$menu" "$feedback" "$CYAN" "$PLAIN"
        IFS= read -r choice || return 0
        last_result='' feedback_color=$CYAN
        case "$choice" in
            1) action='启用 BBR + fq'; menu='' ;;
            2) action='TCP 自动调优'; menu='' ;;
            3) action='更新系统内核' ;;
            4) action='清理旧内核' ;;
            5) action='网络诊断'; menu='' ;;
            0) printf '\n'; info '已退出。'; return 0 ;;
            *) last_result='请输入 0 到 5 之间的编号。'; feedback_color=$YELLOW; continue ;;
        esac
        if [[ $choice != 2 ]]; then ui_section "$action"; fi
        case "$choice" in
            1) with_sysctl_lock enable_bbr ;;
            2) tcp_tune ;;
            3) upgrade_kernel_debian ;;
            4) remove_old_kernels ;;
            5) detect_network ;;
        esac || { last_result="$action 未完成，请查看上方提示。"; feedback_color=$RED; }
        if [[ $choice == 2 ]]; then continue; fi
        ui_prompt '按 Enter 返回菜单…'
        IFS= read -r _ || return 0
    done
}

main() {
    check_system
    [[ $EUID -eq 0 ]] || die '请使用 root 运行，或执行 sudo /usr/local/bin/bbr'
    [[ -t 0 ]] || die '请先下载脚本，再在交互终端运行。'
    trap 'resize_pending=1' WINCH
    show_menu
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
