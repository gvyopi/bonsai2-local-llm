#requires -Version 7.0
<#
  llmctl-core.ps1 — 核心层（只放函数与配置，无入口、无输出）

  被 llmctl.ps1（CLI/菜单）与 llmctl-gui.ps1（图形界面）、
  以及后台 runspace 共同 dot-source。任何 Write-* 都不应出现在这里。
#>

$RootDir = $PSScriptRoot
$ConfigPath = Join-Path $RootDir 'models.json'

$DefaultConfig = [ordered]@{
    app       = Join-Path $RootDir 'app'
    logDir    = Join-Path $RootDir 'logs'
    ollamaExe = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
    models    = @(
        [ordered]@{ key='9b';   kind='llama';  name='Bonsai 2 9B';  file=(Join-Path $RootDir 'models\Ternary-Bonsai-2-9B-PQ2_0.gguf');  alias='bonsai-2-9b';  port=8080;  ctx=262144; maxCtx=262144; vram=6976; kvTypeK='q8_0'; kvTypeV='q8_0' }
        [ordered]@{ key='27b';  kind='llama';  name='Bonsai 2.5 27B'; file=(Join-Path $RootDir 'models\Ternary-Bonsai-2.5-27B-PTQ1_0.gguf'); alias='bonsai-2-27b'; port=8081;  ctx=49152;  maxCtx=65536;  vram=7540; kvTypeK='q8_0'; kvTypeV='q8_0'; minP=0.0 }
        [ordered]@{ key='qwen3';kind='ollama'; name='qwen3:8b-16k';  file='qwen3:8b-16k';                                            alias='';             port=11434; ctx=16384; maxCtx=16384; vram=6112 }
    )
}

$Config = if (Test-Path -LiteralPath $ConfigPath) {
    Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
} else { $DefaultConfig }

# 解析配置里的路径：支持 .\ 相对路径（相对于脚本目录）与 %ENV% 环境变量展开
function Resolve-CfgPath {
    param([string]$Path)
    if (-not $Path) { return $Path }
    $p = [System.Environment]::ExpandEnvironmentVariables($Path)
    if ($p -match '^[\.~]' -or -not [System.IO.Path]::IsPathRooted($p)) {
        $p = Join-Path $RootDir $p
    }
    return [System.IO.Path]::GetFullPath($p)
}

# 统一成可直接点取的对象数组
$Models = @{}
foreach ($m in $Config.models) {
    $Models[$m.key] = [pscustomobject]@{
        Key = $m.key; Kind = $m.kind; Name = $m.name
        File = if ($m.kind -eq 'ollama') { $m.file } else { Resolve-CfgPath $m.file }
        Alias = $m.alias; Port = [int]$m.port; Ctx = [int]$m.ctx
        MaxCtx = [int]$m.maxCtx; Vram = [int]$m.vram
        # 思考控制（可选）：-1 表示不加 --reasoning-budget，保持模板默认的“无上限”
        ReasoningBudget         = if ($null -ne $m.reasoningBudget) { [int]$m.reasoningBudget } else { -1 }
        ReasoningEffortAllow    = $m.reasoningEffortAllow
        ReasoningEffortFallback = $m.reasoningEffortFallback
        # KV 量化（可选）：省显存换上下文，例如 q8_0 把 KV 占用减半
        KvTypeK                 = $m.kvTypeK
        KvTypeV                 = $m.kvTypeV
        # min_p（可选）：Bonsai 2 推荐 0.05，2.5 的 thinking 模式推荐 0.0
        MinP                    = if ($null -ne $m.minP) { [double]$m.minP } else { 0.05 }
        Tiers = @($m.tiers)
    }
}
$AppDir    = Resolve-CfgPath $Config.app
$LogDir    = Resolve-CfgPath $Config.logDir
$OllamaExe = Resolve-CfgPath $Config.ollamaExe
if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
# 启动前显存基线的落盘位置（logs/ 已被 .gitignore 忽略）
$GpuBaselinePath = Join-Path $LogDir '.gpu-baseline.json'
# ---------------------------------------------------------------- 核心：系统探针

