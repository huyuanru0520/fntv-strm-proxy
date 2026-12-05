# fntv-strm-proxy —— 单端口 strm 直链代理
# 自包含镜像：Perl 运行环境 + GY.pm + 主脚本全部进镜像，不依赖 javdb-offline。
FROM perl:5.40-slim

# 只装系统工具。JSON::PP / MIME::Base64 / POSIX / IO::Socket::INET 都是 Perl 核心模块，
# GY.pm 与代理脚本的 HTTP 调用全部走 curl，不依赖 LWP / HTTP::Daemon 等非核心模块。
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl ca-certificates tzdata \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY fntv-strm-proxy.pl /app/fntv-strm-proxy.pl
COPY svc/lib/GY.pm /app/svc/lib/GY.pm

ENV GYPROXY_PORTS=28005 \
    GYPROXY_BACKEND=127.0.0.1:8005 \
    FNTV_BACKEND=127.0.0.1:8005 \
    GYPROXY_OL_BACKEND=127.0.0.1:5244 \
    GYPROXY_CACHE=/proxy/cache.json \
    GY_CRED=/data/gy_cred.json \
    TZ=Asia/Shanghai

VOLUME ["/data", "/proxy"]
EXPOSE 28005

ENTRYPOINT ["perl", "/app/fntv-strm-proxy.pl"]
