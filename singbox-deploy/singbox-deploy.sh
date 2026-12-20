#!/usr/bin/env bash
#
# singbox-deploy.sh — M2+M3：7 协议完整可部署版
#
#   ① VLESS + REALITY (Vision)      Xray          TCP  ${PORT_REALITY}
#   ② VLESS + XHTTP (REALITY)       Xray          TCP  ${PORT_XHTTP}
#   ③ Trojan + REALITY              Xray          TCP  ${PORT_TROJAN}
#   ④ Hysteria2                     sing-box      UDP  ${PORT_HY2}
#   ⑤ TUIC v5                       sing-box      UDP  ${PORT_TUIC}
#   ⑥ Juicity                       juicity-server UDP ${PORT_JUICITY}
#   ⑦ Mieru (mita)                  mita          TCP ${PORT_MITA_TCP} / UDP ${PORT_MITA_UDP}
#
# 说明：
#   - 本脚本在 macOS / 非 root 环境仅支持 `gen-config`（渲染配置 + 静态校验 + 分享页）；
#   - install / status / share / uninstall / update 面向 Linux root 真机；
#     其中 install / update 会按 amd64/arm64 自动下载 4 个内核二进制（本机不执行下载）。
#   - 凭据（UUID / 密码 / 密钥）全部运行时生成，脚本内无任何硬编码口令（AC18）。
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# ---- 默认参数（随后由 config.conf 覆盖）----
PORT_REALITY=${PORT_REALITY:-443}
PORT_XHTTP=${PORT_XHTTP:-}
PORT_TROJAN=${PORT_TROJAN:-}
PORT_HY2=${PORT_HY2:-}
PORT_TUIC=${PORT_TUIC:-}
PORT_JUICITY=${PORT_JUICITY:-}
PORT_MITA_TCP=${PORT_MITA_TCP:-}
PORT_MITA_UDP=${PORT_MITA_UDP:-}
REALITY_DEST=${REALITY_DEST:-"www.microsoft.com:443"}
REALITY_SERVERNAME=${REALITY_SERVERNAME:-"www.microsoft.com"}
REALITY_FINGERPRINT=${REALITY_FINGERPRINT:-"chrome"}
XHTTP_PATH=${XHTTP_PATH:-"/xhttp"}
CERT_PATH=${CERT_PATH:-"/etc/singbox-deploy/certs/fullchain.pem"}
KEY_PATH=${KEY_PATH:-"/etc/singbox-deploy/certs/privkey.pem"}
INSTALL_DIR=${INSTALL_DIR:-"/etc/singbox-deploy"}
BIN_DIR=${BIN_DIR:-"/opt/singbox-deploy/bin"}
BUILD_DIR=${BUILD_DIR:-"build"}
HY2_MASQUERADE=${HY2_MASQUERADE:-"https://www.bing.com"}
TUIC_CONGESTION=${TUIC_CONGESTION:-"bbr"}
JUICITY_CONGESTION=${JUICITY_CONGESTION:-"bbr"}
MITA_USER=${MITA_USER:-"user1"}
# ---- 订阅服务（HTTPS，公共信任 IP 证书）----
SUB_PORT=${SUB_PORT:-2096}
SUB_ENABLE=${SUB_ENABLE:-1}
SUB_HTTP_PORT=${SUB_HTTP_PORT:-20880}

# ---- 载入 config.conf ----
if [ -f "$SCRIPT_DIR/config.conf" ]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/config.conf"
fi