function Get-GpuMemory {
    # 沙箱/受限环境里可能根本起不了子进程（命名管道被拒），不能让整个控制台因此退出
    try {
        $raw = & nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits 2>$null
    } catch {
        return [pscustomobject]@{ Used = -1; Total = -1; Free = -1; Ok = $false; Error = $_.Exception.Message }
    }
    if (-not $raw) { return [pscustomobject]@{ Used = -1; Total = -1; Free = -1; Ok = $false; Error = $null } }
    $parts = ($raw -split ',')
    try {
        $used = [int]($parts[0] -replace '[^0-9]', '')
        $tot  = [int]($parts[1] -replace '[^0-9]', '')
    } catch {
        return [pscustomobject]@{ Used = -1; Total = -1; Free = -1; Ok = $false; Error = '解析 nvidia-smi 输出失败' }
    }
    [pscustomobject]@{ Used = $used; Total = $tot; Free = ($tot - $used); Ok = $true; Error = $null }
}

# ---------------------------------------------------------------- 显存基线（启动前预检 + 停服回落校验）

# 该上下文对应的显存估算：优先取 tiers 里同 ctx 的档位，找不到退回模型级 vram
function Get-VramExpect {
    param($Model, [int]$Ctx)
    foreach ($tr in @($Model.Tiers)) {
        if ($null -ne $tr -and [int]$tr.ctx -eq $Ctx -and [double]$tr.vram -gt 0) { return [int]$tr.vram }
    }
    [int]$Model.Vram
}

function Save-GpuBaseline {
    # 注意：参数名不能叫 $Pid —— PowerShell 变量名不区分大小写，会撞上只读的 $PID
    param([string]$Key, [int]$ProcId, [int]$UsedMiB, [int]$TotalMiB)
    try {
        $json = [ordered]@{
            key = $Key; pid = $ProcId; beforeMiB = $UsedMiB; totalMiB = $TotalMiB
            at  = (Get-Date).ToString('o')
        } | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText($GpuBaselinePath, $json, [System.Text.UTF8Encoding]::new($false))
    } catch { }
}

# 超过 12 小时的基线一律不采信，避免拿很久以前的数字误判
function Read-GpuBaseline {
    if (-not (Test-Path -LiteralPath $GpuBaselinePath)) { return $null }
    try {
        $o = Get-Content -LiteralPath $GpuBaselinePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $at = [datetime]::Parse($o.at)
        if (((Get-Date) - $at).TotalHours -gt 12) { return $null }
        $o
    } catch { $null }
}

function Remove-GpuBaseline {
    try {
        if (Test-Path -LiteralPath $GpuBaselinePath) { Remove-Item -LiteralPath $GpuBaselinePath -Force }
    } catch { }
}

# 轮询等待显存回落到「基线 + 宽容量」以内
function Wait-GpuReclaim {
    param([int]$BaselineMiB, [int]$TimeoutSec = 10, [int]$ToleranceMiB = 256)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $after = $null; $ok = $false
    while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
        $g = Get-GpuMemory
        if ($g.Ok) {
            $after = $g.Used
            if ($after -le ($BaselineMiB + $ToleranceMiB)) { $ok = $true; break }
        }
        Start-Sleep -Milliseconds 500
    }
    if ($null -eq $after) { $g = Get-GpuMemory; if ($g.Ok) { $after = $g.Used } }
    [pscustomobject]@{ Ok = $ok; After = $after; WaitedMs = [int]$sw.Elapsed.TotalMilliseconds }
}

