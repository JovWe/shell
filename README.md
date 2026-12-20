# Shell
## 前言

这里存储一些我开发或完善的脚本。

## rocky_1panel.sh

针对Rocky的docker安装问题，从1panel官方脚本中加入了拉取dnf阿里云镜像软件仓库的docker并安装的操作。

```
wget https://raw.githubusercontent.com/jovwe/shell/main/rocky_1panel.sh && chmod +x rocky_1panel.sh && ./rocky_1panel.sh
```

## add_docker_r.sh

针对国内docker镜像拉取问题，添加了网上搜索的目前（2025年2月11日）可用的镜像库。

```
wget https://raw.githubusercontent.com/jovwe/shell/main/add_docker_r.sh && chmod +x add_docker_r.sh && ./add_docker_r.sh
```

## rocky_dns.sh

针对rocky的默认dns在国内无法正常访问的情况，更改dns为阿里云和腾讯云公共dns

```
wget https://raw.githubusercontent.com/jovwe/shell/main/rocky_dns.sh && chmod +x rocky_dns.sh && ./rocky_dns.sh
```

## add_swap.sh

针对部分vps创建时没有swap分区写的一个脚本，以G为单位。

```
wget https://raw.githubusercontent.com/jovwe/shell/main/add_swap.sh && chmod +x add_swap.sh && ./add_swap.sh
```

## singbox-deploy/

多内核（Xray / sing-box / juicity / mita）多协议一键部署脚本：VLESS-REALITY / VLESS-XHTTP / Trojan-REALITY / Hysteria2 / TUIC / Juicity / Mieru，systemd 托管，端口随机（REALITY 固定 443），并内置**公共信任的 Let's Encrypt IP 证书 HTTPS 订阅**（裸 IP、无需域名）。详见 `singbox-deploy/README.md`。

```
mkdir singbox-deploy && cd singbox-deploy
wget https://raw.githubusercontent.com/JovWe/shell/main/singbox-deploy/singbox-deploy.sh
wget https://raw.githubusercontent.com/JovWe/shell/main/singbox-deploy/config.conf
chmod +x singbox-deploy.sh && sudo bash singbox-deploy.sh install
```