# BUILD_DIR 解析为脚本目录下的绝对路径
case "$BUILD_DIR" in
  /*) : ;;
  *) BUILD_DIR="$SCRIPT_DIR/$BUILD_DIR" ;;
esac

# ============================================================================
# 端口解析：REALITY 固定 443；其余留空则在 8000-30000 随机取空闲端口
#   - 重装复用：/etc/singbox-deploy/ports.env 存在则 source（同端口）
#   - ss 不可用（macOS）时占用集合为空，静默跳过
# ============================================================================
resolve_ports() {
  local ports_env="$INSTALL_DIR/ports.env"
  local _pnames _listen name val cand try ports_dir
  _pnames="PORT_XHTTP PORT_TROJAN PORT_HY2 PORT_TUIC PORT_JUICITY PORT_MITA_TCP PORT_MITA_UDP"

  # 重装复用：已有 ports.env 则载入
  if [ -f "$ports_env" ]; then
    # shellcheck disable=SC1090
    . "$ports_env"
  fi

  # 收集已占用端口（去重）；ss 不可用则仅保留 443 预留
  _listen=""
  if command -v ss >/dev/null 2>&1; then
    _listen="$({ ss -tulnH 2>/dev/null || true; } | awk '{print $5}' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ' || true)"
  fi
  local used=" $_listen 443 "

  # 逐端口：留空或已被占用 → 在 [8000,30000] 随机取空闲端口（最多 100 次）
  for name in $_pnames; do
    val="${!name}"
    if [ -z "$val" ] || [[ " $used " == *" $val "* ]]; then
      cand=""
      try=0
      while [ "$try" -lt 100 ]; do
        cand=$(( RANDOM % 22001 + 8000 ))
        if [[ " $used " != *" $cand "* ]]; then
          break
        fi
        cand=""
        try=$(( try + 1 ))
      done
      [ -n "$cand" ] || die "端口随机化失败（${name}，已尝试 100 次）"
      printf -v "$name" '%s' "$cand"
      used="$used$cand "
    else
      used="$used$val "
    fi
  done

  # REALITY 固定 443（唯一特定端口）
  PORT_REALITY=443

  # 持久化（/etc/singbox-deploy 可写时；本机 gen-config 不可写则跳过）
  ports_dir="$(dirname "$ports_env")"
  if mkdir -p "$ports_dir" 2>/dev/null && [ -w "$ports_dir" ]; then
    (
      umask 077
      {
        printf 'PORT_REALITY=%s\n'  "$PORT_REALITY"
        printf 'PORT_XHTTP=%s\n'    "$PORT_XHTTP"
        printf 'PORT_TROJAN=%s\n'   "$PORT_TROJAN"
        printf 'PORT_HY2=%s\n'      "$PORT_HY2"
        printf 'PORT_TUIC=%s\n'     "$PORT_TUIC"
        printf 'PORT_JUICITY=%s\n'  "$PORT_JUICITY"
        printf 'PORT_MITA_TCP=%s\n' "$PORT_MITA_TCP"
        printf 'PORT_MITA_UDP=%s\n' "$PORT_MITA_UDP"
      } > "$ports_env"
    )
    chmod 600 "$ports_env" 2>/dev/null || true
  fi
}

# ============================================================================
# 通用输出
# ============================================================================
info() { printf '[信息] %s\n' "$*"; }
warn() { printf '[警告] %s\n' "$*" >&2; }
die()  { printf '[错误] %s\n' "$*" >&2; exit 1; }

# ============================================================================
# 凭据生成（运行时随机，不写死）
# ============================================================================
gen_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr 'A-Z' 'a-z'
  elif [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    printf '%s-%s-%s-%s-%s\n' \
      "$(openssl rand -hex 4)" "$(openssl rand -hex 2)" \
      "$(openssl rand -hex 2)" "$(openssl rand -hex 2)" \
      "$(openssl rand -hex 6)"
  fi
}

gen_password() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 24 | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-20
  else
    LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | cut -c1-20
  fi
}

gen_shortid() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 4
  else
    LC_ALL=C tr -dc 'a-f0-9' </dev/urandom | cut -c1-8
  fi
}

# 渲染专用的占位密钥 / 凭据（真实密钥在 install 阶段生成）
prepare_render_credentials() {
  XRAY_UUID="$(gen_uuid)"
  HY2_PASSWORD="$(gen_password)"
  TROJAN_PASSWORD="$(gen_password)"
  TUIC_UUID="$(gen_uuid)"
  TUIC_PASSWORD="$(gen_password)"
  JUICITY_UUID="$(gen_uuid)"
  JUICITY_PASSWORD="$(gen_password)"
  MITA_PASSWORD="$(gen_password)"
  REALITY_SHORT_ID="$(gen_shortid)"
  # REALITY 密钥对：render-only 用占位，install 时由 xray 生成
  REALITY_PRIVATE_KEY="REPLACE_WITH_XRAY_X25519_PRIVATE_KEY"
  REALITY_PUBLIC_KEY="REPLACE_WITH_XRAY_X25519_PUBLIC_KEY"
  # juicity 自签证书：install 阶段读取 PEM 内容填入；render 用占位
  JUICITY_CERT="REPLACE_WITH_CERT_PEM"
  JUICITY_KEY="REPLACE_WITH_KEY_PEM"
}

# ============================================================================
# Xray 配置渲染（①②③）
# ============================================================================
render_xray() {
  jq -n \
    --argjson portReality "$PORT_REALITY" \
    --argjson portXhttp "$PORT_XHTTP" \
    --argjson portTrojan "$PORT_TROJAN" \
    --arg id "$XRAY_UUID" \
    --arg privkey "$REALITY_PRIVATE_KEY" \
    --arg dest "$REALITY_DEST" \
    --arg sni "$REALITY_SERVERNAME" \
    --arg sid "$REALITY_SHORT_ID" \
    --arg xhttpPath "$XHTTP_PATH" \
    --arg trojanpass "$TROJAN_PASSWORD" \
    '{
      "log": { "loglevel": "warning" },
      "inbounds": [
        {
          "tag": "vless-reality",
          "listen": "0.0.0.0",
          "port": $portReality,
          "protocol": "vless",
          "settings": {
            "clients": [ { "id": $id, "flow": "xtls-rprx-vision" } ],
            "decryption": "none"
          },
          "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": {
              "show": false,
              "dest": $dest,
              "xver": 0,
              "serverNames": [ $sni ],
              "privateKey": $privkey,
              "shortIds": [ $sid ]
            }
          },
          "sniffing": { "enabled": true, "destOverride": [ "http", "tls", "quic" ] }
        },
        {
          "tag": "vless-xhttp",
          "listen": "0.0.0.0",
          "port": $portXhttp,
          "protocol": "vless",
          "settings": {
            "clients": [ { "id": $id } ],
            "decryption": "none"
          },
          "streamSettings": {
            "network": "xhttp",
            "security": "reality",
            "realitySettings": {
              "show": false,
              "dest": $dest,
              "xver": 0,
              "serverNames": [ $sni ],
              "privateKey": $privkey,
              "shortIds": [ $sid ]
            },
            "xhttpSettings": { "path": $xhttpPath, "mode": "auto" }
          }
        },
        {
          "tag": "trojan-reality",
          "listen": "0.0.0.0",
          "port": $portTrojan,
          "protocol": "trojan",
          "settings": {
            "clients": [ { "password": $trojanpass } ]
          },
          "streamSettings": {
            "network": "tcp",
            "security": "reality",
            "realitySettings": {
              "show": false,
              "dest": $dest,
              "xver": 0,
              "serverNames": [ $sni ],
              "privateKey": $privkey,
              "shortIds": [ $sid ]
            }
          }
        }
      ],
      "outbounds": [
        { "protocol": "freedom", "tag": "direct" },
        { "protocol": "blackhole", "tag": "block" }
      ]
    }'
}

# ============================================================================
# sing-box 配置渲染（④⑤）
# ============================================================================
render_singbox() {
  jq -n \
    --argjson portHy2 "$PORT_HY2" \
    --argjson portTuic "$PORT_TUIC" \
    --arg hy2pass "$HY2_PASSWORD" \
    --arg tuicid "$TUIC_UUID" \
    --arg tuicpass "$TUIC_PASSWORD" \
    --arg cert "$CERT_PATH" \
    --arg key "$KEY_PATH" \
    --arg masq "$HY2_MASQUERADE" \
    --arg cc "$TUIC_CONGESTION" \
    '{
      "log": { "level": "warn", "timestamp": true },
      "inbounds": [
        {
          "type": "hysteria2",
          "tag": "hysteria2-in",
          "listen": "::",
          "listen_port": $portHy2,
          "users": [ { "name": "user1", "password": $hy2pass } ],
          "tls": {
            "enabled": true,
            "certificate_path": $cert,
            "key_path": $key
          },
          "masquerade": $masq
        },
        {
          "type": "tuic",
          "tag": "tuic-in",
          "listen": "::",
          "listen_port": $portTuic,
          "users": [ { "uuid": $tuicid, "password": $tuicpass } ],
          "congestion_control": $cc,
          "tls": {
            "enabled": true,
            "certificate_path": $cert,
            "key_path": $key
          }
        }
      ],
      "outbounds": [
        { "type": "direct", "tag": "direct" }
      ]
    }'
}

# ============================================================================
# juicity 配置渲染（⑥）
# ============================================================================
render_juicity() {
  jq -n \
    --arg listen ":$PORT_JUICITY" \
    --arg uuid "$JUICITY_UUID" \
    --arg pass "$JUICITY_PASSWORD" \
    --arg cert "$CERT_PATH" \
    --arg key "$KEY_PATH" \
    --arg cc "$JUICITY_CONGESTION" \
    '{
      "listen": $listen,
      "users": { ($uuid): $pass },
      "certificate": $cert,
      "private_key": $key,
      "congestion_control": $cc,
      "log_level": "info"
    }'
}

# ============================================================================
# mita / mieru 配置渲染（⑦）
# ============================================================================
render_mita() {
  jq -n \
    --arg tcpPort "${PORT_MITA_TCP}-${PORT_MITA_TCP}" \
    --arg udpPort "${PORT_MITA_UDP}-${PORT_MITA_UDP}" \
    --arg user "$MITA_USER" \
    --arg pass "$MITA_PASSWORD" \
    '{
      "portBindings": [
        { "portRange": $tcpPort, "protocol": "TCP" },
        { "portRange": $udpPort, "protocol": "UDP" }
      ],
      "users": [ { "name": $user, "password": $pass } ],
      "loggingLevel": "INFO"
    }'
}

# ============================================================================
# 分享页：HTML + 二维码（有 qrencode 则内联，无则仅链接）
# ============================================================================
html_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# 用 qrencode 生成 PNG 并 base64 内联为 data URI；不可用则返回非 0
qr_data_uri() {
  local txt="$1" b64
  command -v qrencode >/dev/null 2>&1 || return 1
  b64="$(printf '%s' "$txt" | qrencode -t PNG -r 4 -o - 2>/dev/null | base64 | tr -d '\n')" || return 1
  [ -n "$b64" ] || return 1
  printf '%s' "$b64"
}

build_share_links() {
  local ip="$1"
  LINK_REALITY="vless://${XRAY_UUID}@${ip}:${PORT_REALITY}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SERVERNAME}&fp=${REALITY_FINGERPRINT}&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#reality"
  LINK_XHTTP="vless://${XRAY_UUID}@${ip}:${PORT_XHTTP}?encryption=none&security=reality&sni=${REALITY_SERVERNAME}&fp=${REALITY_FINGERPRINT}&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=xhttp&path=${XHTTP_PATH}#xhttp"
  LINK_TROJAN="trojan://${TROJAN_PASSWORD}@${ip}:${PORT_TROJAN}?security=reality&sni=${REALITY_SERVERNAME}&fp=${REALITY_FINGERPRINT}&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#trojan"
  LINK_HY2="hysteria2://${HY2_PASSWORD}@${ip}:${PORT_HY2}/?sni=${REALITY_SERVERNAME}&insecure=1#hysteria2"
  LINK_TUIC="tuic://${TUIC_UUID}:${TUIC_PASSWORD}@${ip}:${PORT_TUIC}?sni=${REALITY_SERVERNAME}&congestion_control=${TUIC_CONGESTION}&insecure=1#tuic"
  LINK_JUICITY="juicity://${JUICITY_UUID}:${JUICITY_PASSWORD}@${ip}:${PORT_JUICITY}?congestion_control=${JUICITY_CONGESTION}&sni=${REALITY_SERVERNAME}&allowInsecure=1#juicity"
  MITA_TEXT="mieru 客户端手动填写：服务器 ${ip}，端口 ${PORT_MITA_TCP}(TCP)/${PORT_MITA_UDP}(UDP)，用户名 ${MITA_USER}，密码 ${MITA_PASSWORD}（Mieru 无标准分享 URI）"
}

share_card() {
  local num="$1" name="$2" core="$3" port="$4" link="$5"
  local esc qr qr_b64
  esc="$(html_escape "$link")"
  qr=""
  if qr_b64="$(qr_data_uri "$link")"; then
    qr="<img class=\"qr\" alt=\"QR\" src=\"data:image/png;base64,${qr_b64}\">"
  fi
  cat <<CARD
    <div class="card">
      <div class="cnum">$num</div>
      <div class="cmeta">
        <div class="cname">$name</div>
        <div class="csub">$core · $port</div>
      </div>
      <div class="clink"><code>$esc</code></div>
      <div class="cqr">$qr</div>
    </div>
CARD
}

mita_card() {
  local num="$1" esc
  esc="$(html_escape "$MITA_TEXT")"
  cat <<CARD
    <div class="card">
      <div class="cnum">$num</div>
      <div class="cmeta">
        <div class="cname">Mieru (mita)</div>
        <div class="csub">mita · TCP ${PORT_MITA_TCP} / UDP ${PORT_MITA_UDP}</div>
      </div>
      <div class="clink"><code>$esc</code></div>
      <div class="cqr"></div>
    </div>
CARD
}

generate_share_page() {
  local out="$1" ip="$2" dir
  build_share_links "$ip"
  dir="$(dirname "$out")"
  mkdir -p "$dir"
  {
    cat <<'HEAD'
<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>singbox-deploy 节点分享</title>
<style>
:root{--bg:#0b0f14;--panel:#141b22;--line:#27313b;--fg:#e6edf3;--mut:#8b949e;--acc:#58a6ff;--cy:#39c5cf}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.6 -apple-system,"PingFang SC",Segoe UI,Arial,sans-serif}
.wrap{max-width:980px;margin:0 auto;padding:24px 20px 60px}
h1{font-size:20px;margin:0 0 4px}
.sub{color:var(--mut);font-size:12.5px;margin:0 0 18px}
.grid{display:grid;grid-template-columns:repeat(2,1fr);gap:12px}
.card{background:var(--panel);border:1px solid var(--line);border-radius:12px;padding:13px 15px;display:grid;grid-template-columns:34px 1fr;gap:10px}
.cnum{font-weight:800;color:var(--acc);font-size:16px}
.cname{font-weight:800;font-size:14px}
.csub{color:var(--cy);font-size:11.5px;font-family:ui-monospace,monospace;margin-top:2px}
.clink{grid-column:1 / -1;margin-top:6px}
.clink code{display:block;word-break:break-all;background:#0f151b;border:1px solid var(--line);border-radius:8px;padding:8px 10px;color:#9bd1ff;font-size:12px}
.cqr{grid-column:1 / -1;margin-top:6px}
.cqr img{width:150px;height:150px;background:#fff;border-radius:8px;padding:6px}
.foot{color:var(--mut);font-size:11.5px;margin-top:18px}
@media(max-width:720px){.grid{grid-template-columns:1fr}}
</style>
</head><body><div class="wrap">
<h1>singbox-deploy 节点分享</h1>
<p class="sub">7 协议 · 4 内核 · 本页含凭据，请妥善保管</p>
<div class="grid">
HEAD
    share_card "①" "VLESS-REALITY (Vision)" "Xray" "TCP ${PORT_REALITY}" "$LINK_REALITY"
    share_card "②" "VLESS-XHTTP (REALITY)" "Xray" "TCP ${PORT_XHTTP}" "$LINK_XHTTP"
    share_card "③" "Trojan (REALITY)" "Xray" "TCP ${PORT_TROJAN}" "$LINK_TROJAN"
    share_card "④" "Hysteria2" "sing-box" "UDP ${PORT_HY2}" "$LINK_HY2"
    share_card "⑤" "TUIC v5" "sing-box" "UDP ${PORT_TUIC}" "$LINK_TUIC"
    share_card "⑥" "Juicity" "juicity-server" "UDP ${PORT_JUICITY}" "$LINK_JUICITY"
    mita_card "⑦"
    subscription_card_html "$ip"
    cat <<'TAIL'
</div>
<p class="foot">②③ 需 Xray 客户端按参数手动导入；Mieru 无标准 URI，需手动填写；二维码由 qrencode 生成（可选）。</p>
</div></body></html>
TAIL
  } > "$out"
  chmod 600 "$out" 2>/dev/null || true
  info "分享页已生成: $out"
}

print_share_links() {
  local ip="$1"
  info "节点分享链接（服务器: ${ip}）："
  printf '%s\n' "$LINK_REALITY"
  printf '%s\n' "$LINK_XHTTP"
  printf '%s\n' "$LINK_TROJAN"
  printf '%s\n' "$LINK_HY2"
  printf '%s\n' "$LINK_TUIC"
  printf '%s\n' "$LINK_JUICITY"
  printf '%s\n' "$MITA_TEXT"
}

# ============================================================================
# gen-config：仅渲染配置 + 分享页，不安装、不启动（AC12 / AC16）
# ============================================================================
cmd_gen_config() {
  command -v jq >/dev/null 2>&1 || die "gen-config 需要 jq，请先安装 jq"
  prepare_render_credentials
  resolve_ports
  mkdir -p "$BUILD_DIR/xray" "$BUILD_DIR/singbox" "$BUILD_DIR/juicity" "$BUILD_DIR/mita"

  render_xray     > "$BUILD_DIR/xray/config.json"
  render_singbox  > "$BUILD_DIR/singbox/config.json"
  render_juicity  > "$BUILD_DIR/juicity/config.json"
  render_mita     > "$BUILD_DIR/mita/config.json"

  local d
  for d in xray singbox juicity mita; do
    jq empty "$BUILD_DIR/$d/config.json" || die "生成的 $d 配置不是合法 JSON"
  done

  generate_share_page "$BUILD_DIR/share/index.html" "YOUR_SERVER_IP"

  info "已生成配置（render-only：未安装任何二进制、未启动任何服务）"
  printf '  %s\n' "$BUILD_DIR/xray/config.json"
  printf '  %s\n' "$BUILD_DIR/singbox/config.json"
  printf '  %s\n' "$BUILD_DIR/juicity/config.json"
  printf '  %s\n' "$BUILD_DIR/mita/config.json"
  printf '  %s\n' "$BUILD_DIR/share/index.html"
  info "REALITY 私钥 / 自签证书为占位；install 阶段由 xray / openssl 生成。"
}

# ============================================================================
# 安装相关辅助
# ============================================================================
require_root()  { [ "$(id -u)" = "0" ] || die "该命令需要 root 权限，请用 sudo 运行"; }
require_linux() { [ "$(uname -s)" = "Linux" ] || die "该命令仅在 Linux 上运行；本机渲染请用: bash $0 gen-config"; }

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)  printf 'amd64\n' ;;
    aarch64|arm64) printf 'arm64\n' ;;
    *) die "不支持的系统架构: $(uname -m)（仅支持 amd64 / arm64）" ;;
  esac
}

fetch_url() {
  local url="$1" out="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 15 -o "$out" "$url" || return 1
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$out" "$url" || return 1
  else
    die "下载需要 curl 或 wget"
  fi
}

gh_latest_tag() {
  local repo="$1" tag
  tag="$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null \
    | jq -r '.tag_name // empty' 2>/dev/null || true)"
  printf '%s\n' "$tag"
}

# ---- 4 内核二进制下载（amd64 / arm64 自动；AC14 锚点：Xray-linux / sing-box / juicity-linux / mita_）----
download_xray() {
  local arch asset tmp
  arch="$(detect_arch)"
  case "$arch" in
    amd64) asset="Xray-linux-64.zip" ;;
    arm64) asset="Xray-linux-arm64-v8a.zip" ;;
  esac
  tmp="$(mktemp -d)"
  info "下载 Xray 二进制: $asset"
  fetch_url "https://github.com/XTLS/Xray-core/releases/latest/download/$asset" "$tmp/xray.zip" \
    || die "下载 Xray 失败"
  unzip -q "$tmp/xray.zip" -d "$tmp/x" || die "解压 Xray 失败"
  install -m 0755 "$tmp/x/xray" "$BIN_DIR/xray" || die "安装 xray 二进制失败"
  rm -rf "$tmp"
}

download_singbox() {
  local arch suf tag ver asset tmp bin
  arch="$(detect_arch)"
  tag="$(gh_latest_tag SagerNet/sing-box)"
  [ -n "$tag" ] || die "获取 sing-box 最新版本失败（请检查网络 / jq）"
  ver="${tag#v}"
  case "$arch" in amd64) suf="amd64" ;; arm64) suf="arm64" ;; esac
  asset="sing-box-${ver}-linux-${suf}.tar.gz"
  tmp="$(mktemp -d)"
  info "下载 sing-box 二进制: $asset"
  fetch_url "https://github.com/SagerNet/sing-box/releases/download/${tag}/${asset}" "$tmp/sb.tar.gz" \
    || die "下载 sing-box 失败"
  tar -xzf "$tmp/sb.tar.gz" -C "$tmp" || die "解压 sing-box 失败"
  bin="$(find "$tmp" -type f -name 'sing-box' | head -n1)"
  [ -n "$bin" ] || die "sing-box 压缩包内未找到 sing-box"
  install -m 0755 "$bin" "$BIN_DIR/sing-box" || die "安装 sing-box 二进制失败"
  rm -rf "$tmp"
}

download_juicity() {
  local arch asset tmp bin
  arch="$(detect_arch)"
  case "$arch" in
    amd64) asset="juicity-linux-x86_64.zip" ;;
    arm64) asset="juicity-linux-arm64.zip" ;;
  esac
  tmp="$(mktemp -d)"
  info "下载 juicity 二进制: $asset"
  fetch_url "https://github.com/juicity/juicity/releases/latest/download/$asset" "$tmp/juicity.zip" \
    || die "下载 juicity 失败"
  unzip -q "$tmp/juicity.zip" -d "$tmp/j" || die "解压 juicity 失败"
  bin="$(find "$tmp/j" -type f -name 'juicity-server' | head -n1)"
  [ -n "$bin" ] || die "juicity 压缩包内未找到 juicity-server"
  install -m 0755 "$bin" "$BIN_DIR/juicity-server" || die "安装 juicity-server 失败"
  rm -rf "$tmp"
}

download_mita() {
  local arch suf tag ver asset tmp bin
  arch="$(detect_arch)"
  tag="$(gh_latest_tag enfein/mieru)"
  [ -n "$tag" ] || die "获取 mita 最新版本失败（请检查网络 / jq）"
  ver="${tag#v}"
  case "$arch" in amd64) suf="amd64" ;; arm64) suf="arm64" ;; esac
  asset="mita_${ver}_linux_${suf}.tar.gz"
  tmp="$(mktemp -d)"
  info "下载 mita 二进制: $asset"
  fetch_url "https://github.com/enfein/mieru/releases/download/${tag}/${asset}" "$tmp/mita.tar.gz" \
    || die "下载 mita 失败"
  tar -xzf "$tmp/mita.tar.gz" -C "$tmp" || die "解压 mita 失败"
  bin="$(find "$tmp" -type f -name 'mita' | head -n1)"
  [ -n "$bin" ] || die "mita 压缩包内未找到 mita"
  install -m 0755 "$bin" "$BIN_DIR/mita" || die "安装 mita 失败"
  rm -rf "$tmp"
}

ensure_binaries() {
  mkdir -p "$BIN_DIR"
  if [ ! -x "$BIN_DIR/xray" ];          then download_xray;    fi
  if [ ! -x "$BIN_DIR/sing-box" ];      then download_singbox; fi
  if [ ! -x "$BIN_DIR/juicity-server" ]; then download_juicity; fi
  if [ ! -x "$BIN_DIR/mita" ];          then download_mita;    fi
}

find_binary() {
  local name="$1" p
  if [ -x "$BIN_DIR/$name" ]; then printf '%s\n' "$BIN_DIR/$name"; return 0; fi
  p="$(command -v "$name" 2>/dev/null || true)"
  if [ -n "$p" ]; then printf '%s\n' "$p"; return 0; fi
  return 1
}

generate_self_signed_cert() {
  local certdir="$INSTALL_DIR/certs"
  mkdir -p "$certdir"
  if [ ! -s "$CERT_PATH" ] || [ ! -s "$KEY_PATH" ]; then
    openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -keyout "$KEY_PATH" -out "$CERT_PATH" -days 3650 \
      -subj "/CN=singbox-deploy" >/dev/null 2>&1 \
      || die "生成自签证书失败"
    chmod 600 "$KEY_PATH"
  fi
}

# xray x25519 输出里取 Private / Public key
derive_reality_keys() {
  local bin="$1" out priv pub
  out="$("$bin" x25519 2>/dev/null || true)"
  priv="$(printf '%s\n' "$out" | awk -F': ' 'tolower($1) ~ /private/ {print $2; exit}')"
  pub="$(printf '%s\n' "$out" | awk -F': ' 'tolower($1) ~ /public/ {print $2; exit}')"
  if [ -n "$priv" ]; then REALITY_PRIVATE_KEY="$priv"; else warn "REALITY 私钥解析失败，保留占位"; fi
  if [ -n "$pub" ];  then REALITY_PUBLIC_KEY="$pub";   else warn "REALITY 公钥解析失败，保留占位"; fi
}

write_credentials_file() {
  local f="$INSTALL_DIR/credentials.env"
  mkdir -p "$INSTALL_DIR"
  (
    umask 077
    {
      printf "XRAY_UUID='%s'\n"          "$XRAY_UUID"
      printf "HY2_PASSWORD='%s'\n"       "$HY2_PASSWORD"
      printf "TUIC_UUID='%s'\n"          "$TUIC_UUID"
      printf "TUIC_PASSWORD='%s'\n"      "$TUIC_PASSWORD"
      printf "JUICITY_UUID='%s'\n"       "$JUICITY_UUID"
      printf "JUICITY_PASSWORD='%s'\n"   "$JUICITY_PASSWORD"
      printf "MITA_USER='%s'\n"          "$MITA_USER"
      printf "MITA_PASSWORD='%s'\n"      "$MITA_PASSWORD"
      printf "REALITY_PRIVATE_KEY='%s'\n" "$REALITY_PRIVATE_KEY"
      printf "REALITY_PUBLIC_KEY='%s'\n"  "$REALITY_PUBLIC_KEY"
      printf "REALITY_SHORT_ID='%s'\n"    "$REALITY_SHORT_ID"
      printf "TROJAN_PASSWORD='%s'\n"     "$TROJAN_PASSWORD"
    } > "$f"
  )
  chmod 600 "$f"
}

write_configs_to() {
  local dir="$1"
  mkdir -p "$dir/xray" "$dir/singbox" "$dir/juicity" "$dir/mita"
  render_xray     > "$dir/xray/config.json"
  render_singbox  > "$dir/singbox/config.json"
  render_juicity  > "$dir/juicity/config.json"
  render_mita     > "$dir/mita/server_config.json"
  chmod 600 "$dir/xray/config.json" "$dir/singbox/config.json" \
            "$dir/juicity/config.json" "$dir/mita/server_config.json" 2>/dev/null || true
}

# 4 个 systemd unit（xray / singbox / juicity / mita；AC15）
install_systemd_units() {
  local xray_bin="$1" singbox_bin="$2" juicity_bin="$3" mita_bin="$4"
  cat > /etc/systemd/system/xray.service <<UNIT
[Unit]
Description=Xray Service (singbox-deploy)
After=network.target nss-lookup.target

[Service]
Type=simple
ExecStart=$xray_bin run -c $INSTALL_DIR/xray/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNIT
  cat > /etc/systemd/system/singbox.service <<UNIT
[Unit]
Description=sing-box Service (singbox-deploy)
After=network.target nss-lookup.target

[Service]
Type=simple
ExecStart=$singbox_bin run -c $INSTALL_DIR/singbox/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNIT
  cat > /etc/systemd/system/juicity.service <<UNIT
[Unit]
Description=juicity-server Service (singbox-deploy)
After=network.target nss-lookup.target

[Service]
Type=simple
ExecStart=$juicity_bin run -c $INSTALL_DIR/juicity/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNIT
  cat > /etc/systemd/system/mita.service <<UNIT
[Unit]
Description=mita Service (singbox-deploy / mieru)
After=network.target nss-lookup.target

[Service]
Type=simple
RuntimeDirectory=mita
RuntimeDirectoryMode=0755
ExecStart=$mita_bin run
ExecStartPost=/bin/sh -c 'sleep 2; $mita_bin replace config /etc/mita/server_config.json && $mita_bin start'
Restart=on-failure
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
UNIT
}

configure_firewall() {
  if command -v ufw >/dev/null 2>&1; then
    info "配置 ufw 防火墙规则"
    ufw allow "$PORT_REALITY/tcp"  >/dev/null 2>&1 || true
    ufw allow "$PORT_XHTTP/tcp"    >/dev/null 2>&1 || true
    ufw allow "$PORT_TROJAN/tcp"   >/dev/null 2>&1 || true
    ufw allow "$PORT_MITA_TCP/tcp" >/dev/null 2>&1 || true
    ufw allow "$PORT_HY2/udp"      >/dev/null 2>&1 || true
    ufw allow "$PORT_TUIC/udp"     >/dev/null 2>&1 || true
    ufw allow "$PORT_JUICITY/udp"  >/dev/null 2>&1 || true
    ufw allow "$PORT_MITA_UDP/udp" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1; then
    info "配置 firewalld 规则"
    firewall-cmd --permanent --add-port="$PORT_REALITY/tcp"  >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_XHTTP/tcp"    >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_TROJAN/tcp"   >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_MITA_TCP/tcp" >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_HY2/udp"      >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_TUIC/udp"     >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_JUICITY/udp"  >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port="$PORT_MITA_UDP/udp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  else
    warn "未检测到 ufw / firewalld，跳过防火墙配置；请自行放行 TCP ${PORT_REALITY}/${PORT_XHTTP}/${PORT_TROJAN}/${PORT_MITA_TCP} 与 UDP ${PORT_HY2}/${PORT_TUIC}/${PORT_JUICITY}/${PORT_MITA_UDP}"
  fi
}

get_server_ip() {
  local ip
  ip="$(curl -s4 --max-time 3 https://api.ipify.org 2>/dev/null || true)"
  [ -n "$ip" ] || ip="YOUR_SERVER_IP"
  printf '%s\n' "$ip"
}

# ============================================================================
# 订阅服务：Let's Encrypt 公网信任 IP 证书 + HTTPS 订阅（v2rayN/浏览器直接信任）
#   - 仅 install 且有公网 IP 时启用；gen-config 不触发（不受订阅逻辑影响）
#   - 证书 SAN=公网IP，shortlived（~6 天），http-01(80) 签发，cron 每日续期
#   - 订阅内容 = 6 条节点链接过滤后的 base64；token 运行时随机生成（不硬编码）
# ============================================================================

# 确保 certbot：优先 venv 最新版（apt 旧版可能不支持 IP 证书）
install_certbot() {
  [ -x /opt/certbot/bin/certbot ] && return 0
  command -v apt-get >/dev/null 2>&1 || return 1
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y python3-venv python3-pip >/dev/null 2>&1 || return 1
  python3 -m venv /opt/certbot >/dev/null 2>&1 || return 1
  /opt/certbot/bin/pip install -U certbot >/dev/null 2>&1 || return 1
  [ -x /opt/certbot/bin/certbot ]
}

# 申请 IP 证书（必须 --ip-address + --preferred-profile shortlived，不能用 -d）
issue_ip_cert() {
  local ip="$1"
  /opt/certbot/bin/certbot certonly --standalone --non-interactive --agree-tos \
    --register-unsafely-without-email \
    --ip-address "$ip" --preferred-profile shortlived
}

# 选择订阅端口：默认 SUB_PORT；留空/random 或已被占用 → 8000-30000 随机空闲端口
resolve_sub_port() {
  local cand="${SUB_PORT:-}" used try
  case "$cand" in
    ''|random|auto|*[!0-9]*) cand="" ;;
  esac
  used=""
  if command -v ss >/dev/null 2>&1; then
    used=" $({ ss -tulnH 2>/dev/null || true; } | awk '{print $5}' | sed 's/.*://' | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ') "
  fi
  if [ -n "$cand" ] && [[ "$used" != *" $cand "* ]]; then
    printf '%s\n' "$cand"; return 0
  fi
  try=0
  while [ "$try" -lt 100 ]; do
    cand=$(( RANDOM % 22001 + 8000 ))
    if [[ "$used" != *" $cand "* ]]; then printf '%s\n' "$cand"; return 0; fi
    try=$(( try + 1 ))
  done
  printf '%s\n' 2096
}

# 放行单个 TCP 端口（ufw / firewalld）
open_tcp_port() {
  local p="$1"
  [ -n "$p" ] || return 0
  if command -v ufw >/dev/null 2>&1; then
    ufw allow "${p}/tcp" >/dev/null 2>&1 || true
  elif command -v firewall-cmd >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="${p}/tcp" >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
  fi
}

# 渲染 subsrv.py（HTTPS:SUB_PORT 主 + HTTP:SUB_HTTP_PORT 兜底，均需带 token）
render_subsrv_py() {
  local https_port="$1" http_port="$2" cert="$3" key="$4"
  cat > "$INSTALL_DIR/subsrv.py" <<PYEOF
import http.server, ssl, threading
TOKEN=open('${INSTALL_DIR}/sub_token').read().strip()
BODY=open('${INSTALL_DIR}/sub.txt','rb').read()
CERT='${cert}'
KEY='${key}'
HTTPS_PORT=${https_port}
HTTP_PORT=${http_port}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.lstrip('/').split('?')[0]==TOKEN:
            self.send_response(200); self.send_header('Content-Type','text/plain; charset=utf-8')
            self.send_header('Content-Length',str(len(BODY))); self.end_headers(); self.wfile.write(BODY)
        else:
            self.send_response(404); self.send_header('Content-Length','0'); self.end_headers()
    def log_message(self,*a): pass
def serve_http():
    hs=http.server.ThreadingHTTPServer(('0.0.0.0',HTTP_PORT),H)
    hs.serve_forever()
s=http.server.ThreadingHTTPServer(('0.0.0.0',HTTPS_PORT),H)
ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(CERT,KEY)
s.socket=ctx.wrap_socket(s.socket,server_side=True)
threading.Thread(target=serve_http,daemon=True).start()
s.serve_forever()
PYEOF
  chmod 600 "$INSTALL_DIR/subsrv.py" 2>/dev/null || true
}

# 写 subsrv.service
write_subsrv_service() {
  cat > /etc/systemd/system/subsrv.service <<UNIT
[Unit]
Description=singbox-deploy HTTPS subscription service
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 ${INSTALL_DIR}/subsrv.py
Restart=on-failure
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
}

# 续期：每日 certbot renew，成功后重启 subsrv
install_renew_cron() {
  cat > /etc/cron.d/singbox-deploy-certbot-renew <<CRON
# singbox-deploy：每日续期 Let's Encrypt IP 证书（shortlived），成功后重启订阅服务
17 3 * * * root /opt/certbot/bin/certbot renew --quiet --deploy-hook "systemctl restart subsrv"
CRON
  chmod 644 /etc/cron.d/singbox-deploy-certbot-renew 2>/dev/null || true
}

# 打印订阅链接（sub 就绪时）
print_subscription_links() {
  local ip="$1" tok port http_port
  [ -s "$INSTALL_DIR/sub_token" ] || return 0
  tok="$(cat "$INSTALL_DIR/sub_token" 2>/dev/null || true)"
  [ -n "$tok" ] || return 0
  port="${SUB_PORT:-2096}"; http_port="20880"
  if [ -f "$INSTALL_DIR/sub.env" ]; then
    # shellcheck disable=SC1090
    . "$INSTALL_DIR/sub.env"
    port="${SUB_PORT:-$port}"; http_port="${SUB_HTTP_PORT:-$http_port}"
  fi
  info "订阅链接（公共信任 HTTPS）："
  printf '  订阅(HTTPS): https://%s:%s/%s\n' "$ip" "$port" "$tok"
  printf '  订阅(HTTP兜底): http://%s:%s/%s\n' "$ip" "$http_port" "$tok"
}

# 分享页订阅卡片（sub 就绪时）
subscription_card_html() {
  local ip="$1" tok port http_port https_url http_url
  [ -s "$INSTALL_DIR/sub_token" ] || return 0
  tok="$(cat "$INSTALL_DIR/sub_token" 2>/dev/null || true)"
  [ -n "$tok" ] || return 0
  port="${SUB_PORT:-2096}"; http_port="20880"
  if [ -f "$INSTALL_DIR/sub.env" ]; then
    # shellcheck disable=SC1090
    . "$INSTALL_DIR/sub.env"
    port="${SUB_PORT:-$port}"; http_port="${SUB_HTTP_PORT:-$http_port}"
  fi
  https_url="https://${ip}:${port}/${tok}"
  http_url="http://${ip}:${http_port}/${tok}"
  cat <<CARD
    <div class="card">
      <div class="cnum">SUB</div>
      <div class="cmeta">
        <div class="cname">HTTPS 订阅</div>
        <div class="csub">公共信任 IP 证书 · 自动续期</div>
      </div>
      <div class="clink"><code>$(html_escape "$https_url")</code></div>
      <div class="clink"><code>$(html_escape "$http_url")</code></div>
      <div class="cqr"></div>
    </div>
CARD
}

# 主流程：申请证书 + 生成订阅 + 启动 subsrv（任一步失败都不中断 install）
setup_subscription() {
  local ip="$1" le_live sub_port http_port token
  if [ -z "$ip" ] || [ "$ip" = "YOUR_SERVER_IP" ]; then
    warn "未获取到公网 IP，跳过 HTTPS 订阅服务"
    return 0
  fi
  if ! install_certbot; then
    warn "certbot 安装失败，跳过 HTTPS 订阅服务（节点部署不受影响）"
    return 0
  fi
  le_live="/etc/letsencrypt/live/$ip"
  # http-01 走 80 端口，需可达
  open_tcp_port 80
  if [ ! -s "$le_live/fullchain.pem" ] || ! openssl x509 -checkend 259200 -noout -in "$le_live/fullchain.pem" >/dev/null 2>&1; then
    info "为公网 IP $ip 申请 Let's Encrypt IP 证书（shortlived，http-01:80）"
    if ! issue_ip_cert "$ip"; then
      warn "Let's Encrypt 证书签发失败（请确认 80 端口空闲可达），跳过 HTTPS 订阅服务"
      return 0
    fi
  else
    info "复用现有 Let's Encrypt 证书：$le_live/fullchain.pem"
  fi

  sub_port="$(resolve_sub_port)"
  http_port="${SUB_HTTP_PORT:-20880}"

  mkdir -p "$INSTALL_DIR"
  if [ ! -s "$INSTALL_DIR/sub_token" ]; then
    ( umask 077; openssl rand -hex 24 > "$INSTALL_DIR/sub_token" )
  fi
  chmod 600 "$INSTALL_DIR/sub_token" 2>/dev/null || true
  token="$(cat "$INSTALL_DIR/sub_token")"

  # 订阅内容：6 条节点链接过滤出 URI 行后 base64（无换行）
  build_share_links "$ip"
  printf '%s\n' "$LINK_REALITY" "$LINK_XHTTP" "$LINK_TROJAN" "$LINK_HY2" "$LINK_TUIC" "$LINK_JUICITY" \
    | grep -E '^(vless|trojan|hysteria2|tuic|juicity)://' | base64 -w0 > "$INSTALL_DIR/sub.txt" || true
  chmod 600 "$INSTALL_DIR/sub.txt" 2>/dev/null || true

  render_subsrv_py "$sub_port" "$http_port" "$le_live/fullchain.pem" "$le_live/privkey.pem"
  write_subsrv_service
  ( umask 077; {
      printf 'SUB_PORT=%s\n' "$sub_port"
      printf 'SUB_HTTP_PORT=%s\n' "$http_port"
    } > "$INSTALL_DIR/sub.env" )

  open_tcp_port "$sub_port"
  open_tcp_port "$http_port"

  if command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable subsrv >/dev/null 2>&1 || true
    systemctl restart subsrv >/dev/null 2>&1 || warn "subsrv 启动异常，请查看 journalctl -u subsrv"
  fi

  install_renew_cron

  info "HTTPS 订阅服务已启用："
  printf '  订阅(HTTPS): https://%s:%s/%s\n' "$ip" "$sub_port" "$token"
  printf '  订阅(HTTP兜底): http://%s:%s/%s\n' "$ip" "$http_port" "$token"
  return 0
}

# ============================================================================
# install / status / share / uninstall / update
# ============================================================================
cmd_install() {
  require_root
  require_linux
  command -v jq >/dev/null 2>&1 || die "install 需要 jq"
  command -v openssl >/dev/null 2>&1 || die "install 需要 openssl"

  local xray_bin singbox_bin juicity_bin mita_bin ip
  ensure_binaries
  xray_bin="$(find_binary xray)"             || die "未找到 xray 二进制"
  singbox_bin="$(find_binary sing-box)"      || die "未找到 sing-box 二进制"
  juicity_bin="$(find_binary juicity-server)" || die "未找到 juicity-server 二进制"
  mita_bin="$(find_binary mita)"             || die "未找到 mita 二进制"

  prepare_render_credentials
  resolve_ports
  generate_self_signed_cert
  derive_reality_keys "$xray_bin"
  write_credentials_file
  write_configs_to "$INSTALL_DIR"
  install_systemd_units "$xray_bin" "$singbox_bin" "$juicity_bin" "$mita_bin"

  # mita：需系统用户 + /etc/mita 默认配置目录（mita run 读此目录；ExecStartPost 载入配置并 start）
  id mita >/dev/null 2>&1 || useradd --system --no-create-home --home-dir /var/lib/mita --shell /usr/sbin/nologin mita 2>/dev/null || true
  install -d -m 0755 /etc/mita
  cp "$INSTALL_DIR/mita/server_config.json" /etc/mita/server_config.json
  chmod 644 /etc/mita/server_config.json

  systemctl daemon-reload
  local svc
  for svc in xray singbox juicity mita; do
    systemctl enable "$svc" >/dev/null 2>&1 || true
    systemctl restart "$svc" >/dev/null 2>&1 \
      || warn "$svc 启动异常，请查看 journalctl -u $svc"
  done

  configure_firewall

  ip="$(get_server_ip)"
  build_share_links "$ip"

  # 订阅服务（HTTPS，公共信任 IP 证书）：仅在 SUB_ENABLE=1 且有公网 IP 时；
  # 放入子 shell 执行，任何失败都不会中断 install（顶层 set -e 不波及）
  if [ "${SUB_ENABLE:-1}" = "1" ]; then
    ( setup_subscription "$ip" ) || warn "订阅服务设置未完成（不影响节点部署，可稍后重试）"
  else
    info "SUB_ENABLE != 1，跳过 HTTPS 订阅服务"
  fi

  generate_share_page "$INSTALL_DIR/share/index.html" "$ip"
  print_share_links "$ip"
  print_subscription_links "$ip"

  info "安装完成。'$0 status' 查看状态，'$0 share' 重新生成节点页。"
}

cmd_status() {
  local svc
  # 载入安装时持久化的端口（重装复用 / status 展示需真实端口）
  if [ -f "$INSTALL_DIR/ports.env" ]; then
    # shellcheck disable=SC1090
    . "$INSTALL_DIR/ports.env"
  fi
  if command -v systemctl >/dev/null 2>&1; then
    for svc in xray singbox juicity mita; do
      systemctl status "$svc" --no-pager -l 2>/dev/null || true
    done
  else
    warn "未找到 systemctl（非 Linux/systemd 环境）"
  fi
  info "端口规划（4 内核 / 7 协议）："
  printf '  ① VLESS-REALITY    Xray          TCP %s\n' "$PORT_REALITY"
  printf '  ② VLESS-XHTTP      Xray          TCP %s\n' "$PORT_XHTTP"
  printf '  ③ Trojan-REALITY   Xray          TCP %s\n' "$PORT_TROJAN"
  printf '  ④ Hysteria2        sing-box      UDP %s\n' "$PORT_HY2"
  printf '  ⑤ TUIC v5          sing-box      UDP %s\n' "$PORT_TUIC"
  printf '  ⑥ Juicity          juicity-server UDP %s\n' "$PORT_JUICITY"
  printf '  ⑦ Mieru (mita)     mita          TCP %s / UDP %s\n' "$PORT_MITA_TCP" "$PORT_MITA_UDP"

  # HTTPS 订阅服务状态（就绪时展示）
  if [ -s "$INSTALL_DIR/sub_token" ]; then
    if command -v systemctl >/dev/null 2>&1; then
      systemctl status subsrv --no-pager -l 2>/dev/null || true
    fi
    print_subscription_links "$(get_server_ip)"
  fi
}

cmd_share() {
  local f="$INSTALL_DIR/credentials.env" ip
  [ -f "$f" ] || die "未找到 ${f}，请先运行 install"
  # shellcheck disable=SC1090
  . "$f"
  # 载入安装时持久化的端口，保证分享链接端口与监听一致
  if [ -f "$INSTALL_DIR/ports.env" ]; then
    # shellcheck disable=SC1090
    . "$INSTALL_DIR/ports.env"
  fi
  ip="$(get_server_ip)"
  build_share_links "$ip"
  print_share_links "$ip"
  print_subscription_links "$ip"
  generate_share_page "$INSTALL_DIR/share/index.html" "$ip"
  info "提示：②③ 需 Xray 客户端按参数手动导入；⑦ Mieru 需客户端手动填写。二维码依赖 qrencode（可选）。"
}

cmd_uninstall() {
  require_root
  local svc
  # 清理 4 个服务（xray / singbox / juicity / mita；AC17）
  for svc in xray singbox juicity mita; do
    if command -v systemctl >/dev/null 2>&1; then
      systemctl stop "$svc"    >/dev/null 2>&1 || true
      systemctl disable "$svc" >/dev/null 2>&1 || true
    fi
    rm -f "/etc/systemd/system/$svc.service"
  done

  # 清理 HTTPS 订阅服务（subsrv）：停/禁用/删 unit，删续期 cron 与订阅文件
  # 注意：保留 /etc/letsencrypt（IP 证书可留，按需手动删除）
  if command -v systemctl >/dev/null 2>&1; then
    systemctl stop subsrv    >/dev/null 2>&1 || true
    systemctl disable subsrv >/dev/null 2>&1 || true
  fi
  rm -f /etc/systemd/system/subsrv.service
  rm -f /etc/cron.d/singbox-deploy-certbot-renew
  rm -f "$INSTALL_DIR/sub_token" "$INSTALL_DIR/sub.txt" "$INSTALL_DIR/subsrv.py" "$INSTALL_DIR/sub.env"

  if command -v systemctl >/dev/null 2>&1; then systemctl daemon-reload || true; fi
  rm -rf "$INSTALL_DIR"
  info "已停止并清理服务与配置（${INSTALL_DIR}）。二进制目录 $BIN_DIR 与证书 /etc/letsencrypt 请按需手动删除。"
}

cmd_update() {
  require_root
  require_linux
  command -v jq >/dev/null 2>&1 || die "update 需要 jq（用于解析 GitHub latest tag）"
  mkdir -p "$BIN_DIR"
  info "update：下载各内核最新版并重启服务。"
  download_xray
  download_singbox
  download_juicity
  download_mita
  if command -v systemctl >/dev/null 2>&1; then
    local svc
    for svc in xray singbox juicity mita; do
      systemctl restart "$svc" >/dev/null 2>&1 || warn "$svc 重启失败，请检查 journalctl -u $svc"
    done
  fi
  info "内核二进制已更新并已尝试重启服务（配置未变，凭据保持不变）。"
}

# ============================================================================
# 帮助 & 分发
# ============================================================================
usage() {
  cat <<EOF
singbox-deploy（M2+M3 · 7 协议完整可部署版）— 用法: $(basename "$0") <command>

协议（4 内核 / 7 协议）：
  ① VLESS + REALITY (Vision)      Xray           TCP  $PORT_REALITY
  ② VLESS + XHTTP (REALITY)       Xray           TCP  $PORT_XHTTP
  ③ Trojan + REALITY              Xray           TCP  $PORT_TROJAN
  ④ Hysteria2                     sing-box       UDP  $PORT_HY2
  ⑤ TUIC v5                       sing-box       UDP  $PORT_TUIC
  ⑥ Juicity                       juicity-server UDP  $PORT_JUICITY
  ⑦ Mieru (mita)                  mita           TCP  $PORT_MITA_TCP / UDP $PORT_MITA_UDP

子命令：
  install      安装并启动服务（需 root / Linux；自动下载 4 内核二进制、生成凭据/证书、写 4 份配置、起 4 个 systemd 服务、开防火墙、生成分享页）
  status       查看 4 个服务状态与 7 协议监听端口
  share        生成 / 打印各协议分享链接与本地 HTML 分享页
  uninstall    停止并卸载 4 个服务、清理配置与证书
  update       下载各内核最新版并重启服务
  gen-config   仅生成配置与分享页到 build/（无需 root、无需二进制）
  help         显示本帮助

示例：
  bash $(basename "$0") gen-config    # 本机渲染 build/{xray,singbox,juicity,mita} + build/share/index.html
  sudo bash $(basename "$0") install  # Linux 真机安装（会联网下载内核）

订阅服务：install 检测到公网 IP 时，自动申请 Let's Encrypt IP 证书（SAN=IP、
shortlived、http-01）并以 python3 起 HTTPS 订阅服务；链接会随分享页/status/share 展示。
EOF
}

main() {
  local cmd="${1:-help}"
  if [ $# -gt 0 ]; then shift; fi
  case "$cmd" in
    install)              cmd_install ;;
    status)               cmd_status ;;
    share)                cmd_share ;;
    uninstall)            cmd_uninstall ;;
    update)               cmd_update ;;
    gen-config|gen)       cmd_gen_config ;;
    help|-h|--help)       usage ;;
    *)                    printf '未知命令: %s\n\n' "$cmd" >&2; usage; exit 1 ;;
  esac
}

main "$@"
