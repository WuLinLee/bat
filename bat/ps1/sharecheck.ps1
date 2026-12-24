# ============================================================
# 网络共享检查 v8.1
# Windows PowerShell 5.1
# 保存：UTF-8 with BOM
# ============================================================

param(
    [switch]$NoPause
)

# 不用全局 SilentlyContinue：空结果也可能是查询失败。
# 各探测点显式使用 try/catch，并把失败显示为“未知”。
$ErrorActionPreference = 'Continue'
$script:ProbeMessages = @()
$script:SyncthingApiKey = $null

function Show-Title([string]$t) {
    Write-Host ''
    Write-Host '========================================' -ForegroundColor DarkCyan
    Write-Host ("             {0}" -f $t) -ForegroundColor Cyan
    Write-Host '========================================' -ForegroundColor DarkCyan
}
function Show-Section([string]$t) {
    Write-Host ''
    Write-Host ("【{0}】" -f $t) -ForegroundColor Yellow
}
function Show-OK([string]$t) { Write-Host ("[+] {0}" -f $t) -ForegroundColor Green }
function Show-Info([string]$t) { Write-Host ("[i] {0}" -f $t) -ForegroundColor Cyan }
function Show-Warn([string]$t) { Write-Host ("[!] {0}" -f $t) -ForegroundColor Yellow }
function Show-Bad([string]$t) { Write-Host ("[-] {0}" -f $t) -ForegroundColor Red }
function Show-Unknown([string]$t) { Write-Host ("[?] {0}" -f $t) -ForegroundColor DarkYellow }

function Get-ErrorText($ErrorRecord) {
    $text = ''
    if ($ErrorRecord -and $ErrorRecord.Exception) { $text = [string]$ErrorRecord.Exception.Message }
    if (-not $text) { $text = [string]$ErrorRecord }
    if ($script:SyncthingApiKey) {
        $text = $text.Replace([string]$script:SyncthingApiKey, '***')
    }
    return (($text -split "`r?`n")[0])
}

function Add-ProbeMessage([string]$Text) {
    if ($script:ProbeMessages -notcontains $Text) { $script:ProbeMessages += $Text }
}

function Test-IsLoopback([string]$a) {
    return ($a -match '^127\.\d{1,3}\.\d{1,3}\.\d{1,3}$' -or $a -eq '::1')
}
function Test-IsWildcardAddress([string]$a) {
    return ($a -eq '0.0.0.0' -or $a -eq '::')
}
function Test-IsLanAddress([string]$a) {
    return (
        (Test-IsWildcardAddress $a) -or
        $a -match '^10\.' -or
        $a -match '^192\.168\.' -or
        $a -match '^172\.(1[6-9]|2[0-9]|3[0-1])\.' -or
        $a -match '^(?i)(fc|fd|fe80:)'
    )
}
function Test-IsPrivateIPv4([string]$a) {
    return ($a -match '^10\.' -or $a -match '^192\.168\.' -or $a -match '^172\.(1[6-9]|2[0-9]|3[0-1])\.')
}
function Get-BindScope([string]$a) {
    if (Test-IsLoopback $a) { return '仅本机' }
    if (Test-IsWildcardAddress $a) { return '所有接口' }
    return '指定接口'
}
function Test-TcpSelfConnection([string]$HostName,[int]$Port,[int]$TimeoutMs=700) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $a = $c.BeginConnect($HostName,$Port,$null,$null)
        if ($a.AsyncWaitHandle.WaitOne($TimeoutMs) -and $c.Connected) { return $true }
        return $false
    } catch { return $false }
    finally { try { $c.Close() } catch {} }
}

function Convert-FileSystemRightsToText($Rights) {
    try {
        $signed = [int][long]$Rights
        $value = [BitConverter]::ToUInt32([BitConverter]::GetBytes($signed), 0)
    }
    catch {
        return [string]$Rights
    }

    $map = @(
        @{B=[uint32]0x80000000L; T='GenericRead'},
        @{B=[uint32]0x40000000; T='GenericWrite'},
        @{B=[uint32]0x20000000; T='GenericExecute'},
        @{B=[uint32]0x10000000; T='GenericAll'},
        @{B=[uint32]0x02000000; T='MaximumAllowed'},
        @{B=[uint32]0x01000000; T='AccessSystemSecurity'},
        @{B=[uint32]0x00100000; T='Synchronize'},
        @{B=[uint32]0x00080000; T='TakeOwnership'},
        @{B=[uint32]0x00040000; T='ChangePermissions'},
        @{B=[uint32]0x00020000; T='ReadPermissions'},
        @{B=[uint32]0x00010000; T='Delete'},
        @{B=[uint32]0x00000100; T='WriteAttributes'},
        @{B=[uint32]0x00000080; T='ReadAttributes'},
        @{B=[uint32]0x00000040; T='DeleteSubdirectoriesAndFiles'},
        @{B=[uint32]0x00000020; T='ExecuteFile/Traverse'},
        @{B=[uint32]0x00000010; T='WriteExtendedAttributes'},
        @{B=[uint32]0x00000008; T='ReadExtendedAttributes'},
        @{B=[uint32]0x00000004; T='AppendData/CreateDirectories'},
        @{B=[uint32]0x00000002; T='WriteData/CreateFiles'},
        @{B=[uint32]0x00000001; T='ReadData/ListDirectory'}
    )

    $names = @()
    foreach ($item in $map) {
        if (($value -band $item.B) -ne 0) { $names += $item.T }
    }
    if ($names.Count) { return ($names -join ', ') }
    return 'None'
}

function Get-SharePermissionView([string]$Name) {
    $view = [ordered]@{Status='Unknown'; Message=''; Rows=@(); Ceiling='未知'; HasDeny=$false}
    try {
        $rows = @(Get-SmbShareAccess -Name $Name -ErrorAction Stop)
        $view.Rows = $rows
        $view.Status = 'OK'
        $view.HasDeny = (@($rows | Where-Object { $_.AccessControlType -eq 'Deny' }).Count -gt 0)
        $allow = @($rows | Where-Object { $_.AccessControlType -eq 'Allow' })
        if ($view.HasDeny) {
            $view.Ceiling = '存在拒绝项；未计算具体身份的最终权限'
        }
        elseif (@($allow | Where-Object { [string]$_.AccessRight -match '^(Change|Full)$' }).Count -gt 0) {
            $view.Ceiling = '共享层允许修改；NTFS 与登录身份仍会继续限制'
        }
        elseif (@($allow | Where-Object { [string]$_.AccessRight -eq 'Read' }).Count -gt 0) {
            $view.Ceiling = '共享层只读上限；NTFS 的写入权限不能越过共享层'
        }
        elseif ($allow.Count -eq 0) {
            $view.Ceiling = '没有找到共享层 Allow 项'
        }
    }
    catch {
        $view.Message = Get-ErrorText $_
    }
    return [pscustomobject]$view
}

function Test-FirewallProfileMatch($RuleProfile, [string]$ActiveProfile) {
    if (-not $ActiveProfile) { return $false }
    $text = [string]$RuleProfile
    if ($text -match '(?i)(^|[\s,])Any([\s,]|$)') { return $true }
    return ($text -match ('(?i)(^|[\s,])' + [regex]::Escape($ActiveProfile) + '([\s,]|$)'))
}

