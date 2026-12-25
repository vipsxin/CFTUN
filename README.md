# CFTUN
# sing-box + Cloudflare Tunnel 一键脚本

支持 Debian/Ubuntu（systemd），amd64/arm64。

## 准备
1. Cloudflare Zero Trust 后台新建一个隧道，复制 Token（`eyJ` 开头）。
2. 域名需托管在同一个 Cloudflare 账号。

## 安装
把 `你的用户名/仓库名` 换成自己的：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/vipsxin/CFTUN/main/install.sh)
```

按提示输入 Token、域名、端口、协议，最后在Cloudflare后台-网络-添加
`Public Hostname → HTTP://129.0.0.1:端口`。端口对应VPS的singbox开放端口。

## 管理
```bash
systemctl status cfnode-sb cfnode-tunnel
journalctl -u cfnode-tunnel -n 20
cat /etc/cf-node/link.txt
bash install.sh uninstall
```

## 注意
不要把 Token、UUID 或节点链接提交到仓库。
