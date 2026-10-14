<#
.SYNOPSIS
    PC-side Galaxy Buds auto switch helper for Galaxy Book Enabler.

.DESCRIPTION
    Samsung's Buds auto switch relies on a trigger inside the System Support Engine that never
    fires on some non-Samsung PCs: the Buds happily switch to the phone, but never come back to
    the PC when it starts playing audio. This helper closes that gap from the PC side:

      1. Polls CoreAudio for application audio sessions on the default output device.
      2. When audio starts and the Buds are not connected to this PC, asks Windows to connect
         them (A2DP stereo + HFP hands-free), exactly like pressing "Connect" in Settings.
      3. Once their stereo endpoint is active, makes it the default output so the sound really
         goes to the Buds (Windows sometimes leaves the speakers as the default device).

    The phone -> Buds direction is handled by the phone itself (Galaxy Wearable: "Auto switch
    Buds" / "Seamless earbud connection"). Keep those enabled.

    Runs as the logged-in user, no elevation needed, and only uses public Windows APIs plus the
    default-device switch the Sound control panel itself uses. Install it as a logon task with
    Install-BudsAutoSwitch.ps1 (next to this file) or via Install-GalaxyBookEnabler.ps1.

.PARAMETER DeviceName
    Wildcard matched against paired Bluetooth device names. Default: '*Buds*'.

.PARAMETER BudsAddress
    One or more classic Bluetooth addresses (hex, e.g. 5CD33D9FB676 or 5C:D3:3D:9F:B6:76).
    Overrides -DeviceName.

.PARAMETER SilenceSeconds
    Seconds of silence required before the next audio start counts as a new "start" (default 4).

.PARAMETER CooldownSeconds
    Minimum seconds between two connect attempts (default 20).

.PARAMETER PollMilliseconds
    How often audio sessions are sampled (default 700).

.PARAMETER NoDefaultSwitch
    Only connect the Buds; never change the default output device.

.PARAMETER LogPath
    Log file. Default: <script folder>\Logs\BudsAutoSwitch.log (rotated at 1 MB).

.PARAMETER Once
    Print a diagnostic snapshot (paired Buds, connection state, endpoint, audio sessions) and exit.
    Use this when reporting issues.

.EXAMPLE
    .\BudsAutoSwitch.ps1 -Once
    Shows what the helper sees without starting the background loop.

.EXAMPLE
    .\BudsAutoSwitch.ps1 -BudsAddress 5C:D3:3D:9F:B6:76
    Watches a specific pair of Buds instead of every paired device named *Buds*.
#>
[CmdletBinding()]
param(
    [string]$DeviceName = '*Buds*',
    [string[]]$BudsAddress,
    [int]$SilenceSeconds = 4,
    [int]$CooldownSeconds = 20,
    [int]$PollMilliseconds = 700,
    [switch]$NoDefaultSwitch,
    [string]$LogPath,
    [switch]$Once
)

$ErrorActionPreference = 'Stop'

# One helper per user session is plenty.
$script:InstanceMutex = New-Object System.Threading.Mutex($false, 'Local\GalaxyBookEnabler.BudsAutoSwitch')
if (-not $Once -and -not $script:InstanceMutex.WaitOne(0)) {
    Write-Host 'BudsAutoSwitch is already running in this session.'
    exit 0
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

// Classic Bluetooth (bthprops.cpl): enumerate paired devices, query connection state and
// enable/disable the A2DP / HFP services, which is what makes Windows (re)connect a headset.
public static class BtSvc {
    [StructLayout(LayoutKind.Sequential)] public struct SYSTEMTIME { public ushort y, m, dow, d, h, mi, s, ms; }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct BLUETOOTH_DEVICE_INFO {
        public uint dwSize; public ulong Address; public uint ulClassofDevice;
        public int fConnected; public int fRemembered; public int fAuthenticated;
        public SYSTEMTIME stLastSeen; public SYSTEMTIME stLastUsed;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)] public string szName;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct BLUETOOTH_DEVICE_SEARCH_PARAMS {
        public uint dwSize; public int fReturnAuthenticated; public int fReturnRemembered; public int fReturnUnknown;
        public int fReturnConnected; public int fIssueInquiry; public byte cTimeoutMultiplier; public IntPtr hRadio;
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern int BluetoothSetServiceState(IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO di, ref Guid svc, uint flags);
    [DllImport("bthprops.cpl", SetLastError = true)]
    public static extern int BluetoothGetDeviceInfo(IntPtr hRadio, ref BLUETOOTH_DEVICE_INFO di);
    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern IntPtr BluetoothFindFirstDevice(ref BLUETOOTH_DEVICE_SEARCH_PARAMS p, ref BLUETOOTH_DEVICE_INFO di);
    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern bool BluetoothFindNextDevice(IntPtr h, ref BLUETOOTH_DEVICE_INFO di);
    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern bool BluetoothFindDeviceClose(IntPtr h);

    public static List<BLUETOOTH_DEVICE_INFO> GetPairedDevices() {
        var list = new List<BLUETOOTH_DEVICE_INFO>();
        var p = new BLUETOOTH_DEVICE_SEARCH_PARAMS();
        p.dwSize = (uint)Marshal.SizeOf(p);
        p.fReturnAuthenticated = 1; p.fReturnRemembered = 1; p.fReturnConnected = 1;
        var di = new BLUETOOTH_DEVICE_INFO(); di.dwSize = (uint)Marshal.SizeOf(di);
        IntPtr h = BluetoothFindFirstDevice(ref p, ref di);
        if (h == IntPtr.Zero) return list;
        do {
            list.Add(di);
            di = new BLUETOOTH_DEVICE_INFO(); di.dwSize = (uint)Marshal.SizeOf(di);
        } while (BluetoothFindNextDevice(h, ref di));
        BluetoothFindDeviceClose(h);
        return list;
    }
}

// Minimal CoreAudio interop: default endpoint id, default-device switch, and "is any app playing?".
[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")] class MMDeviceEnumeratorCom {}
[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDeviceEnumerator {
    int EnumAudioEndpoints(int dataFlow, int stateMask, out IntPtr devices);
    int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}
[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IMMDevice {
    int Activate(ref Guid iid, int clsCtx, IntPtr activationParams, [MarshalAs(UnmanagedType.IUnknown)] out object iface);
    int OpenPropertyStore(int access, out IntPtr store);
    int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
}
// Undocumented but long-stable interface the Windows Sound panel uses to change the default device.
[ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")] class PolicyConfigClient {}
[ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IPolicyConfig {
    int GetMixFormat(string id, IntPtr f); int GetDeviceFormat(string id, int d, IntPtr f); int ResetDeviceFormat(string id);
    int SetDeviceFormat(string id, IntPtr f, IntPtr g); int GetProcessingPeriod(string id, int d, IntPtr a, IntPtr b);
    int SetProcessingPeriod(string id, IntPtr p); int GetShareMode(string id, IntPtr m); int SetShareMode(string id, IntPtr m);
    int GetPropertyValue(string id, IntPtr k, IntPtr v); int SetPropertyValue(string id, IntPtr k, IntPtr v);
    int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string id, int role);
    int SetEndpointVisibility(string id, int v);
}
public static class DefaultAudio {
    public static string GetDefaultId() {
        var en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
        IMMDevice dev; if (en.GetDefaultAudioEndpoint(0, 1, out dev) != 0 || dev == null) return null;
        string id; dev.GetId(out id);
        Marshal.ReleaseComObject(dev); Marshal.ReleaseComObject(en);
        return id;
    }
    public static int SetDefault(string id) {
        var pc = (IPolicyConfig)new PolicyConfigClient();
        int r = 0;
        for (int role = 0; role <= 2; role++) { int h = pc.SetDefaultEndpoint(id, role); if (h != 0) r = h; }
        Marshal.ReleaseComObject(pc);
        return r;
    }
}
[ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionManager2 {
    int GetAudioSessionControl(ref Guid g, uint f, out IntPtr c);
    int GetSimpleAudioVolume(ref Guid g, uint f, out IntPtr v);
    int GetSessionEnumerator(out IAudioSessionEnumerator e);
    int RegisterSessionNotification(IntPtr n);
    int UnregisterSessionNotification(IntPtr n);
    int RegisterDuckNotification(string s, IntPtr n);
    int UnregisterDuckNotification(IntPtr n);
}
[ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionEnumerator {
    int GetCount(out int count);
    int GetSession(int index, out IAudioSessionControl session);
}
[ComImport, Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
interface IAudioSessionControl {
    int GetState(out int state);
    int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string s);
    int SetDisplayName(string s, ref Guid g);
    int GetIconPath(out IntPtr s); int SetIconPath(string s, ref Guid g);
    int GetGroupingParam(out Guid g); int SetGroupingParam(ref Guid g, ref Guid c);
    int RegisterAudioSessionNotification(IntPtr n); int UnregisterAudioSessionNotification(IntPtr n);
}
public static class AudioSessions {
    static readonly Guid IID_Mgr = new Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F");
    // Number of application audio sessions in the Active (playing) state on the default output,
    // or -1 on error. Session state is independent of mute/volume, so a muted PC still counts.
    public static int ActiveCount() {
        try {
            var en = (IMMDeviceEnumerator)new MMDeviceEnumeratorCom();
            IMMDevice dev; if (en.GetDefaultAudioEndpoint(0, 1, out dev) != 0 || dev == null) return -1;
            object o; Guid iid = IID_Mgr;
            if (dev.Activate(ref iid, 23, IntPtr.Zero, out o) != 0) return -1;
            var mgr = (IAudioSessionManager2)o;
            IAudioSessionEnumerator se; if (mgr.GetSessionEnumerator(out se) != 0) return -1;
            int n; se.GetCount(out n); int active = 0;
            for (int i = 0; i < n; i++) {
                IAudioSessionControl s; if (se.GetSession(i, out s) != 0) continue;
                int st; s.GetState(out st);
                string name = null; try { s.GetDisplayName(out name); } catch {}
                bool systemSounds = name != null && name.StartsWith("@%SystemRoot%"); // Windows UI sounds session
                if (st == 1 && !systemSounds) active++;
                Marshal.ReleaseComObject(s);
            }
            Marshal.ReleaseComObject(se); Marshal.ReleaseComObject(o); Marshal.ReleaseComObject(dev); Marshal.ReleaseComObject(en);
            return active;
        } catch { return -1; }
    }
}
'@

$A2DP = [Guid]'0000110b-0000-1000-8000-00805f9b34fb'
$HFP  = [Guid]'0000111e-0000-1000-8000-00805f9b34fb'

$script:LogFile = if ($LogPath) { $LogPath } else { Join-Path $PSScriptRoot 'Logs\BudsAutoSwitch.log' }

function Write-HelperLog {
    param([string]$Message)

    try {
        $dir = Split-Path -Path $script:LogFile -Parent
        if (-not (Test-Path -Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ((Test-Path -Path $script:LogFile) -and (Get-Item -Path $script:LogFile).Length -gt 1MB) {
            Move-Item -Path $script:LogFile -Destination ($script:LogFile -replace '\.log$', '.old.log') -Force
        }
        Add-Content -Path $script:LogFile -Value "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message" -Encoding UTF8
    }
    catch {
        Write-Verbose "Log write skipped (logging must never take the helper down): $($_.Exception.Message)"
    }

    if ($Once) { Write-Host $Message }
}

function ConvertTo-BtAddress {
    param([string]$Text)
    return [uint64]::Parse(($Text -replace '[^0-9A-Fa-f]', ''), [System.Globalization.NumberStyles]::HexNumber)
}

function Format-BtAddress {
    param([uint64]$Address)
    return (('{0:X12}' -f $Address) -replace '(..)(?!$)', '$1:')
}

$explicitAddresses = @($BudsAddress | Where-Object { $_ } | ForEach-Object { ConvertTo-BtAddress $_ })

# Paired Bluetooth devices this helper manages. Evaluated on demand so newly paired Buds just work.
function Get-BudsCandidates {
    $all = [BtSvc]::GetPairedDevices()
    if ($explicitAddresses.Count -gt 0) {
        return @($all | Where-Object { $explicitAddresses -contains $_.Address })
    }
    return @($all | Where-Object { $_.szName -like $DeviceName })
}

function Test-AnyConnected {
    param([object[]]$Candidates)
    foreach ($c in $Candidates) { if ($c.fConnected -ne 0) { return $true } }
    return $false
}

# Ask Windows to bring up the audio profiles; toggling A2DP makes it (re)establish the link.
function Connect-Buds {
    param([object[]]$Candidates)

    $requested = $false
    foreach ($c in $Candidates) {
        if ($c.fConnected -ne 0) { return $true }
        $di = $c
        $svc = $A2DP
        [void][BtSvc]::BluetoothSetServiceState([IntPtr]::Zero, [ref]$di, [ref]$svc, 0)
        $rc = [BtSvc]::BluetoothSetServiceState([IntPtr]::Zero, [ref]$di, [ref]$svc, 1)
        $svc = $HFP
        [void][BtSvc]::BluetoothSetServiceState([IntPtr]::Zero, [ref]$di, [ref]$svc, 1)
        Write-HelperLog "connect requested: $($c.szName) [$(Format-BtAddress $c.Address)] (rc=$rc)"
        if ($rc -eq 0) { $requested = $true }
    }
    return $requested
}

# Endpoint id of the Buds' stereo (A2DP) output, if Windows currently has it active.
function Get-BudsEndpointId {
    param([string[]]$Names)

    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
    foreach ($key in Get-ChildItem -Path $root -ErrorAction SilentlyContinue) {
        $state = (Get-ItemProperty -Path $key.PSPath -ErrorAction SilentlyContinue).DeviceState
        if ($state -ne 1) { continue }                                   # 1 = DEVICE_STATE_ACTIVE
        $props = Get-ItemProperty -Path (Join-Path $key.PSPath 'Properties') -ErrorAction SilentlyContinue
        $desc  = $props.'{a45c254e-df1c-4efd-8020-67d146a850e0},2'      # "Headphones" (A2DP) vs "Headset" (HFP)
        $iface = $props.'{b3f8fa53-0004-438e-9003-51a46e139bfc},6'      # Bluetooth device name
        if ($desc -ne 'Headphones' -or -not $iface) { continue }
        foreach ($name in $Names) {
            if ($iface -like ('*' + [WildcardPattern]::Escape($name) + '*')) {
                return "{0.0.0.00000000}.$($key.PSChildName)"
            }
        }
    }
    return $null
}

# Make the Buds the default output (all roles) if their endpoint is up and not already default.
function Set-BudsDefault {
    param([string[]]$Names)

    if ($NoDefaultSwitch) { return $true }
    $id = Get-BudsEndpointId -Names $Names
    if (-not $id) { return $false }
    if ([DefaultAudio]::GetDefaultId() -eq $id) { return $true }
    $rc = [DefaultAudio]::SetDefault($id)
    Write-HelperLog "default output -> Buds (rc=$rc)"
    return ($rc -eq 0)
}

if ($Once) {
    $candidates = Get-BudsCandidates
    Write-HelperLog "paired candidates ($(if ($explicitAddresses.Count) { 'explicit addresses' } else { "pattern $DeviceName" })): $($candidates.Count)"
    foreach ($c in $candidates) {
        Write-HelperLog ("  {0} [{1}] connected={2}" -f $c.szName, (Format-BtAddress $c.Address), ($c.fConnected -ne 0))
    }
    $names = @($candidates | ForEach-Object { $_.szName } | Sort-Object -Unique)
    Write-HelperLog "buds stereo endpoint: $(Get-BudsEndpointId -Names $names)"
    Write-HelperLog "default output endpoint: $([DefaultAudio]::GetDefaultId())"
    Write-HelperLog "active app audio sessions: $([AudioSessions]::ActiveCount())"
    exit 0
}

Write-HelperLog "started (match=$(if ($explicitAddresses.Count) { ($explicitAddresses | ForEach-Object { Format-BtAddress $_ }) -join ',' } else { $DeviceName }), silence=${SilenceSeconds}s, cooldown=${CooldownSeconds}s, defaultSwitch=$(-not $NoDefaultSwitch))"

$ErrorActionPreference = 'Continue'
$silentSince   = Get-Date
$lastAttempt   = [DateTime]::MinValue
$lastNoBudsLog = [DateTime]::MinValue
$wasPlaying    = $false

while ($true) {
    Start-Sleep -Milliseconds $PollMilliseconds
    try {
        $active = [AudioSessions]::ActiveCount()
        if ($active -lt 0) { continue }

        if ($active -eq 0) {
            if ($wasPlaying) { $silentSince = Get-Date }
            $wasPlaying = $false
            continue
        }

        $started = (-not $wasPlaying) -and (((Get-Date) - $silentSince).TotalSeconds -ge $SilenceSeconds)
        $wasPlaying = $true
        if (-not $started) { continue }

        $candidates = Get-BudsCandidates
        if ($candidates.Count -eq 0) {
            if (((Get-Date) - $lastNoBudsLog).TotalMinutes -ge 10) {
                Write-HelperLog "audio started but no paired Galaxy Buds match '$DeviceName'"
                $lastNoBudsLog = Get-Date
            }
            continue
        }
        $names = @($candidates | ForEach-Object { $_.szName } | Sort-Object -Unique)

        if (Test-AnyConnected -Candidates $candidates) {
            # Already on this PC: just make sure the sound is routed to them.
            [void](Set-BudsDefault -Names $names)
            continue
        }

        if (((Get-Date) - $lastAttempt).TotalSeconds -lt $CooldownSeconds) { continue }
        $lastAttempt = Get-Date
        Write-HelperLog "audio started ($active session(s)) and Buds not connected -> switching to this PC"

        if (Connect-Buds -Candidates $candidates) {
            # Give Windows a few seconds to bring the endpoint up, then route audio to it.
            for ($i = 0; $i -lt 20; $i++) {
                Start-Sleep -Milliseconds 500
                if (Set-BudsDefault -Names $names) { break }
            }
        }
    }
    catch {
        Write-HelperLog "loop error: $($_.Exception.Message)"
        Start-Sleep -Seconds 5
    }
}
