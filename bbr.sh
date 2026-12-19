#!/usr/bin/env bash
PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin
export PATH
sh_ver="3.6.0"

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
scale_key=net.ipv4.tcp_window_scaling
sack_key=net.ipv4.tcp_sack
send_key=net.ipv4.tcp_wmem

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
    local file=$1 staged=$2 rule
    shift 2
    if [[ -f $file ]]; then
        awk -v pairs="$*" '
            BEGIN {
                n=split(pairs, rules, " ")
                for (i=1; i<=n; i++) {
                    split(rules[i], parts, "=")
                    replace[parts[1]]=1
                }
            }
            {
                key=$0
                if (sub(/=.*/, "", key)) {
                    gsub(/[[:space:]]/, "", key)
                    sub(/^-/,"",key)
                    gsub(/\//,".",key)
                    if (key in replace) next
                }
                print
            }' "$file" > "$staged" || return 1
        chown --reference="$file" -- "$staged" && chmod --reference="$file" -- "$staged" || return 1
    else
        printf '# Managed by Debian BBR\n' > "$staged" || return 1
        chmod 644 -- "$staged" || return 1
    fi
    for rule in "$@"; do
        printf '%s = %s\n' "${rule%%=*}" "${rule#*=}" >> "$staged" || return 1
    done
}

