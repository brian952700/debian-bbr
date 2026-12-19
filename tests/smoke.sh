#!/usr/bin/env bash
# All mutating system commands below are mocked. No sysctl/apt writes occur.
set -eo pipefail
cd "$(dirname "$0")/.."
source ./bbr.sh
fail() { echo "FAIL: $*" >&2; exit 1; }
for version in 12 12.9 13 13.1 14 20; do
    is_supported_system debian "$version" || fail "rejected Debian $version"
done
for version in 11 10 '' sid testing invalid 13.testing 12.; do
    if is_supported_system debian "$version"; then fail "accepted Debian $version"; fi
done
for id in ubuntu centos rhel fedora linuxmint; do
    if is_supported_system "$id" 24; then fail "accepted $id"; fi
done
check_system
[[ -n "$VER" && -n "$ARCH" && -n "$KERNEL_RELEASE" ]] || fail 'missing system info'

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
# Keep simulated live sysctl values in files so command substitutions share state.
bbr_conf="$tmp/bbr-test/99-bbr.conf"
bbr_cc_key=net.ipv4.tcp_congestion_control
bbr_qdisc_key=net.core.default_qdisc
mkdir -p -- "${bbr_conf%/*}"
reset_bbr_test() {
    printf '%s\n' 'cubic' > "$tmp/$bbr_cc_key"
    printf '%s\n' 'fq_codel' > "$tmp/$bbr_qdisc_key"
    printf '%s\n' '# prior config' 'net.ipv4.tcp_sack = 1' > "$bbr_conf"
    cp -- "$bbr_conf" "$tmp/bbr-before.conf"
    : > "$tmp/bbr-writes"
}
sysctl() {
    local key="${2%%=*}" value="${2#*=}"
    case "$1" in
        -n)
            if [[ ${BBR_TEST_MODE:-ok} == unreadable_queue && $key == "$bbr_qdisc_key" ]]; then return 1; fi
            cat -- "$tmp/$key"
            ;;
        -w)
            printf '%s\n' "$2" >> "$tmp/bbr-writes"
            case "${BBR_TEST_MODE:-ok}:$value" in
                deny_bbr:bbr|deny_fq:fq) return 1 ;;
                missing_fq_readback:fq) return 0 ;;
            esac
            printf '%s\n' "$value" > "$tmp/$key"
            ;;
        *) return 1 ;;
    esac
}

reset_bbr_test
if BBR_TEST_MODE=deny_bbr enable_bbr "$bbr_conf" "$tmp/backup-bbr-denied"; then fail 'rejected BBR reported success'; fi
cmp -s "$bbr_conf" "$tmp/bbr-before.conf" || fail 'rejected BBR changed persistence'
[[ $(cat "$tmp/$bbr_qdisc_key") == fq_codel ]] || fail 'rejected BBR changed queue'
[[ $(cat "$tmp/bbr-writes") == "$bbr_cc_key=bbr" ]] || fail 'rejected BBR led to extra writes'

reset_bbr_test
BBR_TEST_MODE=deny_fq enable_bbr "$bbr_conf" "$tmp/backup-fq-denied"
[[ $(cat "$tmp/$bbr_cc_key") == bbr ]] || fail 'fq rejection prevented BBR'
[[ $(cat "$tmp/$bbr_qdisc_key") == fq_codel ]] || fail 'fq rejection changed queue'
grep -Fxq "$bbr_cc_key = bbr" "$bbr_conf" || fail 'BBR missing from persistent config'
if grep -Fq "$bbr_qdisc_key" "$bbr_conf"; then fail 'rejected fq persisted'; fi
grep -Fxq 'net.ipv4.tcp_sack = 1' "$bbr_conf" || fail 'unrelated config entry removed'

reset_bbr_test
BBR_TEST_MODE=missing_fq_readback enable_bbr "$bbr_conf" "$tmp/backup-fq-unverified"
if grep -Fq "$bbr_qdisc_key" "$bbr_conf"; then fail 'unverified fq persisted'; fi

reset_bbr_test
mv() { return 1; }
if enable_bbr "$bbr_conf" "$tmp/backup-bbr-save-failed"; then fail 'save failure reported success'; fi
unset -f mv
[[ $(cat "$tmp/$bbr_cc_key") == cubic ]] || fail 'BBR was not rolled back'
[[ $(cat "$tmp/$bbr_qdisc_key") == fq_codel ]] || fail 'queue was not rolled back'
cmp -s "$bbr_conf" "$tmp/bbr-before.conf" || fail 'save failure changed persistence'