function Test-FirewallValueUnrestricted($Value) {
    $values = @($Value | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($values.Count -eq 0) { return $true }
    foreach ($v in $values) {
        if ($v -notmatch '(?i)^(Any|\*)$') { return $false }
    }
    return $true
}

function Get-FirewallRuleScope($AddressFilter, $SecurityFilter) {
    $reasons = @()

    $remote = @($AddressFilter.RemoteAddress | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($remote.Count -eq 0) { $remote = @('Any') }
    $remoteGeneral = $false
    foreach ($v in $remote) {
        if ($v -match '(?i)^(Any|\*|LocalSubnet)$') { $remoteGeneral = $true; break }
    }
    if (-not $remoteGeneral) { $reasons += ('RemoteAddress=' + ($remote -join ' / ')) }

    $local = @($AddressFilter.LocalAddress | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($local.Count -eq 0) { $local = @('Any') }
    $localGeneral = $false
    foreach ($v in $local) {
        if ($v -match '(?i)^(Any|\*|LocalSubnet)$') { $localGeneral = $true; break }
    }
    if (-not $localGeneral) { $reasons += ('LocalAddress=' + ($local -join ' / ')) }

    if (-not (Test-FirewallValueUnrestricted $SecurityFilter.LocalUser)) {
        $reasons += ('LocalUser=' + ((@($SecurityFilter.LocalUser | ForEach-Object { [string]$_ }) -join ' / ')))
    }
    if (-not (Test-FirewallValueUnrestricted $SecurityFilter.RemoteUser)) {
        $reasons += ('RemoteUser=' + ((@($SecurityFilter.RemoteUser | ForEach-Object { [string]$_ }) -join ' / ')))
    }
    if (-not (Test-FirewallValueUnrestricted $SecurityFilter.RemoteMachine)) {
        $reasons += ('RemoteMachine=' + ((@($SecurityFilter.RemoteMachine | ForEach-Object { [string]$_ }) -join ' / ')))
    }

    return [pscustomobject]@{
        IsScoped=($reasons.Count -gt 0)
        Restrictions=($reasons -join '; ')
    }
}

function Get-FirewallPortEvidence([string]$ActiveProfile, [int[]]$Ports) {
    $result = [ordered]@{
        Status='Unknown'; Message=''; ProfileEnabled=$null
        Allow=@(); Block=@(); ScopedAllow=@(); ScopedBlock=@(); Partial=$false
    }

    if (-not $ActiveProfile) {
        $result.Message = '没有取得当前网络配置文件'
        return [pscustomobject]$result
    }

    try {
        $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop)
        $active = $profiles | Where-Object { [string]$_.Name -eq $ActiveProfile } | Select-Object -First 1
        if (-not $active) {
            $result.Message = "ActiveStore 中没有找到 $ActiveProfile 防火墙配置"
            return [pscustomobject]$result
        }
        $result.ProfileEnabled = [bool]$active.Enabled
        if (-not $active.Enabled) {
            $result.Status = 'Disabled'
            $result.Message = "$ActiveProfile 防火墙配置未启用"
            return [pscustomobject]$result
        }
    }
    catch {
        $result.Message = '无法读取防火墙配置：' + (Get-ErrorText $_)
        return [pscustomobject]$result
    }

    try {
        $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Enabled True -ErrorAction Stop)
    }
    catch {
        $result.Message = '无法读取入站规则：' + (Get-ErrorText $_)
        return [pscustomobject]$result
    }

    foreach ($rule in $rules) {
        $action = [string]$rule.Action
        if ($action -notin @('Allow','Block')) { continue }
        if (-not (Test-FirewallProfileMatch $rule.Profile $ActiveProfile)) { continue }

        try {
            $pf = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
        }
        catch {
            $result.Partial = $true
            continue
        }

        $protocol = [string]$pf.Protocol
        if ($protocol -notmatch '(?i)^(TCP|6|Any)$') { continue }
        $localPorts = @($pf.LocalPort | ForEach-Object { [string]$_ })
        $matchedPorts = @()
        $portAny = $false
        foreach ($wanted in $Ports) {
            foreach ($lp in $localPorts) {
                if ($lp -match '(?i)^(Any|\*)$') { $portAny = $true; continue }
                if ($lp -eq [string]$wanted -or $lp -eq ("$wanted-$wanted")) {
                    if ($matchedPorts -notcontains $wanted) { $matchedPorts += $wanted }
                }
                elseif ($lp -match '^(\d+)-(\d+)$') {
                    if ([int]$wanted -ge [int]$matches[1] -and [int]$wanted -le [int]$matches[2]) {
                        if ($matchedPorts -notcontains $wanted) { $matchedPorts += $wanted }
                    }
                }
            }
        }
        if ($matchedPorts.Count -eq 0 -and -not $portAny) { continue }

        $program = 'Any'
        $service = 'Any'
        $af = $null
        $sf = $null
        try {
            $af = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
            if ($af.Program) { $program = [string]$af.Program }
        } catch { $result.Partial = $true }
        try {
            $sf = Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
            if ($sf.Service) { $service = [string]$sf.Service }
        } catch { $result.Partial = $true }

        # 打包应用规则可能把 LocalPort 和 Program 都写成 Any，
        # 但 Package / PackageFamilyName / PolicyAppId 表明它们只服务某个应用。
        $packageMarkers = @(@($af.Package, $rule.PackageFamilyName, $rule.PolicyAppId) | Where-Object { [string]$_ })
        if ($packageMarkers.Count -gt 0) { continue }

        # LocalPort=Any 的规则非常多，绝大多数只针对某个应用。
        # 只有 LanmanServer，或不限程序/对内核 SMB 生效的规则才与文件共享有关。
        $serviceRelevant = ($service -match '(?i)^(Any|LanmanServer)$')
        if (-not $serviceRelevant) { continue }
        $programAny = ($program -match '(?i)^(Any|\*)$')
        $programSystem = ($program -match '(?i)(^|\\)(System|ntoskrnl\.exe)$')
        if ($service -notmatch '(?i)^LanmanServer$' -and -not ($programAny -or $programSystem)) { continue }
        if ($portAny -and $service -notmatch '(?i)^LanmanServer$' -and -not ($programAny -or $programSystem)) { continue }
        if ($matchedPorts.Count -eq 0) { $matchedPorts = @($Ports) }

        try {
            $addressFilter = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
            $securityFilter = Get-NetFirewallSecurityFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
        }
        catch {
            $result.Partial = $true
            continue
        }
        $scope = Get-FirewallRuleScope $addressFilter $securityFilter

        $item = [pscustomobject]@{
            Name=[string]$rule.DisplayName
            Profile=[string]$rule.Profile
            Action=$action
            Ports=($matchedPorts -join ', ')
            Protocol=$protocol
            Program=$program
            Service=$service
            Restrictions=$scope.Restrictions
        }
        if ($scope.IsScoped) {
            if ($action -eq 'Allow') { $result.ScopedAllow += $item }
            else { $result.ScopedBlock += $item }
        }
        elseif ($action -eq 'Allow') { $result.Allow += $item }
        else { $result.Block += $item }
    }

    $result.Allow = @($result.Allow | Sort-Object Name -Unique)
    $result.Block = @($result.Block | Sort-Object Name -Unique)
    $result.ScopedAllow = @($result.ScopedAllow | Sort-Object Name -Unique)
    $result.ScopedBlock = @($result.ScopedBlock | Sort-Object Name -Unique)
    $scopedCount = $result.ScopedAllow.Count + $result.ScopedBlock.Count
    if ($result.Partial) {
        $result.Status = 'Unknown'
        $result.Message = '部分规则的端口、程序、服务、地址或用户过滤器无法读取，结论不完整'
    }
    elseif ($result.Block.Count -gt 0) {
        if ($result.Allow.Count -gt 0) {
            $result.Status = 'Conflict'
            $result.Message = '同时找到一般适用的入站允许和阻止规则，需结合实际命中顺序'
        }
        else {
            $result.Status = 'Blocked'
            $result.Message = '找到一般适用的入站阻止规则，没有找到可抵消它的一般允许规则'
        }
    }
    elseif ($result.Allow.Count -gt 0) {
        $result.Status = 'Allowed'
        $result.Message = '找到精确匹配端口、协议和当前配置文件的一般入站允许规则'
        if ($scopedCount -gt 0) { $result.Message += "；另有 $scopedCount 条限定范围的规则未计入全局结论" }
    }
    elseif ($result.ScopedAllow.Count -gt 0) {
        $result.Status = 'NoGeneralAllow'
        $result.Message = '只找到限定来源、用户或本机地址的允许规则；不能据此判断当前局域网普遍可访问'
    }
    else {
        $result.Status = 'NoAllow'
        $result.Message = '没有找到精确匹配的已启用入站允许规则'
    }
    return [pscustomobject]$result
}

# ------------------------------------------------------------
# 全部进程：必须在 aria2/qB 配置解析之前建立
# ------------------------------------------------------------
$allProcessesOk = $true
try {
    $allProcesses = @(Get-CimInstance Win32_Process -ErrorAction Stop)
}
catch {
    $allProcessesOk = $false
    $allProcesses = @()
    Add-ProbeMessage ('进程查询失败：' + (Get-ErrorText $_))
}

# ------------------------------------------------------------
# 程序分类规则
# ------------------------------------------------------------
$rules = @(
    @{C='网络加速';N='小黑盒加速器';P='游戏 / 网络加速';S='高';NR='';PR='heyboxaccelerator|heyboxacc';TR='小黑盒'},
    @{C='网络加速';N='Watt Toolkit / Steam++';P='Steam 工具 / 游戏网络加速';S='高';NR='';PR='steam\+\+|watt.?toolkit';TR='steam\+\+|watt.?toolkit|steamtools'},
    @{C='网络加速';N='UU 加速器';P='游戏网络加速';S='高';NR='';PR='uuaccelerator|uu.?accelerator';TR='uuaccelerator|uu.?accelerator|uu加速|网易uu'},
    @{C='网络加速';N='雷神加速器';P='游戏网络加速';S='高';NR='';PR='leigod';TR='leigod|雷神加速'},
    @{C='网络加速';N='奇游加速器';P='游戏网络加速';S='高';NR='';PR='qiyou';TR='qiyou|奇游'},
    @{C='网络加速';N='迅游加速器';P='游戏网络加速';S='高';NR='';PR='xunyou';TR='xunyou|迅游'},
    @{C='网络加速';N='其他游戏加速器';P='游戏 / 网络加速';S='中';NR='';PR='exitlag|lagofast|gearup|wtfast|noping|mudfish|biubiu|baomiao';TR='exitlag|lagofast|gearup|wtfast|noping|mudfish|biubiu|暴喵|海豚加速|腾讯网游加速器'},
    @{C='网络加速';N='其他网络加速程序';P='可能是游戏 / 网络加速';S='低';NR='';PR='';TR='accelerator|game.?booster|game.?accelerator|network.?booster|加速器'},

    @{C='代理工具';N='NekoBox / NekoRay';P='网络代理';S='高';NR='nekobox';PR='nekobox|nekoray';TR=''},
    @{C='代理工具';N='代理内核 / Clash 系';P='网络代理';S='高';NR='mihomo|clash|sing-box|singbox|xray|v2ray|v2rayn';PR='';TR=''},
    @{C='代理工具';N='Shadowsocks';P='网络代理';S='高';NR='shadowsocks|sslocal|ssserver';PR='shadowsocks';TR=''},
    @{C='代理工具';N='其他代理内核';P='网络代理';S='高';NR='tun2socks|hysteria|naiveproxy|brook|gost|sagernet';PR='';TR=''},

    @{C='VPN / 隧道';N='VPN / 隧道工具';P='虚拟网络 / 隧道';S='高';NR='wireguard|tailscale|zerotier|openvpn|cloudflared';PR='';TR=''},

    @{C='文件同步';N='Syncthing';P='文件夹同步';S='高';NR='^syncthing\.exe$';PR='';TR=''},
    @{C='文件同步';N='Syncthing';P='文件夹同步';S='高';NR='^synctrayzor\.exe$';PR='';TR=''},
    @{C='文件同步';N='其他文件同步';P='文件同步';S='高';NR='resilio|seafile|freefilesync|goodsync';PR='';TR=''},

    @{C='手机互传';N='LocalSend';P='局域网文件传输';S='高';NR='^localsend_app\.exe$';PR='localsend';TR=''},
    @{C='手机互传';N='其他局域网互传';P='局域网文件传输';S='中';NR='pairdrop|snapdrop|landrop|kdeconnect';PR='';TR=''},

    @{C='下载服务';N='aria2';P='下载 / RPC / BT';S='高';NR='^aria2.*\.exe$';PR='';TR=''},
    @{C='下载服务';N='Rayburst';P='下载 / aria2 管理工具';S='高';NR='^rayburst\.exe$';PR='';TR=''},
    @{C='下载服务';N='qBittorrent';P='BT 下载';S='高';NR='^qbittorrent\.exe$';PR='';TR=''},
    @{C='下载服务';N='其他下载程序';P='下载 / BT';S='中';NR='transmission|deluge|motrix|freedownloadmanager|idm';PR='';TR=''},

    @{C='文件服务器';N='第三方文件服务器';P='HTTP / FTP / SFTP / WebDAV';S='高';NR='copyparty|filebrowser|miniserve|sftpgo|hfs|filezilla';PR='';TR=''},
    @{C='文件服务器';N='rclone';P='网络文件服务';S='高';NR='^rclone\.exe$';PR='';TR='serve\s+(http|webdav|ftp|sftp|dlna)'},

    @{C='媒体服务器';N='第三方媒体服务器';P='视频 / 音乐 / DLNA';S='高';NR='jellyfin|emby|plex|navidrome|audiobookshelf|universalmediaserver|serviio|gerbera|minidlna';PR='';TR=''},

    @{C='网页 / API';N='Web / HTTP 服务';P='网页 / API';S='高';NR='^nginx\.exe$|^caddy\.exe$|^httpd\.exe$|^apache\.exe$';PR='';TR=''},
    @{C='网页 / API';N='Python HTTP 服务';P='网页 / 文件 HTTP 服务';S='高';NR='^python\.exe$|^pythonw\.exe$';PR='';TR='http\.server'},
    @{C='网页 / API';N='PHP Web 服务';P='网页 / API';S='高';NR='^php\.exe$|^php-cgi\.exe$';PR='';TR='\s-S\s'},

    @{C='远程控制';N='远程控制软件';P='远程桌面 / 远程控制';S='高';NR='rustdesk|anydesk|teamviewer|todesk|sunlogin|parsec';PR='';TR='向日葵'},
    @{C='远程控制';N='Sunshine / Moonlight';P='远程串流';S='高';NR='^sunshine\.exe$';PR='';TR=''},

    @{C='云同步';N='OneDrive';P='云端同步';S='高';NR='^onedrive\.exe$|^onedrive\.sync\.service\.exe$|^filesynchelper\.exe$|^filecoauth\.exe$';PR='\\microsoft onedrive\\';TR=''},
    @{C='云同步';N='其他云同步';P='云端同步';S='高';NR='dropbox|nextcloud|googledrive';PR='';TR=''}
)

function Get-AppRule([string]$Name,[string]$Path,[string]$CommandLine) {
    $nl = ([string]$Name).ToLowerInvariant()
    $pl = ([string]$Path).ToLowerInvariant()
    $all = (($Name + ' ' + $Path + ' ' + $CommandLine)).ToLowerInvariant()

    $system = @('system','system.exe','svchost.exe','lsass.exe','services.exe','wininit.exe','winlogon.exe','csrss.exe','smss.exe','spoolsv.exe','dwm.exe','fontdrvhost.exe','conhost.exe','runtimebroker.exe','sihost.exe','searchhost.exe','searchindexer.exe','dllhost.exe','taskhostw.exe','ctfmon.exe')
    if ($system -contains $nl) { return $null }

    foreach ($r in $rules) {
        $nm = $false; $pm = $false; $tm = $false
        if ($r.NR -and $nl -match $r.NR) { $nm = $true }
        if ($r.PR -and $pl -match $r.PR) { $pm = $true }
        if ($r.TR -and $all -match $r.TR) { $tm = $true }

        if ($r.NR -or $r.PR) {
            if (-not ($nm -or $pm)) { continue }
            if ($r.TR -and -not $tm) { continue }
            return [pscustomobject]@{Category=$r.C;Name=$r.N;Purpose=$r.P;Score=$r.S}
        }
        elseif ($r.TR -and $tm) {
            return [pscustomobject]@{Category=$r.C;Name=$r.N;Purpose=$r.P;Score=$r.S}
        }
    }
    return $null
}

# ------------------------------------------------------------
# TCP / UDP
# ------------------------------------------------------------
$tcpProbeOk = $true
try {
    $tcpListeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop)
}
catch {
    $tcpProbeOk = $false
    $tcpListeners = @()
    Add-ProbeMessage ('TCP 监听查询失败：' + (Get-ErrorText $_))
}
$udpProbeOk = $true
try {
    $allUdp = @(Get-NetUDPEndpoint -ErrorAction Stop)
}
catch {
    $udpProbeOk = $false
    $allUdp = @()
    Add-ProbeMessage ('UDP 监听查询失败：' + (Get-ErrorText $_))
}

