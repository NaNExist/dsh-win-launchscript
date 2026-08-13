# ============================================================
#  DeepSeek Harness Web 一键启动脚本 (v3)
#  双击 启动DSH.bat：启动服务 -> 打开浏览器 -> 关闭浏览器自动停止服务
#
#  安全原则：
#    - 只有本脚本自己启动的 DSH（$owned）才绑定 Job Object、才在退出时杀掉。
#    - 若 3080 已被占用，先验证其 CommandLine 确实是 @deepseek-ai\dsh，
#      否则报“端口被占用”并退出，绝不误杀其它程序。
# ============================================================

$ErrorActionPreference = 'Stop'

$Root    = $PSScriptRoot
$Url     = 'http://127.0.0.1:3080/'
$Port    = 3080
$BinJs   = Join-Path $Root 'node_modules\@deepseek-ai\dsh\lib\bin.js'
$DataDir = Join-Path $Root 'data'
$env:DSH_HOME = $DataDir

# ---------- 1. 用 netstat 可靠地找端口占用 PID ----------
function Get-PortOwnerPid {
    param([int]$PortNum)
    $raw = & netstat -ano 2>$null
    foreach ($line in $raw) {
        if ($line -match "^\s*TCP\s+\S+:$PortNum\s+\S+\s+LISTENING\s+(\d+)\s*$") {
            $pidVal = [int]$Matches[1]
            if ($pidVal -ne 0) { return $pidVal }
        }
    }
    return 0
}

function Test-ServerReady {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $c.Connect('127.0.0.1', $Port)
        $c.Close()
        return $true
    } catch {
        return $false
    }
}

# 验证某个 PID 的进程是不是 DSH（看 CommandLine 是否含 @deepseek-ai\dsh）
function Test-IsDshProcess {
    param([int]$Pid)
    $cmd = $null
    try {
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId=$Pid" -ErrorAction Stop
        $cmd = $proc.CommandLine
    } catch {
        return $false   # 读取失败视为“无法确认为 DSH”，安全起见按占用处理
    }
    if ([string]::IsNullOrEmpty($cmd)) { return $false }
    return ($cmd -like '*@deepseek-ai\dsh*')
}

# ---------- 2. Job Object：服务随本脚本同生共死（仅用于自己启动的进程） ----------
$JobCs = @'
using System;
using System.Runtime.InteropServices;
public static class DshJob {
    [StructLayout(LayoutKind.Sequential)]
    private struct IO { public ulong a,b,c,d,e,f; }
    [StructLayout(LayoutKind.Sequential)]
    private struct LIMIT { public long x,y; public uint flags; public UIntPtr m1,m2; public uint lim; public UIntPtr aff; public uint p,s; }
    [StructLayout(LayoutKind.Sequential)]
    private struct EXT { public LIMIT basic; public IO io; public UIntPtr a,b,c,d; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateJobObject(IntPtr a, string n);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr h, int c, IntPtr i, uint s);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr h, IntPtr p);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr h);
    public static IntPtr Create() {
        IntPtr j = CreateJobObject(IntPtr.Zero, null);
        if (j == IntPtr.Zero) return IntPtr.Zero;
        var e = new EXT(); e.basic.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        int sz = Marshal.SizeOf(typeof(EXT));
        IntPtr p = Marshal.AllocHGlobal(sz);
        try { Marshal.StructureToPtr(e, p, false); if (!SetInformationJobObject(j, 9, p, (uint)sz)) { CloseHandle(j); return IntPtr.Zero; } }
        finally { Marshal.FreeHGlobal(p); }
        return j;
    }
    public static bool Assign(IntPtr j, int pid) {
        IntPtr hp = OpenProcess(0x0101, false, pid); // PROCESS_SET_QUOTA | PROCESS_TERMINATE
        if (hp == IntPtr.Zero) return false;
        bool ok = AssignProcessToJobObject(j, hp);
        CloseHandle(hp);
        return ok;
    }
    public static void Close(IntPtr j) { if (j != IntPtr.Zero) CloseHandle(j); }
}
'@

$job = [IntPtr]::Zero
try {
    if (-not ('DshJob' -as [type])) { Add-Type -TypeDefinition $JobCs }
    $job = [DshJob]::Create()
} catch {
    $job = [IntPtr]::Zero
}

# ---------- 3. 检查 3080 是否已被占用 ----------
$existingPid = Get-PortOwnerPid $Port