function Test-PortBusy {
    param([int]$Port)
    [bool](Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
}

function Get-LlamaServerProcess {
    Get-CimInstance Win32_Process -Filter "Name='llama-server.exe'" -ErrorAction SilentlyContinue |
        ForEach-Object {
            $cmd = $_.CommandLine
            $modelPath = $null; $port = $null; $ctx = $null; $kvk = $null; $kvv = $null
            if ($cmd -match '-m\s+"([^"]+)"')      { $modelPath = $Matches[1] }
            elseif ($cmd -match '-m\s+(\S+)')      { $modelPath = $Matches[1] }
            if ($cmd -match '--port\s+(\d+)')      { $port = [int]$Matches[1] }
            if ($cmd -match '(?:^|\s)-c\s+(\d+)')  { $ctx  = [int]$Matches[1] }
            if ($cmd -match '(?:^|\s)-ctk\s+(\S+)') { $kvk = $Matches[1] }
            if ($cmd -match '(?:^|\s)-ctv\s+(\S+)') { $kvv = $Matches[1] }
            [pscustomobject]@{ Pid = $_.ProcessId; ModelPath = $modelPath; Port = $port; Ctx = $ctx; KvK = $kvk; KvV = $kvv; CommandLine = $cmd }
        }
}

function Resolve-ModelByPath {
    param([string]$Path)
    if (-not $Path) { return $null }
    $leaf = Split-Path -Leaf $Path
    foreach ($k in $Models.Keys) {
        if ([System.IO.Path]::GetFileName($Models[$k].File) -eq $leaf) { return $Models[$k] }
    }
    $null
}

function Test-Endpoint {
    param([int]$Port)
    try { $null = Invoke-RestMethod "http://127.0.0.1:$Port/v1/models" -TimeoutSec 2; $true }
    catch { $false }
}

# ---------------------------------------------------------------- 核心：llama.cpp

function Get-LlmStatus {
    $gpu = Get-GpuMemory
    $procs = @(Get-LlamaServerProcess)
    $first = $procs | Select-Object -First 1
    $runningModel = if ($first) { Resolve-ModelByPath $first.ModelPath } else { $null }

    $out = foreach ($k in ($Models.Keys | Sort-Object { $Models[$_].Port })) {
        $m = $Models[$k]
        if ($m.Kind -ne 'llama') { continue }

        $state = 'stopped'; $pid_ = $null; $ready = $false; $note = ''; $ctxShow = $m.Ctx
        if ($runningModel -and $runningModel.Key -eq $k) {
            $state = 'running'; $pid_ = $first.Pid
            $ready = Test-Endpoint $(if ($first.Port) { $first.Port } else { $m.Port })
            if (-not $ready) { $state = 'starting' }
            if ($first.Ctx) { $ctxShow = $first.Ctx }
        } elseif ($runningModel) {
            $note = "被 $($runningModel.Name) 占用"
        }

        $kvShow = $m.KvTypeK
        if (($state -eq 'running') -and $first.KvK) { $kvShow = $first.KvK }

        [pscustomobject]@{
            Key = $k; Name = $m.Name; Kind = 'llama'; State = $state; Pid = $pid_
            Port = $m.Port; Ctx = $ctxShow; Kv = $kvShow; Ready = $ready; VramEst = $m.Vram
            ModelFile = $m.File; Note = $note
            GpuUsed = $gpu.Used; GpuTotal = $gpu.Total
        }
    }
    $out
}

function Start-LlmModel {
    param([string]$Key, [int]$CtxOverride = 0)

    if (-not $Models.ContainsKey($Key)) { return [pscustomobject]@{ Ok=$false; Code=1; Message="未知模型: $Key"; Pid=$null } }
    $m = $Models[$Key]
    if ($m.Kind -ne 'llama') { return [pscustomobject]@{ Ok=$false; Code=1; Message="$($m.Name) 不是 llama 模型"; Pid=$null } }

    if (-not (Test-Path -LiteralPath $m.File)) {
        return [pscustomobject]@{ Ok=$false; Code=4; Message="模型文件缺失: $($m.File)"; Pid=$null }
    }
    $exe = Join-Path $AppDir 'llama-server.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        return [pscustomobject]@{ Ok=$false; Code=4; Message="找不到 llama-server.exe: $AppDir"; Pid=$null }
    }

    $running = @(Get-LlamaServerProcess)
    if ($running.Count -gt 0) {
        $cur = Resolve-ModelByPath $running[0].ModelPath
        if ($cur -and $cur.Key -eq $Key) {
            return [pscustomobject]@{ Ok=$true; Code=0; Message="$($m.Name) 已在运行 (pid $($running[0].Pid))"; Pid=$running[0].Pid }
        }
        $msg = if ($cur) { "已有 $($cur.Name) 在运行，请先停止" } else { "已有 llama-server 在运行 (pid $($running[0].Pid))，请先停止" }
        return [pscustomobject]@{ Ok=$false; Code=5; Message=$msg; Pid=$null }
    }

    if (Test-PortBusy $m.Port) {
        return [pscustomobject]@{ Ok=$false; Code=2; Message="端口 $($m.Port) 已被其他程序占用"; Pid=$null }
    }

    $ctx = if ($CtxOverride -gt 0) { $CtxOverride } else { $m.Ctx }
    if ($ctx -gt $m.MaxCtx) { $ctx = $m.MaxCtx }

    # 启动前预检：余量不够时宁可拒绝，也不要让它 OOM 或静默降级到 CPU（风险 O2 / O4）
    $expect = Get-VramExpect $m $ctx
    $gpuPre = Get-GpuMemory
    $preWarning = ''
    if ($gpuPre.Ok -and $expect -gt 0) {
        if ($gpuPre.Free -lt $expect) {
            return [pscustomobject]@{
                Ok = $false; Code = 7; Pid = $null
                Message = "显存余量不足：这一档约需 $expect MiB，当前仅余 $($gpuPre.Free) MiB。" +
                          "先停掉占用显存的程序，或用 -Ctx 降档（见风险清单 O2 / O4）"
            }
        }
        if ($gpuPre.Free -lt ($expect + 200)) {
            $preWarning = "余量偏紧：剩 $($gpuPre.Free) MiB / 约需 $expect MiB，" +
                          "可能静默降级到 CPU —— 起服后核对日志里 offloaded X/Y 是否相等"
        }
    }

    # 思考控制参数校验：宁可拒绝启动，也不要带着错参数跑起来
    $validEfforts = @('off','minimal','low','medium','high','xhigh','max','none')
    if ($m.ReasoningBudget -lt -1) {
        return [pscustomobject]@{ Ok=$false; Code=1; Message="reasoningBudget 必须 >= -1（-1=不限制，0=立即结束思考），当前 $($m.ReasoningBudget)"; Pid=$null }
    }
    if ($m.ReasoningEffortFallback -and $validEfforts -notcontains $m.ReasoningEffortFallback) {
        return [pscustomobject]@{ Ok=$false; Code=1; Message="reasoningEffortFallback 非法: $($m.ReasoningEffortFallback)（可选 $($validEfforts -join '/')）"; Pid=$null }
    }
    if ($m.ReasoningEffortAllow) {
        $badAllow = @($m.ReasoningEffortAllow -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $validEfforts -notcontains $_ })
        if ($badAllow.Count -gt 0) {
            return [pscustomobject]@{ Ok=$false; Code=1; Message="reasoningEffortAllow 含非法档位: $($badAllow -join ', ')"; Pid=$null }
        }
    }

    # KV 量化类型：必须落在本 build 支持的白名单内（由 --help 实测得到，不是猜的）
    $validKv = @('f32','f16','bf16','q8_0','q4_0','q4_1','iq4_nl','q5_0','q5_1')
    if ($m.KvTypeK -and ($validKv -notcontains $m.KvTypeK)) {
        return [pscustomobject]@{ Ok=$false; Code=1; Message="kvTypeK 非法: $($m.KvTypeK)（可选 $($validKv -join '/')）"; Pid=$null }
    }
    if ($m.KvTypeV -and ($validKv -notcontains $m.KvTypeV)) {
        return [pscustomobject]@{ Ok=$false; Code=1; Message="kvTypeV 非法: $($m.KvTypeV)（可选 $($validKv -join '/')）"; Pid=$null }
    }

    # 注意：必须用双引号插值。PowerShell 中 -f 优先级高于 +，'a'+'b' -f x 只会格式化最后一段。
    $argLine = "-m `"$($m.File)`" -ngl 99 -fa on -c $ctx -a $($m.Alias) -np 1 -cram 24576 " +
               "--host 127.0.0.1 --port $($m.Port) --no-webui " +
               "--temp 1.0 --top-p 0.95 --top-k 20 --min-p $($m.MinP) --presence-penalty 1.0 --repeat-penalty 1.0"

    # 思考预算：限制思考 token 数，耗尽时由 llama-server 注入收尾提示，避免整包预算耗在思考里
    if ($m.ReasoningBudget -ge 0) { $argLine += " --reasoning-budget $($m.ReasoningBudget)" }
    # 档位白名单 + 回退：非法档位（minimal/high/max）改为映射，而不是直达模板抛出 HTTP 500
    if ($m.ReasoningEffortAllow)    { $argLine += " --reasoning-effort-allow $($m.ReasoningEffortAllow)" }
    if ($m.ReasoningEffortFallback) { $argLine += " --reasoning-effort-fallback $($m.ReasoningEffortFallback)" }
    # KV 量化：用显存换上下文。依赖 -fa on（已是基线参数）
    if ($m.KvTypeK) { $argLine += " -ctk $($m.KvTypeK)" }
    if ($m.KvTypeV) { $argLine += " -ctv $($m.KvTypeV)" }

    $outLog = Join-Path $LogDir "serve-$Key.out.log"
    $errLog = Join-Path $LogDir "serve-$Key.err.log"

    $p = Start-Process -FilePath $exe -ArgumentList $argLine `
         -RedirectStandardOutput $outLog -RedirectStandardError $errLog -PassThru -NoNewWindow

    for ($i = 0; $i -lt 60; $i++) {
        Start-Sleep -Milliseconds 1000
        if (Test-Endpoint $m.Port) {
            # 记录启动前基线，供 Stop-LlmModel 校验显存是否回落
            if ($gpuPre.Ok) { Save-GpuBaseline -Key $Key -ProcId $p.Id -UsedMiB $gpuPre.Used -TotalMiB $gpuPre.Total }
            # RWKV 需要配套的思考代理，否则思考会糊在正文里
            $readyMsg = "$($m.Name) 已就绪"
            if ($Key -eq 'rwkv72b') { $pr = Start-RwkvProxy; $readyMsg += "；" + $pr.Message }
            return [pscustomobject]@{
                Ok = $true; Code = 0; Message = $readyMsg; Pid = $p.Id; Ctx = $ctx
                VramBefore = $gpuPre.Used; VramExpect = $expect; Warning = $preWarning
            }
        }
        if ($p.HasExited) { break }
    }

    $tail = ''
    if (Test-Path -LiteralPath $errLog) { $tail = (Get-Content -LiteralPath $errLog -Tail 8 -Encoding UTF8) -join "`n" }
    if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    [pscustomobject]@{ Ok=$false; Code=3; Message="启动超时或失败"; Pid=$null; Detail=$tail }
}

