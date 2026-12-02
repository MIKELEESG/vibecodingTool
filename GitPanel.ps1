#Requires -Version 5.1
<#
.SYNOPSIS
    Git 可视化面板 —— 把日常 git 命令变成按钮

.DESCRIPTION
    选一个仓库，剩下的用点：拉取、提交、推送、切分支、看日志、撤销、暂存…
    所有操作走的是标准 git 命令，出问题能直接对着输出排查。

.PARAMETER RepoPath
    启动时直接打开这个仓库

.PARAMETER SelfTest
    不开界面，只做自检（查 git、跑一次异步引擎）
#>
[CmdletBinding()]
param(
    [string]$RepoPath,
    [switch]$SelfTest,
    [switch]$OpenClone
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# 这两个环境变量很关键：
#   GIT_PAGER=cat          —— 别让 git log 调起 less 把界面卡死
#   GIT_TERMINAL_PROMPT=0  —— 没有控制台可交互，缺凭据就立刻报错而不是干等
$env:GIT_PAGER = 'cat'
$env:GIT_TERMINAL_PROMPT = '0'

$script:AppName = 'Git 面板'
$script:ConfigPath = Join-Path $PSScriptRoot 'team-config.json'
$script:StatePath = Join-Path (Join-Path $env:APPDATA 'GitPanel') 'state.json'

# ==================================================================
#  一、基础工具
# ==================================================================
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

$script:GitExe = Get-GitExe

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

# 团队统一配置
$script:Config = Read-JsonFile $script:ConfigPath
if (-not $script:Config) { $script:Config = [pscustomobject]@{} }
function Get-Cfg {
    param([string]$Name, $Default)
    if ($script:Config.PSObject.Properties.Name -contains $Name) {
        $v = $script:Config.$Name
        if ($null -ne $v -and "$v" -ne '') { return $v }
    }
    return $Default
}

$script:GitLabHost = Get-Cfg 'gitlabHost' ''
$script:PullArgs = Get-Cfg 'pullArgs' @('pull', '--rebase', '--autostash')
$script:EditorCmd = Get-Cfg 'editor' 'code'

# GitLab 服务地址与克隆默认设置
$script:GitLabBase = Get-Cfg 'gitlabBase' ''
if (-not $script:GitLabBase -and $script:GitLabHost) { $script:GitLabBase = 'https://' + $script:GitLabHost }
if ($script:GitLabBase) { $script:GitLabBase = ([string]$script:GitLabBase).TrimEnd('/') }
$script:CloneRoot = [string](Get-Cfg 'cloneRoot' (Join-Path $env:USERPROFILE 'source'))
$script:CloneProtocol = [string](Get-Cfg 'cloneProtocol' 'ssh')
$script:CompanyDomain = [string](Get-Cfg 'companyEmailDomain' 'example.com')
$script:TokenPath = Join-Path (Join-Path $env:APPDATA 'GitPanel') 'gitlab-token.dat'
$script:Remotes = @()

# 个人状态（最近仓库）
$script:State = Read-JsonFile $script:StatePath
if (-not $script:State) { $script:State = [pscustomobject]@{ recent = @() } }
if (-not ($script:State.PSObject.Properties.Name -contains 'recent')) {
    $script:State | Add-Member -MemberType NoteProperty -Name 'recent' -Value @()
}

function Save-State {
    try {
        $dir = Split-Path $script:StatePath -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        ($script:State | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $script:StatePath -Encoding UTF8
    } catch { }
}

function Push-RecentRepo {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $list = New-Object System.Collections.ArrayList
    foreach ($x in @($script:State.recent)) { if ($x -and $x -ne $Path) { [void]$list.Add($x) } }
    [void]$list.Insert(0, $Path)
    while ($list.Count -gt 8) { $list.RemoveAt($list.Count - 1) }
    $script:State.recent = @($list)
    Save-State
}

# 同步执行（本地快命令：status / branch 列表）
function Invoke-GitSync {
    param([string]$WorkDir, [string[]]$Arguments)
    if (-not $script:GitExe) { return [pscustomobject]@{ Code = -1; Output = '未找到 git' } }
    $out = & $script:GitExe -C $WorkDir @Arguments 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }
    return [pscustomobject]@{ Code = $code; Output = $out }
}

function Test-IsRepo {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $r = Invoke-GitSync $Path @('rev-parse', '--is-inside-work-tree')
    return ($r.Code -eq 0 -and $r.Output -match 'true')
}

function Get-RepoState {
    param([string]$WorkDir)
    $r = Invoke-GitSync $WorkDir @('status', '--porcelain=v2', '--branch')
    if ($r.Code -ne 0) { return $null }
    $branch = '(detached)'; $ab = ''; $changed = 0
    foreach ($line in ($r.Output -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -like '# branch.head *') {
            $branch = ($line -split ' ', 3)[2]
        } elseif ($line -like '# branch.ab *') {
            $ab = ($line -replace '^# branch\.ab ', '').Trim()
        } elseif (-not $line.StartsWith('#')) {
            $changed++
        }
    }
    return [pscustomobject]@{ Branch = $branch; AheadBehind = $ab; Changed = $changed }
}

# 把 git 的英文报错翻成人话
$script:ErrorHints = @(
    @{ P = 'non-fast-forward|fetch first|rejected'; H = '远端有别人新推的提交，先点【拉取】，再点【推送】。' },
    @{ P = 'CONFLICT \(|Automatic merge failed'; H = '有文件冲突，需要手动改完再提交。点【冲突文件】看是哪几个。' },
    @{ P = 'Please commit your changes or stash them|would be overwritten'; H = '本地有没提交的改动挡路了，先【提交】或【储藏改动】。' },
    @{ P = 'Permission denied \(publickey'; H = 'SSH 公钥没加到 GitLab，跑一次 install.ps1 把公钥粘进去。' },
    @{ P = 'Could not resolve hostname|Connection timed out|Connection refused'; H = '连不上服务器，检查网络 / VPN / 主机名。' },
    @{ P = 'not a git repository'; H = '这个文件夹不是 Git 仓库，换个目录。' },
    @{ P = 'Author identity unknown|tell me who you are'; H = '没配提交身份，跑 install.ps1，或手动 git config --global user.name/user.email。' },
    @{ P = 'no upstream branch|has no upstream'; H = '当前分支没关联远端，点【推送】会自动建关联。' },
    @{ P = 'could not read Username|Authentication failed'; H = 'HTTPS 认证失败，建议改用 SSH（install.ps1 会配好）。' },
    @{ P = 'Your local changes'; H = '本地改动和要切换的分支冲突，先提交或暂存。' },
    @{ P = 'nothing to commit'; H = '没有可提交的改动（工作区和暂存区都是干净的）。' },
    @{ P = 'pathspec .* did not match'; H = '指定的分支/文件不存在，检查拼写。' }
)

function Get-ErrorHint {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    foreach ($e in $script:ErrorHints) {
        if ($Text -match $e.P) { return $e.H }
    }
    return $null
}

# ==================================================================
#  二、异步执行引擎（避免网络操作把界面卡死）
# ==================================================================
$script:Sync = [hashtable]::Synchronized(@{
    Done = $false; Code = 0; Output = ''; Label = ''
    Exe = ''; WorkDir = ''; Args = @(); Msg = ''
})
$script:PS = $null
$script:Handle = $null
$script:TaskBusy = $false
$script:OnDone = $null

function Initialize-Engine {
    if ($script:PS) { return }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $script:PS = [powershell]::Create()
    $script:PS.Runspace = $rs
}

# 通用执行体：在后台 runspace 里跑，结果写回 $script:Sync
$script:BodyTemplate = {
    param($s)
    try {
        try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
        $exe = $s.Exe
        $argv = @()
        if ($s.UseC) { $argv += '-C'; $argv += $s.WorkDir }
        $argv += $s.Args
        $out = & $exe @argv 2>&1 | Out-String
        $s.Output = $out
        $code = $LASTEXITCODE
        if ($null -eq $code) { $code = 0 }
        $s.Code = $code
    } catch {
        $s.Output = $_.Exception.Message
        $s.Code = -1
    } finally {
        $s.Done = $true
    }
}

function Start-Task {
    param(
        [string]$Label,
        [scriptblock]$Body,
        [scriptblock]$OnDone
    )
    if ($script:TaskBusy) {
        Set-Status '上一个操作还没结束，等它跑完' $true
        return $false
    }
    Initialize-Engine
    $script:TaskBusy = $true
    $script:OnDone = $OnDone
    $script:Sync.Done = $false
    $script:Sync.Code = 0
    $script:Sync.Output = ''
    $script:Sync.Label = $Label
    Set-Status ('正在' + $Label + '…') $true
    try { $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor } catch { }

    $script:PS.Commands.Clear()
    [void]$script:PS.AddScript($Body.ToString()).AddArgument($script:Sync)
    try {
        $script:Handle = $script:PS.BeginInvoke()
    } catch {
        $script:TaskBusy = $false
        Set-Status '启动任务失败' $true
        Write-Log ('启动任务失败：' + $_.Exception.Message) '#BF616A'
        return $false
    }
    return $true
}

# 单条 git 命令的快捷入口
function Start-Git {
    param([string]$Label, [string[]]$Arguments, [scriptblock]$OnDone)
    $script:Sync.Exe = $script:GitExe
    $script:Sync.WorkDir = $script:Repo
    $script:Sync.UseC = $true
    $script:Sync.Args = $Arguments
    return (Start-Task -Label $Label -Body $script:BodyTemplate -OnDone $OnDone)
}

function Complete-Task {
    $script:TaskBusy = $false
    try { $form.Cursor = [System.Windows.Forms.Cursors]::Default } catch { }
    $out = [string]$script:Sync.Output
    $code = [int]$script:Sync.Code
    $label = [string]$script:Sync.Label

    if (-not [string]::IsNullOrWhiteSpace($out)) { Write-Log $out.TrimEnd() '#D8DEE9' }
    if ($code -eq 0) {
        Set-Status ($label + ' 完成')
    } else {
        Set-Status ($label + ' 失败（退出码 ' + $code + '）') $true
        $hint = Get-ErrorHint $out
        if ($hint) { Write-Log ('>> ' + $hint) '#EBCB8B' }
    }
    $cb = $script:OnDone
    $script:OnDone = $null
    if ($cb) {
        try { & $cb $script:Sync } catch { Write-Log ('回调出错：' + $_.Exception.Message) '#BF616A' }
    }
}

# ==================================================================
#  三、自检模式
# ==================================================================
if ($SelfTest) {
    Write-Host '=== Git 面板自检 ==='
    if ($script:GitExe) { Write-Host ('[OK] git: ' + ((& $script:GitExe --version) -join '')) }
    else { Write-Host '[!!] 没找到 git' }

    if ($script:GitExe) {
        $n = & $script:GitExe config --global --get user.name
        $e = & $script:GitExe config --global --get user.email
        Write-Host ('[--] 提交身份: ' + $n + ' <' + $e + '>')
    }
    Write-Host ('[--] 团队配置: ' + $script:ConfigPath + ' 存在=' + (Test-Path -LiteralPath $script:ConfigPath))
    Write-Host ('[--] GitLab: ' + $script:GitLabHost)

    # 异步引擎冒烟测试：用当前进程当成被调用的 exe，不依赖 git
    Initialize-Engine
    $script:Sync.Exe = (Get-Process -Id $PID).Path
    $script:Sync.WorkDir = $PSScriptRoot
    $script:Sync.UseC = $false
    $script:Sync.Args = @('-NoProfile', '-Command', 'Write-Output "engine-ok"')
    $script:Sync.Done = $false
    $script:PS.Commands.Clear()
    [void]$script:PS.AddScript($script:BodyTemplate.ToString()).AddArgument($script:Sync)
    $h = $script:PS.BeginInvoke()
    $waited = 0
    while (-not $script:Sync.Done -and $waited -lt 15000) { Start-Sleep -Milliseconds 100; $waited += 100 }
    try { $null = $script:PS.EndInvoke($h) } catch { }
    if ($script:Sync.Output -match 'engine-ok') { Write-Host '[OK] 异步引擎工作正常' }
    else {
        Write-Host '[XX] 异步引擎异常'
        Write-Host ('     输出: ' + $script:Sync.Output)
        Write-Host ('     退出码: ' + $script:Sync.Code)
    }
    return
}

# ==================================================================
#  四、界面
# ==================================================================
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
try { Add-Type -AssemblyName Microsoft.VisualBasic } catch { }
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:Repo = ''
$script:CurrentBranch = ''
$script:LoadingUi = $false

$form = New-Object System.Windows.Forms.Form
$form.Text = $script:AppName
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$form.ClientSize = New-Object System.Drawing.Size(1000, 680)
$form.MinimumSize = New-Object System.Drawing.Size(920, 640)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)

