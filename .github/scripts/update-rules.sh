#!/usr/bin/env bash
# 广告规则 → dnsmasq conf 转换器
#
# 输出格式: address=/域名/        （空地址 = dnsmasq 直接回 NXDOMAIN，A 与 AAAA 同时失效）
#
# 不要写成 address=/域名/0.0.0.0：
#   dnsmasq 的 address= 只合成它所给的那个地址族的应答。给 IPv4 时，AAAA 查询仍会
#   走上游并返回真实 IPv6 地址。实测（dnsmasq 2.93 隔离实例 + 有效阳性对照）：
#     address=/dom/0.0.0.0  ->  A: rcode=0 A=0.0.0.0   |  AAAA: rcode=0 返回真实 v6   (漏封)
#     address=/dom/         ->  A: rcode=3 NXDOMAIN    |  AAAA: rcode=3 NXDOMAIN      (双封)
#   抽样 120 个被拦域名中有 37.5% 存在 AAAA 记录，即在 IPv6 可用的网络里约三分之一的
#   规则会被双栈客户端绕过。空地址写法同时更省内存（实测 VmRSS 26.0 vs 31.8 MB）。
#
# 规则源里的 @@ 例外白名单会被扣除，避免误杀上游明确加白的域名。
# 被父域覆盖的子域条目会被折叠删除（address= 是后缀匹配，父域已在表时子域纯冗余）。
#
# 失败保护：任一源抓取失败、或产物条目数低于阈值时直接 exit 1，
# 绝不产出空表覆盖线上规则。

set -euo pipefail
export LC_ALL=C

RULES_DIR="$(cd "$(dirname "$0")/../../rules" && pwd)"
OUTPUT="$RULES_DIR/adblock.conf"

# ----- 熔断阈值 -----
MIN_TOTAL=150000   # 产物总条目数下限（历史稳定在 27 万以上）
MIN_PARSED=5000    # 抽取阶段总量下限，防止抓到错误页/截断页当成功

URLS=(
  "adguard|https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt"
  "antiad|https://anti-ad.net/easylist.txt"
  "stevenblack|https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
  "awavenue|https://raw.githubusercontent.com/TG-Twilight/AWAvenue-Ads-Rule/main/AWAvenue-Ads-Rule.txt"
)

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

echo "[$(date -u '+%F %T UTC')] 开始更新广告规则"

fetch() { # name url outfile
  local name="$1" url="$2" out="$3"
  if ! curl -fsSL --retry 2 --retry-delay 3 \
           --connect-timeout 10 --max-time 90 "$url" -o "$out"; then
    echo "  x 抓取失败（HTTP 错误或超时）: $name $url" >&2
    return 1
  fi
  if [ ! -s "$out" ]; then
    echo "  x 抓取结果为空文件: $name" >&2
    return 1
  fi
  echo "  + $name  $(wc -c < "$out") 字节 / $(wc -l < "$out") 行"
}

RAW="$WORK/raw"; mkdir -p "$RAW"
FAILED=0
for entry in "${URLS[@]}"; do
  name="${entry%%|*}"; url="${entry#*|}"
  fetch "$name" "$url" "$RAW/$name" || FAILED=$((FAILED + 1))
done
if [ "$FAILED" -gt 0 ]; then
  echo "!! $FAILED 个规则源抓取失败，中止本次更新（不产出文件、不覆盖线上规则）" >&2
  exit 1
fi

