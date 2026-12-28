#!/usr/bin/env bash
# VLESS + XHTTP + TLS 主力合一安装脚本（自动适配 IPv4 / 双栈 / 纯 IPv6），适用于 Debian/Ubuntu。
# 公网 TCP/443 由 shared-caddy 持有，可与云盘/File Browser、NaiveProxy 或其他反代站点共享。
# Xray 只监听 127.0.0.1 本地端口，集成差异化本地静态伪装站、h2c 零缓冲反代、
# 随机受信任头、UseIPv4v6 出站、每日核心自动更新、nftables+MSS 1280 防火墙、
# 深度 TCP/BBR 调优、journald 限额、fail2ban 与 SSH 仅密钥加固。
set -Eeuo pipefail

SCRIPT_VERSION="v3.2.2"
XRAY_ROOT="/opt/xray-xhttp"
XRAY_BIN="$XRAY_ROOT/xray"
XRAY_DIR="/etc/xray-xhttp"
XRAY_CONFIG="$XRAY_DIR/config.json"
XRAY_INFO="$XRAY_DIR/node-info.env"
XRAY_HEALTH="$XRAY_DIR/update-health.json"
XRAY_SERVICE="/etc/systemd/system/xray-xhttp.service"
XRAY_UPDATER="/usr/local/sbin/xray-xhttp-stable-update.py"
XRAY_UPDATE_SERVICE="/etc/systemd/system/xray-xhttp-update.service"
XRAY_UPDATE_TIMER="/etc/systemd/system/xray-xhttp-update.timer"
CADDY_BIN="/usr/local/bin/caddy-naive"
CADDY_DIR="/etc/caddy-naive"
CADDYFILE="$CADDY_DIR/Caddyfile"
CADDY_SITE_DIR="$CADDY_DIR/sites"
CADDY_ROUTE_DIR="$CADDY_DIR/routes"
CADDY_SERVICE="shared-caddy"
CADDY_SERVICE_FILE="/etc/systemd/system/${CADDY_SERVICE}.service"
CADDY_SERVICE_USER="naiveproxy"
CADDY_STATE_DIR="/var/lib/shared-caddy"
CADDY_DATA_DIR="${CADDY_STATE_DIR}/data"
CADDY_CONFIG_DIR="${CADDY_STATE_DIR}/config"
CADDY_RELEASE_API="https://api.github.com/repos/klzgrad/forwardproxy/releases/latest"
CADDY_RELEASE_ASSET="caddy-forwardproxy-naive.tar.xz"
CADDY_OFFICIAL_API="https://api.github.com/repos/caddyserver/caddy/releases/latest"
DEFAULT_STATIC_SITE_DIR="/var/www/site"
FW_SCRIPT="/usr/local/sbin/ej-firewall.sh"
FW_SERVICE="/etc/systemd/system/ej-firewall.service"
LOCAL_PORT_BASE=10001
DEFAULT_DASHBOARD_URL="${DEFAULT_DASHBOARD_URL:-}"
DASHBOARD_AGENT_CONF="${DASHBOARD_AGENT_CONF:-/etc/ejectors-vps-agent.conf}"
SUBSCRIPTION_INFO_FILE="$XRAY_DIR/subscription.env"

die() { echo "错误：$*" >&2; exit 1; }
require_root() { [[ ${EUID:-$(id -u)} -eq 0 ]] || die "请使用 root 运行。"; command -v systemctl >/dev/null || die "当前系统需要支持 systemd。"; }
confirm_yes() { local answer; read -r -p "$1 [Y/n]: " answer; [[ -z "$answer" || "$answer" =~ ^[Yy]$ ]]; }
confirm_no() { local answer; read -r -p "$1 [y/N]: " answer; [[ "$answer" =~ ^[Yy]$ ]]; }
json_escape() {
  local value="${1//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/\\r}"
  value="${value//$'\t'/\\t}"
  printf '%s' "$value"
}

urlencode() { jq -nr --arg value "$1" '$value|@uri'; }