# ---------------------------------------------------------------- RWKV 思考代理
# RWKV7 的模板把 `<think` 预先塞进提示词，llama.cpp 认不出，思考全留在 content 里。
# 代理（tools\rwkv-think-proxy.js）在 8083 上把思考拆进 reasoning_content，DSH/opencode 指 8083。

$script:RwkvProxyScript = Join-Path $RootDir 'tools\rwkv-think-proxy.js'
$script:RwkvProxyPort   = 8083
$script:RwkvModelPort   = 8082

function Get-RwkvProxyProcess {
    @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
      Where-Object { $_.CommandLine -and $_.CommandLine -like '*rwkv-think-proxy.js*' })
}

function Start-RwkvProxy {
    $existing = @(Get-RwkvProxyProcess)
    if ($existing.Count -gt 0) {
        return [pscustomobject]@{ Ok=$true; Code=0; Message="思考代理 :8083 已在运行 (pid $($existing[0].ProcessId))" }
    }
    if (-not (Test-Path -LiteralPath $script:RwkvProxyScript)) {
        return [pscustomobject]@{ Ok=$false; Code=6; Message="找不到代理脚本: $($script:RwkvProxyScript)" }
    }
    $nodeCmd = Get-Command node -ErrorAction SilentlyContinue
    if (-not $nodeCmd) { return [pscustomobject]@{ Ok=$false; Code=6; Message='找不到 node.exe，无法启动思考代理' } }

    Start-Process -FilePath $nodeCmd.Source `
        -ArgumentList @($script:RwkvProxyScript, '--listen', "$($script:RwkvProxyPort)", '--upstream', "http://127.0.0.1:$($script:RwkvModelPort)") `
        -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $LogDir 'proxy.out.log') `
        -RedirectStandardError (Join-Path $LogDir 'proxy.err.log') | Out-Null

    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 300
        try {
            $null = Invoke-RestMethod "http://127.0.0.1:$($script:RwkvProxyPort)/healthz" -TimeoutSec 1
            return [pscustomobject]@{ Ok=$true; Code=0; Message="思考代理 :8083 已就绪" }
        } catch {}
    }
    [pscustomobject]@{ Ok=$false; Code=3; Message="思考代理启动超时（见 logs\proxy.err.log）" }
}

function Stop-RwkvProxy {
    $procs = @(Get-RwkvProxyProcess)
    if ($procs.Count -eq 0) { return [pscustomobject]@{ Ok=$true; Code=0; Message='思考代理未运行' } }
    foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    [pscustomobject]@{ Ok=$true; Code=0; Message="已停止思考代理（$($procs.Count) 个进程）" }
}

# ---------------------------------------------------------------- REA MCP 开关状态
# REA 会注入 274 个工具（约 10 万 token），本地小上下文模型装不下。
# 开关本体在 tools\dsh-rea-toggle.ps1，这里只负责读状态给控制台显示。

function Get-ReaMcpState {
    $path = Join-Path $HOME '.dsh\cordis.patch.yml'
    if (-not (Test-Path -LiteralPath $path)) {
        return [pscustomobject]@{ Configured = $false; Enabled = $null; Path = $path }
    }
    $lines = @([System.IO.File]::ReadAllLines($path, [System.Text.Encoding]::UTF8))
    $begin = -1; $end = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $t = $lines[$i].Trim()
        if ($t -eq '# >>> rea-mcp:begin') { $begin = $i }
        elseif ($t -eq '# <<< rea-mcp:end') { $end = $i }
    }
    if ($begin -ge 0 -and $end -gt $begin) {
        $enabled = $true
        for ($i = $begin + 1; $i -lt $end; $i++) {
            if ([string]::IsNullOrWhiteSpace($lines[$i])) { continue }
            $enabled = -not $lines[$i].StartsWith('#~ ')
            break
        }
        return [pscustomobject]@{ Configured = $true; Enabled = $enabled; Path = $path }
    }
    $has = ((@($lines) -join "`n") -match 'rea-mcp')
    [pscustomobject]@{ Configured = $has; Enabled = $null; Path = $path }
}