# 兜底：任何没被捕获的界面异常都打到日志区，别让按钮点了没反应
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $evt)
    try {
        Write-Log ('未处理异常：' + $evt.Exception.GetType().Name + ' - ' + $evt.Exception.Message) '#BF616A'
        if ($evt.Exception.InnerException) {
            Write-Log ('  内层原因：' + $evt.Exception.InnerException.Message) '#BF616A'
        }
        Write-Log ('  ' + $evt.Exception.StackTrace) '#BF616A'
    } catch { }
})

$fontMono = New-Object System.Drawing.Font('Consolas', 9)
$cOk = [System.Drawing.Color]::FromArgb(163, 190, 140)
$cErr = [System.Drawing.Color]::FromArgb(191, 97, 106)
$cWarn = [System.Drawing.Color]::FromArgb(235, 203, 139)
$cInfo = [System.Drawing.Color]::FromArgb(136, 192, 208)
$cText = [System.Drawing.Color]::FromArgb(216, 222, 233)

# 简约中性色板：白卡片 + 细边框 + 单一强调色
$cCard    = [System.Drawing.Color]::White
$cBorder  = [System.Drawing.Color]::FromArgb(226, 229, 235)
$cMuted   = [System.Drawing.Color]::FromArgb(107, 114, 128)
$cInk     = [System.Drawing.Color]::FromArgb(31, 41, 55)
$cAccent  = [System.Drawing.Color]::FromArgb(37, 99, 235)
$cAccentD = [System.Drawing.Color]::FromArgb(29, 78, 216)
$cHover   = [System.Drawing.Color]::FromArgb(243, 244, 246)
$cPress   = [System.Drawing.Color]::FromArgb(229, 231, 235)

function New-Card {
    param([int]$X, [int]$Y, [int]$W, [int]$H, [string]$Anchor = 'Top,Left,Right')
    $p = New-Object System.Windows.Forms.Panel
    $p.Location = New-Object System.Drawing.Point($X, $Y)
    $p.Size = New-Object System.Drawing.Size($W, $H)
    $p.BackColor = $cCard
    $p.Anchor = $Anchor
    $p.Add_Paint({
        param($s, $e)
        $pen = New-Object System.Drawing.Pen($cBorder, 1)
        $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
        $pen.Dispose()
    })
    $form.Controls.Add($p)
    return $p
}

function Set-FlatButton {
    param($Button, [string]$Kind = 'Secondary')
    $Button.FlatStyle = 'Flat'
    $Button.UseVisualStyleBackColor = $false
    $Button.Cursor = [System.Windows.Forms.Cursors]::Hand
    $Button.FlatAppearance.BorderSize = 1
    if ($Kind -eq 'Primary') {
        $Button.BackColor = $cAccent
        $Button.ForeColor = [System.Drawing.Color]::White
        $Button.FlatAppearance.BorderColor = $cAccent
        $Button.FlatAppearance.MouseOverBackColor = $cAccentD
        $Button.FlatAppearance.MouseDownBackColor = $cAccentD
    } elseif ($Kind -eq 'Outline') {
        $Button.BackColor = $cCard
        $Button.ForeColor = $cAccent
        $Button.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(191, 213, 254)
        $Button.FlatAppearance.MouseOverBackColor = [System.Drawing.Color]::FromArgb(239, 246, 255)
        $Button.FlatAppearance.MouseDownBackColor = [System.Drawing.Color]::FromArgb(219, 234, 254)
    } else {
        $Button.BackColor = $cCard
        $Button.ForeColor = $cInk
        $Button.FlatAppearance.BorderColor = $cBorder
        $Button.FlatAppearance.MouseOverBackColor = $cHover
        $Button.FlatAppearance.MouseDownBackColor = $cPress
    }
}

$pad = 16
$cardW = $form.ClientSize.Width - ($pad * 2)

# ---------- 仓库 / 分支 ----------
$cardRepo = New-Card $pad 16 $cardW 100

$lblRepo = New-Object System.Windows.Forms.Label
$lblRepo.Text = '仓库'
$lblRepo.Location = New-Object System.Drawing.Point(16, 17)
$lblRepo.Size = New-Object System.Drawing.Size(40, 20)
$lblRepo.ForeColor = $cMuted
$cardRepo.Controls.Add($lblRepo)

$btnOpenDir = New-Object System.Windows.Forms.Button
$btnOpenDir.Text = '打开目录'
$btnOpenDir.Size = New-Object System.Drawing.Size(94, 30)
$btnOpenDir.Location = New-Object System.Drawing.Point(($cardW - 16 - 94), 12)
$btnOpenDir.Anchor = 'Top,Right'
Set-FlatButton $btnOpenDir
$cardRepo.Controls.Add($btnOpenDir)

$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = '浏览…'
$btnBrowse.Size = New-Object System.Drawing.Size(84, 30)
$btnBrowse.Location = New-Object System.Drawing.Point((($cardW - 16 - 94) - 8 - 84), 12)
$btnBrowse.Anchor = 'Top,Right'
Set-FlatButton $btnBrowse
$cardRepo.Controls.Add($btnBrowse)

$cmbRepo = New-Object System.Windows.Forms.ComboBox
$cmbRepo.Location = New-Object System.Drawing.Point(64, 14)
$cmbRepo.Size = New-Object System.Drawing.Size((($cardW - 16 - 94) - 8 - 84 - 64 - 12), 26)
$cmbRepo.Anchor = 'Top,Left,Right'
$cmbRepo.DropDownStyle = 'DropDown'
$cardRepo.Controls.Add($cmbRepo)

$lblBranch = New-Object System.Windows.Forms.Label
$lblBranch.Text = '分支'
$lblBranch.Location = New-Object System.Drawing.Point(16, 59)
$lblBranch.Size = New-Object System.Drawing.Size(40, 20)
$lblBranch.ForeColor = $cMuted
$cardRepo.Controls.Add($lblBranch)

$cmbBranch = New-Object System.Windows.Forms.ComboBox
$cmbBranch.Location = New-Object System.Drawing.Point(64, 56)
$cmbBranch.Size = New-Object System.Drawing.Size(240, 26)
$cmbBranch.DropDownStyle = 'DropDownList'
$cardRepo.Controls.Add($cmbBranch)

$btnHook = New-Object System.Windows.Forms.Button
$btnHook.Text = '防误推钩子'
$btnHook.Size = New-Object System.Drawing.Size(96, 28)
$btnHook.Location = New-Object System.Drawing.Point(($cardW - 16 - 96), 55)
$btnHook.Anchor = 'Top,Right'
Set-FlatButton $btnHook
$cardRepo.Controls.Add($btnHook)

$btnSettings = New-Object System.Windows.Forms.Button
$btnSettings.Text = '编辑配置'
$btnSettings.Size = New-Object System.Drawing.Size(84, 28)
$btnSettings.Location = New-Object System.Drawing.Point((($cardW - 16 - 96) - 8 - 84), 55)
$btnSettings.Anchor = 'Top,Right'
Set-FlatButton $btnSettings
$cardRepo.Controls.Add($btnSettings)

$lblState = New-Object System.Windows.Forms.Label
$lblState.Text = '未选择仓库'
$lblState.Location = New-Object System.Drawing.Point(316, 59)
$lblState.Size = New-Object System.Drawing.Size((($cardW - 16 - 96) - 8 - 84 - 316 - 12), 20)
$lblState.Anchor = 'Top,Left,Right'
$lblState.AutoEllipsis = $true
$lblState.ForeColor = $cMuted
$cardRepo.Controls.Add($lblState)

# ---------- 操作区 ----------
$cardOps = New-Card $pad 128 $cardW 218

$lblMsg = New-Object System.Windows.Forms.Label
$lblMsg.Text = '提交说明'
$lblMsg.Location = New-Object System.Drawing.Point(16, 14)
$lblMsg.Size = New-Object System.Drawing.Size(70, 20)
$lblMsg.ForeColor = $cMuted
$cardOps.Controls.Add($lblMsg)