$tcpByPid = @{}
foreach ($x in $tcpListeners) {
    $p = [int]$x.OwningProcess
    if (-not $tcpByPid.ContainsKey($p)) { $tcpByPid[$p] = New-Object System.Collections.ArrayList }
    [void]$tcpByPid[$p].Add($x)
}
$udpByPid = @{}
foreach ($x in $allUdp) {
    $p = [int]$x.OwningProcess
    if (-not $udpByPid.ContainsKey($p)) { $udpByPid[$p] = New-Object System.Collections.ArrayList }
    [void]$udpByPid[$p].Add($x)
}

# ------------------------------------------------------------
# qBittorrent 配置：同时支持旧/新键名 + 命令行
# ------------------------------------------------------------
function Get-QBitInfo {
    $r = [ordered]@{
        Path = $null
        WebUIPort = $null
        WebUIAddress = $null
        WebUIEnabled = $null
        Https = $null
        TorrentPort = $null
    }

    $paths = @(
        "$env:APPDATA\qBittorrent\qBittorrent.ini",
        "$env:LOCALAPPDATA\qBittorrent\qBittorrent.ini"
    )

    foreach ($path in $paths) {
        if (-not (Test-Path -LiteralPath $path)) { continue }

        $r.Path = $path
        $lines = @(Get-Content -LiteralPath $path)

        foreach ($line in $lines) {
            $s = ([string]$line).Trim()
            if (-not $s -or $s.StartsWith(';')) { continue }

            # 新版 qBittorrent / WebUI API 配置键
            if ($s -match '(?i)^web_ui_port\s*=\s*(\d+)\s*$') {
                $r.WebUIPort = [int]$matches[1]
                $r.WebUIEnabled = $true
                continue
            }
            if ($s -match '(?i)^web_ui_address\s*=\s*(.*?)\s*$') {
                $r.WebUIAddress = $matches[1].Trim()
                continue
            }
            if ($s -match '(?i)^use_https\s*=\s*(true|false)\s*$') {
                $r.Https = $matches[1]
                continue
            }

            # 老版 / 部分 Windows 配置格式
            if ($s -match '(?i)^webui[\\/]port\s*=\s*(\d+)\s*$') {
                $r.WebUIPort = [int]$matches[1]
                $r.WebUIEnabled = $true
                continue
            }
            if ($s -match '(?i)^webui[\\/]address\s*=\s*(.*?)\s*$') {
                $r.WebUIAddress = $matches[1].Trim()
                continue
            }
            if ($s -match '(?i)^webui[\\/]use_https\s*=\s*(true|false)\s*$') {
                $r.Https = $matches[1]
                continue
            }

            # BT 监听端口
            if ($s -match '(?i)^(?:connection[\\/]port|session[\\/]port|listen_port|torrenting_port)\s*=\s*(\d+)\s*$') {
                $r.TorrentPort = [int]$matches[1]
                continue
            }
            if ($s -match '(?i)^connection[\\/]port_range_min\s*=\s*(\d+)\s*$') {
                $r.TorrentPort = [int]$matches[1]
                continue
            }
            if ($s -match '(?i)^connection[\\/]portrangemin\s*=\s*(\d+)\s*$') {
                $r.TorrentPort = [int]$matches[1]
                continue
            }
        }

        break
    }

    # 命令行优先级高于配置文件
    $qp = $allProcesses |
        Where-Object { $_.Name -eq 'qbittorrent.exe' } |
        Select-Object -First 1

    if ($qp) {
        $cmd = [string]$qp.CommandLine

        if ($cmd -match '(?i)--webui-port(?:=|\s+)(\d+)') {
            $r.WebUIPort = [int]$matches[1]
            $r.WebUIEnabled = $true
        }

        if ($cmd -match '(?i)--torrenting-port(?:=|\s+)(\d+)') {
            $r.TorrentPort = [int]$matches[1]
        }
    }

    # 实际监听优先：如果 qBittorrent 只有 BT 端口，没有第二个 TCP 监听，
    # 不强行猜 WebUI 端口。
    return [pscustomobject]$r
}
$qbitInfo = Get-QBitInfo

# ------------------------------------------------------------
# aria2 配置：解析 --conf-path，并区分 RPC / BT / DHT
# ------------------------------------------------------------
function Get-Aria2Info {
    $r = [ordered]@{Path=$null;EnableRPC=$null;RPCPort=$null;RPCAll=$null;BTPort=$null;DHTPort=$null;HasSecret=$false}
    $ap = $allProcesses | Where-Object { $_.Name -match '^aria2.*\.exe$' } | Select-Object -First 1
    if (-not $ap) { return [pscustomobject]$r }
    $cmd = [string]$ap.CommandLine
    if ($cmd -match '(?i)--conf-path\s*=\s*(?:"([^"]+)"|(\S+))') {
        if ($matches[1]) { $r.Path = $matches[1] } else { $r.Path = $matches[2] }
    }
    if (-not $r.Path -or -not (Test-Path -LiteralPath $r.Path)) { return [pscustomobject]$r }
    foreach ($line in @(Get-Content -LiteralPath $r.Path)) {
        $s = [string]$line
        if ($s -match '^\s*#') { continue }
        if ($s -match '(?i)^\s*enable-rpc\s*=\s*(true|false)') { $r.EnableRPC=$matches[1] }
        elseif ($s -match '(?i)^\s*rpc-listen-port\s*=\s*(\d+)') { $r.RPCPort=[int]$matches[1] }
        elseif ($s -match '(?i)^\s*rpc-listen-all\s*=\s*(true|false)') { $r.RPCAll=$matches[1] }
        elseif ($s -match '(?i)^\s*listen-port\s*=\s*(\d+)') { $r.BTPort=[int]$matches[1] }
        elseif ($s -match '(?i)^\s*dht-listen-port\s*=\s*(\d+)') { $r.DHTPort=[int]$matches[1] }
        elseif ($s -match '(?i)^\s*rpc-secret\s*=\s*\S+') { $r.HasSecret=$true }
    }
    return [pscustomobject]$r
}
$ariaInfo = Get-Aria2Info

