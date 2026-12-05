#!/bin/sh
# =====================================================================
# OpenWrt Network Routing & DNS Rules Generator
# Optimized for Embedded Systems (Zero-Dependency, Atomic I/O, Safe Reload)
# =====================================================================
set -u

WORKDIR="$(dirname "$0")"
cd "$WORKDIR" || { logger -t gen-rules "[ERROR] Failed to cd to script directory"; exit 1; }
WORKDIR="$(pwd)"

CHINA_IPV4_GAO_MAIN="https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china.txt"
CHINA_IPV4_GAO_BAK="https://gaoyifan.github.io/china-operator-ip/china.txt"
CHINA_IPV6_GAO_MAIN="https://raw.githubusercontent.com/gaoyifan/china-operator-ip/ip-lists/china6.txt"
CHINA_IPV6_GAO_BAK="https://gaoyifan.github.io/china-operator-ip/china6.txt"

APNIC_MAIN="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"

GFW_LOYAL_MAIN="https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/gfw.txt"
GFW_LOYAL_BAK="https://fastly.jsdelivr.net/gh/Loyalsoldier/v2ray-rules-dat@release/gfw.txt"

GFW_OFFICIAL_MAIN="https://raw.githubusercontent.com/gfwlist/gfwlist/master/gfwlist.txt"
GFW_OFFICIAL_BAK="https://fastly.jsdelivr.net/gh/gfwlist/gfwlist@master/gfwlist.txt"

CUSTOM_PROXY="
||github.com
||openai.com
"

# 最低有效条目数阈值，防止上游返回错误页或截断文件破坏线上规则
MIN_IPV4_LINES=500
MIN_IPV6_LINES=50
MIN_GFW_LINES=500

LOCKDIR="/tmp/shadowproxy_rulegen.lock"
TMPDIR="/tmp/shadowproxy_update_$$"

log() {
    logger -t gen-rules "[INFO] $1"
    echo "[INFO] $1"
}

err() {
    logger -t gen-rules "[ERROR] $1"
    echo "[ERROR] $1" >&2
}

# 零依赖原子目录锁，防止定时任务与手动执行并发冲突
if ! mkdir "$LOCKDIR" 2>/dev/null; then
    err "Another rulegen.sh instance is already running ($LOCKDIR exists). Aborting."
    exit 1
fi

mkdir -p "$TMPDIR"
trap 'rm -rf "$TMPDIR" "$LOCKDIR"' EXIT HUP INT TERM

# 检测系统 CA 证书包，有则开启 TLS 校验，缺失时降级并告警
HAS_CA_BUNDLE=0
if [ -f "/etc/ssl/certs/ca-certificates.crt" ] || [ -f "/etc/ssl/cert.pem" ]; then
    HAS_CA_BUNDLE=1
else
    log "System CA bundle not found; falling back to insecure TLS mode."
fi

# 跨文件系统原子安装；内容一致时跳过写入以减少闪存损耗
# 返回码: 0=已更新, 2=内容无变化, 1=失败
atomic_install() {
    local src="$1"
    local dst="$2"

    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
        return 2
    fi

    if ! cp -f "$src" "${dst}.tmp"; then
        rm -f "${dst}.tmp"
        return 1
    fi

    if ! mv -f "${dst}.tmp" "$dst"; then
        rm -f "${dst}.tmp"
        return 1
    fi
    return 0
}

fetch_url() {
    local url="$1"
    local out="$2"
    rm -f "$out"

    if command -v curl >/dev/null 2>&1; then
        if [ "$HAS_CA_BUNDLE" -eq 1 ]; then
            curl -sSLf --connect-timeout 10 -m 60 --retry 2 -o "$out" "$url"
        else
            curl -k -sSLf --connect-timeout 10 -m 60 --retry 2 -o "$out" "$url"
        fi
    elif command -v wget >/dev/null 2>&1; then
        if [ "$HAS_CA_BUNDLE" -eq 1 ]; then
            wget -q -T 30 -O "$out" "$url"
        else
            wget -q --no-check-certificate -T 30 -O "$out" "$url"
        fi
    else
        err "Neither curl nor wget found!"
        return 1
    fi

    [ -s "$out" ]
}