$txtMsg = New-Object System.Windows.Forms.TextBox
$txtMsg.Location = New-Object System.Drawing.Point(16, 40)
$txtMsg.Size = New-Object System.Drawing.Size(($cardW - 32), 28)
$txtMsg.Anchor = 'Top,Left,Right'
$txtMsg.BorderStyle = 'FixedSingle'
$txtMsg.ForeColor = $cInk
$cardOps.Controls.Add($txtMsg)

# 按常用命令分组：3 排 × 7 列，等宽等距
$grid = New-Object System.Windows.Forms.TableLayoutPanel
$grid.Location = New-Object System.Drawing.Point(12, 80)
$grid.Size = New-Object System.Drawing.Size(($cardW - 24), 126)
$grid.Anchor = 'Top,Left,Right'
$grid.BackColor = $cCard
$grid.ColumnCount = 7
$grid.RowCount = 3
$grid.ColumnStyles.Clear()
$grid.RowStyles.Clear()
for ($i = 0; $i -lt 7; $i++) {
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, (100 / 7))))
}
for ($i = 0; $i -lt 3; $i++) {
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, (100 / 3))))
}
$cardOps.Controls.Add($grid)

function New-ActionButton {
    param([string]$Text, [int]$Col, [int]$Row, [string]$Kind = 'Secondary')
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Dock = 'Fill'
    $b.Margin = New-Object System.Windows.Forms.Padding(3)
    Set-FlatButton $b $Kind
    [void]$grid.Controls.Add($b, $Col, $Row)
    return $b
}

# 第一排：仓库 / 远程同步（init、clone、fetch、pull、push、status）
$btnInit    = New-ActionButton '初始化仓库' 0 0
$btnClone   = New-ActionButton '克隆仓库'   1 0 'Outline'
$btnFetch   = New-ActionButton '获取更新'   2 0
$btnPull    = New-ActionButton '拉取'       3 0
$btnPush    = New-ActionButton '推送'       4 0
$btnPushTo  = New-ActionButton '推送到…'    5 0
$btnRefresh = New-ActionButton '刷新状态'   6 0

# 第二排：暂存 / 提交 / 历史 / 回退
$btnAddAll    = New-ActionButton '全部暂存' 0 1
$btnUnstage   = New-ActionButton '取消暂存' 1 1
$btnCommit    = New-ActionButton '提交'     2 1
$btnCommitPush = New-ActionButton '提交并推送' 3 1 'Primary'
$btnLog       = New-ActionButton '查看日志' 4 1
$btnUndo      = New-ActionButton '撤销提交' 5 1
$btnDiscard   = New-ActionButton '撤销修改' 6 1

# 第三排：分支 / 储藏 / 冲突
$btnNewBranch = New-ActionButton '新建分支' 0 2
$btnMerge     = New-ActionButton '合并分支' 1 2
$btnDeleteBranch = New-ActionButton '删除分支' 2 2
$btnTag       = New-ActionButton '打标签'   3 2
$btnStash     = New-ActionButton '储藏改动' 4 2
$btnStashPop  = New-ActionButton '恢复储藏' 5 2
$btnConflict  = New-ActionButton '冲突文件' 6 2

# ---------- 输出区 ----------
$cardOutTop = 128 + 218 + 12
$cardOutH = $form.ClientSize.Height - $cardOutTop - 36
$cardOut = New-Card $pad $cardOutTop $cardW $cardOutH 'Top,Bottom,Left,Right'
$cardOut.Padding = New-Object System.Windows.Forms.Padding(10, 34, 10, 10)

$lblOut = New-Object System.Windows.Forms.Label
$lblOut.Text = '输出'
$lblOut.Location = New-Object System.Drawing.Point(12, 10)
$lblOut.Size = New-Object System.Drawing.Size(60, 20)
$lblOut.ForeColor = $cMuted
$cardOut.Controls.Add($lblOut)

$rtb = New-Object System.Windows.Forms.RichTextBox
$rtb.Dock = 'Fill'
$rtb.ReadOnly = $true
$rtb.BackColor = [System.Drawing.Color]::FromArgb(46, 52, 64)
$rtb.ForeColor = $cText
$rtb.Font = $fontMono
$rtb.BorderStyle = 'None'
$rtb.WordWrap = $false
$rtb.ScrollBars = 'Both'
$rtb.HideSelection = $false
$cardOut.Controls.Add($rtb)

# ---------- 状态栏 ----------
$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusStrip.BackColor = $form.BackColor
$statusStrip.SizingGrip = $false
$statusStrip.Padding = New-Object System.Windows.Forms.Padding(10, 0, 10, 0)
$lblStatus = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblStatus.Text = '就绪'
$lblStatus.Spring = $true
$lblStatus.TextAlign = 'MiddleLeft'
$lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(55, 65, 81)
$lblHint = New-Object System.Windows.Forms.ToolStripStatusLabel
$lblHint.Text = ''
$lblHint.ForeColor = $cMuted
[void]$statusStrip.Items.Add($lblStatus)
[void]$statusStrip.Items.Add($lblHint)
$form.Controls.Add($statusStrip)

# ---------- 输出函数 ----------
function Write-Log {
    param([string]$Text, [string]$Color = '')
    if ($null -eq $Text) { return }
    $col = $cText
    if ($Color) { try { $col = [System.Drawing.ColorTranslator]::FromHtml($Color) } catch { $col = $cText } }
    $rtb.SelectionStart = $rtb.TextLength
    $rtb.SelectionLength = 0
    $rtb.SelectionColor = $col
    $rtb.AppendText($Text + "`r`n")
    $rtb.SelectionStart = $rtb.TextLength
    $rtb.ScrollToCaret()
}

function Write-Banner {
    param([string]$Text)
    Write-Log ''
    Write-Log ('--- ' + $Text + ' ---') '#81A1C1'
}

function Set-Status {
    param([string]$Text, [bool]$Warn = $false)
    $lblStatus.Text = $Text
    if ($Warn) { $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(191, 97, 106) }
    else { $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(76, 86, 106) }
    try { [System.Windows.Forms.Application]::DoEvents() } catch { }
}

function Confirm-Action {
    param([string]$Text, [string]$Title = '确认', [string]$Icon = 'Warning')
    $iconValue = [System.Windows.Forms.MessageBoxIcon]$Icon
    $r = [System.Windows.Forms.MessageBox]::Show($Text, $Title,
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        $iconValue,
        [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
    return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
}

function Show-Info {
    param([string]$Text, [string]$Title = '提示')
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Information)
}

function Show-Err {
    param([string]$Text, [string]$Title = '出错了')
    [void][System.Windows.Forms.MessageBox]::Show($Text, $Title,
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Warning)
}

# ---------- 刷新 ----------
function Update-BranchList {
    param([string]$WorkDir)
    $script:LoadingUi = $true
    try {
        $cmbBranch.Items.Clear()
        if (-not $WorkDir) { return }
        $r = Invoke-GitSync $WorkDir @('for-each-ref', '--format=%(refname:short)', 'refs/heads')
        if ($r.Code -eq 0) {
            $branches = @($r.Output -split "`r?`n" | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() })
            # 空仓库（还没提交过）没有任何分支，但 HEAD 指向的默认分支名依然有效
            if ($branches.Count -eq 0) {
                $cur = Invoke-GitSync $WorkDir @('symbolic-ref', '--short', 'HEAD')
                if ($cur.Code -eq 0 -and -not [string]::IsNullOrWhiteSpace($cur.Output)) {
                    $branches = @($cur.Output.Trim())
                }
            }
            foreach ($b in $branches) { [void]$cmbBranch.Items.Add($b) }
            $st = Get-RepoState $WorkDir
            if ($st -and $st.Branch -and $branches -contains $st.Branch) {
                $cmbBranch.SelectedItem = $st.Branch
            } elseif ($branches.Count -gt 0) {
                $cmbBranch.SelectedItem = $branches[0]
            }
        }
    } finally {
        $script:LoadingUi = $false
    }
}

function Update-StatusNow {
    if (-not $script:Repo -or -not (Test-IsRepo $script:Repo)) {
        $lblState.Text = if ($script:Repo) { '不是 Git 仓库' } else { '未选择仓库' }
        $lblState.ForeColor = [System.Drawing.Color]::FromArgb(191, 97, 106)
        return
    }
    $st = Get-RepoState $script:Repo
    if (-not $st) { $lblState.Text = '读取状态失败'; return }
    $script:CurrentBranch = [string]$st.Branch
    $parts = @()
    $parts += ('分支 ' + $st.Branch)
    if ($st.Changed -gt 0) { $parts += ($st.Changed.ToString() + ' 个改动') } else { $parts += '工作区干净' }
    if ($st.AheadBehind -match '^\+(\d+) -(\d+)$') {
        $ahead = [int]$Matches[1]; $behind = [int]$Matches[2]
        if ($ahead -gt 0) { $parts += ('领先远端 ' + $ahead) }
        if ($behind -gt 0) { $parts += ('落后远端 ' + $behind) }
    }

    # 远端归属：让"这是谁的仓库"一眼可见，避免推错地方
    $script:Remotes = @(Get-RemoteList $script:Repo)
    if ($script:Remotes.Count -gt 0) {
        $origin = @($script:Remotes | Where-Object { $_.Name -eq 'origin' })
        $rp = if ($origin.Count -gt 0) { $origin[0] } else { $script:Remotes[0] }
        $parts += ($rp.Name + ' → ' + (Get-UrlHost $rp.Url))
        if ($script:Remotes.Count -gt 1) { $parts += ('共 ' + $script:Remotes.Count + ' 个远端') }
    } else {
        $parts += '未配远端'
    }

    $lblState.Text = ($parts -join '   |   ')
    if ($st.Changed -gt 0) { $lblState.ForeColor = [System.Drawing.Color]::FromArgb(208, 135, 112) }
    else { $lblState.ForeColor = [System.Drawing.Color]::FromArgb(76, 86, 106) }

    $script:LoadingUi = $true
    try { if ($st.Branch -and $cmbBranch.Items.Contains($st.Branch)) { $cmbBranch.SelectedItem = $st.Branch } } catch { }
    $script:LoadingUi = $false
}

function Set-Repo {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $Path = $Path.Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $Path)) {
        Write-Log ('目录不存在：' + $Path) '#BF616A'
        return
    }
    if (-not (Test-IsRepo $Path)) {
        Write-Log ('这里不是 Git 仓库：' + $Path) '#BF616A'
        Set-Status '不是 Git 仓库' $true
        return
    }
    $script:Repo = $Path
    $cmbRepo.Text = $Path
    Push-RecentRepo $Path
    Update-BranchList $Path
    Update-StatusNow
    Write-Banner ('已打开 ' + $Path)
    Write-Log ('当前分支：' + $cmbBranch.Text) '#88C0D0'
    Set-Status '就绪'
}

