$BotToken = "MTU3NzE3ODI3Nzc4Nzg2MTA5Mw.GALlU9.zZb-lJKZNT4wuYlpFAm9Co6lfM_7i1HeEigpIA"
$Port = 8080
$HtmlPath = Join-Path $PSScriptRoot "overlay.html"

# Load Windows Forms & Win32 API to control Console Window & System Tray
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -Name Win32 -Namespace Console -MemberDefinition '
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'
$ConsolePtr = [Console.Win32]::GetConsoleWindow()
$Script:IsHidden = $true

# Hide console window on startup (0 = Hide, 5 = Show)
[Console.Win32]::ShowWindow($ConsolePtr, 0) | Out-Null

# Create System Tray Icon & Right-Click Menu
$NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
$NotifyIcon.Icon = [System.Drawing.SystemIcons]::Information
$NotifyIcon.Text = "Discord OBS Water Alert (Running)"
$NotifyIcon.Visible = $true

$ContextMenu = New-Object System.Windows.Forms.ContextMenuStrip
$ToggleItem = $ContextMenu.Items.Add("Show / Hide Console")
$ExitItem = $ContextMenu.Items.Add("Exit Bot")
$NotifyIcon.ContextMenuStrip = $ContextMenu

$ToggleAction = {
    if ($Script:IsHidden) {
        [Console.Win32]::ShowWindow($ConsolePtr, 5) | Out-Null
        $Script:IsHidden = $false
    } else {
        [Console.Win32]::ShowWindow($ConsolePtr, 0) | Out-Null
        $Script:IsHidden = $true
    }
}

$ToggleItem.Add_Click($ToggleAction)
$NotifyIcon.Add_DoubleClick($ToggleAction)

$Script:KeepRunning = $true
$ExitItem.Add_Click({
    $Script:KeepRunning = $false
})

# 1. Start local HTTP server for OBS
$Listener = New-Object System.Net.HttpListener
$Listener.Prefixes.Add("http://localhost:$Port/")
$Listener.Start()
Write-Host "Local OBS server listening on http://localhost:$Port/" -ForegroundColor Cyan

$Script:TriggerCount = 0
$Script:LastUser = ""
$HttpTask = $Listener.GetContextAsync()

# 2. Connect to Discord Gateway WebSocket
$WS = New-Object System.Net.WebSockets.ClientWebSocket
$CTS = New-Object System.Threading.CancellationTokenSource
$Uri = [Uri]"wss://gateway.discord.gg/?v=10&encoding=json"
$WS.ConnectAsync($Uri, $CTS.Token).Wait()

$Buffer = New-Object byte[] 16384
$Segment = New-Object System.ArraySegment[byte] -ArgumentList (, $Buffer)
$ReceiveTask = $WS.ReceiveAsync($Segment, $CTS.Token)

$HeartbeatInterval = 41250
$LastHeartbeat = [DateTime]::UtcNow

Write-Host "Connected to Discord Gateway! Listening for !water..." -ForegroundColor Green

function Send-WsJson($Obj) {
    $Json = $Obj | ConvertTo-Json -Depth 10 -Compress
    $Bytes = [System.Text.Encoding]::UTF8.GetBytes($Json)
    $OutSeg = New-Object System.ArraySegment[byte] -ArgumentList (, $Bytes)
    $WS.SendAsync($OutSeg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $CTS.Token).Wait()
}

try {
    while ($WS.State -eq 'Open' -and $Script:KeepRunning) {
        # Process System Tray clicks and menu events
        [System.Windows.Forms.Application]::DoEvents()

        # Handle OBS Browser Source requests
        if ($HttpTask.IsCompleted) {
            $Context = $HttpTask.Result
            $RequestUrl = $Context.Request.Url.AbsolutePath
            $Response = $Context.Response
            $Response.Headers.Add("Access-Control-Allow-Origin", "*")

            if ($RequestUrl -eq "/overlay") {
                $Response.ContentType = "text/html; charset=utf-8"
                $HtmlBytes = [System.IO.File]::ReadAllBytes($HtmlPath)
                $Response.OutputStream.Write($HtmlBytes, 0, $HtmlBytes.Length)
            } else {
                $Response.ContentType = "application/json"
                $Body = @{ id = $Script:TriggerCount; user = $Script:LastUser } | ConvertTo-Json -Compress
                $RespBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
                $Response.OutputStream.Write($RespBytes, 0, $RespBytes.Length)
            }
            $Response.Close()
            $HttpTask = $Listener.GetContextAsync()
        }

        # Send periodic Discord Heartbeat
        if (([DateTime]::UtcNow - $LastHeartbeat).TotalMilliseconds -ge $HeartbeatInterval) {
            Send-WsJson @{ op = 1; d = $null }
            $LastHeartbeat = [DateTime]::UtcNow
        }

        # Check for incoming Discord messages
        if ($ReceiveTask.IsCompleted) {
            $Result = $ReceiveTask.Result
            if ($Result.Count -gt 0) {
                $RawMsg = [System.Text.Encoding]::UTF8.GetString($Buffer, 0, $Result.Count)
                $Payload = $RawMsg | ConvertFrom-Json

                if ($Payload.op -eq 10) {
                    $HeartbeatInterval = $Payload.d.heartbeat_interval
                    Send-WsJson @{
                        op = 2
                        d = @{
                            token = $BotToken
                            intents = 33280
                            properties = @{ os = "windows"; browser = "powershell"; device = "powershell" }
                        }
                    }
                } elseif ($Payload.op -eq 0 -and $Payload.t -eq "MESSAGE_CREATE") {
                    $Content = $Payload.d.content.Trim().ToLower()
                    $IsBot = $Payload.d.author.bot

                    if (-not $IsBot -and $Content -eq "!water") {
                        $Script:LastUser = $Payload.d.author.username
                        $Script:TriggerCount++
                        Write-Host "!water triggered by $($Script:LastUser)" -ForegroundColor Yellow
                    }
                }
            }
            $ReceiveTask = $WS.ReceiveAsync($Segment, $CTS.Token)
        }

        Start-Sleep -Milliseconds 50
    }
}
finally {
    $NotifyIcon.Visible = $false
    $NotifyIcon.Dispose()
    $Listener.Stop()
    $WS.Dispose()
}
