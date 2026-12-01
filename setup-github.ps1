#Requires -Version 5.1
<#
.SYNOPSIS
    在公司机器上配一套独立的 GitHub 身份，和公司 GitLab 彻底分开

.DESCRIPTION
    做的事：
      1. 给 GitHub 单独生成一把 SSH 密钥（不动公司那把）
      2. 写 ~/.ssh/config，按 Host 指定用哪把钥匙
      3. 写 ~/.gitconfig-github（个人姓名 + 个人邮箱）
      4. 在 ~/.gitconfig 里加 includeIf，让 D:\github\ 下的仓库自动用个人身份
      5. 把公钥复制到剪贴板，并打开 GitHub 添加页面
      6. 测试 SSH 连通性

    所有改动都带标记块，重复运行只会更新自己那一段，不会碰你原有的配置。
    改动前会自动备份。

.PARAMETER GitHubUser
    GitHub 用户名

.PARAMETER Email
    个人邮箱（GitHub 上绑定的那个）

.PARAMETER PersonalRoot
    个人代码根目录，默认 D:\github

.PARAMETER DryRun
    只演示要改什么，不落盘

.EXAMPLE
    .\setup-github.ps1 -DryRun

.EXAMPLE
    .\setup-github.ps1 -GitHubUser zhangsan -Email zhangsan@qq.com -PersonalRoot D:\github