function Set-ReaMcpEnabled {
    param([bool]$Enable)
    $toggle = Join-Path $RootDir 'tools\dsh-rea-toggle.ps1'
    if (-not (Test-Path -LiteralPath $toggle)) {
        return [pscustomobject]@{ Ok = $false; Message = "找不到 $toggle" }
    }
    $act = if ($Enable) { 'on' } else { 'off' }
    $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', $toggle, $act) -Wait -PassThru -WindowStyle Hidden
    $st = Get-ReaMcpState
    $label = if ($st.Enabled -eq $true) { '已启用' } elseif ($st.Enabled -eq $false) { '已关闭' } else { '状态未知' }
    [pscustomobject]@{
        Ok = ($p.ExitCode -eq 0)
        Message = if ($p.ExitCode -eq 0) { "REA MCP $label（重启 DSH 生效）" } else { '切换失败，见输出的备份文件' }
    }
}

function Stop-LlmModel {
    $gpuPre = Get-GpuMemory
    $procs = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) {
        Remove-GpuBaseline
        $pr = Stop-RwkvProxy
        return [pscustomobject]@{
            Ok = $true; Code = 0; Stopped = @(); Message = "没有 llama-server 在运行；$($pr.Message)"
            Verified = $null; Warning = ''
        }
    }

    $baseline = Read-GpuBaseline

    $ids = @()
    foreach ($p in $procs) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; $ids += $p.Id } catch {} }
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 500
        if (-not (Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)) { break }
    }
    $left = @(Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue)
    Remove-GpuBaseline

    if ($left.Count -gt 0) {
        return [pscustomobject]@{
            Ok = $false; Code = 6; Stopped = $ids
            Message = "仍有残留: $(($left.Id) -join ',')"
            Verified = $false; Warning = '进程未退出，显存不会释放'
        }
    }

    # 只采信「本次停掉的进程」留下的基线，避免拿别的会话说事
    $baseMiB = $null
    if ($baseline -and ($ids -contains [int]$baseline.pid)) { $baseMiB = [int]$baseline.beforeMiB }

    $after = $null; $verified = $null; $warn = ''
    if ($null -ne $baseMiB) {
        $w = Wait-GpuReclaim -BaselineMiB $baseMiB
        $after = $w.After; $verified = $w.Ok
        if ((-not $w.Ok) -and ($null -ne $after)) {
            $warn = "显存未回落到基线：基线 $baseMiB MiB，当前 $after MiB —— 可能有残留进程，或被其他程序占用"
        }
    } else {
        $g = Get-GpuMemory
        if ($g.Ok) { $after = $g.Used }
    }

    $beforeText = if ($gpuPre.Ok) { $gpuPre.Used } else { '?' }
    $msg = "已停止 $($ids.Count) 个进程"
    if ($null -ne $after) {
        $tail = if ($null -ne $baseMiB) {
            if ($verified) { "已回落基线 $baseMiB" } else { "未回落到基线 $baseMiB" }
        } else { '未记录启动基线' }
        $msg += "（显存 $beforeText → $after MiB，$tail）"
    }

    $pr = Stop-RwkvProxy
    if ($pr.Message -and $pr.Message -ne '思考代理未运行') { $msg += "；$($pr.Message)" }

    [pscustomobject]@{
        Ok = $true; Code = 0; Stopped = $ids
        Message  = $msg
        Verified = $verified
        Warning  = $warn
        VramBefore = if ($gpuPre.Ok) { $gpuPre.Used } else { $null }
        VramAfter  = $after
        Baseline   = $baseMiB
    }
}