# ----- 抽取 + 合法性校验 -----
cat > "$WORK/extract.awk" <<'AWK'
{
  line = $0
  sub(/\r$/, "", line)

  if (line ~ /^@@\|\|/) {                 # 例外白名单 @@||domain^（^ 之后可能还有 $ 修饰符，整段截掉）
    d = line; sub(/^@@\|\|/, "", d); sub(/\^.*/, "", d)
    if (valid(d)) print "E\t" tolower(d)
    next
  }
  if (line ~ /^\|\|/) {                   # 拦截规则 ||domain^
    d = line; sub(/^\|\|/, "", d); sub(/\^.*/, "", d)
    if (valid(d)) print "B\t" tolower(d)
    next
  }
  if (line ~ /^(0\.0\.0\.0|127\.0\.0\.1)[ \t]/) {   # hosts 格式
    n = split(line, f, /[ \t]+/)
    for (i = 2; i <= n; i++) if (valid(f[i])) print "B\t" tolower(f[i])
    next
  }
}
function valid(d,   n, l, i) {
  gsub(/^[ \t]+|[ \t]+$/, "", d)
  if (d == "" || d ~ /[*\/@#:?"$]/) return 0
  if (length(d) > 253) return 0
  if (d ~ /^\./ || d ~ /\.$/ || d ~ /\.\./) return 0
  if (d ~ /^[0-9.]+$/) return 0
  if (d ~ /^([0-9]{1,3}\.){3}[0-9]{1,3}\./) return 0
  if (d ~ /^0\./) return 0
  n = split(d, l, ".")
  if (n < 2) return 0
  for (i = 1; i <= n; i++) {
    if (l[i] == "" || length(l[i]) > 63) return 0
    if (l[i] !~ /^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$/) return 0
  }
  if (l[n] !~ /^[a-zA-Z][a-zA-Z]+$/) return 0
  return 1
}
AWK

awk -f "$WORK/extract.awk" "$RAW"/* | sort -u > "$WORK/parsed.tsv"

BLOCK_N=$(awk -F'\t' '$1=="B"' "$WORK/parsed.tsv" | wc -l)
EXC_N=$(awk -F'\t' '$1=="E"' "$WORK/parsed.tsv" | wc -l)
echo "  抽取: 拦截域名 $BLOCK_N 条 / 例外白名单 $EXC_N 条"

if [ "$BLOCK_N" -lt "$MIN_PARSED" ]; then
  echo "!! 抽取总量 $BLOCK_N 低于下限 $MIN_PARSED，上游格式可能已变，中止" >&2
  exit 1
fi

awk -F'\t' '$1=="E"{print $2}' "$WORK/parsed.tsv" | sort -u > "$WORK/except.txt"
awk -F'\t' '$1=="B"{print $2}' "$WORK/parsed.tsv" | sort -u > "$WORK/blocked.txt"

# ----- 扣除例外（精确 + 子域）-----
awk 'NR==FNR { ex[$0]=1; next }
     {
       if ($0 in ex) { drop++; next }
       n = split($0, p, ".")
       for (i = 2; i <= n; i++) {
         s = p[i]; for (j = i+1; j <= n; j++) s = s "." p[j]
         if (s in ex) { dropc++; next }
       }
       print
     }
     END { printf("  例外扣除: 精确 %d 条 / 子域 %d 条\n", drop+0, dropc+0) > "/dev/stderr" }' \
    "$WORK/except.txt" "$WORK/blocked.txt" > "$WORK/kept.txt"

# ----- 折叠被父域覆盖的冗余条目 -----
awk 'NR==FNR { a[$0]=1; next }
     {
       n = split($0, p, ".")
       for (i = 2; i < n; i++) {
         s = p[i]; for (j = i+1; j <= n; j++) s = s "." p[j]
         if (s in a) { red++; next }
       }
       print
     }
     END { printf("  父域折叠: 删除冗余 %d 条\n", red+0) > "/dev/stderr" }' \
    "$WORK/kept.txt" "$WORK/kept.txt" > "$WORK/final.txt"

TOTAL=$(wc -l < "$WORK/final.txt")
echo "  最终条目: $TOTAL（抽取 $BLOCK_N）"

if [ "$TOTAL" -lt "$MIN_TOTAL" ]; then
  echo "!! 最终条目 $TOTAL 低于熔断阈值 $MIN_TOTAL，判定异常，拒绝覆盖 $OUTPUT" >&2
  exit 1
fi

{
  echo "# Adblock rules for dnsmasq (auto-generated, do not edit)"
  echo "# Format: address=/domain/  ->  NXDOMAIN for both A and AAAA"
  echo "# Sources: AdGuard DNS filter + anti-AD + StevenBlack hosts + AWAvenue"
  echo "# Entries: $TOTAL"
  awk '{ print "address=/" $0 "/" }' "$WORK/final.txt"
} > "$WORK/out.conf"

# ----- 自检 -----
if grep -q '^address=/[^/]*/0\.0\.0\.0$' "$WORK/out.conf"; then
  echo "!! 自检失败: 产物中仍存在 /0.0.0.0 写法" >&2
  exit 1
fi
if awk 'NR==FNR{ex[$0]=1;next}
        { sub(/^address=\//,""); sub(/\/$/,""); if ($0 in ex) { print "  漏网例外: " $0; c++ } }
        END { exit (c>0) }' "$WORK/except.txt" "$WORK/out.conf"; then
  echo "  自检通过: 无 /0.0.0.0 残留，无例外域名漏网"
else
  echo "!! 自检失败: 例外域名未被正确扣除" >&2
  exit 1
fi

mv "$WORK/out.conf" "$OUTPUT"
echo "完成: $TOTAL 条规则 -> $OUTPUT"