fetch_with_fallback() {
    local primary_url="$1"
    local backup_url="$2"
    local out="$3"

    log "Fetching: $primary_url"
    fetch_url "$primary_url" "$out" && return 0

    log "Primary failed, trying fallback: $backup_url"
    fetch_url "$backup_url" "$out" && return 0

    err "Both primary and fallback URLs failed for target: $out"
    return 1
}

decode_base64() {
    local infile="$1"
    if command -v base64 >/dev/null 2>&1; then
        tr -d '\r\n' < "$infile" | base64 -d 2>/dev/null
        return $?
    fi

    # 零依赖纯 awk Base64 解码兜底
    awk '
    BEGIN {
        b64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        for (i = 1; i <= 64; i++) dec[substr(b64, i, 1)] = i - 1
        buf = ""
    }
    {
        gsub(/[^A-Za-z0-9+\/=]/, "")
        buf = buf $0
        len = length(buf)
        chunk = len - (len % 4)
        for (i = 1; i <= chunk; i += 4) {
            c1 = substr(buf, i, 1); c2 = substr(buf, i + 1, 1)
            c3 = substr(buf, i + 2, 1); c4 = substr(buf, i + 3, 1)
            n1 = dec[c1]; n2 = dec[c2]
            n3 = (c3 == "=") ? 0 : dec[c3]
            n4 = (c4 == "=") ? 0 : dec[c4]
            val = n1 * 262144 + n2 * 4096 + n3 * 64 + n4
            printf "%c", int(val / 65536) % 256
            if (c3 != "=") printf "%c", int(val / 256) % 256
            if (c4 != "=") printf "%c", val % 256
        }
        buf = substr(buf, chunk + 1)
    }' "$infile"
}

# 支持: rulegen.sh auto [ip_source: 1|2] [gfw_source: 1|2]
if [ "${1:-}" = "auto" ]; then
    IP_SOURCE_CHOICE="${2:-1}"
    GFW_SOURCE_CHOICE="${3:-1}"
    log "Running in AUTO mode (IP source: $IP_SOURCE_CHOICE, GFW source: $GFW_SOURCE_CHOICE)."
else
    echo "=========================================================="
    echo "请选择 国内 IP 段 数据源 (Select China IP source):"
    echo "  1) APNIC (纯净无偏见, 一手委派数据) [默认]"
    echo "  2) Gaoyifan (高度聚合, 涵盖多数据源, IPv6 完善)"
    echo "=========================================================="
    printf "请输入 [1 或 2, 直接回车默认 1]: "
    read -r IP_SOURCE_CHOICE
    [ -z "$IP_SOURCE_CHOICE" ] && IP_SOURCE_CHOICE="1"

    echo ""
    echo "=========================================================="
    echo "请选择 GFW 域名列表 数据源 (Select GFW source):"
    echo "  1) 官方 GFWList (Base64 解码与 ABP 清洗) [默认]"
    echo "  2) Loyalsoldier (纯域名库, 无冗余)"
    echo "=========================================================="
    printf "请输入 [1 或 2, 直接回车默认 1]: "
    read -r GFW_SOURCE_CHOICE
    [ -z "$GFW_SOURCE_CHOICE" ] && GFW_SOURCE_CHOICE="1"
    echo "=========================================================="
fi