if ($existingPid -ne 0) {
    if (Test-IsDshProcess $existingPid) {
        # 已有一个 DSH 在跑：不是本脚本启动的，所以只打开浏览器、不绑定也不杀
        Write-Host "检测到已在运行的 DSH 服务 (PID $existingPid)。"
        Write-Host "将直接打开浏览器；该实例不是本脚本启动，关闭浏览器不会停止它。"
        Start-Process $Url
        exit 0
    } else {
        $name = (Get-Process -Id $existingPid -ErrorAction SilentlyContinue).ProcessName
        if (-not $name) { $name = '未知程序' }
        Write-Host "错误：端口 $Port 已被其他程序占用 (PID $existingPid, $name)，并非 DSH。"
        Write-Host "请先关闭该程序，或修改本脚本顶部的 `$Port 后重试。"
        exit 1
    }
}

# ---------- 4. 由本脚本启动 DSH（此后 $owned 恒为真） ----------
Write-Host "正在启动 DeepSeek Harness 服务……"
$node = (Get-Command node -ErrorAction SilentlyContinue).Source
if (-not $node) { $node = 'node' }
$server = Start-Process -FilePath $node `
            -ArgumentList ('"{0}" web' -f $BinJs) `
            -WorkingDirectory $Root `
            -WindowStyle Hidden `
            -PassThru
$serverPid = $server.Id

# 只把自己启动的这个进程绑进 Job：脚本退出即被杀
if ($job -ne [IntPtr]::Zero) {
    if (-not [DshJob]::Assign($job, $serverPid)) {
        Write-Host "(提示：未能把服务绑定到脚本进程，异常退出时可能有残留)"
    }
}

# ---------- 5. 等待服务就绪 ----------
$ready = $false
for ($i = 0; $i -lt 120; $i++) {
    if ($server.HasExited) {
        Write-Host "服务启动失败，进程已退出。可手动运行  .\node_modules\.bin\dsh.cmd web  查看日志。"
        exit 1
    }
    if (Test-ServerReady) { $ready = $true; break }
    Start-Sleep -Milliseconds 500
}
if (-not $ready) {
    Write-Host "警告：等待服务就绪超时，仍将尝试打开浏览器。"
}

# ---------- 6. 打开浏览器并等待关闭 ----------
function Get-ProfileBrowserCount {
    param([string]$ProcName, [string]$ProfileDir)
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name='$ProcName'" -ErrorAction Stop
        $n = 0
        foreach ($p in $procs) {
            if ($p.CommandLine -and ($p.CommandLine -like "*$ProfileDir*")) { $n++ }
        }
        return $n
    } catch {
        return -1
    }
}

$chromePath = 'C:\Program Files\Google\Chrome\Application\chrome.exe'
$edgePath   = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
$browserExe = $null
if (Test-Path $chromePath) { $browserExe = $chromePath }
elseif (Test-Path $edgePath) { $browserExe = $edgePath }

try {
    if ($browserExe) {
        $procName    = [System.IO.Path]::GetFileName($browserExe)
        $profileDir  = Join-Path $env:TEMP ('dsh-profile-' + [guid]::NewGuid().ToString('N'))
        $browserArgs = "--user-data-dir=`"$profileDir`" --no-first-run --no-default-browser-check --disable-background-mode --disable-background-networking --disable-features=StartupBoost `"$Url`""
        $browserProc = Start-Process -FilePath $browserExe -ArgumentList $browserArgs -PassThru

        Write-Host ""
        Write-Host "服务已就绪，浏览器已打开。"
        Write-Host "关闭浏览器窗口即可自动停止服务；直接关闭本窗口也会停止服务。"
        Write-Host ""

        $confirmed = $false
        $wmiOk     = $true
        for ($i = 0; $i -lt 12; $i++) {
            $cnt = Get-ProfileBrowserCount $procName $profileDir
            if ($cnt -gt 0) { $confirmed = $true; break }
            if ($cnt -lt 0) { $wmiOk = $false; break }
            Start-Sleep -Milliseconds 500
        }

        if ($confirmed) {
            while ($true) {
                Start-Sleep -Seconds 1
                $cnt = Get-ProfileBrowserCount $procName $profileDir
                if ($cnt -le 0) { break }
            }
        } elseif (-not $wmiOk) {
            if ($browserProc) { try { $browserProc.WaitForExit() } catch {} }
        } else {
            Write-Host "(未能以独立窗口启动，关闭浏览器后请按回车停止服务)"
            $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
        }
        Remove-Item -Path $profileDir -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Start-Process $Url
        Write-Host "未找到 Chrome/Edge，已用默认浏览器打开。关闭后按回车停止服务。"
        $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
    }
} finally {
    # 只清理自己启动的服务（此刻 $server 必为本脚本启动的 DSH）
    Write-Host "正在停止服务……"
    if (-not $server.HasExited) {
        & taskkill /PID $serverPid /T /F 2>$null | Out-Null
    }
    if ($job -ne [IntPtr]::Zero) { [DshJob]::Close($job) }
    Start-Sleep -Seconds 1
    Write-Host "服务已停止。"
}