reset_bbr_test
enable_bbr "$bbr_conf" "$tmp/backup-bbr-ok"
grep -Fxq "$bbr_qdisc_key = fq" "$bbr_conf" || fail 'verified fq missing from config'
: > "$tmp/bbr-writes"
enable_bbr "$bbr_conf" "$tmp/backup-bbr-repeat"
[[ ! -s "$tmp/bbr-writes" && ! -e "$tmp/backup-bbr-repeat" ]] || fail 'unchanged settings re-applied on repeat'
for mode in deny_fq unreadable_queue missing_fq_readback; do
    reset_bbr_test
    printf '%s\n' '-net/core/default_qdisc = fq_codel' >> "$bbr_conf"
    BBR_TEST_MODE=$mode enable_bbr "$bbr_conf" "$tmp/$mode"
    grep -Fxq -- '-net/core/default_qdisc = fq_codel' "$bbr_conf" || fail 'old queue rule lost'
    grep -Fxq "$bbr_cc_key = bbr" "$bbr_conf" || fail 'BBR missing after queue skip'
    cp -a "$bbr_conf" "$tmp/after-$mode"
    BBR_TEST_MODE=$mode enable_bbr "$bbr_conf" "$tmp/repeat-$mode"
    cmp -s "$bbr_conf" "$tmp/after-$mode" || fail 'repeat changed the existing config'
    ! compgen -G "$tmp/repeat-$mode/debian-bbr.*" >/dev/null || fail 'duplicate backup'
done

reset_bbr_test
mv() { kill -HUP "$BASHPID"; }
if enable_bbr "$bbr_conf" "$tmp/hup-bbr"; then fail 'HUP was ignored'; fi
unset -f mv
[[ $(cat "$tmp/$bbr_cc_key") == cubic && $(cat "$tmp/$bbr_qdisc_key") == fq_codel ]] || fail 'HUP rollback failed'
cmp -s "$bbr_conf" "$tmp/bbr-before.conf" || fail 'HUP replaced config'
! compgen -G "${bbr_conf%/*}/.debian-bbr.*" >/dev/null || fail 'orphaned BBR staging file'
echo 'PASS: BBR and fq verification, rollback and idempotence'

# Running kernel identification, flavour retention and APT's simulated plan.
kernel_case=known
kernel_fallback=available
apt_plan=expected
apt_log="$tmp/kernel-apt.log"
systemd-detect-virt() { [[ "$kernel_case" == container ]]; }
uname() { printf '%s\n' '6.1.0-18-amd64'; }
dpkg-query() {
    case "$1" in
        -S)
            [[ "$kernel_case" != unknown ]] || return 1
            if [[ "$kernel_case" == multiple_owners ]]; then
                printf '%s\n' 'linux-image-6.1.0-18-amd64:amd64, another-package: /boot/vmlinuz-6.1.0-18-amd64'
            elif [[ "$kernel_case" == unsigned ]]; then
                printf '%s\n' 'linux-image-6.1.0-18-amd64-unsigned: /boot/vmlinuz-6.1.0-18-amd64'
            else
                printf '%s\n' 'linux-image-6.1.0-18-amd64:amd64: /boot/vmlinuz-6.1.0-18-amd64'
            fi
            ;;
        -W)
            if [[ "$*" == *'linux-image-amd64' ]]; then
                printf '%s' 'installed'
            elif [[ "$kernel_case" == unsigned ]]; then
                printf '%s\n' \
                    'installed linux-image-6.1.0-16-amd64-unsigned' \
                    'installed linux-image-6.1.0-18-amd64-unsigned' \
                    'installed linux-image-6.1.0-19-amd64-unsigned' \
                    'installed linux-image-6.12.0-1-amd64-unsigned'
            else
                printf '%s\n' \
                    'installed linux-image-6.1.0-17-amd64' \
                    'installed linux-image-6.1.0-18-amd64' \
                    'installed linux-image-6.1.0-19-amd64' \
                    'installed linux-image-6.12.0-1-amd64' \
                    'installed linux-image-6.1.0-15-cloud-amd64' \
                    'installed linux-image-6.1.0-14-amd64-unsigned' \
                    'config-files linux-image-6.1.0-16-amd64'
            fi
            ;;
        *) return 1 ;;
    esac
}
kernel_has_boot_files() { [[ "$kernel_fallback" == available ]]; }
apt-get() {
    if [[ "$1" == -s ]]; then
        case "$apt_plan" in
            expected) printf 'Purg %s [1]\n' "${!#}" ;;
            unexpected) printf 'Purg %s [1]\nPurg linux-image-cloud-amd64 [1]\n' "${!#}" ;;
            reconfigure) printf 'Purg %s [1]\nConf another-package (1)\n' "${!#}" ;;
            unknown) printf 'Unknown operation %s\n' "${!#}" ;;
            failure) return 1 ;;
        esac
    else
        printf '%s\n' "$*" >> "$apt_log"
    fi
}

