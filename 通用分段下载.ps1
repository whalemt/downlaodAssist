<#
  通用多线程分段下载器  v1.0   （实测通过：微软官方 Windows 11 ISO 8.49 GB）
  ----------------------------------------------------------------------------
  思路：把大文件切成若干分段并行下载；每个分段内再用"小片请求"逐片取回后追加，
        单片体积小才不会被源站中途断流；单片拿不到数据就砍掉重连，不会死等。
  能力：断点续传（重复运行不会从头下） / 停滞自动重连 / 分段校验 / 合并 / SHA256
  显示：运行中把日志新增内容实时回显到窗口，最底一行是动态进度（百分比 / 已下 MB / 速率 / 剩余）
  依赖：Windows 自带 curl（C:\Windows\System32\curl.exe）；PowerShell 5.1 与 pwsh 7 均可运行
  ----------------------------------------------------------------------------
  用法：只改下面【配置区】的 4 项，然后执行
        powershell -NoProfile -ExecutionPolicy Bypass -File ".\通用分段下载.ps1"
#>

param(
  [string]$Url,
  [string]$UrlFile,
  [string]$OutFile,
  [string]$PartDir,
  [string]$LogFile,
  [int]$Segments = 0,
  [int]$Workers = 0,
  [int]$ChunkMB = 0,
  [int]$StallSeconds = 0,
  [int64]$Total = 0,
  [int]$Worker = -1
)

# ============================== 配置区（只改这里） ==============================
$Cfg = @{
  Url          = ''                                  # 源头直链（二选一）
  UrlFile      = 'E:\download_soft\sourceUrl.txt'   # 或把链接存到一个 txt 里，这里填 txt 路径（推荐，免去 & 转义）
  OutFile      = 'E:\download_soft\winXP.iso'          # 最终文件完整路径（目录不存在会自动创建）
  PartDir      = 'E:\download_soft\tmpFileParts' # 分段临时目录，留空 = 最终文件 + "_parts"
  LogFile      = 'E:\download_soft\download.log'     # 日志文件，留空 = 最终文件 + ".log"
  Segments     = 12                                  # 分几段并行（中途别改，改了旧分段对不上会重下）
  Workers      = 12                                  # 同时下载的分段数，一般等于 Segments
  ChunkMB      = 4                                   # 单次请求的小片大小，1~8 之间最稳
  StallSeconds = 900                                 # 全局完全没进展多少秒后退出（保命，不是杀单个请求）
}
# =============================================================================

$ErrorActionPreference = 'Continue'
$curl = 'C:\Windows\System32\curl.exe'
$self = $PSCommandPath

# 参数兜底：命令行没给就用配置区
if(-not $Url -and $Worker -lt 0){
  if($Cfg.Url){ $Url = $Cfg.Url }
  elseif($Cfg.UrlFile -and (Test-Path $Cfg.UrlFile)){ $Url = (Get-Content -LiteralPath $Cfg.UrlFile -Raw).Trim() }
}
if(-not $OutFile){ $OutFile = $Cfg.OutFile }
if(-not $PartDir){ $PartDir = $OutFile + '_parts' }
if(-not $LogFile){ $LogFile = $OutFile + '.log' }
if($Segments -le 0){ $Segments = $Cfg.Segments }
if($Workers -le 0){ $Workers = $Cfg.Workers }
if($ChunkMB -le 0){ $ChunkMB = $Cfg.ChunkMB }
if($StallSeconds -le 0){ $StallSeconds = $Cfg.StallSeconds }

foreach($p in @($OutFile,$PartDir,$LogFile)){ $null = New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force -ErrorAction SilentlyContinue }
New-Item -ItemType Directory -Path $PartDir -Force | Out-Null

function L($m){ Add-Content -LiteralPath $LogFile -Value ("[" + (Get-Date).ToString('HH:mm:ss') + "] " + $m) -Encoding utf8 -ErrorAction SilentlyContinue }

# --------------------- 控制台实时回显（把日志新增内容同步到窗口） ---------------------
$script:logPos = 0L
$script:statusLen = 0

function Clear-Status {
  if($script:statusLen -gt 0){
    Write-Host ("`r" + (' ' * ($script:statusLen + 4)) + "`r") -NoNewline
    $script:statusLen = 0
  }
}