# 两类配置在独立子 shell 中共用备份、回读、原子提交和中断回滚。
configure_settings() (
    local mode=$1 file=$2 root=$3 key value prefix previous rule
    local staged='' state_dir='' directory committed=0 replacing=0 save=0 queue_ok=0
    local saved_cc saved_qdisc saved_auto
    local -a rules=() changed=()
    local -A before=()
    shift 3
    if [[ $mode == bbr ]]; then
        prefix=debian-bbr previous=${file##*/}
        before[$cc_key]=$(sysctl -n "$cc_key" 2>/dev/null) || return 1
        [[ -n ${before[$cc_key]} ]] || return 1
        before[$qdisc_key]=$(sysctl -n "$qdisc_key" 2>/dev/null) || before[$qdisc_key]=''
        rules=("$cc_key=bbr")
    else
        prefix=debian-bbr-auto previous=previous.conf
        for key in "$@"; do
            case "$key" in "$auto_key"|"$scale_key"|"$sack_key") ;; *) return 1 ;; esac
            value=$(sysctl -n "$key" 2>/dev/null) || continue
            [[ $value == 0 ]] || continue
            before[$key]=0
            rules+=("$key=1")
        done
        (( ${#rules[@]} )) || return 0
        save=1
    fi
    if [[ -L $file || ( -e $file && ! -f $file ) ]]; then
        error "配置路径不是普通文件：$file"
        return 1
    fi

    if [[ $mode == bbr ]]; then
        read_saved_settings "$file" || return 1
        [[ $saved_cc == bbr ]] || save=1
        if [[ ${before[$qdisc_key]} == fq ]]; then queue_ok=1; fi
        if [[ ${before[$cc_key]} == bbr && $saved_cc == bbr ]] &&
           [[ -z ${before[$qdisc_key]} || ( ${before[$qdisc_key]} == fq && $saved_qdisc == fq ) ]]; then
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
            local i restore_key
            for (( i=${#changed[@]}-1; i>=0; i-- )); do
                restore_key=${changed[i]}
                restore_setting "$restore_key" "${before[$restore_key]}" || true
            done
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
    for key in "${!before[@]}"; do
        [[ -n ${before[$key]} ]] || continue
        printf '%s = %s\n' "$key" "${before[$key]}" >> "$state_dir/runtime-before.conf" || exit 1
    done
    for rule in "${rules[@]}"; do
        key=${rule%%=*}
        value=${rule#*=}
        [[ ${before[$key]} != "$value" ]] || continue
        changed+=("$key")
        if ! apply_verified "$key" "$value"; then
            error "无法启用或验证 $key，正在恢复运行值。"
            exit 1
        fi
    done
    if [[ $mode == bbr ]]; then
        if [[ -z ${before[$qdisc_key]} ]]; then
            skip '默认队列不可读，已保留原配置。'
        elif (( ! queue_ok )); then
            changed+=("$qdisc_key")
            if apply_verified "$qdisc_key" fq; then
                queue_ok=1
            else
                restore_setting "$qdisc_key" "${before[$qdisc_key]}" || exit 1
                unset 'changed[-1]'
                skip 'fq 未能生效，已保留原队列及其配置。'
            fi
        fi
        if (( queue_ok )); then
            rules+=("$qdisc_key=fq")
            [[ $saved_qdisc == fq ]] || save=1
        fi
    fi
    if (( save )); then
        stage_settings "$file" "$staged" "${rules[@]}" || { error '生成配置失败，正在恢复运行值。'; exit 1; }
        replacing=1
        if ! mv -fT -- "$staged" "$file"; then
            error '保存配置失败，正在恢复运行值。'
            exit 1
        fi
    elif (( ! ${#changed[@]} )); then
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
        ok "已开启并验证：${rules[*]}"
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
            used=''
            if [[ "$f" == */memory.max && -r /sys/fs/cgroup/memory.current ]]; then
                read -r used < /sys/fs/cgroup/memory.current
            elif [[ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]]; then
                read -r used < /sys/fs/cgroup/memory/memory.usage_in_bytes
            fi
            [[ $used =~ ^[0-9]+$ ]] || used=$limit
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
    local dev="" dev6="" speed="" summary queues rxdrop txdrop
    local max_samples=512 result=0
    ensure_tools diagnostics || return 1
    read -r DETECT_TOTAL_MIB DETECT_FREE_MIB < <(effective_memory)
    ui_kv '有效内存' "${DETECT_TOTAL_MIB} MiB（当前可用约 ${DETECT_FREE_MIB} MiB）"
    ui_kv 'CPU 核心' "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 未知)"
    ui_kv '当前内核' "${KERNEL_RELEASE:-未知}"
    dev=$(ip -o route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
    dev6=$(ip -o -6 route show default 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev") {print $(i+1); exit}}')
    [[ -n $dev ]] || dev=$dev6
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
        if [[ -n $dev6 && $dev != "$dev6" ]]; then
            queues=$(tc qdisc show dev "$dev6" 2>/dev/null | awk '$1=="qdisc" && !seen[$2]++ {printf "%s%s",sep,$2; sep=" / "} END {print ""}')
            ui_kv 'IPv6 出口' "$dev6 · ${queues:-队列不可读取}"
        fi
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

# -O 将每个 socket 输出为一行。地址和用户信息只经过管道，不落盘。
socket_rows() {
    timeout -k 0.2s 0.8s ss "$@"
}

# 监听端口和已建立连接必须属于同一进程。无法归属的连接只做全机统计。
snapshot_rows() {
    LC_ALL=C awk -v mode="$1" -v listeners="${2:-}" '
        BEGIN {
            n=split(listeners, ids, " ")
            for (i=1; i<=n; i++) if (ids[i]!="") listen[ids[i]]=1
        }
        function local_addr(addr) {
            return addr ~ /^(127\.|\[?::1\]?:|\[?::ffff:127\.)/
        }
        function owner(    pid) {
            if (!match($0, /users:\(\("(xray(-linux-[a-zA-Z0-9_-]+)?|sing-box)",pid=[0-9]+,fd=[0-9]+\)\)/)) return ""
            pid=substr($0,RSTART,RLENGTH)
            sub(/^.*pid=/,"",pid); sub(/,.*/,"",pid)
            return pid ":" port
        }
        {
            off=($1=="LISTEN" || $1=="ESTAB")
            if ($(1+off) !~ /^[0-9]+$/ || NF<4+off) next
            src=$(3+off); dst=$(4+off)
            port=src; sub(/^.*:/,"",port)
            if (port !~ /^[0-9]+$/ || port==22 || local_addr(src)) next
            id=owner()
            if (mode=="listen") {
                if (id!="") {
                    if (++found>512) exit 1
                    print id
                }
                next
            }
            if (local_addr(dst) || /users:\(\("ssh(d|-session)?"/) next
            delete v
            for (i=5+off; i<=NF; i++) {
                k=$i; sub(/:.*/,"",k)
                x=$i; sub(/^[^:]*:/,"",x)
                if (k=="sk" && x ~ /^[0-9a-fA-F]+$/) v[k]=x
                if (k ~ /^(bbr|cubic|reno|bbr2|bbr3)$/) v["cc"]=k
                if (k ~ /^(sack|app_limited)$/) v[k]=1
                if (k=="wscale" && x ~ /^[0-9]+,[0-9]+$/) v[k]=1
                if (k=="rtt" && x ~ /^[0-9]+([.][0-9]+)?\//) v[k]=x+0
                if (k ~ /^(bytes_acked|bytes_received|data_segs_out|pmtu)$/ && x ~ /^[0-9]+$/) v[k]=x
                if (k ~ /^(sndbuf_limited|rwnd_limited|busy)$/ && x ~ /^[0-9]+ms/) v[k]=x+0
                if (k=="retrans" && x ~ /^[0-9]+\/[0-9]+$/) {sub(/^.*\//,"",x); v[k]=x}
                if (k=="skmem") {
                    m=split(x,mem,",")
                    for (j=1;j<=m;j++) {
                        if (mem[j] ~ /^tb[0-9]+$/) v["tb"]=substr(mem[j],3)
                        if (mem[j] ~ /^w[0-9]+$/) v["w"]=substr(mem[j],2)
                    }
                }
            }
            if (v["sk"]=="" || v["sk"] ~ /^(0+|ffffffffffffffff)$/) next
            cookie="s" v["sk"]
            if (seen[cookie]++) next
            print cookie, (id in listen)+0, (v["cc"]!="" ? v["cc"] : "?"),
                (v["bytes_acked"]!="" ? v["bytes_acked"] : "-"), (v["bytes_received"]!="" ? v["bytes_received"] : "0"),
                (v["busy"]!="" ? v["busy"] : "-"), v["sndbuf_limited"]+0, v["rwnd_limited"]+0,
                v["retrans"]+0, (v["data_segs_out"]!="" ? v["data_segs_out"] : "-"), v["app_limited"]+0,
                v["tb"]+0, v["w"]+0, v["wscale"]+0, v["sack"]+0, v["pmtu"]+0, v["rtt"]+0
            if (++count==512) {print "CUT"; exit}
        }'
}

# 连接只通过内核 cookie 跨轮匹配，重新建连和计数器倒退时排除该区间。
summarize_flows() {
    LC_ALL=C awk -v cap="$1" '
        $1=="ROUND" {roundno++; next}
        $1=="CUT" {limited=1; next}
        NF==17 {
            id=$1
            if (last[id]==roundno-1 && (id in previous)) {
                split(previous[id], p, " ")
                sent=$4-p[4]; received=$5-p[5]; busy=$6-p[6]
                snd=$7-p[7]; rwnd=$8-p[8]; retry=$9-p[9]; seg=$10-p[10]
                if (p[2]==$2 && p[3]==$3 && sent>=0 && received>=0 && sent+received>0 &&
                    busy>=0 && snd>=0 && rwnd>=0 && retry>=0 && seg>=0) {
                    g=$2
                    if ($3=="?" || !$16 || !p[16] || !$17 || !p[17] ||
                        $14!=p[14] || $15!=p[15]) uncertain[g]=1
                    if (!active[id]++) {
                        n[g]++
                        if ($3=="bbr") bbr[g]++
                        if ($3=="cubic") cubic[g]++
                        ws[g]+=$14; sack[g]+=$15
                        if ($17>0) {rtt[g]+=$17; nr[g]++}
                    }
                    if ($16>0 && p[16]>0 && $16<p[16]) drops[g]++
                    if ($10!="-" && p[10]!="-" && seg>0) {re[g]+=retry; segments[g]+=seg}
                    if ($4!="-" && p[4]!="-" && $6!="-" && p[6]!="-" &&
                        busy>=100 && sent>=65536 && snd+rwnd<=busy+2) {
                        tm[g]+=busy; st[g]+=snd; rt[g]+=rwnd
                        if ($11 || p[11]) app[g]++
                        # 必须看到缓冲从较小值增长到上限，此后持续受限。
                        if (roundno==2 && p[12]>0 && p[12]<cap && $12==cap) grew[id]=1
                        if (g && $3=="bbr" && grew[id] && $12==cap && $13>=cap*0.75 &&
                            $14 && $15 && !$11 && !p[11] && !retry && !rwnd && $16>0 && p[16]>0 &&
                            busy>=300 && sent>=262144 && seg>=100 && p[10]!="-" && snd>=busy*0.2)
                            hits[id]++
                    }
                }
            }
            last[id]=roundno; previous[id]=$0
        }
        END {
            if (roundno!=4) exit 1
            g=(n[1]>0)
            for (id in hits) if (hits[id]==3) strong++
            printf "%d %d %d %d %d %d %d %.1f %d %d %d %d %d %d %d %d %d %d\n",
                n[0]+n[1],n[1],n[g],bbr[g],cubic[g],ws[g],sack[g],(nr[g]?rtt[g]/nr[g]:0),
                tm[g],st[g],rt[g],re[g],segments[g],app[g],drops[g],strong,limited,uncertain[g]
        }'
}

collect_flows() (
    set -o pipefail
    export LC_ALL=C
    local listeners batch round result started=$SECONDS
    listeners=$(socket_rows -HOnltp 2>/dev/null | snapshot_rows listen) || listeners=''
    for round in 1 2 3 4; do
        if (( round>1 )); then sample_pause || exit 1; fi
        (( SECONDS-started < 5 )) || exit 1
        result=0
        batch=$(socket_rows -HOntepim state established 2>/dev/null | snapshot_rows flow "$listeners") || result=$?
        if (( result!=0 )) && ! { (( result==141 )) && [[ $batch == *$'\nCUT' ]]; }; then exit 1; fi
        printf 'ROUND\n%s\n' "$batch"
        [[ -n $batch ]] && (( SECONDS-started <= 5 )) || exit 1
    done
)

sample_pause() { sleep 1; }

# TCP 内存门限和 sockstat 的 mem 均以页计。缺字段时保留未知状态。
tcp_health() {
    local base=${1:-/proc}
    LC_ALL=C awk '
        BEGIN {pressure=failures=successes=allocated=pages=low=high=-1}
        $1=="TcpExt:" && $2 !~ /^[0-9]+$/ {
            for (i=2;i<=NF;i++) name[i]=$i
            next
        }
        $1=="TcpExt:" {
            for (i=2;i<=NF;i++) if ($i ~ /^[0-9]+$/) {
                if (name[i]=="TCPMemoryPressures") pressure=$i
                if (name[i]=="TCPMTUPFail") failures=$i
                if (name[i]=="TCPMTUPSuccess") successes=$i
            }
        }
        $1=="TCP:" {
            for (i=2;i<NF;i+=2) if ($(i+1) ~ /^[0-9]+$/) {
                if ($i=="alloc") allocated=$(i+1)
                if ($i=="mem") pages=$(i+1)
            }
        }
        NF==3 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $1>0 && $2>$1 && $3>=$2 {
            low=$1; high=$2
        }
        END {print pressure, failures, successes, allocated, pages, low, high}
    ' "$base/net/netstat" "$base/net/sockstat" "$base/sys/net/ipv4/tcp_mem" 2>/dev/null
}

# 自定义策略优先。任一来源不可检查、包含通配规则或设置过该项，均不覆盖。
setting_unmanaged() {
    local key=$1 root=${2:-} path
    local -a files=()
    for path in "$root"/etc/sysctl.conf "$root"/{etc,run,usr/local/lib,usr/lib,lib}/sysctl.d/*.conf; do
        [[ -e $path || -L $path ]] || continue
        [[ -f $path && -r $path ]] || return 1
        files+=("$path")
    done
    (( ${#files[@]} )) || return 0
    LC_ALL=C awk -v target="$key" '
        /^[[:space:]]*([#;]|$)/ {next}
        {
            sub(/=.*/, "")
            gsub(/[[:space:]]/, "")
            sub(/^-/,"")
            gsub(/\//,".")
            if ($0==target) exit 1
            if (match($0, /[*?[]/) && index(target, substr($0,1,RSTART-1))==1) exit 1
        }' "${files[@]}"
}

tcp_value() {
    local value
    IFS= read -r value 2>/dev/null < "/proc/sys/${1//.//}" || return 1
    printf '%s\n' "$value"
}

tcp_switch() {
    case "$1" in 1) printf '开启' ;; 0) printf '关闭' ;; *) printf '未知' ;; esac
}

# 仅对持续触顶的发送侧做一次运行时试调。按已分配 TCP 套接字估算额外预算。
send_budget() {
    local old=$1 current=$2 total=$3 free=$4 page_size=$5 cap=$6
    LC_ALL=C awk -v prev="$old" -v now="$current" -v total="$total" -v free="$free" \
        -v page="$page_size" -v cap="$cap" 'BEGIN {
        if (split(prev,a)!=7 || split(now,b)!=7) exit 1
        for (i=1;i<=7;i++) if (a[i]!~/^[0-9]+$/ || b[i]!~/^[0-9]+$/) exit 1
        if (a[1]!=b[1] || a[2]!=b[2] || a[3]>b[3] || a[5]>=a[6] || b[5]>=b[6]) exit 1
        if (a[6]!=b[6] || a[7]!=b[7] || b[6]>=b[7] || a[4]<2 || b[4]<2) exit 1
        if (total!~/^[0-9]+$/ || free!~/^[0-9]+$/ || page!~/^[0-9]+$/ || cap!~/^[0-9]+$/) exit 1
        if (total<1024 || free<512 || free<total/3 || page<4096 || cap<65536 || int(cap*1.25)>16*1048576) exit 1
        sockets=(a[4]>b[4] ? a[4] : b[4])
        extra=int(cap/4)
        if (extra*sockets>free*1048576/8 || extra*sockets>(b[6]-b[5])*page/2) exit 1
        print cap+extra
    }'
}

# /run 备份同时用作本次启动的标记；重启后由系统恢复原策略。
try_send_limit() (
    local expected=$1 initial=$2 backup=${3:-/run/debian-bbr-wmem-before.conf}
    local current total free health page_size minimum normal maximum target actual switch pending=0
    [[ ! -e $backup && ! -L $backup ]] || { skip '本次启动已试调过发送上限。'; return 0; }
    setting_unmanaged "$send_key" || { skip '已有发送缓冲配置或配置来源不明确。'; return 0; }
    for switch in "$auto_key" "$scale_key" "$sack_key"; do
        [[ $(tcp_value "$switch") == 1 ]] || { skip 'TCP 基础开关已变化或不可读。'; return 0; }
    done
    current=$(sysctl -n "$send_key" 2>/dev/null) || return 0
    [[ $current == "$expected" ]] || { skip '发送上限已变化。'; return 0; }
    read -r minimum normal maximum <<< "$current"
    [[ $minimum =~ ^[0-9]+$ && $normal =~ ^[0-9]+$ && $maximum =~ ^[0-9]+$ ]] || return 0
    (( minimum>0 && normal>=minimum && maximum>=normal )) || return 0
    read -r total free < <(effective_memory) || return 0
    health=$(tcp_health) || return 0
    page_size=$(getconf PAGESIZE) || return 0
    target=$(send_budget "$initial" "$health" "$total" "$free" "$page_size" "$maximum") ||
        { skip '内存余量、TCP 压力或 MTU 证据不足，保留发送上限。'; return 0; }
    umask 077
    set -C
    printf '%s = %s\n' "$send_key" "$current" > "$backup" || return 1
    set +C
    rollback_send() {
        trap '' HUP INT TERM
        if (( pending )); then
            if restore_setting "$send_key" "$current"; then
                rm -f -- "$backup"
            else
                error "请检查备份：$backup"
            fi
        fi
    }
    trap rollback_send EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    pending=1
    if ! sysctl -w "$send_key=$minimum $normal $target" >/dev/null 2>&1 ||
       ! actual=$(sysctl -n "$send_key" 2>/dev/null) ||
       [[ ${actual//$'\t'/ } != "$minimum $normal $target" ]]; then
        error '发送上限验证失败，正在恢复。'
        exit 1
    fi
    pending=0
    ok "临时调整 TCP 发送上限 $maximum → $target 字节，重启后失效。"
    ui_detail "立即恢复：sysctl -p $backup"
)

# 持锁后再查自定义配置和实时参数，避免误覆盖其他工具的设置。
apply_auto_tcp_plan() {
    local file=$1 root=$2 key
    local -a accepted=()
    shift 2
    for key in "$@"; do
        if setting_unmanaged "$key"; then
            accepted+=("$key")
        else
            skip "$key 已有配置或无法确认来源。"
        fi
    done
    (( ${#accepted[@]} )) || return 0
    configure_settings auto "$file" "$root" "${accepted[@]}"
}

# 自动调优不读取用户输入，不装包，不在持锁期间等待采样。
tcp_tune() {
    local tcp_auto scale sack mtu send receive core_send core_receive cap result initial final actual
    local total free pressure failed passed pages low high old_pressure old_fail old_pass
    local all=0 proxy=0 count=0 bbr cubic ws=0 negotiated=0 rtt busy snd rwnd retry seg app drops strong=0 cut=0 uncertain=1
    local scope='全机' summary='无有效样本' reason='未发现持续触顶' changes='' key
    local -a plan=()

    ui_section 'TCP 自动调优'
    tcp_auto=$(tcp_value "$auto_key") || tcp_auto=''
    scale=$(tcp_value "$scale_key") || scale=''
    sack=$(tcp_value "$sack_key") || sack=''
    mtu=$(tcp_value net.ipv4.tcp_mtu_probing) || mtu=''
    send=$(tcp_value "$send_key") || send=''
    receive=$(tcp_value net.ipv4.tcp_rmem) || receive=''
    core_send=$(tcp_value net.core.wmem_max) || core_send=''
    core_receive=$(tcp_value net.core.rmem_max) || core_receive=''
    read -r _ _ cap <<< "$send"
    [[ $cap =~ ^[0-9]+$ ]] || cap=''
    receive=${receive##*[[:space:]]}
    [[ $receive =~ ^[0-9]+$ ]] || receive=''
    read -r total free < <(effective_memory) || { total='?'; free='?'; }
    ui_kv '有效内存' "${total} MiB · 可用约 ${free} MiB"
    ui_kv '接收调节' "$(tcp_switch "$tcp_auto")"
    ui_kv '窗口扩大' "$(tcp_switch "$scale")"
    ui_kv '选择确认' "$(tcp_switch "$sack")"
    ui_kv '发送上限' "TCP ${cap:-未知} · core ${core_send:-未知} 字节"
    ui_kv '接收上限' "TCP ${receive:-未知} · core ${core_receive:-未知} 字节"
    initial=$(tcp_health) || initial=''
    read -r old_pressure old_fail old_pass _ <<< "$initial"

    if command -v ss &>/dev/null && command -v timeout &>/dev/null; then
        info '正在采样现有 TCP 连接，约 3 秒…'
        if result=$(set -o pipefail; collect_flows | summarize_flows "$cap"); then
            read -r all proxy count bbr cubic ws negotiated rtt busy snd rwnd retry seg app drops strong cut uncertain <<< "$result"
        fi
    else
        skip '缺少 ss 或 timeout，略过连接分析。'
    fi
    final=$(tcp_health) || final=''
    read -r pressure failed passed _ pages low high <<< "$final"
    if [[ -z $initial || -z $final ]] || (( old_pressure<0 || pressure<old_pressure || pages<0 || low<=0 || high<=low )); then
        ui_kv 'TCP 内存' '未知'
    elif (( pressure>old_pressure || pages>=high )); then
        warn 'TCP 内存已达到压力阈值或采样期间触发过压力事件。'
    elif (( pages>=low )); then
        ui_kv 'TCP 内存' '处于压力恢复区间，跳过扩容'
    else
        ui_kv 'TCP 内存' '低于压力恢复阈值'
    fi
    if [[ -n $initial && -n $final ]] && (( old_fail>=0 && failed>=old_fail && old_pass>=0 && passed>=old_pass )); then
        ui_kv 'MTU 探测' "模式 ${mtu:-未知} · 全机新增失败 $((failed-old_fail)) / 成功 $((passed-old_pass))"
        if (( failed>old_fail )); then warn '检测到 MTU 探测失败，无法据此确定黑洞。'; fi
    else
        ui_kv 'MTU 探测' "模式 ${mtu:-未知} · 无可用计数"
    fi

    if (( count>0 )); then
        if (( proxy>0 )); then scope='代理入站'; fi
        summary="$scope $count 条 · BBR $bbr"
        ui_kv '活跃连接' "共 $all 条 · 识别到代理入站 $proxy 条"
        ui_kv "$scope" "BBR $bbr · CUBIC $cubic · 其他或未知 $((count-bbr-cubic))"
        ui_kv '协商结果' "窗口扩大 $ws/$count · SACK $negotiated/$count"
        if [[ $rtt != 0.0 ]]; then ui_kv '平均 RTT' "$rtt ms"; fi
        if (( busy>0 )); then
            ui_kv '发送受限' "本机缓冲 $((100*snd/busy))% · 对端窗口 $((100*rwnd/busy))%（占发送忙时）"
            if (( app>0 )); then ui_detail "含应用供数受限标记的区间：$app"; fi
        else
            skip '有效发送量不足，无法判断发送受限比例。'
        fi
        if (( seg>0 )); then
            ui_kv '重传增量' "$retry 段 · 同期发出 $seg 个数据段"
            summary+=" · 重传 $retry 段"
        else
            ui_kv '重传增量' '未知'
        fi
        if (( drops>0 )); then warn "观察到 $drops 次路径 MTU 降低。"; fi
        if (( uncertain )); then ui_detail 'TCP 连接信息不完整或不一致，仅作诊断。'; fi
        if (( cut )); then ui_detail '单轮已达 512 条上限，仅作诊断。'; fi
    else
        skip '没有可比的活跃连接或采样不完整。'
    fi

    # 接收自动调节可直接确认。另两项需明确的代理样本，且未发现相反的协商结果。
    if [[ $tcp_auto == 0 ]]; then plan+=("$auto_key"); fi
    if (( proxy>0 && !cut && !uncertain )); then
        if [[ $scale == 0 && $ws == 0 ]]; then plan+=("$scale_key"); fi
        if [[ $sack == 0 && $negotiated == 0 ]]; then plan+=("$sack_key"); fi
    fi
    if (( proxy==0 || cut || uncertain )); then
        reason='入站样本不足'
    elif (( busy==0 )) || [[ -z $cap ]]; then
        reason='发送数据不足'
    elif (( retry || rwnd || app || drops )); then
        reason='存在其他受限迹象'
    elif [[ -z $initial || -z $final ]] || (( old_pressure<0 || pressure!=old_pressure ||
        pages<0 || pages>=low || high<=low || old_fail<0 || failed!=old_fail || old_pass<0 || passed<old_pass )); then
        reason='内存压力或 MTU 状态未通过检查'
    elif (( strong>=2 )) && [[ $tcp_auto == 1 && $scale == 1 && $sack == 1 && $cap =~ ^[1-9][0-9]*$ ]]; then
        reason=''
    fi
    if (( ${#plan[@]} )) || [[ -z $reason ]]; then
        if ! command -v sysctl &>/dev/null || ! command -v flock &>/dev/null; then
            last_result="$summary · 缺少写入工具，已跳过"
            return 0
        fi
    fi
    if (( ${#plan[@]} )); then
        with_sysctl_lock apply_auto_tcp_plan /etc/sysctl.d/99-tcp-auto.conf /var/backups "${plan[@]}" || return 1
        for key in "${plan[@]}"; do
            [[ $(tcp_value "$key") == 1 ]] || continue
            case $key in
                "$auto_key") changes+=' 接收调节' ;;
                "$scale_key") changes+=' 窗口扩大' ;;
                "$sack_key") changes+=' SACK' ;;
            esac
        done
    elif [[ -z $reason ]]; then
        with_sysctl_lock try_send_limit "$send" "$initial" || return 1
        if actual=$(tcp_value "$send_key") && [[ -n $actual && $actual != "$send" ]]; then
            changes=' 临时发送上限'
        fi
    else
        skip "$reason，保留缓冲区上限。"
    fi
    if [[ -n $changes ]]; then
        last_result="$summary · 已更新$changes"
    else
        last_result="$summary · 未修改配置"
    fi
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
        printf '\n  %s项目        当前值          脚本配置%s\n' "$DIM" "$PLAIN"
    fi
    status_row '拥塞控制' "$cc" "$persisted_cc" "$cc_color"
    status_row '默认队列' "$queue" "$persisted_queue" "$queue_color"
    status_row '接收调节' "$auto" "$saved_auto" "$auto_color"
    if [[ -f $dir/99-tcp-tune.conf ]]; then warn '检测到旧版 TCP 配置，历史设置仍保留。'; fi
}

render_menu() {
    banner
    show_status
    printf '\n  %s网络配置%s\n' "$BOLD$CYAN" "$PLAIN"
    printf '    %s1%s   启用 BBR + fq\n' "$CYAN" "$PLAIN"
    printf '    %s2%s   TCP 自动调优\n' "$CYAN" "$PLAIN"
    printf '\n  %s内核维护%s\n' "$BOLD$CYAN" "$PLAIN"
    printf '    %s3%s   更新系统内核\n' "$CYAN" "$PLAIN"
    printf '    %s4%s   清理旧内核\n' "$CYAN" "$PLAIN"
    printf '\n'
    hr
    printf '    %s5%s   刷新状态与网络诊断\n' "$CYAN" "$PLAIN"
    printf '    %s0%s   退出\n' "$CYAN" "$PLAIN"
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
        printf '%s\n\n%s  %s›%s 请选择 [0-5] ' "$menu" "$feedback" "$CYAN" "$PLAIN"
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
    if [[ ${1:-} == --auto && $# == 1 ]]; then
        local last_result=''
        tcp_tune || return 1
        info "$last_result"
        return 0
    fi
    (( $# == 0 )) || die '用法：bbr 或 bbr --auto'
    [[ -t 0 ]] || die '请先下载脚本，再在交互终端运行。'
    trap 'resize_pending=1' WINCH
    show_menu
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
