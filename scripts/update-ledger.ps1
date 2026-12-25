#requires -Version 7.0

<#
.SYNOPSIS
    校验抓到的包，并把这次构建记进 versions.json。

.DESCRIPTION
    台账由 CI 维护，不手工编辑。这个脚本做两件事：

    1. 交叉校验：uup_download_windows.cmd 的 title 行形如
       `title <构建号>_<arch>_<lang>_<edition>_<setid前8位> download`，
       包含构建号与 UUP set id 的前 8 位。任一对不上就失败——
       台账或抓取参数有错时，在打包前停下，而不是打出错的 tag。
       例如 https://uupdump.net/selectlang.php?id=bab760b5-2105-4bd9-ab02-ea89b4f03f2e
       的包（zh-cn / PROFESSIONAL）里是
       `title 26300.10253_amd64_zh-cn_professional_bab760b5 download`。

       同时核对包内 ConvertConfig.ini：StartVirtual 必须为 1，
       vAutoEditions 必须覆盖请求的虚拟 edition。autodl=2 拿到的包
       StartVirtual=0、vAutoEditions 为空，转换器不报错，ISO 少掉全部
       虚拟 edition，体积也未必低于阈值 —— 只有校验配置才拦得住。

    2. 写台账：该 update id 已存在则更新 lastBuild，否则追加一条。
       记录 updateId / lang / edition / arch / build / title / channel /
       dateAdded / dir / state / config（实际提交的表单参数与虚拟
       edition），以及 lastBuild（run id、日期、ISO 文件名与字节数）。

       state 默认写 built —— ISO 已校验通过、但 Release 还没发布。发布由
       publish job 完成后调用 mark-published.ps1 翻成 available。这样发布
       失败时台账不会声称该版本可用。

       lang 与 edition 记的是提交给 UUP dump 的页面原值（pack 与
       name="edition[]" 的 value），不是触发表单里的原始输入。

       channel 来自 UUP dump 网页（API 不提供），只作溯源，不参与
       目录名与 tag。dateAdded 是 UUP dump 的 created，可能为 null。

    只支持 PowerShell 7（pwsh）：CI 用 `shell: pwsh`，脚本开头的
    `#requires -Version 7.0` 会让 Windows PowerShell 5.1 直接拒绝执行。

    退出码：
      0  成功
      1  包与预期不符 / 配置不对 / 台账写不进去
      2  台账文件不存在
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$UpdateId,

    [Parameter(Mandatory = $true)]
    [string]$Lang,

    [Parameter(Mandatory = $true)]
    [string]$Edition,

    [Parameter(Mandatory = $true)]
    [string]$Dir,

    [Parameter(Mandatory = $true)]
    [string]$Build,

    [Parameter(Mandatory = $true)]
    [string]$Arch,

    [Parameter(Mandatory = $true)]
    [string]$Title,

    [Parameter(Mandatory = $true)]
    [string]$Channel,

    # UUP dump 的 created 可能为 null（全量 9428 条里有 394 条为 null），
    # 所以允许空值
    [string]$DateAdded = '',

    # 实际提交给 UUP dump 的表单参数。由 fetch-package.ps1 的 step output
    # 传入 —— 记真提交的值，而不是脚本默认值。
    [int]$Autodl = 3,
    [int]$Updates = 1,
    [int]$Cleanup = 1,
    [int]$Netfx = 1,
    [int]$Esd = 1,

    # 请求的虚拟 edition，用于校验包内 vAutoEditions。
    # 默认空：没请求虚拟 edition 时包里 StartVirtual 应为 0，
    # 校验逻辑据此分支。列表由 fetch-package.ps1 的 step output 传入。
    [string[]]$VirtualEditions = @(),

    [Parameter(Mandatory = $true)]
    [string]$IsoPath,

    # 台账里的 state。默认 built：ISO 已校验通过，但 Release 还没发布。
    # publish job 在发布成功后用 mark-published.ps1 翻成 available，
    # 所以台账里的 available 一定意味着真的发布了。
    [ValidateSet('built', 'available')]
    [string]$State = 'built',

    [string]$LedgerPath = 'versions.json'
)

$ErrorActionPreference = 'Stop'

# CI 用 step output 传的是逗号连接的单个字符串，而 PowerShell 不会把
# 'A,B,C' 自动拆成数组（会当成一个元素）。这里统一展开，两种传法都能用。
$VirtualEditions = @(
    $VirtualEditions |
        ForEach-Object { $_ -split ',' } |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ }
)

if (-not (Test-Path -LiteralPath $LedgerPath -PathType Leaf)) {
    Write-Error "台账不存在: $LedgerPath" -ErrorAction Continue
    exit 2
}

# --- 交叉校验 ---------------------------------------------------------

$cmd = Join-Path 'versions' $Dir 'uup_download_windows.cmd'
if (-not (Test-Path -LiteralPath $cmd -PathType Leaf)) {
    Write-Error "生成脚本不存在: $cmd"
    exit 1
}

$titleLine = Get-Content -LiteralPath $cmd |
    Where-Object { $_ -match '^\s*title\s' } |
    Select-Object -First 1

if (-not $titleLine) {
    Write-Error "生成脚本里找不到 title 行: $cmd"
    exit 1
}

