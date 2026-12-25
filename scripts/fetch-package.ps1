#requires -Version 7.0

<#
.SYNOPSIS
    从 UUP dump 抓取某个版本的下载脚本包，解压到 versions/<目录名>/。

.DESCRIPTION
    版本目录不随仓库提交，由 CI 运行时抓取。

    脚本沿 UUP dump 的三个页面链式取值，每一步都用上一步的结果校验输入，
    不硬编码任何 edition 或选项：

      1. selectlang.php?id=<id>
         校验 update id，读出该版本提供的语言列表（<select name="pack">）。
      2. selectedition.php?id=<id>&pack=<lang>
         校验语言，读出该语言下可用的基础 edition（name="edition[]"）。
         必须带 pack —— 不带（pack=0）时页面不渲染 edition 列表。
      3. download.php?id=<id>&pack=<lang>&edition=<edition>
         校验 edition，读出构建选项与该 edition 支持的虚拟 edition。

    CI 里第 1、2 步由 resolve-version.ps1 先做过，并把它拿到的页面原值
    （pack / edition）作为 step output 传进来，配合 -Prevalidated 跳过这两次
    查询；不带 -Prevalidated 时脚本自己完整校验，本地单独跑也能用。

    edition 与虚拟 edition 的可用性随语言和版本变化，不能写死。以
    https://uupdump.net/selectlang.php?id=bab760b5-2105-4bd9-ab02-ea89b4f03f2e 为例：
      - zh-cn 下有 CORE / CORECOUNTRYSPECIFIC / PROFESSIONAL，没有 PROFESSIONALN；
        PROFESSIONAL 有 7 个虚拟 edition，CORE 只有 CoreSingleLanguage
      - en-us / de-de / fr-fr 下多出 COREN 与 PROFESSIONALN；
        PROFESSIONALN 的虚拟 edition 是 4 个 N 变体，COREN 没有虚拟 edition
      - ja-jp 下只有 CORE 与 PROFESSIONAL
      - neutral 下只有 APP，且没有虚拟 edition

    抓包时提交的构建选项默认取自第 3 步页面的勾选状态，也可通过
    -Updates / -Cleanup / -Netfx / -Esd 逐个覆盖（0 或 1）；
    虚拟 edition 按 -VirtualEditions 决定：

      -VirtualEditions 留空     用该 edition 支持的全部，并打印提示
      -VirtualEditions 指定     逐个核对，不支持的显式报错并列出支持列表
      -NoVirtualEditions        不创建虚拟 edition，autodl 降为 2

    实际提交的表单参数与虚拟 edition 列表会写成 step output，供
    update-ledger.ps1 记进台账 —— 台账记的必须是这次真提交的值。

    只支持 PowerShell 7（pwsh）：CI 用 `shell: pwsh`，脚本开头的
    `#requires -Version 7.0` 会让 Windows PowerShell 5.1 直接拒绝执行。

    退出码：
      0  成功
      1  update id / 语言 / edition 无效 / 抓取失败 / 响应不是 zip /
         解压后缺文件 / 指定的虚拟 edition 不被支持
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

    # 要创建的虚拟 edition。留空表示用该 edition 支持的全部。
    # CI 用 step output 传的是逗号连接的字符串，所以这里统一展开。
    [string[]]$VirtualEditions = @(),

    # 不创建虚拟 edition。autodl 降为 2，包里 StartVirtual 会是 0。
    [switch]$NoVirtualEditions,

    # -Lang / -Edition 已由 resolve-version.ps1 校验并规范化为页面原值，
    # 跳过第 1、2 步的两次页面查询。不带这个开关时脚本自己完整校验，
    # 本地单独跑也能用。
    [switch]$Prevalidated,

    # 构建选项覆盖值：$null / '' 表示跟随页面勾选状态，1 或 0 表示强制覆盖。
    [Nullable[int]]$Updates,
    [Nullable[int]]$Cleanup,
    [Nullable[int]]$Netfx,
    [Nullable[int]]$Esd,

    [string]$DestRoot = 'versions'
)

