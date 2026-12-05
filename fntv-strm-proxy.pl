#!/usr/bin/perl
# 整合代理：光鸭直链 302 + 飞牛影视 fntv 302（一套进程，单端口）
#
# 端口：
#   :28005  —— 唯一入口。/d/GY/... 调光鸭出 302；/emby/... 拦截
#              PlaybackInfo 缓存 strm MediaSource，stream.* 读 strm -> 302。
#              GYPROXY_PORTS 可临时覆盖，多端口仅用于迁移兼容。
#
# 分流：
#   /d/GY/...            -> 自己调光鸭 API 出 302 到 CDN
#   /d/其他（quarkTv 等）-> OpenList 127.0.0.1:5244 出对应网盘 302
#   /emby/...            -> 飞牛影视 127.0.0.1:8005（PlaybackInfo/stream 特殊处理）
#   其他                  -> 飞牛影视 127.0.0.1:8005（面板 / API）
use strict;
use warnings;
use utf8;
use IO::Socket::INET;
use JSON::PP;
use MIME::Base64 ();
use Time::HiRes qw(time);
use POSIX qw(strftime);
use FindBin;
BEGIN { $ENV{GY_CRED} //= '/data/gy_cred.json' }
# 默认只从仓库自带的 svc/lib 或镜像里的 /app/svc/lib 加载；
# 老部署若依赖宿主机模块，用 GYPROXY_PERL_LIB 显式指定（逗号分隔）。
use lib "$FindBin::Bin/svc/lib", '/app/svc/lib',
        (($ENV{GYPROXY_PERL_LIB} // '') ? split(/\s*,\s*/, $ENV{GYPROXY_PERL_LIB}) : ());
use GY;

my @PORTS       = split(/,\s*/, ($ENV{GYPROXY_PORTS} // '28005'));
my $BACKEND     = $ENV{GYPROXY_BACKEND} // '127.0.0.1:8005';   # 默认回源飞牛影视
my $FN_BACKEND  = $ENV{FNTV_BACKEND}     // '127.0.0.1:8005';   # 飞牛影视
my $OL_BACKEND  = $ENV{GYPROXY_OL_BACKEND} // '127.0.0.1:5244'; # OpenList（/d/... 夸克等）
my $CRED        = $ENV{GY_CRED}          // '/data/gy_cred.json';
my $CACHE_FILE  = $ENV{GYPROXY_CACHE}    // '/proxy/cache.json';
# .strm 在容器内的可访问根目录（逗号分隔），由 compose 的 GYPROXY_STRM_ROOTS 注入。
my @STRM_ROOTS  = grep { length } split(/\s*,\s*/,
                    ($ENV{GYPROXY_STRM_ROOTS} // '/strm'));
my $LINK_TTL    = $ENV{GYPROXY_LINK_TTL} // 1800;   # 光鸭直链 30min
my $ID_TTL      = $ENV{GYPROXY_ID_TTL}   // 86400;  # 目录 id 24h
my $MS_TTL      = $ENV{FNTV_MS_TTL}      // 3600;   # MediaSource / 直链缓存 1h
my $TIMEOUT     = 20;

binmode STDOUT, ':utf8';
binmode STDERR, ':utf8';

# ---------- 落盘缓存（fork 模型下父子进程共享） ----------
my $CACHE = {};
sub load_cache {
    $CACHE = {};
    return unless -s $CACHE_FILE;
    open my $f, '<:raw', $CACHE_FILE or return;
    flock($f, 1);
    local $/; my $s = <$f>; close $f;
    my $j = eval { JSON::PP->new->utf8->decode($s // '') };
    $CACHE = $j if ref $j eq 'HASH';
}
sub save_cache {
    my $now = time();
    my $disk = {};
    if (-s $CACHE_FILE) {
        open my $r, '<:raw', $CACHE_FILE or return;
        flock($r, 1);
        local $/; my $s = <$r>; close $r;
        my $j = eval { JSON::PP->new->utf8->decode($s // '') };
        $disk = $j if ref $j eq 'HASH';
    }
    for my $k (keys %$CACHE) { $disk->{$k} = $CACHE->{$k} }
    for my $k (keys %$disk) {
        my $e = $disk->{$k};
        delete $disk->{$k} unless ref $e eq 'HASH' && ($e->{at} // 0) + ($e->{ttl} // 0) > $now;
    }
    open my $f, '>:raw', $CACHE_FILE or return;
    flock($f, 2);
    print $f JSON::PP->new->utf8->canonical->encode($disk);
    close $f;
    $CACHE = $disk;
}
sub cache_get {
    my ($k) = @_;
    my $e = $CACHE->{$k} or return undef;
    return undef if ($e->{at} // 0) + ($e->{ttl} // 0) <= time();
    return $e->{v};
}
sub cache_set {
    my ($k, $v, $ttl) = @_;
    $CACHE->{$k} = { v => $v, at => time(), ttl => $ttl };
    save_cache();
}

# ---------- URL 解码 ----------
sub uri_unescape {
    my ($s) = @_;
    return '' unless defined $s;
    $s =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
    utf8::decode($s) if $s =~ /[\x80-\xff]/;
    return $s;
}

# ---------- HTTP 工具 ----------
sub logline {
    my $s = sprintf '%s %s', POSIX::strftime('%H:%M:%S', localtime()), $_[0];
    print "$s\n";
}

sub read_request {
    my ($s) = @_;
    my $buf = '';
    while ($buf !~ /\r\n\r\n/) {
        my $n = sysread($s, my $chunk, 65536);
        return undef unless $n;
        $buf .= $chunk;
        return undef if length($buf) > 1_000_000;
    }
    my ($head, $rest) = split /\r\n\r\n/, $buf, 2;
    my @lines = split /\r\n/, $head;
    my $reqline = shift @lines or return undef;
    my ($method, $target) = $reqline =~ /^(\S+)\s+(\S+)/;
    my %hdr;
    for my $l (@lines) {
        my ($k, $v) = $l =~ /^([^:]+):\s*(.*)$/ or next;
        $hdr{lc $k} = $v;
    }
    my $len = $hdr{'content-length'} // 0;
    while (length($rest // '') < $len) {
        my $n = sysread($s, my $chunk, 65536);
        last unless $n;
        $rest .= $chunk;
    }
    return { method => $method, target => $target, headers => \%hdr, body => $rest // '' };
}

sub send_response {
    my ($s, $status, $hdr, $body) = @_;
    $hdr ||= {};
    my %reason = (200 => 'OK', 301 => 'Moved Permanently', 302 => 'Found',
                  400 => 'Bad Request', 403 => 'Forbidden', 404 => 'Not Found',
                  500 => 'Internal Server Error', 502 => 'Bad Gateway',
                  504 => 'Gateway Timeout');
    my $line = sprintf "HTTP/1.1 %s %s\r\n", $status, ($reason{$status} // 'Status');
    my %h = %$hdr;
    $h{'Content-Length'} //= length($body // '');
    $h{'Connection'}     //= 'close';
    $h{'Cache-Control'}  //= 'no-store';
    $line .= "$_: $h{$_}\r\n" for keys %h;
    syswrite($s, $line . "\r\n");
    syswrite($s, $body) if length($body // '');
}

sub parse_head {
    my ($head) = @_;
    my ($status) = $head =~ m{^HTTP/\S+\s+(\d+)};
    my %hdr;
    for my $l (split /\r?\n/, $head) {
        my ($k, $v) = $l =~ /^([^:]+):\s*(.+)$/ or next;
        $hdr{$k} = $v;
    }
    return ($status // 0, \%hdr);
}

# 每次请求独立临时文件，避免并发互相覆盖
my $TMP_SEQ = 0;
sub tmp_path {
    my ($tag) = @_;
    $TMP_SEQ++;
    return sprintf('/tmp/gyp.%s.%d.%d.%d', $tag, $$, int(time() * 1000), $TMP_SEQ);
}

# 代理取响应（带 --compressed 自动解压，避免 gzip 解析麻烦）
sub proxy_fetch {
    my ($req, $backend) = @_;
    $backend ||= $BACKEND;
    my $url = "http://$backend" . $req->{target};
    my $ph = tmp_path('ph');
    my $pb = tmp_path('pb');
    my $preq = tmp_path('preq');
    my @args = ('-s', '-g', '-m', '300', '--compressed',
                '-D', $ph, '-o', $pb, '-X', $req->{method});
    for my $k (keys %{ $req->{headers} }) {
        next if $k =~ /^(connection|proxy-connection|content-length|host|accept-encoding)$/;
        push @args, '-H', "$k: $req->{headers}{$k}";
    }
    if (length $req->{body}) {
        open my $o, '>:raw', $preq or return { status => 502, headers => {}, body => '' };
        print $o $req->{body}; close $o;
        push @args, '--data-binary', "\@$preq";
    }
    system('curl', @args, $url);
    my $head = do { local $/; open my $f, '<:raw', $ph; <$f> } // '';
    my $body = do { local $/; open my $fh, '<:raw', $pb; <$fh> } // '';
    unlink $ph, $pb, $preq;
    my ($status, $hdr) = parse_head($head);
    # 去掉 hop-by-hop / 长度 / 编码头，交给 send_response 重算
    for my $k (keys %$hdr) {
        delete $hdr->{$k} if lc($k) =~ /^(transfer-encoding|content-length|connection|content-encoding)$/;
    }
    return { status => $status, headers => $hdr, body => $body };
}

sub proxy_pass {
    my ($s, $req, $backend) = @_;
    my $r = proxy_fetch($req, $backend);
    send_response($s, $r->{status} || 502, $r->{headers}, $r->{body});
}

# GET 一个 URL，不跟随重定向，读 Location（fntv resolveURL 等价）
sub resolve_302 {
    my ($url, $ua) = @_;
    $ua ||= 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36';
    my $rh = tmp_path('rh');
    my @args = ('-s', '-g', '-m', $TIMEOUT, '-A', $ua,
                '-D', $rh, '-o', '/dev/null', $url);
    system('curl', @args);
    my $head = do { local $/; open my $f, '<:raw', $rh; <$f> } // '';
    unlink $rh;
    my ($status, $hdr) = parse_head($head);
    if ($status =~ /^3/ ) {
        for my $k (keys %$hdr) {
            return $hdr->{$k} if lc($k) eq 'location';
        }
    }
    return undef;
}

# ---------- 光鸭：路径 -> fileId -> 直链 ----------
sub path_to_fileid {
    my ($path) = @_;
    my $cached = cache_get("id:$path");
    return $cached if $cached;
    my $p = $path;
    $p =~ s{^/d/}{/};
    $p =~ s{/+}{/}g;
    $p =~ s{/$}{};
    my @seg = grep { length } split m{/}, $p;
    shift @seg if @seg && $seg[0] eq 'GY';
    return undef unless @seg;
    my $pid = '';
    for my $i (0 .. $#seg) {
        my $name = uri_unescape($seg[$i]);
        my $key = "dir:" . join('/', @seg[0 .. $i]);
        my $id  = cache_get($key);
        unless (defined $id) {
            $id = GY::child_id($pid, $name);
            logline(sprintf('  seg[%d]=%s pid=%s -> %s', $i, $name, $pid, ($id // 'undef')));
            return undef unless defined $id;
            cache_set($key, $id, $i == $#seg ? $LINK_TTL : $ID_TTL);
        }
        $pid = $id;
    }
    return $pid;
}
sub direct_link {
    my ($path) = @_;
    my $fid = path_to_fileid($path);
    logline("  fid=" . ($fid // 'undef') . " path=$path");
    return undef unless $fid;
    my $cached = cache_get("link:$fid");
    return $cached if $cached;
    my $c = GY::cred();
    my $body = JSON::PP->new->utf8->encode({ fileId => "$fid" });
    my $bodyf = tmp_path('body');
    my $jsonf = tmp_path('json');
    open my $o, '>:raw', $bodyf or return undef;
    print $o $body; close $o;
    my $cmd = sprintf(
        q{curl -s -g -m %d -o %s -w '%%{http_code}' -X POST 'https://api.guangyapan.com/nd.bizuserres.s/v1/get_res_download_url' -H 'authorization: Bearer %s' -H 'did: %s' -H 'dt: 4' -H 'content-type: application/json' --data-binary @%s},
        $TIMEOUT, $jsonf, $c->{token}, $c->{did} // '', $bodyf);
    my $code = `$cmd`;
    my $raw  = do { local $/; open my $f, '<:raw', $jsonf; <$f> } // '';
    unlink $bodyf, $jsonf;
    my $j = eval { JSON::PP->new->utf8->decode($raw) };
    my $url = ($j && $j->{data}) ? ($j->{data}{signedURL} || $j->{data}{downloadURL} || '') : '';
    return undef unless $code =~ /^2/ && length $url;
    cache_set("link:$fid", $url, $LINK_TTL);
    return $url;
}

# ---------- fntv：PlaybackInfo 缓存 + stream 302 ----------
sub handle_playbackinfo {
    my ($s, $req) = @_;
    my $r = proxy_fetch($req, $FN_BACKEND);
    my $body = $r->{body} // '';
    my $j = eval { JSON::PP->new->utf8->decode($body) };
    if ($j && ref($j->{MediaSources}) eq 'ARRAY') {
        my $n = 0;
        my $iid = $j->{ItemId} // '';
        for my $ms (@{ $j->{MediaSources} }) {
            my $p = $ms->{Path} // '';
            next unless $p =~ /\.strm$/i;
            my $id = $ms->{Id} // '';
            next unless length $id;
            cache_set("ms:$id", {
                path => $p, itemid => $iid, protocol => ($ms->{Protocol} // '')
            }, $MS_TTL);
            cache_set("mi:$iid", $id, $MS_TTL) if length $iid;
            $n++;
            logline(sprintf('PB strm: ms=%s item=%s path=%s', $id, $iid, $p));
        }
        logline("PB cached $n strm MediaSource") if $n;
    }
    send_response($s, $r->{status} || 502, $r->{headers}, $body);
}

sub read_strm_file {
    my ($p) = @_;
    my @cand;
    my $add = sub {
        my ($x) = @_;
        push @cand, $x if length($x // '') && !grep { $_ eq $x } @cand;
    };
    $add->($p);

    # 不同挂载根之间做前缀互换：PlaybackInfo 报的路径与容器内路径可能不一致。
    for my $r (@STRM_ROOTS) {
        next unless $p =~ m{^\Q$r\E/(.+)$};
        my $rel = $1;
        for my $dst (@STRM_ROOTS) { $add->("$dst/$rel") }
    }

    # 飞牛播放服务偶尔会报存储池路径（/vol02/<pool>/...），统一映射到配置根目录。
    if ($p =~ m{^/vol02/[^/]+/(.+)$}) {
        my $rel = $1;
        for my $root (@STRM_ROOTS) { $add->("$root/$rel") }
    }

    for my $f (@cand) {
        next unless -f $f;
        open my $fh, '<:raw', $f or next;
        my $u = <$fh>; close $fh;
        $u =~ s/^\xEF\xBB\xBF//;   # BOM
        $u =~ s/\s+$//;
        return $u if length $u;
    }
    logline("STREAM strm not found: $p (tried " . scalar(@cand) . " paths)") if @cand;
    return undef;
}

sub extract_itemid {
    my ($path) = @_;
    return lc $1 if $path =~ m{/(?:videos|Items)/([0-9a-fA-F]{32})/};
    return '';
}

sub handle_stream {
    my ($s, $req) = @_;
    my ($path, $q) = $req->{target} =~ /^([^?]*)\??(.*)$/;
    my %query;
    for my $kv (split /&/, $q // '') {
        my ($k, $v) = split /=/, $kv, 2;
        $query{uri_unescape($k // '')} = uri_unescape($v // '');
    }
    my $msid = $query{MediaSourceId} // '';
    my $src = $msid ? cache_get("ms:$msid") : undef;
    if (!$src) {
        my $iid = extract_itemid($path);
        my $m = $iid ? cache_get("mi:$iid") : undef;
        $src = cache_get("ms:$m") if $m;
        logline("STREAM via item=$iid ms=$m") if $src;
    }
    return 0 unless $src && ($src->{path} // '') =~ /\.strm$/i;

    my $url = $msid ? cache_get("su:$msid") : undef;
    unless ($url) {
        my $strmurl = read_strm_file($src->{path});
        return 0 unless $strmurl;
        logline("STREAM strm: $strmurl");
        $url = resolve_302($strmurl, $req->{headers}{'user-agent'});
        return 0 unless $url;   # 解析失败，回源给飞牛
        cache_set("su:$msid", $url, $MS_TTL) if $msid;
        logline("STREAM final: " . substr($url, 0, 100));
    }
    send_response($s, 302, { Location => $url }, '');
    logline(sprintf('302 stream ms=%s -> %s', $msid, substr($url, 0, 80)));
    return 1;
}

# ---------- 请求分发 ----------
sub handle {
    my ($s, $port) = @_;
    load_cache();
    my $req = read_request($s) or return;
    my ($path) = $req->{target} =~ /^([^?]*)/;
    my $t0 = time();

    # 1. stream 拦截（fntv 核心）
    if ($req->{method} =~ /^(GET|HEAD)$/ && $path =~ m{/stream\.|/master\.m3u8}) {
        return if handle_stream($s, $req);   # 成功回 302；失败继续透传
    }
    # 2. PlaybackInfo 缓存 + 透传（fntv 核心）
    if ($path =~ m{/PlaybackInfo}) {
        handle_playbackinfo($s, $req);
        return;
    }
    # 3. 光鸭 /d/GY/ 直链
    if (($req->{method} eq 'GET' || $req->{method} eq 'HEAD') && $path =~ m{^/d/GY/}) {
        my $url = eval { direct_link($path) };
        if ($url) {
            logline(sprintf '302 %-90s %.3fs', $path, time() - $t0);
            send_response($s, 302, { Location => $url }, '');
        } else {
            logline(sprintf 'ERR %-90s %.3fs  %s', $path, time() - $t0, ($@ // 'no link'));
            send_response($s, 404, {}, "direct link unavailable\n");
        }
        return;
    }
    # 4. 分流：/d/... -> OpenList 5244（夸克等网盘 strm）；其余 -> 飞牛影视 8005
    my $be = ($path =~ m{^/d/}) ? $OL_BACKEND : $BACKEND;
    proxy_pass($s, $req, $be);
}

# ---------- main：单端口默认，多端口仅迁移兼容 ----------
sub accept_loop {
    my ($srv, $port) = @_;
    logline("listening :$port -> emby($FN_BACKEND) + /d/GY()->gy + /d/other()->$OL_BACKEND + others($BACKEND)");
    while (my $c = $srv->accept) {
        my $pid = fork();
        if (!defined $pid) { close $c; next }
        if ($pid == 0) {
            $srv->close;
            eval { handle($c, $port) };
            close $c;
            exit 0;
        }
        close $c;
        while (1) {
            my $done = waitpid(-1, 1);
            last if $done <= 0;
        }
    }
}

load_cache();
my %srv;
for my $port (@PORTS) {
    $srv{$port} = IO::Socket::INET->new(
        LocalAddr => '0.0.0.0', LocalPort => $port, Proto => 'tcp',
        Listen => 64, ReuseAddr => 1, ReusePort => 1,
    ) or die "listen $port: $!";
}

# 第一个端口由主进程跑，额外端口交给子进程（正常部署只有一个）
for my $i (1 .. $#PORTS) {
    my $kid = fork();
    die "fork: $!" unless defined $kid;
    if ($kid == 0) {
        accept_loop($srv{ $PORTS[$i] }, $PORTS[$i]);
        exit 0;
    }
}
accept_loop($srv{ $PORTS[0] }, $PORTS[0]);