# --- Step 1: Process China IP Rules ---
if [ "$IP_SOURCE_CHOICE" = "1" ]; then
    log "Selected APNIC as IP source. Fetching raw delegate data..."
    fetch_url "$APNIC_MAIN" "$TMPDIR/apnic.txt" || { err "APNIC download failed, update aborted!"; exit 1; }

    log "Executing local CIDR aggregation for APNIC IPv4..."
    awk -F'|' '$2 == "CN" && $3 == "ipv4" && ($7 == "allocated" || $7 == "assigned") {
        split($4, a, ".")
        start = a[1] * 16777216 + a[2] * 65536 + a[3] * 256 + a[4]
        end = start + $5 - 1
        printf "%.0f %.0f\n", start, end
    }' "$TMPDIR/apnic.txt" | sort -n > "$TMPDIR/apnic_v4_sorted.txt"

    awk '
    function int2ip(i,   b1, r1, b2, r2, b3, b4) {
        b1 = int(i / 16777216); r1 = i - b1 * 16777216
        b2 = int(r1 / 65536);   r2 = r1 - b2 * 65536
        b3 = int(r2 / 256);     b4 = r2 - b3 * 256
        return b1 "." b2 "." b3 "." b4
    }
    function flush_range(s, e,   step, mask) {
        while (s <= e) {
            step = 1; mask = 32
            while ((s / (step * 2)) == int(s / (step * 2)) && (s + step * 2 - 1) <= e && mask > 0) {
                step *= 2; mask--
            }
            print int2ip(s) "/" mask
            s += step
        }
    }
    BEGIN { has_current = 0 }
    {
        start = $1; end = $2
        if (!has_current) {
            c_start = start; c_end = end; has_current = 1
        } else if (start <= c_end + 1) {
            if (end > c_end) c_end = end
        } else {
            flush_range(c_start, c_end)
            c_start = start; c_end = end
        }
    }
    END {
        if (has_current) flush_range(c_start, c_end)
    }
    ' "$TMPDIR/apnic_v4_sorted.txt" > "$TMPDIR/chnip4.txt"

    log "Parsing APNIC IPv6 data..."
    awk -F'|' '$2 == "CN" && $3 == "ipv6" && ($7 == "allocated" || $7 == "assigned") {
        print $4 "/" $5
    }' "$TMPDIR/apnic.txt" > "$TMPDIR/chnip6.txt"
else
    log "Selected Gaoyifan IP source. Fetching..."
    if ! fetch_with_fallback "$CHINA_IPV4_GAO_MAIN" "$CHINA_IPV4_GAO_BAK" "$TMPDIR/chnip4.txt" || \
       ! fetch_with_fallback "$CHINA_IPV6_GAO_MAIN" "$CHINA_IPV6_GAO_BAK" "$TMPDIR/chnip6.txt"; then
        err "Update aborted due to IP download failures!"
        exit 1
    fi
fi

# 清洗并校验 IPv4 / IPv6 CIDR 格式与最低条目数
awk '{
    sub(/\r$/, ""); sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "")
    if ($0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/) print $0
}' "$TMPDIR/chnip4.txt" > "$TMPDIR/chnip4_clean.txt"

awk '{
    sub(/\r$/, ""); sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "")
    if ($0 ~ /^[0-9a-fA-F:]+(\/[0-9]+)?$/ && $0 ~ /:/) print $0
}' "$TMPDIR/chnip6.txt" > "$TMPDIR/chnip6_clean.txt"

V4_COUNT="$(wc -l < "$TMPDIR/chnip4_clean.txt")"
V6_COUNT="$(wc -l < "$TMPDIR/chnip6_clean.txt")"

if [ "${V4_COUNT:-0}" -lt "$MIN_IPV4_LINES" ] || [ "${V6_COUNT:-0}" -lt "$MIN_IPV6_LINES" ]; then
    err "Sanity check failed (IPv4: $V4_COUNT, IPv6: $V6_COUNT). Aborting to protect active rules."
    exit 1
fi
log "Validated China IP entries: IPv4=$V4_COUNT, IPv6=$V6_COUNT."