$ErrorActionPreference = 'Stop'

# CI 传的是逗号连接的单个字符串，PowerShell 不会自动拆成数组。
$VirtualEditions = @(
    $VirtualEditions |
        ForEach-Object { $_ -split ',' } |
        ForEach-Object { $_.Trim() } |
        Where-Object { $_ }
)

# --- 工具函数 ---------------------------------------------------------

# 站点对无效输入返回 400，页面标题是 `Error - UUP dump`；Invoke-WebRequest
# 会把它抛成异常，所以按页面标题判断。
function Get-UupPage {
    param([string]$Uri, [string]$What)

    Write-Host "GET $Uri"
    $resp = $null
    try {
        $resp = Invoke-WebRequest -Uri $Uri
    } catch {
        # 站点用 4xx/5xx 表示无效输入，这里统一按"该输入无效"处理，
        # 具体是哪个参数由调用方根据 $What 措辞。
        Write-Error "$What 无效或不可用（站点返回错误）。`n  URL: $Uri" -ErrorAction Continue
        exit 1
    }

    $t = [regex]::Match($resp.Content, '(?s)<title>(.*?)</title>')
    if ($t.Success -and $t.Groups[1].Value -match 'Error') {
        Write-Error "$What 无效或不可用（页面标题: $($t.Groups[1].Value.Trim())）。`n  URL: $Uri" -ErrorAction Continue
        exit 1
    }

    return $resp.Content
}

function Format-Choices {
    param([string[]]$Values, $Fancy)
    $lines = foreach ($v in $Values) {
        $f = if ($Fancy -and $Fancy.$v) { $Fancy.$v } else { '' }
        "    {0,-24} {1}" -f $v, $f
    }
    return ($lines -join "`n")
}

# --- 第 1、2 步：校验 update id / 语言 / edition ------------------------

if ($Prevalidated) {
    # resolve-version.ps1 已校验并给出页面原值，这两步的两次查询可以省掉。
    if (-not $Lang -or -not $Edition) {
        Write-Error "指定了 -Prevalidated，但 -Lang / -Edition 为空。" -ErrorAction Continue
        exit 1
    }

    $edKey = $Edition
    Write-Host "输入已由 resolve-version.ps1 校验：pack=$Lang edition=$edKey（跳过 selectlang.php 与 selectedition.php）"
} else {
    $langHtml = Get-UupPage -Uri "https://uupdump.net/selectlang.php?id=$UpdateId" -What 'update id'

    $langPairs = @(
        [regex]::Matches($langHtml, '<option[^>]*value="([^"]*)"[^>]*>(.*?)</option>', 'Singleline') |
            ForEach-Object {
                [pscustomobject]@{
                    Value = $_.Groups[1].Value
                    Label = (($_.Groups[2].Value -replace '<[^>]+>', '') -replace '\s+', ' ').Trim()
                }
            } |
            Where-Object { $_.Value }
    )

    if ($langPairs.Count -eq 0) {
        Write-Error "selectlang.php 没有给出任何语言，网页结构可能已变。" -ErrorAction Continue
        exit 1
    }

    $langValues = @($langPairs | ForEach-Object { $_.Value })
    if ($langValues -notcontains $Lang) {
        $fancy = @{}
        foreach ($p in $langPairs) { $fancy[$p.Value] = $p.Label }
        Write-Error ("语言 '$Lang' 不在该 update id 提供的语言列表里。`n" +
            "  可用的语言（$($langValues.Count) 个）:`n" +
            (Format-Choices -Values $langValues -Fancy $fancy)) -ErrorAction Continue
        exit 1
    }

    Write-Host "update id 有效，语言 '$Lang' 有效（该版本共 $($langValues.Count) 种语言）"

    $edHtml = Get-UupPage -Uri "https://uupdump.net/selectedition.php?id=$UpdateId&pack=$Lang" -What "语言 '$Lang'"

    $edPairs = @(
        [regex]::Matches($edHtml, 'name="edition\[\]"\s+value="([^"]+)"[^>]*>\s*<label>(.*?)</label>', 'Singleline') |
            ForEach-Object {
                [pscustomobject]@{
                    Value = $_.Groups[1].Value
                    Label = (($_.Groups[2].Value -replace '<[^>]+>', '') -replace '\s+', ' ').Trim()
                }
            } |
            Where-Object { $_.Value }
    )

    if ($edPairs.Count -eq 0) {
        Write-Error "selectedition.php 没有给出任何 edition，网页结构可能已变。" -ErrorAction Continue
        exit 1
    }

    $edValues = @($edPairs | ForEach-Object { $_.Value })
    # edition 参数大小写无关：PROFESSIONAL / professional / Professional 等价。
    $edMatch = @($edValues | Where-Object { $_ -eq $Edition.ToUpperInvariant() })
    if ($edMatch.Count -eq 0) {
        $fancy = @{}
        foreach ($p in $edPairs) { $fancy[$p.Value] = $p.Label }
        Write-Error ("edition '$Edition' 在语言 '$Lang' 下不可用。`n" +
            "  可用的基础 edition（$($edValues.Count) 个）:`n" +
            (Format-Choices -Values $edValues -Fancy $fancy)) -ErrorAction Continue
        exit 1
    }

    $edKey = $edMatch[0]
    $edLabel = ($edPairs | Where-Object { $_.Value -eq $edKey } | Select-Object -First 1).Label
    Write-Host "edition '$Edition' 有效（$edLabel）"
}