generate_vless_encryption_pair() {
  local output decryption encryption
  output="$("$XRAY_BIN" vlessenc)" || die "VLESS Encryption 参数生成失败。"
  decryption="$(sed -n 's/^[[:space:]]*"decryption":[[:space:]]*"\([^"]*\)"[[:space:]]*$/\1/p' <<<"$output" | head -n1)"
  encryption="$(sed -n 's/^[[:space:]]*"encryption":[[:space:]]*"\([^"]*\)"[[:space:]]*$/\1/p' <<<"$output" | head -n1)"
  [[ "$decryption" =~ ^[A-Za-z0-9._-]+$ && "$encryption" =~ ^[A-Za-z0-9._-]+$ ]] ||
    die "当前 Xray-core 返回的 VLESS Encryption 参数格式不受此脚本支持。"
  printf '%s\t%s\n' "$decryption" "$encryption"
}

valid_domain() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

install_deps() {
  command -v apt-get >/dev/null 2>&1 || die "仅支持 Debian/Ubuntu（apt-get）。"
  local missing=() cmd
  for cmd in curl unzip openssl qrencode getent ss jq tar xz sha256sum sha512sum python3 nft fail2ban-client; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  (( ${#missing[@]} == 0 )) && return
  apt-get update -y
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    curl unzip openssl qrencode ca-certificates iproute2 libc-bin tzdata jq xz-utils tar coreutils python3 nftables fail2ban
}

public_ipv4() { curl -4fsS --max-time 10 https://api.ipify.org 2>/dev/null || true; }

detect_ssh_ports() {
  local ports
  ports="$(ss -H -lntp 2>/dev/null | awk '/sshd/ { split($4, a, ":"); p=a[length(a)]; if (p ~ /^[0-9]+$/) print p }' | sort -nu)"
  if [[ -z "$ports" ]]; then
    ports="$(grep -hE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}' | sort -nu || true)"
  fi
  if [[ -z "$ports" ]]; then
    echo "22"
  else
    printf '%s\n' "$ports"
  fi
}

configure_china_time() {
  echo
  echo "正在设置中国时区并开启自动对时..."
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone Asia/Shanghai 2>/dev/null || true
    timedatectl set-ntp true 2>/dev/null || true
  fi
  systemctl enable --now systemd-timesyncd 2>/dev/null || true
  systemctl enable --now chronyd 2>/dev/null || true
  systemctl enable --now chrony 2>/dev/null || true

  local timezone synchronized
  timezone="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
  synchronized="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)"
  echo "当前时区：${timezone:-未知}；自动对时：${synchronized:-未知}"
}

configure_bbr_and_tuning() {
  local current available mem_mb tcp_mem_val
  local proxy_file="/etc/sysctl.d/zz-ej-proxy-tuning.conf"
  local recovery_file="/etc/sysctl.d/99-ej-tcp-recovery.conf"
  mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 1024)"
  if (( mem_mb > 6000 )); then
    tcp_mem_val="131072 196608 262144"
  elif (( mem_mb > 2500 )); then
    tcp_mem_val="65536 98304 131072"
  else
    tcp_mem_val="32768 49152 65536"
  fi
  current="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "未知")"

  echo
  echo "当前 TCP 拥塞控制算法：$current"
  if ! confirm_yes "是否应用完整代理内核调优（BBR+FQ、16MB 缓冲、IPv6 乱序容忍、15-25s 快速断线恢复）？"; then
    echo "已跳过内核调优。"
    return
  fi

  modprobe tcp_bbr 2>/dev/null || true
  available="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  if ! grep -qw bbr <<<"$available"; then
    echo "警告：当前内核不支持 BBR，跳过 BBR 启用，其余 TCP 参数继续按支持情况生效。"
  fi

  cat >"$proxy_file" <<EOF
# Unified proxy node TCP/BBR tuning (loads after local.conf)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_notsent_lowat = 4294967295
net.ipv4.tcp_mtu_probing = 0
net.ipv4.tcp_fastopen = 3
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 262144 16777216
net.ipv4.tcp_wmem = 4096 262144 16777216
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_no_metrics_save = 1
net.ipv4.tcp_reordering = 12
net.ipv4.tcp_mem = ${tcp_mem_val}
net.netfilter.nf_conntrack_max = 65536
EOF

  cat >"$recovery_file" <<'EOF'
# Fast dead-connection recovery tuning (15-25s target)
net.ipv4.tcp_retries2 = 5
net.ipv4.tcp_orphan_retries = 3
net.ipv4.tcp_fin_timeout = 20
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 3
EOF

  sysctl --system >/dev/null 2>&1 || true
  echo "内核调优已生效：cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo 未知)，qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo 未知)，reordering=$(sysctl -n net.ipv4.tcp_reordering 2>/dev/null || echo 未知)，retries2=$(sysctl -n net.ipv4.tcp_retries2 2>/dev/null || echo 未知)"
}

configure_swap() {
  local swap_mb mem_mb rec_gb avail_mb swap_input swap_mb_req swap_file="/swapfile"
  swap_mb="$(awk '/^SwapTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 0)"
  mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null || echo 1024)"

  echo
  if (( swap_mb >= 512 )); then
    echo "当前已启用 Swap（${swap_mb} MB），跳过新建。"
    return
  fi

  if (( mem_mb <= 1200 )); then
    rec_gb=1
  else
    rec_gb=2
  fi

  echo "当前物理内存约 ${mem_mb} MB，Swap：${swap_mb} MB。"
  if ! confirm_yes "是否创建并开启虚拟内存 Swap（推荐 ${rec_gb}G，防止小内存 OOM）？"; then
    echo "已跳过 Swap 配置。"
    return
  fi

  read -r -p "请输入 Swap 大小（单位 GB，支持 1~8）[${rec_gb}]: " swap_input
  swap_input="${swap_input:-$rec_gb}"
  swap_input="${swap_input%[Gg]}"
  [[ "$swap_input" =~ ^[1-8]$ ]] || die "Swap 大小请输入 1~8 之间的整数（单位 GB）。"
  swap_mb_req=$(( swap_input * 1024 ))

  avail_mb="$(df -Pm / | awk 'NR==2 {print $4}')"
  if (( avail_mb < swap_mb_req + 1536 )); then
    echo "警告：根分区可用空间仅 ${avail_mb} MB，不足以安全创建 ${swap_input}G Swap（需额外保留 1.5GB），已跳过。"
    return
  fi

  if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$swap_file"; then
    swapoff "$swap_file" 2>/dev/null || true
  fi
  rm -f "$swap_file"
  if ! fallocate -l "${swap_input}G" "$swap_file" 2>/dev/null; then
    dd if=/dev/zero of="$swap_file" bs=1M count="$swap_mb_req" status=none || { rm -f "$swap_file"; echo "警告：创建 Swap 文件失败，已跳过。"; return; }
  fi
  chmod 600 "$swap_file"
  if ! mkswap "$swap_file" >/dev/null || ! swapon "$swap_file"; then
    rm -f "$swap_file"
    echo "警告：启用 Swap 失败（可能是容器化/OpenVZ 环境限制），已跳过。"
    return
  fi

  grep -vE "^${swap_file}[[:space:]]" /etc/fstab >/etc/fstab.ej.tmp 2>/dev/null || true
  printf '%s none swap sw 0 0\n' "$swap_file" >>/etc/fstab.ej.tmp
  mv /etc/fstab.ej.tmp /etc/fstab

  cat >/etc/sysctl.d/99-ej-swap.conf <<'EOF'
vm.swappiness = 10
EOF
  sysctl -w vm.swappiness=10 >/dev/null 2>&1 || true
  echo "Swap 已开启并持久化：${swap_input}G（${swap_file}，vm.swappiness=10）。"
}

configure_journald_limit() {
  mkdir -p /etc/systemd/journald.conf.d
  cat >/etc/systemd/journald.conf.d/99-limit.conf <<'EOF'
[Journal]
SystemMaxUse=100M
MaxRetentionSec=14day
EOF
  systemctl restart systemd-journald 2>/dev/null || true
  echo "journald 日志限额已设置：100M / 14day"
}

configure_fail2ban() {
  if ! command -v fail2ban-client >/dev/null 2>&1; then
    echo "警告：未安装 fail2ban，已跳过。"
    return
  fi
  local ssh_ports_csv
  ssh_ports_csv="$(detect_ssh_ports | paste -sd, -)"
  cat >/etc/fail2ban/jail.local <<EOF
[sshd]
enabled = true
port = ${ssh_ports_csv}
backend = systemd
maxretry = 5
findtime = 1m
bantime = 1h
EOF
  systemctl enable --now fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban >/dev/null 2>&1 || true
  echo "fail2ban SSH 防护已启用（监控端口：${ssh_ports_csv}）"
}

configure_firewall() {
  if ! command -v nft >/dev/null 2>&1; then
    echo "警告：未安装 nftables，已跳过防火墙与 MSS 钳制。"
    return
  fi
  local ssh_ports tcp_ports_csv
  ssh_ports="$(detect_ssh_ports)"
  tcp_ports_csv="$(printf '%s\n443\n' "$ssh_ports" | sort -nu | paste -sd, - | sed 's/,/, /g')"

  echo
  if ! confirm_yes "是否启用 nftables 入站白名单防火墙（放行 TCP ${tcp_ports_csv} + ICMP）与 443 端口 MSS<=1280 钳制？"; then
    echo "已跳过防火墙配置。"
    return
  fi

  cat >"$FW_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail
nft -f - <<'NFT'
table inet ej_fw
delete table inet ej_fw
table inet ej_fw {
    chain input {
        type filter hook input priority 0; policy drop;
        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop
        ip protocol icmp accept
        meta l4proto ipv6-icmp accept
        udp dport { 68, 546 } accept
        tcp dport { ${tcp_ports_csv} } accept
    }
}
table inet ej_mss
delete table inet ej_mss
table inet ej_mss {
    chain clamp_in {
        type filter hook input priority mangle; policy accept;
        tcp dport 443 tcp flags syn / syn,rst tcp option maxseg size > 1280 tcp option maxseg size set 1280 counter
    }
    chain clamp_out {
        type filter hook output priority mangle; policy accept;
        tcp sport 443 tcp flags syn / syn,rst tcp option maxseg size > 1280 tcp option maxseg size set 1280 counter
    }
}
NFT
EOF
  chmod 700 "$FW_SCRIPT"

  cat >"$FW_SERVICE" <<EOF
[Unit]
Description=Ejectors inbound nftables whitelist and 443 MSS clamping
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${FW_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now ej-firewall.service >/dev/null
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 443/tcp >/dev/null 2>&1 || true
    echo "检测到系统 UFW 处于启用状态，已自动放行 443/tcp 以避免拦截。"
  fi
  echo "nftables 防火墙与 443 MSS<=1280 钳制已生效（TCP 白名单：${tcp_ports_csv}）。"
}

configure_ssh_hardening() {
  local has_key=false f
  for f in /root/.ssh/authorized_keys /etc/ssh/authorized_keys_root /home/*/.ssh/authorized_keys; do
    if [[ -s "$f" ]] && grep -qE '^(from=.* )?ssh-(ed25519|rsa|ecdsa)|sk-ssh-' "$f" 2>/dev/null; then
      has_key=true
      break
    fi
  done
  if [[ "$has_key" != "true" ]]; then
    echo "提示：未检测到已安装的 SSH 公钥，为防锁机自动跳过 SSH 禁密码加固。"
    return
  fi
  echo
  if ! confirm_yes "检测到已配置 SSH 公钥，是否加固 SSH（关闭密码登录，仅允许密钥登录）？"; then
    echo "已跳过 SSH 禁密码加固。"
    return
  fi
  mkdir -p /etc/ssh/sshd_config.d
  cat >/etc/ssh/sshd_config.d/99-ej-hardening.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes
EOF
  if sshd -t 2>/dev/null; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
    echo "SSH 已加固为仅密钥登录。"
  else
    rm -f /etc/ssh/sshd_config.d/99-ej-hardening.conf
    echo "警告：sshd 配置校验未通过，已回滚 SSH 加固，原配置未改动。"
  fi
}

generate_unique_static_site() {
  local site_dir="$1" domain="$2"
  local salt
  salt="$(openssl rand -hex 8)"
  install -d -m 755 "$site_dir"
  python3 - "$site_dir" "$domain" "$salt" <<'PY'
import base64
import datetime as dt
import hashlib
import random
import struct
import sys
import zlib
from pathlib import Path

site_dir = Path(sys.argv[1])
domain = sys.argv[2]
salt = sys.argv[3]

seed_int = int(hashlib.sha256(f"{domain}:{salt}".encode()).hexdigest()[:16], 16)
rng = random.Random(seed_int)

THEMES = [
    {
        "brand": "Meridian Acoustics Notes",
        "tagline": "Impulse response measurements & passive filter workbooks",
        "bg": "#f7f6f2", "card": "#ffffff", "fg": "#1e2329", "muted": "#5c646d", "accent": "#2c5f63", "border": "#e2dfd7",
        "font": "'Georgia', 'Times New Roman', serif",
        "pages": [
            ("hall-decay.html", "Room Decay & RT60 Calibration", "Reverberation decay curves captured with an omnidirectional condenser microphone across octave bands from 125 Hz to 8 kHz."),
            ("zdf-filters.html", "Zero-Delay Feedback Ladder Topology", "Discretized analog ladder notes comparing trapezoidal integration error against matched-Z pole placement at 48 kHz."),
        ],
        "lead": "Field notes on small-room modal damping, passive crossover phase alignment, and repeatable sweep measurement rigs.",
        "rows": [("Sweep Length", "4.096 s log-sine"), ("Sample Rate", "48 kHz / 24-bit"), ("Noise Floor", "-94.2 dBFS"), ("Window", "Tukey 0.15")],
    },
    {
        "brand": "Solstice Photometry Archive",
        "tagline": "Backyard variable star differential aperture logs",
        "bg": "#0f141b", "card": "#171f2a", "fg": "#e6edf3", "muted": "#8b98a9", "accent": "#58a6ff", "border": "#263242",
        "font": "system-ui, -apple-system, 'Segoe UI', sans-serif",
        "pages": [
            ("extinction-fit.html", "Airmass Extinction Coefficients", "Nightly Bouguer line regressions in Johnson V and Cousins R bands measured between airmass 1.08 and 2.35."),
            ("flat-vignette.html", "Twilight Sky Flat Normalization", "Median-combined twilight frames documenting optical vignetting stability across filter wheel rotations."),
        ],
        "lead": "Unfiltered aperture photometry tables, dark-current drift notes, and comparison star checklists from a 102 mm refractor.",
        "rows": [("Aperture", "102 mm f/7"), ("Sensor Temp", "-10.0 C"), ("Pixel Scale", "1.08 arcsec/px"), ("Cadence", "120 s")],
    },
    {
        "brand": "Kurobe Herbarium Index",
        "tagline": "Pressed alpine bryophyte & fern voucher notes",
        "bg": "#f4f7f3", "card": "#ffffff", "fg": "#1c2820", "muted": "#536358", "accent": "#2d6a4f", "border": "#d8e2d6",
        "font": "'Segoe UI', 'Helvetica Neue', Arial, sans-serif",
        "pages": [
            ("drying-press.html", "Corrugated Press Ventilation Notes", "Comparing blotter paper exchange schedules for high-moisture subalpine moss collections."),
            ("label-schema.html", "Voucher Accession Numbering", "Compact elevation, substrate, and collector metadata conventions for archival linen rag cards."),
        ],
        "lead": "Cataloging procedures, archival mounting adhesives, and seasonal field collection indices for temperate woodland flora.",
        "rows": [("Elevation Band", "640-1850 m"), ("Paper Stock", "100% cotton rag"), ("Humidity Target", "42% RH"), ("Cabinet Temp", "19.5 C")],
    },
    {
        "brand": "Kiln & Ash Glaze Notebook",
        "tagline": "Cone 10 reduction stoneware firing logs",
        "bg": "#faf5ef", "card": "#fffdf9", "fg": "#2b211b", "muted": "#6e5d52", "accent": "#9c4a2d", "border": "#e8ddd1",
        "font": "'Palatino Linotype', 'Book Antiqua', Palatino, serif",
        "pages": [
            ("feldspar-tests.html", "Potash vs. Soda Feldspar Melt Flow", "Line-blend tiles tracking craze resistance and iron-speckle suspension between 1265 C and 1295 C."),
            ("soak-schedule.html", "Cooling Hold & Micro-Crystal Growth", "Documenting matte surface development under 45-minute holds during downward ramps through 1080 C."),
        ],
        "lead": "Empirical triaxial blend records, thermocouple offset calibrations, and raw wood-ash washing batches.",
        "rows": [("Peak Cone", "Orton 10"), ("Atmosphere", "0.65 O2 reduction"), ("Ramp Rate", "60 C/hr final"), ("Hold", "30 min")],
    },
    {
        "brand": "Pelagic Drift Telemetry",
        "tagline": "Surface drifter buoy calibration & salinity logs",
        "bg": "#f0f5f9", "card": "#ffffff", "fg": "#152536", "muted": "#52677c", "accent": "#0e6ba8", "border": "#d4e1ec",
        "font": "system-ui, -apple-system, 'Roboto', sans-serif",
        "pages": [
            ("drift-log.html", "Drogue Slip & Windage Notes", "Estimating downwind slip ratios for holey-sock drogues centered at 15 meters under Beaufort 4-6 conditions."),
            ("methodology.html", "Thermistor Drift Verification", "Pre-deployment ice-bath and triple-point reference offsets logged prior to coastal release."),
        ],
        "lead": "Reference summaries for surface current drifters, battery voltage curves, and post-recovery biofouling inspections.",
        "rows": [("Drogue Depth", "15.0 m"), ("Fix Interval", "30 min"), ("Temp Precision", "+/- 0.02 C"), ("Hull", "HDPE 320 mm")],
    },
    {
        "brand": "Baseline & Measure Studio",
        "tagline": "Editorial grid ratios and optical margin studies",
        "bg": "#ffffff", "card": "#f8f9fa", "fg": "#141414", "muted": "#60646c", "accent": "#4338ca", "border": "#e5e7eb",
        "font": "'Inter', system-ui, -apple-system, sans-serif",
        "pages": [
            ("leading-ratios.html", "Line Height vs. Measure Length", "Readability comparisons for 62-74 character column widths across serif and grotesque text faces."),
            ("tabular-figures.html", "Tabular Numerals in Dense Tables", "Spacing consistency notes for financial schedules, timestamp columns, and narrow viewport wrapping."),
        ],
        "lead": "Working notes on typographic scale, optical kerning pairs, and print-to-screen baseline rhythm.",
        "rows": [("Base Size", "16 px"), ("Line Height", "1.62"), ("Max Measure", "68 ch"), ("Grid Step", "8 px")],
    },
    {
        "brand": "Strata Core Sampling Log",
        "tagline": "Sedimentary thin-section & grain-size workbook",
        "bg": "#f5f4f0", "card": "#fdfcf9", "fg": "#22201d", "muted": "#666159", "accent": "#7c5c36", "border": "#dfdcd3",
        "font": "ui-monospace, 'Cascadia Mono', 'SFMono-Regular', monospace",
        "pages": [
            ("sieve-curves.html", "Cumulative Grain-Size Distribution", "Dry-sieved phi-scale percentiles and Folk-Ward sorting indices across alluvial terrace samples."),
            ("thin-section.html", "Epoxy Impregnation & Polishing", "Vacuum impregnation timing and 30-micron quartz interference color checkpoints."),
        ],
        "lead": "Field logging conventions for unconsolidated core intervals, Munsell color indexing, and carbonate fizz tests.",
        "rows": [("Core Diameter", "50 mm"), ("Section Thick", "30 um"), ("Sieve Mesh", "63-2000 um"), ("Oven Dry", "105 C / 24h")],
    },
    {
        "brand": "Timber Joinery Reference",
        "tagline": "Seasonal moisture movement & mortise tolerances",
        "bg": "#f6f3ee", "card": "#fffefb", "fg": "#241d16", "muted": "#6b5f52", "accent": "#6b4f2c", "border": "#e3dbd0",
        "font": "'Cambria', 'Georgia', serif",
        "pages": [
            ("emc-tables.html", "Equilibrium Moisture Movement", "Tangential vs. radial shrinkage calculations for air-dried white oak and cherry boards across seasonal swings."),
            ("tenon-fit.html", "Drawbored Mortise Offsets", "Testing 1.2 mm and 1.8 mm peg offsets in riven ash pins for frame-and-panel assemblies."),
        ],
        "lead": "Workshop notes on hand-plane iron camber, hide-glue open times, and seasonal panel expansion clearances.",
        "rows": [("Shop RH", "45-55%"), ("Target MC", "8.5%"), ("Pin Offset", "1.5 mm"), ("Blade Bevel", "25 deg")],
    },
]

theme = THEMES[rng.randrange(len(THEMES))]
station_code = f"{hashlib.sha256((domain + salt).encode()).hexdigest()[:6].upper()}"
year = dt.datetime.now(dt.timezone.utc).year
updated = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")

# Remove previous generated html/css files cleanly while leaving unexpected subdirs untouched
for old in site_dir.glob("*.html"):
    old.unlink(missing_ok=True)
(site_dir / "style.css").unlink(missing_ok=True)

# Build a tiny valid 16x16 PNG-in-ICO favicon with unique theme accent color
acc = theme["accent"].lstrip("#")
r, g, b = int(acc[0:2], 16), int(acc[2:4], 16), int(acc[4:6], 16)
bg_hex = theme["bg"].lstrip("#")
br, bgc, bb = int(bg_hex[0:2], 16), int(bg_hex[2:4], 16), int(bg_hex[4:6], 16)

def make_png_16():
    raw = bytearray()
    for y in range(16):
        raw.append(0)
        for x in range(16):
            border = x in (0, 15) or y in (0, 15)
            inner = 4 <= x <= 11 and 4 <= y <= 11 and ((x + y + (seed_int & 3)) % 2 == 0 or (5 <= x <= 10 and 5 <= y <= 10))
            if border or inner:
                raw.extend((r, g, b, 255))
            else:
                raw.extend((br, bgc, bb, 255))
    def chunk(ctype, data):
        c = ctype + data
        return struct.pack("!I", len(data)) + c + struct.pack("!I", zlib.crc32(c) & 0xffffffff)
    ihdr = struct.pack("!IIBBBBB", 16, 16, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")

png_bytes = make_png_16()
ico_header = struct.pack("<HHH", 0, 1, 1)
ico_entry = struct.pack("<BBBBHHII", 16, 16, 0, 0, 1, 32, len(png_bytes), 22)
(site_dir / "favicon.ico").write_bytes(ico_header + ico_entry + png_bytes)

max_w = rng.choice(["740px", "780px", "820px", "860px"])
radius = rng.choice(["6px", "8px", "10px", "12px"])
css = f""":root {{
  --bg: {theme['bg']};
  --card: {theme['card']};
  --fg: {theme['fg']};
  --muted: {theme['muted']};
  --accent: {theme['accent']};
  --border: {theme['border']};
}}
* {{ box-sizing: border-box; }}
body {{
  margin: 0;
  background: var(--bg);
  color: var(--fg);
  font-family: {theme['font']};
  line-height: 1.65;
  -webkit-font-smoothing: antialiased;
}}
.wrap {{
  max-width: {max_w};
  margin: 0 auto;
  padding: 2.5rem 1.25rem 3.5rem;
}}
header {{
  border-bottom: 1px solid var(--border);
  padding-bottom: 1.25rem;
  margin-bottom: 1.75rem;
}}
header .kicker {{
  font-size: 0.78rem;
  letter-spacing: 0.08em;
  text-transform: uppercase;
  color: var(--accent);
  margin: 0 0 0.35rem;
}}
header h1 {{
  margin: 0;
  font-size: 1.65rem;
  line-height: 1.25;
}}
header p {{
  margin: 0.45rem 0 0;
  color: var(--muted);
  font-size: 0.95rem;
}}
nav {{
  display: flex;
  flex-wrap: wrap;
  gap: 1rem;
  margin-top: 1rem;
  font-size: 0.9rem;
}}
a {{
  color: var(--accent);
  text-decoration: none;
}}
a:hover {{
  text-decoration: underline;
}}
.card {{
  background: var(--card);
  border: 1px solid var(--border);
  border-radius: {radius};
  padding: 1.25rem 1.4rem;
  margin-bottom: 1.15rem;
}}
.card h2 {{
  margin: 0 0 0.5rem;
  font-size: 1.15rem;
}}
table {{
  width: 100%;
  border-collapse: collapse;
  font-size: 0.92rem;
}}
td {{
  padding: 0.5rem 0.25rem;
  border-bottom: 1px solid var(--border);
}}
td:first-child {{
  color: var(--muted);
  width: 42%;
}}
footer {{
  margin-top: 2rem;
  padding-top: 1rem;
  border-top: 1px solid var(--border);
  color: var(--muted);
  font-size: 0.82rem;
  display: flex;
  justify-content: space-between;
  flex-wrap: wrap;
  gap: 0.5rem;
}}
"""
(site_dir / "style.css").write_text(css, encoding="utf-8")

nav_links = ['<a href="/">Overview</a>'] + [f'<a href="/{fname}">{title.split()[0]}</a>' for fname, title, _ in theme["pages"]]
nav_html = "\n      ".join(nav_links)

def wrap_page(page_title, body_html):
    return f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{page_title} — {theme['brand']}</title>
  <link rel="icon" href="/favicon.ico">
  <link rel="stylesheet" href="/style.css">
</head>
<body>
  <div class="wrap">
    <header>
      <p class="kicker">Archive {station_code}</p>
      <h1>{theme['brand']}</h1>
      <p>{theme['tagline']}</p>
      <nav>
      {nav_html}
      </nav>
    </header>
    <main>
{body_html}
    </main>
    <footer>
      <span>&copy; {year} {theme['brand']}</span>
      <span>Revision {updated} &middot; Ref {station_code}</span>
    </footer>
  </div>
</body>
</html>
"""

rows_html = "\n".join(f"          <tr><td>{k}</td><td>{v}</td></tr>" for k, v in theme["rows"])
articles_html = "\n".join(
    f'      <article class="card"><h2><a href="/{fname}">{title}</a></h2><p>{summary}</p></article>'
    for fname, title, summary in theme["pages"]
)
index_body = f"""      <section class="card">
        <h2>Scope</h2>
        <p>{theme['lead']}</p>
      </section>
{articles_html}
      <section class="card">
        <h2>Reference Parameters</h2>
        <table>
{rows_html}
        </table>
      </section>"""
(site_dir / "index.html").write_text(wrap_page("Overview", index_body), encoding="utf-8")

for idx, (fname, title, summary) in enumerate(theme["pages"], 1):
    batch_id = f"{station_code}-{idx:02d}-{rng.randint(100, 999)}"
    detail_body = f"""      <article class="card">
        <h2>{title}</h2>
        <p>{summary}</p>
        <p>Batch identifier <strong>{batch_id}</strong> recorded under standard reference conditions. All raw readings are archived offline before summary tabulation.</p>
        <p><a href="/">&larr; Return to Overview</a></p>
      </article>"""
    (site_dir / fname).write_text(wrap_page(title, detail_body), encoding="utf-8")

not_found_body = """      <section class="card">
        <h2>404 — Document Not Found</h2>
        <p>The requested archive note does not exist on this host.</p>
        <p><a href="/">&larr; Return to Overview</a></p>
      </section>"""
(site_dir / "404.html").write_text(wrap_page("404", not_found_body), encoding="utf-8")
(site_dir / "robots.txt").write_text("User-agent: *\nDisallow: /\n", encoding="utf-8")

print(f"STATIC_SITE_READY theme={theme['brand']!r} ref={station_code} dir={site_dir}")
PY
  if id "$CADDY_SERVICE_USER" >/dev/null 2>&1; then
    chown -R root:"$CADDY_SERVICE_USER" "$site_dir"
  fi
  find "$site_dir" -type d -exec chmod 755 {} +
  find "$site_dir" -type f -exec chmod 644 {} +
}

install_auto_updater() {
  local domain="$1"
  mkdir -p "$XRAY_DIR" /var/lib/xray-xhttp-update
  chmod 700 /var/lib/xray-xhttp-update

  cat >"$XRAY_HEALTH" <<EOF
{
  "serverName": "$(json_escape "$domain")",
  "tlsPort": 443,
  "checks": [
    {
      "url": "https://www.gstatic.com/generate_204",
      "status": 204
    },
    {
      "url": "https://www.cloudflare.com/cdn-cgi/trace",
      "status": 200
    }
  ]
}
EOF
  chmod 600 "$XRAY_HEALTH"

  cat >"$XRAY_UPDATER" <<'__XRAY_UPDATER_PY__'
#!/usr/bin/python3
"""Update this standalone XHTTP core from official stable Xray releases."""
import argparse
import base64
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile

BINARY = Path(os.environ.get('XRAY_BINARY', '/opt/xray-xhttp/xray'))
CONFIG = Path(os.environ.get('XRAY_CONFIG', '/etc/xray-xhttp/config.json'))
HEALTH = Path(os.environ.get('XRAY_HEALTH', '/etc/xray-xhttp/update-health.json'))
STATE = Path(os.environ.get('XRAY_STATE', '/var/lib/xray-xhttp-update'))
SERVICE = os.environ.get('XRAY_SERVICE', 'xray-xhttp.service')
API = 'https://api.github.com/repos/XTLS/Xray-core/releases/latest'
ASSETS = {'x86_64': 'Xray-linux-64.zip', 'aarch64': 'Xray-linux-arm64-v8a.zip'}
MAX_BYTES = 150 * 1024 * 1024


class UpdateError(Exception):
    pass


def log(message):
    print(f'[{dt.datetime.now(dt.timezone.utc).isoformat()}] {message}', flush=True)


def sha(path):
    with open(path, 'rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def write_json(path, value):
    stage = path.with_name(path.name + '.next')
    with open(stage, 'w', encoding='utf-8') as stream:
        os.chmod(stage, 0o600)
        json.dump(value, stream, ensure_ascii=False, indent=2)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(stage, path)


def run(args, timeout=30):
    return subprocess.run(args, capture_output=True, text=True, timeout=timeout)


def core_version(path):
    result = run([str(path), 'version'], timeout=10)
    match = re.search(r'^Xray (\d+\.\d+\.\d+)(?:\s|$)', result.stdout)
    if result.returncode or not match:
        raise UpdateError('Cannot read the installed/candidate core version')
    return match.group(1)


def version_tuple(version):
    if not re.fullmatch(r'\d+\.\d+\.\d+', version):
        raise UpdateError('Unsupported stable version format')
    return tuple(int(part) for part in version.split('.'))


def request(url, limit):
    req = urllib.request.Request(url, headers={
        'User-Agent': 'xray-xhttp-stable-update',
        'Accept': 'application/vnd.github+json' if url == API else 'application/octet-stream',
    })
    last = None
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=40) as response:
                payload = response.read(limit + 1)
                if len(payload) > limit:
                    raise UpdateError('Official response exceeded the size limit')
                return payload
        except UpdateError:
            raise
        except (OSError, TimeoutError) as error:
            last = error
            if attempt < 2:
                time.sleep(2)
    raise UpdateError('Official GitHub request failed; installed core unchanged') from last


def release_info(data, machine):
    if data.get('draft') is not False or data.get('prerelease') is not False:
        raise UpdateError('Draft/prerelease rejected')
    tag = data.get('tag_name', '')
    if not re.fullmatch(r'v\d+\.\d+\.\d+', tag):
        raise UpdateError('Non-stable release tag rejected')
    name = ASSETS.get(machine)
    if not name:
        raise UpdateError('Unsupported CPU architecture')
    asset = next((a for a in data.get('assets', []) if a.get('name') == name), None)
    if not asset:
        raise UpdateError('Official release has no matching core asset')
    expected_url = f'https://github.com/XTLS/Xray-core/releases/download/{tag}/{name}'
    if asset.get('browser_download_url') != expected_url:
        raise UpdateError('Unexpected core download URL rejected')
    if not 0 < asset.get('size', 0) <= MAX_BYTES:
        raise UpdateError('Invalid release asset size')
    digest = asset.get('digest')
    if digest is not None and not re.fullmatch(r'sha256:[0-9a-f]{64}', digest):
        raise UpdateError('Unsupported release digest')
    return {'version': tag[1:], 'url': expected_url, 'digest': digest, 'size': asset['size']}


def download_candidate(release, work):
    archive = work / 'core.zip'
    archive.write_bytes(request(release['url'], MAX_BYTES))
    if archive.stat().st_size != release['size']:
        raise UpdateError('Core archive size mismatch')
    actual = sha(archive)
    if release['digest'] and release['digest'] != 'sha256:' + actual:
        raise UpdateError('GitHub release SHA-256 mismatch')
    dgst = request(release['url'] + '.dgst', 16384).decode('ascii')
    match = re.search(r'(?mi)^SHA(?:2-256|256)\s*=\s*([0-9a-f]{64})\s*$', dgst)
    if not match or match.group(1).lower() != actual:
        raise UpdateError('Official .dgst SHA-256 mismatch')
    with zipfile.ZipFile(archive) as bundle:
        entry = bundle.getinfo('xray')
        if entry.is_dir() or entry.file_size > MAX_BYTES:
            raise UpdateError('Invalid executable in the release archive')
        candidate = work / 'xray'
        with bundle.open(entry) as source, open(candidate, 'wb') as destination:
            shutil.copyfileobj(source, destination)
            destination.flush()
            os.fsync(destination.fileno())
    candidate.chmod(0o755)
    if core_version(candidate) != release['version']:
        raise UpdateError('Candidate executable does not match the stable release')
    return candidate


def validate_config(candidate):
    result = run([str(candidate), 'run', '-test', '-c', str(CONFIG)])
    if result.returncode:
        # Do not publish configuration fragments or credentials in the journal.
        raise UpdateError('New core rejected the existing configuration; no replacement made')


def active():
    return run(['systemctl', 'is-active', '--quiet', SERVICE]).returncode == 0


def restart():
    if run(['systemctl', 'restart', SERVICE], timeout=35).returncode:
        raise UpdateError('Core service restart failed')


def client_encryption(decryption):
    if decryption == 'none':
        return 'none'
    parts = decryption.split('.')
    if len(parts) != 4 or parts[0] != 'mlkem768x25519plus' or parts[1] not in ['native', 'xorpub', 'random']:
        raise UpdateError('Unsupported VLESS encryption health-probe configuration')
    try:
        private = base64.urlsafe_b64decode(parts[3] + '=' * (-len(parts[3]) % 4))
    except ValueError:
        raise UpdateError('Invalid VLESS encryption key format') from None
    if len(private) != 32:
        raise UpdateError('Health probe currently supports X25519 server keys only')
    # Derive the public key via stdin. The private key never enters argv, the
    # journal, persisted health configuration, or the disposable client file.
    der = bytes.fromhex('302e020100300506032b656e04220420') + private
    result = subprocess.run(['openssl', 'pkey', '-inform', 'DER', '-pubout', '-outform', 'DER'],
                            input=der, capture_output=True, timeout=10)
    header = bytes.fromhex('302a300506032b656e032100')
    if result.returncode or not result.stdout.startswith(header) or len(result.stdout) != len(header) + 32:
        raise UpdateError('Could not derive the VLESS health-probe public key')
    public = base64.urlsafe_b64encode(result.stdout[-32:]).decode().rstrip('=')
    return f'{parts[0]}.{parts[1]}.0rtt.{public}'


def proxy_health(client_binary):
    """Use the previous core as client to test old-client compatibility through TLS."""
    if not active():
        return False
    config = json.loads(CONFIG.read_text())
    health = json.loads(HEALTH.read_text())
    inbound = next(i for i in config['inbounds']
                   if i.get('protocol') == 'vless' and
                   i.get('streamSettings', {}).get('network') in ['xhttp', 'splithttp'])
    user = inbound['settings']['clients'][0]
    with socket.socket() as reservation:
        reservation.bind(('127.0.0.1', 0))
        port = reservation.getsockname()[1]
    enc = client_encryption(inbound['settings']['decryption'])
    stream_settings = {
        'network': 'xhttp', 'security': 'tls',
        'tlsSettings': {'serverName': health['serverName'], 'allowInsecure': False},
        'xhttpSettings': {**inbound['streamSettings']['xhttpSettings'],
                          'host': health['serverName']},
    }
    flat_outbound = {
        'protocol': 'vless',
        'settings': {
            'address': '127.0.0.1',
            'port': health['tlsPort'],
            'id': user['id'],
            'encryption': enc,
        },
        'streamSettings': stream_settings,
    }
    legacy_outbound = {
        'protocol': 'vless',
        'settings': {'vnext': [{
            'address': '127.0.0.1', 'port': health['tlsPort'],
            'users': [{'id': user['id'], 'encryption': enc}],
        }]},
        'streamSettings': stream_settings,
    }
    with tempfile.TemporaryDirectory(prefix='.health-', dir=BINARY.parent) as folder:
        path = Path(folder) / 'client.json'
        chosen = None
        for outbound in (flat_outbound, legacy_outbound):
            spec = {
                'log': {'loglevel': 'error'},
                'inbounds': [{'listen': '127.0.0.1', 'port': port, 'protocol': 'socks',
                              'settings': {'auth': 'noauth', 'udp': False}}],
                'outbounds': [outbound],
            }
            path.write_text(json.dumps(spec)); path.chmod(0o600)
            if run([str(client_binary), 'run', '-test', '-c', str(path)], timeout=10).returncode == 0:
                chosen = spec
                break
        if chosen is None:
            return False
        with open(Path(folder) / 'client.log', 'w') as client_log:
            client = subprocess.Popen([str(client_binary), 'run', '-c', str(path)],
                                      stdout=client_log, stderr=subprocess.STDOUT)
            try:
                for _ in range(60):
                    if client.poll() is not None:
                        return False
                    try:
                        with socket.create_connection(('127.0.0.1', port), timeout=.2):
                            break
                    except OSError:
                        time.sleep(.1)
                else:
                    return False
                for target in health['checks']:
                    result = run(['curl', '--silent', '--show-error', '--max-time', '15',
                                  '--noproxy', '', '--socks5-hostname', f'127.0.0.1:{port}',
                                  '--output', '/dev/null', '--write-out', '%{http_code}',
                                  target['url']], timeout=20)
                    if result.returncode == 0 and result.stdout.strip() == str(target['status']):
                        return True
                    log(f'Health probe: curlExit={result.returncode}, HTTP={result.stdout.strip()[:3]}')
                    detail = result.stderr[-2000:] + '\n' + (Path(folder) / 'client.log').read_text()[-6000:]
                    error_file = STATE / 'health-error.log'
                    error_file.write_text(detail); error_file.chmod(0o600)
                return False
            finally:
                client.terminate()
                try:
                    client.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    client.kill(); client.wait()


def install_atomic(source):
    stage = BINARY.with_name('.xray-update-next')
    shutil.copy2(source, stage)
    with open(stage, 'rb') as stream:
        os.fsync(stream.fileno())
    os.replace(stage, BINARY)
    fd = os.open(BINARY.parent, os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def prune_backups():
    root = STATE / 'backups'
    backups = sorted((p for p in root.iterdir() if p.is_dir() and not p.is_symlink()),
                     key=lambda p: p.stat().st_mtime, reverse=True)
    for folder in backups[3:]:
        if folder.resolve().parent != root.resolve() or not (folder / 'metadata.json').is_file():
            raise UpdateError('Backup retention target failed containment check')
        shutil.rmtree(folder)


def perform_update(check=False, dry_run=False):
    current = core_version(BINARY)
    release = release_info(json.loads(request(API, 2 * 1024 * 1024)), platform.machine())
    result = {'time': dt.datetime.now(dt.timezone.utc).isoformat(),
              'installed': current, 'latestStable': release['version']}
    if version_tuple(current) >= version_tuple(release['version']):
        result['status'] = 'up-to-date' if current == release['version'] else 'newer-installed-no-downgrade'
        write_json(STATE / 'last-run.json', result); log(json.dumps(result)); return result
    if check:
        result['status'] = 'update-available'
        log(json.dumps(result)); return result
    if not active():
        result['status'] = 'skipped-inactive-service'
        write_json(STATE / 'last-run.json', result); log(json.dumps(result)); return result
    config_hash, old_hash = sha(CONFIG), sha(BINARY)
    with tempfile.TemporaryDirectory(prefix='.update-', dir=BINARY.parent) as folder:
        candidate = download_candidate(release, Path(folder))
        validate_config(candidate)
        if not proxy_health(BINARY):
            raise UpdateError('Existing XHTTP+TLS path is unhealthy; update deferred')
        if dry_run:
            result['status'] = 'dry-run-passed'
            log(json.dumps(result)); return result
        if sha(CONFIG) != config_hash or sha(BINARY) != old_hash:
            raise UpdateError('Core/config changed during preflight; update deferred')
        root = STATE / 'backups'; root.mkdir(mode=0o700, exist_ok=True)
        backup = Path(tempfile.mkdtemp(prefix=f'{current}-', dir=root))
        shutil.copy2(BINARY, backup / 'xray')
        shutil.copy2(CONFIG, backup / 'config.json'); (backup / 'config.json').chmod(0o600)
        write_json(backup / 'metadata.json', {**result, 'coreSha256': old_hash, 'configSha256': config_hash})
        assert sha(backup / 'xray') == old_hash and sha(backup / 'config.json') == config_hash
        prune_backups()
        result['backup'] = str(backup)
        replaced = False
        try:
            # Record replacement ownership before os.replace so a signal at the
            # replace boundary still takes the rollback path.
            replaced = True
            install_atomic(candidate)
            restart()
            if core_version(BINARY) != release['version'] or not proxy_health(backup / 'xray'):
                raise UpdateError('New core failed the previous-client XHTTP+TLS probe')
            result['status'] = 'updated'
            result['installed'] = release['version']
            write_json(STATE / 'last-run.json', result)
        except BaseException as error:
            if replaced:
                install_atomic(backup / 'xray')
                restart()
                recovered = proxy_health(BINARY)
                result.update(status='rolled-back' if recovered else 'rollback-health-failed',
                              installed=current)
                write_json(STATE / 'last-run.json', result)
                log(json.dumps(result))
                if not recovered:
                    raise UpdateError('Old core restored but health check failed; operator action required') from error
            raise UpdateError('Update failed; previous core restored') from error
    log(json.dumps(result)); return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true', help='Only compare stable release metadata')
    mode.add_argument('--dry-run', action='store_true', help='Verify download, config and existing TLS path without updating')
    mode.add_argument('--probe-only', action='store_true', help='Verify existing XHTTP+TLS end-to-end probe without modifying anything')
    args = parser.parse_args()
    if os.geteuid() != 0:
        parser.error('Run as root')
    os.umask(0o077)
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(STATE / 'update.lock', 'a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log('Another update check is already running; skipped'); return 0
        def stopped(_signal, _frame):
            raise UpdateError('Update interrupted')
        signal.signal(signal.SIGTERM, stopped)
        signal.signal(signal.SIGINT, stopped)
        try:
            if args.probe_only:
                ok = proxy_health(BINARY)
                log(json.dumps({'service': SERVICE, 'healthProbe': ok}))
                return 0 if ok else 1
            perform_update(check=args.check, dry_run=args.dry_run)
            return 0
        except Exception as error:
            log(f'ERROR: {error.__class__.__name__}: {error}')
            return 1


if __name__ == '__main__':
    sys.exit(main())
__XRAY_UPDATER_PY__
  chmod 700 "$XRAY_UPDATER"
  python3 -m py_compile "$XRAY_UPDATER" || die "自动更新脚本语法校验失败。"

  cat >"$XRAY_UPDATE_SERVICE" <<'EOF'
[Unit]
Description=Check and update Xray XHTTP core from official stable releases
Wants=network-online.target
After=network-online.target
ConditionFileIsExecutable=/opt/xray-xhttp/xray
ConditionPathExists=/etc/xray-xhttp/config.json

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/xray-xhttp-stable-update.py
TimeoutStartSec=8min
TimeoutStopSec=90s
Nice=10
IOSchedulingClass=idle
UMask=0077
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=/opt/xray-xhttp /var/lib/xray-xhttp-update
EOF

  cat >"$XRAY_UPDATE_TIMER" <<'EOF'
[Unit]
Description=Daily Xray stable core update at 04:10 China time

[Timer]
OnCalendar=*-*-* 04:10:00 Asia/Shanghai
AccuracySec=1s
RandomizedDelaySec=0
Persistent=true
Unit=xray-xhttp-update.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now xray-xhttp-update.timer >/dev/null
  echo "Xray 核心每日自动更新已启用（每天 04:10 CST，含 SHA-256 + 端到端 TLS+XHTTP 兼容性实测 + 自动回滚）。"
}

install_xray() {
  local machine asset latest tmp zip dgst expected binary base_url
  [[ -x "$XRAY_BIN" ]] && return
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64) asset="Xray-linux-64.zip" ;;
    aarch64|arm64) asset="Xray-linux-arm64-v8a.zip" ;;
    *) die "不支持的 CPU 架构：$machine" ;;
  esac
  latest="$(curl -fsSL --retry 3 --max-time 30 https://api.github.com/repos/XTLS/Xray-core/releases/latest | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1)"
  [[ -n "$latest" ]] || die "无法获取 Xray 最新版本。"
  tmp="$(mktemp -d)"; zip="$tmp/xray.zip"; dgst="$tmp/xray.zip.dgst"
  base_url="https://github.com/XTLS/Xray-core/releases/download/${latest}/${asset}"
  curl -fL --retry 3 --max-time 120 "$base_url" -o "$zip" || { rm -rf "$tmp"; die "Xray 安装包下载失败。"; }
  curl -fL --retry 3 --max-time 30 "${base_url}.dgst" -o "$dgst" || { rm -rf "$tmp"; die "Xray SHA-256 校验文件下载失败。"; }
  expected="$(sed -nE 's/^SHA(2-256|256)[[:space:]]*=[[:space:]]*([0-9a-fA-F]{64}).*/\2/Ip' "$dgst" | head -n1)"
  if [[ -z "$expected" ]] || ! printf '%s  %s\n' "$expected" "$zip" | sha256sum -c - >/dev/null; then
    rm -rf "$tmp"
    die "Xray 安装包 SHA-256 校验失败，已中止安装。"
  fi
  unzip -q "$zip" -d "$tmp"
  binary="$tmp/xray"
  [[ -x "$binary" ]] || { rm -rf "$tmp"; die "Xray 安装包不完整。"; }
  install -d -m 755 "$XRAY_ROOT"
  install -m 755 "$binary" "$XRAY_BIN"
  rm -rf "$tmp"
  echo "已安装 Xray：$latest（SHA-256 校验通过）"
}

has_public_ipv4() {
  local ip="${1:-}"
  [[ -n "$ip" ]] && ip -4 route show default 2>/dev/null | grep -q .
}

preferred_domain_strategy() {
  local ip="${1:-}"
  if has_public_ipv4 "$ip"; then
    printf 'UseIPv4v6'
  else
    printf 'UseIPv6v4'
  fi
}

check_domain() {
  local domain="$1" ip="${2:-}" resolved matched_v6="" matched_v4=""

  while read -r resolved; do
    [[ -n "$resolved" ]] || continue
    if ip -6 route get "$resolved" 2>/dev/null | grep -Eq '(^|[[:space:]])local([[:space:]]|$)'; then
      matched_v6="$resolved"
      break
    fi
  done < <(getent ahostsv6 "$domain" 2>/dev/null | awk '$1 ~ /:/ {print $1}' | sort -u)

  if [[ -n "$ip" ]]; then
    while read -r resolved; do
      [[ -n "$resolved" ]] || continue
      if [[ "$resolved" == "$ip" ]]; then
        matched_v4="$resolved"
        break
      fi
    done < <(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1}' | sort -u)
  fi

  if [[ -n "$matched_v4" && -n "$matched_v6" ]]; then
    echo "已确认 $domain 双栈指向本机：A=$matched_v4，AAAA=$matched_v6"
    return
  fi
  if [[ -n "$matched_v4" ]]; then
    echo "已确认 $domain 的 A 记录指向本机 IPv4：$matched_v4"
    return
  fi
  if [[ -n "$matched_v6" ]]; then
    echo "已确认 $domain 的 AAAA 记录指向本机 IPv6：$matched_v6"
    return
  fi

  if [[ -n "$ip" ]]; then
    die "$domain 的 A / AAAA 记录均未指向本机（本机公网 IPv4：$ip）。"
  else
    die "未检测到 $domain 指向本机 IPv6 的 AAAA 记录，且本机无公网 IPv4。"
  fi
}

shared_caddy_owns_port() {
  local port="$1" pid
  pid="$(systemctl show "$CADDY_SERVICE" -p MainPID --value 2>/dev/null || true)"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  ss -H -lntp "sport = :$port" 2>/dev/null | grep -q "pid=$pid,"
}

ensure_443_available_for_shared_caddy() {
  if ! ss -H -lntp 'sport = :443' 2>/dev/null | grep -q .; then
    return
  fi
  shared_caddy_owns_port 443 && return
  ss -H -lntp 'sport = :443' >&2 || true
  if systemctl is-active --quiet caddy 2>/dev/null ||
    ss -H -ltnp 'sport = :443' 2>/dev/null | grep -qE 'caddy|caddy-naive'; then
    die "检测到另一个 Caddy 正在占用 TCP/443。为避免覆盖它的配置，本脚本不会接管；请先迁移为 shared-caddy，或改用空闲端口。"
  fi
  die "TCP/443 is occupied by a non shared-caddy service. Stop or move that service before installing XHTTP."
}

fetch_caddy_release() {
  local machine release_json ver
  machine="$(uname -m)"
  case "$machine" in
    x86_64|amd64)
      CADDY_ARCH_MODE="forwardproxy"
      release_json="$(curl -fsSL --max-time 30 "$CADDY_RELEASE_API")" || die "无法获取 Caddy/NaiveProxy 发布信息。"
      CADDY_RELEASE_TAG="$(jq -er '.tag_name' <<<"$release_json")" || die "Caddy/NaiveProxy 发布信息缺少版本号。"
      CADDY_RELEASE_ASSET_NAME="$CADDY_RELEASE_ASSET"
      CADDY_RELEASE_URL="$(jq -er --arg name "$CADDY_RELEASE_ASSET_NAME" '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release_json")" ||
        die "Caddy/NaiveProxy 发布缺少 $CADDY_RELEASE_ASSET_NAME。"
      CADDY_RELEASE_DIGEST="$(jq -er --arg name "$CADDY_RELEASE_ASSET_NAME" '.assets[] | select(.name == $name) | .digest // ""' <<<"$release_json" |
        sed 's/^sha256://')" || true
      CADDY_CHECKSUMS_URL=""
      ;;
    aarch64|arm64)
      CADDY_ARCH_MODE="official-arm64"
      release_json="$(curl -fsSL --max-time 30 "$CADDY_OFFICIAL_API")" || die "无法获取官方 Caddy ARM64 发布信息。"
      CADDY_RELEASE_TAG="$(jq -er '.tag_name' <<<"$release_json")" || die "官方 Caddy 发布信息缺少版本号。"
      ver="${CADDY_RELEASE_TAG#v}"
      CADDY_RELEASE_ASSET_NAME="caddy_${ver}_linux_arm64.tar.gz"
      CADDY_RELEASE_URL="$(jq -er --arg name "$CADDY_RELEASE_ASSET_NAME" '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release_json")" ||
        die "官方 Caddy 发布缺少 $CADDY_RELEASE_ASSET_NAME。"
      CADDY_CHECKSUMS_URL="$(jq -er --arg name "caddy_${ver}_checksums.txt" '.assets[] | select(.name == $name) | .browser_download_url' <<<"$release_json")" ||
        die "官方 Caddy 发布缺少校验文件 caddy_${ver}_checksums.txt。"
      CADDY_RELEASE_DIGEST=""
      ;;
    *)
      die "不支持的 CPU 架构：$machine"
      ;;
  esac
}

ensure_caddy_binary() {
  [[ -x "$CADDY_BIN" ]] && return

  local tmp archive binary checksums expected
  tmp="$(mktemp -d)"
  fetch_caddy_release || { rm -rf "$tmp"; exit 1; }
  archive="$tmp/$CADDY_RELEASE_ASSET_NAME"
  curl -fL --retry 3 --max-time 120 "$CADDY_RELEASE_URL" -o "$archive" || { rm -rf "$tmp"; die "Caddy 安装包下载失败。"; }

  if [[ "$CADDY_ARCH_MODE" == "forwardproxy" ]]; then
    if [[ -n "${CADDY_RELEASE_DIGEST:-}" ]]; then
      printf '%s  %s\n' "$CADDY_RELEASE_DIGEST" "$archive" | sha256sum -c - >/dev/null || { rm -rf "$tmp"; die "Caddy/NaiveProxy 安装包 SHA-256 校验失败。"; }
    fi
    tar -xJf "$archive" -C "$tmp" || { rm -rf "$tmp"; die "Caddy/NaiveProxy 安装包解压失败。"; }
    binary="$tmp/caddy-forwardproxy-naive/caddy"
  else
    checksums="$tmp/checksums.txt"
    curl -fL --retry 3 --max-time 30 "$CADDY_CHECKSUMS_URL" -o "$checksums" || { rm -rf "$tmp"; die "官方 Caddy 校验文件下载失败。"; }
    expected="$(awk -v name="$CADDY_RELEASE_ASSET_NAME" '$2 == name { print $1; exit }' "$checksums")"
    if [[ -z "$expected" ]] || ! printf '%s  %s\n' "$expected" "$archive" | sha512sum -c - >/dev/null; then
      rm -rf "$tmp"
      die "官方 Caddy ARM64 安装包 SHA-512 校验失败。"
    fi
    tar -xzf "$archive" -C "$tmp" caddy || { rm -rf "$tmp"; die "官方 Caddy ARM64 安装包解压失败。"; }
    binary="$tmp/caddy"
  fi

  [[ -x "$binary" ]] || { rm -rf "$tmp"; die "Caddy 安装包不完整。"; }
  install -m 755 "$binary" "$CADDY_BIN"
  rm -rf "$tmp"
  echo "已安装 Caddy：${CADDY_RELEASE_TAG}（${CADDY_ARCH_MODE}，校验通过）"
}

ensure_shared_caddy_user() {
  getent group "$CADDY_SERVICE_USER" >/dev/null 2>&1 ||
    groupadd --system "$CADDY_SERVICE_USER"
  id "$CADDY_SERVICE_USER" >/dev/null 2>&1 ||
    useradd --system --gid "$CADDY_SERVICE_USER" --home-dir "$CADDY_STATE_DIR" \
      --no-create-home --shell /usr/sbin/nologin "$CADDY_SERVICE_USER"

  install -d -m 750 -o root -g "$CADDY_SERVICE_USER" "$CADDY_DIR" "$CADDY_SITE_DIR" "$CADDY_ROUTE_DIR"
  install -d -m 700 -o "$CADDY_SERVICE_USER" -g "$CADDY_SERVICE_USER" \
    "$CADDY_STATE_DIR" "$CADDY_DATA_DIR" "$CADDY_CONFIG_DIR"
  find "$CADDY_DIR" -type d -exec chgrp "$CADDY_SERVICE_USER" {} + -exec chmod g+rx {} +
  find "$CADDY_DIR" -type f \( -name 'Caddyfile' -o -name '*.caddy' \) \
    -exec chgrp "$CADDY_SERVICE_USER" {} + -exec chmod g+r {} +
  chown -R "$CADDY_SERVICE_USER:$CADDY_SERVICE_USER" "$CADDY_STATE_DIR"
  chmod -R u+rwX,go-rwx "$CADDY_STATE_DIR"
}

ensure_shared_caddy_base() {
  ensure_shared_caddy_user
  install -d -m 750 -o root -g "$CADDY_SERVICE_USER" "$CADDY_DIR" "$CADDY_SITE_DIR" "$CADDY_ROUTE_DIR"
  # 所有脚本使用同一主配置；仅记录 ERROR 级日志，不留访问日志。
  cat >"$CADDYFILE" <<EOF
{
	admin off
	auto_https disable_redirects
	servers {
		protocols h1 h2
	}
	log {
		output stderr
		level ERROR
		format json
	}
}

import ${CADDY_SITE_DIR}/*.caddy
EOF
  chown root:"$CADDY_SERVICE_USER" "$CADDYFILE"
  chmod 640 "$CADDYFILE"
}

write_shared_caddy_service() {
  cat >"$CADDY_SERVICE_FILE" <<EOF
[Unit]
Description=Shared Caddy reverse proxy and NaiveProxy entry
After=network-online.target
Wants=network-online.target

[Service]
Type=notify
User=${CADDY_SERVICE_USER}
Group=${CADDY_SERVICE_USER}
Environment=XDG_DATA_HOME=${CADDY_DATA_DIR}
Environment=XDG_CONFIG_HOME=${CADDY_CONFIG_DIR}
ExecStartPre=+/bin/chown -R ${CADDY_SERVICE_USER}:${CADDY_SERVICE_USER} ${CADDY_STATE_DIR}
ExecStartPre=+/bin/chmod -R u+rwX,go-rwx ${CADDY_STATE_DIR}
ExecStart=${CADDY_BIN} run --environ --config ${CADDYFILE} --adapter caddyfile
TimeoutStopSec=5s
Restart=on-failure
RestartSec=5
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
LimitNOFILE=1048576
PrivateTmp=true
ReadWritePaths=${CADDY_STATE_DIR}
NoNewPrivileges=true
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

verify_filebrowser_precedence() {
  local site domain tmp host_index fallback_index naive_site
  naive_site="$(find "$CADDY_SITE_DIR" -maxdepth 1 -type f -name "naive-*.caddy" -print -quit 2>/dev/null || true)"
  [[ -n "$naive_site" ]] || return 0
  grep -qE '^:443([,[:space:]]|$)' "$naive_site" || return 0

  for site in "$CADDY_SITE_DIR"/filebrowser-*.caddy; do
    [[ -f "$site" ]] || continue
    domain="${site##*/filebrowser-}"
    domain="${domain%.caddy}"
    tmp="$(mktemp)"
    "$CADDY_BIN" adapt --config "$CADDYFILE" --adapter caddyfile --pretty >"$tmp" || { rm -f "$tmp"; die "Caddy route priority check failed."; }
    host_index="$(jq -r --arg domain "$domain" '[.apps.http.servers[]?.routes | to_entries[] | select(any(.value.match[]?; ((.host? // []) | index($domain)))) | .key] | min // empty' "$tmp")"
    fallback_index="$(jq -r '[.apps.http.servers[]?.routes | to_entries[] | select((.value.match // []) | length == 0) | .key] | min // empty' "$tmp")"
    rm -f "$tmp"
    [[ "$host_index" =~ ^[0-9]+$ && "$fallback_index" =~ ^[0-9]+$ && "$host_index" -lt "$fallback_index" ]] ||
      die "Caddy route priority check failed: File Browser must precede the Naive :443 fallback route."
  done
}