# 操作完成后统一回调
$script:RefreshAfter = {
    param($s)
    Update-StatusNow
    Update-BranchList $script:Repo
}

# ---------- 按钮实现 ----------
function Do-Pull {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    Write-Banner '拉取'
    Start-Git -Label '拉取' -Arguments @($script:PullArgs) -OnDone $script:RefreshAfter | Out-Null
}

function Do-Push {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    Update-Remotes | Out-Null
    if (-not (Test-PushAllowed 'origin')) { return }
    Write-Banner '推送'
    $script:Sync.Exe = $script:GitExe
    $script:Sync.WorkDir = $script:Repo
    $script:Sync.UseC = $true
    $script:Sync.Args = @()
    $pushBody = {
        param($s)
        try {
            try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
            $br = (& $s.Exe -C $s.WorkDir rev-parse --abbrev-ref HEAD 2>&1 | Out-String).Trim()
            & $s.Exe -C $s.WorkDir rev-parse --abbrev-ref '@{u}' 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) {
                $argv = @('push', '-u', 'origin', $br)
                $s.Output = ('（当前分支没关联远端，自动执行 push -u origin ' + $br + '）' + "`r`n")
            } else {
                $argv = @('push')
                $s.Output = ''
            }
            $out = & $s.Exe -C $s.WorkDir @argv 2>&1 | Out-String
            $s.Output += $out
            $code = $LASTEXITCODE
            if ($null -eq $code) { $code = 0 }
            $s.Code = $code
        } catch {
            $s.Output = $_.Exception.Message
            $s.Code = -1
        } finally { $s.Done = $true }
    }
    Start-Task -Label '推送' -Body $pushBody -OnDone $script:RefreshAfter | Out-Null
}

function Do-Commit {
    param([bool]$ThenPush = $false)
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $msg = $txtMsg.Text.Trim()
    if ([string]::IsNullOrWhiteSpace($msg)) {
        Show-Err '提交说明不能空着。简单写一句这次改了啥，比如：修复刀库换刀报警'
        $txtMsg.Focus()
        return
    }
    if ($ThenPush) {
        Update-Remotes | Out-Null
        if (-not (Test-PushAllowed 'origin')) {
            Write-Log '已取消提交并推送（推送目标不安全），改成只提交请点【提交】' '#EBCB8B'
            return
        }
    }
    Write-Banner ('提交' + $(if ($ThenPush) { '并推送' } else { '' }))
    $script:Sync.Msg = $msg
    $script:Sync.Exe = $script:GitExe
    $script:Sync.WorkDir = $script:Repo
    $script:Sync.UseC = $true
    $script:Sync.Args = @()
    $commitBody = {
        param($s)
        $sb = New-Object System.Text.StringBuilder
        $finalCode = 0
        try {
            try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
            [void]$sb.AppendLine('git add -A')
            $out = & $s.Exe -C $s.WorkDir add -A 2>&1 | Out-String
            [void]$sb.Append($out)
            if ($LASTEXITCODE -ne 0) { $finalCode = $LASTEXITCODE }
            else {
                [void]$sb.AppendLine('git commit -m "' + $s.Msg + '"')
                $out = & $s.Exe -C $s.WorkDir commit -m $s.Msg 2>&1 | Out-String
                [void]$sb.Append($out)
                if ($LASTEXITCODE -ne 0) { $finalCode = $LASTEXITCODE }
            }
            if ($finalCode -eq 0 -and $s.Args -contains 'push') {
                $br = (& $s.Exe -C $s.WorkDir rev-parse --abbrev-ref HEAD 2>&1 | Out-String).Trim()
                & $s.Exe -C $s.WorkDir rev-parse --abbrev-ref '@{u}' 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { $argv = @('push', '-u', 'origin', $br) } else { $argv = @('push') }
                [void]$sb.AppendLine('git ' + ($argv -join ' '))
                $out = & $s.Exe -C $s.WorkDir @argv 2>&1 | Out-String
                [void]$sb.Append($out)
                if ($LASTEXITCODE -ne 0) { $finalCode = $LASTEXITCODE }
            }
            $s.Output = $sb.ToString()
            $s.Code = $finalCode
        } catch {
            $s.Output = $sb.ToString() + $_.Exception.Message
            $s.Code = -1
        } finally { $s.Done = $true }
    }
    $script:Sync.Args = if ($ThenPush) { @('push') } else { @() }
    $onDone = {
        param($s)
        if ($s.Code -eq 0) { $txtMsg.Text = '' }
        Update-StatusNow
        Update-BranchList $script:Repo
    }
    Start-Task -Label $(if ($ThenPush) { '提交并推送' } else { '提交' }) -Body $commitBody -OnDone $onDone | Out-Null
}

function Do-Checkout {
    param([string]$Branch)
    if (-not $script:Repo -or -not $Branch) { return }
    $st = Get-RepoState $script:Repo
    if ($st -and $st.Changed -gt 0) {
        if (-not (Confirm-Action ("当前有 " + $st.Changed + " 个未提交的改动，切分支前建议先提交或暂存。`r`n`r`n仍要切换吗？"))) { return }
    }
    Write-Banner ('切换到 ' + $Branch)
    Start-Git -Label ('切换到 ' + $Branch) -Arguments @('checkout', $Branch) -OnDone $script:RefreshAfter | Out-Null
}

function Do-NewBranch {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $name = ''
    try {
        $name = [Microsoft.VisualBasic.Interaction]::InputBox(
            "新分支名（会基于当前分支 " + $cmbBranch.Text + " 创建）：", '新建分支', 'feature/')
    } catch {
        Show-Err '输入框不可用，可以用命令行 git checkout -b 分支名'
        return
    }
    if ([string]::IsNullOrWhiteSpace($name)) { return }
    $name = $name.Trim()
    if ($name -match '\s') { Show-Err '分支名里不能有空格'; return }
    Write-Banner ('新建分支 ' + $name)
    $onDone = {
        param($s)
        Update-BranchList $script:Repo
        Update-StatusNow
        if ($s.Code -eq 0 -and (Confirm-Action ("分支 " + $s.Msg + " 建好了，要推到远端吗？"))) {
            $script:Sync.Exe = $script:GitExe
            $script:Sync.WorkDir = $script:Repo
            $script:Sync.UseC = $true
            $script:Sync.Args = @('push', '-u', 'origin', $s.Msg)
            Start-Task -Label '推送新分支' -Body $script:BodyTemplate -OnDone $script:RefreshAfter | Out-Null
        }
    }
    $script:Sync.Msg = $name
    Start-Git -Label '新建分支' -Arguments @('checkout', '-b', $name) -OnDone $onDone | Out-Null
}

function Show-BranchPicker {
    param([string]$Prompt, [string]$Exclude = '')
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = $Prompt
    $dlg.Size = New-Object System.Drawing.Size(340, 380)
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = $form.Font

    $lb = New-Object System.Windows.Forms.ListBox
    $lb.Location = New-Object System.Drawing.Point(12, 12)
    $lb.Size = New-Object System.Drawing.Size(300, 270)
    foreach ($item in $cmbBranch.Items) {
        if ($item -ne $Exclude) { [void]$lb.Items.Add($item) }
    }
    $dlg.Controls.Add($lb)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '确定'
    $ok.Location = New-Object System.Drawing.Point(140, 292)
    $ok.Size = New-Object System.Drawing.Size(80, 28)
    $ok.DialogResult = 'OK'
    $dlg.Controls.Add($ok)
    $dlg.AcceptButton = $ok

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Location = New-Object System.Drawing.Point(232, 292)
    $cancel.Size = New-Object System.Drawing.Size(80, 28)
    $cancel.DialogResult = 'Cancel'
    $dlg.Controls.Add($cancel)
    $dlg.CancelButton = $cancel

    if ($lb.Items.Count -gt 0) { $lb.SelectedIndex = 0 }
    $res = $dlg.ShowDialog($form)
    $val = $null
    if ($res -eq [System.Windows.Forms.DialogResult]::OK -and $null -ne $lb.SelectedItem) {
        $val = [string]$lb.SelectedItem
    }
    $dlg.Dispose()
    return $val
}

function Do-Merge {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $target = Show-BranchPicker -Prompt '选择要合并进来的分支' -Exclude $cmbBranch.Text
    if (-not $target) { return }
    if (-not (Confirm-Action ("把 " + $target + " 合并到 " + $cmbBranch.Text + "，继续吗？"))) { return }
    Write-Banner ('合并 ' + $target)
    Start-Git -Label '合并' -Arguments @('merge', '--no-ff', $target) -OnDone $script:RefreshAfter | Out-Null
}

function Do-Tag {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $name = ''
    try { $name = [Microsoft.VisualBasic.Interaction]::InputBox('标签名（建议 v1.0.0 这种格式）：', '打标签', 'v1.0.0') } catch { return }
    if ([string]::IsNullOrWhiteSpace($name)) { return }
    $name = $name.Trim()
    Write-Banner ('打标签 ' + $name)
    $onDone = {
        param($s)
        Update-StatusNow
        if ($s.Code -eq 0 -and (Confirm-Action ("标签 " + $s.Msg + " 打好了，推到远端吗？"))) {
            $script:Sync.Exe = $script:GitExe
            $script:Sync.WorkDir = $script:Repo
            $script:Sync.UseC = $true
            $script:Sync.Args = @('push', 'origin', $s.Msg)
            Start-Task -Label '推送标签' -Body $script:BodyTemplate -OnDone $script:RefreshAfter | Out-Null
        }
    }
    $script:Sync.Msg = $name
    Start-Git -Label '打标签' -Arguments @('tag', '-a', $name, '-m', $name) -OnDone $onDone | Out-Null
}

function Do-UndoCommit {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $last = Invoke-GitSync $script:Repo @('log', '-1', '--pretty=%h %s')
    if (-not (Confirm-Action ("要撤销最近这次提交吗？`r`n`r`n" + $last.Output.Trim() + "`r`n`r`n改动会保留在工作区，不会丢代码。`r`n如果已经推到远端了，建议改用 revert。"))) { return }
    Write-Banner '撤销上次提交'
    Start-Git -Label '撤销提交' -Arguments @('reset', '--soft', 'HEAD~1') -OnDone $script:RefreshAfter | Out-Null
}