[[ $(kernel_package_flavour linux-image-6.12.86+deb13.1-cloud-amd64) == cloud-amd64 ]]
[[ $(kernel_package_flavour linux-image-6.1.0-18-amd64-unsigned) == amd64 ]]
remove_old_kernels <<< y
[[ $(cat "$apt_log") == *'purge -- linux-image-6.1.0-17-amd64' ]]
[[ $(cat "$apt_log") == *'APT::Get::Assume-Yes=false'* ]]
: > "$apt_log"
kernel_case=unsigned
remove_old_kernels <<< y
[[ $(cat "$apt_log") == *'purge -- linux-image-6.1.0-16-amd64-unsigned' ]]
: > "$apt_log"
kernel_case=known
remove_old_kernels <<< n
[[ ! -s "$apt_log" ]]
for rejected_plan in unexpected reconfigure unknown failure; do
    apt_plan="$rejected_plan"
    if remove_old_kernels <<< y; then
        printf 'Unsafe APT simulation accepted: %s\n' "$apt_plan" >&2
        exit 1
    fi
    [[ ! -s "$apt_log" ]]
done
apt_plan=expected
kernel_fallback=missing
remove_old_kernels <<< y
[[ ! -s "$apt_log" ]]
kernel_fallback=available
for kernel_case in unknown multiple_owners container; do
    remove_old_kernels <<< y
    upgrade_kernel_debian <<< y
    [[ ! -s "$apt_log" ]]
done
kernel_case=known
df() { printf 'Avail IFree\n250 5000\n'; }
upgrade_kernel_debian <<< y
[[ $(tail -n 1 "$apt_log") == '--no-remove install -y -- linux-image-amd64' ]]
: > "$apt_log"
df() { printf 'Avail IFree\n250 0\n'; }
if upgrade_kernel_debian <<< y; then
    printf '%s\n' 'Kernel update did not stop on zero free inodes' >&2
    exit 1
fi
[[ ! -s "$apt_log" ]]
unset -f df systemd-detect-virt uname dpkg-query apt-get kernel_has_boot_files
printf '%s\n' 'Kernel maintenance checks passed'

read_socket_details() {
    cat <<'EOF'
0 0 192.0.2.1:443 198.51.100.1:50000
    cubic rtt:100/10 cwnd:10
0 0 192.0.2.1:443 198.51.100.2:50000
    bbr rtt:150/10 cwnd:10
0 0 [2001:db8::1]:443 [2001:db8::2]:50000
    bbr rtt:200/10 cwnd:10
0 0 192.0.2.1:443 198.51.100.3:50000
    bbr rtt:250/10 cwnd:10
0 0 192.0.2.1:443 198.51.100.4:50000
    bbr rtt:300/10 cwnd:10
0 0 127.0.0.1:443 127.0.0.1:50000
    cubic rtt:0.001/0.001
0 0 [::1]:443 [::1]:50000
    cubic rtt:0.001/0.001
EOF
}
[[ $(read_socket_details | parse_socket_rtts 512 | rtt_summary) == '5 200.000 250.000' ]] || fail 'RTT parsing/loopback exclusion'
[[ $(printf '' | parse_socket_rtts 512 | rtt_summary) == '0 0 0' ]] || fail 'empty RTT parsing'
[[ $(printf '10\n90\n' | rtt_summary) == '2 50.000 90.000' ]] || fail 'incorrect median for even samples'
[[ $(read_socket_details | parse_socket_rtts 2 | rtt_summary) == '2 125.000 150.000' ]] || fail 'RTT sample limit ignored'
effective_memory() { echo '2048 600'; }
ip() { return 0; }
tc() { return 0; }
ss() { return 0; }
detect_network
[[ "$DETECT_SAMPLES $DETECT_MEDIAN_MS $DETECT_P75_MS" == '5 200.000 250.000' ]] || fail 'diagnostic result'
read_socket_details() { return 124; }
detect_network
[[ "$DETECT_SAMPLES" == 0 ]] || fail 'ss timeout not handled'
read_socket_details() {
    awk 'BEGIN {for (i=1; i<=50000; ++i) print "0 0 192.0.2.1:443 198.51.100.1:50000\n    bbr rtt:32/1"}'
}
detect_network
[[ "$DETECT_SAMPLES $DETECT_MEDIAN_MS" == '512 32.000' ]] || fail 'early close discarded valid samples'
read_socket_details() { printf '    bbr rtt:20/2\n'; return 141; }
detect_network
[[ $DETECT_SAMPLES == 0 ]] || fail 'unexpected SIGPIPE accepted'
read_socket_details() { printf '    bbr rtt:20/2\n'; return 124; }
detect_network
[[ $DETECT_SAMPLES == 0 ]] || fail 'partial timeout accepted'