restart_shared_caddy() {
  "$CADDY_BIN" validate --config "$CADDYFILE" --adapter caddyfile >/dev/null ||
    die "shared-caddy config validation failed."
  systemctl daemon-reload
  systemctl enable "$CADDY_SERVICE" >/dev/null
  if systemctl is-active --quiet "$CADDY_SERVICE"; then
    systemctl restart "$CADDY_SERVICE"
  else
    systemctl start "$CADDY_SERVICE"
  fi
  systemctl is-active --quiet "$CADDY_SERVICE" || {
    journalctl -u "$CADDY_SERVICE" --no-pager -n 50 >&2 || true
    die "shared-caddy failed to start."
  }
  verify_filebrowser_precedence
}

ensure_shared_caddy_ready() {
  ensure_443_available_for_shared_caddy
  ensure_caddy_binary
  ensure_shared_caddy_base
  write_shared_caddy_service
}

local_port() {
  local p
  for p in $(seq "$LOCAL_PORT_BASE" $((LOCAL_PORT_BASE + 99))); do
    ss -H -lnt "sport = :$p" 2>/dev/null | grep -q . || { printf '%s' "$p"; return; }
  done
  die "找不到可用的 Xray 本地端口。"
}

wait_for_xray_listener() {
  local port="$1" n
  for n in $(seq 1 10); do
    ss -H -lnt "sport = :$port" 2>/dev/null | grep -qE "127\\.0\\.0\\.1:$port" && return 0
    sleep 1
  done
  journalctl -u xray-xhttp -n 50 --no-pager >&2 || true
  return 1
}

