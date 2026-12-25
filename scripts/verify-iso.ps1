#requires -Version 7.0

<#
.SYNOPSIS
    分层校验 UUP dump 转换产出的 ISO 是否有效（L0–L8）。

.DESCRIPTION
    这是构建步骤的 interface：调用方只需知道"有可用 ISO / 没有 ISO"。
    生成脚本（uup_download_windows.cmd、ConvertConfig.ini 等）是 UUP dump 的
    生成物，不可手改，因此所有校验都放在这个仓库自有脚本里。

    | 层 | 检查项                                   | 失败码               | 严重度 |
    |----|------------------------------------------|----------------------|--------|
    | L0 | 恰好 1 个 ISO、存在、非空、可打开、非稀疏 | E-ISO-COUNT / E-FILE | 拒绝   |
    | L1 | 偏移 32768 起存在 `CD001` 的 PVD          | E-ISO-HEADER         | 拒绝   |
    | L2 | 兜底体积下限 ≥ 2.0 GiB                   | E-SIZE-FLOOR         | 拒绝   |
    | L3 | 实际长度 == VolumeSpaceSize × BlockSize  | E-SIZE-PVD           | 拒绝   |
    | L4 | 卷描述符终止符（type 255）               | E-ISO-TERM           | 拒绝   |
    | L5 | El Torito 启动记录                       | W-NO-BOOT            | 告警   |
    | L6 | 全文件可读（顺带算 SHA-256）             | E-READ               | 拒绝   |
    | L7 | `sources\` 内部结构                      | E-STRUCT-*           | 拒绝   |
    | L8 | 构建元数据一致性（可选）                 | E-META               | 拒绝   |

    分层拦截：低成本检查先排除明显异常，高成本检查（全文件可读、目录遍历）
    只在前面都通过后才做；任何一层拒绝就立即停止，不再往下查。不同失败
    原因对应不同错误码，排查时不用回头翻日志。

    结构优先于体积：体积只能判断"是否像"，结构才能判断"是否对"——所以
    L2/L3 只负责拦住半成品与截断，真正的内容判定在 L7。相对优于绝对：
    install.* 用占 ISO 的比例而不是某次构建的绝对字节数，因为构建选项与
    架构不同，体积会随之波动。

    L7 默认**挂载镜像**后看文件系统：UUP dump 产出的 ISO 是 UDF 镜像，
    ISO 9660 层只有卷描述符和一个 README.TXT 存根，真正的 sources\ 在 UDF 里，
    靠解析 ISO 9660 目录树看不到。挂载还能顺带验证"Windows 能不能读它"，
    这正是可用性的定义。挂载不可用（或 -NoMount）时退回 ISO 9660 目录树，
    只对纯 ISO 9660 内容的镜像有效。

    描述符字段偏移不是写死的：UUP dump 的写入器把 ISO 9660 PVD 的字段整体
    往后挪了 1 字节（卷标在 40 而不是 39，VolumeSpaceSize 在 80 而不是 79）。
    L1/L3/L5/L7 用多个互相独立的锚点把偏移量试出来，而不是假设标准布局。

    内部一律用字节，输出标注 GiB。

    只支持 PowerShell 7（pwsh）：CI 的校验步骤用 `shell: pwsh`，脚本开头的
    `#requires -Version 7.0` 会让 Windows PowerShell 5.1 直接拒绝执行。
    `Mount-DiskImage` 只在 Windows 上可用，非 Windows 上 L7 会退到 ISO 9660
    目录树。

    示例（https://uupdump.net/selectlang.php?id=bab760b5-2105-4bd9-ab02-ea89b4f03f2e
    产出的镜像：build 26300.10253 / amd64 / zh-cn）：

        ./scripts/verify-iso.ps1 `
          -Dir 'versions/Windows_11,_version_26H2_26300.10253_amd64' `
          -ExpectedBuild '26300.10253' -ExpectedArch 'amd64' -ExpectedLang 'zh-cn'

    退出码：
      0  通过（可能带告警）
      1  拒绝
      2  目录不存在
#>
param(
    [Parameter(Mandatory = $true)]
    [string]$Dir,

    # 兜底下限。任何合法 Windows ISO 都远高于 2 GiB；半成品通常只有
    # 0 字节或几十 MB。不按某一次构建定：构建选项取自 UUP dump 页面勾选
    # 状态，架构也可能不同。
    [long]$MinBytes = 2GB,

    # L3 允许的偏差。ISO 尾部填充与扇区对齐会带来几十到几百字节差。
    [int]$SizeTolerance = 2048,

    # install.* 占整个 ISO 的比例下限。
    #
    # 用比例而不是绝对字节数：edition 数量、是否集成累积更新、是否 ESD 压缩
    # 都会让 install.* 的体积波动。
    #
    # 60% 等价于"install.* ≥ 其余全部内容的 1.5 倍"，拦得住占位或被截断的
    # install.*，也拦得住混入巨大外来 payload 的镜像。它同时蕴含"install.*
    # 是镜像里最大的文件"——其余总和的 1.5 倍必然大于任何单个文件，所以不需要
    # 再单独检查主导性。
    [double]$MinInstallRatio = 0.60,

    # 期望的镜像索引数。-1 表示从 $Dir\ConvertConfig.ini 动态计算：
    # 基础 edition 1 个 + StartVirtual=1 时 vAutoEditions 的个数。
    [int]$ExpectedIndexes = -1,

    # 不做索引数校验（本地抽查用）。
    [switch]$SkipIndexCheck,

    # 不做全文件可读性检查（本地抽查用；CI 不应使用）。
    [switch]$SkipFullRead,

    # L6 只读不算哈希。
    [switch]$NoHash,

    # 当前配置 SkipISO=0 + vSkipISO=0，应只产出一个 AIO ISO。
    # 出现多个说明流程跑偏（重复转换、或虚拟 edition 单独出了 ISO）。
    [switch]$AllowMultiple,

    # L7 不挂载镜像，只走 ISO 9660 目录树。只对纯 ISO 9660 内容的镜像有效；
    # UDF 镜像会因此看不到 sources\ 而被拒。
    [switch]$NoMount,

    # L8：期望出现在 ISO 文件名里的构建号 / 架构 / 语言，留空则不校验该项。
    # 比对大小写不敏感；语言里的下划线按连字符处理。CI 传的是解析出的
    # 页面原值（build / arch 来自 API，语言来自 selectlang.php 的 pack）。
    [string]$ExpectedBuild = '',
    [string]$ExpectedArch = '',
    [string]$ExpectedLang = ''
)

