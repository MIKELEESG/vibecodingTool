#Requires -Version 5.1
<#
.SYNOPSIS
    团队 Git 环境一键部署脚本（Windows）

.DESCRIPTION
    一条命令把新电脑的 Git 环境配到位：
      1. 检测 / 自动安装 Git
      2. 写入团队统一的 .gitconfig（姓名、邮箱、中文不乱码、换行符、常用别名）
      3. 生成 SSH 密钥（ed25519）
      4. 启动 ssh-agent 并挂载密钥
      5. 把公钥复制到剪贴板，方便直接粘到 GitLab
      6. 测试公司 GitLab 的 SSH 连通性

.PARAMETER UserName
    git 提交里显示的姓名，例如 "张三"

.PARAMETER UserEmail
    公司邮箱，例如 "zhangsan@company.com"

.PARAMETER GitLabHost
    GitLab 主机名，例如 "gitlab.company.com"（不要带 https:// 和项目路径）

.EXAMPLE
    .\install.ps1 -UserName 张三 -UserEmail zhangsan@company.com -GitLabHost gitlab.company.com

.EXAMPLE
    # 什么都不带，脚本会一步步问
    .\install.ps1
#>
[CmdletBinding()]
param(
    [string]$UserName,
    [string]$UserEmail,
    [string]$GitLabHost,
    [string]$DefaultBranch = 'main',
    [switch]$NoSshKey,
    [switch]$NoAgent,
    [switch]$Quiet
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------- 输出工具
function Write-Step {
    param([int]$No, [string]$Text)
    Write-Host ''
    Write-Host ('[{0}] {1}' -f $No, $Text) -ForegroundColor Cyan
}
function Write-Ok   { param([string]$t) Write-Host ('     [OK] ' + $t) -ForegroundColor Green }
function Write-Warn { param([string]$t) Write-Host ('     [!!] ' + $t) -ForegroundColor Yellow }
function Write-Err  { param([string]$t) Write-Host ('     [XX] ' + $t) -ForegroundColor Red }
function Write-Info { param([string]$t) Write-Host ('          ' + $t) -ForegroundColor Gray }

function Read-Required {
    param([string]$Prompt, [string]$Default = '')
    while ($true) {
        if ($Default) {
            $v = Read-Host ("{0}（回车用 {1}）" -f $Prompt, $Default)
        } else {
            $v = Read-Host $Prompt
        }
        if ([string]::IsNullOrWhiteSpace($v) -and $Default) { return $Default }
        if (-not [string]::IsNullOrWhiteSpace($v)) { return $v.Trim() }
        Write-Warn '这一项不能空，重新填一下'
    }
}

function Get-GitExe {
    $c = Get-Command git -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $candidates = @(
        (Join-Path $env:ProgramFiles 'Git\cmd\git.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Git\cmd\git.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Git\cmd\git.exe')
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}

function Update-SessionPath {
    $m = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $u = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = ($m, $u, $env:Path | Where-Object { $_ }) -join ';'
}

# ================================================================ 开场
Write-Host ''
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Host '        团队 Git 环境一键部署' -ForegroundColor White
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Info ('计算机：' + $env:COMPUTERNAME)
Write-Info ('当前用户：' + $env:USERNAME)

# ================================================================ 1. Git
Write-Step 1 '检测 Git'
$gitPath = Get-GitExe
if ($gitPath) {
    $ver = (& $gitPath --version) -join ''
    Write-Ok ('已安装：' + $ver)
    Write-Info $gitPath
} else {
    Write-Warn '没检测到 Git，准备自动安装'
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        Write-Info '正在通过 winget 安装 Git.Git，可能要一两分钟…'
        & winget install --id Git.Git -e --source winget `
            --accept-package-agreements --accept-source-agreements --silent 2>&1 |
            ForEach-Object { Write-Host ('         ' + $_) -ForegroundColor DarkGray }
        Update-SessionPath
        $gitPath = Get-GitExe
    }
    if (-not $gitPath) {
        Write-Err '自动安装没成功，需要手动装一下'
        Write-Info '下载地址：https://git-scm.com/download/win'
        Write-Info '（国内可用镜像：https://mirrors.tuna.tsinghua.edu.cn/github-release/git-for-windows/）'
        Write-Info '装完后重新运行本脚本即可。'
        if (-not $Quiet) { Read-Host '按回车退出' | Out-Null }
        exit 1
    }
    Write-Ok ('安装完成：' + ((& $gitPath --version) -join ''))
}

# 统一把 git 目录补进当前会话 PATH，后面面板也能用
$gitCmdDir = Split-Path $gitPath -Parent
if ($env:Path -notlike "*$gitCmdDir*") { $env:Path = "$gitCmdDir;$env:Path" }

# ================================================================ 2. 身份信息
Write-Step 2 '配置提交身份'
if (-not $UserName)  { $UserName  = Read-Required '你的姓名（会显示在提交记录里）' }
if (-not $UserEmail) { $UserEmail = Read-Required '你的公司邮箱（对应 GitLab 账号）' }
if ($UserEmail -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
    Write-Warn ('邮箱格式看着不太对：' + $UserEmail)
    if (-not $Quiet) {
        $go = Read-Host '继续吗？(y/n)'
        if ($go -notmatch '^[yY]') { Write-Err '已取消'; exit 1 }
    }
}
if (-not $GitLabHost) {
    $GitLabHost = Read-Required '公司 GitLab 主机名（如 gitlab.company.com）' 'gitlab.company.com'
}
$GitLabHost = $GitLabHost -replace '^(https?://)', '' -replace '/.*$', ''

# ================================================================ 3. 写 gitconfig
Write-Step 3 '写入全局配置'
$configs = [ordered]@{
    'user.name'              = $UserName
    'user.email'             = $UserEmail
    'init.defaultBranch'     = $DefaultBranch
    'core.quotepath'         = 'false'      # 中文路径不转义成 \344\275\240
    'core.autocrlf'          = 'true'       # Windows 换行符统一
    'core.safecrlf'          = 'false'
    'core.ignorecase'        = 'false'
    'core.editor'            = 'notepad'
    'i18n.commitEncoding'    = 'utf-8'
    'i18n.logOutputEncoding' = 'utf-8'
    'gui.encoding'           = 'utf-8'
    'credential.helper'      = 'manager'
    'pull.rebase'            = 'true'
    'rebase.autoStash'       = 'true'
    'fetch.prune'            = 'true'
    'push.default'           = 'simple'
    'diff.algorithm'         = 'histogram'
    'help.autocorrect'       = '1'
    # ---- 常用别名：把高频命令缩短 ----
    'alias.st'               = 'status -sb'
    'alias.lg'               = 'log --oneline --graph --decorate -20'
    'alias.co'               = 'checkout'
    'alias.br'               = 'branch'
    'alias.last'             = 'log -1 HEAD --stat'
    'alias.unstage'          = 'reset HEAD --'
    'alias.uncommit'         = 'reset --soft HEAD~1'
}

$changed = 0
foreach ($k in $configs.Keys) {
    $old = & $gitPath config --global --get $k 2>$null
    $new = [string]$configs[$k]
    if ($old -ne $new) {
        & $gitPath config --global $k $new
        $changed++
        Write-Info ('设置 ' + $k + ' = ' + $new)
    }
}
Write-Ok ('全局配置已就绪（本次更新 ' + $changed + ' 项）')

# ================================================================ 4. SSH 密钥
$keyPath = Join-Path (Join-Path $env:USERPROFILE '.ssh') 'id_ed25519'
if ($NoSshKey) {
    Write-Step 4 'SSH 密钥（已跳过）'
    Write-Warn '按参数要求跳过密钥生成'
} else {
    Write-Step 4 '准备 SSH 密钥'
    $sshDir = Split-Path $keyPath -Parent
    if (-not (Test-Path -LiteralPath $sshDir)) {
        New-Item -ItemType Directory -Path $sshDir -Force | Out-Null
    }

    if (Test-Path -LiteralPath $keyPath) {
        Write-Ok '已有密钥，直接复用'
        Write-Info $keyPath
    } else {
        $sshKeygen = Get-Command ssh-keygen -ErrorAction SilentlyContinue
        if (-not $sshKeygen) {
            Write-Err '系统没有 ssh-keygen，请确认 OpenSSH 客户端已启用'
            Write-Info '设置 → 应用 → 可选功能 → 添加功能 → OpenSSH 客户端'
        } else {
            Write-Info '正在生成 ed25519 密钥（空口令，方便自动推送）…'
            & $sshKeygen.Source -t ed25519 -C $UserEmail -f $keyPath -N '""' -q
            if (Test-Path -LiteralPath $keyPath) {
                Write-Ok '密钥已生成'
                Write-Info '私钥：' + $keyPath
                Write-Info '公钥：' + $keyPath + '.pub'
            } else {
                Write-Err '生成失败，检查一下 .ssh 目录权限'
            }
        }
    }
}

# ================================================================ 5. ssh-agent
if ($NoAgent) {
    Write-Step 5 'ssh-agent（已跳过）'
} else {
    Write-Step 5 '启动 ssh-agent'
    $svc = Get-Service ssh-agent -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Warn '系统里没有 ssh-agent 服务，跳过（用 HTTPS + 凭据管理器也能work）'
    } else {
        try {
            if ($svc.StartType -ne 'Automatic') {
                Set-Service ssh-agent -StartupType Automatic -ErrorAction Stop
                Write-Ok '已设为开机自启'
            }
            if ($svc.Status -ne 'Running') {
                Start-Service ssh-agent -ErrorAction Stop
                Write-Ok '服务已启动'
            } else {
                Write-Ok '服务已在运行'
            }
            if (Test-Path -LiteralPath $keyPath) {
                & ssh-add $keyPath 2>$null
                if ($LASTEXITCODE -eq 0) { Write-Ok '密钥已加载到 agent' }
                else { Write-Warn '密钥加载失败，稍后手动执行：ssh-add "' + $keyPath + '"' }
            }
        } catch {
            Write-Warn '需要管理员权限才能启动服务'
            Write-Info '可以用管理员身份重跑一次，或者忽略（每次推送会问一次口令）'
        }
    }
}

# ================================================================ 6. 公钥 + 连通测试
Write-Step 6 '上传公钥到 GitLab'
if ((Test-Path -LiteralPath ($keyPath + '.pub')) -and -not $NoSshKey) {
    $pub = (Get-Content -LiteralPath ($keyPath + '.pub') -Raw).Trim()
    Write-Host ''
    Write-Host '  下面这行公钥已经复制到剪贴板了：' -ForegroundColor White
    Write-Host ('  ' + $pub) -ForegroundColor DarkGray
    Write-Host ''
    try { Set-Clipboard -Value $pub } catch { }
    Write-Host '  操作步骤：' -ForegroundColor White
    Write-Host ('    1. 打开 https://' + $GitLabHost) -ForegroundColor Gray
    Write-Host '    2. 右上角头像 → Preferences（偏好设置）→ SSH Keys' -ForegroundColor Gray
    Write-Host '    3. Ctrl+V 粘贴 → 起个名字（比如 我的电脑）→ Add key' -ForegroundColor Gray
    Write-Host ''

    if (-not $Quiet) {
        Read-Host '  贴好之后按回车，我来测一下通不通' | Out-Null
    }

    Write-Host ('  测试 ssh -T git@' + $GitLabHost + ' …') -ForegroundColor White
    $test = & ssh -T -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 ("git@" + $GitLabHost) 2>&1
    $testText = ($test | Out-String)
    if ($testText -match 'Welcome to GitLab') {
        Write-Ok '连通成功，身份验证通过'
    } elseif ($testText -match 'Permission denied|publickey') {
        Write-Warn '连上了但密钥没被认可，多半是公钥还没加成功'
        Write-Info '把上面的公钥再贴一次，确认加的是 SSH Keys 不是 GPG Keys'
    } elseif ($testText -match 'Could not resolve|timed out|Connection refused') {
        Write-Warn ('连不上 ' + $GitLabHost + '，检查网络 / VPN / 主机名拼写')
    } else {
        Write-Info ('返回信息：' + $testText.Trim())
    }
} else {
    Write-Warn '没有公钥可上传，跳过'
}

# ================================================================ 7. 同步团队配置
Write-Step 7 '同步团队面板配置'
$teamCfg = Join-Path $PSScriptRoot 'team-config.json'
try {
    if (Test-Path -LiteralPath $teamCfg) {
        $cfg = Get-Content -LiteralPath $teamCfg -Raw -Encoding UTF8 | ConvertFrom-Json
    } else {
        $cfg = [pscustomobject]@{}
    }
    if ($cfg.PSObject.Properties.Name -contains 'gitlabHost') { $cfg.gitlabHost = $GitLabHost }
    else { $cfg | Add-Member -MemberType NoteProperty -Name 'gitlabHost' -Value $GitLabHost }
    if (-not ($cfg.PSObject.Properties.Name -contains 'defaultBranch')) {
        $cfg | Add-Member -MemberType NoteProperty -Name 'defaultBranch' -Value $DefaultBranch
    }
    ($cfg | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $teamCfg -Encoding UTF8
    Write-Ok ('已更新 ' + $teamCfg)
} catch {
    Write-Warn ('团队配置写入失败：' + $_.Exception.Message)
}

# ================================================================ 收尾
Write-Host ''
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Host '  部署完成，可以用了' -ForegroundColor Green
Write-Host '==============================================' -ForegroundColor DarkCyan
Write-Info '身份：' + $UserName + ' <' + $UserEmail + '>'
Write-Info 'GitLab：' + $GitLabHost
Write-Info '常用别名：git st / git lg / git uncommit / git unstage'
Write-Host ''
Write-Info '下一步：双击「启动Git面板.bat」把面板打开'
Write-Host ''
if (-not $Quiet) { Read-Host '按回车退出' | Out-Null }
