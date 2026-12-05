# fntv-strm-proxy

单端口 `.strm` 直链代理，解决飞牛影视（fnOS）与第三方播放器（vidhub 等）播放网盘 `strm` 时的两个核心问题：

1. `.strm` 里不适合直接放网盘直链：光鸭 / 夸克的直链会过期，需要实时从 API 换取 302。
2. 新版飞牛影视拒绝 `127.0.0.1` 的 strm URL：局域网与远程入口需要统一代理。

把原来分散的两个服务（`28005` 飞牛代理 + `28006` 光鸭直链代理）整合为**一个进程、一个端口**，同时把飞牛影视面板 / Emby API 收进同一入口，让 vidhub 用一个地址就能连上并播放。

## 仓库是否完整、能否直接编译运行

**是完整的，clone 下来按 `.env.example` 填好配置即可构建运行。**

| 内容 | 位置 | 说明 |
|---|---|---|
| 代理主程序 | `fntv-strm-proxy.pl` | 唯一入口脚本，全部逻辑在此 |
| 光鸭 API 客户端 | `svc/lib/GY.pm` | 随仓库提供，凭据自动续期，**不再硬编码 client_id** |
| 镜像构建 | `Dockerfile` | `perl:5.40-slim` + curl，核心 Perl 模块随基础镜像提供 |
| 部署模板 | `docker-compose.yml` | 所有路径、端口、后端均为环境变量，仓库内无私人路径 |
| 配置样例 | `.env.example` | 填写真实路径与凭据，不入库 |

镜像内 `use lib` 只查找仓库自带的 `svc/lib` 与 `/app/svc/lib`，不依赖任何外部代码目录；若老部署还要复用宿主机模块，用 `GYPROXY_PERL_LIB` 显式指定。

## 工作方式

唯一入口 `:28005`（端口可配置），按路径分流：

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

- 飞牛影视监听 `127.0.0.1:8005`
- OpenList 监听 `127.0.0.1:5244`
- 光鸭凭据文件 `gy_cred.json`（含 `refresh_token`），本服务会自动续期并写回
- 光鸭网页端 `client_id`，通过 `GY_CLIENT_ID` 注入
- 需要播放的 `.strm` 文件对容器可见（通过 volume 挂载）

## 光鸭凭据与 client_id

### `client_id` 是什么

光鸭 OAuth 的**网页端公开客户端标识**，调用 `api.guangyapan.com` 时作为 `client_id` 参数传给授权/换票接口。它不是账号密码，也不是 access token，但必须和当前网页端一致，否则 refresh_token 换票会失败。

获取方式（任选其一）：

1. **从已有凭据文件复制**：打开 `GY_CRED_DIR/gy_cred.json`，取里面的 `client_id` 字段值。
2. **从浏览器抓包**：登录光鸭网页，F12 → Network，找任意 `api.guangyapan.com` 请求，在 Payload / 请求体里找 `client_id`；同一处 `authorization: Bearer …` 后面就是 access token。
3. **从光鸭网页前端代码里找**：网页端 JS 里硬编码的 client_id，与上面一致。

格式示例（**仅示意，不是真实值**）：

```text
aMe-XXXXXXXXXXXXXXXX
```

部署时写进 `.env` 的 `GY_CLIENT_ID`，不要写死在仓库里。

### `gy_cred.json` 是什么

光鸭账号凭据文件，放在 `GY_CRED_DIR` 目录里，容器内挂到 `/data/gy_cred.json`。本服务启动时读取，access_token 快过期时自动用 refresh_token 换票并**写回该文件**，所以目录必须对容器可写。

JSON 字段示例（**全部为占位值**）：

```json
{
  "access_token": "eyJhbGciOi...（JWT，约 2 小时过期）",
  "refresh_token": "gy.xxxxxxxxxxxxxxxx（长期有效，用于自动续期）",
  "client_id": "aMe-XXXXXXXXXXXXXXXX",
  "device_id": "0123456789abcdef0123456789abcdef",
  "exp": 1796479624,
  "_src": "qrcode",
  "_saved_at": 1796479624
}
```