$ErrorActionPreference = 'Stop'

# ===========================================================================
# 输出与清理
# ===========================================================================

$script:Checks = [System.Collections.ArrayList]::new()
$script:Stream = $null
$script:Content = $null

function Add-Check {
    param(
        [string]$Layer,
        [ValidateSet('PASS', 'WARN', 'REJECT', 'SKIP')]
        [string]$Status,
        [string]$Code = '',
        [string]$Message
    )

    [void]$script:Checks.Add([pscustomobject]@{
        Layer   = $Layer
        Status  = $Status
        Code    = $Code
        Message = $Message
    })

    $word = @{ PASS = '通过'; WARN = '告警'; REJECT = '拒绝'; SKIP = '跳过' }[$Status]

    $line = "[{0}] {1}" -f $Layer, $word
    if ($Code) { $line += " {0}" -f $Code }
    $line += "  {0}" -f $Message

    $color = @{ REJECT = 'Red'; WARN = 'Yellow' }[$Status]
    # 没有指定颜色时不传 -ForegroundColor，保持宿主默认前景色
    if ($color) { Write-Host $line -ForegroundColor $color } else { Write-Host $line }
}

function Close-Iso {
    if ($script:Stream) {
        $script:Stream.Dispose()
        $script:Stream = $null
    }
}

# 只卸载自己挂上去的镜像：本来就是挂载状态的（用户手动挂了），不动它。
function Close-Content {
    if ($script:Content -and $script:Content.Kind -eq 'mount' -and $script:Content.MountedByUs) {
        Dismount-DiskImage -ImagePath $script:Content.ImagePath -ErrorAction SilentlyContinue
    }
    $script:Content = $null
}

function Write-Summary {
    param([string]$Verdict)

    if (-not $env:GITHUB_STEP_SUMMARY) { return }

    $lines = @('### ISO 有效性判定', '', '| 层 | 结果 | 码 | 说明 |', '| --- | --- | --- | --- |')
    foreach ($c in $script:Checks) {
        $msg = $c.Message -replace '\|', '\|'
        $lines += "| $($c.Layer) | $($c.Status) | $($c.Code) | $msg |"
    }
    $lines += '', "**结论：$Verdict**"

    # 逐元素 Add-Content 会把空字符串吃掉（标题与表头粘成一行），所以先拼成整段再追加。
    $text = ($lines -join "`n") + "`n"
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $text -NoNewline -Encoding utf8NoBOM
}

# 分层拦截：拒绝即停，后面的层不再执行。
function Stop-Verify {
    param([string]$Layer, [string]$Code, [string]$Message)

    Add-Check -Layer $Layer -Status 'REJECT' -Code $Code -Message $Message
    Close-Content
    Close-Iso
    Write-Summary -Verdict "拒绝（$Code）"
    exit 1
}

# ===========================================================================
# 字节读取与小端/大端取值
# ===========================================================================

# 返回 byte[]（用一元逗号包住，避免 PowerShell 把数组摊平成 Object[]，
# 那样 BitConverter 会拒绝它）。读不满返回 $null。
function Read-BytesAt {
    param([System.IO.FileStream]$Stream, [long]$Offset, [int]$Count)

    if ($Count -le 0) { return $null }
    if ($Offset -lt 0) { return $null }
    if ($Offset + $Count -gt $Stream.Length) { return $null }

    $Stream.Position = $Offset
    $buf = [byte[]]::new($Count)
    $read = 0
    while ($read -lt $Count) {
        $n = $Stream.Read($buf, $read, $Count - $read)
        if ($n -le 0) { return $null }
        $read += $n
    }
    return ,$buf
}

function Get-UInt16LE {
    param([byte[]]$Bytes, [int]$Offset)
    return [uint16][System.BitConverter]::ToUInt16($Bytes, $Offset)
}

function Get-UInt16BE {
    param([byte[]]$Bytes, [int]$Offset)
    return [uint16](([int]$Bytes[$Offset] * 256) + [int]$Bytes[$Offset + 1])
}

function Get-UInt32LE {
    param([byte[]]$Bytes, [int]$Offset)
    return [uint32][System.BitConverter]::ToUInt32($Bytes, $Offset)
}

function Get-UInt32BE {
    param([byte[]]$Bytes, [int]$Offset)
    $v = ([int64]$Bytes[$Offset] * 16777216) +
         ([int64]$Bytes[$Offset + 1] * 65536) +
         ([int64]$Bytes[$Offset + 2] * 256) +
         [int64]$Bytes[$Offset + 3]
    return [uint32]$v
}

# ===========================================================================
# ISO 9660 结构解析
# ===========================================================================

# 从 LBA 16（偏移 32768）起，每 2048 字节一个卷描述符，直到 type 255。
function Get-VolumeDescriptors {
    param([System.IO.FileStream]$Stream)

    $descriptors = [System.Collections.ArrayList]::new()
    $terminator = $false
    $offset = [int64]0x8000

    # 卷描述符集不可能超过几十个；给个上限防止在损坏文件上死循环。
    for ($i = 0; $i -lt 128; $i++) {
        $b = Read-BytesAt -Stream $Stream -Offset $offset -Count 2048
        if (-not $b) { break }
        if ([System.Text.Encoding]::ASCII.GetString($b, 1, 5) -ne 'CD001') { break }

        $type = [int]$b[0]
        [void]$descriptors.Add([pscustomobject]@{
            Type   = $type
            Offset = $offset
            Bytes  = $b
        })

        if ($type -eq 255) { $terminator = $true; break }
        $offset += 2048
    }

    return [pscustomobject]@{
        Descriptors = @($descriptors)
        Terminator  = $terminator
    }
}

