package GY;
# 光鸭网盘（GuangYaPan）API 客户端（直连，无中转层）。
#
# 离线任务（磁力/ed2k）、文件操作全部直调光鸭接口。凭据走官方账号体系
# （account.guangyapan.com 的 OAuth token 端点）：面板扫码授权播种，
# 之后 refresh_token 自动续期，2 小时短票无感换新。
use strict; use warnings;
# 必须开：光鸭的错误文案是中文，而响应体被 JSON::PP 解码成了**字符**串。
# 没有这行，下面 quota_err / _token_err 里的中文正则就是"字节串 vs 字符串"，
# 永远匹配不上——后果是"云添加次数超限"被当成普通失败逐条刷 failed，
# 额度保护形同不存在（2026-12-01 实测：ABF-199 的 note 是 "ed2k submit: 云添加
# 次数超限…" 而不是 "ed2k quota: …"，说明这条分支从来没走过）。
use utf8;
use JSON::PP;
use MIME::Base64 ();
use POSIX ();

my $API = $ENV{GY_API} // 'https://api.guangyapan.com';

# 所有端点集中在这里：光鸭是内部 API，v1/v2 路径和字段名都可能变。
# 改版时只动这张表 + 对应函数的请求体/响应解码，下游零改动。
my %EP = (
    list_task      => '/cloudcollection/v1/list_task',
    resolve_res    => '/cloudcollection/v1/resolve_res',
    create_task    => '/cloudcollection/v1/create_task',
    delete_task    => '/cloudcollection/v2/delete_task',
    file_list      => '/userres/v1/file/get_file_list',
    file_search    => '/userres/v1/file/search_files',
    file_create    => '/userres/v1/file/create_dir',
    file_move      => '/userres/v1/file/move_file',
    file_rename    => '/userres/v1/file/rename',
    file_info      => '/userres/v1/file/get_info_by_file_id',
    file_delete    => '/userres/v1/file/delete_file',
    task_status    => '/userres/v1/file/get_task_status',
    devices        => '/v1/user/authorized/devices',
    auth_token     => '/v1/auth/token',
    device_code    => '/v1/auth/device/code',
);
sub ep { return $EP{ $_[0] } // die "unknown GuangYaPan endpoint: $_[0]\n" }

# 光鸭网页端 client_id 不在仓库内硬编码，由部署方通过 GY_CLIENT_ID 注入。
my $CLIENT = $ENV{GY_CLIENT_ID} // '';

my $AUTH  = $ENV{GY_AUTH} // 'https://account.guangyapan.com';
my $CREDF = $ENV{GY_CRED} // '/data/gy_cred.json';
my $SLACK = $ENV{GY_REFRESH_SLACK} // 600;   # 距离过期多少秒就提前换票

my ($CRED, $CRED_AT, %PARENT, $LAST_REFRESH, $KICKED);

# ---- 凭据 -------------------------------------------------------------
# 光鸭 access_token 是 JWT，有效期只有 2 小时。凭据有两个来源，按优先级取：
#   1. /data/gy_cred.json —— 本流水线自己维护的（含 refresh_token，可自主续期）
#   2. 页面手工粘贴（save_manual）
# 首次授权用面板的「扫码授权」（device_code 流程，见下），拿到 refresh_token
# 之后就可以无限续期。

sub _jwt_exp {
    my ($t) = @_;
    return 0 unless defined $t && $t =~ /^[\w-]+\.[\w-]+\./;
    my @p = split /\./, $t;
    my $pl = $p[1] // '';
    $pl =~ tr{-_}{+/};
    $pl .= '=' x ((4 - length($pl) % 4) % 4);
    my $raw = eval { MIME::Base64::decode_base64($pl) };
    return 0 unless $raw;
    my $j = eval { JSON::PP->new->decode($raw) };
    return ($j && $j->{exp}) ? $j->{exp} + 0 : 0;
}

sub _cred_file {
    return undef unless -s $CREDF;
    open my $f, '<:raw', $CREDF or return undef;
    local $/; my $s = <$f>; close $f;
    my $j = eval { JSON::PP->new->utf8->decode($s // '') };
    return undef unless $j && ref $j eq 'HASH' && length($j->{access_token} // '');
    return {
        token   => $j->{access_token},
        did     => ($j->{device_id} // ''),
        refresh => ($j->{refresh_token} // ''),
        client  => ($j->{client_id} // ''),
        exp     => (_jwt_exp($j->{access_token}) || ($j->{exp} // 0)),
        src     => ($j->{_src} // 'file'),
    };
}

sub _cred_save {
    my ($c) = @_;
    my $dir = $CREDF; $dir =~ s{/[^/]+$}{};
    mkdir $dir unless -d $dir;
    my $tmp = "$CREDF.tmp.$$";
    open my $f, '>:raw', $tmp or return 0;
    print $f JSON::PP->new->canonical->utf8->encode({
        access_token  => $c->{token},
        refresh_token => ($c->{refresh} // ''),
        client_id     => ($c->{client} // ''),
        device_id     => ($c->{did} // ''),
        exp           => ($c->{exp} // 0),
        _src          => ($c->{src} // 'file'),
        _saved_at     => time(),
    });
    close $f;
    rename $tmp, $CREDF or return 0;
    return 1;
}

sub _cred_ob { return undef }   # 历史来源（OpenList data.db）已随 OpenList 下线移除

# 用 refresh_token 换新票。光鸭这个端点不轮换 refresh_token（实测 2026-12-01），
# 所以换票失败也不会把最后一条命丢掉。
sub refresh {
    my ($c) = @_;
    $c ||= $CRED || _cred_file() || _cred_ob();
    return { ok => 0, msg => 'no refresh_token' } unless $c && length($c->{refresh} // '');
    my $body = JSON::PP->new->utf8->encode({
        grant_type    => 'refresh_token',
        refresh_token => $c->{refresh},
        client_id     => ($c->{client} || $CLIENT),
    });
    my $pf = "/tmp/_gyrt.$$." . int(rand(1e7)) . ".json";
    open my $o, '>:raw', $pf or return { ok => 0, msg => "open $pf: $!" };
    print $o $body; close $o;
    my $cmd = "curl -s -m 25 -X POST '$AUTH/v1/auth/token' "
            . "-H 'content-type: application/json' "
            . "-H 'origin: https://www.guangyapan.com' "
            . "-H 'referer: https://www.guangyapan.com' "
            . "--data-binary \@$pf";
    my $out = `$cmd`;
    unlink $pf;
    my $j = eval { JSON::PP->new->utf8->decode($out // '') };
    unless ($j && $j->{access_token}) {
        my $m = ($j && ($j->{error_description} || $j->{error} || $j->{msg})) || substr($out // '', 0, 80);
        # refresh_token 被吊销（设备管理里退出登录 / 改密码 / 平台风控）时是 invalid_grant。
        # 记住这个状态，页面才能提示"必须手工换票"，而不是显示一个还在自动续期的假象。
        $KICKED = 1 if $m =~ /invalid_grant|invalid_token|revoked|unauthorized|token\s+(?:is\s+)?expired/i;
        return { ok => 0, kicked => $KICKED, msg => "refresh failed: $m" };
    }
    $KICKED = 0;
    $CRED = {
        token   => $j->{access_token},
        did     => $c->{did},
        refresh => ($j->{refresh_token} // $c->{refresh}),
        client  => $c->{client},
        exp     => (_jwt_exp($j->{access_token}) || (time() + ($j->{expires_in} // 7200))),
        src     => 'refreshed',
    };
    _cred_save($CRED);
    $CRED_AT = time();
    $LAST_REFRESH = time();
    return { ok => 1, exp => $CRED->{exp}, expires_in => ($j->{expires_in} // 0) };
}

# 页面手工替换：粘贴 access_token（可选连带 refresh_token），立刻落盘并验一次
sub save_manual {
    my (%a) = @_;
    my $tok = $a{token} // '';
    $tok =~ s/^\s*Bearer\s+//i;
    $tok =~ s/\s+//g;
    return { ok => 0, msg => 'token 为空' } unless length $tok;
    return { ok => 0, msg => 'token 含不支持的字符' } unless $tok =~ /^[A-Za-z0-9._\-]+$/;
    my $old = _cred_file() || _cred_ob() || {};
    my $c = {
        token   => $tok,
        did     => ($a{device_id} // '') || ($old->{did} // ''),
        refresh => ($a{refresh_token} // '') || ($old->{refresh} // ''),
        client  => ($a{client_id} // '') || ($old->{client} // $CLIENT),
        exp     => _jwt_exp($tok),
        src     => 'manual',
    };
    # 先验一次再落盘，免得把错票写死
    my $r = _send($c, ep('list_task'), { pageIndex => 1, pageSize => 1 });
    return { ok => 0, msg => 'token 校验失败：' . ($r->{msg} // '?') } unless $r->{ok};
    _cred_save($c);
    $CRED = $c; $CRED_AT = time();
    return { ok => 1, exp => $c->{exp} };
}

# ---- 扫码授权（Device Code 流程，RFC 8628） ----------------------------
# 网页端登录的「请使用光鸭APP扫码登录」就是这套：创建 device_code →
# verification_uri_complete 渲染成二维码 → 用户用 App 扫码并确认授权 →
# 轮询 token 端点拿到 access_token/refresh_token。实测无需签名，
# 端点与 refresh() 同源（account.guangyapan.com），票同族可直接用。

# 创建授权会话。返回 { ok, device_code, interval, expires_in, qr_url }
sub device_code_create {
    my $body = JSON::PP->new->utf8->encode({ client_id => $CLIENT, scope => 'user offline' });
    my $pf = "/tmp/_gydc.$$." . int(rand(1e7)) . ".json";
    open my $o, '>:raw', $pf or return { ok => 0, msg => "open $pf: $!" };
    print $o $body; close $o;
    my $cmd = "curl -s -m 20 --ssl-no-revoke -X POST '" . $AUTH . ep('device_code') . "' "
            . "-H 'content-type: application/json' "
            . "-H 'origin: https://www.guangyapan.com' "
            . "-H 'referer: https://www.guangyapan.com' "
            . "--data-binary \@$pf";
    my $out = `$cmd`;
    unlink $pf;
    my $j = eval { JSON::PP->new->utf8->decode($out // '') };
    unless ($j && $j->{device_code}) {
        return { ok => 0, msg => '创建授权失败：' . substr($out // '', 0, 120) };
    }
    return {
        ok          => 1,
        device_code => $j->{device_code},
        interval    => ($j->{interval} || 2),
        expires_in  => ($j->{expires_in} || 120),
        qr_url      => ($j->{verification_uri_complete} || $j->{verification_url} || ''),
        user_code   => ($j->{user_code} // ''),
    };
}

# 轮询一次授权结果。pending/慢速时返回 { ok=>0, pending=>1 }；
# 成功时落盘凭据（含 refresh_token，src=qrcode）并返回 { ok=>1, exp=>… }。
sub device_code_poll {
    my ($device_code) = @_;
    return { ok => 0, msg => 'device_code 为空' } unless length($device_code // '');
    my $body = JSON::PP->new->utf8->encode({
        client_id   => $CLIENT,
        grant_type  => 'urn:ietf:params:oauth:grant-type:device_code',
        device_code => $device_code,
    });
    my $pf = "/tmp/_gydp.$$." . int(rand(1e7)) . ".json";
    open my $o, '>:raw', $pf or return { ok => 0, msg => "open $pf: $!" };
    print $o $body; close $o;
    my $cmd = "curl -s -m 20 --ssl-no-revoke -X POST '" . $AUTH . ep('auth_token') . "' "
            . "-H 'content-type: application/json' "
            . "-H 'origin: https://www.guangyapan.com' "
            . "--data-binary \@$pf";
    my $out = `$cmd`;
    unlink $pf;
    my $j = eval { JSON::PP->new->utf8->decode($out // '') };
    if ($j && $j->{error}) {
        my $err = $j->{error} // '';
        return { ok => 0, pending => 1, msg => '等待扫码' } if $err eq 'authorization_pending';
        return { ok => 0, pending => 1, slow => 1, msg => '轮询过快' } if $err eq 'slow_down';
        return { ok => 0, msg => '授权未完成：' . ($err || substr($out // '', 0, 80)) };
    }
    unless ($j && $j->{access_token}) {
        return { ok => 0, msg => '轮询异常：' . substr($out // '', 0, 120) };
    }
    my $old = _cred_file() || {};
    my $c = {
        token   => $j->{access_token},
        did     => ($old->{did} // ''),
        refresh => ($j->{refresh_token} // ''),
        client  => $CLIENT,
        exp     => (_jwt_exp($j->{access_token}) || (time() + ($j->{expires_in} || 7200))),
        src     => 'qrcode',
    };
    _cred_save($c);
    $CRED = $c; $CRED_AT = time();
    $KICKED = 0;
    return { ok => 1, exp => $c->{exp}, has_refresh => (length($c->{refresh}) ? 1 : 0) };
}

sub cred {
    my ($force) = @_;
    if (!$force && $CRED && time() - ($CRED_AT // 0) < ($ENV{GY_TOKEN_TTL} // 180)) {
        # 快到期的票即使缓存命中也要换，否则长跑进程会在两小时后集体 401
        if ($CRED->{exp} && $CRED->{exp} - time() < $SLACK) {
            my $r = refresh($CRED);
            return $CRED if $r->{ok};
        }
        return $CRED;
    }
    my $c = _cred_file() || _cred_ob();
    return $CRED unless $c;
    if ($c->{exp} && $c->{exp} - time() < $SLACK && length $c->{refresh} // '') {
        $CRED = $c;
        my $r = refresh($c);
        $CRED_AT = time();
        return $CRED if $r->{ok};
    }
    $CRED = $c;
    $CRED_AT = time();
    return $CRED;
}

# 给页面用：当前票是谁的、还剩多久
sub status {
    my $c = cred();
    return { ok => 0, msg => "no credential in $CREDF（请到设置页扫码授权）" } unless $c;
    my $left = ($c->{exp} ? $c->{exp} - time() : 0);
    return {
        ok        => 1,
        src       => ($c->{src} // '?'),
        exp       => ($c->{exp} // 0),
        left      => $left,
        has_refresh => (length($c->{refresh} // '') ? 1 : 0),
        did       => ($c->{did} // ''),
        token_head => substr($c->{token} // '', 0, 12),
        kicked    => ($KICKED ? 1 : 0),
    };
}

# 光鸭「设备管理」列表（account 域，不是 api 域）。
#
# 为什么要看它：面板扫码授权后，App 的授权会话会在设备管理里留下一条设备记录。
# 授权建立的是我们自己的设备身份，若在光鸭 App「设备管理」里把这条退出登录，
# refresh_token 就被吊销、自动续期失效——所以页面要能看见自己排第几条、叫什么。
sub devices {
    my $c = cred();
    return { ok => 0, msg => 'no credential' } unless $c && length($c->{token} // '');
    my $cmd = "curl -s -m 20 '$AUTH/v1/user/authorized/devices' "
            . "-H 'authorization: Bearer " . $c->{token} . "' "
            . "-H 'did: " . ($c->{did} // '') . "' -H 'dt: 4' "
            . "-H 'origin: https://www.guangyapan.com' "
            . "-H 'referer: https://www.guangyapan.com/'";
    my $out = `$cmd`;
    my $j = eval { JSON::PP->new->utf8->decode($out // '') };
    return { ok => 0, msg => '设备列表不可用（可能 token 已失效）' } unless $j && ref $j->{data} eq 'ARRAY';
    my @d = @{ $j->{data} };
    my ($mine) = grep { ($_->{device_id} // '') eq ($c->{did} // '') } @d;
    return {
        ok          => 1,
        total       => scalar(@d),
        ours_listed => ($mine ? 1 : 0),
        ours        => ($mine ? { name => ($mine->{device_name} // ''), plat => ($mine->{device_platform} // ''), last => ($mine->{updated_at} // '') } : undef),
        list        => [ map { { id => ($_->{device_id} // ''), name => ($_->{device_name} // ''), plat => ($_->{device_platform} // '-'), city => ($_->{city} // '-'), last => ($_->{updated_at} // '-') } } @d ],
    };
}

# 任务列表的 pageIndex 是假的：传 1/5/25 都返回同一批 100 条（2026-12-01 实测），
# 真正翻页靠上一页返回的 cursor。原来按 pageIndex 翻，等于永远只看最新 100 条，
# 提交超过 100 个以后 find_task 就找不到老任务，只能退化成"任务消失"的目录探测。
sub list_tasks {
    my ($pages, $stop) = @_;
    $pages //= 10;
    my @all; my $cursor = '';
    for my $i (1 .. $pages) {
        my %b = (pageSize => 100);
        if (length $cursor) { $b{cursor} = $cursor } else { $b{pageIndex} = 1 }
        my $r = _post(ep('list_task'), \%b);
        last unless $r->{ok};
        my $d = $r->{data} || {};
        my $l = $d->{list} || [];
        last unless @$l;
        push @all, @$l;
        last if $stop && $stop->($l);
        my $nc = $d->{cursor} // '';
        last if !length $nc or $nc eq $cursor;
        $cursor = $nc;
    }
    return @all;
}

# 按 taskId 批量精确查（官方 skill 用的就是这个参数：{cursor:'', pageSize:N, taskIds:[...]}）。
# 比翻页稳得多：无论账号里堆了多少历史任务，在途的那些都一定查得到，一次最多 100 个。
sub tasks_by_ids {
    my ($ids) = @_;
    return {} unless $ids && ref $ids eq 'ARRAY' && @$ids;
    my @uniq = do { my %s; grep { !$s{$_}++ && length } @$ids };
    my %out;
    while (@uniq) {
        my @chunk = splice @uniq, 0, 100;
        my $r = _post(ep('list_task'), {
            cursor   => '',
            pageSize => scalar(@chunk),
            taskIds  => \@chunk,
        });
        next unless $r->{ok};
        for my $t (@{ $r->{data}{list} || [] }) {
            my $id = $t->{taskId} // '';
            $out{$id} = $t if length $id;
        }
    }
    return \%out;
}

# list_task 按状态过滤翻页。status：0=排队 1=运行 2=完成 3=失败 4=取消
# 5=部分完成（官方 OpenList 驱动同一套状态码，2026-12-04 实测过滤生效：
# [0,1]→0 条、[2]→2723 条、[3,4,5]→21 条）。batch_offline 主循环跟踪在途
# 任务用；cursor 才是真翻页，同 list_tasks 的坑。
sub tasks_by_status {
    my ($sts, $pages) = @_;
    $pages //= 10;
    my @all; my $cursor = '';
    for my $i (1 .. $pages) {
        my %b = (pageSize => 100, status => $sts);
        if (length $cursor) { $b{cursor} = $cursor } else { $b{pageIndex} = 1 }
        my $r = _post(ep('list_task'), \%b);
        last unless $r->{ok};
        my $d = $r->{data} || {};
        my $l = $d->{list} || [];
        push @all, @$l;
        last unless @$l;
        my $nc = $d->{cursor} // '';
        last if !length $nc or $nc eq $cursor;
        $cursor = $nc;
    }
    return \@all;
}

# 今日在光鸭侧创建了多少个离线任务（自然日）。剩余额度光鸭没有公开接口，
# 只能拿"已用"配合设置里的每日上限算。列表按时间倒序，翻到不属于今天那条就停。
sub daily_usage {
    my ($pages) = @_;
    my $today = _day_start();
    my ($n, $ok) = (0, 0);
    list_tasks($pages // 30, sub {
        my ($l) = @_;
        $ok = 1;
        for my $t (@$l) {
            my $ct = $t->{createTime} // 0;
            return 1 if $ct < $today;   # 早于今天 —— 后面的都不用数了
            $n++;
        }
        return 0;
    });
    return { ok => $ok, used => $n };
}

sub _day_start {
    my @l = localtime(time());
    my $mid = POSIX::mktime(0, 0, 0, $l[3], $l[4], $l[5]);
    return $mid;
}

# Test hooks: let a fixture-driven selftest exercise the normalizers without
# touching the network. Production never sets these.
my $FAKE;
sub set_transport { $FAKE = $_[0]; return 1 }
sub set_cred { $CRED = $_[0]; $CRED_AT = time(); %PARENT = (); return 1 }

sub _send {
    my ($c, $ep, $body) = @_;
    return $FAKE->($ep, $body) if $FAKE;
    # payload 走临时文件：文件名/URL 里有空格和中文，绝不能进 argv
    my $pf = "/tmp/_gy.$$." . int(rand(1e7)) . ".json";
    open my $o, '>:raw', $pf or return { ok => 0, msg => "open $pf: $!" };
    print $o JSON::PP->new->utf8->encode($body // {});
    close $o;
    my $cmd = sprintf
        q{curl -s -m 45 -X POST '%s%s' -H 'authorization: Bearer %s' -H 'did: %s' -H 'dt: 4' }
      . q{-H 'origin: https://www.guangyapan.com' -H 'referer: https://www.guangyapan.com' }
      . q{-H 'content-type: application/json' --data-binary @%s},
        $API, $ep, $c->{token}, $c->{did}, $pf;
    my $out = `$cmd`;
    unlink $pf;
    my $j = eval { JSON::PP->new->utf8->decode($out // '') };
    return { ok => 0, msg => 'non-json: ' . substr($out // '', 0, 80) } unless $j;
    if (($j->{msg} // '') eq 'success') { return { ok => 1, data => $j->{data} // {}, j => $j } }
    return { ok => 0, msg => ($j->{msg} // 'unknown'), code => $j->{code} // -1 };
}

# 光鸭的业务响应是 HTTP 200 + body.code。登录态失效的 code 是固定三个
# （官方 skill 的 api-client 里 SESSION_INVALID_CODES = [110,117,118]），
# 以前只能靠中文文案 /token|登录|未授权/ 猜，英文版或文案微调就漏判。
my %AUTH_CODE = (110 => 1, 117 => 1, 118 => 1);

sub _token_err {
    my ($r) = @_;
    return 0 unless $r && !$r->{ok};
    return 1 if $AUTH_CODE{ $r->{code} // 0 };
    my $m = $r->{msg} // '';
    return 1 if $m =~ /token|登录|未登录|未授权|unauthor|invalid/i;
    return 1 if ($r->{code} // 0) == 401;
    return 0;
}

sub _post {
    my ($ep, $body) = @_;
    my $c = cred();
    return { ok => 0, msg => "no GuangYaPan credential in $CREDF (driver not logged in?)" } unless $c;
    my $r = _send($c, $ep, $body);
    return $r unless _token_err($r);
    # 1) 别的进程可能已经换了票，先强制重读一次
    my $c2 = cred(1);
    if ($c2 && $c2->{token} ne $c->{token}) {
        my $r2 = _send($c2, $ep, $body);
        return $r2 if $r2->{ok} or !_token_err($r2);
        $c = $c2;
    }
    # 2) 自己拿 refresh_token 换一张
    my $rf = refresh($c);
    return _send($CRED, $ep, $body) if $rf->{ok};
    return { ok => 0, msg => '凭据失效且无法自动续期：' . ($rf->{msg} // '?'), code => 401 };
}

# 光鸭的"云添加次数超限"是账户额度，不是这部片的问题：一次超限之后整批都会超限，
# 继续逐条重试只会把额度窗口浪费在同样的拒绝上，所以单独识别出来让上层收工。
sub quota_err {
    my ($r) = @_;
    return 0 unless $r && !$r->{ok};
    my $m = $r->{msg} // '';
    return 1 if $m =~ /次数超限|次数用尽|额度|配额|quota/i;
    return 0;
}

# ---- 目录 -------------------------------------------------------------
# parentId 为空字符串表示根目录（官方文档 create_dir 的约定，get_file_list 同）
#
# 两个坑（2026-12-01 实测）：
#   1. page 是 0-based。原来不带 page 拿的是第 0 页，按 page=1 起翻会正好漏掉
#      第一页 100 条 —— LXT 有 934 个目录，child_id 永远找不到 3DSVR…CJOD 这段，
#      ensure_dir 就再建一个同名目录，光鸭自动改名成 X(1)（START-672(1) 的来历）。
#   2. pageSize 超过 100 会返回残缺结果（500 只回 434 条，1000 直接空），
#      只能用 100 老实翻页。
sub list_dir {
    my ($pid) = @_;
    my $r = _post(ep('file_list'), { parentId => ($pid // ''), page => 0, pageSize => 100 });
    return () unless $r->{ok};
    return @{ ($r->{data}{list}) || [] };
}

# 全量（翻页到 total 或空页为止）。只在"定位某个名字"时才值得用，代价是 N 个请求。
sub list_dir_all {
    my ($pid, $max) = @_;
    $max //= 5000;
    my (@all, %seen);
    for my $p (0 .. 60) {
        my $r = _post(ep('file_list'), { parentId => ($pid // ''), page => $p, pageSize => 100 });
        last unless $r->{ok};
        my $l = $r->{data}{list} || [];
        last unless @$l;
        push @all, grep { !$seen{ $_->{fileId} }++ } @$l;
        my $total = $r->{data}{total};
        last if defined $total && $total > 0 && @all >= $total;
        last if @$l < 100;
        last if @all >= $max;
    }
    return @all;
}

sub child_id {
    my ($pid, $name) = @_;
    return undef unless defined $name && length $name;
    # 先按名字搜（1 个请求，服务端自己定位，不受分页上限影响）。LXT 下有 934 个
    # 目录，翻页要 10 次请求且早期还漏第一页；实测搜末页番号只要 0.24s。
    my $sid = search_id($pid, $name);
    return $sid if defined $sid;
    # 搜索偶发漏掉刚建的对象，回退首页看一眼。全量翻页不在这里做——太贵，
    # 留给 ensure_dir 撞名时的那条路径（child_id_deep）。
    my ($hit) = grep { ($_->{fileName} // '') eq $name } list_dir($pid);
    return $hit->{fileId} if $hit;
    return undef;
}

# 全量翻页精确找同名项。慢（N 个请求），只在"建目录撞名了，必须确认到底有没有
# 同名目录"时用。
sub child_id_deep {
    my ($pid, $name) = @_;
    my ($hit) = grep { ($_->{fileName} // '') eq $name } list_dir_all($pid);
    return $hit ? $hit->{fileId} : undef;
}

# 在 $pid 目录下按名字精确找一个子项，返回 fileId。搜索是模糊的，所以结果还要
# 自己比对 fileName 全等，并且只认直接子项（parentId 相同）。
sub search_id {
    my ($pid, $name) = @_;
    return undef unless defined $name && length $name;
    my $r = _post(ep('file_search'), {
        name     => $name,
        parentId => ($pid // ''),
        page     => 0,
        pageSize => 20,
        fileTypes => [],
    });
    return undef unless $r->{ok};
    for my $h (@{ $r->{data}{list} || [] }) {
        next unless ($h->{fileName} // '') eq $name;
        next if defined $pid && length $pid && defined $h->{parentId} && $h->{parentId} ne $pid;
        return $h->{fileId};
    }
    return undef;
}

# 目录下的直接子项（含文件），按名字搜不到时的兜底
sub search_children {
    my ($pid, $kw) = @_;
    my $r = _post(ep('file_search'), {
        name     => $kw,
        parentId => ($pid // ''),
        page     => 0,
        pageSize => 100,
        fileTypes => [],
    });
    return () unless $r->{ok};
    return grep {
        (!defined $pid || !length $pid || !defined $_->{parentId} || $_->{parentId} eq $pid)
    } @{ $r->{data}{list} || [] };
}

# /GY/XX/LXT -> 目录 ID。网页 URL 里能直接读到 ID，但逐段解析更适合配置化的
# root（用户改 root 时不用同步维护映射表）。
# 注意历史配置的第一段 /GY 是旧中转层的挂载别名（光鸭账户挂在 /GY），它本身不是
# 光鸭里的目录，所以先看一眼根目录列表，不在里面就跳过这一段。
sub parent_of_path {
    my ($path) = @_;
    return $PARENT{$path} if exists $PARENT{$path};
    my @seg = grep { length } split m{/}, ($path // '');
    return undef unless @seg;
    my $pid = '';
    my %root = map { ($_->{fileName} // '') => 1 } list_dir('');
    shift @seg if !$root{ $seg[0] };
    return undef unless @seg;
    for my $s (@seg) {
        my $id = child_id($pid, $s);
        return undef unless defined $id;
        $pid = $id;
    }
    return $PARENT{$path} = $pid;
}

sub ensure_dir {
    my ($name, $pid) = @_;
    my $id = child_id($pid, $name);
    return $id if defined $id;
    # failIfNameExist：并发建同名目录时让服务端报冲突，而不是自动改名建出
    # "START-672(1)"（飞牛会扫出重复条目）。
    # 必须传 JSON 的 true，不能传 1——服务端按 Go 的 bool 反序列化，数字 1 会直接
    # 报 "Mismatch type bool with value number"，整次 create_dir 失败（2026-12-01 实测）。
    my $r = _post(ep('file_create'), { dirName => $name, parentId => ($pid // ''), failIfNameExist => JSON::PP::true });
    unless ($r->{ok}) {
        # 冲突说明别人刚建好（或搜索索引还没跟上），全量翻页确认一次再返回它的 id
        my $again = child_id_deep($pid, $name);
        return $again if defined $again;
        return undef;
    }
    my $fid = ($r->{data}{fileId} // '');
    return length $fid ? $fid : child_id($pid, $name);
}

# ---- 文件 -------------------------------------------------------------
sub move {
    my ($fids, $pid) = @_;
    return _post(ep('file_move'), { fileIds => [ @$fids ], parentId => ($pid // '') });
}

sub rename {
    my ($fid, $name) = @_;
    return _post(ep('file_rename'), { fileId => $fid, newName => $name });
}

sub file_info {
    my ($fid) = @_;
    my $r = _post(ep('file_info'), { fileId => $fid });
    return $r->{ok} ? $r->{data} : undef;
}

sub delete_file {
    my (@fids) = @_;
    return _post(ep('file_delete'), { fileIds => [ @fids ] });
}

sub task_status {
    my ($tid) = @_;
    my $r = _post(ep('task_status'), { taskId => $tid });
    return $r->{ok} ? ($r->{data}{status} // -1) : -1;
}

# ---- 离线任务 ---------------------------------------------------------
# resolve_res 预解析：把磁力/ed2k 的解析从 create_task 里挪出来（对照 OpenList
# 官方驱动 drivers/guangyapan/offline.go 的姿势：先 ResolveOfflineResource 再
# create_task）。create_task 内部要解析磁力，后端解析器间歇性 500（"服务器
# 内部错误，请稍后重试"）；resolve_res 走的是同一套解析后端，但无副作用，
# 在这里退避重试不会产生重复任务。解析命中后 create_task 直接用解析结果，
# 基本不再触发 500（2026-12-04 实测：resolve 对 ABF-403 磁力返回 infoHash/
# 正片名/fileSize/excludeIndices，成功后同 URL create_task 一次通过）。
# 返回 {ok=>1, url=>已解析url, resType, bt=>{hash,name,size,exclude}}
#      / {ok=>0, msg}
sub resolve_res {
    my ($url) = @_;
    my $r = _post(ep('resolve_res'), { url => $url });
    return { ok => 0, msg => ($r->{msg} // 'resolve failed') } unless $r->{ok};
    my $d = $r->{data} // {};
    my $b = $d->{btResInfo} // {};
    return {
        ok      => 1,
        url     => ($d->{url} // ''),
        resType => $d->{resType},
        bt      => scalar(keys %$b) ? {
            hash    => ($b->{infoHash} // ''),
            name    => ($b->{fileName} // ''),
            size    => ($b->{fileSize} // 0),
            exclude => ($b->{excludeIndices} // []),
        } : undef,
    };
}

# 旧版 resolve（ed2k 摘要）：resolve_res 已覆盖其能力，保留只为兼容旧探测脚本。
sub resolve {
    my ($url) = @_;
    my $r = _post(ep('resolve_res'), { url => $url });
    return undef unless $r->{ok};
    my $d = $r->{data} || {};
    my $e = $d->{emuleResInfo} || {};
    return { name => ($e->{fileName} // ''), size => ($e->{fileSize} // 0), hash => ($e->{emuleHash} // '') };
}

# parentId 决定落地目录：只带 url 会落到"来自：云添加"，指定目录必须带它
sub create_task {
    my ($url, $pid, $opt) = @_;
    $opt ||= {};
    my %b = (url => $url);
    $b{parentId} = $pid if defined $pid && length $pid;
    # 官方 skill 的 create_task 还带 resType / newName / fileIndexes：
    #   resType 0=直链 1=磁力 2=种子文件 3=ed2k（不传时服务端自己推断，实测可用）
    #   newName 直接指定落地名，可以省掉"先下成原名再 rename"那一步
    #   fileIndexes 只挑种子里要下的文件，避开 sample / 广告
    # 这里都做成可选，默认一个都不传（保持已验证的行为），需要时再打开。
    $b{resType} = $opt->{resType} if defined $opt->{resType};
    $b{newName} = $opt->{newName} if defined $opt->{newName} && length $opt->{newName};
    $b{fileIndexes} = $opt->{fileIndexes} if $opt->{fileIndexes} && @{ $opt->{fileIndexes} };
    my $r = _post(ep('create_task'), \%b);
    return { ok => 0, msg => $r->{msg} } unless $r->{ok};
    my $tid = ($r->{data}{taskId} // '');
    return { ok => 0, msg => 'no taskId in response' } unless length $tid;
    return { ok => 1, taskId => $tid };
}

# 临时故障识别：光鸭 5xx 的响应体带这些中文文案（HTTP 500 + JSON body），
# curl 断流/超时/非 JSON 响应也当临时故障。2026-12-03 批次日志里成串的
# "服务器内部错误，请稍后重试" 就是这一类。
my $TRANSIENT = qr/服务器内部错误|内部错误|请稍后重试|系统繁忙|non-json|timed? ?out/i;

sub transient_err {
    my ($r) = @_;
    return 0 unless $r && !$r->{ok};
    return 1 if ($r->{msg} // '') =~ $TRANSIENT;
    return 0;
}

# 提交离线任务的标准入口（磁力/ed2k 都走这里）：
#   1. resolve_res 预解析：临时错误时退避重试（2s/4s，最多 3 次）——解析
#      无副作用，重试不会产生重复任务；非临时错误（敏感内容等）不重试，
#      回退裸 url 让 create_task 走原有错误语义（CONTENT_BLOCK / quota）。
#   2. create_task：解析成功用解析结果 url；仍遇临时错误则整体重试一轮
#      （退避 5s）。临时错误累计两轮后交回上层，保持原有 failed/requeue 行为。
# 返回形状与 create_task 相同，上层（quota_err / CONTENT_BLOCK / set_state）零改动。
sub submit_task {
    my ($url, $pid, $opt) = @_;
    $opt ||= {};
    my $last;
    for my $outer (0 .. 1) {
        my $rs;
        for my $k (0 .. 2) {
            $rs = resolve_res($url);
            last if $rs->{ok};
            last unless transient_err($rs);
            sleep 2 * (2 ** $k) if $k < 2;
        }
        my $use = ($rs->{ok} && length ($rs->{url} // '')) ? $rs->{url} : $url;
        my $c = create_task($use, $pid, $opt);
        return $c unless transient_err($c);
        $last = $c;
        sleep 5 if $outer < 1;
    }
    return $last;
}

# 列表按时间倒序，新提交的任务在最前面；靠 cursor 翻页，找到即停。
# 页数默认给到 10（约 1000 条），因为一个批次往往要提交上千个。
sub find_task {
    my ($tid, $pages) = @_;
    my $found;
    list_tasks($pages // 10, sub {
        my ($l) = @_;
        ($found) = grep { ($_->{taskId} // '') eq $tid } @$l;
        return $found ? 1 : 0;
    });
    return $found;
}

sub delete_task {
    my (@tids) = @_;
    # deleteFile 显式给 false：只删光鸭侧的任务记录，绝不连带删已落盘的文件。
    # 不传的话是靠服务端默认值，哪天默认变了就是整批数据没了。
    # 必须是 JSON bool：传数字 0 会被 Go 反序列化拒掉，整个 body 报
    # "bind body failed: Syntax error at index 50: eof"（跟 create_dir 的
    # failIfNameExist 同一个坑，2026-12-02 实测）
    return _post(ep('delete_task'), { taskIds => [ @tids ], deleteFile => JSON::PP::false });
}

# ---- fs 操作层（路径语义 → 光鸭 fileId API） ----------------------------
# 统一的文件操作入口：接受「路径语义」调用（/GY/... 前缀），翻译成光鸭
# fileId API，返回统一形状的响应（{code,message,data:{content:[{name,size,type}]}}，
# type 1=目录 0=文件），调用点（verify/MIG/scrape/server/browse）保持同构。
#
# 错误语义（重要，verify 的缺失判定依赖 message）：
#   路径确实不存在        -> code 500, message 'object not found'
#   光鸭接口出错/解析失败 -> code 502, message 'guangyapan ...'
#   （502 不含 not found 字样，上层当临时故障处理，不会误标丢片）
#
# 页语义：page 从 1 起，per_page=0 表示全量。

# list_dir_all 的带错误版本：返回 (列表, undef) 或 (undef, 错误消息)。
# 兼容层靠它区分「空目录」（200）和「接口出错」（502）。
# 带错误版本：返回 (列表, undef) 或 (undef, 错误消息)。
# 高并发下光鸭 file_list 会静默截断（短页），不设防会把 1857 个目录列成几十个、
# 上层把「在」判成「缺」。所以：
#   1. 短页且没拿满 total -> 重试同页（最多 3 次，间隔 1s）
#   2. 拿完后 @all < total -> 报 incomplete（上层回 502，绝不回 500 缺失）
sub list_dir_all_ex {
    my ($pid, $max) = @_;
    $max //= 10000;
    my (@all, %seen, $total);
    for my $p (0 .. 100) {
        my ($l, $msg);
        for my $try (0 .. 2) {
            my $r = _post(ep('file_list'), { parentId => ($pid // ''), page => $p, pageSize => 100 });
            if ($r->{ok}) {
                $l = $r->{data}{list} || [];
                my $t = $r->{data}{total};
                $total = $t if defined $t && (!defined $total || $t > $total);
                $msg = '';
            } else {
                $l = undef;
                $msg = $r->{msg} // 'list error';
                sleep 1 if $try < 2;
            }
        }
        return (undef, $msg) unless defined $l;
        # 短页可疑：不是末页（没拿满 total）也不是空页 -> 当限流截断，重试后仍短则报错
        if (@$l && @$l < 100 && defined $total && $total > 0 && @all + @$l < $total) {
            return (undef, 'incomplete listing (short page ' . ($p + 1) . ')');
        }
        last unless @$l;
        push @all, grep { !$seen{ $_->{fileId} }++ } @$l;
        last if defined $total && $total > 0 && @all >= $total;
        last if @all >= $max;
    }
    return (undef, 'incomplete listing') if defined $total && $total > 0 && @all && @all < $total;
    return (\@all, undef);
}

my %PATHID;    # 规范化路径 -> fileId（只缓存成功解析；失败不缓存，重试可恢复）

# 写操作后整表失效：写少读多，简单可靠优先
sub _gy_pinval { %PATHID = (); %PARENT = (); return 1 }

sub _gy_ent {
    my ($k) = @_;
    my $dir = (($k->{resType} // 0) == 2) ? 1 : 0;
    return { name     => ($k->{fileName} // ''),
             size     => (($k->{fileSize} // 0) + 0),
             type     => $dir,
             is_dir   => $dir,
             id       => ($k->{fileId} // ''),
             modified => ($k->{utime} // 0) };
}

sub _gy_listdir_resp {
    my ($pid) = @_;
    my ($l, $err) = list_dir_all_ex($pid);
    return { code => 502, message => 'guangyapan list error: ' . $err } if defined $err;
    my @ent = map { _gy_ent($_) } @$l;
    return { code => 200, message => 'ok', data => { content => \@ent, total => scalar(@ent) } };
}

# 解析路径到 fileId。
#   返回 id 字符串 / ''（=根 /GY 或 /）/ 'MISSING'（父目录确认后确实不存在）
#   返回 undef = 光鸭接口出错或解析链路失败（调用方回 502）
sub _gy_path_id {
    my ($path) = @_;
    $path = '/' unless defined $path && length $path;
    $path =~ s{/+\z}{};
    $path ||= '/';
    return ''  if $path eq '/' || $path =~ m{^/GY/?\z};   # 根 / 历史挂载别名（老路径兼容）
    return $PATHID{$path} if exists $PATHID{$path};
    my $id = parent_of_path($path);
    return $PATHID{$path} = $id if defined $id && length $id;
    # 解析失败：用父目录全量翻页做权威确认，区分「真不存在」和「接口出错」
    my ($pp, $leaf) = $path =~ m{^(.*)/([^/]+)$};
    return undef unless defined $pp && length $leaf;
    my $ppid = _gy_path_id($pp);
    return 'MISSING' if $ppid eq 'MISSING';
    return undef unless defined $ppid;
    my ($l, $err) = list_dir_all_ex($ppid);
    return undef if defined $err;
    my ($hit) = grep { ($_->{fileName} // '') eq $leaf } @$l;
    return 'MISSING' unless $hit;
    return $PATHID{$path} = ($hit->{fileId} // '');
}

sub _gy_resolve_parent {
    my ($path) = @_;
    $path = '' unless defined $path;
    $path =~ s{/+\z}{} if length $path;
    my ($pp, $leaf) = $path =~ m{^(.*)/([^/]+)$};
    return (undef, undef, $path) unless defined $leaf && length $leaf;
    my $ppid = _gy_path_id($pp);
    return ($ppid, $leaf, $pp);
}

sub fs_op {
    my ($op, $b) = @_;
    $b ||= {};
    my $path = $b->{path} // '';

    if ($op eq 'list') {
        my @ent;
        if (!length $path || $path eq '/') {
            @ent = ({ name => 'GY', size => 0, type => 1, is_dir => 1, id => '', modified => 0 });
        } else {
            my $pid = _gy_path_id($path);
            return { code => 500, message => 'object not found' } if $pid eq 'MISSING';
            return { code => 502, message => 'guangyapan resolve failed' } unless defined $pid;
            my $r = _gy_listdir_resp($pid);
            return $r unless $r->{code} == 200;
            @ent = @{ $r->{data}{content} };
        }
        my $per = ($b->{per_page} // 0) + 0;
        my $pg  = ($b->{page} // 1) + 0;
        $pg = 1 if $pg < 1;
        my $total = scalar @ent;
        if ($per > 0 && $total > 0) {
            my $s = ($pg - 1) * $per;
            if ($s >= $total) { @ent = () }
            else {
                my $e = $s + $per - 1 > $total - 1 ? $total - 1 : $s + $per - 1;
                @ent = @ent[$s .. $e];
            }
        }
        return { code => 200, message => 'ok', data => { content => \@ent, total => $total } };
    }

    if ($op eq 'get') {
        if (!length $path || $path eq '/') {
            return { code => 200, message => 'ok', data => { name => '/', is_dir => 1, type => 1, size => 0, files => [ { name => 'GY', size => 0, type => 1 } ] } };
        }
        $path =~ s{/+\z}{};
        if ($path =~ m{^/GY/?\z} || $path eq '/GY') {
            return { code => 200, message => 'ok', data => { name => 'GY', is_dir => 1, type => 1, size => 0, files => [] } };
        }
        my $pid = _gy_path_id($path);
        return { code => 500, message => 'object not found' } if $pid eq 'MISSING';
        return { code => 502, message => 'guangyapan resolve failed' } unless defined $pid;
        my ($ppid, $leaf) = _gy_resolve_parent($path);
        return { code => 500, message => 'object not found' } if defined $ppid && $ppid eq 'MISSING';
        return { code => 502, message => 'guangyapan resolve failed' } unless defined $ppid;
        my ($l, $err) = list_dir_all_ex($ppid);
        return { code => 502, message => 'guangyapan list error: ' . $err } if defined $err;
        my ($hit) = grep { ($_->{fileName} // '') eq $leaf } @$l;
        return { code => 500, message => 'object not found' } unless $hit;
        my $e = _gy_ent($hit);
        if ($e->{type} == 1) {
            my $r = _gy_listdir_resp($hit->{fileId});
            $e->{files} = $r->{code} == 200 ? $r->{data}{content} : [];
        } else {
            $e->{files} = [];
        }
        return { code => 200, message => 'ok', data => $e };
    }

    if ($op eq 'mkdir') {
        my ($ppid, $leaf) = _gy_resolve_parent($path);
        return { code => 502, message => 'guangyapan mkdir: bad path' } unless defined $leaf;
        return { code => 500, message => 'object not found' } if defined $ppid && $ppid eq 'MISSING';
        return { code => 502, message => 'guangyapan resolve failed' } unless defined $ppid;
        my $id = ensure_dir($leaf, $ppid);
        return { code => 502, message => 'guangyapan mkdir failed' } unless defined $id;
        return { code => 200, message => 'ok', data => { fileId => $id, is_dir => 1, type => 1 } };
    }

    if ($op eq 'remove') {
        my $dir = $b->{dir} // $path;
        my $pid = _gy_path_id($dir);
        return { code => 500, message => 'object not found' } if $pid eq 'MISSING';
        return { code => 502, message => 'guangyapan resolve failed' } unless defined $pid;
        for my $n (@{ $b->{names} || [] }) {
            my $cid = child_id($pid, $n);
            next unless defined $cid;
            my $r = delete_file($cid);
            return { code => 502, message => 'guangyapan delete failed: ' . ($r->{msg} // '?') } unless $r->{ok};
        }
        _gy_pinval();
        return { code => 200, message => 'ok', data => {} };
    }

    if ($op eq 'move') {
        my ($sp, $dp) = (_gy_path_id($b->{src_dir} // ''), _gy_path_id($b->{dst_dir} // ''));
        return { code => 500, message => 'object not found' } if ($sp // '') eq 'MISSING' || ($dp // '') eq 'MISSING';
        return { code => 502, message => 'guangyapan resolve failed' } unless defined $sp && defined $dp;
        my @fids;
        for my $n (@{ $b->{names} || [] }) {
            my $cid = child_id($sp, $n);
            return { code => 500, message => 'object not found: ' . $n } unless defined $cid;
            push @fids, $cid;
        }
        return { code => 200, message => 'ok', data => {} } unless @fids;
        my $r = move(\@fids, $dp);
        return { code => 502, message => 'guangyapan move failed: ' . ($r->{msg} // '?') } unless $r->{ok};
        _gy_pinval();
        return { code => 200, message => 'ok', data => { taskId => ($r->{data}{taskId} // '') } };
    }

    if ($op eq 'rename') {
        my $pid = _gy_path_id($path);
        return { code => 500, message => 'object not found' } if $pid eq 'MISSING';
        return { code => 502, message => 'guangyapan resolve failed' } unless defined $pid;
        my $r = GY::rename($pid, ($b->{name} // ''));
        return { code => 502, message => 'guangyapan rename failed: ' . ($r->{msg} // '?') } unless $r->{ok};
        _gy_pinval();
        return { code => 200, message => 'ok', data => {} };
    }

    return { code => 502, message => "guangyapan fs: unsupported op $op" };
}
1;