# ------------------------------------------------------------
# 分类全部进程
# ------------------------------------------------------------
$appMap = @{}
foreach ($proc in $allProcesses) {
    $rule = Get-AppRule ([string]$proc.Name) ([string]$proc.ExecutablePath) ([string]$proc.CommandLine)
    if (-not $rule) { continue }
    $key = "$($rule.Category)|$($rule.Name)"
    if (-not $appMap.ContainsKey($key)) {
        $appMap[$key] = [ordered]@{Category=$rule.Category;Name=$rule.Name;Purpose=$rule.Purpose;Score=$rule.Score;PIDs=(New-Object System.Collections.ArrayList);Paths=(New-Object System.Collections.ArrayList);LANTCP=(New-Object System.Collections.ArrayList);LocalTCP=(New-Object System.Collections.ArrayList);UDP=(New-Object System.Collections.ArrayList)}
    }
    $app = $appMap[$key]
    $pidValue = [int]$proc.ProcessId
    if (-not $app.PIDs.Contains($pidValue)) { [void]$app.PIDs.Add($pidValue) }
    if ($proc.ExecutablePath -and -not $app.Paths.Contains([string]$proc.ExecutablePath)) { [void]$app.Paths.Add([string]$proc.ExecutablePath) }
    if ($tcpByPid.ContainsKey($pidValue)) {
        foreach ($c in $tcpByPid[$pidValue]) {
            $addr=[string]$c.LocalAddress; $port=[int]$c.LocalPort
            if (Test-IsLoopback $addr) { if (-not $app.LocalTCP.Contains($port)) { [void]$app.LocalTCP.Add($port) } }
            else { if (-not $app.LANTCP.Contains($port)) { [void]$app.LANTCP.Add($port) } }
        }
    }
    if ($udpByPid.ContainsKey($pidValue)) {
        foreach ($u in $udpByPid[$pidValue]) { $port=[int]$u.LocalPort; if (-not $app.UDP.Contains($port)) { [void]$app.UDP.Add($port) } }
    }
}
$apps = @($appMap.Values) | Sort-Object @{Expression={
    switch ($_.Category) {
        '文件服务器'{0};'媒体服务器'{1};'网页 / API'{2};'文件同步'{3};'手机互传'{4};'下载服务'{5};'网络加速'{6};'代理工具'{7};'VPN / 隧道'{8};'远程控制'{9};'云同步'{10};default{99}
    }
}},Name

$syncthingApps=@($apps|Where-Object{$_.Name -eq 'Syncthing'})
$localSendApps=@($apps|Where-Object{$_.Name -eq 'LocalSend'})

# ------------------------------------------------------------
# 网络：按默认路由选择当前接口
# ------------------------------------------------------------
$routeProbeOk = $true
try {
    $defaultRoutes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop)
    $primaryRoute = $defaultRoutes | Sort-Object @{Expression={([int]$_.RouteMetric + [int]$_.InterfaceMetric)}},InterfaceIndex | Select-Object -First 1
}
catch {
    $routeProbeOk = $false
    $primaryRoute = $null
    Add-ProbeMessage ('默认路由查询失败：' + (Get-ErrorText $_))
}

$primaryIfIndex = if ($primaryRoute) { [int]$primaryRoute.InterfaceIndex } else { $null }

try { $allIPv4 = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop) }
catch { $allIPv4 = @(); Add-ProbeMessage ('IPv4 地址查询失败：' + (Get-ErrorText $_)) }
try { $allIPv6 = @(Get-NetIPAddress -AddressFamily IPv6 -ErrorAction Stop) }
catch { $allIPv6 = @(); Add-ProbeMessage ('IPv6 地址查询失败：' + (Get-ErrorText $_)) }

$privateIPv4 = @($allIPv4 | Where-Object {
    $_.AddressState -eq 'Preferred' -and
    $_.IPAddress -notmatch '^127\.' -and
    $_.IPAddress -notmatch '^169\.254\.' -and
    (Test-IsPrivateIPv4 ([string]$_.IPAddress))
})

$primaryIPv4Item = $null
if ($primaryIfIndex) {
    $primaryIPv4Item = $privateIPv4 | Where-Object { [int]$_.InterfaceIndex -eq $primaryIfIndex } | Select-Object -First 1
}
if (-not $primaryIPv4Item -and $privateIPv4.Count) {
    $primaryIPv4Item = $privateIPv4 | Select-Object -First 1
    $primaryIfIndex = [int]$primaryIPv4Item.InterfaceIndex
}
$wifiIP = if ($primaryIPv4Item) { [string]$primaryIPv4Item.IPAddress } else { $null }

$primaryIPv6 = @()
if ($primaryIfIndex) {
    $primaryIPv6 = @($allIPv6 | Where-Object {
        [int]$_.InterfaceIndex -eq $primaryIfIndex -and
        $_.AddressState -eq 'Preferred' -and
        $_.IPAddress -notmatch '^(?i)(fe80:|ff)' -and
        $_.IPAddress -ne '::1'
    })
}

$connectionProfiles = @()
$profileProbeOk = $true
try { $connectionProfiles = @(Get-NetConnectionProfile -ErrorAction Stop) }
catch {
    $profileProbeOk = $false
    Add-ProbeMessage ('网络配置文件查询失败：' + (Get-ErrorText $_))
}
$primaryProfile = $null
if ($primaryIfIndex) {
    $primaryProfile = $connectionProfiles | Where-Object { [int]$_.InterfaceIndex -eq $primaryIfIndex } | Select-Object -First 1
}
if (-not $primaryProfile -and $connectionProfiles.Count) {
    $primaryProfile = $connectionProfiles | Where-Object { [string]$_.IPv4Connectivity -eq 'Internet' } | Select-Object -First 1
}
$primaryProfileName = if ($primaryProfile) { [string]$primaryProfile.NetworkCategory } else { $null }

# ------------------------------------------------------------
# Windows 服务、SMB、共享与基础文件服务
# ------------------------------------------------------------
$allServicesOk = $true
try { $allServices = @(Get-CimInstance Win32_Service -ErrorAction Stop) }
catch {
    $allServicesOk = $false
    $allServices = @()
    Add-ProbeMessage ('Windows 服务查询失败：' + (Get-ErrorText $_))
}
$serviceIndex = @{}
foreach ($svc in $allServices) { $serviceIndex[[string]$svc.Name] = $svc }

function Get-WindowsServiceView([string]$Name) {
    if (-not $allServicesOk) { return [pscustomobject]@{Found=$null;State='Unknown';StartMode='';Message='服务查询失败'} }
    if (-not $serviceIndex.ContainsKey($Name)) { return [pscustomobject]@{Found=$false;State='Absent';StartMode='';Message='查询成功，未安装该服务'} }
    $s = $serviceIndex[$Name]
    return [pscustomobject]@{Found=$true;State=[string]$s.State;StartMode=[string]$s.StartMode;Message=''}
}

$lanmanServer = Get-WindowsServiceView 'LanmanServer'
$lanmanWorkstation = Get-WindowsServiceView 'LanmanWorkstation'
$ftpService = Get-WindowsServiceView 'ftpsvc'
$sshService = Get-WindowsServiceView 'sshd'
$ssdpService = Get-WindowsServiceView 'SSDPSRV'
$upnpService = Get-WindowsServiceView 'upnphost'
$wmpService = Get-WindowsServiceView 'WMPNetworkSvc'

$smbSharesOk = $true
try { $allShares = @(Get-SmbShare -ErrorAction Stop) }
catch {
    $smbSharesOk = $false
    $allShares = @()
    Add-ProbeMessage ('SMB 共享查询失败：' + (Get-ErrorText $_))
}
$normalShares = @($allShares | Where-Object { ([string]$_.Name) -notmatch '\$$' -and [string]$_.ShareType -notmatch 'Printer' })
$hiddenShares = @($allShares | Where-Object { ([string]$_.Name) -match '\$$' })
$printerShares = @($allShares | Where-Object { [string]$_.ShareType -match 'Printer' })

$smbConfigOk = $true
try { $smbCfg = Get-SmbServerConfiguration -ErrorAction Stop }
catch {
    $smbConfigOk = $false
    $smbCfg = $null
    Add-ProbeMessage ('SMB 服务器配置查询失败：' + (Get-ErrorText $_))
}

$smbTcpListeners = @($tcpListeners | Where-Object { [int]$_.LocalPort -in 139,445 -and -not (Test-IsLoopback ([string]$_.LocalAddress)) })
$smb445Listening = (@($smbTcpListeners | Where-Object { [int]$_.LocalPort -eq 445 }).Count -gt 0)
$smbFirewall = $null
if ($primaryProfileName -and $tcpProbeOk) {
    $smbFirewall = Get-FirewallPortEvidence $primaryProfileName @(139,445)
}
else {
    $smbFirewall = [pscustomobject]@{Status='Unknown';Message='当前网络配置文件或 TCP 监听未知，无法完成防火墙判定';ProfileEnabled=$null;Allow=@();Block=@();Partial=$false}
}

function Get-NtfsPermissionView([string]$Path) {
    $view = [ordered]@{Status='Unknown';Message='';Rows=@()}
    if (-not $Path) { $view.Message='路径为空'; return [pscustomobject]$view }
    if (-not (Test-Path -LiteralPath $Path)) { $view.Message='路径不存在或当前无法访问'; return [pscustomobject]$view }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $rows = @()
        foreach ($ace in @($acl.Access)) {
            $rows += [pscustomobject]@{
                Identity=[string]$ace.IdentityReference
                Type=[string]$ace.AccessControlType
                Rights=(Convert-FileSystemRightsToText $ace.FileSystemRights)
                Inherited=[bool]$ace.IsInherited
            }
        }
        $view.Rows = $rows
        $view.Status = 'OK'
    }
    catch { $view.Message = Get-ErrorText $_ }
    return [pscustomobject]$view
}

$aclViews = @{}
foreach ($s in $normalShares) {
    $aclViews[[string]$s.Name] = [pscustomobject]@{
        Share=(Get-SharePermissionView ([string]$s.Name))
        Ntfs=(Get-NtfsPermissionView ([string]$s.Path))
    }
}

$nfsProbeStatus = 'Unknown'
$nfsShares = @()
if (Get-Command Get-NfsShare -ErrorAction SilentlyContinue) {
    try { $nfsShares = @(Get-NfsShare -ErrorAction Stop); $nfsProbeStatus = 'OK' }
    catch { Add-ProbeMessage ('Windows NFS 共享查询失败：' + (Get-ErrorText $_)) }
}

