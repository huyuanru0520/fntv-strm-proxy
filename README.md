# fntv-strm-proxy

单端口 `strm` 直链代理，解决飞牛影视（fnOS）与第三方播放器（vidhub 等）播放网盘 `strm` 文件时的两个核心问题：

1. **`.strm` 里不能直接放网盘直链**：光鸭 / 夸克的直链会过期，需要实时从 API 换取 302。
2. **新版飞牛影视拒绝 `127.0.0.1` 的 strm URL**：局域网或域名入口需要统一代理。

把原来分散的两个服务（`28005` 飞牛代理 + `28006` 光鸭直链代理）整合为**一个进程、一个端口**，同时把飞牛影视面板 / Emby API 也收进同一入口，让 vidhub 用一个地址就能连上并播放。

## 工作方式

唯一入口 `:28005`，按路径分流：

| 请求路径 | 处理方式 |
|---|---|
| `/d/GY/...` | 自己调光鸭 API，把路径逐段解析成 fileId，换 302 直链到 CDN |
| `/d/quarkTv/...` 等 `/d/...` | 透传到 OpenList `127.0.0.1:5244`，由它出夸克 302 |
| `/emby/.../PlaybackInfo` | 转发飞牛影视 `127.0.0.1:8005`，拦截响应缓存 `.strm` 的 MediaSource |
| `/emby/videos/{id}/stream.*` | 读缓存的 `.strm` 路径，取真实 URL 后回 302 |
| 其他（`/`、`/v/...` 等） | 透传飞牛影视 `8005`（面板与 API） |

缓存落盘（默认 `/proxy/cache.json`），fork 模型下父子进程共享。光鸭直链缓存 30 分钟、目录 id 缓存 24 小时、MediaSource 缓存 1 小时，可通过环境变量调整。

## 前置依赖

宿主机上需要先就绪：

- 飞牛影视服务监听 `127.0.0.1:8005`
- OpenList 监听 `127.0.0.1:5244`
- 光鸭凭据文件 `gy_cred.json`（含 `refresh_token`），本服务会自动续期并写回
- 需要播放的 `.strm` 文件对容器可见（通过 volume 挂载）

## 快速开始

```bash
git clone https://github.com/huyuanru0520/fntv-strm-proxy.git
cd fntv-strm-proxy
mkdir -p proxy
# 按你的实际环境修改 docker-compose.yml 里的卷路径和后端地址
docker compose up -d --build
```

验证：

```bash
curl -i http://127.0.0.1:28005/                      # 飞牛面板 301 -> /v
curl -s http://127.0.0.1:28005/v/api/v1/sys/version   # 飞牛版本 JSON
curl -i 'http://127.0.0.1:28005/d/GY/路径/番号.mp4'    # 302 到光鸭 CDN
```

## 客户端配置

- **局域网**：服务器地址填 `http://<NAS_IP>:28005`，格式选「飞牛影视」
- **远程**：用反向代理（如 Lucky）把域名 8443 转发到 `127.0.0.1:28005`，服务器地址填 `https://<域名>:8443`

`.strm` 文件里的 URL 统一写成 `http://<NAS_IP>:28005/d/...`。**不要用 `127.0.0.1`**——新版飞牛影视会拒绝 loopback 地址。

## 环境变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `GYPROXY_PORTS` | `28005` | 监听端口，多个用逗号分隔（仅迁移兼容用） |
| `GYPROXY_BACKEND` | `127.0.0.1:8005` | 默认回源（飞牛影视） |
| `FNTV_BACKEND` | `127.0.0.1:8005` | 飞牛影视后端 |
| `GYPROXY_OL_BACKEND` | `127.0.0.1:5244` | OpenList 后端（`/d/...` 非 GY 路径） |
| `GY_CRED` | `/data/gy_cred.json` | 光鸭凭据文件路径 |
| `GYPROXY_CACHE` | `/proxy/cache.json` | 落盘缓存路径 |
| `GYPROXY_LINK_TTL` | `1800` | 直链缓存秒数 |
| `GYPROXY_ID_TTL` | `86400` | 目录 id 缓存秒数 |
| `FNTV_MS_TTL` | `3600` | MediaSource 缓存秒数 |

## 说明

- 本服务**不依赖** javdb-offline 的 `8787` 面板服务；`GY.pm` 直连光鸭官方 API，凭据自带 `refresh_token` 自动续期。
- 光鸭凭据文件与 javdb-offline 共用一份时，两边都能刷新，使用临时文件 + rename 原子替换，无写冲突。
- `8005` 是飞牛影视本体服务，负责管理界面与本地实体文件播放；**它不解析 `.strm`**，所以 strm 播放必须走 `28005`。