write_xray_service() {
  cat >"$XRAY_SERVICE" <<EOF
[Unit]
Description=Xray XHTTP 节点
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$XRAY_BIN run -c $XRAY_CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
CapabilityBoundingSet=
AmbientCapabilities=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
}

start_xray_service() {
  local port="$1"
  systemctl daemon-reload
  systemctl enable --now xray-xhttp || die "Xray 启动命令失败。"
  systemctl is-active --quiet xray-xhttp || die "Xray 服务未运行。"
  wait_for_xray_listener "$port" || die "Xray 未监听 127.0.0.1:$port。"
}

write_caddy() {
  local domain="$1" port="$2" path="$3" cover_mode="$4" cover_value="$5" trusted_header="$6"
  local site_file="${CADDY_SITE_DIR}/xray-${domain}.caddy"
  local route_dir="${CADDY_ROUTE_DIR}/${domain}"
  local route_file="${route_dir}/xray-xhttp.caddy"

  install -d -m 750 -o root -g "$CADDY_SERVICE_USER" "$CADDY_SITE_DIR" "$route_dir"

  [[ ! -f "${CADDY_SITE_DIR}/naive-${domain}.caddy" ]] ||
    die "XHTTP 与 NaiveProxy 不能使用同一个域名；请为 XHTTP 使用独立子域名。"
  [[ ! -f "${CADDY_SITE_DIR}/singbox-grpc-${domain}.caddy" ]] ||
    die "XHTTP 与 sing-box gRPC 不能使用同一个域名；请为 XHTTP 使用独立子域名。"
  [[ ! -f "${CADDY_SITE_DIR}/singbox-sub-${domain}.caddy" ]] ||
    die "XHTTP 与 sing-box 订阅站点不能使用同一个域名；请为 XHTTP 使用独立子域名。"

  if [[ -f "${CADDY_SITE_DIR}/filebrowser-${domain}.caddy" ]]; then
    rm -f "$site_file"
    cat >"$route_file" <<EOF
handle ${path}* {
	reverse_proxy 127.0.0.1:${port} {
		header_up ${trusted_header} 1
		flush_interval -1
		transport http {
			versions h2c
			keepalive 5m
			keepalive_idle_conns 128
			read_timeout 0
			write_timeout 0
		}
	}
}
EOF
  else
    rm -f "$route_file"
    if [[ "$cover_mode" == "static" ]]; then
      cat >"$site_file" <<EOF
${domain}:443 {
	handle ${path}* {
		reverse_proxy 127.0.0.1:${port} {
			@xhttp_rejected status 400 404
			handle_response @xhttp_rejected {
				root * ${cover_value}
				encode gzip
				header {
					defer
					-Server
					-Via
					X-Content-Type-Options nosniff
				}
				rewrite * /404.html
				file_server {
					status 404
				}
			}
			header_up ${trusted_header} 1
			flush_interval -1
			transport http {
				versions h2c
				keepalive 5m
				keepalive_idle_conns 128
				read_timeout 0
				write_timeout 0
			}
		}
	}

	handle {
		root * ${cover_value}
		encode gzip
		header {
			defer
			-Server
			-Via
			X-Content-Type-Options nosniff
		}
		file_server
	}

	handle_errors {
		root * ${cover_value}
		encode gzip
		header {
			defer
			-Server
			-Via
			X-Content-Type-Options nosniff
		}
		rewrite * /404.html
		file_server
	}
}
EOF
    elif [[ "$cover_mode" == "proxy" && -n "$cover_value" ]]; then
      cat >"$site_file" <<EOF
${domain}:443 {
	handle ${path}* {
		reverse_proxy 127.0.0.1:${port} {
			header_up ${trusted_header} 1
			flush_interval -1
			transport http {
				versions h2c
				keepalive 5m
				keepalive_idle_conns 128
				read_timeout 0
				write_timeout 0
			}
		}
	}

	handle {
		encode gzip
		header {
			defer
			-Server
			-Via
			X-Content-Type-Options nosniff
		}
		reverse_proxy https://${cover_value} {
			header_up Host ${cover_value}
		}
	}
}
EOF
    else
      cat >"$site_file" <<EOF