if ($titleLine -notmatch 'title\s+(\d+\.\d+)_.*_([0-9a-f]{8})\s+download') {
    Write-Error "生成脚本的 title 行无法解析: $($titleLine.Trim())"
    exit 1
}

$genBuild = $Matches[1]
$genSetId = $Matches[2]

if ($genBuild -ne $Build) {
    Write-Error "构建号不一致：预期 $Build，包里是 $genBuild。"
    exit 1
}

# 显式 OrdinalIgnoreCase：与 resolve-version.ps1 用 -eq 校验 update id 的行为
# 一致，set id 只差大小写不算不一致。
if (-not $UpdateId.StartsWith($genSetId, [System.StringComparison]::OrdinalIgnoreCase)) {
    Write-Error "UUP set id 不一致：预期 $UpdateId，包里是 $genSetId…。"
    exit 1
}

Write-Host "校验通过：$($titleLine.Trim())"

# --- 校验转换器配置 ---------------------------------------------------

# autodl=2 拿到的包 StartVirtual=0、vAutoEditions 为空，产出的 ISO 少掉全部
# 虚拟 edition，转换器不报错、体积也未必低于阈值。所以在这里核对包内配置。
#
# 关闭虚拟 edition 是合法选择，此时 StartVirtual=0 才是对的，
# 所以校验按是否请求了虚拟 edition 分支。
$ini = Join-Path 'versions' $Dir 'ConvertConfig.ini'
if (-not (Test-Path -LiteralPath $ini -PathType Leaf)) {
    Write-Error "包里没有 ConvertConfig.ini: $ini"
    exit 1
}

$iniText = Get-Content -LiteralPath $ini -Raw

function Get-IniValue {
    param([string]$Text, [string]$Key)
    $m = [regex]::Match($Text, "(?m)^\s*$([regex]::Escape($Key))\s*=\s*(.*?)\s*$")
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

$startVirtual = Get-IniValue -Text $iniText -Key 'StartVirtual'
$wantSet = @($VirtualEditions | ForEach-Object { $_.Trim() } | Where-Object { $_ })

if ($wantSet.Count -eq 0) {
    # 没请求虚拟 edition：包里不该启动它。
    if ($startVirtual -eq '1') {
        Write-Error "未请求虚拟 edition，但包的 StartVirtual=1：ISO 会多出未预期的 edition。"
        exit 1
    }
    Write-Host "配置校验通过：未启用虚拟 edition（StartVirtual=$startVirtual）"
} else {
    if ($startVirtual -ne '1') {
        Write-Error "包的 StartVirtual=$startVirtual（应为 1）：虚拟 edition 不会被创建，ISO 会少 edition。"
        exit 1
    }

    # vAutoEditions 必须覆盖我们请求的虚拟 edition。包里的顺序可能不同，
    # 所以按集合比较。
    $iniEditions = Get-IniValue -Text $iniText -Key 'vAutoEditions'
    $iniSet = @($iniEditions -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    $missing = @($wantSet | Where-Object { $iniSet -notcontains $_ })
    if ($missing.Count -gt 0) {
        Write-Error "包的 vAutoEditions 缺少请求的虚拟 edition: $($missing -join ', ')"
        exit 1
    }

    Write-Host "配置校验通过：StartVirtual=1，虚拟 edition $($wantSet.Count) 个全部在包里"
}

# --- 写台账 -----------------------------------------------------------

$iso = Get-Item -LiteralPath $IsoPath
# 变量名不能叫 $ledger：PowerShell 变量名大小写不敏感，会与参数冲突。
# 这里用 $doc，且把 versions 重建为可变数组 —— ConvertFrom-Json 给的
# 单元素数组是固定的，+= 在空数组上会静默失败。
$doc = Get-Content -LiteralPath $LedgerPath -Raw | ConvertFrom-Json
$list = [System.Collections.ArrayList]::new()
foreach ($v in @($doc.versions)) { [void]$list.Add($v) }

$entry = @($list | Where-Object { $_.updateId -eq $UpdateId })
if ($entry.Count -gt 1) {
    Write-Error "台账里有重复的 update id: $UpdateId"
    exit 1
}

$record = [ordered]@{
    updateId  = $UpdateId
    lang      = $Lang
    edition   = $Edition
    arch      = $Arch
    build     = $Build
    title     = $Title
    channel   = $Channel
    dateAdded = $DateAdded
    dir       = $Dir
    state     = $State
    config    = [ordered]@{
        autodl          = $Autodl
        updates         = $Updates
        cleanup         = $Cleanup
        netfx           = $Netfx
        esd             = $Esd
        virtualEditions = @($VirtualEditions)
    }
    lastBuild = [ordered]@{
        runId = $env:GITHUB_RUN_ID
        date  = (Get-Date).ToString('yyyy-MM-dd')
        iso   = $iso.Name
        bytes = $iso.Length
    }
}

if ($entry.Count -eq 1) {
    $idx = $list.IndexOf($entry[0])
    $list[$idx] = $record
    Write-Host "更新台账条目: $UpdateId"
} else {
    [void]$list.Add($record)
    Write-Host "追加台账条目: $UpdateId"
}

$out = [ordered]@{ versions = @($list) }
$json = $out | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($LedgerPath, $json, [System.Text.UTF8Encoding]::new($false))

Write-Host "已写入 $LedgerPath（state=$State，ISO $($iso.Name) = $($iso.Length) bytes）"
exit 0