#>
[CmdletBinding()]
param(
    [string]$GitHubUser,
    [string]$Email,
    [string]$PersonalRoot = 'D:\github',
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------- 输出
function Write-Step { param([int]$No, [string]$Text) Write-Host ''; Write-Host ('[{0}] {1}' -f $No, $Text) -ForegroundColor Cyan }
function Write-Ok   { param([string]$t) Write-Host ('     [OK] ' + $t) -ForegroundColor Green }
function Write-Warn { param([string]$t) Write-Host ('     [!!] ' + $t) -ForegroundColor Yellow }
function Write-Err  { param([string]$t) Write-Host ('     [XX] ' + $t) -ForegroundColor Red }
function Write-Info { param([string]$t) Write-Host ('          ' + $t) -ForegroundColor Gray }

function Read-Required {
    param([string]$Prompt, [string]$Default = '')
    while ($true) {
        if ($Default) { $v = Read-Host ("{0}（回车用 {1}）" -f $Prompt, $Default) }
        else { $v = Read-Host $Prompt }
        if ([string]::IsNullOrWhiteSpace($v) -and $Default) { return $Default }
        if (-not [string]::IsNullOrWhiteSpace($v)) { return $v.Trim() }
        Write-Warn '不能留空，重新填一下'
    }
}

# ---------------------------------------------------------------- 路径
$HomeDir        = $env:USERPROFILE
$SshDir         = Join-Path $HomeDir '.ssh'
$SshConfig      = Join-Path $SshDir 'config'
$GitConfig      = Join-Path $HomeDir '.gitconfig'
$GitConfigGh    = Join-Path $HomeDir '.gitconfig-github'
$GhKey          = Join-Path $SshDir 'id_ed25519_github'
$CompanyKey     = Join-Path $SshDir 'id_ed25519'

# 公司 GitLab 地址：优先读面板的 team-config.json
$CompanyHost = 'gitlab.example.com'
$TeamCfg = Join-Path $PSScriptRoot 'team-config.json'
if (Test-Path -LiteralPath $TeamCfg) {
    try {
        $tc = Get-Content -LiteralPath $TeamCfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($tc.gitlabHost) { $CompanyHost = [string]$tc.gitlabHost }
    } catch { }
}

$MarkBegin = '# >>> GitPanel 自动管理块：改动会被覆盖，请勿手改 >>>'
$MarkEnd   = '# <<< GitPanel 自动管理块 <<<'

# ---------------------------------------------------------------- 通用：写管理块
function Update-ManagedBlock {
    param(
        [string]$Path,
        [string]$Content,
        [string]$BeginMark,
        [string]$EndMark
    )
    $existing = ''
    if (Test-Path -LiteralPath $Path) {
        $existing = [System.IO.File]::ReadAllText($Path)
    }

    $block = $BeginMark + "`n" + $Content.TrimEnd() + "`n" + $EndMark

    $startAt = $existing.IndexOf($BeginMark)
    $endAt = $existing.IndexOf($EndMark)
    if ($startAt -ge 0 -and $endAt -gt $startAt) {
        # 用纯字符串拼接替换，别用正则（避免 $ 被当成替换变量）
        $tail = $existing.Substring($endAt + $EndMark.Length)
        $newText = $existing.Substring(0, $startAt) + $block + $tail
        $action = '更新已有管理块'
    } else {
        $sep = ''
        if ($existing.Trim().Length -gt 0) {
            $sep = if ($existing.EndsWith("`n")) { "`n" } else { "`n`n" }
        }
        $newText = $existing + $sep + $block + "`n"
        $action = '追加管理块'
    }

    if ($DryRun) {
        Write-Info ('[DryRun] 将' + $action + '：' + $Path)
        Write-Host $block -ForegroundColor DarkGray
        return
    }

    if (Test-Path -LiteralPath $Path) {
        $bak = $Path + '.bak-' + (Get-Date -Format 'yyyyMMddHHmmss')
        Copy-Item -LiteralPath $Path -Destination $bak -Force
        Write-Info ('已备份：' + $bak)
    } else {
        $parent = Split-Path $Path -Parent
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    }

    [System.IO.File]::WriteAllText($Path, $newText, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ($action + '，' + $Path)
}

# ================================================================ 开场
Write-Host ''
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Host '      GitHub 身份隔离配置（与公司 GitLab 分开）' -ForegroundColor White
Write-Host '==============================================' -ForegroundColor DarkCyan
if ($DryRun) { Write-Host '  演示模式：只显示将做的改动，不会真正写入' -ForegroundColor Yellow }

# ================================================================ 1. 参数
Write-Step 1 '收集信息'
if (-not $GitHubUser) { $GitHubUser = Read-Required 'GitHub 用户名' }
if (-not $Email)      { $Email = Read-Required '个人邮箱（GitHub 上绑定的）' }
if ($Email -match '@gt\.cn$') {
    Write-Err '这个邮箱看着是公司邮箱。个人 GitHub 请用个人邮箱，否则提交记录会带公司信息。'
    if (-not $DryRun) { Read-Host '按回车退出' | Out-Null }
    return
}
$PersonalRoot = $PersonalRoot.TrimEnd('\', '/')
Write-Info ('GitHub 用户：' + $GitHubUser)
Write-Info ('个人邮箱：' + $Email)
Write-Info ('个人代码目录：' + $PersonalRoot)
Write-Info ('公司 GitLab：' + $CompanyHost)

# gitdir 匹配用正斜杠，且必须以 / 结尾
$gitdirPattern = ($PersonalRoot -replace '\\', '/') + '/'
if ($PersonalRoot -match '[^\x00-\x7F]') {
    Write-Warn '个人目录里有中文，git 的 gitdir 匹配对非 ASCII 路径支持一般，建议换成纯英文路径'
}

# ================================================================ 2. GitHub 密钥
Write-Step 2 '准备 GitHub 专用密钥'
if (Test-Path -LiteralPath $GhKey) {
    Write-Ok '已存在 id_ed25519_github，直接复用'
} elseif ($DryRun) {
    Write-Info ('[DryRun] 将生成：' + $GhKey)
} else {
    if (-not (Test-Path -LiteralPath $SshDir)) { New-Item -ItemType Directory -Path $SshDir -Force | Out-Null }
    $keygen = Get-Command ssh-keygen -ErrorAction SilentlyContinue
    if (-not $keygen) {
        Write-Err '系统没有 ssh-keygen，先启用 OpenSSH 客户端'
        return
    }
    & $keygen.Source -t ed25519 -C $Email -f $GhKey -N '""' -q
    if (Test-Path -LiteralPath $GhKey) { Write-Ok ('已生成：' + $GhKey) }
    else { Write-Err '密钥生成失败'; return }
}

# ================================================================ 3. ssh config
Write-Step 3 '配置 ~/.ssh/config（按域名分钥匙）'
$companyKeyExists = Test-Path -LiteralPath $CompanyKey
if (-not $companyKeyExists) { Write-Warn '没找到公司密钥 id_ed25519，先跑一次「部署环境.bat」' }

$sshBlock = @"
Host $CompanyHost
    HostName $CompanyHost
    User git
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes

Host github.com
    HostName github.com
    User git
    IdentityFile ~/.ssh/id_ed25519_github
    IdentitiesOnly yes
"@
Update-ManagedBlock -Path $SshConfig -Content $sshBlock -BeginMark $MarkBegin -EndMark $MarkEnd

# ================================================================ 4. 个人 git 身份
Write-Step 4 '写入个人身份文件 ~/.gitconfig-github'
$ghIdentity = @"
[user]
	name = $GitHubUser
	email = $Email
[core]
	autocrlf = true
	quotepath = false
[push]
	default = simple
"@
if ($DryRun) {
    Write-Info ('[DryRun] 将写入：' + $GitConfigGh)
    Write-Host $ghIdentity -ForegroundColor DarkGray
} else {
    [System.IO.File]::WriteAllText($GitConfigGh, $ghIdentity, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ('已写入：' + $GitConfigGh)
}

# ================================================================ 5. includeIf 挂钩
Write-Step 5 '让个人目录自动切换身份'
$gitBlock = @"
[includeIf "gitdir/i:$gitdirPattern"]
	path = ~/.gitconfig-github
"@
Update-ManagedBlock -Path $GitConfig -Content $gitBlock -BeginMark $MarkBegin -EndMark $MarkEnd

# ================================================================ 6. 建目录
Write-Step 6 '准备个人代码目录'
if (Test-Path -LiteralPath $PersonalRoot) {
    Write-Ok ('已存在：' + $PersonalRoot)
} elseif ($DryRun) {
    Write-Info ('[DryRun] 将创建：' + $PersonalRoot)
} else {
    try {
        New-Item -ItemType Directory -Path $PersonalRoot -Force | Out-Null
        Write-Ok ('已创建：' + $PersonalRoot)
    } catch { Write-Warn ('创建失败：' + $_.Exception.Message) }
}

# ================================================================ 7. 公钥
Write-Step 7 '把公钥加到 GitHub'
$pubPath = $GhKey + '.pub'
if (Test-Path -LiteralPath $pubPath) {
    $pub = (Get-Content -LiteralPath $pubPath -Raw).Trim()
    Write-Host ''
    Write-Host '  公钥已复制到剪贴板：' -ForegroundColor White
    Write-Host ('  ' + $pub) -ForegroundColor DarkGray
    if (-not $DryRun) { try { Set-Clipboard -Value $pub } catch { } }
    Write-Host ''
    Write-Host '  步骤：' -ForegroundColor White
    Write-Host '    1. 打开 https://github.com/settings/ssh/new' -ForegroundColor Gray
    Write-Host '    2. Title 随便写（比如 公司电脑）' -ForegroundColor Gray
    Write-Host '    3. Key 里 Ctrl+V 粘贴，点 Add SSH key' -ForegroundColor Gray
    Write-Host ''
    if (-not $DryRun) {
        $open = Read-Host '  要我直接帮你打开那个页面吗？(y/n)'
        if ($open -match '^[yY]') { Start-Process 'https://github.com/settings/ssh/new' }
        Read-Host '  加好后按回车，我测一下连通性' | Out-Null
    }
} else {
    Write-Warn '还没有公钥文件，跳过'
}

# ================================================================ 8. 验证
Write-Step 8 '验证连通性'
if ($DryRun) {
    Write-Info '[DryRun] 跳过实际连接'
} else {
    Write-Info ('测试 ssh -T git@github.com …')
    $out = & ssh -T -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=12 git@github.com 2>&1
    $txt = ($out | Out-String).Trim()
    if ($txt -match 'successfully authenticated') {
        Write-Ok ('GitHub 连通：' + ($txt -split "`n")[0])
    } elseif ($txt -match 'Permission denied|publickey') {
        Write-Warn '连上了但密钥没被认可，公钥八成没加成功'
        Write-Info '再贴一次，确认加在 SSH keys 而不是 GPG keys'
    } elseif ($txt -match 'Could not resolve|timed out|Connection refused|Operation timed out') {
        Write-Warn '连不上 github.com，公司网络可能挡了'
        Write-Info '有代理的话执行：git config --global http.https://github.com.proxy http://127.0.0.1:你的端口'
        Write-Info 'SSH 走代理要在 ~/.ssh/config 里给 github.com 加 ProxyCommand'
    } else {
        Write-Info ('返回：' + $txt)
    }

    Write-Host ''
    Write-Info '验证目录隔离是否生效：'
    Push-Location $PersonalRoot
    try {
        $n = & git config user.name 2>$null
        $e = & git config user.email 2>$null
        if ($e -eq $Email) { Write-Ok ('个人目录内身份 = ' + $n + ' <' + $e + '>') }
        elseif (-not $e) { Write-Warn '个人目录还不在 git 仓库里，进仓库后才能看到身份（正常）' }
        else { Write-Warn ('个人目录内身份仍是 ' + $e + '，检查 includeIf 是否生效') }
    } catch { }
    Pop-Location

    Push-Location 'D:\'
    try {
        $ce = & git config user.email 2>$null
        Write-Info ('公司区域（D:\）身份 = ' + $ce)
    } catch { }
    Pop-Location
}

# ================================================================ 收尾
Write-Host ''
Write-Host '==============================================' -ForegroundColor DarkCyan
if ($DryRun) { Write-Host '  演示结束（没有写入任何文件）' -ForegroundColor Yellow }
else { Write-Host '  配置完成' -ForegroundColor Green }
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Info ('公司仓库：' + $PersonalRoot + ' 以外，用公司邮箱')
Write-Info ('个人仓库：' + $PersonalRoot + ' 之下，用个人邮箱')
Write-Host ''
Write-Info '别忘了在公司仓库里点一次面板的【防误推钩子】，加一道硬拦截'
Write-Host ''
if (-not $DryRun) { Read-Host '按回车退出' | Out-Null }
