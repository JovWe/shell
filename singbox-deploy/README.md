# singbox-deploy

> sing-box 部署 / 管理脚本（对标 [FSCarmen](https://github.com/fscarmen) 的 sing-box 脚本，协议覆盖更全）

一个用于在 Linux 服务器上快速部署、配置与管理多协议代理的脚本项目：**4 内核 / 7 协议 / 4 进程**，裸机 systemd 单用户自用。

## 目标

- 提供一键式部署 / 升级 / 卸载体验
- 覆盖常见落地形态（协议、传输、TLS、订阅）
- 与 FSCarmen 脚本对照，追求更清晰的结构、更少的交互步骤、更稳的幂等部署

## 状态

✅ **M2+M3（7 协议完整可部署版）**：

- [x] 主脚本 `singbox-deploy.sh`（install / status / share / uninstall / update / gen-config 子命令）
- [x] 7 协议配置生成：
  - ① VLESS+REALITY(Vision)　② VLESS+XHTTP(REALITY)　③ Trojan+REALITY　（**Xray**）
  - ④ Hysteria2　⑤ TUIC v5　（**sing-box**）
  - ⑥ Juicity　（**juicity-server**）
  - ⑦ Mieru / mita　（**mita**）
- [x] 二进制自动下载（amd64 / arm64 自动识别，Xray / sing-box / juicity / mita 官方 GitHub Release）
- [x] 4 个 systemd 服务（xray / singbox / juicity / mita），`enable` + `restart`、`Restart=on-failure`、`LimitNOFILE=65535`
- [x] 真实密钥生成：REALITY（`xray x25519`，①②③共用）、自签证书（openssl，④⑤⑥）
- [x] 防火墙（ufw / firewalld 自动，缺失则跳过并提示）
- [x] 分享页 HTML（7 张节点卡，`qrencode` 存在则内联二维码）
- [x] 幂等 install / uninstall / update；参数集中管理 `config.conf`

> 本机（macOS / 非 root）只做 `gen-config`（配置渲染 + 静态校验 + 分享页），**不安装二进制、不改系统、不启动服务**。`install` 等面向 Linux root 真机。

## 目录结构

```
.
├── singbox-deploy.sh     # 主脚本（install/status/share/uninstall/update/gen-config）
├── config.conf           # 端口 / 路径 / 伪装目标等集中配置
├── README.md
├── LICENSE
└── build/                # gen-config 渲染产物（git 忽略，含运行时凭据）
    ├── xray/config.json      # ①②③
    ├── singbox/config.json   # ④⑤
    ├── juicity/config.json   # ⑥
    ├── mita/config.json      # ⑦
    └── share/index.html      # 7 卡分享页
```

真机安装后的布局：

```
/opt/singbox-deploy/bin/        xray  sing-box  juicity-server  mita
/etc/singbox-deploy/
  ├─ xray/config.json           ①②③
  ├─ singbox/config.json        ④⑤
  ├─ juicity/config.json        ⑥
  ├─ mita/server_config.json    ⑦
  ├─ certs/                     自签证书（600）
  └─ credentials.env            凭据（600）
/etc/singbox-deploy/share/index.html   7 卡分享页
/etc/systemd/system/           xray.service singbox.service juicity.service mita.service
```

## 使用

```bash
# 0) 仅生成配置 + 分享页（本机可跑，无需 root、无需内核二进制）
bash singbox-deploy.sh gen-config
#   产出 build/{xray,singbox,juicity,mita}/config.json 与 build/share/index.html，均通过 jq 校验

# 1) 安装（Linux / root 真机；自动下载 4 个内核二进制）
sudo bash singbox-deploy.sh install

# 2) 查看 4 个服务状态与 7 协议端口
sudo bash singbox-deploy.sh status

# 3) 重新生成 / 打印各协议分享链接与本地 HTML 分享页
sudo bash singbox-deploy.sh share

# 4) 卸载并清理（停用并删除 4 个服务、配置、证书）
sudo bash singbox-deploy.sh uninstall

# 5) 更新内核二进制并重启服务
sudo bash singbox-deploy.sh update

# 帮助
bash singbox-deploy.sh help
```

端口与参数在 `config.conf` 中集中定义，改一处即可全局生效：

| # | 协议 | 内核 | 端口 | 变量 |
|---|------|------|------|------|
| ① | VLESS + REALITY (Vision) | Xray | **443/TCP（固定）** | `PORT_REALITY` |
| ② | VLESS + XHTTP (REALITY) | Xray | 随机/TCP | `PORT_XHTTP` |
| ③ | Trojan + REALITY | Xray | 随机/TCP | `PORT_TROJAN` |
| ④ | Hysteria2 | sing-box | 随机/UDP | `PORT_HY2` |
| ⑤ | TUIC v5 | sing-box | 随机/UDP | `PORT_TUIC` |
| ⑥ | Juicity | juicity-server | 随机/UDP | `PORT_JUICITY` |
| ⑦ | Mieru (mita) | mita | 随机/TCP + 随机/UDP | `PORT_MITA_TCP` / `PORT_MITA_UDP` |

> **端口随机化**：只有 REALITY（①）固定 **443**；其余协议在 `config.conf` 留空时，`install` 会在 **8000–30000** 随机取空闲端口，并持久化到 `/etc/singbox-deploy/ports.env`，**重装复用**（不会每次变）。要固定某端口就在 `config.conf` 里填该变量。

## 证书与凭据

- ①②③ 用 **REALITY**（免证书，install 时 `xray x25519` 生成密钥对；③ 为 Trojan+REALITY）。
- ④⑤⑥ 用 **自签证书**（install 时 openssl 生成，客户端 insecure / 证书 pin）。
- ⑦ Mieru 免证书，靠用户名+密码；注意两端时钟差 < 4 分钟。
- 所有 UUID / 密码均在**运行时随机生成**，写入 `/etc/singbox-deploy/credentials.env`（权限 600）。脚本内**无任何硬编码口令**。`gen-config` 下密钥/证书为占位，`install` 下为真值。

## 分享链接 scheme

`vless://`（①②）、`trojan://`（③）、`hysteria2://`（④）、`tuic://`（⑤）、`juicity://`（⑥）、Mieru 无标准 URI（分享页给出 name/password/host/port 文本，需客户端手动填写）。

## 真机验证与已知事项（已实测）

- 已在 Debian 13 / x86_64 真机 `install` 并端到端验证：①②③④⑤⑥ 数据面连通，⑦ mita 服务运行/监听（客户端需 mieru 客户端）。
- 修正项（v0.3 已内置）：juicity `users` 用 map `{<uuid>: <password>}`、证书用文件路径；mita 需系统用户 + `/etc/mita` + `/var/run/mita` + `run→replace config→start`；重装会 `restart` 服务以生效。
- Xray 26 对 Trojan 有 deprecation 警告（功能正常）；如介意可换 VLESS+gRPC+REALITY。
- 各内核下载资产名 / URL 以官方 Release 为准。

## 参考

- sing-box 官方文档：https://sing-box.sagernet.org/
- Xray-core：https://github.com/XTLS/Xray-core
- juicity：https://github.com/juicity/juicity
- mieru / mita：https://github.com/enfein/mieru
- FSCarmen 的 sing-box 脚本：https://github.com/fscarmen

## License

本项目基于 **GNU General Public License v3.0（GPL-3.0）** 开源，与对标项目
[FSCarmen/sing-box](https://github.com/fscarmen/sing-box) 保持一致。

Copyright (C) 2026 JovWe

完整条款见 [LICENSE](LICENSE)。分发本软件或其衍生作品时，须同样以 GPL-3.0
发布并提供对应源代码。

## 订阅（公共信任 HTTPS，无需域名）

`install` 会自动用 **Let's Encrypt 的 IP 证书**（SAN=公网 IP，免费 shortlived ~6 天，certbot 自动续期）提供 HTTPS 订阅：

- 订阅地址：`https://<服务器IP>:2096/<超长随机token>`（token 存 `/etc/singbox-deploy/sub_token`，600）
- HTTP 兜底：`http://<服务器IP>:20880/<token>`
- 端口 `config.conf` 的 `SUB_PORT`（默认 2096；留空=随机）；`SUB_ENABLE=0` 关闭
- `subsrv.service`（python，仅响应 token 路径，其余 404）；每日 `certbot renew --deploy-hook systemctl restart subsrv`
- 签发失败（如 80 端口不可达）不中断代理安装，仅跳过订阅
- 订阅内容=base64 节点列表（vless×2 / trojan / hysteria2 / tuic / juicity；mieru 无标准 URI 需手动）
