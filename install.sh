#!/usr/bin/env bash
# sing-box + Cloudflare Tunnel 一键安装（Debian/Ubuntu，systemd）
set -euo pipefail

DIR=/etc/cf-node
SB=cfnode-sb
CF=cfnode-tunnel

die() { echo "错误: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "请用 root 运行"
command -v systemctl >/dev/null || die "仅支持 systemd 系统"

if [ "${1:-}" = uninstall ]; then
  systemctl disable --now $SB $CF 2>/dev/null || true
  rm -rf $DIR /etc/systemd/system/$SB.service /etc/systemd/system/$CF.service
  systemctl daemon-reload
  echo "已卸载（保留 sing-box 和 cloudflared 程序）"; exit 0
fi

# ---------- 输入 ----------
read -rsp "Cloudflare Tunnel Token（输入不显示）: " TOKEN; echo
TOKEN=${TOKEN##* }   # 允许粘贴整条安装命令，只取最后一段
[[ $TOKEN == eyJ* ]] || die "Token 应以 eyJ 开头"
read -rp "域名（如 node.example.com）: " DOMAIN
[[ $DOMAIN =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "域名格式不对"
read -rp "本地端口 [49210]: " PORT; PORT=${PORT:-49210}
[[ $PORT =~ ^[0-9]{1,5}$ ]] && ((10#$PORT >= 1 && 10#$PORT <= 65535)) || die "端口无效"
read -rp "协议 1) VLESS  2) VMess [1]: " PROTO
case ${PROTO:-1} in 1) TYPE=vless ;; 2) TYPE=vmess ;; *) die "只能选 1 或 2" ;; esac
read -rp "出口优先 IPv6? [y/N]: " V6

# ---------- 安装 ----------
apt-get update
apt-get install -y curl jq ca-certificates iproute2
command -v sing-box >/dev/null || curl -fsSL https://sing-box.app/install.sh | sh
SB_BIN=$(command -v sing-box) || die "sing-box 安装失败"

CF_BIN=$(command -v cloudflared || true)
if [ -z "$CF_BIN" ]; then
  case $(uname -m) in
    x86_64) ARCH=amd64 ;; aarch64|arm64) ARCH=arm64 ;;
    *) die "不支持的架构: $(uname -m)" ;;
  esac
  CF_BIN=/usr/local/bin/cloudflared
  curl -fL -o $CF_BIN.tmp "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$ARCH"
  chmod +x $CF_BIN.tmp; mv $CF_BIN.tmp $CF_BIN
fi

# ---------- 配置 ----------
systemctl stop $SB 2>/dev/null || true
if ss -lnt | awk '{print $4}' | grep -q ":$PORT\$"; then die "端口 $PORT 已被占用"; fi

umask 077
mkdir -p $DIR
[ -f $DIR/uuid ] || cat /proc/sys/kernel/random/uuid > $DIR/uuid
UUID=$(cat $DIR/uuid)

jq -n --arg type "$TYPE" --arg uuid "$UUID" --argjson port "$((10#$PORT))" '
{inbounds:[{type:$type, listen:"127.0.0.1", listen_port:$port,
  users:[{uuid:$uuid}], transport:{type:"ws", path:"/ws"}}],
 outbounds:[{type:"direct"}]}' > $DIR/config.json

if [[ ${V6:-} =~ ^[Yy]$ ]]; then
  jq '.dns={servers:[{type:"local",tag:"local"}]}
   | .route={default_domain_resolver:{server:"local",strategy:"prefer_ipv6"},
             rules:[{action:"sniff"},{action:"resolve",strategy:"prefer_ipv6"}]}' \
   $DIR/config.json > $DIR/config.tmp
  mv $DIR/config.tmp $DIR/config.json
fi
"$SB_BIN" check -c $DIR/config.json

echo "TUNNEL_TOKEN=$TOKEN" > $DIR/tunnel.env

# ---------- 服务 ----------
unit() { # 名称 启动命令 额外配置
cat > /etc/systemd/system/$1.service <<UNIT
[Unit]
Description=$1
After=network-online.target
Wants=network-online.target

[Service]
$3
ExecStart=$2
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
UNIT
}
unit $SB "$SB_BIN run -c $DIR/config.json" ""
unit $CF "$CF_BIN tunnel --no-autoupdate run" "EnvironmentFile=$DIR/tunnel.env"
systemctl daemon-reload
systemctl enable $SB $CF
systemctl restart $SB $CF
sleep 5
systemctl is-active --quiet $SB || die "sing-box 启动失败: journalctl -u $SB -n 20"
systemctl is-active --quiet $CF || die "隧道启动失败: journalctl -u $CF -n 20"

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