# 解析一条目录记录（根记录与普通记录同构）。
function ConvertFrom-DirRecord {
    param([byte[]]$Bytes, [int]$Offset, [bool]$Joliet)

    if ($Offset + 34 -gt $Bytes.Length) { return $null }
    $len = [int]$Bytes[$Offset]
    if ($len -lt 34) { return $null }
    if ($Offset + $len -gt $Bytes.Length) { return $null }

    $idLen = [int]$Bytes[$Offset + 32]
    if (33 + $idLen -gt $len) { return $null }

    $lba     = [int64](Get-UInt32LE -Bytes $Bytes -Offset ($Offset + 2))
    $dataLen = [int64](Get-UInt32LE -Bytes $Bytes -Offset ($Offset + 10))
    $flags   = [int]$Bytes[$Offset + 25]

    $name = ''
    $firstByte = -1
    if ($idLen -gt 0) {
        $raw = [byte[]]::new($idLen)
        [Array]::Copy($Bytes, $Offset + 33, $raw, 0, $idLen)
        $firstByte = [int]$raw[0]
        if ($Joliet) { $name = [System.Text.Encoding]::BigEndianUnicode.GetString($raw) }
        else { $name = [System.Text.Encoding]::ASCII.GetString($raw) }
    }

    return [pscustomobject]@{
        Length      = $len
        Lba         = $lba
        DataLength  = $dataLen
        Flags       = $flags
        IsDirectory = (($flags -band 0x02) -ne 0)
        MultiExtent = (($flags -band 0x80) -ne 0)
        # ISO 9660 文件名带 ";1" 版本后缀；Joliet 也可能带。统一去掉。
        Name        = ($name -replace ';.*$', '').Trim()
        IdLength    = $idLen
        FirstByte   = $firstByte
    }
}

# 试出 PVD 字段相对标准位置的偏移。三个互相独立的锚点同时成立才认：
#   1) 逻辑块大小：both-endian 相等、2 的幂、落在 512–65536
#   2) 体积块数：both-endian 相等，且 × 块大小 ≈ 文件长度
#   3) 根目录记录：能解析成目录、标识符是单字节 0x00
# 一个都不成立时返回 $null，调用方退回标准偏移，让 L3 自己去拒绝。
function Get-PvdLayout {
    param([byte[]]$Bytes, [long]$FileLength)

    for ($s = 0; $s -le 8; $s++) {
        if (139 + $s -gt $Bytes.Length) { break }

        $blkLe = Get-UInt16LE -Bytes $Bytes -Offset (127 + $s)
        $blkBe = Get-UInt16BE -Bytes $Bytes -Offset (129 + $s)
        if ($blkLe -ne $blkBe) { continue }
        if ($blkLe -lt 512 -or $blkLe -gt 65536) { continue }
        if (($blkLe -band ($blkLe - 1)) -ne 0) { continue }

        $spLe = Get-UInt32LE -Bytes $Bytes -Offset (79 + $s)
        $spBe = Get-UInt32BE -Bytes $Bytes -Offset (83 + $s)
        if ($spLe -ne $spBe) { continue }

        # 探测阶段放宽：镜像本来就会被 L3 拒绝（截断、半成品）时也要能定位字段，
        # 精确判定留给 L3。
        if ([math]::Abs(([int64]$spLe * [int64]$blkLe) - $FileLength) -gt 64MB) { continue }

        $root = ConvertFrom-DirRecord -Bytes $Bytes -Offset (155 + $s) -Joliet $false
        if (-not $root) { continue }
        if (-not $root.IsDirectory) { continue }
        if ($root.IdLength -ne 1 -or $root.FirstByte -ne 0) { continue }

        return [pscustomobject]@{
            Shift            = $s
            BlockSize        = [int]$blkLe
            VolumeSpaceSize  = [int64]$spLe
        }
    }

    return $null
}

# 扫描一个目录区的全部记录。多区段（> 4 GiB 的文件）合并成一条。
function Get-DirRecords {
    param([byte[]]$Bytes, [bool]$Joliet, [int]$BlockSize)

    $out = [System.Collections.ArrayList]::new()
    $pos = 0
    $last = $null

    while ($pos -lt $Bytes.Length) {
        if ($pos + 34 -gt $Bytes.Length) { break }

        if ([int]$Bytes[$pos] -eq 0) {
            # 记录填不满扇区尾部时剩下的是填充，跳到下一个逻辑扇区。
            $next = (([int][math]::Floor($pos / $BlockSize)) + 1) * $BlockSize
            if ($next -le $pos) { break }
            $pos = $next
            continue
        }

        $rec = ConvertFrom-DirRecord -Bytes $Bytes -Offset $pos -Joliet $Joliet
        if (-not $rec) { break }
        $pos += $rec.Length

        # '.' 与 '..' 的标识符是单字节 0x00 / 0x01
        if ($rec.IdLength -eq 1 -and ($rec.FirstByte -eq 0 -or $rec.FirstByte -eq 1)) { continue }
        if (-not $rec.Name) { continue }

        if ($last -and $last.Name -eq $rec.Name -and ($last.MultiExtent -or $rec.MultiExtent)) {
            $last.DataLength += $rec.DataLength
            $last.MultiExtent = $rec.MultiExtent
            continue
        }

        $entry = [pscustomobject]@{
            Name        = $rec.Name
            IsDirectory = $rec.IsDirectory
            Lba         = $rec.Lba
            DataLength  = $rec.DataLength
            MultiExtent = $rec.MultiExtent
        }
        [void]$out.Add($entry)
        $last = $entry
    }

    # 调用方用 @() 收集，这里不要用逗号包一层 —— 空目录会变成"装着空数组的数组"。
    return $out.ToArray()
}