sysctl() {
    if [[ "$1" == -n ]]; then
        [[ ${AUTO_MODE:-ok} != unreadable ]] || return 1
        cat "$tmp/auto-state"
    elif [[ "$1" == -w ]]; then
        printf '%s\n' "$2" >> "$tmp/auto-writes"
        [[ ${AUTO_MODE:-ok} != deny ]] || return 1
        [[ ${AUTO_MODE:-ok} != no_effect ]] || return 0
        printf '%s\n' "${2##*=}" > "$tmp/auto-state"
    else
        return 1
    fi
}
echo 0 > "$tmp/auto-state"
plan='net.ipv4.tcp_moderate_rcvbuf = 1'
mkdir -p "$tmp/conf"
configure_settings auto "$tmp/conf/auto.conf" "$tmp/backups" "$auto_key" < /dev/null
[[ $(cat "$tmp/auto-state") == 1 ]] || fail 'auto tuning not enabled'
grep -Fx "$plan" "$tmp/conf/auto.conf" || fail 'not persisted'
grep -Fx 'net.ipv4.tcp_moderate_rcvbuf = 0' "$tmp"/backups/*/runtime-before.conf || fail 'missing runtime backup'
markers=("$tmp"/backups/*/no-previous-config)
[[ -f "${markers[0]}" ]] || fail 'missing absence marker'

echo 'previous config' > "$tmp/conf/auto.conf"
echo 0 > "$tmp/auto-state"
AUTO_MODE=deny
if configure_settings auto "$tmp/conf/auto.conf" "$tmp/denied" "$auto_key" < /dev/null; then fail 'denied write reported success'; fi
[[ $(cat "$tmp/conf/auto.conf") == 'previous config' ]] || fail 'denied write changed persistence'
AUTO_MODE=no_effect
if configure_settings auto "$tmp/conf/auto.conf" "$tmp/no-effect" "$auto_key" < /dev/null; then fail 'unverified write persisted'; fi
[[ $(cat "$tmp/conf/auto.conf") == 'previous config' ]] || fail 'no-effect write changed persistence'
AUTO_MODE=ok
mv() { return 1; }
if configure_settings auto "$tmp/conf/auto.conf" "$tmp/save-failure" "$auto_key" < /dev/null; then fail 'save failure hidden'; fi
[[ $(cat "$tmp/auto-state") == 0 ]] || fail 'save failure did not restore runtime'
[[ $(cat "$tmp/conf/auto.conf") == 'previous config' ]] || fail 'save failure changed persistence'
unset -f mv

for signal in HUP TERM INT; do
    echo 0 > "$tmp/auto-state"
    mv() { kill -s "$signal" "$BASHPID"; }
    if configure_settings auto "$tmp/conf/auto.conf" "$tmp/interrupt-$signal" "$auto_key"; then fail "ignored $signal"; fi
    unset -f mv
    [[ $(cat "$tmp/auto-state") == 0 ]] || fail "no rollback on $signal"
    [[ $(cat "$tmp/conf/auto.conf") == 'previous config' ]] || fail "config changed on $signal"
    ! compgen -G "$tmp/conf/.debian-bbr.*" >/dev/null || fail 'orphaned TCP staging file'
