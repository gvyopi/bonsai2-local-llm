#!/usr/bin/env pwsh
<#
.SYNOPSIS
    DSH 的 REA MCP 开关。

.DESCRIPTION
    REA 会向模型注入 274 个工具（约 10 万 token）。本地小上下文的模型（rwkv7 64K、
    27B 48K、qwen3 16K）根本装不下，所以需要一个随手能关的开关。

    做法是在 ~/.dsh/cordis.patch.yml 里给 rea-mcp 那段加一对标记，关闭时把块内每一行
    加上 "#~ " 前缀（YAML 注释），打开时去掉。其它内容一个字节都不动。

.EXAMPLE
    .\dsh-rea-toggle.ps1 status
    .\dsh-rea-toggle.ps1 off      # 关掉 REA，重启 DSH 后生效
    .\dsh-rea-toggle.ps1 on
#>
param([Parameter(Position = 0)][ValidateSet('status', 'off', 'on')][string]$Action = 'status')

$ErrorActionPreference = 'Stop'

$PatchPath = Join-Path $HOME '.dsh\cordis.patch.yml'
$BeginMark = '# >>> rea-mcp:begin'
$EndMark   = '# <<< rea-mcp:end'
$OffPrefix = '#~ '

function Read-Lines {
    if (-not (Test-Path -LiteralPath $PatchPath)) { throw "找不到 $PatchPath" }
    , @([System.IO.File]::ReadAllLines($PatchPath, [System.Text.Encoding]::UTF8))
}

function Save-Lines {
    param([string[]]$Lines)
    $bak = "$PatchPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -LiteralPath $PatchPath -Destination $bak
    [System.IO.File]::WriteAllLines($PatchPath, $Lines, [System.Text.UTF8Encoding]::new($false))
    Write-Host "  已备份: $(Split-Path $bak -Leaf)" -ForegroundColor DarkGray
}

function Find-Markers {
    param([string[]]$Lines)
    $b = -1; $e = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $t = $Lines[$i].Trim()
        if ($t -eq $BeginMark) { $b = $i }
        elseif ($t -eq $EndMark) { $e = $i }
    }
    [pscustomobject]@{ Begin = $b; End = $e }
}

function Test-ReaBlock {
    param([string[]]$Lines)
    (@($Lines) -join "`n") -match 'rea-mcp'
}

# 给现有的 rea-mcp insert 块套上标记
function Add-Markers {
    param([string[]]$Lines)

    $start = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($Lines[$i] -match '^\s*-\s*insert:\s*$') {
            $j = $i + 1
            while ($j -lt $Lines.Count -and $Lines[$j] -notmatch '^\S') {
                if ($Lines[$j] -match 'rea-mcp') { $start = $i; break }
                $j++
            }
            if ($start -ge 0) { break }
        }
    }
    if ($start -lt 0) { throw '这份 patch 里没有 rea-mcp 的 insert 块，无法初始化标记' }

    # 块到下一个顶格的非注释行为止
    $endIdx = $Lines.Count
    for ($k = $start + 1; $k -lt $Lines.Count; $k++) {
        if ($Lines[$k] -match '^\S' -and $Lines[$k] -notmatch '^#') { $endIdx = $k; break }
    }

    $before = if ($start -gt 0) { @($Lines[0..($start - 1)]) } else { @() }
    $block  = @($Lines[$start..($endIdx - 1)])
    $after  = if ($endIdx -lt $Lines.Count) { @($Lines[$endIdx..($Lines.Count - 1)]) } else { @() }

    $out = @()
    $out += $before
    $out += $BeginMark
    $out += $block
    $out += $EndMark
    $out += $after
    , $out
}

function Get-BlockState {
    param([string[]]$Lines, $M)
    if ($M.Begin -lt 0 -or $M.End -lt 0) { return $null }
    for ($i = $M.Begin + 1; $i -lt $M.End; $i++) {
        if ([string]::IsNullOrWhiteSpace($Lines[$i])) { continue }
        return (-not $Lines[$i].StartsWith($OffPrefix))
    }
    return $false
}

function Test-Yaml {
    param([string]$Path)
    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { return $null }
    $code = 'import sys,yaml;d=yaml.safe_load(open(sys.argv[1],encoding="utf-8"));print("ok" if d is not None else "empty")'
    $r = & $py.Source -c $code $Path 2>&1
    if ($LASTEXITCODE -ne 0) { return "解析失败: $r" }
    return "YAML 通过（$($r | Select-Object -Last 1)）"
}