# 广度优先遍历 ISO 9660 目录树。只读目录区，不读文件内容。
function Get-IsoTree {
    param(
        [System.IO.FileStream]$Stream,
        [long]$RootLba,
        [long]$RootLength,
        [int]$BlockSize,
        [bool]$Joliet,
        [int]$MaxEntries = 400000,
        [int]$MaxDirBytes = 16MB
    )

    $entries = [System.Collections.ArrayList]::new()
    $problems = [System.Collections.ArrayList]::new()
    $visited = [System.Collections.Generic.HashSet[long]]::new()
    $queue = [System.Collections.Queue]::new()
    $queue.Enqueue([pscustomobject]@{ Lba = $RootLba; Length = $RootLength; Path = ''; Depth = 0 })

    while ($queue.Count -gt 0) {
        $dir = $queue.Dequeue()
        # 同一个目录区只展开一次，防止自指目录把遍历拖成死循环。
        if (-not $visited.Add([int64]$dir.Lba)) { continue }
        if ($dir.Length -le 0) { continue }

        if ($dir.Length -gt $MaxDirBytes) {
            [void]$problems.Add("目录区异常大：LBA $($dir.Lba) = $($dir.Length) bytes（上限 $MaxDirBytes）")
            continue
        }

        $bytes = Read-BytesAt -Stream $Stream -Offset ($dir.Lba * $BlockSize) -Count ([int]$dir.Length)
        if (-not $bytes) {
            [void]$problems.Add("目录区读不到：LBA $($dir.Lba)（偏移 $($dir.Lba * $BlockSize)，$($dir.Length) bytes）")
            continue
        }

        $records = @(Get-DirRecords -Bytes $bytes -Joliet $Joliet -BlockSize $BlockSize)
        foreach ($rec in $records) {
            $path = $dir.Path ? "$($dir.Path)\$($rec.Name)" : $rec.Name

            [void]$entries.Add([pscustomobject]@{
                Path        = $path
                Name        = $rec.Name
                IsDirectory = $rec.IsDirectory
                Length      = $rec.DataLength
                Lba         = $rec.Lba
            })

            if ($entries.Count -gt $MaxEntries) {
                throw "目录项超过上限 $MaxEntries，目录结构可疑（可能成环）"
            }

            if ($rec.IsDirectory -and $dir.Depth -lt 64) {
                $queue.Enqueue([pscustomobject]@{
                    Lba    = $rec.Lba
                    Length = $rec.DataLength
                    Path   = $path
                    Depth  = $dir.Depth + 1
                })
            }
        }
    }

    return [pscustomobject]@{
        Entries  = @($entries)
        Problems = @($problems)
    }
}

# 全文件顺序读一遍，可选同时算 SHA-256。读不满 / 抛异常都算失败。
function Test-FullRead {
    param([System.IO.FileStream]$Stream, [long]$ExpectedLength, [bool]$ComputeHash)

    $sha = $null
    if ($ComputeHash) { $sha = [System.Security.Cryptography.SHA256]::Create() }

    try {
        $Stream.Position = 0
        $buffer = [byte[]]::new(4MB)
        $total = [int64]0
        while ($true) {
            $n = $Stream.Read($buffer, 0, $buffer.Length)
            if ($n -le 0) { break }
            $total += $n
            if ($sha) { [void]$sha.TransformBlock($buffer, 0, $n, $buffer, 0) }
        }

        $hash = $null
        if ($sha) {
            [void]$sha.TransformFinalBlock($buffer, 0, 0)
            $hash = ([System.BitConverter]::ToString($sha.Hash) -replace '-', '').ToLowerInvariant()
        }

        return [pscustomobject]@{
            Ok    = ($total -eq $ExpectedLength)
            Bytes = $total
            Hash  = $hash
            Error = $null
        }
    } catch {
        return [pscustomobject]@{
            Ok    = $false
            Bytes = -1
            Hash  = $null
            Error = $_.Exception.Message
        }
    } finally {
        if ($sha) { $sha.Dispose() }
    }
}

function Get-IniValue {
    param([string]$Text, [string]$Key)
    $m = [regex]::Match($Text, "(?m)^\s*$([regex]::Escape($Key))\s*=\s*(.*?)\s*$")
    return $m.Success ? $m.Groups[1].Value : $null
}