function Do-Discard {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $st = Get-RepoState $script:Repo
    if (-not $st -or $st.Changed -eq 0) { Show-Info '工作区本来就是干净的，没东西可丢'; return }
    if (-not (Confirm-Action ("将丢弃全部 " + $st.Changed + " 个未提交改动，包括新增的未跟踪文件。`r`n`r`n这个操作找不回来，确定？"))) { return }
    $verify = 'DISCARD'
    try {
        $typed = [Microsoft.VisualBasic.Interaction]::InputBox(
            "确认丢弃请手打 DISCARD（大写）：", '危险操作 - 二次确认', '')
    } catch { return }
    if ($typed -ne $verify) { Write-Log '已取消丢弃' '#EBCB8B'; return }
    Write-Banner '丢弃改动'
    $discardBody = {
        param($s)
        $sb = New-Object System.Text.StringBuilder
        try {
            try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
            $out = & $s.Exe -C $s.WorkDir checkout -- . 2>&1 | Out-String
            [void]$sb.Append($out)
            $out = & $s.Exe -C $s.WorkDir clean -fd 2>&1 | Out-String
            [void]$sb.Append($out)
            $s.Code = 0
            $s.Output = $sb.ToString()
        } catch {
            $s.Code = -1
            $s.Output = $_.Exception.Message
        } finally { $s.Done = $true }
    }
    $script:Sync.Exe = $script:GitExe
    $script:Sync.WorkDir = $script:Repo
    $script:Sync.UseC = $true
    $script:Sync.Args = @()
    Start-Task -Label '丢弃改动' -Body $discardBody -OnDone $script:RefreshAfter | Out-Null
}

function Do-Stash {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $st = Get-RepoState $script:Repo
    if (-not $st -or $st.Changed -eq 0) { Show-Info '没有改动要储藏'; return }
    $stamp = Get-Date -Format 'MM-dd HH:mm'
    Write-Banner '储藏改动'
    Start-Git -Label '储藏' -Arguments @('stash', 'push', '-u', '-m', ('面板储藏 ' + $stamp)) -OnDone $script:RefreshAfter | Out-Null
}

function Do-StashPop {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $list = Invoke-GitSync $script:Repo @('stash', 'list')
    if ($list.Code -ne 0 -or [string]::IsNullOrWhiteSpace($list.Output)) {
        Show-Info '没有储藏的改动'; return
    }
    Write-Banner '恢复储藏'
    Start-Git -Label '恢复储藏' -Arguments @('stash', 'pop') -OnDone $script:RefreshAfter | Out-Null
}

function Do-Conflict {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $r = Invoke-GitSync $script:Repo @('diff', '--name-only', '--diff-filter=U')
    $files = @($r.Output -split "`r?`n" | Where-Object { $_.Trim() })
    if ($files.Count -eq 0) {
        Show-Info '当前没有冲突文件'
        return
    }
    Write-Banner '冲突文件'
    foreach ($f in $files) { Write-Log ('  ' + $f) '#EBCB8B' }
    $ask = "有 " + $files.Count + " 个冲突文件：`r`n`r`n" + ($files -join "`r`n") + "`r`n`r`n要打开编辑器逐个处理吗？"
    if (-not (Confirm-Action $ask)) { return }

    $editorOk = $false
    try {
        $null = Get-Command $script:EditorCmd -ErrorAction Stop
        $editorOk = $true
    } catch { }

    foreach ($f in $files) {
        $full = Join-Path $script:Repo $f
        try {
            if ($editorOk) { Start-Process -FilePath $script:EditorCmd -ArgumentList @('-g', ('"' + $full + '"')) }
            else { Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $full + '"') }
        } catch {
            Write-Log ('打开失败：' + $f + '  ' + $_.Exception.Message) '#BF616A'
        }
    }
    Write-Log '改完记得点【提交】把它标记为已解决（面板会自动 git add）' '#88C0D0'
}

function Do-Log {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    Write-Banner '最近提交'
    $r = Invoke-GitSync $script:Repo @('log', '--oneline', '--graph', '--decorate', '-30', '--all')
    if ($r.Code -ne 0) { Write-Log $r.Output '#BF616A'; return }
    Write-Log $r.Output.TrimEnd() '#A3BE8C'
}

function Do-Refresh {
    if (-not $script:Repo) { return }
    Update-BranchList $script:Repo
    Update-StatusNow
    $st = Get-RepoState $script:Repo
    Write-Banner '刷新'
    Write-Log ('分支 ' + $st.Branch + '  改动 ' + $st.Changed + ' 个') '#88C0D0'
    Set-Status '已刷新'
}

function Do-Init {
    $path = $script:Repo
    if ([string]::IsNullOrWhiteSpace($path)) { $path = $cmbRepo.Text.Trim() }
    if ([string]::IsNullOrWhiteSpace($path) -or -not (Test-Path -LiteralPath $path)) {
        Show-Err '先在仓库框里填一个已存在的文件夹'
        return
    }
    if (Test-IsRepo $path) { Show-Info ('这里已经是 Git 仓库：' + $path); return }
    Write-Banner '初始化仓库'
    $r = Invoke-GitSync $path @('init')
    Write-Log $r.Output.TrimEnd()
    if ($r.Code -ne 0) { Set-Status '初始化失败' $true; return }
    Set-Repo $path
}

function Do-AddAll {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    Write-Banner '暂存全部'
    Start-Git -Label '暂存全部' -Arguments @('add', '-A') -OnDone $script:RefreshAfter | Out-Null
}

function Do-Unstage {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    Write-Banner '取消暂存'
    Start-Git -Label '取消暂存' -Arguments @('reset', 'HEAD', '--', '.') -OnDone $script:RefreshAfter | Out-Null
}

function Do-Fetch {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    Write-Banner '获取远程更新'
    Start-Git -Label '获取更新' -Arguments @('fetch', 'origin') -OnDone $script:RefreshAfter | Out-Null
}

function Do-DeleteBranch {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $target = Show-BranchPicker -Prompt '选择要删除的本地分支' -Exclude $cmbBranch.Text
    if (-not $target) { return }
    if (-not (Confirm-Action ("删除本地分支 " + $target + "？未合并的提交会被 git 拦下。"))) { return }
    Write-Banner ('删除分支 ' + $target)
    Start-Git -Label '删除分支' -Arguments @('branch', '-d', $target) -OnDone $script:RefreshAfter | Out-Null
}

# ==================================================================
#  五、公司 GitLab 仓库浏览与克隆
# ==================================================================

# ---- 令牌存取（Windows DPAPI 加密，只有当前 Windows 账号能解） ----
function Get-StoredToken {
    if (-not (Test-Path -LiteralPath $script:TokenPath)) { return $null }
    try {
        $enc = (Get-Content -LiteralPath $script:TokenPath -Raw).Trim()
        if ([string]::IsNullOrWhiteSpace($enc)) { return $null }
        $sec = ConvertTo-SecureString $enc
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch {
        return $null
    }
}

function Save-StoredToken {
    param([string]$Token)
    try {
        $dir = Split-Path $script:TokenPath -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $sec = ConvertTo-SecureString $Token -AsPlainText -Force
        ($sec | ConvertFrom-SecureString) | Set-Content -LiteralPath $script:TokenPath -Encoding ASCII
        return $true
    } catch {
        return $false
    }
}

# 用令牌调一次 /user，验证有效性并拿到账号名
function Test-GitLabToken {
    param([string]$Token)
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $u = $script:GitLabBase + '/api/v4/user'
        $r = Invoke-RestMethod -Uri $u -Headers @{ 'PRIVATE-TOKEN' = $Token } -TimeoutSec 15 -ErrorAction Stop
        return [pscustomobject]@{ Ok = $true; User = $r.username; Name = $r.name }
    } catch {
        $msg = $_.Exception.Message
        try { if ($_.Exception.Response) { $msg = 'HTTP ' + [int]$_.Exception.Response.StatusCode } } catch { }
        return [pscustomobject]@{ Ok = $false; Message = $msg }
    }
}

# 令牌录入对话框
function Request-GitLabToken {
    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '配置 GitLab 访问令牌'
    $dlg.Size = New-Object System.Drawing.Size(560, 330)
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = $form.Font

    $tip = New-Object System.Windows.Forms.Label
    $tip.Location = New-Object System.Drawing.Point(16, 14)
    $tip.Size = New-Object System.Drawing.Size(516, 96)
    $tip.Text = ("面板要读你名下的仓库列表，需要一个访问令牌。`r`n" +
        "GitLab 右上角头像 → Preferences → Access Tokens，`r`n" +
        "勾选 read_api 权限，创建后复制那串字符粘到下面。`r`n" +
        "令牌只存在本机，用 Windows 加密保存。")
    $dlg.Controls.Add($tip)

    $txt = New-Object System.Windows.Forms.TextBox
    $txt.Location = New-Object System.Drawing.Point(16, 122)
    $txt.Size = New-Object System.Drawing.Size(430, 26)
    $txt.UseSystemPasswordChar = $true
    $dlg.Controls.Add($txt)

    $btnOpen = New-Object System.Windows.Forms.Button
    $btnOpen.Text = '打开页面'
    $btnOpen.Location = New-Object System.Drawing.Point(454, 121)
    $btnOpen.Size = New-Object System.Drawing.Size(90, 28)
    $dlg.Controls.Add($btnOpen)

    $lblMsg = New-Object System.Windows.Forms.Label
    $lblMsg.Location = New-Object System.Drawing.Point(16, 158)
    $lblMsg.Size = New-Object System.Drawing.Size(516, 40)
    $lblMsg.ForeColor = [System.Drawing.Color]::FromArgb(191, 97, 106)
    $dlg.Controls.Add($lblMsg)

    $ok = New-Object System.Windows.Forms.Button
    $ok.Text = '验证并保存'
    $ok.Location = New-Object System.Drawing.Point(340, 210)
    $ok.Size = New-Object System.Drawing.Size(100, 30)
    $dlg.Controls.Add($ok)

    $cancel = New-Object System.Windows.Forms.Button
    $cancel.Text = '取消'
    $cancel.Location = New-Object System.Drawing.Point(444, 210)
    $cancel.Size = New-Object System.Drawing.Size(76, 30)
    $cancel.DialogResult = 'Cancel'
    $dlg.Controls.Add($cancel)
    $dlg.CancelButton = $cancel

    $script:TokenResult = $null

    $btnOpen.Add_Click({
        if ($script:GitLabBase) {
            Start-Process -FilePath ($script:GitLabBase + '/-/profile/personal_access_tokens')
        }
    })

    $ok.Add_Click({
        $t = $txt.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($t)) { $lblMsg.Text = '令牌不能空着'; return }
        $lblMsg.ForeColor = [System.Drawing.Color]::FromArgb(76, 86, 106)
        $lblMsg.Text = '正在验证…'
        [System.Windows.Forms.Application]::DoEvents()
        $v = Test-GitLabToken $t
        if (-not $v.Ok) {
            $lblMsg.ForeColor = [System.Drawing.Color]::FromArgb(191, 97, 106)
            $lblMsg.Text = ('验证失败：' + $v.Message + '  检查令牌权限是否含 read_api')
            return
        }
        [void](Save-StoredToken $t)
        $script:TokenResult = $t
        Write-Log ('GitLab 令牌已验证，当前账号 @' + $v.User) '#A3BE8C'
        $dlg.DialogResult = 'OK'
        $dlg.Close()
    })

    $txt.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) { $e.SuppressKeyPress = $true; $ok.PerformClick() }
    })

    [void]$dlg.ShowDialog($form)
    $dlg.Dispose()
    return $script:TokenResult
}