$iisStatus = 'Unknown'
$iis = @()
$webdav = $null
if (Get-Command Get-Website -ErrorAction SilentlyContinue) {
    try { $iis = @(Get-Website -ErrorAction Stop); $iisStatus = 'OK' }
    catch { Add-ProbeMessage ('IIS 站点查询失败：' + (Get-ErrorText $_)) }
}
if (Get-Command Get-WebConfiguration -ErrorAction SilentlyContinue) {
    try {
        $webdav = $false
        foreach ($m in @(Get-WebConfiguration -Filter '/system.webServer/modules/add' -ErrorAction Stop)) {
            if ([string]$m.name -match 'WebDAV') { $webdav = $true; break }
        }
    }
    catch { Add-ProbeMessage ('IIS WebDAV 模块查询失败：' + (Get-ErrorText $_)); $webdav = $null }
}

# ------------------------------------------------------------
# Syncthing：配置只描述“应该怎样”，REST 才描述“现在怎样”
# ------------------------------------------------------------
$syncConfig = Join-Path $env:LOCALAPPDATA 'Syncthing\config.xml'
$syncConfigExists = $false
$syncConfigStatus = 'NotChecked'
$syncGuiAddress = $null
$syncGuiTls = $false
$syncFolders = @()
if (Test-Path -LiteralPath $syncConfig) {
    $syncConfigExists = $true
    try {
        [xml]$sx = Get-Content -LiteralPath $syncConfig -Encoding UTF8 -ErrorAction Stop
        if ($sx.configuration.gui.address) { $syncGuiAddress = [string]$sx.configuration.gui.address }
        if ([string]$sx.configuration.gui.tls -eq 'true') { $syncGuiTls = $true }
        if ($sx.configuration.gui.apikey) {
            $script:SyncthingApiKey = [string]$sx.configuration.gui.apikey
        }
        $syncFolders = @($sx.configuration.folder | Where-Object { $_ })
        $syncConfigStatus = 'OK'
    }
    catch {
        $syncConfigStatus = 'Error'
        Add-ProbeMessage ('Syncthing 配置解析失败：' + (Get-ErrorText $_))
    }
}

$syncProcessPresent = ($syncthingApps.Count -gt 0)
$syncPorts = @(8384,22000,21027)
$syncListenerSummary = @()
foreach ($sp in $syncPorts) {
    $tc = @($tcpListeners | Where-Object { [int]$_.LocalPort -eq $sp })
    $uc = @($allUdp | Where-Object { [int]$_.LocalPort -eq $sp })
    if ($tc.Count -or $uc.Count) {
        $syncListenerSummary += [pscustomobject]@{Port=$sp;TCP=$tc;UDP=$uc}
    }
}

$syncRestStatus = 'NotAttempted'
$syncRestMessage = ''
$syncSystemStatus = $null
$syncConnectedDevices = $null
$syncFolderRuntime = @{}
function Invoke-SyncthingGet([string]$ApiPath) {
    if (-not $script:SyncthingApiKey) { throw '配置中没有 API 密钥' }
    return Invoke-RestMethod -Uri ($syncApiBase + $ApiPath) -Headers @{ 'X-API-Key' = $script:SyncthingApiKey } -TimeoutSec 2 -ErrorAction Stop
}

if ($syncConfigExists -and $syncConfigStatus -eq 'OK' -and $syncGuiAddress -and $script:SyncthingApiKey -and ($syncProcessPresent -or @($syncListenerSummary | Where-Object { $_.Port -eq 8384 }).Count -gt 0)) {
    $apiHost = $syncGuiAddress.Trim()
    if ($apiHost -like '0.0.0.0:*') { $apiHost = '127.0.0.1:' + $apiHost.Substring(8) }
    elseif ($apiHost -match '^:(\d+)$') { $apiHost = '127.0.0.1:' + $matches[1] }
    elseif ($apiHost -match '^\[::\]:') { $apiHost = '[::1]:' + $apiHost.Substring(5) }
    $apiScheme = if ($syncGuiTls) { 'https' } else { 'http' }
    $syncApiBase = $apiScheme + '://' + $apiHost
    try {
        $syncSystemStatus = Invoke-SyncthingGet '/rest/system/status'
        $syncRestStatus = 'OK'
        try {
            $conn = Invoke-SyncthingGet '/rest/system/connections'
            $syncConnectedDevices = @($conn.connections.PSObject.Properties | Where-Object { $_.Value.connected -eq $true }).Count
        }
        catch { $syncConnectedDevices = $null }
        foreach ($sf in $syncFolders) {
            $fid = [string]$sf.id
            if (-not $fid) { continue }
            try { $syncFolderRuntime[$fid] = Invoke-SyncthingGet ('/rest/db/status?folder=' + [uri]::EscapeDataString($fid)) }
            catch { }
        }
    }
    catch {
        $syncRestStatus = 'Failed'
        $syncRestMessage = Get-ErrorText $_
    }
}
elseif ($syncProcessPresent -or $syncConfigExists) {
    if (-not $script:SyncthingApiKey) { $syncRestMessage = '配置中没有 API 密钥，未调用 REST' }
    elseif (-not $syncProcessPresent -and @($syncListenerSummary | Where-Object { $_.Port -eq 8384 }).Count -eq 0) { $syncRestMessage = '未发现进程或管理端口，未调用 REST' }
}

# ------------------------------------------------------------
# 全部非回环 TCP 监听：暴露摘要从套接字生成
# ------------------------------------------------------------
$processByPid = @{}
foreach ($proc in $allProcesses) { $processByPid[[int]$proc.ProcessId] = $proc }
$pidToAppName = @{}
foreach ($a in $apps) {
    foreach ($ap in $a.PIDs) { $pidToAppName[[int]$ap] = [string]$a.Name }
}

$listenerMap = @{}
foreach ($x in $tcpListeners) {
    $addr = [string]$x.LocalAddress
    if (Test-IsLoopback $addr) { continue }
    $pidValue = [int]$x.OwningProcess
    $portValue = [int]$x.LocalPort
    $key = [string]$pidValue + '|' + [string]$portValue
    if (-not $listenerMap.ContainsKey($key)) {
        $pr = if ($processByPid.ContainsKey($pidValue)) { $processByPid[$pidValue] } else { $null }
        $procName = if ($pr) { [string]$pr.Name } else { '未知进程' }
        $owner = if ($pidToAppName.ContainsKey($pidValue)) { $pidToAppName[$pidValue] } else { $procName }
        $desc = if ($portValue -in 139,445) { 'Windows SMB' } elseif ($portValue -eq 3389) { 'Windows 远程桌面（端口）' } elseif ($pidToAppName.ContainsKey($pidValue)) { $pidToAppName[$pidValue] } else { $procName + '（尚未识别）' }
        $listenerMap[$key] = [ordered]@{PID=$pidValue;Port=$portValue;Owner=$owner;Process=$procName;Description=$desc;Bindings=(New-Object System.Collections.ArrayList);Scopes=(New-Object System.Collections.ArrayList)}
    }
    $row = $listenerMap[$key]
    if (-not $row.Bindings.Contains($addr)) { [void]$row.Bindings.Add($addr) }
    $scope = Get-BindScope $addr
    if (-not $row.Scopes.Contains($scope)) { [void]$row.Scopes.Add($scope) }
}
$exposureRows = @($listenerMap.Values | Sort-Object Port,PID)
$exposedPorts = @($exposureRows | ForEach-Object { [int]$_.Port } | Sort-Object -Unique)

$smbServiceRunning = ($lanmanServer.Found -eq $true -and $lanmanServer.State -eq 'Running')
$smbReadyLocal = (
    $smbSharesOk -and $normalShares.Count -gt 0 -and
    $smbServiceRunning -and
    $tcpProbeOk -and $smb445Listening -and
    $smbFirewall -and $smbFirewall.Status -eq 'Allowed'
)

$selfTestResults = @()
if ($wifiIP -and $tcpProbeOk) {
    foreach ($p in $exposedPorts | Sort-Object) {
        $selfTestResults += [pscustomobject]@{Address=$wifiIP;Port=$p;Success=(Test-TcpSelfConnection $wifiIP ([int]$p))}
    }
}
$smbSelfTest = $selfTestResults | Where-Object { $_.Port -eq 445 } | Select-Object -First 1
if (-not $smbSelfTest -or -not $smbSelfTest.Success) { $smbReadyLocal = $false }

# ------------------------------------------------------------
# 主页
# ------------------------------------------------------------
Show-Title '网络共享检查 v8.1'
Show-Section '电脑'
Write-Host "电脑名：$env:COMPUTERNAME"
Write-Host "当前用户：$env:USERDOMAIN\$env:USERNAME"

Show-Section '当前网络（按默认路由选择）'
if ($primaryRoute) {
    $alias = $primaryRoute.InterfaceAlias
    Write-Host ("默认路由接口：{0}（Index {1}，Metric {2}）" -f $alias,$primaryRoute.InterfaceIndex,([int]$primaryRoute.RouteMetric + [int]$primaryRoute.InterfaceMetric)) -ForegroundColor Cyan
}
elseif (-not $routeProbeOk) { Show-Unknown '默认路由查询失败，以下地址使用回退选择' }
else { Show-Unknown '没有找到 IPv4 默认路由，以下地址使用回退选择' }

foreach ($ip in $privateIPv4) {
    $mark = if ($primaryIPv4Item -and $ip.IPAddress -eq $primaryIPv4Item.IPAddress) { ' [当前]' } else { '' }
    Write-Host ("  IPv4 {0} : {1}{2}" -f $ip.InterfaceAlias,$ip.IPAddress,$mark) -ForegroundColor Cyan
}
foreach ($ip in $primaryIPv6) { Write-Host ("  IPv6 {0} : {1}" -f $ip.InterfaceAlias,$ip.IPAddress) -ForegroundColor Cyan }
if ($primaryProfile) {
    Write-Host ("当前网络：{0}" -f $primaryProfile.Name)
    Write-Host ("网络类型：{0}" -f $primaryProfile.NetworkCategory)
}
elseif (-not $profileProbeOk) { Show-Unknown '无法读取当前网络配置文件' }
else { Show-Unknown '未找到与当前接口匹配的网络配置文件' }
if ($wifiIP) { Write-Host ("当前 IPv4 候选：{0}（只是地址，尚未从手机验证）" -f $wifiIP) -ForegroundColor Yellow }
else { Show-Unknown '没有发现可用的私有 IPv4 地址' }

