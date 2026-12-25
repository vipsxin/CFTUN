#!/usr/bin/env bash
# sing-box + Cloudflare Tunnel 一键安装（Debian/Ubuntu: systemd，Alpine: OpenRC）
# Alpine 需先执行: apk add bash curl
# 用法: install.sh [install|show|uninstall]
set -euo pipefail

DIR=/etc/cf-node
SB=cfnode-sb
CF=cfnode-tunnel

die() { echo "错误: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "请用 root 运行"

# ---------- 系统检测 ----------
[ -r /etc/os-release ] || die "无法识别系统（缺少 /etc/os-release）"
ID=$(. /etc/os-release; echo "${ID:-}")
ID_LIKE=$(. /etc/os-release; echo "${ID_LIKE:-}")
case " $ID $ID_LIKE " in
  *" alpine "*) OS=alpine ;;
  *" debian "*|*" ubuntu "*) OS=debian ;;
  *) die "不支持的系统: ${ID:-未知}（仅支持 Debian/Ubuntu/Alpine）" ;;
esac
if [ $OS = alpine ]; then
  command -v rc-service >/dev/null || die "Alpine 上需要 OpenRC"
else
  command -v systemctl >/dev/null || die "仅支持 systemd 系统"
fi

# ---------- 系统相关操作 ----------
install_deps() {
  if [ $OS = alpine ]; then
    apk add --no-cache curl jq ca-certificates iproute2
    command -v sing-box >/dev/null || apk add --no-cache sing-box ||
      die "sing-box 安装失败，请确认 /etc/apk/repositories 已启用 community 仓库"
  else
    apt-get update
    apt-get install -y curl jq ca-certificates iproute2
    command -v sing-box >/dev/null || curl -fsSL https://sing-box.app/install.sh | sh
  fi
}
is_active() {
  if [ $OS = alpine ]; then rc-service $1 status >/dev/null 2>&1
  else systemctl is-active --quiet $1; fi
}
remove_services() {
  local s
  if [ $OS = alpine ]; then
    for s in $SB $CF; do
      rc-service $s stop 2>/dev/null || true
      rc-update del $s default 2>/dev/null || true
      rm -f /etc/init.d/$s /var/log/$s.log
    done
  else
    systemctl disable --now $SB $CF 2>/dev/null || true
    rm -f /etc/systemd/system/$SB.service /etc/systemd/system/$CF.service
    systemctl daemon-reload
  fi
}
log_hint() {
  if [ $OS = alpine ]; then echo "tail -n 20 /var/log/$1.log"
  else echo "journalctl -u $1 -n 20"; fi
}

case ${1:-install} in
  install) ;;
  show) cat "$DIR/link.txt" 2>/dev/null || die "尚未安装"; exit 0 ;;
  uninstall)
    remove_services
    rm -rf "$DIR"
    echo "已卸载（保留 sing-box 和 cloudflared 程序；Cloudflare 后台的隧道需手动删除）"
    exit 0 ;;
  *) die "未知参数: $1（可用: install show uninstall）" ;;
esac

# ---------- 读取旧配置（重装时直接回车即可沿用） ----------
OLD_TOKEN= OLD_DOMAIN= OLD_PORT= OLD_PROTO=1 OLD_V6=n
[ -f $DIR/tunnel.env ] && OLD_TOKEN=$(sed -n 's/^TUNNEL_TOKEN=//p' $DIR/tunnel.env)
[ -f $DIR/domain ] && OLD_DOMAIN=$(cat $DIR/domain)
if [ -f $DIR/config.json ] && command -v jq >/dev/null; then
  OLD_PORT=$(jq -r '.inbounds[0].listen_port' $DIR/config.json)
  [ "$(jq -r '.inbounds[0].type' $DIR/config.json)" = vmess ] && OLD_PROTO=2
  jq -e '.route' $DIR/config.json >/dev/null && OLD_V6=y
fi

# ---------- 输入 ----------
read -rsp "Cloudflare Tunnel Token（输入不显示${OLD_TOKEN:+，回车沿用}）: " INPUT; echo
INPUT=$(echo "$INPUT" | tr -d '\r' | awk '{print $NF}')   # 允许粘贴整条安装命令
TOKEN=${INPUT:-$OLD_TOKEN}
[[ $TOKEN =~ ^eyJ[A-Za-z0-9+/_=-]+$ ]] || die "Token 格式不对（应以 eyJ 开头）"