function Ensure-Token {
    $t = Get-StoredToken
    if ($t) { return $t }
    return (Request-GitLabToken)
}

# ---- 仓库列表 ----
function Get-ProjectsUrl {
    param([string]$Search, [bool]$OnlyMine)
    $u = $script:GitLabBase + '/api/v4/projects?simple=true&per_page=100&order_by=last_activity_at&sort=desc'
    if ($OnlyMine) { $u += '&membership=true' }
    if (-not [string]::IsNullOrWhiteSpace($Search)) { $u += '&search=' + [uri]::EscapeDataString($Search) }
    return $u
}

# 后台线程里跑的分页抓取
$script:ProjectBody = {
    param($s)
    try {
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
        $items = @()
        for ($page = 1; $page -le 10; $page++) {
            $u = $s.ApiUrl + '&page=' + $page
            $r = Invoke-RestMethod -Uri $u -Headers @{ 'PRIVATE-TOKEN' = $s.Token } -TimeoutSec 25
            if ($null -eq $r) { break }
            $batch = @($r)
            if ($batch.Count -eq 0) { break }
            $items += $batch
            if ($batch.Count -lt 100) { break }
        }
        $s.Projects = $items
        $s.Output = ''
        $s.Code = 0
    } catch {
        $msg = $_.Exception.Message
        try { if ($_.Exception.Response) { $msg = 'HTTP ' + [int]$_.Exception.Response.StatusCode + '：' + $msg } } catch { }
        $s.Output = $msg
        $s.Projects = @()
        $s.Code = -1
    } finally { $s.Done = $true }
}

function Get-VisibilityText {
    param($Vis)
    switch ([string]$Vis) {
        'private' { return '私有' }
        'internal' { return '内部' }
        'public' { return '公开' }
        default { return [string]$Vis }
    }
}

function Get-TargetPath {
    param($Project, [string]$Base)
    $rel = ([string]$Project.path_with_namespace).Replace('/', '\')
    return (Join-Path $Base $rel)
}

function Fill-ProjectGrid {
    $g = $script:CloneGrid
    if (-not $g) { return }
    $g.Rows.Clear()
    $base = [string]$script:CloneTargetBase
    foreach ($p in @($script:CloneProjects)) {
        $local = '—'
        try {
            if ($base -and (Test-Path -LiteralPath (Get-TargetPath $p $base))) { $local = '已有' }
        } catch { }
        $when = ''
        try { $when = ([datetime]$p.last_activity_at).ToLocalTime().ToString('MM-dd HH:mm') } catch { }
        $idx = $g.Rows.Add([string]$p.name, [string]$p.path_with_namespace, $when, (Get-VisibilityText $p.visibility), $local)
        $g.Rows[$idx].Tag = $p
        if ($local -eq '已有') {
            $g.Rows[$idx].DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 150)
        }
    }
}

function Load-Projects {
    param([string]$Search = '', [bool]$OnlyMine = $true)
    if (-not $script:GitLabBase) { Show-Err '没配 GitLab 地址，先在 team-config.json 里填 gitlabHost'; return }
    if (-not $script:GitLabToken) { return }
    $script:Sync.ApiUrl = (Get-ProjectsUrl $Search $OnlyMine)
    $script:Sync.Token = $script:GitLabToken
    $script:Sync.Projects = @()
    if ($script:CloneStatusLabel) { $script:CloneStatusLabel.Text = '正在读取仓库列表…' }
    $onDone = {
        param($s)
        if ($s.Code -ne 0) {
            if ($script:CloneStatusLabel) { $script:CloneStatusLabel.Text = '读取失败' }
            Write-Log ('读取仓库列表失败：' + $s.Output) '#BF616A'
            return
        }
        $script:CloneProjects = @($s.Projects)
        Fill-ProjectGrid
        if ($script:CloneStatusLabel) {
            $script:CloneStatusLabel.Text = ('共 ' + $script:CloneProjects.Count + ' 个仓库')
        }
    }
    if (-not (Start-Task -Label '读取仓库列表' -Body $script:ProjectBody -OnDone $onDone)) {
        if ($script:CloneStatusLabel) { $script:CloneStatusLabel.Text = '上一个操作还没结束' }
    }
}

# ---- 克隆对话框 ----
function Show-CloneDialog {
    $script:CloneProjects = @()
    $script:CloneTargetBase = $script:CloneRoot

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = '克隆公司仓库'
    $dlg.Size = New-Object System.Drawing.Size(780, 570)
    $dlg.StartPosition = 'CenterParent'
    $dlg.FormBorderStyle = 'FixedDialog'
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false
    $dlg.Font = $form.Font

    $txtSearch = New-Object System.Windows.Forms.TextBox
    $txtSearch.Location = New-Object System.Drawing.Point(12, 14)
    $txtSearch.Size = New-Object System.Drawing.Size(300, 26)
    $dlg.Controls.Add($txtSearch)

    $btnSearch = New-Object System.Windows.Forms.Button
    $btnSearch.Text = '搜索'
    $btnSearch.Location = New-Object System.Drawing.Point(318, 13)
    $btnSearch.Size = New-Object System.Drawing.Size(66, 26)
    $dlg.Controls.Add($btnSearch)

    $chkMine = New-Object System.Windows.Forms.CheckBox
    $chkMine.Text = '只看我参与的'
    $chkMine.Location = New-Object System.Drawing.Point(396, 16)
    $chkMine.Size = New-Object System.Drawing.Size(116, 22)
    $chkMine.Checked = $true
    $dlg.Controls.Add($chkMine)

    $btnReload = New-Object System.Windows.Forms.Button
    $btnReload.Text = '刷新'
    $btnReload.Location = New-Object System.Drawing.Point(524, 13)
    $btnReload.Size = New-Object System.Drawing.Size(66, 26)
    $dlg.Controls.Add($btnReload)

    $btnToken = New-Object System.Windows.Forms.Button
    $btnToken.Text = '换令牌'
    $btnToken.Location = New-Object System.Drawing.Point(598, 13)
    $btnToken.Size = New-Object System.Drawing.Size(80, 26)
    $dlg.Controls.Add($btnToken)

    $lblStatus = New-Object System.Windows.Forms.Label
    $lblStatus.Location = New-Object System.Drawing.Point(688, 16)
    $lblStatus.Size = New-Object System.Drawing.Size(70, 22)
    $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(76, 86, 106)
    $dlg.Controls.Add($lblStatus)
    $script:CloneStatusLabel = $lblStatus

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point(12, 48)
    $grid.Size = New-Object System.Drawing.Size(746, 330)
    $grid.ReadOnly = $true
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.SelectionMode = 'FullRowSelect'
    $grid.MultiSelect = $false
    $grid.AutoSizeColumnsMode = 'Fill'
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = 'FixedSingle'
    $grid.ColumnHeadersHeightSizeMode = 'DisableResizing'
    [void]$grid.Columns.Add('name', '仓库名')
    [void]$grid.Columns.Add('path', '路径（分组/项目）')
    [void]$grid.Columns.Add('when', '最近更新')
    [void]$grid.Columns.Add('vis', '可见性')
    [void]$grid.Columns.Add('local', '本地')
    $grid.Columns['name'].FillWeight = 22
    $grid.Columns['path'].FillWeight = 42
    $grid.Columns['when'].FillWeight = 16
    $grid.Columns['vis'].FillWeight = 10
    $grid.Columns['local'].FillWeight = 10
    foreach ($c in @('when', 'vis', 'local')) {
        $grid.Columns[$c].DefaultCellStyle.Alignment = 'MiddleCenter'
    }
    $dlg.Controls.Add($grid)
    $script:CloneGrid = $grid

    $lblTarget = New-Object System.Windows.Forms.Label
    $lblTarget.Text = '克隆到'
    $lblTarget.Location = New-Object System.Drawing.Point(12, 392)
    $lblTarget.Size = New-Object System.Drawing.Size(60, 22)
    $dlg.Controls.Add($lblTarget)

    $txtTarget = New-Object System.Windows.Forms.TextBox
    $txtTarget.Text = $script:CloneRoot
    $txtTarget.Location = New-Object System.Drawing.Point(76, 389)
    $txtTarget.Size = New-Object System.Drawing.Size(566, 26)
    $dlg.Controls.Add($txtTarget)

    $btnTarget = New-Object System.Windows.Forms.Button
    $btnTarget.Text = '浏览…'
    $btnTarget.Location = New-Object System.Drawing.Point(648, 388)
    $btnTarget.Size = New-Object System.Drawing.Size(110, 26)
    $dlg.Controls.Add($btnTarget)

    $rdoSsh = New-Object System.Windows.Forms.RadioButton
    $rdoSsh.Text = 'SSH（推荐）'
    $rdoSsh.Location = New-Object System.Drawing.Point(12, 428)
    $rdoSsh.Size = New-Object System.Drawing.Size(110, 22)
    $rdoSsh.Checked = ($script:CloneProtocol -ne 'https')
    $dlg.Controls.Add($rdoSsh)

    $rdoHttp = New-Object System.Windows.Forms.RadioButton
    $rdoHttp.Text = 'HTTPS'
    $rdoHttp.Location = New-Object System.Drawing.Point(128, 428)
    $rdoHttp.Size = New-Object System.Drawing.Size(90, 22)
    $rdoHttp.Checked = ($script:CloneProtocol -eq 'https')
    $dlg.Controls.Add($rdoHttp)

    $lblHint = New-Object System.Windows.Forms.Label
    $lblHint.Location = New-Object System.Drawing.Point(232, 430)
    $lblHint.Size = New-Object System.Drawing.Size(526, 20)
    $lblHint.ForeColor = [System.Drawing.Color]::FromArgb(120, 120, 120)
    $lblHint.Text = '双击某一行可以直接克隆'
    $dlg.Controls.Add($lblHint)

    $btnClone = New-Object System.Windows.Forms.Button
    $btnClone.Text = '克隆'
    $btnClone.Location = New-Object System.Drawing.Point(510, 470)
    $btnClone.Size = New-Object System.Drawing.Size(110, 32)
    $dlg.Controls.Add($btnClone)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = '取消'
    $btnCancel.Location = New-Object System.Drawing.Point(628, 470)
    $btnCancel.Size = New-Object System.Drawing.Size(110, 32)
    $btnCancel.DialogResult = 'Cancel'
    $dlg.Controls.Add($btnCancel)
    $dlg.CancelButton = $btnCancel

    $script:CloneResult = $null

    $doClone = {
        if ($grid.SelectedRows.Count -eq 0) {
            [void][System.Windows.Forms.MessageBox]::Show('先在列表里选一个仓库', '提示',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            return
        }
        $p = $grid.SelectedRows[0].Tag
        if (-not $p) { return }
        $base = $txtTarget.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($base)) {
            [void][System.Windows.Forms.MessageBox]::Show('填一下克隆到哪个目录', '提示',
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
            return
        }
        $script:CloneProtocol = if ($rdoHttp.Checked) { 'https' } else { 'ssh' }
        $target = Get-TargetPath $p $base
        $script:CloneRoot = $base
        try {
            $script:State | Add-Member -MemberType NoteProperty -Name 'cloneRoot' -Value $base -Force
            Save-State
        } catch { }
        $script:CloneResult = [pscustomobject]@{ Project = $p; Target = $target; Protocol = $script:CloneProtocol }
        $dlg.DialogResult = 'OK'
        $dlg.Close()
    }

    $btnClone.Add_Click($doClone)

    $grid.Add_CellDoubleClick({
        param($sender, $e)
        if ($e.RowIndex -ge 0) {
            $grid.ClearSelection()
            $grid.Rows[$e.RowIndex].Selected = $true
            & $doClone
        }
    })

    $txtTarget.Add_TextChanged({
        $script:CloneTargetBase = $txtTarget.Text.Trim()
    })

    $btnSearch.Add_Click({
        Load-Projects -Search $txtSearch.Text.Trim() -OnlyMine $chkMine.Checked
    })

    $txtSearch.Add_KeyDown({
        param($sender, $e)
        if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
            $e.SuppressKeyPress = $true
            Load-Projects -Search $txtSearch.Text.Trim() -OnlyMine $chkMine.Checked
        }
    })

    $btnReload.Add_Click({
        Load-Projects -Search $txtSearch.Text.Trim() -OnlyMine $chkMine.Checked
    })

    $chkMine.Add_CheckedChanged({
        Load-Projects -Search $txtSearch.Text.Trim() -OnlyMine $chkMine.Checked
    })

    $btnToken.Add_Click({
        $t = Request-GitLabToken
        if ($t) {
            $script:GitLabToken = $t
            Load-Projects -Search $txtSearch.Text.Trim() -OnlyMine $chkMine.Checked
        }
    })

    $btnTarget.Add_Click({
        $fb = New-Object System.Windows.Forms.FolderBrowserDialog
        $fb.Description = '选择克隆到哪个目录'
        if (Test-Path -LiteralPath $txtTarget.Text) { $fb.SelectedPath = $txtTarget.Text }
        if ($fb.ShowDialog($dlg) -eq [System.Windows.Forms.DialogResult]::OK) {
            $txtTarget.Text = $fb.SelectedPath
        }
        $fb.Dispose()
    })

    $dlg.Add_Shown({
        Load-Projects -Search '' -OnlyMine $true
    })

    $dlg.Add_FormClosed({
        $script:CloneGrid = $null
        $script:CloneStatusLabel = $null
    })

    $res = $dlg.ShowDialog($form)
    $out = $script:CloneResult
    $dlg.Dispose()
    return $out
}