${domain}:443 {
	handle ${path}* {
		reverse_proxy 127.0.0.1:${port} {
			header_up ${trusted_header} 1
			flush_interval -1
			transport http {
				versions h2c
				keepalive 5m
				keepalive_idle_conns 128
				read_timeout 0
				write_timeout 0
			}
		}
	}
	respond 404
}
EOF
    fi
  fi

  chown root:"$CADDY_SERVICE_USER" "$site_file" "$route_file" 2>/dev/null || true
  chmod 640 "$site_file" "$route_file" 2>/dev/null || true

  restart_shared_caddy
}

verify_node_end_to_end() {
  local domain="$1" i cert_ok=false
  echo
  echo "正在等待 ${domain}:443 TLS 证书签发并执行端到端代理实测（最多等待 30 秒）..."
  for i in $(seq 1 15); do
    if echo | openssl s_client -servername "$domain" -connect 127.0.0.1:443 -verify_return_error </dev/null >/dev/null 2>&1; then
      cert_ok=true
      break
    fi
    sleep 2
  done
  if [[ "$cert_ok" == "true" ]]; then
    local dates
    dates="$(echo | openssl s_client -servername "$domain" -connect 127.0.0.1:443 </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null || true)"
    echo "✅ TLS 证书已就绪（${dates#notAfter=}）"
    if [[ -x "$XRAY_UPDATER" && -f "$XRAY_HEALTH" ]]; then
      if "$XRAY_UPDATER" --probe-only >/dev/null 2>&1; then
        echo "✅ 端到端 XHTTP+TLS 代理连通性实测通过（本机客户端 → 443 TLS → Caddy → h2c → Xray → 公网出站正常）"
      else
        echo "⚠️ 证书已就绪，但端到端代理出站自检暂未通过，可稍后用菜单 12 重试或查看日志。"
      fi
    fi
  else
    echo "⚠️ 30 秒内尚未拿到正式受信任 TLS 证书（可能 DNS 尚未全局生效或走手动同步证书），可稍后用菜单 12 执行自检。"
  fi
}