Show-Section '主要结论'
if (-not $smbSharesOk) { Show-Unknown 'SMB 共享：查询失败，不能判断是否存在' }
elseif ($normalShares.Count -eq 0) { Show-Info 'SMB 共享：没有发现普通共享文件夹' }
elseif ($smbReadyLocal) { Show-OK 'SMB：本机服务端条件已就绪，等待另一台设备实际验证' }
else { Show-Warn 'SMB：存在共享，但本机访问链有未完成或未通过的项目' }

if ($syncRestStatus -eq 'OK') {
    $connText = if ($null -ne $syncConnectedDevices) { "，已连接设备 $syncConnectedDevices 个" } else { '，连接数未知' }
    Show-OK ("Syncthing：REST 可达$connText")
}
elseif ($syncProcessPresent) { Show-Warn 'Syncthing：发现进程，但运行 API 未确认' }
elseif ($syncConfigExists) { Show-Unknown 'Syncthing：已有配置，但未发现对应进程；不能称为正在运行' }
else { Show-Info 'Syncthing：未发现配置或进程' }

Show-Section 'SMB 访问链'
if (-not $smbSharesOk) { Show-Unknown '1. 共享配置：查询失败' }
elseif ($normalShares.Count) { Show-OK ("1. 共享配置：发现 {0} 个普通共享" -f $normalShares.Count) }
else { Show-Info '1. 共享配置：没有普通共享' }

if ($lanmanServer.Found -eq $null) { Show-Unknown '2. LanmanServer：服务状态未知' }
elseif ($lanmanServer.State -eq 'Running') { Show-OK '2. LanmanServer：正在运行' }
else { Show-Warn ("2. LanmanServer：{0}" -f $lanmanServer.State) }

if (-not $tcpProbeOk) { Show-Unknown '3. 监听端口：TCP 查询失败' }
elseif ($smb445Listening) { Show-OK '3. 监听端口：发现非回环 TCP 445 监听' }
else { Show-Warn '3. 监听端口：没有发现可用的 TCP 445 监听' }

if (-not $smbFirewall) { Show-Unknown '4. 防火墙：无法判断' }
elseif ($smbFirewall.Status -eq 'Allowed') {
    Show-OK ('4. 防火墙：' + $smbFirewall.Message)
    if ($smbFirewall.ScopedBlock.Count) { Show-Warn ("   另有 {0} 条限定用户、来源或本机地址的阻止规则，未计入全局冲突；详见专业信息" -f $smbFirewall.ScopedBlock.Count) }
}
elseif ($smbFirewall.Status -eq 'Disabled') { Show-Warn ('4. 防火墙：' + $smbFirewall.Message) }
elseif ($smbFirewall.Status -eq 'Conflict') { Show-Warn ('4. 防火墙：' + $smbFirewall.Message) }
elseif ($smbFirewall.Status -eq 'Blocked') { Show-Warn ('4. 防火墙：' + $smbFirewall.Message) }
elseif ($smbFirewall.Status -eq 'NoGeneralAllow') { Show-Warn ('4. 防火墙：' + $smbFirewall.Message) }
elseif ($smbFirewall.Status -eq 'NoAllow') { Show-Warn ('4. 防火墙：' + $smbFirewall.Message) }
else { Show-Unknown ('4. 防火墙：' + $smbFirewall.Message) }

if (-not $wifiIP) { Show-Unknown '5. 本机地址自测：没有候选地址' }
elseif ($selfTestResults.Count -eq 0) { Show-Unknown '5. 本机地址自测：没有可测试的监听端口' }
else {
    $p445 = $selfTestResults | Where-Object { $_.Port -eq 445 } | Select-Object -First 1
    if ($p445 -and $p445.Success) { Show-OK ("5. 本机地址自测：{0}:445 连接成功" -f $wifiIP) }
    elseif ($p445) { Show-Warn ("5. 本机地址自测：{0}:445 失败或超时" -f $wifiIP) }
    else { Show-Info '5. 本机地址自测：没有测试到 445' }
}
Show-Unknown '6. 另一台设备验证：本脚本没有执行；路由器隔离、客户端和登录身份仍需实测'

if ($normalShares.Count -and $wifiIP) {
    Show-Section 'SMB 候选地址（尚未从手机验证）'
    foreach ($s in $normalShares) { Write-Host ("  smb://{0}/{1}" -f $wifiIP,$s.Name) -ForegroundColor Yellow }
    Show-Info '候选地址来自当前网络接口和共享名；登录账号、客户端兼容性和实际权限未验证。'
}

Show-Section '共享文件夹'
if (-not $smbSharesOk) { Show-Unknown '共享查询失败，无法显示权限' }
elseif ($normalShares.Count -eq 0) { Show-Info '没有普通共享文件夹' }
else {
    foreach ($s in $normalShares) {
        $view = $aclViews[[string]$s.Name]
        Write-Host ''
        Write-Host ("共享：{0}" -f $s.Name) -ForegroundColor Cyan
        Write-Host ("文件夹：{0}" -f $s.Path) -ForegroundColor Gray
        if ($view.Share.Status -eq 'OK') {
            Write-Host ("共享层上限：{0}" -f $view.Share.Ceiling)
            foreach ($r in $view.Share.Rows) { Write-Host ("  {0}  {1}  {2}" -f $r.AccountName,$r.AccessControlType,$r.AccessRight) -ForegroundColor DarkGray }
        }
        else { Show-Unknown ('共享层权限查询失败：' + $view.Share.Message) }

        if ($view.Ntfs.Status -eq 'OK') { Write-Host ("NTFS 项：{0} 条（详情见专业信息）" -f $view.Ntfs.Rows.Count) }
        else { Show-Unknown ('NTFS 权限未读取：' + $view.Ntfs.Message) }
        Write-Host '最终权限还取决于实际登录身份；本脚本不把简化计算冒充手机账号的有效权限。' -ForegroundColor DarkGray
    }
}

Show-Section 'Syncthing'
if (-not $syncConfigExists) { Show-Info '没有找到配置文件' }
else {
    Write-Host ("配置文件：{0}" -f $syncConfig) -ForegroundColor Gray
    Write-Host ("配置解析：{0}" -f $syncConfigStatus)
    if ($syncGuiAddress) { Write-Host ("管理页面配置：{0}" -f $syncGuiAddress) -ForegroundColor Cyan }
    if ($syncProcessPresent) { Show-OK ("发现进程：PID {0}" -f ((@($syncthingApps)[0].PIDs | Sort-Object -Unique) -join ', ')) }
    elseif ($allProcessesOk) { Show-Warn '未发现 Syncthing 进程；这只说明本次进程查询没有匹配到' }
    else { Show-Unknown '进程查询失败' }
    if ($syncListenerSummary.Count) {
        foreach ($x in $syncListenerSummary) { Write-Host ("  TCP/UDP 端口 {0}：发现实际监听" -f $x.Port) -ForegroundColor Cyan }
    }
    else { Show-Info '8384 / 22000 / 21027：没有发现实际监听' }
    if ($syncRestStatus -eq 'OK') { Show-OK 'REST API：可访问，运行状态已确认' }
    elseif ($syncRestStatus -eq 'Failed') { Show-Warn ('REST API：访问失败 - ' + $syncRestMessage) }
    else { Show-Info ('REST API：未调用 - ' + $syncRestMessage) }

    foreach ($f in $syncFolders) {
        $mode = switch ([string]$f.type) { 'sendonly' { '仅发送'; break } 'receiveonly' { '仅接收'; break } default { '双向同步' } }
        Write-Host ''
        Write-Host ("配置文件夹：{0}" -f $f.label)
        Write-Host ("位置：{0}" -f $f.path)
        Write-Host ("方式：{0}" -f $mode)
        if ([string]$f.paused -eq 'true') { Show-Warn '配置状态：已暂停' } else { Show-Info '配置状态：未设为暂停（不等于进程正在运行）' }
        if ($syncFolderRuntime.ContainsKey([string]$f.id)) {
            $st = $syncFolderRuntime[[string]$f.id]
            Write-Host ("运行状态：{0}；需要文件：{1}；错误：{2}" -f $st.state,$st.needFiles,$st.errors)
        }
        elseif ($syncRestStatus -eq 'OK') { Show-Unknown '该文件夹的运行状态未取得' }
    }
}

Show-Section '其他文件服务'
if ($nfsProbeStatus -eq 'OK') {
    if ($nfsShares.Count) { Show-OK ("Windows NFS：发现 {0} 个共享" -f $nfsShares.Count) } else { Show-Info 'Windows NFS：查询成功，没有发现共享' }
} else { Show-Unknown 'Windows NFS：命令不可用或查询失败；第三方 NFS 未识别' }

if ($ftpService.Found -eq $true -and $ftpService.State -eq 'Running') { Show-OK 'Windows FTP（ftpsvc）：正在运行' }
elseif ($ftpService.Found -eq $true) { Show-Info ("Windows FTP（ftpsvc）：{0}" -f $ftpService.State) }
elseif ($ftpService.Found -eq $false) { Show-Info 'Windows FTP（ftpsvc）：未安装' }
else { Show-Unknown 'Windows FTP（ftpsvc）：状态未知' }
Show-Unknown '第三方 FTP：未逐一识别；请看下方全部 TCP 监听'

if ($sshService.Found -eq $true -and $sshService.State -eq 'Running') { Show-OK 'Windows OpenSSH（sshd）：正在运行' }
elseif ($sshService.Found -eq $true) { Show-Info ("Windows OpenSSH（sshd）：{0}" -f $sshService.State) }
elseif ($sshService.Found -eq $false) { Show-Info 'Windows OpenSSH（sshd）：未安装' }
else { Show-Unknown 'Windows OpenSSH（sshd）：状态未知' }
Show-Unknown '第三方 SFTP / SSH：未逐一识别；请看下方全部 TCP 监听'

if ($null -eq $webdav) { Show-Unknown 'IIS WebDAV 模块：命令不可用或查询失败' }
elseif ($webdav) { Show-OK 'IIS WebDAV 模块：已确认' }
else { Show-Info 'IIS WebDAV 模块：查询成功，未发现' }
Show-Unknown '第三方 WebDAV：未逐一识别'