function Do-Clone {
    Write-Banner '克隆公司仓库'
    if (-not $script:GitLabBase) {
        Show-Err "没配 GitLab 地址。`r`n`r`n打开 team-config.json，把 gitlabHost 填成公司 GitLab 的域名。"
        return
    }
    $tok = Ensure-Token
    if (-not $tok) { Set-Status '没有令牌，无法读取仓库列表'; return }
    $script:GitLabToken = $tok

    $res = Show-CloneDialog
    if (-not $res) { return }

    $p = $res.Project
    $url = [string]$p.ssh_url_to_repo
    if ($res.Protocol -eq 'https' -or [string]::IsNullOrWhiteSpace($url)) { $url = [string]$p.http_url_to_repo }
    $target = [string]$res.Target

    if (Test-Path -LiteralPath $target) {
        if (Test-IsRepo $target) {
            Write-Log ('本地已经有这个仓库了，直接打开：' + $target) '#EBCB8B'
            Set-Repo $target
            Write-Log '需要更新就点【拉取】' '#88C0D0'
            return
        }
        Show-Err ('目标目录已存在，但不是 Git 仓库：' + "`r`n" + $target + "`r`n`r`n换个位置，或手动删掉这个空目录。")
        return
    }

    $parent = Split-Path $target -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    Write-Banner ('克隆 ' + $p.path_with_namespace)
    Write-Log ('地址：' + $url) '#88C0D0'
    Write-Log ('目标：' + $target) '#88C0D0'

    $script:Sync.Exe = $script:GitExe
    $script:Sync.UseC = $false
    $script:Sync.WorkDir = $parent
    $script:Sync.Args = @('clone', $url, $target)
    $onDone = {
        param($s)
        if ($s.Code -eq 0) {
            $path = [string]$s.Args[2]
            if (Test-IsRepo $path) {
                Set-Repo $path
                Write-Log '克隆完成，已切到这个仓库' '#A3BE8C'
            }
        }
    }
    if (-not (Start-Task -Label '克隆' -Body $script:BodyTemplate -OnDone $onDone)) {
        Write-Log '有别的操作在跑，等它结束再来' '#EBCB8B'
    }
}

# ==================================================================
#  六、远端识别与防误推
# ==================================================================
function Get-RemoteList {
    param([string]$WorkDir)
    $list = @()
    if (-not $WorkDir) { return $list }
    $r = Invoke-GitSync $WorkDir @('remote', '-v')
    if ($r.Code -ne 0) { return $list }
    foreach ($line in ($r.Output -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $m = [regex]::Match($line, '^(\S+)\s+(\S+)\s+\((fetch|push)\)\s*$')
        if ($m.Success -and $m.Groups[3].Value -eq 'fetch') {
            $list += [pscustomobject]@{ Name = $m.Groups[1].Value; Url = $m.Groups[2].Value }
        }
    }
    return $list
}

function Get-UrlHost {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    if ($Url -match '^[^@/\s]+@([^:/\s]+):') { return $Matches[1] }
    if ($Url -match '^https?://([^/]+)') { return $Matches[1] }
    if ($Url -match '^ssh://[^@]+@([^:/]+)') { return $Matches[1] }
    return $Url
}

function Get-RepoEmail {
    param([string]$WorkDir)
    $r = Invoke-GitSync $WorkDir @('config', 'user.email')
    if ($r.Code -eq 0) { return $r.Output.Trim() }
    return ''
}

function Test-IsCompanyEmail {
    param([string]$Mail)
    if ([string]::IsNullOrWhiteSpace($Mail) -or [string]::IsNullOrWhiteSpace($script:CompanyDomain)) { return $false }
    return $Mail.Trim().ToLower().EndsWith('@' + $script:CompanyDomain.ToLower())
}

# 推送前把关：身份和远端对不上就拦
function Test-PushAllowed {
    param([string]$RemoteName)
    if (-not $script:Repo) { return $true }
    $ri = @($script:Remotes | Where-Object { $_.Name -eq $RemoteName })
    if ($ri.Count -eq 0) { return $true }
    $url = [string]$ri[0].Url
    $hostPart = Get-UrlHost $url
    $mail = Get-RepoEmail $script:Repo
    $companyMail = Test-IsCompanyEmail $mail

    if ($hostPart -match 'github\.com') {
        if ($companyMail) {
            Show-Err ("推送被拦下 —— 身份和远端正不上对：`r`n`r`n" +
                "当前提交身份：" + $mail + "（公司邮箱）`r`n" +
                "目标远端：" + $RemoteName + " → " + $hostPart + "`r`n`r`n" +
                "公司身份不能推 GitHub。个人项目请放到个人目录（如 D:\github），" +
                "那边会自动切个人身份；先跑一次「配置GitHub身份.bat」。")
            Write-Log ('>> 已拦截：公司邮箱不能推 GitHub（' + $url + '）') '#BF616A'
            return $false
        }
    }

    if (($hostPart -match [regex]::Escape($script:GitLabHost)) -and -not $companyMail) {
        $go = Confirm-Action ("提醒一下：`r`n`r`n当前提交身份 " + $mail + " 不是公司邮箱，`r`n" +
            "但你要推到公司 GitLab（" + $hostPart + "）。`r`n`r`n" +
            "这样提交记录里挂的是个人邮箱，可能不合规。仍然继续吗？")
        if (-not $go) {
            Write-Log '>> 已取消推送' '#EBCB8B'
            return $false
        }
    }
    return $true
}

function Update-Remotes {
    $script:Remotes = @(Get-RemoteList $script:Repo)
    return $script:Remotes
}

function Do-PushTo {
    param([string]$RemoteName)
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    if ([string]::IsNullOrWhiteSpace($RemoteName)) { return }
    Update-Remotes | Out-Null
    if (-not (Test-PushAllowed $RemoteName)) { return }

    Write-Banner ('推送到 ' + $RemoteName)
    $script:Sync.Exe = $script:GitExe
    $script:Sync.WorkDir = $script:Repo
    $script:Sync.UseC = $true
    $script:Sync.Args = @($RemoteName)
    $body = {
        param($s)
        try {
            try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
            $remote = [string]$s.Args[0]
            $br = (& $s.Exe -C $s.WorkDir rev-parse --abbrev-ref HEAD 2>&1 | Out-String).Trim()
            $prefix = ''
            if ($remote -eq 'origin') {
                & $s.Exe -C $s.WorkDir rev-parse --abbrev-ref '@{u}' 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    $argv = @('push', '-u', $remote, $br)
                    $prefix = ('（origin 还没关联上游，自动 push -u）' + "`r`n")
                } else { $argv = @('push') }
            } else {
                $argv = @('push', $remote, $br)
            }
            $out = & $s.Exe -C $s.WorkDir @argv 2>&1 | Out-String
            $s.Output = $prefix + $out
            $code = $LASTEXITCODE
            if ($null -eq $code) { $code = 0 }
            $s.Code = $code
        } catch {
            $s.Output = $_.Exception.Message
            $s.Code = -1
        } finally { $s.Done = $true }
    }
    Start-Task -Label ('推送到 ' + $RemoteName) -Body $body -OnDone $script:RefreshAfter | Out-Null
}