| 字段 | 说明 |
|---|---|
| `access_token` | JWT 短票，约 2 小时过期；调用光鸭 API 用 |
| `refresh_token` | 长票，用来换新 access_token；被吊销后只能重新授权 |
| `client_id` | 网页端 client_id，见上节 |
| `device_id` | 设备标识，光鸭「设备管理」里能看到 |
| `exp` | access_token 过期时间（Unix 秒） |
| `_src` / `_saved_at` | 授权来源与落盘时间，便于排查 |

### 怎么拿到凭据

**推荐：扫码授权（Device Code）**。在 javdb-offline 面板 → 设置 → 光鸭账号 → 扫码授权，用光鸭 App 扫二维码确认，服务端会把 `gy_cred.json` 写到数据目录。对应 API：

```bash
POST /api/v1/gy/qr/start   # 返回 device_code / qr_url，有效期约 2 分钟
POST /api/v1/gy/qr/poll    # 用 device_code 轮询，成功后落盘 refresh_token
```

**兜底：手工粘贴 token**。浏览器登录光鸭网页 → F12 → Network → 找 `api.guangyapan.com` 请求 → 复制 `authorization: Bearer …` 后面的整段，粘贴到面板的「手工粘贴」入口；若能同时拿到 `refresh_token` 一起填，才能长期自动续期。

已有 OpenList / 旧版流水线留下的 `gy_cred.json` 只要字段齐全，可以直接复制到 `GY_CRED_DIR` 复用。 **不要**把这份文件提交到 Git 或打进镜像。

## 快速开始

```bash
git clone https://github.com/<owner>/fntv-strm-proxy.git
cd fntv-strm-proxy
cp .env.example .env
# 编辑 .env：填写凭据目录、strm 目录、client_id
mkdir -p proxy
docker compose up -d --build
```

验证：

```bash
curl -i http://127.0.0.1:28005/                      # 飞牛面板 301 -> /v
curl -s http://127.0.0.1:28005/v/api/v1/sys/version   # 飞牛版本 JSON
curl -i 'http://127.0.0.1:28005/d/GY/路径/番号.mp4'    # 302 到光鸭 CDN
curl -i 'http://127.0.0.1:28005/d/quarkTv/路径/文件.mkv' # 302 到夸克 CDN
```

## 环境变量

所有变量都可写在 `.env` 中；仓库内不含真实值。

| 变量 | 默认值 | 说明 |
|---|---|---|
| `GY_CRED_DIR` | 必填 | 宿主机光鸭凭据目录，容器内挂到 `/data` |
| `GY_STRM_DIR` | 必填 | strm 根目录，宿主与容器内保持同一路径 |
| `GY_CLIENT_ID` | 必填 | 光鸭网页端 client_id |
| `GY_CACHE_DIR` | `./proxy` | 宿主机缓存目录，容器内挂到 `/proxy` |
| `GY_STRM_EXTRA1/2` | 空 | 额外 strm 挂载路径（需取消 compose 中对应行注释） |
| `GYPROXY_STRM_ROOTS` | `${GY_STRM_DIR}` | 容器内可读取 strm 的根目录，逗号分隔 |
| `GYPROXY_PORTS` | `28005` | 监听端口，多个用逗号分隔（仅迁移兼容用） |
| `GYPROXY_BACKEND` | `127.0.0.1:8005` | 默认回源（飞牛影视） |
| `FNTV_BACKEND` | `127.0.0.1:8005` | 飞牛影视后端 |
| `GYPROXY_OL_BACKEND` | `127.0.0.1:5244` | OpenList 后端（`/d/...` 非 GY 路径） |
| `GY_CRED` | `/data/gy_cred.json` | 容器内凭据路径 |
| `GYPROXY_CACHE` | `/proxy/cache.json` | 容器内缓存路径 |
| `GYPROXY_PERL_LIB` | 空 | 老部署复用宿主机 Perl 模块时用，逗号分隔 |
| `GYPROXY_LINK_TTL` | `1800` | 直链缓存秒数 |
| `GYPROXY_ID_TTL` | `86400` | 目录 id 缓存秒数 |
| `FNTV_MS_TTL` | `3600` | MediaSource 缓存秒数 |

