#requires -Version 7.0

<#
.SYNOPSIS
    解析触发输入，得出该版本的目录名、构建号、channel 与添加日期。

.DESCRIPTION
    触发 workflow 时只填 update id / 语言 / edition。元信息来自三个来源：

      api.uupdump.net/listid.php         title / build / arch / created
      uupdump.net/selectlang.php?id=     channel 与该版本提供的语言列表
      uupdump.net/selectedition.php      该语言下可用的基础 edition

    channel 只存在于网页，API 不提供。页面上「Build information」区有
    Build / Architecture / Channel / Date added 四格，Channel 那一格的
    结构是 `Channel <div class="sub header">值</div>`。

    -Lang 与 -Edition 用于向网页查询并校验：语言不在 selectlang.php 的
    `<select name="pack">` 里、或 edition 不在该语言的 `name="edition[]"`
    里，都在这里失败。fetch-package.ps1 会再校验一次；这里先校验是为了
    在 resolve job（10 分钟超时）里就停下，不必等 build job。

    注意：页面的 Architecture 显示 `x64`，而 API 的 arch 是 `amd64`。
    两者命名不同，本脚本统一用 API 的 arch，不要混用。

    目录名推导规则：title 去掉括号、空格换成下划线，再接 arch。
    例如 https://uupdump.net/selectlang.php?id=bab760b5-2105-4bd9-ab02-ea89b4f03f2e
    的 `Windows 11, version 26H2 (26300.10253)` + amd64
    → `Windows_11,_version_26H2_26300.10253_amd64`

    台账（versions.json）里已有该 update id 时复用它的 dir，
    这样同一版本重复构建不会改目录名，已发布的 tag 保持稳定。
    其余元信息每次都重新查询，保证台账里的值是最新的。

    channel 进台账只为溯源，不参与目录名与 tag：目录名由 title 与 arch 决定。

    结果写成 step output，后续步骤据此抓包、命名产物、写台账：
    dir / build / arch / title / channel / dateAdded，以及页面原值
    lang（pack）与 edition —— fetch-package.ps1 用它们配合 -Prevalidated
    跳过 selectlang.php 与 selectedition.php 两次查询。

    只支持 PowerShell 7（pwsh）：CI 用 `shell: pwsh`，脚本开头的
    `#requires -Version 7.0` 会让 Windows PowerShell 5.1 直接拒绝执行。

    退出码：
      0  成功
      1  update id 查不到 / 响应无法解析 / channel 取不到 /
         语言或 edition 不可用 / 台账里同 id 记录冲突 /
         不同 update id 撞同一个 dir
      2  台账文件不存在
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$UpdateId,

    [Parameter(Mandatory = $true)]
    [string]$Lang,

    [Parameter(Mandatory = $true)]
    [string]$Edition,

    [string]$LedgerPath = 'versions.json'
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $LedgerPath -PathType Leaf)) {
    Write-Error "台账不存在: $LedgerPath" -ErrorAction Continue
    exit 2
}

# 变量名不能叫 $ledger：PowerShell 变量名大小写不敏感，会与参数冲突。
# 这里统一用 $doc。
$doc = Get-Content -LiteralPath $LedgerPath -Raw | ConvertFrom-Json
$known = @($doc.versions | Where-Object { $_.updateId -eq $UpdateId })

if ($known.Count -gt 1) {
    Write-Error "台账里有重复的 update id: $UpdateId"
    exit 1
}

# --- 向 UUP dump 查 title / arch / build / created --------------------

# listid.php 的 search 只认构建号，传 UUID 会返回 400 SEARCH_NO_RESULTS。
# 所以拉全量列表（1.6 MB / 约 9400 条）再按 uuid 精确过滤。
$uri = 'https://api.uupdump.net/listid.php'
Write-Host "GET $uri"
try {
    $resp = Invoke-WebRequest -Uri $uri
} catch {
    Write-Error "查询 UUP dump 失败: $($_.Exception.Message)"
    exit 1
}

