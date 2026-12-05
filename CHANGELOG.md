# Changelog

本项目所有重要变更记录于此。格式遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，版本号遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/)。

## [Unreleased]

### Changed

- 全部主机路径、后端地址、镜像名改为 `docker-compose.yml` + `.env` 配置项；新增 `.env.example`，仓库不再包含私人路径。
- 光鸭 `client_id` 不再硬编码，改为必填环境变量 `GY_CLIENT_ID`。
- `strm` 挂载根目录改为 `GYPROXY_STRM_ROOTS` 配置，移除脚本里的固定存储路径假设。
- README 增加反向代理（Lucky / Nginx）完整配置与排错章节。

### Added

- README 增加「光鸭凭据与 client_id」章节：说明字段格式、扫码授权 / 手工粘贴两种获取方式，以及 `.env.example` 的示例值。

### Security

- 移除仓库内的账号、密码、令牌、域名、IP 等私人信息；`.env` 已加入 `.gitignore` / `.dockerignore`。

## [1.0.0] - 2026-12-05

首个独立发布版本。将两个原本分离的代理服务整合为单端口方案，并修复飞牛影视更新后的 strm 播放兼容性问题。

### Added

- 单端口 `28005` 统一入口，同时承担光鸭直链解析、夸克 strm 透传、飞牛影视 Emby API 代理三项职责。
- `GYPROXY_OL_BACKEND`：`/d/...` 非光鸭路径（如 `quarkTv`）透传到 OpenList `5244`，修复夸克 strm 播放返回飞牛 SPA HTML 的问题。
- 容器内自带 `GY.pm`，凭据从 `gy_cred.json` 读取并支持 `refresh_token` 自动续期，不依赖 `8787` 面板服务。
- 落盘缓存（直链 30 分钟、目录 id 24 小时、MediaSource 1 小时），fork 父子进程共享。
- 自包含 Dockerfile（`perl:5.40-slim` + curl），不依赖 javdb-offline 镜像。

### Changed

- 合并原 `28005`（fntv-proxy）与 `28006`（gy-direct-proxy）为单一进程，默认只监听 `28005`；`GYPROXY_PORTS` 仅保留作迁移兼容。
- 默认回源从 OpenList `5244` 改为飞牛影视 `8005`，使 vidhub 以「飞牛影视」格式连接时能正确获取面板与 Emby API。
- 光鸭 strm 路径解析统一走 `GY::child_id` → 光鸭 API 实时查询，不再依赖静态映射。

### Fixed

- 修复新版飞牛影视拒绝 strm 中 `127.0.0.1` loopback URL 导致播放失败的问题：全库 strm 统一为 `http://<NAS_IP>:28005/d/...`。
- 修复 PlaybackInfo 缓存后 `stream.*` 读取 strm 文件找不到的问题：补充存储池路径映射兜底。
- 修复并发请求共用 `/tmp/gyp.*` 固定临时文件导致的串包问题：改为每次请求独立临时文件。
- 修复非 GY 的 `/d/...` 路径被错误回源到飞牛影视（返回 200 HTML）的问题。

[Unreleased]: https://github.com/<owner>/fntv-strm-proxy/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/<owner>/fntv-strm-proxy/releases/tag/v1.0.0