probe_node() {
  require_node_files
  local domain
  domain="$(info_value DOMAIN)"
  [[ -x "$XRAY_UPDATER" && -f "$XRAY_HEALTH" ]] || install_auto_updater "$domain"
  verify_node_end_to_end "$domain"
}

install_node() {
  install_deps
  configure_swap
  configure_bbr_and_tuning
  configure_china_time
  configure_journald_limit
  configure_fail2ban
  configure_firewall
  configure_ssh_hardening
  ensure_shared_caddy_ready
  install_xray
  systemctl stop xray-xhttp 2>/dev/null || true

  local domain ip port uuid path name tmp link caddy_conf trusted_header
  local cover_mode="static" cover_value="$DEFAULT_STATIC_SITE_DIR" cover_choice=""
  local vless_decryption="none" vless_encryption="none" encryption_pair

  read -r -p "请输入已解析到本机的 XHTTP 域名/子域名：" domain
  domain="${domain#https://}"; domain="${domain%%/*}"; domain="${domain,,}"
  valid_domain "$domain" || die "域名格式不正确。"
  local domain_strategy
  ip="$(public_ipv4)"
  domain_strategy="$(preferred_domain_strategy "$ip")"
  if [[ -n "$ip" ]]; then
    echo "检测到本机具备公网 IPv4（$ip），出站策略将设为 ${domain_strategy}（IPv4 优先、IPv6 兜底）。"
  else
    echo "检测到本机为纯 IPv6 环境，将自动采用 AAAA 校验，出站策略设为 ${domain_strategy}（IPv6 优先、IPv4 兜底）。"
  fi
  if confirm_yes "是否校验域名 $domain 解析到本机 IP（多机智能 DNS 切线共享域名可输入 n 跳过）？"; then
    check_domain "$domain" "$ip"
  fi

  if [[ -f "${CADDY_SITE_DIR}/filebrowser-${domain}.caddy" ]]; then
    echo "检测到 File Browser 正在共用 ${domain}:443；保留网盘根路径，XHTTP 只添加随机路径路由。"
    cover_mode="filebrowser"
    cover_value=""
  else
    echo
    echo "请选择伪装站点方式（默认 1，每台机器生成独一无二的多页静态网页）："
    echo "  1. 自动生成本机专属静态伪装站（推荐，默认 ${DEFAULT_STATIC_SITE_DIR}）"
    echo "  2. 使用已存在的本地静态站目录（适合多机共享同一伪装站）"
    echo "  3. 反代外部网站域名"
    read -r -p "请选择 [1]: " cover_choice
    case "${cover_choice:-1}" in
      1)
        cover_mode="static"
        cover_value="$DEFAULT_STATIC_SITE_DIR"
        generate_unique_static_site "$cover_value" "$domain"
        ;;
      2)
        cover_mode="static"
        read -r -p "请输入本地静态站目录路径 [${DEFAULT_STATIC_SITE_DIR}]: " cover_value
        cover_value="${cover_value:-$DEFAULT_STATIC_SITE_DIR}"
        [[ -d "$cover_value" && -f "${cover_value}/index.html" ]] || die "目录不存在或缺少 index.html：$cover_value"
        if [[ ! -f "${cover_value}/404.html" ]]; then
          cp "${cover_value}/index.html" "${cover_value}/404.html"
        fi
        chown -R root:"$CADDY_SERVICE_USER" "$cover_value" 2>/dev/null || true
        find "$cover_value" -type d -exec chmod 755 {} +
        find "$cover_value" -type f -exec chmod 644 {} +
        ;;
      3)
        cover_mode="proxy"
        read -r -p "反代伪装网站域名（例如 www.example.com）: " cover_value
        cover_value="${cover_value#https://}"; cover_value="${cover_value#http://}"; cover_value="${cover_value%%/*}"; cover_value="${cover_value,,}"
        valid_domain "$cover_value" || die "根路径反代域名格式不正确。"
        [[ "$cover_value" != "$domain" ]] || die "根路径反代域名不能和 XHTTP 域名相同，否则会形成循环反代。"
        ;;
      *)
        die "无效的伪装站点选项。"
        ;;
    esac
  fi

  if confirm_yes "是否启用 VLESS Encryption（默认开启；输入 n 关闭；需要兼容的新版 Xray 客户端）?"; then
    encryption_pair="$(generate_vless_encryption_pair)"
    IFS=$'\t' read -r vless_decryption vless_encryption <<<"$encryption_pair"
    [[ -n "$vless_decryption" && -n "$vless_encryption" ]] || die "VLESS Encryption 参数读取失败。"
  fi

  port="$(local_port)"
  uuid="$(cat /proc/sys/kernel/random/uuid)"
  path="/$(openssl rand -hex 8)"
  trusted_header="X-Xray-Trusted-$(openssl rand -hex 16)"
  read -r -p "节点名称 [XHTTP]: " name
  name="${name:-XHTTP}"; name="${name// /-}"

  mkdir -p "$XRAY_DIR"; tmp="$(mktemp --suffix=.json)"
  cat >"$tmp" <<EOF
{
  "log": {
    "loglevel": "warning",
    "access": "none"
  },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": $port,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "email": "xhttp"
          }
        ],
        "decryption": "$(json_escape "$vless_decryption")"
      },
      "streamSettings": {
        "network": "xhttp",
        "sockopt": {
          "trustedXForwardedFor": [
            "$trusted_header"
          ]
        },
        "xhttpSettings": {
          "path": "$path",
          "mode": "auto"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct",
      "streamSettings": {
        "sockopt": {
          "domainStrategy": "$domain_strategy"
        }
      }
    }
  ]
}
EOF
  "$XRAY_BIN" run -test -format json -c "$tmp" >/dev/null || { rm -f "$tmp"; die "生成的 Xray 配置未通过校验。"; }
  install -m 600 "$tmp" "$XRAY_CONFIG"; rm -f "$tmp"
  write_xray_service
  start_xray_service "$port"
  write_caddy "$domain" "$port" "$path" "$cover_mode" "$cover_value" "$trusted_header"
  if [[ -f "${CADDY_SITE_DIR}/filebrowser-${domain}.caddy" ]]; then
    caddy_conf="${CADDY_ROUTE_DIR}/${domain}/xray-xhttp.caddy"
  else
    caddy_conf="${CADDY_SITE_DIR}/xray-${domain}.caddy"
  fi

  install_auto_updater "$domain"
  verify_node_end_to_end "$domain"

  link="vless://${uuid}@${domain}:443?encryption=$(urlencode "$vless_encryption")&security=tls&sni=${domain}&fp=chrome&type=xhttp&path=${path}&mode=auto#${name}"
  cat >"$XRAY_INFO" <<EOF