$mediaApps = @($apps | Where-Object { $_.Category -eq '媒体服务器' -and $_.LANTCP.Count -gt 0 })
if ($mediaApps.Count) { Show-Info ('发现媒体服务器程序的局域网监听：' + (($mediaApps.Name | Sort-Object -Unique) -join '、')) }
elseif ($wmpService.Found -eq $true -and $wmpService.State -eq 'Running') { Show-Info 'Windows 媒体共享服务（WMPNetworkSvc）正在运行；未做跨设备媒体访问验证' }
elseif (($ssdpService.State -eq 'Running') -or ($upnpService.State -eq 'Running')) { Show-Info 'UPnP / SSDP 服务正在运行，但这不等于存在 DLNA 媒体共享' }
else { Show-Info '没有确认 DLNA 媒体共享' }

if ($localSendApps.Count) { Show-OK 'LocalSend：发现正在运行的进程和监听（未做跨设备验证）' }
elseif ($allProcessesOk) { Show-Info 'LocalSend：未发现正在运行的已识别进程' }
else { Show-Unknown 'LocalSend：进程查询失败' }

Show-Section '局域网 TCP 监听摘要'
if (-not $tcpProbeOk) { Show-Unknown 'TCP 监听查询失败' }
elseif ($exposureRows.Count -eq 0) { Show-Info '没有发现非回环 TCP 监听' }
else {
    foreach ($row in $exposureRows) {
        Write-Host ''
        Write-Host ("TCP {0}  PID {1}  {2}" -f $row.Port,$row.PID,$row.Owner) -ForegroundColor Cyan
        Write-Host ("范围：{0}；绑定：{1}" -f (($row.Scopes -join ' / '),($row.Bindings -join ', ')))
        Write-Host ("说明：{0}" -f $row.Description)
    }
    Show-Info '这里列出所有非回环监听；监听存在不等于防火墙、路由器或其他设备已经允许访问。'
}

Show-Section '本机地址端口自测'
if ($selfTestResults.Count) {
    foreach ($t in $selfTestResults) {
        if ($t.Success) { Show-OK ("{0}:{1} 本机连接成功" -f $t.Address,$t.Port) }
        else { Show-Warn ("{0}:{1} 本机连接失败或超时" -f $t.Address,$t.Port) }
    }
}
else { Show-Info '没有执行端口自测' }
Show-Info '本测试只从同一台电脑访问自己的地址，不能替代另一台设备的登录、读写或权限验证。'

Show-Section '其他软件提示'
if (($apps | Where-Object { $_.Category -eq '网络加速' }).Count) { Show-Info '检测到网络加速软件进程；未据此判断它当前是否在加速流量' }
if (($apps | Where-Object { $_.Category -in @('代理工具','VPN / 隧道') }).Count) { Show-Info '检测到代理或 VPN / 隧道软件进程；进程存在不等于当前流量正在经过它' }

# ============================================================
# 专业详细信息
# ============================================================
Show-Title '专业详细信息'

Show-Section 'SMB 配置'
if ($smbConfigOk) {
    $smbCfg | Select-Object EnableSMB1Protocol,EnableSMB2Protocol,EncryptData,RequireSecuritySignature | Format-List | Out-Host
}
else { Show-Unknown '无法读取 SMB 配置' }

Show-Section 'SMB 端口'
if (-not $tcpProbeOk) { Show-Unknown 'TCP 监听查询失败' }
elseif ($smbTcpListeners.Count) {
    $smbTcpListeners | Select-Object LocalAddress,LocalPort,OwningProcess | Sort-Object LocalPort,LocalAddress | Format-Table -AutoSize | Out-Host
}
else { Show-Info '没有发现非回环 SMB 端口监听' }

Show-Section '管理员 / 隐藏共享'
if (-not $smbSharesOk) { Show-Unknown 'SMB 共享查询失败' }
elseif ($hiddenShares.Count) { foreach ($s in $hiddenShares) { Write-Host ("{0} -> {1}" -f $s.Name,$s.Path) -ForegroundColor DarkYellow } }
else { Show-Info '没有发现隐藏共享' }

Show-Section '打印机共享'
if ($printerShares.Count) { foreach ($s in $printerShares) { Write-Host ("{0} -> {1}" -f $s.Name,$s.Path) } }
else { Show-Info '没有发现打印机共享' }

Show-Section 'SMB / NTFS 权限分层'
if (-not $smbSharesOk) { Show-Unknown 'SMB 共享查询失败' }
elseif ($normalShares.Count -eq 0) { Show-Info '没有普通共享文件夹' }
else {
    foreach ($s in $normalShares) {
        $view = $aclViews[[string]$s.Name]
        Write-Host ''
        Write-Host ("共享：{0}" -f $s.Name) -ForegroundColor Cyan
        Write-Host ("路径：{0}" -f $s.Path) -ForegroundColor Gray

        if ($view.Share.Status -eq 'OK') {
            Write-Host '共享层：' -ForegroundColor Yellow
            foreach ($r in $view.Share.Rows) { Write-Host ("  {0}  {1}  {2}" -f $r.AccountName,$r.AccessControlType,$r.AccessRight) }
            Write-Host ("共享层上限：{0}" -f $view.Share.Ceiling)
        }
        else { Show-Unknown ('共享层读取失败：' + $view.Share.Message) }

        if ($view.Ntfs.Status -eq 'OK') {
            Write-Host 'NTFS 层（已把数值权限解码）：' -ForegroundColor Yellow
            foreach ($r in $view.Ntfs.Rows) {
                Write-Host ("  {0}  {1}  {2}  Inherited={3}" -f $r.Identity,$r.Type,$r.Rights,$r.Inherited)
            }
        }
        else { Show-Unknown ('NTFS 层读取失败：' + $view.Ntfs.Message) }
    }
    Show-Info '共享层和 NTFS 层都只是配置证据。具体手机账号的最终权限还要结合账号、组、拒绝项和网络登录方式。'
}

Show-Section 'Windows 文件服务组件'
if ($nfsProbeStatus -eq 'OK') {
    if ($nfsShares.Count) { $nfsShares | Format-Table -AutoSize | Out-Host } else { Show-Info 'Windows NFS 查询成功，没有共享' }
}
else { Show-Unknown 'Windows NFS 命令不可用或查询失败' }

if ($ftpService.Found -eq $true) { Write-Host ("ftpsvc：{0}，StartMode={1}" -f $ftpService.State,$ftpService.StartMode) }
elseif ($ftpService.Found -eq $false) { Show-Info 'ftpsvc：未安装' }
else { Show-Unknown 'ftpsvc：查询失败' }

if ($sshService.Found -eq $true) { Write-Host ("sshd：{0}，StartMode={1}" -f $sshService.State,$sshService.StartMode) }
elseif ($sshService.Found -eq $false) { Show-Info 'sshd：未安装' }
else { Show-Unknown 'sshd：查询失败' }

if ($null -eq $webdav) { Show-Unknown 'IIS WebDAV 模块：不可用或查询失败' }
else { Write-Host ("IIS WebDAV 模块：{0}" -f $webdav) }
if ($iis.Count) { $iis | Select-Object Name,State,PhysicalPath,Bindings | Format-List | Out-Host }
elseif ($iisStatus -eq 'OK') { Show-Info '没有发现 IIS 站点' }
else { Show-Unknown 'IIS 站点查询失败或 IIS 命令不可用' }

Show-Section '已识别程序'
if ($apps.Count -eq 0) { Show-Info '没有匹配到已分类程序' }
foreach ($a in $apps) {
    Write-Host ''
    Write-Host ("类别   : {0}" -f $a.Category) -ForegroundColor Magenta
    Write-Host ("名称   : {0}" -f $a.Name) -ForegroundColor Cyan
    Write-Host ("用途   : {0}" -f $a.Purpose)
    Write-Host ("可信度 : {0}" -f $a.Score)
    Write-Host ("PID    : {0}" -f (($a.PIDs | Sort-Object -Unique) -join ', '))
    Write-Host ("非回环 TCP : {0}" -f (($a.LANTCP | Sort-Object -Unique) -join ', '))
    Write-Host ("仅本机 TCP : {0}" -f (($a.LocalTCP | Sort-Object -Unique) -join ', '))
    Write-Host ("UDP        : {0}" -f (($a.UDP | Sort-Object -Unique) -join ', '))
    foreach ($p in $a.Paths | Sort-Object -Unique) { Write-Host ("  {0}" -f $p) -ForegroundColor DarkGray }
}

Show-Section 'qBittorrent 专业信息'
if ($qbitInfo.Path) { Write-Host "配置文件：$($qbitInfo.Path)" -ForegroundColor Gray } else { Show-Info '没有找到配置文件' }
if ($qbitInfo.WebUIPort) { Write-Host "WebUI 端口：$($qbitInfo.WebUIPort)" } else { Show-Info '没有从配置中识别到 WebUI 端口' }
if ($qbitInfo.WebUIAddress) { Write-Host "WebUI 地址：$($qbitInfo.WebUIAddress)" }
if ($qbitInfo.Https) { Write-Host "WebUI HTTPS：$($qbitInfo.Https)" }
if ($qbitInfo.TorrentPort) { Write-Host "BT 端口：$($qbitInfo.TorrentPort)" }
$qbitLanPorts = @($apps | Where-Object { $_.Name -eq 'qBittorrent' } | ForEach-Object { $_.LANTCP } | Sort-Object -Unique)
if ($qbitInfo.WebUIPort -and ($qbitLanPorts -contains $qbitInfo.WebUIPort)) { Show-OK ("发现 qBittorrent WebUI 非回环监听：TCP {0}" -f $qbitInfo.WebUIPort) }
elseif ($qbitInfo.WebUIPort) { Show-Unknown ("配置端口为 {0}，但没有把它匹配到 qBittorrent 的非回环 LISTEN" -f $qbitInfo.WebUIPort) }
else { Show-Info '没有匹配到独立的 qBittorrent WebUI 监听' }