## 客户端配置

- **局域网**：服务器地址填 `http://<NAS_IP>:28005`，格式选「飞牛影视」
- **远程**：填 `https://<域名>:<公网端口>`，由反向代理转发到 `127.0.0.1:28005`

`.strm` 文件里的 URL 统一写成 `http://<NAS_IP>:28005/d/...`。**不要用 `127.0.0.1`**——新版飞牛影视会拒绝 loopback 地址。

## 反向代理配置

公网入口不需要改动本服务，只要让反代把**对应域名 / 路径**转发到 `127.0.0.1:28005`。关键是**保留现有主站规则**，不要直接把根路径整站覆盖，否则网站首页会被飞牛接管。

### Lucky（fnOS 上常见）

进入 Lucky → 反向代理，新增/修改规则：

| 项 | 值 |
|---|---|
| 监听端口 | 你的公网 HTTPS 端口（如 `8443`），开启 TLS |
| 域名 | 专门用于影视的域名，例如 `<域名>` |
| 路径匹配 | 前缀匹配 |
| 后端地址 | `http://127.0.0.1:28005` |
| 路径重写 | 不改写 |
| 超时 | ≥ 3600 秒，避免视频 range 请求被截断 |
| 转发 Host | 按 Lucky 默认即可 |

建议把影视单独用一个子域名，并在规则里放行 `/v/`、`/emby/`、`/d/GY/`、`/d/quarkTv/`（或直接整域名转发到 28005）。**主域名仍走原有网站规则，不要动。**

配置后验证：

```bash
curl -k -s -i https://<域名>:<公网端口>/emby/Users/Me | head -12
# 期望：400 X-Emby-Authorization is missing（说明到了飞牛 API，而不是网站首页）

curl -k -s https://<域名>:<公网端口>/v/api/v1/sys/version
# 期望：200 飞牛版本 JSON

curl -k -s -i 'https://<域名>:<公网端口>/d/GY/<路径>/<文件>.mkv' | head -12
# 期望：302 到网盘 CDN
```

远程 vidhub 服务器填 `https://<域名>:<公网端口>`，格式选「飞牛影视」。

### Nginx（通用写法）

```nginx
server {
    listen 443 ssl;
    server_name <域名>;

    location / {
        proxy_pass http://127.0.0.1:28005;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_read_timeout 3600s;
        proxy_buffering off;   # 视频 range 请求不要缓冲
    }
}
```

### 常见坑

- 用错域名：主站域名若指向飞牛主站（如 `15666`），`/emby/`、`/d/GY/` 会返回 404 或网站首页。影视要用单独转发到 28005 的那条域名。
- 本机 DNS 劫持：如果 NAS 本机把域名解析到内网假 IP，从 NAS 自己测会失败，但公网正常；请用公网侧或 `--noproxy '*'` 验证。
- 客户端不要连 `8005`：飞牛本体服务负责面板与本地实体文件，不解析 `.strm`；strm 播放必须走 28005。

## 说明

- 本服务**不依赖** javdb-offline 的 `8787` 面板服务；`GY.pm` 直连光鸭官方 API，凭据自带 `refresh_token` 自动续期。
- 光鸭凭据文件与其他服务共用一份时，两边都能刷新，使用临时文件 + rename 原子替换，无写冲突。
- `8005` 是飞牛影视本体服务，负责管理界面与本地实体文件播放；**它不解析 `.strm`**，所以 strm 播放必须走 `28005`。