function Do-InstallHook {
    if (-not $script:Repo) { Show-Err '先选个仓库'; return }
    $gitDir = Join-Path $script:Repo '.git'
    if (-not (Test-Path -LiteralPath $gitDir)) {
        Show-Err '这个目录不是标准 Git 仓库（找不到 .git），装不了钩子'
        return
    }
    $hookDir = Join-Path $gitDir 'hooks'
    if (-not (Test-Path -LiteralPath $hookDir)) { New-Item -ItemType Directory -Path $hookDir -Force | Out-Null }
    $hookPath = Join-Path $hookDir 'pre-push'

    if (Test-Path -LiteralPath $hookPath) {
        if (-not (Confirm-Action '这个仓库已经有 pre-push 钩子了，覆盖掉吗？（原文件备份成 pre-push.bak）')) { return }
        Copy-Item -LiteralPath $hookPath -Destination ($hookPath + '.bak') -Force
    }

    $domain = $script:CompanyDomain
    $companyHost = if ($script:GitLabHost) { $script:GitLabHost } else { 'gitlab' }
    $lines = @(
        '#!/bin/sh'
        '# 防误推钩子（由 Git 面板生成）'
        '# 规则：公司邮箱只推公司仓库，个人邮箱只推 GitHub'
        'url="$2"'
        'me=$(git config user.email)'
        'case "$url" in'
        '  *github.com*)'
        '    case "$me" in'
        ('      *@' + $domain + ') echo "[拦截] 当前身份 $me 是公司邮箱，禁止推送到 GitHub"; exit 1 ;;')
        '    esac'
        '    ;;'
        ('  *' + $companyHost + '*)')
        '    case "$me" in'
        ('      *@' + $domain + ') : ;;')
        '      *) echo "[拦截] 当前身份 $me 不是公司邮箱，禁止推送到公司 GitLab"; exit 1 ;;'
        '    esac'
        '    ;;'
        'esac'
        'exit 0'
    )
    $content = ($lines -join "`n") + "`n"
    try {
        [System.IO.File]::WriteAllText($hookPath, $content, (New-Object System.Text.UTF8Encoding($false)))
        Write-Log ('已安装防误推钩子：' + $hookPath) '#A3BE8C'
        Write-Log ('规则：@' + $domain + ' 只能推 ' + $companyHost + '，其他身份只能推 GitHub') '#88C0D0'
        Set-Status '防误推钩子已安装'
    } catch {
        Show-Err ('写钩子失败：' + $_.Exception.Message)
    }
}

# ---------- 事件绑定 ----------
$btnPull.Add_Click({ Do-Pull })
$btnPush.Add_Click({ Do-Push })
$btnCommit.Add_Click({ Do-Commit $false })
$btnCommitPush.Add_Click({ Do-Commit $true })
$btnNewBranch.Add_Click({ Do-NewBranch })
$btnMerge.Add_Click({ Do-Merge })
$btnTag.Add_Click({ Do-Tag })
$btnUndo.Add_Click({ Do-UndoCommit })
$btnDiscard.Add_Click({ Do-Discard })
$btnStash.Add_Click({ Do-Stash })
$btnStashPop.Add_Click({ Do-StashPop })
$btnConflict.Add_Click({ Do-Conflict })
$btnLog.Add_Click({ Do-Log })
$btnRefresh.Add_Click({ Do-Refresh })
$btnInit.Add_Click({ Do-Init })
$btnFetch.Add_Click({ Do-Fetch })
$btnAddAll.Add_Click({ Do-AddAll })
$btnUnstage.Add_Click({ Do-Unstage })
$btnDeleteBranch.Add_Click({ Do-DeleteBranch })
$btnClone.Add_Click({
    try { Do-Clone }
    catch {
        Write-Log ('打开克隆面板失败：' + $_.Exception.Message) '#BF616A'
        Write-Log ('  出错位置：' + $_.InvocationInfo.PositionMessage) '#BF616A'
    }
})

$btnPushTo.Add_Click({
    try {
        if (-not $script:Repo) { Show-Err '先选个仓库'; return }
        Update-Remotes | Out-Null
        if ($script:Remotes.Count -eq 0) { Show-Err '这个仓库还没配远端，先 git remote add'; return }
        $menu = New-Object System.Windows.Forms.ContextMenuStrip
        foreach ($rem in $script:Remotes) {
            $item = $menu.Items.Add([string]$rem.Name + '   ' + (Get-UrlHost $rem.Url))
            $item.Tag = [string]$rem.Name
            $item.Add_Click({ param($snd, $ea) Do-PushTo ([string]$snd.Tag) })
        }
        [void]$menu.Show($btnPushTo, (New-Object System.Drawing.Point(0, $btnPushTo.Height)))
    } catch {
        Write-Log ('远端菜单出错：' + $_.Exception.Message) '#BF616A'
    }
})

$btnHook.Add_Click({
    try { Do-InstallHook }
    catch { Write-Log ('装钩子失败：' + $_.Exception.Message) '#BF616A' }
})

$btnSettings.Add_Click({
    try {
        if (-not (Test-Path -LiteralPath $script:ConfigPath)) {
            (@{ gitlabHost = ''; defaultBranch = 'main'; pullArgs = @('pull', '--rebase', '--autostash'); editor = 'code' } |
                ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $script:ConfigPath -Encoding UTF8
        }
        Start-Process -FilePath 'notepad.exe' -ArgumentList ('"' + $script:ConfigPath + '"')
        Write-Log ('配置文件：' + $script:ConfigPath + '（改完重启面板生效）') '#88C0D0'
    } catch { Show-Err $_.Exception.Message }
})

$btnBrowse.Add_Click({
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = '选择 Git 仓库目录'
    if ($script:Repo -and (Test-Path -LiteralPath $script:Repo)) { $dlg.SelectedPath = $script:Repo }
    if ($dlg.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        Set-Repo $dlg.SelectedPath
    }
    $dlg.Dispose()
})

$btnOpenDir.Add_Click({
    if ($script:Repo -and (Test-Path -LiteralPath $script:Repo)) {
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $script:Repo + '"')
    } else { Show-Err '先选个仓库' }
})

$cmbRepo.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter) {
        $e.SuppressKeyPress = $true
        Set-Repo $cmbRepo.Text
    }
})

$cmbRepo.Add_SelectedIndexChanged({
    if ($script:LoadingUi) { return }
    $p = [string]$cmbRepo.SelectedItem
    if ($p -and $p -ne $script:Repo) { Set-Repo $p }
})

$cmbBranch.Add_SelectedIndexChanged({
    if ($script:LoadingUi) { return }
    if (-not $script:Repo) { return }
    $b = [string]$cmbBranch.SelectedItem
    if ([string]::IsNullOrWhiteSpace($b)) { return }
    if ($b -eq $script:CurrentBranch) { return }
    Do-Checkout $b
})

$txtMsg.Add_KeyDown({
    param($sender, $e)
    if ($e.KeyCode -eq [System.Windows.Forms.Keys]::Enter -and $e.Control) {
        $e.SuppressKeyPress = $true
        Do-Commit $false
    }
})

# ---------- 定时器：轮询后台任务 ----------
$script:InTick = $false
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 120
$timer.Add_Tick({
    if ($script:InTick) { return }
    $script:InTick = $true
    try {
        if (-not $script:TaskBusy) { return }
        $finished = $false
        if ($script:Sync.Done) { $finished = $true }
        elseif ($script:PS) {
            $state = $script:PS.InvocationStateInfo.State
            if ($state -eq 'Completed' -or $state -eq 'Failed' -or $state -eq 'Stopped') { $finished = $true }
        }
        if (-not $finished) { return }
        if ($script:Handle) {
            try { $null = $script:PS.EndInvoke($script:Handle) } catch { }
            $script:Handle = $null
        }
        Complete-Task
    } finally {
        $script:InTick = $false
    }
})
$timer.Start()

# ---------- 启动 ----------
$form.Add_Shown({
    Write-Log ('git: ' + $script:GitExe) '#81A1C1'
    if (-not $script:GitExe) {
        Write-Log '没找到 git，先跑一次 install.ps1' '#BF616A'
        Show-Err "没检测到 Git。`r`n`r`n先双击「部署环境.bat」把 Git 装上，再回来打开面板。"
    } else {
        $n = & $script:GitExe config --global --get user.name
        $e = & $script:GitExe config --global --get user.email
        if (-not $n -or -not $e) {
            Write-Log '警告：还没配提交身份（user.name / user.email），提交会失败' '#EBCB8B'
        } else {
            Write-Log ('提交身份：' + $n + ' <' + $e + '>') '#81A1C1'
        }
    }

    # 最近仓库
    $recent = @($script:State.recent)
    foreach ($p in $recent) {
        if ($p -and (Test-Path -LiteralPath $p)) { [void]$cmbRepo.Items.Add($p) }
    }

    $initial = $RepoPath
    if (-not $initial -and $recent.Count -gt 0) { $initial = $recent[0] }
    if (-not $initial -and $PSScriptRoot) {
        $parent = Split-Path $PSScriptRoot -Parent
        if (Test-IsRepo $parent) { $initial = $parent }
    }
    if ($initial -and (Test-IsRepo $initial)) {
        Set-Repo $initial
    } else {
        Set-Status '选一个仓库开始'
    }

    if ($OpenClone) { Do-Clone }
})

$form.Add_FormClosing({
    param($sender, $e)
    try { $timer.Stop() } catch { }
    try { if ($script:PS) { $script:PS.Dispose() } } catch { }
})

[void]$form.ShowDialog()
$form.Dispose()