Show-Section 'aria2 专业信息'
if ($ariaInfo.Path) { Write-Host "配置文件：$($ariaInfo.Path)" -ForegroundColor Gray } else { Show-Info '没有读取到 aria2 配置文件' }
if ($null -ne $ariaInfo.EnableRPC) { Write-Host "RPC：$($ariaInfo.EnableRPC)" }
if ($ariaInfo.RPCPort) { Write-Host "RPC 端口：$($ariaInfo.RPCPort)" }
if ($null -ne $ariaInfo.RPCAll) { Write-Host "RPC 全接口配置：$($ariaInfo.RPCAll)" }
if ($ariaInfo.BTPort) { Write-Host "BT 端口：$($ariaInfo.BTPort)" }
if ($ariaInfo.DHTPort) { Write-Host "DHT 端口：$($ariaInfo.DHTPort)" }
if ($ariaInfo.HasSecret) { Show-OK '配置中检测到 RPC 认证参数（值已隐藏）' }
elseif ($ariaInfo.EnableRPC -eq 'true') { Show-Warn 'RPC 已开启，但没有从当前配置格式中确认 rpc-secret' }
$ariaLanPorts = @($apps | Where-Object { $_.Name -eq 'aria2' } | ForEach-Object { $_.LANTCP } | Sort-Object -Unique)
if ($ariaInfo.RPCPort -and ($ariaLanPorts -contains $ariaInfo.RPCPort)) { Show-Warn ("RPC TCP {0}：实际存在非回环监听" -f $ariaInfo.RPCPort) }
elseif ($ariaInfo.RPCPort) { Show-Info ("RPC TCP {0}：没有匹配到非回环监听" -f $ariaInfo.RPCPort) }
if ($ariaInfo.BTPort -and ($ariaLanPorts -contains $ariaInfo.BTPort)) { Show-Info ("BT TCP {0}：实际存在非回环监听" -f $ariaInfo.BTPort) }

Show-Section 'Syncthing 运行证据'
if (-not $allProcessesOk) { Show-Unknown '进程查询失败' }
elseif ($syncProcessPresent) {
    foreach ($p in @($allProcesses | Where-Object { $_.Name -match '^syncthing\.exe$|^synctrayzor\.exe$' })) {
        Write-Host ("PID：{0}" -f $p.ProcessId)
        Write-Host ("路径：{0}" -f $p.ExecutablePath)
    }
}
else { Show-Info '没有发现 syncthing.exe / synctrayzor.exe' }

foreach ($sp in $syncPorts) {
    Write-Host ''
    Write-Host ("端口 {0}：" -f $sp) -ForegroundColor Cyan
    $tc = @($tcpListeners | Where-Object { [int]$_.LocalPort -eq $sp } | Select-Object LocalAddress,LocalPort,OwningProcess)
    $uc = @($allUdp | Where-Object { [int]$_.LocalPort -eq $sp } | Select-Object LocalAddress,LocalPort,OwningProcess)
    if ($tc.Count) { Write-Host 'TCP：' -ForegroundColor Gray; $tc | Format-Table -AutoSize | Out-Host } else { Write-Host 'TCP：未发现' -ForegroundColor DarkGray }
    if ($uc.Count) { Write-Host 'UDP：' -ForegroundColor Gray; $uc | Format-Table -AutoSize | Out-Host } else { Write-Host 'UDP：未发现' -ForegroundColor DarkGray }
}
if ($syncRestStatus -eq 'OK') {
    if ($syncSystemStatus.uptime) { Write-Host ("REST uptime：{0} 秒" -f $syncSystemStatus.uptime) }
    if ($null -ne $syncConnectedDevices) { Write-Host ("已连接设备：{0}" -f $syncConnectedDevices) }
}
elseif ($syncRestStatus -eq 'Failed') { Show-Warn $syncRestMessage }
else { Show-Info $syncRestMessage }

Show-Section '当前 SMB 会话'
try {
    $ss = @(Get-SmbSession -ErrorAction Stop)
    if ($ss.Count) { $ss | Select-Object ClientComputerName,ClientUserName,NumOpens,Dialect | Format-Table -AutoSize | Out-Host }
    else { Show-Info '当前没有 SMB 客户端会话' }
}
catch { Show-Unknown ('SMB 会话查询失败：' + (Get-ErrorText $_)) }

Show-Section '全部 TCP 监听（含仅本机）'
if (-not $tcpProbeOk) { Show-Unknown 'TCP 监听查询失败' }
else {
    $tp = @{}
    foreach ($x in $tcpListeners) {
        $pidValue = [int]$x.OwningProcess
        $pr = if ($processByPid.ContainsKey($pidValue)) { $processByPid[$pidValue] } else { $null }
        $procName = if ($pr) { [string]$pr.Name } else { '未知进程' }
        $path = if ($pr) { [string]$pr.ExecutablePath } else { '' }
        $key = [string]$pidValue + '|' + [string]$x.LocalPort
        if (-not $tp.ContainsKey($key)) {
            $tp[$key] = [ordered]@{PID=$pidValue;Port=[int]$x.LocalPort;Name=$procName;Path=$path;Bindings=(New-Object System.Collections.ArrayList);Scopes=(New-Object System.Collections.ArrayList)}
        }
        $item = $tp[$key]
        $addr = [string]$x.LocalAddress
        if (-not $item.Bindings.Contains($addr)) { [void]$item.Bindings.Add($addr) }
        $scope = Get-BindScope $addr
        if (-not $item.Scopes.Contains($scope)) { [void]$item.Scopes.Add($scope) }
    }
    foreach ($i in $tp.Values | Sort-Object Port,Name) {
        Write-Host ''
        Write-Host ("{0}  PID {1}  {2}" -f $i.Port,$i.PID,$i.Name) -ForegroundColor Cyan
        Write-Host ("范围：{0}；绑定：{1}" -f (($i.Scopes -join ' / '),($i.Bindings -join ', ')))
        if ($i.Path) { Write-Host ("位置：{0}" -f $i.Path) -ForegroundColor DarkGray }
    }
}

Show-Section '重要 UDP'
if (-not $udpProbeOk) { Show-Unknown 'UDP 监听查询失败' }
else {
    $udpPorts = 137,138,1900,5353,5355,21027
    $seen = @{}
    foreach ($u in $allUdp) {
        $port = [int]$u.LocalPort
        if ($udpPorts -notcontains $port) { continue }
        $pidValue = [int]$u.OwningProcess
        $key = [string]$port + '|' + [string]$pidValue
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $pr = if ($processByPid.ContainsKey($pidValue)) { $processByPid[$pidValue] } else { $null }
        $name = if ($pr) { [string]$pr.Name } else { '未知' }
        $desc = switch ($port) { 137 { 'SMB / NetBIOS 名称' }; 138 { 'SMB / NetBIOS 数据报' }; 1900 { 'UPnP / SSDP' }; 5353 { 'mDNS' }; 5355 { 'LLMNR' }; 21027 { 'Syncthing 本地发现' } }
        Write-Host ("{0}  {1}  PID {2}  {3}" -f $port,$desc,$pidValue,$name)
    }
}

Show-Section '相关 Windows 服务'
if (-not $allServicesOk) { Show-Unknown 'Windows 服务查询失败' }
else {
    foreach ($sn in @('LanmanServer','LanmanWorkstation','MSiSCSI','SSDPSRV','upnphost','WMPNetworkSvc','sshd','ftpsvc')) {
        $v = Get-WindowsServiceView $sn
        if ($v.Found -eq $true) { Write-Host ("{0,-18} {1,-10} {2}" -f $sn,$v.State,$v.StartMode) }
        elseif ($v.Found -eq $false) { Write-Host ("{0,-18} {1}" -f $sn,'未安装') -ForegroundColor DarkGray }
    }
}

Show-Section '防火墙配置（ActiveStore）'
try {
    Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop | Select-Object Name,Enabled,DefaultInboundAction,DefaultOutboundAction | Format-Table -AutoSize | Out-Host
}
catch { Show-Unknown ('无法读取 ActiveStore 防火墙配置：' + (Get-ErrorText $_)) }

Show-Section 'SMB 防火墙精确匹配'
if (-not $smbFirewall) { Show-Unknown '没有完成匹配' }
else {
    Write-Host ("当前网络类型：{0}" -f $primaryProfileName)
    Write-Host ("结果：{0}" -f $smbFirewall.Message)
    if ($smbFirewall.Allow.Count) {
        Write-Host '一般适用的入站 Allow：' -ForegroundColor Yellow
        $smbFirewall.Allow | Select-Object Name,Profile,Ports,Protocol,Program,Service | Format-Table -AutoSize | Out-Host
    }
    if ($smbFirewall.Block.Count) {
        Write-Host '一般适用的入站 Block：' -ForegroundColor Yellow
        $smbFirewall.Block | Select-Object Name,Profile,Ports,Protocol,Program,Service | Format-Table -AutoSize | Out-Host
    }
    if ($smbFirewall.ScopedAllow.Count) {
        Write-Host '限定范围的入站 Allow（不计入全局就绪结论）：' -ForegroundColor Yellow
        $smbFirewall.ScopedAllow | Select-Object Name,Profile,Ports,Protocol,Program,Service,Restrictions | Format-List | Out-Host
    }
    if ($smbFirewall.ScopedBlock.Count) {
        Write-Host '限定范围的入站 Block（不计入全局冲突结论）：' -ForegroundColor Yellow
        $smbFirewall.ScopedBlock | Select-Object Name,Profile,Ports,Protocol,Program,Service,Restrictions | Format-List | Out-Host
    }
    Show-Info '已排除应用包规则；一般规则要求端口、协议、程序和服务匹配，且本地/远程地址、用户及远程计算机均不受限。限定规则另行显示，不冒充对当前局域网所有连接生效。'
}

# ============================================================
# 安全摘要
# ============================================================
Show-Section '安全摘要'
if ($smbConfigOk) {
    if ($smbCfg.EnableSMB1Protocol -eq $false) { Show-OK 'SMB1：已关闭' }
    else { Show-Warn 'SMB1：开启或状态不是 False' }

    if ($smbCfg.RequireSecuritySignature -eq $true) { Show-OK 'SMB 服务端：强制签名' }
    else { Show-Info 'SMB 服务端：未强制签名；这是配置事实，风险取决于网络与客户端协商' }

    if ($smbCfg.EncryptData -eq $true) { Show-OK 'SMB 服务端：强制加密' }
    else { Show-Info 'SMB 服务端：未强制加密；这是配置事实，不等同于已发生明文传输' }
}
else { Show-Unknown 'SMB 安全配置读取失败，不能给出摘要' }

if ($hiddenShares.Count) {
    Show-Info ('发现管理员/隐藏共享：' + (($hiddenShares.Name | Sort-Object) -join '、') + '；它们没有列为普通候选地址')
}

Show-Section '未能完成的探测'
if ($script:ProbeMessages.Count) { foreach ($m in $script:ProbeMessages) { Show-Unknown $m } }
else { Show-OK '没有记录到探测异常' }

Show-Title '检查完成'
if (-not $NoPause) { Read-Host '按回车键退出' }