# --- 第 3 步：取构建选项与虚拟 edition --------------------------------

$dlHtml = Get-UupPage -Uri "https://uupdump.net/download.php?id=$UpdateId&pack=$Lang&edition=$edKey" -What "edition '$Edition'"

# 构建选项默认取页面上的勾选状态，不硬编码；显式传入覆盖值时改用覆盖值。
$overrides = [ordered]@{
    updates = $Updates
    cleanup = $Cleanup
    netfx   = $Netfx
    esd     = $Esd
}

$formFlags = [ordered]@{}
$applied = @()
foreach ($name in @('updates', 'cleanup', 'netfx', 'esd')) {
    $m = [regex]::Match($dlHtml, "<input[^>]*name=`"$name`"[^>]*>")
    if (-not $m.Success) {
        Write-Error "download.php 缺少构建选项 '$name'，网页结构可能已变。" -ErrorAction Continue
        exit 1
    }
    # 未勾选的复选框不提交，所以未勾选即 0。
    $fromPage = if ($m.Value -match 'checked') { 1 } else { 0 }
    $ov = $overrides[$name]
    if ($null -ne $ov) {
        if ($ov -notin @(0, 1)) {
            Write-Error "构建选项 '$name' 只能是 0 或 1，收到: $ov" -ErrorAction Continue
            exit 1
        }
        $formFlags[$name] = $ov
        $applied += "$name=$ov（覆盖页面 $fromPage）"
    } else {
        $formFlags[$name] = $fromPage
        $applied += "$name=$fromPage"
    }
}

$supported = @(
    [regex]::Matches($dlHtml, 'name="virtualEditions\[\]"\s+value="([^"]+)"') |
        ForEach-Object { $_.Groups[1].Value } |
        Select-Object -Unique
)

Write-Host "构建选项: $($applied -join '  ')"
Write-Host "该 edition 支持 $($supported.Count) 个虚拟 edition: $($supported -join ', ')"

# --- 决定提交哪些虚拟 edition -----------------------------------------

if ($NoVirtualEditions) {
    $chosen = @()
    $autodl = 2
    Write-Host "已指定 -NoVirtualEditions：不创建虚拟 edition，autodl=2"
} else {
    if ($supported.Count -eq 0) {
        Write-Error "该 edition 没有提供任何虚拟 edition，但未指定 -NoVirtualEditions。" -ErrorAction Continue
        exit 1
    }

    # autodl=3 才会创建额外 edition；这是 StartVirtual=1 的前提。
    $autodl = 3

    if ($VirtualEditions.Count -eq 0) {
        $chosen = $supported
        Write-Host "未指定虚拟 edition，默认启用该 edition 支持的全部 $($chosen.Count) 个。"
        Write-Host "如需子集，用 -VirtualEditions 指定（可选: $($supported -join ', ')）"
    } else {
        # 不支持的必须显式报错，并给出支持列表 —— 静默丢弃会让人以为
        # 镜像里有某个 edition。
        $bad = @($VirtualEditions | Where-Object { $supported -notcontains $_ })
        if ($bad.Count -gt 0) {
            Write-Error ("指定的虚拟 edition 不被 edition '$Edition' 支持: $($bad -join ', ')`n" +
                "  该 edition 支持的虚拟 edition（$($supported.Count) 个）:`n" +
                (Format-Choices -Values $supported)) -ErrorAction Continue
            exit 1
        }
        $chosen = $VirtualEditions
        Write-Host "使用指定的 $($chosen.Count) 个虚拟 edition: $($chosen -join ', ')"
    }
}