$data = $resp.Content | ConvertFrom-Json
if ($data.response.error) {
    Write-Error "UUP dump 返回错误: $($data.response.error)"
    exit 1
}

$builds = @($data.response.builds)
if ($builds.Count -eq 0) {
    Write-Error "UUP dump 没有返回任何构建"
    exit 1
}

$hit = @($builds | Where-Object { $_.uuid -eq $UpdateId })
if ($hit.Count -eq 0) {
    Write-Error "UUP dump 上找不到这个 update id: $UpdateId"
    exit 1
}
if ($hit.Count -gt 1) {
    Write-Error "UUP dump 返回了多个同名 update id: $UpdateId"
    exit 1
}

$title = $hit[0].title
$arch = $hit[0].arch
$build = $hit[0].build

if (-not $title -or -not $arch -or -not $build) {
    Write-Error "UUP dump 返回的记录缺字段: title=$title arch=$arch build=$build"
    exit 1
}

# created 是 unix 秒；全量 9428 条里有 394 条为 null，所以必须容错，
# 不能假设一定有值。
if ($hit[0].created) {
    $dateAdded = [DateTimeOffset]::FromUnixTimeSeconds([int64]$hit[0].created) |
        ForEach-Object { $_.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') }
} else {
    $dateAdded = ''
    Write-Host "UUP dump 未提供 created，台账里 dateAdded 记为空"
}

# --- 向网页查 channel 与语言列表 --------------------------------------

$pageUri = "https://uupdump.net/selectlang.php?id=$UpdateId"
Write-Host "GET $pageUri"
try {
    $page = Invoke-WebRequest -Uri $pageUri
} catch {
    Write-Error "抓取 selectlang.php 失败: $($_.Exception.Message)"
    exit 1
}

$m = [regex]::Match(
    $page.Content,
    'Channel\s*<div class="sub header">\s*(.*?)\s*</div>',
    [System.Text.RegularExpressions.RegexOptions]::Singleline
)
if (-not $m.Success) {
    Write-Error "页面里找不到 Channel 字段，网页结构可能已变: $pageUri"
    exit 1
}

# 去掉可能残留的标签再 trim。channel 值原样保留，不做拆分。
$channel = ($m.Groups[1].Value -replace '<[^>]+>', '').Trim()
if (-not $channel) {
    Write-Error "解析到的 Channel 为空: $pageUri"
    exit 1
}

# --- 校验 -Lang：该版本提供的语言列表 ---------------------------------

# 语言列表在同一个页面的 <select name="pack"> 里，不用再抓一次。
$packBlock = [regex]::Match(
    $page.Content,
    '<select[^>]*name="pack"[^>]*>(.*?)</select>',
    [System.Text.RegularExpressions.RegexOptions]::Singleline
)
if (-not $packBlock.Success) {
    Write-Error "页面里找不到语言下拉框（select name=pack），网页结构可能已变: $pageUri"
    exit 1
}

$langPairs = @(
    [regex]::Matches($packBlock.Groups[1].Value, '<option[^>]*value="([^"]*)"[^>]*>(.*?)</option>', 'Singleline') |
        ForEach-Object {
            [pscustomobject]@{
                Value = $_.Groups[1].Value
                Label = (($_.Groups[2].Value -replace '<[^>]+>', '') -replace '\s+', ' ').Trim()
            }
        } |
        Where-Object { $_.Value }
)
if ($langPairs.Count -eq 0) {
    Write-Error "selectlang.php 没有给出任何语言，网页结构可能已变: $pageUri"
    exit 1
}

$langValues = @($langPairs | ForEach-Object { $_.Value })
if ($langValues -notcontains $Lang) {
    $fancy = @{}
    foreach ($p in $langPairs) { $fancy[$p.Value] = $p.Label }
    $lines = foreach ($v in $langValues) { "    {0,-12} {1}" -f $v, $fancy[$v] }
    Write-Error ("语言 '$Lang' 不在该 update id 提供的语言列表里。`n" +
        "  可用的语言（$($langValues.Count) 个）:`n" +
        ($lines -join "`n")) -ErrorAction Continue
    exit 1
}

# -contains / -eq 大小写不敏感，命中后取页面上的原值，后续查询用原值。
$langKey = @($langValues | Where-Object { $_ -eq $Lang })[0]
Write-Host "语言 '$Lang' 有效（该版本共 $($langValues.Count) 种语言）"

# --- 校验 -Edition：该语言下可用的基础 edition ------------------------

$edUri = "https://uupdump.net/selectedition.php?id=$UpdateId&pack=$langKey"
Write-Host "GET $edUri"
try {
    $edPage = Invoke-WebRequest -Uri $edUri
} catch {
    Write-Error "抓取 edition 列表失败: $($_.Exception.Message)"
    exit 1
}

$edPairs = @(
    [regex]::Matches($edPage.Content, 'name="edition\[\]"\s+value="([^"]+)"[^>]*>\s*<label>(.*?)</label>', 'Singleline') |
        ForEach-Object {
            [pscustomobject]@{
                Value = $_.Groups[1].Value
                Label = (($_.Groups[2].Value -replace '<[^>]+>', '') -replace '\s+', ' ').Trim()
            }
        }
)
if ($edPairs.Count -eq 0) {
    Write-Error "selectedition.php 没有给出任何 edition，网页结构可能已变: $edUri"
    exit 1
}

# edition 参数大小写无关：PROFESSIONAL / professional / Professional 等价。
$edValues = @($edPairs | ForEach-Object { $_.Value })
$edMatch = @($edValues | Where-Object { $_ -eq $Edition.ToUpperInvariant() })
if ($edMatch.Count -eq 0) {
    $lines = foreach ($p in $edPairs) { "    {0,-24} {1}" -f $p.Value, $p.Label }
    Write-Error ("edition '$Edition' 在语言 '$Lang' 下不可用。`n" +
        "  可用的基础 edition（$($edValues.Count) 个）:`n" +
        ($lines -join "`n")) -ErrorAction Continue
    exit 1
}

$edKey = $edMatch[0]
$edLabel = ($edPairs | Where-Object { $_.Value -eq $edKey } | Select-Object -First 1).Label
Write-Host "edition '$Edition' 有效（$edKey / $edLabel）"

Write-Host "从 UUP dump 查到: title=$title arch=$arch build=$build created=$dateAdded"
Write-Host "channel=$channel"

# --- 目录名 -----------------------------------------------------------

if ($known.Count -eq 1) {
    $dir = $known[0].dir
    Write-Host "台账已有该版本，复用 dir=$dir"
} else {
    # 目录名：去括号、空格换下划线、接 arch
    $slug = ($title -replace '[()]', '') -replace '\s+', '_'
    $slug = ($slug -replace '_+', '_').Trim('_')
    $dir = "${slug}_${arch}"

    Write-Host "推导目录名: $dir"
}

# tag 就是 dir，所以两个不同 update id 撞同一个 dir 会争同一个 tag。
# 这种情况必须在这里停下，而不是等发布时才发现。
$clash = @($doc.versions | Where-Object { $_.dir -eq $dir -and $_.updateId -ne $UpdateId })
if ($clash.Count -gt 0) {
    Write-Error "目录名已被另一个 update id 占用: dir=$dir 已被 $($clash[0].updateId) 使用"
    exit 1
}

# --- 交给后续步骤 -----------------------------------------------------

$outputs = [ordered]@{
    dir       = $dir
    build     = $build
    arch      = $arch
    title     = $title
    channel   = $channel
    dateAdded = $dateAdded
    # 页面原值，供 fetch-package.ps1 配合 -Prevalidated 跳过重复查询
    lang      = $langKey
    edition   = $edKey
}
foreach ($k in $outputs.Keys) {
    if ($env:GITHUB_OUTPUT) {
        "$k=$($outputs[$k])" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8NoBOM
    }
}
Write-Host "dir=$dir build=$build channel=$channel lang=$langKey edition=$edKey"

exit 0