# 除了 rea 块之外，还有没有生效的内容？
# 全被注释掉时文档会解析成 null，而 DSH 期望一个列表，所以关掉后要补一行 []
function Test-HasOtherContent {
    param([string[]]$Lines, $M)
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        if ($i -ge $M.Begin -and $i -le $M.End) { continue }
        $t = $Lines[$i].Trim()
        if ($t -eq '' -or $t.StartsWith('#') -or $t -eq '[]') { continue }
        return $true
    }
    return $false
}

# ------------------------------------------------------------------ 主流程

Write-Host ''
Write-Host '  REA MCP 开关' -ForegroundColor Cyan

if (-not (Test-Path -LiteralPath $PatchPath)) {
    Write-Host "  找不到 $PatchPath" -ForegroundColor Red
    exit 1
}

$lines = Read-Lines
$markers = Find-Markers -Lines $lines

if ($Action -eq 'status') {
    if ($markers.Begin -lt 0) {
        $has = Test-ReaBlock -Lines $lines
        Write-Host ("  状态: " + $(if ($has) { '已配置但未加标记（首次执行 on/off 会自动加）' } else { '未配置 REA' }))
    } else {
        $enabled = Get-BlockState -Lines $lines -M $markers
        Write-Host ("  状态: " + $(if ($enabled) { '已启用（模型会收到 274 个 REA 工具，约 10 万 token）' } else { '已关闭' }))
        Write-Host ("  标记: 第 $($markers.Begin + 1) 行 ~ 第 $($markers.End + 1) 行")
    }
    Write-Host ("  文件: $PatchPath")
    $v = Test-Yaml -Path $PatchPath
    if ($v) { Write-Host "  $v" -ForegroundColor DarkGray }
    Write-Host ''
    exit 0
}

if ($markers.Begin -lt 0) {
    if (-not (Test-ReaBlock -Lines $lines)) {
        Write-Host '  这份 patch 里没有 rea-mcp，无需开关' -ForegroundColor Yellow
        exit 1
    }
    Write-Host '  首次运行，先给 rea-mcp 加标记…' -ForegroundColor DarkGray
    $lines = Add-Markers -Lines $lines
    $markers = Find-Markers -Lines $lines
}

$enabled = Get-BlockState -Lines $lines -M $markers
$newLines = @()
$newLines += $lines[0..$markers.Begin]

if ($Action -eq 'off') {
    for ($i = $markers.Begin + 1; $i -lt $markers.End; $i++) {
        $l = $lines[$i]
        $newLines += if ($l.StartsWith($OffPrefix)) { $l } else { $OffPrefix + $l }
    }
} else {
    for ($i = $markers.Begin + 1; $i -lt $markers.End; $i++) {
        $l = $lines[$i]
        $newLines += if ($l.StartsWith($OffPrefix)) { $l.Substring($OffPrefix.Length) } else { $l }
    }
}

if ($markers.End -lt $lines.Count - 1) { $newLines += $lines[$markers.End..($lines.Count - 1)] }
else { $newLines += $lines[$markers.End] }

if ($Action -eq 'off') {
    $m2 = Find-Markers -Lines $newLines
    if (-not (Test-HasOtherContent -Lines $newLines -M $m2)) {
        $hasSentinel = @($newLines | Where-Object { $_.Trim() -eq '[]' }).Count -gt 0
        if (-not $hasSentinel) { $newLines += '[]' }
    }
} else {
    # 重新启用时去掉哨兵，否则 [] 和列表项混在一起会解析失败
    $newLines = @($newLines | Where-Object { $_.Trim() -ne '[]' })
}

Save-Lines -Lines $newLines

$after = Get-BlockState -Lines $newLines -M (Find-Markers -Lines $newLines)
Write-Host ("  现在: " + $(if ($after) { '已启用' } else { '已关闭' })) -ForegroundColor Green
$v = Test-Yaml -Path $PatchPath
if ($v) {
    $color = if ($v -like '解析失败*') { 'Red' } else { 'DarkGray' }
    Write-Host "  $v" -ForegroundColor $color
}

if ($after -ne $enabled) {
    Write-Host '  需要重启 DSH 才能生效（MCP 在启动时加载）' -ForegroundColor Yellow
}
Write-Host ''