# --- 抓取 -------------------------------------------------------------

$form = @("autodl=$autodl")
foreach ($k in $formFlags.Keys) { $form += "$k=$($formFlags[$k])" }
foreach ($ve in $chosen) { $form += "virtualEditions[]=$ve" }
$body = $form -join '&'

$uri = "https://uupdump.net/get.php?id=$UpdateId&pack=$Lang&edition=$edKey"

Write-Host "POST $uri"
Write-Host "form: $body"

try {
    $resp = Invoke-WebRequest -Uri $uri -Method POST -Body $body `
        -ContentType 'application/x-www-form-urlencoded'
} catch {
    Write-Error "抓取失败: $($_.Exception.Message)。" -ErrorAction Continue
    exit 1
}

# 出错时 uupdump 返回 HTML 而不是 zip
$ctype = "$($resp.Headers['Content-Type'])"
if ($ctype -notmatch 'zip') {
    Write-Error "响应不是 zip（Content-Type: $ctype）。" -ErrorAction Continue
    exit 1
}

# --- 解压 -------------------------------------------------------------

$dest = Join-Path $DestRoot $Dir
if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Recurse -Force }
New-Item -ItemType Directory -Path $dest -Force | Out-Null

# 先取临时目录再拼路径：RUNNER_TEMP 在本地为空，直接 Join-Path 会因
# 参数为 null 而失败
$tmpDir = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$zip = Join-Path $tmpDir "uup-$Dir.zip"
[System.IO.File]::WriteAllBytes($zip, $resp.Content)

Expand-Archive -Path $zip -DestinationPath $dest -Force
Remove-Item -LiteralPath $zip -Force

# 缺任何一个都意味着包不完整，后面会失败得莫名其妙
$required = @('uup_download_windows.cmd', 'ConvertConfig.ini', 'files/get_aria2.ps1')
$missing = @()
foreach ($f in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $dest $f) -PathType Leaf)) { $missing += $f }
}
if ($missing.Count -gt 0) {
    Write-Error "解压后缺少文件: $($missing -join ', ')" -ErrorAction Continue
    exit 1
}

$count = (Get-ChildItem -LiteralPath $dest -Recurse -File).Count
Write-Host "已解压 $count 个文件到 $dest"

# --- 交给后续步骤 -----------------------------------------------------

# 虚拟 edition 用逗号连接：GITHUB_OUTPUT 的多行格式对下游解析更脆弱，
# 而台账只需要一个可读的字符串。
$outputs = [ordered]@{
    autodl          = $autodl
    updates         = $formFlags.updates
    cleanup         = $formFlags.cleanup
    netfx           = $formFlags.netfx
    esd             = $formFlags.esd
    virtualEditions = ($chosen -join ',')
    supported       = ($supported -join ',')
    edition         = $edKey
}
foreach ($k in $outputs.Keys) {
    if ($env:GITHUB_OUTPUT) {
        "$k=$($outputs[$k])" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8NoBOM
    }
}

exit 0