# ---------------------------------------------------------------- 核心：Ollama（三层）

function Get-OllamaStatus {
    $appProc = @(Get-Process -Name 'ollama app' -ErrorAction SilentlyContinue)
    $srvProc = @(Get-Process -Name 'ollama' -ErrorAction SilentlyContinue)

    $apiOk = $false; $loaded = @(); $installed = @()
    try {
        $tags = Invoke-RestMethod 'http://127.0.0.1:11434/api/tags' -TimeoutSec 2
        $apiOk = $true
        $installed = @($tags.models | ForEach-Object { $_.name })
        $ps = Invoke-RestMethod 'http://127.0.0.1:11434/api/ps' -TimeoutSec 2
        $loaded = @($ps.models | ForEach-Object {
            [pscustomobject]@{ Name = $_.name; VramMiB = [int](($_.size_vram) / 1MB) }
        })
    } catch {}

    [pscustomobject]@{
        AppRunning = ($appProc.Count -gt 0)
        AppPid     = if ($appProc.Count -gt 0) { $appProc[0].Id } else { $null }
        ServerRunning = ($srvProc.Count -gt 0)
        ServerPid  = if ($srvProc.Count -gt 0) { $srvProc[0].Id } else { $null }
        ApiOk      = $apiOk
        Port       = 11434
        Loaded     = $loaded
        Installed  = $installed
    }
}