NODE_NAME='$name'
DOMAIN='$domain'
LOCAL_PORT='$port'
PATH='$path'
UUID='$uuid'
CADDY_CONF='$caddy_conf'
COVER_MODE='$cover_mode'
COVER_VALUE='$cover_value'
COVER_DOMAIN='$([[ "$cover_mode" == "proxy" ]] && printf '%s' "$cover_value" || true)'
TRUSTED_HEADER='$trusted_header'
VLESS_ENCRYPTION='$vless_encryption'
LINK='$link'
EOF
  chmod 600 "$XRAY_INFO"
  echo
  echo "XHTTP 节点已创建（生产级基线 $SCRIPT_VERSION），公网 TCP/443 通过 shared-caddy 共享："
  echo "$link"
  if [[ "$cover_mode" == "static" ]]; then
    echo "本地专属静态伪装站：${cover_value}"
  elif [[ "$cover_mode" == "proxy" && -n "$cover_value" ]]; then
    echo "根路径已反代到：https://${cover_value}"
  fi
  echo
  qrencode -t ANSIUTF8 "$link"
  echo
  if confirm_yes "是否将这个 XHTTP 节点加入统一聚合订阅？"; then
    sync_subscription_node
  fi
}

info_value() { sed -n "s/^$1='\\(.*\\)'$/\\1/p" "$XRAY_INFO"; }
subscription_info_value() { if [[ -f "$SUBSCRIPTION_INFO_FILE" ]]; then sed -n "s/^$1='\\(.*\\)'$/\\1/p" "$SUBSCRIPTION_INFO_FILE"; fi; return 0; }
agent_info_value() { if [[ -f "$DASHBOARD_AGENT_CONF" ]]; then sed -n "s/^$1='\\(.*\\)'$/\\1/p" "$DASHBOARD_AGENT_CONF"; fi; return 0; }
require_node_files() { [[ -f "$XRAY_INFO" && -f "$XRAY_CONFIG" ]] || die "未找到 XHTTP 节点，请先安装。"; }

saved_vless_encryption() {
  local encryption link
  encryption="$(info_value VLESS_ENCRYPTION)"
  if [[ -z "$encryption" || "$encryption" == "none" ]]; then
    link="$(info_value LINK)"
    if [[ "$link" == *"encryption="* ]]; then
      encryption="${link#*encryption=}"
      encryption="${encryption%%&*}"
    fi
  fi
  printf '%s' "${encryption:-none}"
}

