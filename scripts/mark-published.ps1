#requires -Version 7.0

<#
.SYNOPSIS
    把台账里某个 update id 的 state 从 built 翻成 available。

.DESCRIPTION
    update-ledger.ps1 在 build job 里写 state=built —— 那时 ISO 已校验通过，
    但 Release 还没发布。publish job 在分卷上传、校验、发布全部成功之后才
    调用本脚本翻成 available，所以台账里的 available 一定意味着"真的发布了"。

    本脚本只改 state，不碰其它字段。它跑在 publish job（ubuntu-latest）里，
    那里没有版本目录也没有 ISO，所以只能按 update id 定位条目 —— 不做
    update-ledger.ps1 那些包内交叉校验。

    幂等：已经是 available 时直接成功退出，不产生改动，重跑 publish 不会
    反复提交。

    只支持 PowerShell 7（pwsh）：CI 用 `shell: pwsh`，脚本开头的
    `#requires -Version 7.0` 会让 Windows PowerShell 5.1 直接拒绝执行。

    退出码：
      0  成功（含"已经是 available"的幂等情形）
      1  台账里没有该 update id / 有重复条目 / 写不进去
      2  台账文件不存在
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$UpdateId,

    [string]$LedgerPath = 'versions.json'
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $LedgerPath -PathType Leaf)) {
    Write-Error "台账不存在: $LedgerPath" -ErrorAction Continue
    exit 2
}

$doc = Get-Content -LiteralPath $LedgerPath -Raw | ConvertFrom-Json
$list = [System.Collections.ArrayList]::new()
foreach ($v in @($doc.versions)) { [void]$list.Add($v) }

$entry = @($list | Where-Object { $_.updateId -eq $UpdateId })
if ($entry.Count -eq 0) {
    # -ErrorAction Continue：$ErrorActionPreference 是 Stop，裸 Write-Error 会抛
    # 终止性错误，exit 那一行就执行不到了（退出码碰巧仍是 1，但不该依赖巧合）。
    # 两种成因都要提：build job 没跑成功，或者 checkout 检出的台账不是最新的
    # （台账是 build job 在本次 run 里才推上去的）。
    $have = @($list | ForEach-Object { $_.updateId })
    Write-Error ("台账里没有这个 update id: $UpdateId`n" +
        "  台账: $LedgerPath（$($have.Count) 条: $($have -join ', ')）`n" +
        "  可能成因：build job 没跑成功，或 checkout 检出的台账不是最新的。") -ErrorAction Continue
    exit 1
}
if ($entry.Count -gt 1) {
    Write-Error "台账里有重复的 update id: $UpdateId" -ErrorAction Continue
    exit 1
}

$idx = $list.IndexOf($entry[0])
$record = $entry[0]

if ($record.state -eq 'available') {
    Write-Host "台账里 $UpdateId 已经是 available，无需改动"
    exit 0
}

$prev = $record.state
$record.state = 'available'
$list[$idx] = $record

$out = [ordered]@{ versions = @($list) }
$json = $out | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($LedgerPath, $json, [System.Text.UTF8Encoding]::new($false))

Write-Host "已把 $UpdateId 的 state 从 $prev 改成 available"
exit 0