# --- Step 2: Process GFW Domain Rules ---
if [ "$GFW_SOURCE_CHOICE" = "1" ]; then
    log "Selected Official GFWList. Fetching..."
    fetch_with_fallback "$GFW_OFFICIAL_MAIN" "$GFW_OFFICIAL_BAK" "$TMPDIR/gfw_raw.txt" || { err "GFWList download failed!"; exit 1; }

    log "Decoding Base64 and normalizing ABP domain rules..."
    decode_base64 "$TMPDIR/gfw_raw.txt" | awk '
    {
        sub(/\r$/, "")
        gsub(/^[[:space:]]+|[[:space:]]+$/, "")
        # 跳过空行、注释、头部、白名单例外规则与纯正则规则
        if ($0 == "" || $0 ~ /^!/ || $0 ~ /^\[/ || $0 ~ /^@@/ || $0 ~ /^\/.*\/$/) next

        prefix = "||"
        line = $0

        if (line ~ /^\|\|/) {
            sub(/^\|\|/, "", line)
            prefix = "||"
        } else if (line ~ /^\|https?:\/\//) {
            sub(/^\|https?:\/\//, "", line)
            prefix = "|"
        } else if (line ~ /^\|/) {
            sub(/^\|/, "", line)
            prefix = "|"
        } else {
            sub(/^https?:\/\//, "", line)
        }

        sub(/\/.*/, "", line)
        sub(/\?.*/, "", line)
        sub(/:[0-9]+$/, "", line)
        sub(/\^$/, "", line)
        sub(/^\*\./, "", line)
        sub(/^\.+/, "", line)
        sub(/\.+$/, "", line)

        # 跳过包含通配符或非法主机字符的条目，仅保留合法域名
        if (line ~ /\*/ || line ~ /^[0-9.]+$/ || line ~ /:/) next
        if (line ~ /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$/) {
            print prefix tolower(line)
        }
    }' | sort -u > "$TMPDIR/gfw_clean.txt"
else
    log "Selected Loyalsoldier GFW list. Fetching plain domains..."
    fetch_with_fallback "$GFW_LOYAL_MAIN" "$GFW_LOYAL_BAK" "$TMPDIR/gfw_raw.txt" || { err "Loyalsoldier download failed!"; exit 1; }

    awk '{
        sub(/\r$/, ""); sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "")
        sub(/^\.+/, ""); sub(/\.+$/, "")
        if ($0 ~ /^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$/) {
            print "||" tolower($0)
        }
    }' "$TMPDIR/gfw_raw.txt" | sort -u > "$TMPDIR/gfw_clean.txt"
fi

GFW_COUNT="$(wc -l < "$TMPDIR/gfw_clean.txt")"
if [ "${GFW_COUNT:-0}" -lt "$MIN_GFW_LINES" ]; then
    err "GFW domain sanity check failed (count: $GFW_COUNT). Aborting."
    exit 1
fi
log "Validated GFW domain entries: $GFW_COUNT."

# --- Step 3: Generate Nftables IPSets & DNS ACL Files ---
log "Generating IPSet files for nftables..."

{
    printf 'define chnip4 = {\n'
    awk '{ if (count > 0) printf ",\n"; printf "    %s", $1; count++ }' "$TMPDIR/chnip4_clean.txt"
    printf '\n}\n'
} > "$TMPDIR/chnip4.ips.tmp"

{
    printf 'define chnip6 = {\n'
    awk '{ if (count > 0) printf ",\n"; printf "    %s", $1; count++ }' "$TMPDIR/chnip6_clean.txt"
    printf '\n}\n'
} > "$TMPDIR/chnip6.ips.tmp"

log "Generating DNS ACL base file..."
# 不写入易变时间戳，确保内容未变时 cmp -s 能准确命中并跳过闪存写入
{
    printf '# Generated by rulegen.sh for shadowproxy-dns-base.acl\n'
    printf '# GFW Source: %s\n\n' "$( [ "$GFW_SOURCE_CHOICE" = "1" ] && echo "Official GFWList" || echo "Loyalsoldier" )"
    printf '[bypass_all]\n\n[proxy_list]\n{proxy_domains}\n\n'
    printf '%s\n' "$CUSTOM_PROXY" | awk 'NF { print }'
    cat "$TMPDIR/gfw_clean.txt"
} > "$TMPDIR/shadowproxy-dns-base.acl.tmp"

# 若内核已加载表，提前用 nft -c 校验新生成的集合文件语法
if command -v nft >/dev/null 2>&1 && nft list table inet shadowproxy-mangle >/dev/null 2>&1; then
    cat <<EOF > "$TMPDIR/chnip_check.nft"
include "$TMPDIR/chnip4.ips.tmp"
include "$TMPDIR/chnip6.ips.tmp"

flush set inet shadowproxy-mangle chnip4_set
add element inet shadowproxy-mangle chnip4_set \$chnip4

flush set inet shadowproxy-mangle chnip6_set
add element inet shadowproxy-mangle chnip6_set \$chnip6
EOF
    if ! nft -c -f "$TMPDIR/chnip_check.nft" 2>"$TMPDIR/nft_check.err"; then
        err "Generated nftables sets failed dry-run validation: $(cat "$TMPDIR/nft_check.err")"
        exit 1
    fi
fi

# --- Step 4: Atomic Deployment to Working Directory ---
log "Atomically deploying updated files to $WORKDIR..."
IP_CHANGED=0
ACL_CHANGED=0

atomic_install "$TMPDIR/chnip4.ips.tmp" "$WORKDIR/chnip4.ips"
rc=$?
[ "$rc" -eq 1 ] && { err "Failed to install chnip4.ips"; exit 1; }
[ "$rc" -eq 0 ] && IP_CHANGED=1

atomic_install "$TMPDIR/chnip6.ips.tmp" "$WORKDIR/chnip6.ips"
rc=$?
[ "$rc" -eq 1 ] && { err "Failed to install chnip6.ips"; exit 1; }
[ "$rc" -eq 0 ] && IP_CHANGED=1

atomic_install "$TMPDIR/shadowproxy-dns-base.acl.tmp" "$WORKDIR/shadowproxy-dns-base.acl"
rc=$?
[ "$rc" -eq 1 ] && { err "Failed to install shadowproxy-dns-base.acl"; exit 1; }
[ "$rc" -eq 0 ] && ACL_CHANGED=1

# --- Step 5: Runtime Hot Reload (Only When Changed) ---
if [ "$IP_CHANGED" -eq 1 ]; then
    if command -v nft >/dev/null 2>&1 && nft list table inet shadowproxy-mangle >/dev/null 2>&1; then
        log "Executing atomic hot reload of nftables sets..."
        cat <<EOF > "$TMPDIR/chnip_reload.nft"
include "$WORKDIR/chnip4.ips"
include "$WORKDIR/chnip6.ips"

flush set inet shadowproxy-mangle chnip4_set
add element inet shadowproxy-mangle chnip4_set \$chnip4

flush set inet shadowproxy-mangle chnip6_set
add element inet shadowproxy-mangle chnip6_set \$chnip6
EOF
        if nft -f "$TMPDIR/chnip_reload.nft"; then
            log "Nftables sets atomically hot-updated without interruption."
        else
            err "CRITICAL: Failed to reload chnip sets into kernel!"
            exit 1
        fi
    else
        log "Shadowproxy table not loaded in kernel yet. Skipping nftables hot reload."
    fi
else
    log "China IP sets unchanged. Skipping Flash write and nftables reload."
fi

if [ "$ACL_CHANGED" -eq 1 ]; then
    if [ -x "/etc/init.d/shadowproxy" ] && /etc/init.d/shadowproxy running >/dev/null 2>&1; then
        log "DNS base ACL changed. Reloading shadowproxy to refresh runtime ACL..."
        /etc/init.d/shadowproxy reload
    else
        log "DNS base ACL updated (service not running, reload skipped)."
    fi
else
    log "DNS base ACL unchanged. Skipping service reload."
fi

log "Rule update finished cleanly."