# 只打印"完整行"（以换行结尾的部分），未写完的半行留到下次，避免多个子进程并行写日志时截断
function Show-NewLog {
  if(-not (Test-Path -LiteralPath $LogFile)){ return }
  try { $fs = [System.IO.File]::Open($LogFile, 'Open', 'Read', 'ReadWrite') } catch { return }
  try {
    if($fs.Length -le $script:logPos){ return }
    $fs.Position = $script:logPos
    $n = [int]($fs.Length - $script:logPos)
    $buf = New-Object byte[] $n
    $null = $fs.Read($buf, 0, $n)
    $text = [System.Text.Encoding]::UTF8.GetString($buf)
    $idx = $text.LastIndexOf("`n")
    if($idx -lt 0){ return }
    $done = $text.Substring(0, $idx + 1)
    $script:logPos += [System.Text.Encoding]::UTF8.GetByteCount($done)
    Clear-Status
    foreach($ln in ($done -split "`r?`n")){
      $ln = $ln.TrimStart([char[]]@(0xFEFF))
      if($ln.Trim().Length -gt 0){ Write-Host $ln }
    }
  } finally { $fs.Dispose() }
}

# 同一行覆盖刷新的动态进度条
function Show-Status($t){
  $pad = ''
  if($script:statusLen -gt $t.Length){ $pad = (' ' * ($script:statusLen - $t.Length)) }
  Write-Host ("`r" + $t + $pad) -NoNewline
  $script:statusLen = $t.Length
}
function Get-ContentRange(){ param($u,$tmpTag)
  $h = Join-Path $env:TEMP ("hdrtmp_{0}.txt" -f $tmpTag)
  $b = Join-Path $env:TEMP ("bodytmp_{0}.bin" -f $tmpTag)
  & $curl -s --noproxy '*' -A 'Mozilla/5.0' -r 0-1 -D $h -o $b $u | Out-Null
  $raw = Get-Content -LiteralPath $h -Raw -ErrorAction SilentlyContinue
  Remove-Item $h,$b -Force -ErrorAction SilentlyContinue
  if($raw -match '(?i)content-range:\s*bytes\s+\d+-\d+/(\d+)'){ return [int64]$Matches[1] }
  return 0L
}