done
printf '%s\n' '# existing comment' 'net.ipv4.tcp_sack = 1' '-net/ipv4/tcp_moderate_rcvbuf = 0' > "$tmp/conf/auto.conf"
chmod 600 "$tmp/conf/auto.conf"
configure_settings auto "$tmp/conf/auto.conf" "$tmp/preserve" "$auto_key"
grep -Fxq '# existing comment' "$tmp/conf/auto.conf"
grep -Fxq 'net.ipv4.tcp_sack = 1' "$tmp/conf/auto.conf"
[[ $(grep -c tcp_moderate_rcvbuf "$tmp/conf/auto.conf") == 1 ]]
[[ $(stat -c %a "$tmp/conf/auto.conf") == 600 ]]
previous_files=("$tmp"/preserve/*/previous.conf)
[[ -f ${previous_files[0]} ]]
# Recheck under lock and skip concurrent changes.
: > "$tmp/auto-writes"
configure_settings auto "$tmp/conf/auto.conf" "$tmp/concurrent" "$auto_key"
[[ ! -s $tmp/auto-writes && ! -d $tmp/concurrent ]]

# A signal immediately after rename must keep disk and runtime in sync.
echo 0 > "$tmp/auto-state"
mv() { command mv "$@" || return 1; kill -HUP "$BASHPID"; }
if configure_settings auto "$tmp/conf/committed.conf" "$tmp/post-commit" "$auto_key"; then fail 'HUP did not interrupt'; fi
unset -f mv
grep -Fxq "$plan" "$tmp/conf/committed.conf" || fail 'new config missing'
[[ $(cat "$tmp/auto-state") == 1 ]] || fail 'post-commit signal rolled back a saved value'

# The same inbound sockets must be observed across all four rounds.
(
    sample_pause() { :; }
    socket_rows() {
        local id tb=4194304 owner=xray cc=bbr extra='' pmtu=1500 delta
        if [[ $1 == -HOnltp ]]; then
            [[ $scenario != unknown ]] || return 1
            echo 'LISTEN 0 4096 *:443 *:* users:(("xray",pid=123,fd=9))'
            return 0
        fi
        [[ $2 == state && $3 == established ]] || return 1
        delta=$round
        if (( round==1 )); then tb=2097152; fi
        case $scenario in
            fixed) tb=4194304 ;;
            owner) owner=sing-box; extra='app_limited' ;;
            pid) owner=nginx ;;
            cubic) cc=cubic ;;
            retrans) extra="retrans:0/$round" ;;
            rwnd) extra="rwnd_limited:${round}0ms" ;;
            app) extra='app_limited' ;;
            mtu) if (( round>=3 )); then pmtu=1400; fi ;;
            reset) if (( round==3 )); then delta=1; fi ;;
            missing) extra=''; pmtu=0 ;;
        esac
        for id in ab1 ab2; do
            if [[ $scenario == churn ]]; then id+=$round; fi
            printf '0 0 [2001:db8::1]:443 [2001:db8::2]:50000 users:(("%s",pid=123,fd=10)) ino:1 sk:%s skmem:(r0,rb1,t0,tb%s,f0,w3800000,o0,bl0,d0) %s sack wscale:7,7 pmtu:%s rtt:100/2 bytes_acked:%s data_segs_out:%s busy:%sms sndbuf_limited:%sms(50.0%%) %s\n' \
                "$owner" "$id" "$tb" "$cc" "$pmtu" "$((delta*500000))" "$((delta*400))" "$((delta*800))" "$((delta*400))" "$extra"
        done
        echo "ESTAB 0 0 192.0.2.1:50123 198.51.100.1:443 users:((\"xray\",pid=123,fd=88)) sk:ff0 cubic bytes_acked:$round"
        echo "0 0 192.0.2.1:443 198.51.100.1:50001 users:((\"xray\",pid=456,fd=44)) sk:ff1 cubic bytes_acked:$round"
        echo "0 0 127.0.0.1:443 127.0.0.1:456 sk:ff2 cubic bytes_acked:$round"
        echo "0 0 [::1]:443 [::1]:456 sk:ff3 cubic bytes_acked:$round"
        echo "0 0 192.0.2.1:2233 198.51.100.1:50002 users:((\"sshd\",pid=1,fd=2)) sk:ff4 cubic bytes_acked:$round"
        if [[ $scenario == timeout ]]; then return 124; fi
    }
    scenario=ok
    snapshot=$(collect_flows)
    if [[ $snapshot == *'2001:'* || $snapshot == *'users:'* || $snapshot == *'192.0.'* ]]; then fail 'leaked addresses or processes'; fi
    report=$(summarize_flows 4194304 <<< "$snapshot")
    [[ $report == '4 2 2 2 0 2 2 100.0 4800 2400 0 0 2400 0 0 2 0' ]] || fail "unexpected TCP summary $report"
    for scenario in fixed owner pid cubic retrans rwnd app reset missing churn unknown; do
        report=$(collect_flows | summarize_flows 4194304)
        [[ $report == *' 0 0' ]] || fail "$scenario produced false growth evidence: $report"
    done
    scenario=mtu
    report=$(collect_flows | summarize_flows 4194304)
    [[ $report == *' 2 2 0' ]] || fail 'PMTU decline not detected'
    scenario=timeout
    if collect_flows | summarize_flows 4194304; then fail 'incomplete report accepted'; fi
    awk 'BEGIN {for(i=1;i<=513;i++) print "0 0 192.0.2.1:443 198.51.100.1:80 sk:" i}' > "$tmp/oversize"
    snapshot_rows flow < "$tmp/oversize" > "$tmp/capped"
    [[ $(wc -l < "$tmp/capped") == 513 && $(tail -1 "$tmp/capped") == CUT ]] || fail 'missing cutoff'

    # Exercise the actual decision without touching /run, sysctl, or the network.
    flock() { :; }
    with_sysctl_lock() { printf '%s\n' "$1" >> "$tmp/decisions"; }
    tcp_value() {
        case $1 in
            "$auto_key") echo 1 ;;
            "$scale_key"|"$sack_key") echo "$switches" ;;
            "$send_key") echo '4096 16384 4194304' ;;
            *) return 1 ;;
        esac
    }
    tcp_health() { echo '0 0 0 10 100 65536 90000'; }
    switches=1
    scenario=ok
    tcp_tune < /dev/null
    [[ $(cat "$tmp/decisions") == try_send_limit ]] || fail 'valid candidate was missed'
    : > "$tmp/decisions"
    for scenario in timeout unknown mtu retrans rwnd reset churn app; do
        tcp_tune < /dev/null > "$tmp/out"
        [[ ! -s $tmp/decisions ]] || fail "unsafe write for $scenario"
    done
    switches=0
    scenario=ok
    tcp_tune < /dev/null > "$tmp/out"
    [[ ! -s $tmp/decisions ]] || fail 'negotiated connection contradicts switches'
    collect_flows() { printf 'ok\n'; }
    summarize_flows() { cat >/dev/null; echo '2 2 2 2 0 0 0 100.0 0 0 0 0 0 0 0 0 0'; }
    tcp_tune < /dev/null > "$tmp/out"
    [[ $(cat "$tmp/decisions") == apply_auto_tcp_plan ]] || fail 'disabled TCP switches not identified'
    : > "$tmp/decisions"
    summarize_flows() { cat >/dev/null; echo '512 512 512 512 0 0 0 100.0 0 0 0 0 0 0 0 0 1'; }
    tcp_tune < /dev/null > "$tmp/out"
    [[ ! -s $tmp/decisions ]] || fail 'truncated sample triggered writes'
)

(
    base=$tmp/health
    mkdir -p "$base/net" "$base/sys/net/ipv4" "$base/etc/sysctl.d"
    printf 'TcpExt: TCPMTUPFail Other TCPMTUPSuccess TCPMemoryPressures\nTcpExt: 2 55 3 1\n' > "$base/net/netstat"
    echo 'TCP: inuse 4 orphan 0 tw 22 alloc 10 mem 100' > "$base/net/sockstat"
    echo '65536 90000 100000' > "$base/sys/net/ipv4/tcp_mem"
    health=$(tcp_health "$base")
    [[ $health == '1 2 3 10 100 65536 90000' ]] || fail "tcp_health $health"
    [[ $(send_budget "$health" "$health" 4096 3000 4096 4194304) == 5242880 ]] || fail 'budget calculation'
    for sample in '2 2 3 10 100' '1 3 3 10 100' '1 2 3 10 65535' '1 2 3 4096 100' '1 2 3 10 -1'; do
        if send_budget "$health" "$sample 65536 90000" 4096 3000 4096 4194304; then fail "unsafe budget $sample"; fi
    done
    if send_budget "$health" "$health" 4096 300 4096 4194304; then fail 'low memory'; fi
    if send_budget "$health" "$health" 4096 3000 4096 16777216; then fail '16 MiB cap'; fi
    echo 'net.ipv4.conf.*.rp_filter = 2' > "$base/etc/sysctl.conf"
    setting_unmanaged "$send_key" "$base" || fail 'unrelated wildcard'
    echo '-net/ipv4/tcp_wmem = 1 2 3' > "$base/etc/sysctl.d/custom.conf"
    if setting_unmanaged "$send_key" "$base"; then fail 'overrode custom setting'; fi
    echo 'net.ipv4.tcp_* = 0' > "$base/etc/sysctl.d/custom.conf"
    if setting_unmanaged "$sack_key" "$base"; then fail 'overrode wildcard'; fi
    rm "$base/etc/sysctl.d/custom.conf"
    sysctl() {
        local key=${2%%=*} value=${2#*=}
        if [[ $1 == -n ]]; then
            cat "$base/$key"
        elif [[ $1 == -w ]]; then
            if [[ $key == "$sack_key" && $fault == deny ]]; then return 1; fi
            if [[ $fault == mismatch && $value == *5242880 ]]; then value='4096 16384 4194305'; fi
            printf '%s\n' "$value" > "$base/$key"
        else
            return 1
        fi
    }
    setting_unmanaged() { return 0; }
    for key in "$auto_key" "$sack_key" "$scale_key"; do echo 0 > "$base/$key"; done
    fault=deny
    if apply_auto_tcp_plan "$base/config" "$base/backup" "$auto_key" "$scale_key" "$sack_key"; then fail 'partial write'; fi
    [[ ! -e $base/config && $(cat "$base/$auto_key" "$base/$scale_key") == $'0\n0' ]] || fail 'incomplete rollback'
    fault=ok
    apply_auto_tcp_plan "$base/config" "$base/backup" "$auto_key" "$scale_key" "$sack_key"
    [[ $(grep -c ' = 1$' "$base/config") == 3 ]] || fail 'multiple settings not persisted'
    effective_memory() { echo '4096 3000'; }
    tcp_health() { echo '1 2 3 10 100 65536 90000'; }
    tcp_value() { echo 1; }
    initial='4096 16384 4194304'
    echo "$initial" > "$base/$send_key"
    fault=mismatch
    if try_send_limit "$initial" "$health" "$base/marker"; then fail 'unverified write'; fi
    [[ ! -e $base/marker && $(cat "$base/$send_key") == "$initial" ]] || fail 'wmem rollback'
    fault=ok
    try_send_limit "$initial" "$health" "$base/marker"
    [[ $(cat "$base/$send_key") == '4096 16384 5242880' ]] || fail 'wmem maximum'
    [[ $(cat "$base/marker") == "$send_key = $initial" ]] || fail 'wmem backup'
    try_send_limit '4096 16384 5242880' "$health" "$base/marker"
    [[ $(cat "$base/$send_key") == '4096 16384 5242880' ]] || fail 'wmem repeated'
)
echo 'PASS: TCP sampling, direction, limits, diagnostics, budget and rollback'

# No system writes, package installs or remote queries just to display the menu.
apt-get() { fail 'unexpected APT call'; }
ensure_tools() { fail 'unexpected dependency check'; }
tcp_value() {
    case "$1" in
        "$auto_key") sysctl -n "$auto_key" ;;
        "$scale_key"|"$sack_key") echo 1 ;;
        *) return 1 ;;
    esac
}
collect_flows() { return 1; }
tcp_health() { return 1; }
flock() { :; }
with_sysctl_lock() { "$@"; }
# The menu action must not read stdin or require user-supplied measurements.
detect_network() { fail 'menu option 2 triggered network diagnostics'; }
apply_auto_tcp_plan() { printf '%s = 1\n' "$3" >> "$tmp/menu-applies"; }
echo 0 > "$tmp/auto-state"
tcp_tune < /dev/null
[[ $(cat "$tmp/menu-applies") == "$plan" ]] || fail 'noninteractive menu did not apply'
: > "$tmp/menu-applies"
echo 1 > "$tmp/auto-state"
if (( EUID==0 )); then
    main --auto < /dev/null > "$tmp/unattended"
    grep -q '未修改配置' "$tmp/unattended" || fail 'noninteractive command'
fi
tcp_tune < /dev/null
[[ ! -s "$tmp/menu-applies" ]] || fail 'enabled value not skipped by menu'
AUTO_MODE=unreadable
tcp_tune < /dev/null
[[ ! -s "$tmp/menu-applies" ]] || fail 'unreadable value not skipped by menu'

AUTO_MODE=ok
echo unexpected > "$tmp/auto-state"
tcp_tune < /dev/null
[[ ! -s "$tmp/menu-applies" ]] || fail 'unexpected TCP value was changed'

mkdir -p "$tmp/proc/net/ipv4" "$tmp/proc/net/core"
echo bbr > "$tmp/proc/net/ipv4/tcp_congestion_control"
echo fq_codel > "$tmp/proc/net/core/default_qdisc"
echo 1 > "$tmp/proc/net/ipv4/tcp_moderate_rcvbuf"
printf '%s\n' "$cc_key = cubic" "-net/ipv4/tcp_congestion_control = bbr" "$qdisc_key = fq" > "$tmp/conf/99-bbr.conf"
printf '%s\n' "$auto_key = 0" > "$tmp/conf/99-tcp-auto.conf"
UI_COLUMNS=80
show_status "$tmp/conf" "$tmp/proc" > "$tmp/status"
grep -q 'BBR 已启用' "$tmp/status"
[[ $(grep -c 不一致 "$tmp/status") == 2 ]] || fail 'saved/current comparison'
mv "$tmp/proc/net/core/default_qdisc" "$tmp/queue"
show_status "$tmp/conf" "$tmp/proc" > "$tmp/status"
grep -q '默认队列.*未知' "$tmp/status"
[[ $(grep -c 不一致 "$tmp/status") == 1 ]] || fail 'unknown queue marked inconsistent'
COLUMNS=80 NO_COLOR=1 ui_init
render_menu > "$tmp/wide"
[[ $(wc -l < "$tmp/wide") -le 23 ]] || fail 'menu too tall'
grep -q '网络配置' "$tmp/wide"
grep -q '内核维护' "$tmp/wide"
[[ $(grep -cE '^ +[0-5] +[^ ]' "$tmp/wide") == 6 ]] || fail 'expected one action per line'
if grep -q $'\033' "$tmp/wide"; then fail 'unexpected color'; fi
COLUMNS=38 ui_init
render_menu > "$tmp/narrow"
if grep -q '启用 BBR.*更新系统内核' "$tmp/narrow"; then fail 'narrow menu failed'; fi
grep -q '清理旧内核' "$tmp/narrow"
[[ $(grep -cE '^ +[0-5] +[^ ]' "$tmp/narrow") == 6 ]] || fail 'narrow layout lost an action'
echo 1 > "$tmp/auto-state"
show_menu > "$tmp/auto-menu" <<'EOF'
2
0
EOF
grep -q '未修改配置 "$tmp/auto-menu"
grep -q '已退出' "$tmp/auto-menu"
echo 'PASS: signal rollback, saved values, narrow and wide layouts, zero-input TCP'
# Ordinary redraws reuse status; explicit refresh fetches a new snapshot.
show_status() { printf "status\n" >> "$tmp/status-calls"; }
detect_network() { printf "diagnostics\n" >> "$tmp/diagnostic-calls"; }
show_menu > "$tmp/menu-output" <<'EOF'
invalid
5

0
EOF
[[ $(wc -l < "$tmp/status-calls") == 2 ]] || fail 'menu did not reuse cached status or refresh exactly once'
[[ $(wc -l < "$tmp/diagnostic-calls") == 1 ]] || fail 'explicit diagnostics did not run once'
grep -Fq "已退出" "$tmp/menu-output" || fail 'menu refresh did not return to the input prompt'
echo 'PASS: OS, BBR and TCP rollback, kernel safety, RTT diagnostics and menu refresh'
 "$tmp/auto-menu"
grep -q '已退出' "$tmp/auto-menu"
echo 'PASS: signal rollback, saved values, narrow and wide layouts, zero-input TCP'
# Ordinary redraws reuse status; explicit refresh fetches a new snapshot.
show_status() { printf "status\n" >> "$tmp/status-calls"; }
detect_network() { printf "diagnostics\n" >> "$tmp/diagnostic-calls"; }
show_menu > "$tmp/menu-output" <<'EOF'
invalid
5

0
EOF
[[ $(wc -l < "$tmp/status-calls") == 2 ]] || fail 'menu did not reuse cached status or refresh exactly once'
[[ $(wc -l < "$tmp/diagnostic-calls") == 1 ]] || fail 'explicit diagnostics did not run once'
grep -Fq "已退出" "$tmp/menu-output" || fail 'menu refresh did not return to the input prompt'
echo 'PASS: OS, BBR and TCP rollback, kernel safety, RTT diagnostics and menu refresh'