function Start-Ollama {
    $st = Get-OllamaStatus
    if ($st.ApiOk) { return [pscustomobject]@{ Ok=$true; Code=0; Message="Ollama 已在线" } }

    # 优先启动托盘应用（ollama app.exe），它会自己拉起 serve；
    # 直接运行 ollama.exe 不会常驻，只会打印帮助后退出。
    $dir    = Split-Path -Parent $OllamaExe
    $appExe = Join-Path $dir 'ollama app.exe'
    if (Test-Path -LiteralPath $appExe) {
        Start-Process -FilePath $appExe | Out-Null
    } elseif (Test-Path -LiteralPath $OllamaExe) {
        Start-Process -FilePath $OllamaExe -ArgumentList 'serve' -WindowStyle Hidden | Out-Null
    } else {
        return [pscustomobject]@{ Ok=$false; Code=4; Message="找不到 Ollama 可执行文件: $dir" }
    }

    for ($i = 0; $i -lt 50; $i++) {
        Start-Sleep -Milliseconds 800
        if ((Get-OllamaStatus).ApiOk) { return [pscustomobject]@{ Ok=$true; Code=0; Message="Ollama 已启动" } }
    }
    [pscustomobject]@{ Ok=$false; Code=3; Message="Ollama 启动超时，请手动检查托盘应用" }
}

function Stop-OllamaModel {
    $st = Get-OllamaStatus
    if (-not $st.ApiOk) { return [pscustomobject]@{ Ok=$false; Code=5; Message="Ollama 服务未运行"; Unloaded=@() } }
    if ($st.Loaded.Count -eq 0) { return [pscustomobject]@{ Ok=$true; Code=0; Message="没有已加载的模型"; Unloaded=@() } }

    $names = @()
    foreach ($l in $st.Loaded) {
        try { & $OllamaExe stop $l.Name 2>&1 | Out-Null } catch { }
        $names += $l.Name
    }
    Start-Sleep -Milliseconds 800
    [pscustomobject]@{ Ok=$true; Code=0; Message="已卸载: $($names -join ', ')"; Unloaded=$names }
}

function Stop-Ollama {
    $ids = @()
    foreach ($p in @(Get-Process -Name 'ollama','ollama app' -ErrorAction SilentlyContinue)) {
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop; $ids += $p.Id } catch {}
    }
    [pscustomobject]@{
        Ok = $true; Code = 0; Stopped = $ids
        Message = if ($ids.Count) { "已停止 Ollama（含托盘应用，需手动重开）" } else { "Ollama 本来就未运行" }
    }
}