# ===================== 子进程模式：只负责一个分段，逐片取回 =====================
if($Worker -ge 0){
  if($Total -le 0){ $Total = Get-ContentRange $Url "w$Worker" }
  if($Total -le 0){ L "worker $Worker 取不到文件总大小，退出"; exit 3 }
  $segSize = [math]::Floor($Total / $Segments)
  $st  = [int64]$Worker * $segSize
  $en  = if($Worker -eq $Segments-1){ [int64]($Total - 1) } else { [int64](($Worker+1) * $segSize) - 1 }
  $want = $en - $st + 1
  $part = Join-Path $PartDir ("part{0:D3}.bin" -f $Worker)
  # 小片临时文件放在分段目录里、每个分段固定一个文件名：不会跨次运行残留、也不会重复计入进度
  $chunkFile = Join-Path $PartDir ("_chunk{0:D3}.bin" -f $Worker)
  $chunkBytes = [int64]$ChunkMB * 1MB
  $fail = 0
  while($true){
    $have = if(Test-Path $part){ (Get-Item $part).Length } else { 0L }
    if($have -gt $want){
      # 上几轮若有重复 worker 同时追加，会多出整片数据；多出来的只可能是重复的尾部，截掉即可
      L "worker $Worker 分段超出预期（$have > $want），截断尾部多余部分"
      $fs = [System.IO.File]::Open($part,'Open','ReadWrite')
      try { $fs.SetLength($want) } finally { $fs.Dispose() }
      $have = $want
    }
    if($have -ge $want){ L "worker $Worker 完成 $have/$want"; exit 0 }
    $from = $st + $have
    $to = [math]::Min([int64]($from + $chunkBytes - 1), $en)
    Remove-Item $chunkFile -Force -ErrorAction SilentlyContinue
    & $curl -s --noproxy '*' -A 'Mozilla/5.0' --retry 0 --connect-timeout 15 --speed-limit 4096 --speed-time 15 --max-time 120 `
      -r "$from-$to" -o $chunkFile $Url | Out-Null
    $got = if(Test-Path $chunkFile){ (Get-Item $chunkFile).Length } else { 0L }
    if($got -gt 0){
      $fs = [System.IO.File]::Open($part, 'Append', 'Write')
      $src = [System.IO.File]::OpenRead($chunkFile)
      $src.CopyTo($fs); $src.Dispose(); $fs.Dispose()
      Remove-Item $chunkFile -Force -ErrorAction SilentlyContinue
      $fail = 0
    } else {
      $fail++
      if($fail -ge 8){ L "worker $Worker 连续 8 次拿不到数据，退出让主进程重拉"; exit 5 }
      Start-Sleep -Seconds 2
    }
  }
}

# ============================ 主进程模式 ============================
if(-not $Url){ Write-Output '错误：没有配置源头链接（Cfg.Url 或 Cfg.UrlFile）'; exit 2 }
if(-not $OutFile){ Write-Output '错误：没有配置最终文件路径（Cfg.OutFile）'; exit 2 }

# 从当前日志末尾开始回显，避免续传时把历史几百行全刷一遍
if(Test-Path -LiteralPath $LogFile){ $script:logPos = (Get-Item -LiteralPath $LogFile).Length }

L ("==== 启动 Segments=$Segments Workers=$Workers Chunk=${ChunkMB}MB ====")
L ("输出 $OutFile")
L ("分段 $PartDir")
Show-NewLog
$Total = Get-ContentRange $Url 'main'
if($Total -le 0){ L '取不到文件总大小（链接失效或网络不通），退出'; Show-NewLog; exit 2 }
L ("总大小 $Total 字节 (" + [math]::Round($Total/1MB,1) + " MB)")
Show-NewLog
$segSize = [math]::Floor($Total / $Segments)

# 上次被强杀时留下的半截小片没有意义，先清掉，免得一启动就把"在传"算成几十 MB
Get-ChildItem -Path $PartDir -Filter '_chunk*.bin' -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue

# 单实例保护 + 清掉上一次遗留的 worker：两个进程同时往同一个 part 追加会把数据写乱（表现为分段超出应有长度）
$script:mainLock = New-Object System.Threading.Mutex($false, ("Global\dl_" + ($PartDir -replace '[^A-Za-z0-9]', '')))
if(-not $script:mainLock.WaitOne(0)){
  Write-Host '同一个目标已经有另一个下载进程在运行，本进程退出（避免重复追加同一分段）'
  exit 6
}
foreach($sp in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -like "*$PartDir*" -and $_.CommandLine -like '*-Worker*' })){
  L ("结束上一轮遗留的 worker 进程 PID " + $sp.ProcessId)
  Stop-Process -Id $sp.ProcessId -Force -ErrorAction SilentlyContinue
}
Show-NewLog

# ============ 作业对象：本窗口无论怎么退出（Ctrl+C / 关窗口 / 被杀），worker 与 curl 都被系统连带回收 ============
# 原因：worker 是独立控制台的子进程，Ctrl+C 只送到本控制台，到不了它们；Windows 又不会替父进程杀子进程。
# 有了带 KILL_ON_JOB_CLOSE 的作业对象，只要本进程消失，作业句柄关闭，整棵进程树由内核清掉。
$jobCode = @'
using System;
using System.Runtime.InteropServices;
public class DlJob {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  public static extern IntPtr CreateJobObject(IntPtr sec, string name);
  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool SetInformationJobObject(IntPtr job, int infoClass, IntPtr info, uint len);
  [DllImport("kernel32.dll", SetLastError = true)]
  public static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
  [DllImport("kernel32.dll")]
  public static extern IntPtr GetCurrentProcess();
  // 各 Windows 版本接受的 JOBOBJECT_EXTENDED_LIMIT_INFORMATION 长度不同（本机实测 144，旧文档写 112），逐个试到通过
  public static string CreateKillOnClose(string name) {
    IntPtr h = CreateJobObject(IntPtr.Zero, name);
    if (h == IntPtr.Zero) return "create_fail";
    int[] lens = new int[] { 144, 112, 120, 128, 136, 152, 160 };
    bool ok = false;
    foreach (int len in lens) {
      IntPtr buf = Marshal.AllocHGlobal(len);
      for (int i = 0; i < len; i += 4) { Marshal.WriteInt32(buf, i, 0); }
      Marshal.WriteInt32(buf, 16, 0x2000);   // 偏移 16 = LimitFlags；0x2000 = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
      ok = SetInformationJobObject(h, 9, buf, (uint)len);
      Marshal.FreeHGlobal(buf);
      if (ok) { break; }
    }
    if (!ok) { return "set_fail"; }
    if (!AssignProcessToJobObject(h, GetCurrentProcess())) { return "assign_fail"; }
    return "ok:" + h.ToString();
  }
}
'@
try {
  Add-Type -TypeDefinition $jobCode -ErrorAction Stop
  $jr = [DlJob]::CreateKillOnClose("Global\dljob_" + ($PartDir -replace '[^A-Za-z0-9]', ''))
  if($jr -like 'ok:*'){
    L '已启用作业对象保护：Ctrl+C、关窗口或结束本进程时，worker 和 curl 会被系统一起清掉'
  } else {
    L ("警告：作业对象未生效（" + $jr + "），Ctrl+C 后可能残留 worker 进程")
  }
} catch {
  L ("警告：作业对象不可用（" + $_.Exception.Message + "），Ctrl+C 后可能残留 worker 进程")
}
Show-NewLog

# 把秒数说成人话
function FmtEta($sec){
  if($sec -le 0){ return '' }
  if($sec -lt 3600){ return ([math]::Round($sec/60, 0)).ToString() + ' 分钟' }
  return ([math]::Round($sec/3600, 1)).ToString() + ' 小时'
}

$pwsh = [System.Diagnostics.Process]::GetCurrentProcess().Path
$procs = @{}
$prevAll = -1L          # 上一轮的已下总量（判是否还在增长）
$lastLog = Get-Date
$noGrowSince = Get-Date
$totalMB = [math]::Round($Total/1MB,1)
$samples = New-Object System.Collections.ArrayList   # 最近 60 秒的 (时刻, 已下字节) 采样，用来算平稳速率
$rate = 0.0

while($true){
  $now = Get-Date
  $tot = 0L; $infl = 0L; $allDone = $true
  for($i=0; $i -lt $Segments; $i++){
    $st = [int64]$i * $segSize
    $en = if($i -eq $Segments-1){ [int64]($Total - 1) } else { [int64](($i+1) * $segSize) - 1 }
    $want = $en - $st + 1
    $part = Join-Path $PartDir ("part{0:D3}.bin" -f $i)
    $have = if(Test-Path $part){ (Get-Item $part).Length } else { 0L }
    if($have -gt $want){
      # 早几轮若有重复 worker 同时追加，分段会长出重复尾部；这里统一截断，否则合并后大小必然不符
      $fs = [System.IO.File]::Open($part, 'Open', 'ReadWrite')
      try { $fs.SetLength($want) } finally { $fs.Dispose() }
      $have = $want
      L ("part $i 超出应有长度，已截断为 $want 字节")
    }

    # 正在下载的小片（最近 15 秒还在写）也算进度，否则窗口会长时间停在整 MB 的台阶上
    $live = 0L
    $cf = Join-Path $PartDir ("_chunk{0:D3}.bin" -f $i)
    if(Test-Path -LiteralPath $cf){ $live = (Get-Item -LiteralPath $cf).Length }
    $infl += $live
    $tot += [math]::Min($have + $live, $want)

    if($have -lt $want){
      $allDone = $false
      $alive = $procs.ContainsKey($i) -and (-not $procs[$i].HasExited)
      if(-not $alive){
        $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File',("`"$self`""),
               '-Url',("`"$Url`""),'-OutFile',("`"$OutFile`""),'-PartDir',("`"$PartDir`""),'-LogFile',("`"$LogFile`""),
               '-Segments',$Segments,'-Workers',$Workers,'-ChunkMB',$ChunkMB,'-Total',$Total,'-Worker',$i)
        # 用 ProcessStartInfo 直建子进程：无窗口显示，且必然继承上面的作业对象，退出时一起被回收
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $pwsh
        $psi.Arguments = (($a | ForEach-Object { $_.ToString() }) -join ' ')
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        [void]$p.Start()
        $procs[$i] = $p
        L ("拉起 worker $i （已有 $have / $want 字节）")
      }
    }
  }
  if($allDone){ break }

  Show-NewLog                       # 子进程写进日志的完成/重连信息，实时刷到窗口
  $changed = ($tot -ne $prevAll)
  if($changed){ $noGrowSince = $now }
  $prevAll = $tot

  # 速率用最近 60 秒滑动窗口算，避免"一个 4MB 小片刚落地"造成的忽高忽低
  [void]$samples.Add(@($now, $tot))
  while($samples.Count -gt 2 -and (($now - $samples[0][0]).TotalSeconds -gt 60)){ $samples.RemoveAt(0) }
  $sp = $samples[0]
  $span = ($now - $sp[0]).TotalSeconds
  if($span -ge 3){ $rate = ($tot - $sp[1]) / $span / 1MB } else { $rate = 0.0 }
  if($rate -lt 0){ $rate = 0.0 }

  # 每 15 秒往日志落一条完整进度（窗口会通过回显看到同一条），避免日志被刷爆
  $dtL = ($now - $lastLog).TotalSeconds
  if($dtL -ge 15 -and ($changed -or $samples.Count -lt 3)){
    $ms = "进度 " + [math]::Round(100*$tot/$Total,2) + "% (" + [math]::Round($tot/1MB,1) + "/" + $totalMB + " MB) 速率 " + [math]::Round($rate,2) + " MB/s"
    if($rate -gt 0.05){ $ms += " 预计剩余 " + (FmtEta ((($Total - $tot)/1MB)/$rate)) }
    L $ms
    Show-NewLog
    $lastLog = $now
  }

  # 窗口底部动态进度行（每 5 秒刷新一次，不写日志）
  $pct = if($Total -gt 0){ [math]::Round(100*$tot/$Total, 2) } else { 0 }
  $st2 = "  >>> " + $pct + "%  " + [math]::Round($tot/1MB,1) + "/" + $totalMB + " MB  " + [math]::Round($rate,2) + " MB/s"
  if($infl -gt 0){ $st2 += "  在传 " + [math]::Round($infl/1MB,2) + " MB" }
  if($rate -gt 0.05){ $st2 += "  剩余约 " + (FmtEta ((($Total - $tot)/1MB)/$rate)) }
  Show-Status $st2

  if(($now - $noGrowSince).TotalSeconds -gt $StallSeconds){
    Clear-Status
    L ("连续 " + [math]::Round($StallSeconds/60) + " 分钟完全没有进展，保留分段后退出（下次重跑会续传）")
    Show-NewLog
    exit 2
  }
  Start-Sleep -Seconds 5
}

Clear-Status
L '全部分段完成，逐段校验'
Show-NewLog
$bad = 0
for($i=0; $i -lt $Segments; $i++){
  $st = [int64]$i * $segSize
  $en = if($i -eq $Segments-1){ [int64]($Total - 1) } else { [int64](($i+1) * $segSize) - 1 }
  $want = $en - $st + 1
  $part = Join-Path $PartDir ("part{0:D3}.bin" -f $i)
  $have = if(Test-Path $part){ (Get-Item $part).Length } else { 0L }
  if($have -ne $want){ $bad++; L ("part $i 字节不符: $have/$want") }
}
if($bad -gt 0){ L ("有 $bad 个分段不完整，保留分段目录，重跑会继续"); Show-NewLog; exit 2 }
Show-NewLog

L '开始合并'
Show-NewLog
$fs = [System.IO.File]::Create($OutFile)
for($i=0; $i -lt $Segments; $i++){
  $part = Join-Path $PartDir ("part{0:D3}.bin" -f $i)
  $in = [System.IO.File]::OpenRead($part); $in.CopyTo($fs); $in.Dispose()
}
$fs.Dispose()
$final = (Get-Item $OutFile).Length
L ("合并完成 $final 字节（期望 $Total）")
Show-NewLog
if($final -eq $Total){
  L '计算 SHA256 ...'
  Show-NewLog
  $hash = (Get-FileHash -LiteralPath $OutFile -Algorithm SHA256).Hash
  L ("SHA256 = " + $hash)
  L 'DONE_OK'
  Show-NewLog
  Remove-Item $PartDir -Recurse -Force -ErrorAction SilentlyContinue
} else {
  L 'DONE_SIZE_MISMATCH'
  Show-NewLog
  exit 2
}