# 镜像索引数的期望值：基础 edition 1 个 + 虚拟 edition 个数。
# 拿不到 ConvertConfig.ini 时返回 -1（未知），此时只告警不拒绝。
function Get-ExpectedIndexes {
    param([string]$Dir, [int]$Explicit)

    if ($Explicit -ge 0) {
        return [pscustomobject]@{ Count = $Explicit; Source = '参数 -ExpectedIndexes' }
    }

    $ini = Join-Path $Dir 'ConvertConfig.ini'
    if (-not (Test-Path -LiteralPath $ini -PathType Leaf)) {
        return [pscustomobject]@{ Count = -1; Source = "未找到 $ini" }
    }

    $text = Get-Content -LiteralPath $ini -Raw
    $startVirtual = Get-IniValue -Text $text -Key 'StartVirtual'

    if ($startVirtual -ne '1') {
        return [pscustomobject]@{ Count = 1; Source = 'ConvertConfig.ini（StartVirtual=0，只有基础 edition）' }
    }

    $vAuto = Get-IniValue -Text $text -Key 'vAutoEditions'
    $list = @($vAuto -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($list.Count -eq 0) {
        return [pscustomobject]@{ Count = -1; Source = 'ConvertConfig.ini 的 vAutoEditions 为空' }
    }

    return [pscustomobject]@{
        Count  = 1 + $list.Count
        Source = "ConvertConfig.ini（基础 1 + 虚拟 $($list.Count)）"
    }
}

# ===========================================================================
# 内容视图：挂载优先，ISO 9660 目录树兜底
# ===========================================================================

# 挂载镜像并列出文件系统。返回 Failed=$true 时由调用方退回 ISO 9660 树。
function Get-MountContent {
    param([string]$IsoPath, [int]$MaxEntries = 400000)

    if (-not (Get-Command Mount-DiskImage -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Failed = $true; Reason = '当前环境没有 Mount-DiskImage' }
    }

    $isoItem = Get-Item -LiteralPath $IsoPath
    $isoSize = $isoItem.Length
    $isoDrive = [System.IO.Path]::GetPathRoot($isoItem.FullName).TrimEnd(':', '\').ToUpperInvariant()
    $osDrive = [System.IO.Path]::GetPathRoot($env:SystemRoot).TrimEnd(':', '\').ToUpperInvariant()

    # 挂载前记下已有卷：自己挂的镜像按挂载前后求差定位。
    $beforeIds = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($v in (Get-Volume -ErrorAction SilentlyContinue)) {
        if ($v.UniqueId) { [void]$beforeIds.Add($v.UniqueId) }
    }

    $img = $null
    $mountedByUs = $false
    try {
        # 已经挂着的（用户自己挂了）直接复用，别再挂一遍、也别卸载它。
        $existing = Get-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue
        if ($existing -and $existing.Attached) {
            $img = $existing
        } else {
            $img = Mount-DiskImage -ImagePath $IsoPath -PassThru -ErrorAction Stop
            $mountedByUs = $true
        }
    } catch {
        return [pscustomobject]@{ Failed = $true; Reason = $_.Exception.Message }
    }

    # 拿镜像自己的卷：枚举系统卷并用四重约束筛出属于镜像的那一个。任何一条
    # 不满足就返回 Failed，让 L7 退回 ISO 9660 目录树 —— 宁可明确失败，也不能
    # 把系统盘当镜像读：
    #   1. 自己挂的镜像只认挂载后新出现的卷
    #   2. 卷容量不可能超过镜像文件大小
    #   3. 驱动号不能是系统盘，也不能是镜像文件所在盘
    #   4. 镜像卷的文件系统只能是 CDFS / UDF，不可能是 NTFS
    $vol = $null
    $ambiguous = $false
    for ($try = 0; $try -lt 10 -and -not $vol -and -not $ambiguous; $try++) {
        # 卷可能要等一会儿才枚举出来。
        if ($try -gt 0) { Start-Sleep -Seconds 1 }

        $cands = @(Get-Volume -ErrorAction SilentlyContinue)
        if ($mountedByUs) {
            $cands = @($cands | Where-Object { $_.UniqueId -and -not $beforeIds.Contains($_.UniqueId) })
        }
        $cands = @($cands | Where-Object {
            $letter = if ($_.DriveLetter) { $_.DriveLetter.ToString().ToUpperInvariant() } else { '' }
            $fs = if ($_.FileSystem) { $_.FileSystem.ToUpperInvariant() } else { '' }
            ([int64]$_.Size -gt 0) -and
            ([int64]$_.Size -le $isoSize) -and
            ($letter -ne $osDrive) -and
            ($letter -ne $isoDrive) -and
            ($fs -in @('CDFS', 'UDF'))
        })

        if ($cands.Count -gt 1) { $ambiguous = $true; break }
        if ($cands.Count -eq 1) { $vol = $cands[0] }
    }

    if ($ambiguous) {
        if ($mountedByUs) { Dismount-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue }
        return [pscustomobject]@{ Failed = $true; Reason = '挂载后出现多个候选卷，无法确定哪个属于镜像' }
    }

    $root = $null
    if ($vol) {
        if ($vol.DriveLetter) { $root = "$($vol.DriveLetter):\" }
        elseif ($vol.Path) { $root = $vol.Path }
    }

    if (-not $root) {
        if ($mountedByUs) { Dismount-DiskImage -ImagePath $IsoPath -ErrorAction SilentlyContinue }
        return [pscustomobject]@{ Failed = $true; Reason = '挂载成功但拿不到属于镜像的卷路径' }
    }

    $entries = [System.Collections.ArrayList]::new()
    $truncated = $false
    $items = Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($i in $items) {
        if ($entries.Count -ge $MaxEntries) { $truncated = $true; break }

        [void]$entries.Add([pscustomobject]@{
            Path        = $i.FullName.Substring($root.Length).TrimStart('\')
            Name        = $i.Name
            IsDirectory = $i.PSIsContainer
            # 哈希表字面量里的 ':' 是键值分隔符，三元必须整体加括号
            Length      = ($i.PSIsContainer ? [int64]0 : [int64]$i.Length)
            Lba         = [int64]0
        })
    }

    return [pscustomobject]@{
        Failed      = $false
        Kind        = 'mount'
        Source      = "挂载视图（$($vol.FileSystem) $root）"
        Root        = $root
        Entries     = @($entries)
        Problems    = @()
        Truncated   = $truncated
        MountedByUs = $mountedByUs
        ImagePath   = $IsoPath
        BlockSize   = 0
    }
}

# 读某个条目文件头。两种视图走不同的读取方式，对上层是同一个接口。
function Read-EntryHead {
    param($Content, $Entry, [int]$Count)

    if ($Content.Kind -eq 'mount') {
        $full = Join-Path $Content.Root $Entry.Path
        $fs = $null
        try {
            $fs = [System.IO.File]::Open($full, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            $buf = [byte[]]::new($Count)
            $read = 0
            while ($read -lt $Count) {
                $n = $fs.Read($buf, $read, $Count - $read)
                if ($n -le 0) { break }
                $read += $n
            }
            if ($read -lt $Count) { return $null }
            return ,$buf
        } catch {
            return $null
        } finally {
            if ($fs) { $fs.Dispose() }
        }
    }

    return Read-BytesAt -Stream $script:Stream -Offset ($Entry.Lba * $Content.BlockSize) -Count $Count
}

# ===========================================================================
# 判定
# ===========================================================================

if (-not (Test-Path -LiteralPath $Dir -PathType Container)) {
    # -ErrorAction Continue：否则 $ErrorActionPreference='Stop' 会让脚本
    # 以 1 终止，exit 2 永远到不了。
    Write-Error "目录不存在: $Dir" -ErrorAction Continue
    exit 2
}

$isos = @(Get-ChildItem -LiteralPath $Dir -Filter '*.iso' -File -ErrorAction SilentlyContinue)

# 先把找到的全部列出来，再判定 —— 即使判定失败，日志里也能看到实际体积。
foreach ($i in $isos) {
    Write-Host ("      {0,9:N3} GiB  {1,13} bytes  {2}" -f ($i.Length / 1GB), $i.Length, $i.Name)
}

# --- L0：数量、存在、非空、可打开、非稀疏 --------------------------------

if ($isos.Count -eq 0) {
    Stop-Verify -Layer 'L0' -Code 'E-FILE' -Message "$Dir 下没有 *.iso"
}

if (-not $AllowMultiple -and $isos.Count -ne 1) {
    Stop-Verify -Layer 'L0' -Code 'E-ISO-COUNT' -Message `
        "期望恰好 1 个 ISO，实际 $($isos.Count) 个: $($isos.Name -join ', ')"
}

$iso = $isos | Sort-Object Length -Descending | Select-Object -First 1

if ($iso.Length -le 0) {
    Stop-Verify -Layer 'L0' -Code 'E-FILE' -Message "ISO 是空文件: $($iso.Name)"
}

# 稀疏文件只占很少的磁盘块，Length 却照常显示 —— 下载/复制被打断时
# 可能留下这种"看起来很大"的空壳。
if (([int]$iso.Attributes -band [int][System.IO.FileAttributes]::SparseFile) -ne 0) {
    Stop-Verify -Layer 'L0' -Code 'E-FILE' -Message "ISO 是稀疏文件，内容不实: $($iso.Name)"
}

try {
    $script:Stream = [System.IO.File]::Open(
        $iso.FullName,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]::Read)
} catch {
    Stop-Verify -Layer 'L0' -Code 'E-FILE' -Message "无法打开 ISO: $($iso.Name) —— $($_.Exception.Message)"
}

Add-Check -Layer 'L0' -Status 'PASS' -Message `
    "存在、非空、可打开、非稀疏：$($iso.Name)（$([math]::Round($iso.Length / 1GB, 3)) GiB）"

# --- L1：PVD --------------------------------------------------------------

$vds = Get-VolumeDescriptors -Stream $script:Stream

if ($vds.Descriptors.Count -eq 0) {
    Stop-Verify -Layer 'L1' -Code 'E-ISO-HEADER' -Message `
        "偏移 32768 处读不到 CD001 标识，不是 ISO 9660 镜像: $($iso.Name)"
}

# El Torito 启动记录可能排在 PVD 前面（type 0 在 LBA 16，PVD 在 LBA 17），
# 所以在整个描述符集里找 type 1。
$pvd = @($vds.Descriptors | Where-Object { $_.Type -eq 1 }) | Select-Object -First 1
if (-not $pvd) {
    Stop-Verify -Layer 'L1' -Code 'E-ISO-HEADER' -Message `
        "卷描述符集里没有 PVD（type 1）: $($iso.Name)"
}

$layout = Get-PvdLayout -Bytes $pvd.Bytes -FileLength $iso.Length
$shift = $layout ? $layout.Shift : 0

$volumeId = ([System.Text.Encoding]::ASCII.GetString($pvd.Bytes, 39 + $shift, 32)).Trim()
$shiftNote = $shift -gt 0 ? "，字段偏移 +$shift 字节（写入器非标准）" : ''
Add-Check -Layer 'L1' -Status 'PASS' -Message `
    "PVD 有效：type 1 + CD001 @ 偏移 $($pvd.Offset)，卷标 '$volumeId'$shiftNote"

# --- L2：兜底体积下限 -----------------------------------------------------

if ($iso.Length -lt $MinBytes) {
    Stop-Verify -Layer 'L2' -Code 'E-SIZE-FLOOR' -Message `
        ("ISO 小于兜底下限: {0} = {1:N3} GiB，下限 {2:N3} GiB" -f $iso.Name, ($iso.Length / 1GB), ($MinBytes / 1GB))
}

Add-Check -Layer 'L2' -Status 'PASS' -Message `
    ("体积 {0:N3} GiB ≥ 下限 {1:N3} GiB" -f ($iso.Length / 1GB), ($MinBytes / 1GB))

# --- L3：实际长度 vs PVD 声明 --------------------------------------------

if ($layout) {
    $volumeSpaceSize = $layout.VolumeSpaceSize
    $blockSize = $layout.BlockSize
} else {
    # 探测不到就按标准偏移读，让下面的比对自己去拒绝。
    $volumeSpaceSize = [int64](Get-UInt32LE -Bytes $pvd.Bytes -Offset 79)
    $blockSize = [int](Get-UInt16LE -Bytes $pvd.Bytes -Offset 127)
}

if ($blockSize -le 0) {
    Stop-Verify -Layer 'L3' -Code 'E-SIZE-PVD' -Message "PVD 的逻辑块大小无效: $blockSize"
}

$declared = $volumeSpaceSize * $blockSize
$delta = [int64]$iso.Length - $declared

if ([math]::Abs($delta) -gt $SizeTolerance) {
    Stop-Verify -Layer 'L3' -Code 'E-SIZE-PVD' -Message `
        ("实际长度与 PVD 声明不符: 实际 {0} bytes，PVD 声明 {1} × {2} = {3} bytes，偏差 {4} bytes（容差 {5}）" -f `
            $iso.Length, $volumeSpaceSize, $blockSize, $declared, $delta, $SizeTolerance)
}

Add-Check -Layer 'L3' -Status 'PASS' -Message `
    "实际长度与 PVD 声明一致（$volumeSpaceSize × $blockSize = $declared bytes，偏差 $delta bytes）"

# --- L4：卷描述符终止符 ---------------------------------------------------

if (-not $vds.Terminator) {
    Stop-Verify -Layer 'L4' -Code 'E-ISO-TERM' -Message `
        "卷描述符集没有终止符（type 255），描述符集不完整"
}

$term = @($vds.Descriptors | Where-Object { $_.Type -eq 255 }) | Select-Object -First 1
Add-Check -Layer 'L4' -Status 'PASS' -Message "终止符存在：type 255 @ 偏移 $($term.Offset)"

# --- L5：El Torito 启动记录（告警） ---------------------------------------

# 启动记录同样可能整体偏移，逐个偏移量试。
$bootRec = $null
$bootShift = 0
foreach ($d in $vds.Descriptors) {
    if ($d.Type -ne 0) { continue }
    for ($s = 0; $s -le 8; $s++) {
        $sysId = ([System.Text.Encoding]::ASCII.GetString($d.Bytes, 7 + $s, 32)).TrimEnd([char[]]@(0, 32))
        if ($sysId -eq 'EL TORITO SPECIFICATION') {
            $bootRec = $d
            $bootShift = $s
            break
        }
    }
    if ($bootRec) { break }
}

if (-not $bootRec) {
    Add-Check -Layer 'L5' -Status 'WARN' -Code 'W-NO-BOOT' -Message `
        '没有 El Torito 启动记录，镜像可能无法从 U 盘/虚拟机引导'
} else {
    $catalogLba = [int64](Get-UInt32LE -Bytes $bootRec.Bytes -Offset (71 + $bootShift))
    $catalog = Read-BytesAt -Stream $script:Stream -Offset ($catalogLba * $blockSize) -Count 32

    if (-not $catalog -or $catalog[0] -ne 1 -or $catalog[30] -ne 0x55 -or $catalog[31] -ne 0xAA) {
        Add-Check -Layer 'L5' -Status 'WARN' -Code 'W-BOOT-CATALOG' -Message `
            "有 El Torito 启动记录，但启动目录（LBA $catalogLba）校验项无效"
    } else {
        Add-Check -Layer 'L5' -Status 'PASS' -Message "El Torito 启动记录有效，启动目录 @ LBA $catalogLba"
    }
}

# --- L6：全文件可读 -------------------------------------------------------

if ($SkipFullRead) {
    Add-Check -Layer 'L6' -Status 'WARN' -Code 'W-READ-SKIPPED' -Message `
        '已指定 -SkipFullRead，跳过全文件可读性检查'
} else {
    $read = Test-FullRead -Stream $script:Stream -ExpectedLength $iso.Length -ComputeHash (-not $NoHash)

    if (-not $read.Ok) {
        $why = $read.Error ? "读取异常: $($read.Error)" : "只读到 $($read.Bytes) / $($iso.Length) bytes"
        Stop-Verify -Layer 'L6' -Code 'E-READ' -Message "全文件不可读：$why"
    }

    if ($read.Hash) {
        Add-Check -Layer 'L6' -Status 'PASS' -Message "全文件可读（$($read.Bytes) bytes），SHA-256 = $($read.Hash)"
    } else {
        Add-Check -Layer 'L6' -Status 'PASS' -Message "全文件可读（$($read.Bytes) bytes）"
    }
}

# --- L7：sources\ 内部结构 ------------------------------------------------

# 内容视图：默认挂载；挂不上或显式 -NoMount 时退回 ISO 9660 目录树。
$content = $null

if (-not $NoMount) {
    $content = Get-MountContent -IsoPath $iso.FullName
    if ($content -and $content.Failed) {
        Add-Check -Layer 'L7' -Status 'WARN' -Code 'W-MOUNT-FAILED' -Message `
            "挂载失败（$($content.Reason)），退回 ISO 9660 目录树"
        $content = $null
    }
}

if (-not $content) {
    # 目录名优先用 Joliet（补充卷描述符，type 2，UTF-16BE），它保留真实大小写
    # 与长文件名；没有 Joliet 时退回 PVD 的 ISO 9660 名称（大小写不敏感匹配）。
    $svd = $null
    $svdShift = 0
    foreach ($d in $vds.Descriptors) {
        if ($d.Type -ne 2) { continue }
        for ($s = 0; $s -le 8; $s++) {
            if ($d.Bytes[87 + $s] -ne 0x25 -or $d.Bytes[88 + $s] -ne 0x2F) { continue }
            if ($d.Bytes[89 + $s] -notin @(0x40, 0x43, 0x45)) { continue }

            $probe = ConvertFrom-DirRecord -Bytes $d.Bytes -Offset (155 + $s) -Joliet $true
            if ($probe -and $probe.IsDirectory -and $probe.IdLength -eq 1 -and $probe.FirstByte -eq 0) {
                $svd = $d
                $svdShift = $s
                break
            }
        }
        if ($svd) { break }
    }

    $nameSource = $svd ?? $pvd
    $nameShift = $svd ? $svdShift : $shift
    $useJoliet = [bool]$svd
    $treeName = $useJoliet ? 'Joliet' : 'PVD'

    $rootRec = ConvertFrom-DirRecord -Bytes $nameSource.Bytes -Offset (155 + $nameShift) -Joliet $useJoliet
    if (-not $rootRec) {
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-DIR' -Message '卷描述符里的根目录记录无法解析'
    }

    try {
        $tree = Get-IsoTree -Stream $script:Stream `
            -RootLba $rootRec.Lba -RootLength $rootRec.DataLength `
            -BlockSize $blockSize -Joliet $useJoliet
    } catch {
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-DIR' -Message "遍历目录失败: $($_.Exception.Message)"
    }

    if ($tree.Problems.Count -gt 0) {
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-DIR' -Message "目录区异常: $($tree.Problems -join '；')"
    }

    $content = [pscustomobject]@{
        Failed      = $false
        Kind        = 'iso9660'
        Source      = "ISO 9660 目录树（$treeName，偏移 +$nameShift）"
        Root        = ''
        Entries     = $tree.Entries
        Problems    = @()
        Truncated   = $false
        MountedByUs = $false
        ImagePath   = $iso.FullName
        BlockSize   = $blockSize
    }
}

$script:Content = $content
$entries = $content.Entries

if ($content.Truncated) {
    Add-Check -Layer 'L7' -Status 'WARN' -Code 'W-STRUCT-TRUNC' -Message '目录项超过上限，只检查了前一部分'
}

# 垃圾目录/文件：制作机残留或打包污染，出现在镜像里说明来源不干净。
$junkPatterns = @(
    '^\$RECYCLE\.BIN$', '^RECYCLER$', '^System Volume Information$',
    '^\.Trash', '^Thumbs\.db$', '^desktop\.ini$', '^\.DS_Store$'
)
$junk = @($entries | Where-Object {
    $n = $_.Name
    ($junkPatterns | Where-Object { $n -match $_ }).Count -gt 0
})

$sources = @($entries | Where-Object { $_.IsDirectory -and $_.Path -eq 'sources' })
if ($sources.Count -eq 0) {
    Stop-Verify -Layer 'L7' -Code 'E-STRUCT-BOOT' -Message `
        "根目录里没有 sources 目录（内容视图: $($content.Source)）"
}

# 只取 sources 的直接子文件（'sources\' 之后不能再有 '\'）
$inSources = @($entries | Where-Object {
    -not $_.IsDirectory -and
    $_.Path.StartsWith('sources\', [System.StringComparison]::OrdinalIgnoreCase) -and
    $_.Path.IndexOf('\', 8) -lt 0
})

$installs = @($inSources | Where-Object { $_.Name -match '^install\.(wim|esd)$' })

if ($installs.Count -eq 0) {
    Stop-Verify -Layer 'L7' -Code 'E-STRUCT-INSTALL' -Message 'sources 下没有 install.wim / install.esd'
}

if ($installs.Count -gt 1) {
    Stop-Verify -Layer 'L7' -Code 'E-STRUCT-DUP' -Message `
        "install.wim 与 install.esd 共存: $(($installs.Name | Sort-Object) -join ', ')"
}

$installBytes = [int64](($installs | Measure-Object -Property Length -Sum).Sum)
$ratio = [double]$installBytes / [double]$iso.Length

# ISO 9660 的单条目录记录长度只有 32 位：超过 4 GiB 的文件要么拆成多区段
# （上面已合并），要么直接写满 0xFFFFFFFF。后者的长度不可信，占比算出来
# 只会误判，所以只告警、不拒绝。挂载视图拿到的是真实文件长度，没有这个问题，
# 占比照常校验。
$unknownSize = @()
if ($content.Kind -eq 'iso9660') {
    $unknownSize = @($installs | Where-Object { $_.Length -ge 4294967295 })
}

if ($unknownSize.Count -gt 0) {
    Add-Check -Layer 'L7' -Status 'WARN' -Code 'W-STRUCT-UNKSIZE' -Message `
        'install.* 的目录记录长度是 0xFFFFFFFF（ISO 9660 单区段上限），真实长度要读 UDF，跳过占比校验'
    $ratioText = '占比未知'
} else {
    if ($ratio -lt $MinInstallRatio) {
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-RATIO' -Message `
            ("install.* 只占 ISO 的 {0:P2}（{1} / {2} bytes），低于下限 {3:P0}" -f `
                $ratio, $installBytes, $iso.Length, $MinInstallRatio)
    }
    $ratioText = "占 ISO {0:P2}" -f $ratio
}

$bootWims = @($inSources | Where-Object { $_.Name -eq 'boot.wim' })
if ($bootWims.Count -eq 0) {
    Stop-Verify -Layer 'L7' -Code 'E-STRUCT-BOOT' -Message 'sources 下没有 boot.wim'
}

$setupExes = @($entries | Where-Object { -not $_.IsDirectory -and $_.Path -eq 'setup.exe' })
if ($setupExes.Count -eq 0) {
    Stop-Verify -Layer 'L7' -Code 'E-STRUCT-SETUP' -Message '根目录里没有 setup.exe'
}

# WIM/ESD 头：偏移 0 是 "MSWIM\0\0\0"，偏移 44 是镜像索引数（LE u32）。
$wimMagic = [byte[]]@(0x4D, 0x53, 0x57, 0x49, 0x4D, 0x00, 0x00, 0x00)
$imageCount = $null

foreach ($f in (@($installs) + @($bootWims))) {
    $head = Read-EntryHead -Content $content -Entry $f -Count 48
    if (-not $head) {
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-MAGIC' -Message "读不到文件头: $($f.Path)"
    }

    $ok = $true
    for ($i = 0; $i -lt 8; $i++) {
        if ($head[$i] -ne $wimMagic[$i]) { $ok = $false; break }
    }
    if (-not $ok) {
        $got = ([System.Text.Encoding]::ASCII.GetString($head, 0, 8) -replace '[^\x20-\x7e]', '.')
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-MAGIC' -Message `
            "$($f.Path) 偏移 0 不是 MSWIM 魔数，读到 '$got'"
    }

    if ($f.Name -match '^install\.') {
        $imageCount = [int64](Get-UInt32LE -Bytes $head -Offset 44)
    }
}

if ($SkipIndexCheck) {
    Add-Check -Layer 'L7' -Status 'WARN' -Code 'W-INDEX-SKIPPED' -Message `
        "已指定 -SkipIndexCheck，跳过索引数校验（install.* 声明 $imageCount 个镜像）"
} else {
    $expect = Get-ExpectedIndexes -Dir $Dir -Explicit $ExpectedIndexes

    if ($expect.Count -lt 0) {
        Add-Check -Layer 'L7' -Status 'WARN' -Code 'W-INDEX-UNKNOWN' -Message `
            "无法确定期望索引数（$($expect.Source)），install.* 实际有 $imageCount 个镜像"
    } elseif ($imageCount -ne $expect.Count) {
        Stop-Verify -Layer 'L7' -Code 'E-STRUCT-INDEX' -Message `
            "镜像索引数不符：install.* 有 $imageCount 个，期望 $($expect.Count) 个（来源: $($expect.Source)）"
    } else {
        Add-Check -Layer 'L7' -Status 'PASS' -Message `
            "镜像索引数一致：$imageCount 个（期望来源: $($expect.Source)）"
    }
}

if ($junk.Count -gt 0) {
    $names = @($junk | ForEach-Object { $_.Path } | Sort-Object -Unique)
    Stop-Verify -Layer 'L7' -Code 'E-STRUCT-JUNK' -Message "镜像里有垃圾条目: $($names -join ', ')"
}

Add-Check -Layer 'L7' -Status 'PASS' -Message `
    "结构完整：install.* = $($installs[0].Name)（$ratioText），boot.wim / setup.exe 齐备，WIM 魔数正确，共 $($entries.Count) 个目录项（内容视图: $($content.Source)）"

# --- L8：构建元数据一致性 -------------------------------------------------

# 产物文件名带构建号 / 架构 / 语言（UUP dump 转换器的命名约定），
# 与 CI 解析出的期望值对不上，说明打错包或用错了产物。
$metaProblems = @()

if ($ExpectedBuild) {
    if ($iso.Name.IndexOf($ExpectedBuild, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
        $metaProblems += "文件名不含构建号 $ExpectedBuild"
    }
}

if ($ExpectedArch) {
    # 台账用 API 的 arch 命名（amd64 / arm64 / x86），文件名里是 X64 / ARM64 / X86
    $token = switch ($ExpectedArch.ToLowerInvariant()) {
        'amd64' { 'X64' }
        'x64'   { 'X64' }
        'x86'   { 'X86' }
        'arm64' { 'ARM64' }
        'arm'   { 'ARM' }
        default { $ExpectedArch }
    }
    if ($iso.Name.IndexOf($token, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
        $metaProblems += "文件名不含架构标记 $token（期望架构 $ExpectedArch）"
    }
}

if ($ExpectedLang) {
    $want = $ExpectedLang.Replace('_', '-')
    $have = $iso.Name.Replace('_', '-')
    if ($have.IndexOf($want, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
        $metaProblems += "文件名不含语言标记 $ExpectedLang"
    }
}

if ($metaProblems.Count -gt 0) {
    Stop-Verify -Layer 'L8' -Code 'E-META' -Message `
        "构建元数据与文件名不符：$($metaProblems -join '；')（文件名 $($iso.Name)）"
}

if ($ExpectedBuild -or $ExpectedArch -or $ExpectedLang) {
    Add-Check -Layer 'L8' -Status 'PASS' -Message `
        "文件名与期望元数据一致（build=$ExpectedBuild arch=$ExpectedArch lang=$ExpectedLang）"
} else {
    Add-Check -Layer 'L8' -Status 'SKIP' -Message '未提供期望元数据，跳过'
}

# --- 结论 -----------------------------------------------------------------

Close-Content
Close-Iso

$warnings = @($script:Checks | Where-Object { $_.Status -eq 'WARN' })
if ($warnings.Count -gt 0) {
    Write-Host ("通过（带 {0} 个告警）: {1} = {2:N3} GiB" -f $warnings.Count, $iso.Name, ($iso.Length / 1GB))
} else {
    Write-Host ("通过: {0} = {1:N3} GiB" -f $iso.Name, ($iso.Length / 1GB))
}

Write-Summary -Verdict '通过'
exit 0