read -rp "域名（如 node.example.com）${OLD_DOMAIN:+ [$OLD_DOMAIN]}: " DOMAIN
DOMAIN=${DOMAIN:-$OLD_DOMAIN}
[[ $DOMAIN =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "域名格式不对"

read -rp "本地端口 [${OLD_PORT:-49210}]: " PORT
PORT=${PORT:-${OLD_PORT:-49210}}
[[ $PORT =~ ^[0-9]{1,5}$ ]] && ((10#$PORT >= 1 && 10#$PORT <= 65535)) || die "端口无效"
PORT=$((10#$PORT))

read -rp "协议 1) VLESS  2) VMess [$OLD_PROTO]: " PROTO
case ${PROTO:-$OLD_PROTO} in 1) TYPE=vless ;; 2) TYPE=vmess ;; *) die "只能选 1 或 2" ;; esac

read -rp "出口优先 IPv6? y/n [$OLD_V6]: " V6
V6=${V6:-$OLD_V6}

# ---------- 安装 ----------
install_deps
SB_BIN=$(command -v sing-box) || die "sing-box 安装失败"

CF_BIN=$(command -v cloudflared || true)
if [ -z "$CF_BIN" ]; then
  case $(uname -m) in
    x86_64) ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
  CF_BIN=/usr/local/bin/cloudflared
  curl -fL --retry 3 -o $CF_BIN.tmp \
    "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$ARCH"
  chmod 755 $CF_BIN.tmp
  $CF_BIN.tmp --version >/dev/null || die "下载的 cloudflared 无法运行"
  mv $CF_BIN.tmp $CF_BIN
fi

# ---------- 端口检查（在改动任何东西之前） ----------
if ! { [ "$PORT" = "$OLD_PORT" ] && is_active $SB; }; then
  [ -z "$(ss -Hlnt "sport = :$PORT")" ] || die "端口 $PORT 已被占用"
fi

# ---------- 配置（先校验，通过后才替换） ----------
umask 077
mkdir -p $DIR
[ -s $DIR/uuid ] || cat /proc/sys/kernel/random/uuid > $DIR/uuid
UUID=$(cat $DIR/uuid)
TMP=$DIR/config.new.json
trap 'rm -f "$TMP"' EXIT

jq -n --arg type "$TYPE" --arg uuid "$UUID" --argjson port "$PORT" '
{log:{level:"warn"},
 inbounds:[{type:$type, listen:"127.0.0.1", listen_port:$port,
   users:[{uuid:$uuid}], transport:{type:"ws", path:"/ws"}}],
 outbounds:[{type:"direct"}]}' > $TMP

if [[ $V6 =~ ^[Yy]$ ]]; then
  VER=$("$SB_BIN" version | awk 'NR==1{print $3}')
  [ "$(printf '%s\n' 1.12.0 "$VER" | sort -V | head -n1)" = 1.12.0 ] ||
    die "IPv6 优先需要 sing-box >= 1.12（当前 $VER），请先升级"
  jq '.dns={servers:[{type:"local",tag:"local"}]}
    | .route={default_domain_resolver:{server:"local",strategy:"prefer_ipv6"},
              rules:[{action:"sniff"},{action:"resolve",strategy:"prefer_ipv6"}]}' \
    $TMP > $TMP.2
  mv $TMP.2 $TMP
fi
"$SB_BIN" check -c $TMP || die "配置校验失败，原配置未改动"
mv $TMP $DIR/config.json
echo "TUNNEL_TOKEN=$TOKEN" > $DIR/tunnel.env
echo "$DOMAIN" > $DIR/domain

# ---------- 服务 ----------
systemd_services() {
unit() { # 名称 启动命令 额外配置
  cat > /etc/systemd/system/$1.service <<UNIT
[Unit]
Description=$1
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
$3
ExecStart=$2
Restart=always
RestartSec=3
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
UNIT
}
unit $SB "$SB_BIN run -c $DIR/config.json" ""
unit $CF "$CF_BIN tunnel --no-autoupdate run" "EnvironmentFile=$DIR/tunnel.env"
systemctl daemon-reload
systemctl enable $SB $CF
SINCE="@$(date +%s)"
systemctl restart $SB $CF
}

openrc_unit() { # 名称 程序 参数 额外配置
  cat > /etc/init.d/$1 <<UNIT
#!/sbin/openrc-run
name="$1"
supervisor=supervise-daemon
command="$2"
command_args="$3"
respawn_delay=3
respawn_max=0
output_log="/var/log/$1.log"
error_log="/var/log/$1.log"
$4

depend() {
  need net
  after firewall
}
UNIT
  chmod 755 /etc/init.d/$1
  : > /var/log/$1.log   # 清空旧日志，避免误判
}

openrc_services() {
  local s
  openrc_unit $SB "$SB_BIN" "run -c $DIR/config.json" ""
  openrc_unit $CF "$CF_BIN" "tunnel --no-autoupdate run" \
    "set -a; [ -f $DIR/tunnel.env ] && . $DIR/tunnel.env; set +a"
  for s in $SB $CF; do
    rc-update add $s default
    rc-service $s restart
  done
}

tunnel_log() {
  if [ $OS = alpine ]; then cat /var/log/$CF.log
  else journalctl -u $CF --since "$SINCE" --no-pager; fi
}

if [ $OS = alpine ]; then openrc_services; else systemd_services; fi

# ---------- 验证 ----------
echo "等待隧道连接…"
CONNECTED=
for _ in $(seq 30); do
  if tunnel_log | grep 'Registered tunnel connection' >/dev/null; then
    CONNECTED=1; break
  fi
  sleep 1
done
[ -n "$(ss -Hlnt "sport = :$PORT")" ] || die "sing-box 未监听端口: $(log_hint $SB)"
[ -n "$CONNECTED" ] || die "30 秒内隧道未连上（检查 Token）: $(log_hint $CF)"

# ---------- 链接 ----------
if [ $TYPE = vless ]; then
  LINK="vless://$UUID@$DOMAIN:443?encryption=none&security=tls&sni=$DOMAIN&type=ws&host=$DOMAIN&path=%2Fws#$DOMAIN"
else
  LINK="vmess://$(jq -nc --arg d "$DOMAIN" --arg id "$UUID" \
    '{v:"2",ps:$d,add:$d,port:"443",id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$d,path:"/ws",tls:"tls",sni:$d}' | base64 -w0)"
fi
echo "$LINK" > $DIR/link.txt

cat <<MSG

安装完成。请在 Cloudflare 后台给这个隧道添加 Public Hostname:
  $DOMAIN  ->  HTTP://localhost:$PORT

节点链接（已保存到 $DIR/link.txt）:
$LINK
MSG