load_subscription_identity() {
  SUB_DASHBOARD_URL="$(agent_info_value DASHBOARD_URL)"
  SUB_INGEST_TOKEN="$(agent_info_value INGEST_TOKEN)"
  SUB_NODE_ID="$(agent_info_value NODE_ID)"
  [[ -n "$SUB_DASHBOARD_URL" ]] || SUB_DASHBOARD_URL="$(subscription_info_value DASHBOARD_URL)"
  [[ -n "$SUB_INGEST_TOKEN" ]] || SUB_INGEST_TOKEN="$(subscription_info_value INGEST_TOKEN)"
  [[ -n "$SUB_NODE_ID" ]] || SUB_NODE_ID="$(subscription_info_value NODE_ID)"
  SUB_DASHBOARD_URL="${SUB_DASHBOARD_URL:-$DEFAULT_DASHBOARD_URL}"
  [[ -n "$SUB_DASHBOARD_URL" ]] || read -rp "聚合订阅服务地址（HTTPS）: " SUB_DASHBOARD_URL
  SUB_DASHBOARD_URL="${SUB_DASHBOARD_URL%/}"
  if [[ -z "$SUB_NODE_ID" && -r /etc/machine-id ]]; then
    SUB_NODE_ID="xhttp-$(tr -cd 'a-zA-Z0-9' </etc/machine-id | head -c 20)"
  fi
  [[ "$SUB_DASHBOARD_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "订阅服务地址必须是 HTTPS 地址。"
  [[ "$SUB_NODE_ID" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]] || die "订阅节点 ID 格式错误。"
  if [[ -z "$SUB_INGEST_TOKEN" ]]; then
    read -rsp "VPS 状态面板上报密钥（输入不显示）: " SUB_INGEST_TOKEN
    echo
  fi
  [[ "$SUB_INGEST_TOKEN" =~ ^[A-Za-z0-9._~-]{16,512}$ ]] || die "上报密钥格式错误。"
}

sync_subscription_node() {
  require_node_files
  local quiet="${1:-false}" name domain uuid path encryption payload response subscription_url
  name="$(info_value NODE_NAME)"
  domain="$(info_value DOMAIN)"
  uuid="$(info_value UUID)"
  path="$(info_value PATH)"
  encryption="$(saved_vless_encryption)"
  [[ "$encryption" =~ ^[A-Za-z0-9._-]+$ ]] || die "保存的 VLESS Encryption 客户端参数格式错误。"
  load_subscription_identity
  payload="$(printf '{"node_id":"%s","name":"%s","server":"%s","port":443,"uuid":"%s","sni":"%s","host":"%s","path":"%s","encryption":"%s","insecure":false}' \
    "$(json_escape "$SUB_NODE_ID")" "$(json_escape "$name")" "$(json_escape "$domain")" \
    "$(json_escape "$uuid")" "$(json_escape "$domain")" "$(json_escape "$domain")" "$(json_escape "$path")" \
    "$(json_escape "$encryption")")"
  if ! response="$(curl -fsS --max-time 20 -X POST "${SUB_DASHBOARD_URL}/api/v1/xhttp" \
    -H "Authorization: Bearer ${SUB_INGEST_TOKEN}" -H "Content-Type: application/json" --data "$payload")"; then
    echo "警告：XHTTP 节点未能登记到聚合订阅服务。" >&2
    return 1
  fi
  subscription_url="$(sed -n 's/.*"subscription_url":"\([^"]*\)".*/\1/p' <<<"$response")"
  [[ "$subscription_url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/sub/anytls/[a-f0-9]{64}$ ]] ||
    die "订阅服务未返回有效链接。"
  install -d -m 700 "$XRAY_DIR"
  cat >"$SUBSCRIPTION_INFO_FILE" <<EOF
DASHBOARD_URL='$SUB_DASHBOARD_URL'
INGEST_TOKEN='$SUB_INGEST_TOKEN'
NODE_ID='$SUB_NODE_ID'
SUBSCRIPTION_URL='$subscription_url'
EOF
  chmod 600 "$SUBSCRIPTION_INFO_FILE"
  if [[ "$quiet" != "true" ]]; then
    echo
    echo "统一聚合订阅（Mihomo / Clash Meta）："
    echo "$subscription_url"
    echo "同一 VPS 的其他协议也可加入这条订阅链接。"
  fi
}

remove_subscription_node() {
  local quiet="${1:-false}" dashboard_url ingest_token node_id payload
  [[ -f "$SUBSCRIPTION_INFO_FILE" ]] || { [[ "$quiet" == "true" ]] || echo "当前 XHTTP 节点未加入聚合订阅。"; return 0; }
  dashboard_url="$(subscription_info_value DASHBOARD_URL)"
  ingest_token="$(subscription_info_value INGEST_TOKEN)"
  node_id="$(subscription_info_value NODE_ID)"
  payload="$(printf '{"node_id":"%s"}' "$(json_escape "$node_id")")"
  if ! curl -fsS --max-time 20 -X POST "${dashboard_url}/api/v1/xhttp/delete" \
    -H "Authorization: Bearer ${ingest_token}" -H "Content-Type: application/json" --data "$payload" >/dev/null; then
    echo "警告：无法从聚合订阅移除此 XHTTP 节点；本地记录暂未删除。" >&2
    return 1
  fi
  rm -f "$SUBSCRIPTION_INFO_FILE"
  [[ "$quiet" == "true" ]] || echo "当前 XHTTP 节点已退出聚合订阅。"
}

generate_subscription() { sync_subscription_node "${1:-false}"; }

show_link() {
  require_node_files
  local link
  link="$(info_value LINK)"
  echo "$link"
  echo
  qrencode -t ANSIUTF8 "$link"
  if [[ -f "$SUBSCRIPTION_INFO_FILE" ]]; then
    echo
    echo "统一聚合订阅（Mihomo / Clash Meta）："
    subscription_info_value SUBSCRIPTION_URL
  fi
}
show_status() {
  systemctl status xray-xhttp shared-caddy --no-pager || true
  echo
  echo "=== 自动更新定时器 ==="
  systemctl list-timers xray-xhttp-update.timer --no-pager 2>/dev/null || true
}
show_logs() { journalctl -u xray-xhttp -n 100 --no-pager; }
restart_xray() { require_node_files; local port; port="$(info_value LOCAL_PORT)"; systemctl restart xray-xhttp; wait_for_xray_listener "$port" || die "Xray 重启后未正常监听。"; echo "Xray 已重启。"; }

harden_existing_node() {
  require_node_files
  install_deps
  configure_swap
  configure_bbr_and_tuning
  configure_china_time
  configure_journald_limit
  configure_fail2ban
  configure_firewall
  configure_ssh_hardening

  local domain
  domain="$(info_value DOMAIN)"
  [[ -n "$domain" ]] || die "未能读取现有节点域名。"

  local cur_ip domain_strategy
  cur_ip="$(public_ipv4)"
  domain_strategy="$(preferred_domain_strategy "$cur_ip")"
  # 补齐出站策略与 access: none（完全不动 UUID / path / decryption / port）
  python3 - "$XRAY_CONFIG" "$domain_strategy" <<'PY'
import json, sys
from pathlib import Path
p = Path(sys.argv[1])
strategy = sys.argv[2]
cfg = json.loads(p.read_text(encoding="utf-8"))
cfg.setdefault("log", {})["loglevel"] = "warning"
cfg["log"]["access"] = "none"
obs = cfg.get("outbounds") or []
if obs and isinstance(obs[0], dict):
    obs[0].setdefault("streamSettings", {}).setdefault("sockopt", {})["domainStrategy"] = strategy
tmp = p.with_suffix(".tmp.json")
tmp.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
tmp.chmod(0o600)
tmp.replace(p)
PY
  "$XRAY_BIN" run -test -c "$XRAY_CONFIG" >/dev/null || die "补齐配置后 Xray 校验失败。"
  write_xray_service
  systemctl daemon-reload
  restart_xray
  install_auto_updater "$domain"
  echo "现有节点已无损补齐全部生产级加固、内核调优、${domain_strategy} 出站与每日自动更新（连接参数未变）。"
}

regen_static_site() {
  require_node_files
  local domain site_dir
  domain="$(info_value DOMAIN)"
  site_dir="$(info_value COVER_VALUE || true)"
  [[ -n "$site_dir" && "$site_dir" == /* ]] || site_dir="$DEFAULT_STATIC_SITE_DIR"
  echo "将为 ${domain} 在 ${site_dir} 重新生成一套全新的随机主题静态伪装站。"
  confirm_yes "是否继续？" || return 0
  generate_unique_static_site "$site_dir" "$domain"
  echo "已完成静态伪装站刷新，无需重启 Xray/Caddy。"
}

upgrade_xray() {
  require_node_files
  [[ -x "$XRAY_BIN" ]] || die "未找到已安装的 Xray 内核。"
  local domain
  domain="$(info_value DOMAIN)"
  if [[ ! -x "$XRAY_UPDATER" || ! -f "$XRAY_HEALTH" ]]; then
    install_auto_updater "$domain"
  fi
  echo "正在调用生产级自动更新器检查并更新 Xray-core（含 SHA-256 与端到端兼容性实测）..."
  "$XRAY_UPDATER"
}

uninstall_node() {
  confirm_yes "是否卸载本脚本创建的 XHTTP 节点？" || return
  local conf=""
  if [[ -f "$XRAY_INFO" ]]; then
    conf="$(info_value CADDY_CONF || true)"
    [[ -n "$conf" ]] || conf="$(info_value NGINX_CONF || true)"
  fi
  remove_subscription_node true || true
  systemctl disable --now xray-xhttp xray-xhttp-update.timer 2>/dev/null || true
  rm -f "$XRAY_SERVICE" "$XRAY_UPDATE_SERVICE" "$XRAY_UPDATE_TIMER" "$XRAY_UPDATER" "$XRAY_CONFIG" "$XRAY_INFO" "$XRAY_HEALTH" "$SUBSCRIPTION_INFO_FILE"
  [[ -n "$conf" ]] && rm -f "$conf"
  systemctl daemon-reload
  if [[ -f "$CADDYFILE" && -x "$CADDY_BIN" ]]; then
    restart_shared_caddy || true
  fi
  echo "XHTTP 节点与自动更新器已卸载；Xray 二进制保留在 $XRAY_ROOT，系统防火墙与内核调优保留。"
}

menu() {
  cat <<EOF
========================================
 Xray XHTTP TLS 节点脚本 $SCRIPT_VERSION
========================================
1. 安装 / 重建 XHTTP 节点（含全套生产基线）
2. 查看节点链接和二维码
3. 查看状态与自动更新计划
4. 查看日志
5. 重启 Xray
6. 卸载 XHTTP 节点
7. 加入 / 更新聚合订阅
8. 退出聚合订阅
9. 检查 / 更新 Xray-core（含端到端实测回滚）
10. 补齐现有节点调优、加固与自动更新（不改连接）
11. 重新生成本机专属静态伪装站
12. 端到端证书与代理连通性自检
13. 配置 / 开启虚拟内存 Swap
0. 退出
EOF
  local choice
  read -r -p "请选择：" choice
  case "$choice" in
    1) install_node ;;
    2) show_link ;;
    3) show_status ;;
    4) show_logs ;;
    5) restart_xray ;;
    6) uninstall_node ;;
    7) generate_subscription ;;
    8) remove_subscription_node ;;
    9) upgrade_xray ;;
    10) harden_existing_node ;;
    11) regen_static_site ;;
    12) probe_node ;;
    13) configure_swap ;;
    0) exit 0 ;;
    *) die "无效选项。" ;;
  esac
}

require_root
case "${1:-}" in
  install) install_node ;;
  link) show_link ;;
  status) show_status ;;
  logs) show_logs ;;
  restart) restart_xray ;;
  update|upgrade) upgrade_xray ;;
  harden|optimize) harden_existing_node ;;
  regen-site) regen_static_site ;;
  probe|check) probe_node ;;
  swap) configure_swap ;;
  subscription|subscribe|sub) generate_subscription ;;
  unsubscribe|unsub) remove_subscription_node ;;
  uninstall) uninstall_node ;;
  *) menu ;;
esac
