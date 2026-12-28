@echo off
rem  winrobocopy: ventana para copiar carpetas con robocopy (incluido en Windows).
rem  Doble clic para abrirla. No instala nada y no borra archivos.
set "WINROBOCOPY_SELF=%~f0"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -Command "$t=[IO.File]::ReadAllText($env:WINROBOCOPY_SELF); Invoke-Expression $t.Substring($t.LastIndexOf('#=INICIO=#'))"
exit /b
#=INICIO=#
$ErrorActionPreference = 'Stop'

# ---------- Funciones sin interfaz ----------

function Format-Size([double]$b) {
    if ($b -ge 1GB) { return ('{0:N2} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N1} MB' -f ($b / 1MB)) }
    return ('{0:N0} KB' -f [math]::Ceiling($b / 1KB))
}

function Format-Time([double]$s) {
    if ($s -lt 60) { return 'menos de 1 min' }
    $m = [int][math]::Round($s / 60)
    if ($m -lt 60) { return "$m min" }
    return ('{0} h {1} min' -f [int][math]::Floor($m / 60), ($m % 60))
}

function ConvertTo-Arg([string]$p) {
    # Las barras finales se duplican para que no anulen las comillas ("D:\")
    $tail = [regex]::Match($p, '\\*$').Value
    return '"' + $p + $tail + '"'
}

function Get-CleanPath([string]$p) {
    $p = $p.Trim().Trim('"').Trim()
    if (-not $p) { return '' }
    $p = [IO.Path]::GetFullPath($p)
    if ($p.Length -gt 3) { $p = $p.TrimEnd('\') }
    return $p
}

function Get-FinalPath([string]$src, [string]$dst, [bool]$sub) {
    if ($sub -and $src -and $dst) {
        $name = [IO.Path]::GetFileName($src)
        if ($name) { return $dst.TrimEnd('\') + '\' + $name }
    }
    return $dst
}

function Test-Inside([string]$child, [string]$parent) {
    $c = $child.TrimEnd('\') + '\'; $p = $parent.TrimEnd('\') + '\'
    return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

function Test-OneDrive([string]$path) {
    $roots = @($env:OneDrive, $env:OneDriveCommercial, $env:OneDriveConsumer)
    # Tambien las bibliotecas de SharePoint y Teams que sincroniza OneDrive
    try { $roots += @(Get-ItemProperty 'HKCU:\Software\SyncEngines\Providers\OneDrive\*' -ErrorAction Stop | ForEach-Object { $_.MountPoint }) } catch { }
    foreach ($r in $roots) { if ($r -and (Test-Inside $path $r)) { return $true } }
    return $false
}

function Test-Network([string]$path) {
    if ($path.StartsWith('\\')) { return $true }
    $d = Get-Drive $path
    return ($d -and $d.DriveType -eq 'Network')
}

# Opciones de robocopy para cada fase. 64 MB separa archivos pequenos y grandes.
function Get-Options([string]$phase, [bool]$cloud, [bool]$net) {
    $o = '/E /BYTES /NJH /NDL /XX /FFT /COPY:DT /DCOPY:T'
    if ($phase -eq 'scan') { return "$o /L /NFL /R:0 /W:0" }
    if ($phase -eq 'verify' -or $phase -eq 'check') { return "$o /L /FP /R:0 /W:0" }
    $o += ' /FP /R:1 /W:2'
    if ($phase -eq 'small') {
        if ($cloud) { return "$o /MAX:67108863 /MT:16 /NP" }
        return "$o /MAX:67108863 /MT:8 /NP"
    }
    $o += ' /MIN:67108864'
    if ($net) { $o += ' /Z' }               # retoma un archivo a medias; en discos locales solo frena
    elseif (-not $cloud) { $o += ' /J' }    # sin cache: mas rapido con archivos grandes
    if ($cloud) { $o += ' /MT:4 /NP' }      # OneDrive descarga varios a la vez
    return $o
}

function Get-Drive([string]$path) {
    if ($path -notmatch '^[A-Za-z]:') { return $null }
    try { $d = New-Object IO.DriveInfo($path.Substring(0, 1)); if ($d.IsReady) { return $d } } catch { }
    return $null
}

function New-State {
    return @{ Path = ''; Size = 0.0; Pct = 0.0; Failed = $false; Done = 0.0; DoneFiles = 0
              Rows = (New-Object Collections.ArrayList); LastError = ''; Waiting = $false; Cloud = $false
              Multi = $false; Seen = @{}; CloudErrors = 0; Full = $false }
}

function Complete-File($st) {
    if ($st.Path -and -not $st.Failed) { $st.Done += $st.Size; $st.DoneFiles++ }
    $st.Path = ''; $st.Size = 0.0; $st.Pct = 0.0; $st.Failed = $false
}

# Interpreta una linea de robocopy sin depender del idioma de Windows.
# Devuelve $true si conviene guardarla en el registro.
function Read-Line($st, [string]$line) {
    if ($line -match '^\s*(\d+(?:[.,]\d+)?)%\s*$') {
        $st.Pct = [double]::Parse($Matches[1].Replace(',', '.'), [Globalization.CultureInfo]::InvariantCulture)
        $st.Failed = $false; $st.Waiting = $false
        return $false
    }
    if (-not $line.Trim()) { return $false }
    if ($line -match '^\s*\d{4}/\d\d/\d\d \d\d:\d\d:\d\d .*?(\d+) \(0x[0-9A-Fa-f]{8}\)') {
        $st.Failed = $true; $st.Waiting = $true; $st.LastError = $line.Trim()
        $code = [int]$Matches[1]
        if ($code -ge 358 -and $code -le 404) { $st.Cloud = $true; $st.CloudErrors++ }
        if ($code -eq 112 -or $code -eq 39) { $st.Full = $true }
        if ($st.Multi -and $line -match '((?:[A-Za-z]:\\|\\\\).*)$') {
            $path = $Matches[1].Trim()
            if ($st.Seen.ContainsKey($path)) { $st.Done -= $st.Seen[$path]; $st.DoneFiles--; $st.Seen.Remove($path) }
        }
        return $true
    }
    if ($line -match ':\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s*$') {
        [void]$st.Rows.Add(@(1..6 | ForEach-Object { [double]$Matches[$_] }))
        return $true
    }
    if ($line -match '^(?:.*?\s)?(\d+)\t\s*((?:[A-Za-z]:\\|\\\\).*)$') {
        $size = [double]$Matches[1]; $path = $Matches[2].Trim()
        if ($st.Multi) {
            # Con varios a la vez, las lineas se mezclan: se cuenta cada archivo una sola vez
            if (-not $st.Seen.ContainsKey($path)) { $st.Seen[$path] = $size; $st.Done += $size; $st.DoneFiles++ }
            $st.Path = $path; $st.Waiting = $false
            return $true
        }
        if ($path -ne $st.Path) { Complete-File $st }
        $st.Path = $path; $st.Size = $size; $st.Pct = 0.0; $st.Failed = $false; $st.Waiting = $false
    }
    return $true
}

# ---------- Programa ----------

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

    $canAwake = $false
    try {
        Add-Type -Namespace WinRobocopy -Name Energia -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f); [System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern bool GetProcessIoCounters(System.IntPtr h, [System.Runtime.InteropServices.Out] ulong[] c);'
        $canAwake = $true
    } catch { }

    $dataDir = Join-Path $env:LOCALAPPDATA 'winrobocopy'
    [void][IO.Directory]::CreateDirectory($dataDir)
    $cfgFile = Join-Path $dataDir 'config.json'
    $logFile = Join-Path $dataDir 'registro.txt'

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="winrobocopy" Width="680" SizeToContent="Height" ResizeMode="CanMinimize"
        WindowStartupLocation="CenterScreen" Background="#F5F7FA" FontFamily="Segoe UI" FontSize="14">
  <Window.Resources>
    <Style TargetType="Button">
      <Setter Property="Padding" Value="16,7"/><Setter Property="Background" Value="White"/>
      <Setter Property="BorderBrush" Value="#B8C2CE"/>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Padding" Value="6,6"/><Setter Property="BorderBrush" Value="#B8C2CE"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>
  </Window.Resources>
  <StackPanel Margin="24,20,24,22">
    <TextBlock Text="winrobocopy" FontSize="24" FontWeight="SemiBold" Foreground="#1B2A3A"/>
    <TextBlock Text="Puedes pausar o cerrar cuando quieras: al continuar, se salta lo ya copiado."
               Foreground="#51606F" Margin="0,2,0,18" TextWrapping="Wrap"/>

    <TextBlock Text="Carpeta que quieres copiar" FontWeight="SemiBold" Margin="0,0,0,5"/>
    <DockPanel Margin="0,0,0,14">
      <Button x:Name="BtnSrc" Content="Elegir…" DockPanel.Dock="Right" Margin="8,0,0,0"/>
      <TextBox x:Name="TxtSrc"/>
    </DockPanel>

    <TextBlock Text="Dónde guardarla" FontWeight="SemiBold" Margin="0,0,0,5"/>
    <DockPanel Margin="0,0,0,8">
      <Button x:Name="BtnDst" Content="Elegir…" DockPanel.Dock="Right" Margin="8,0,0,0"/>
      <TextBox x:Name="TxtDst"/>
    </DockPanel>
    <CheckBox x:Name="ChkSub" IsChecked="True" Content="Crear ahí una carpeta con el mismo nombre"/>
    <TextBlock x:Name="LblFinal" Foreground="#51606F" Margin="0,6,0,0" TextWrapping="Wrap" MinHeight="20"/>

    <Border Background="White" BorderBrush="#DDE3EA" BorderThickness="1" CornerRadius="6" Padding="16,14" Margin="0,14,0,16">
      <StackPanel>
        <DockPanel>
          <TextBlock x:Name="LblPct" DockPanel.Dock="Right" FontWeight="SemiBold"/>
          <TextBlock x:Name="LblStatus" Text="Elige las dos carpetas y pulsa Copiar." FontWeight="SemiBold" TextWrapping="Wrap"/>
        </DockPanel>
        <ProgressBar x:Name="Bar" Height="14" Margin="0,10,0,10" Maximum="100" Foreground="#0F6CBD"/>
        <TextBlock x:Name="LblInfo" Foreground="#33414F" MinHeight="20"/>
        <TextBlock x:Name="LblFile" Foreground="#51606F" MinHeight="20" TextTrimming="CharacterEllipsis"/>
      </StackPanel>
    </Border>

    <DockPanel LastChildFill="False">
      <Button x:Name="BtnGo" Content="Copiar" Background="#0F6CBD" Foreground="White" BorderBrush="#0F6CBD" MinWidth="120" FontWeight="SemiBold"/>
      <Button x:Name="BtnPause" Content="Pausar" Margin="8,0,0,0" MinWidth="100" IsEnabled="False"/>
      <Button x:Name="BtnCheck" Content="Verificar" Margin="8,0,0,0" MinWidth="100"
              ToolTip="Comprueba, sin copiar nada, que todos los archivos están en el destino"/>
      <Button x:Name="BtnLog" Content="Ver registro" DockPanel.Dock="Right"/>
      <Button x:Name="BtnOpen" Content="Abrir destino" DockPanel.Dock="Right" Margin="0,0,8,0"/>
    </DockPanel>
  </StackPanel>
</Window>
'@
    $win = [Windows.Markup.XamlReader]::Parse($xaml)
    $ui = @{}
    foreach ($n in 'TxtSrc','BtnSrc','TxtDst','BtnDst','ChkSub','LblFinal','LblStatus','LblPct','Bar','LblInfo','LblFile','BtnGo','BtnPause','BtnCheck','BtnOpen','BtnLog') {
        $ui[$n] = $win.FindName($n)
    }

    $app = @{ Phase = 'idle'; Proc = $null; Task = $null; St = $null; Pausing = $false; Asking = $false
              Src = ''; Dst = ''; Total = 0.0; Need = 0.0; Files = 0; NeedFiles = 0
              Cloud = $false; Net = $false; Base = 0.0; BaseFiles = 0; Best = 0.0; Skip = $false; Outage = $false
              Tries = 0; Missing = 0; Until = $null; Queue = (New-Object Collections.ArrayList)
              Log = $null; Samples = (New-Object Collections.ArrayList) }
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)

    function Show-Msg([string]$text, [string]$buttons = 'OK', [string]$icon = 'Information') {
        return [Windows.MessageBox]::Show($win, $text, 'winrobocopy', $buttons, $icon)
    }

    function Set-Awake([bool]$on) {
        if (-not $canAwake) { return }
        $f = [uint32]2147483648                 # ES_CONTINUOUS
        if ($on) { $f = [uint32]2147483649 }    # + ES_SYSTEM_REQUIRED
        [void][WinRobocopy.Energia]::SetThreadExecutionState($f)
    }

    function Set-Busy([bool]$busy) {
        foreach ($n in 'TxtSrc','BtnSrc','TxtDst','BtnDst','ChkSub','BtnGo','BtnCheck') { $ui[$n].IsEnabled = -not $busy }
        $ui.BtnPause.IsEnabled = $busy
        Set-Awake $busy
    }

    function Update-Final {
        try {
            $f = Get-FinalPath (Get-CleanPath $ui.TxtSrc.Text) (Get-CleanPath $ui.TxtDst.Text) ([bool]$ui.ChkSub.IsChecked)
            if ($f) { $ui.LblFinal.Text = "Se guardará en: $f" } else { $ui.LblFinal.Text = '' }
        } catch { $ui.LblFinal.Text = '' }
    }

    function Select-Folder($box, [string]$title) {
        $d = New-Object Windows.Forms.FolderBrowserDialog
        $d.Description = $title
        $d.ShowNewFolderButton = $true
        if ($box.Text -and (Test-Path -LiteralPath $box.Text)) { $d.SelectedPath = $box.Text }
        $owner = New-Object Windows.Forms.NativeWindow
        $owner.AssignHandle((New-Object Windows.Interop.WindowInteropHelper($win)).Handle)
        try { if ($d.ShowDialog($owner) -eq 'OK') { $box.Text = $d.SelectedPath } }
        finally { $owner.ReleaseHandle(); $d.Dispose() }
    }

    function Start-Robocopy([string]$phase) {
        $opts = Get-Options $phase $app.Cloud $app.Net
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = Join-Path $env:SystemRoot 'System32\robocopy.exe'
        $psi.Arguments = (ConvertTo-Arg $app.Src) + ' ' + (ConvertTo-Arg $app.Dst) + ' ' + $opts
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        try { $psi.StandardOutputEncoding = [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) } catch { }
        $app.St = New-State
        $app.St.Multi = $opts.Contains('/MT:')
        $app.Skip = $false
        $app.Phase = $phase
        $app.Proc = [Diagnostics.Process]::Start($psi)
        $app.Task = $app.Proc.StandardOutput.ReadLineAsync()
        $timer.Start()
    }

    function Stop-All([string]$status, [string]$button) {
        $timer.Stop()
        $app.Phase = 'idle'
        if ($app.Log) { $app.Log.WriteLine("--- $status"); $app.Log.Dispose(); $app.Log = $null }
        $ui.Bar.IsIndeterminate = $false
        $ui.LblStatus.Text = $status
        $ui.LblFile.Text = ''
        $ui.BtnGo.Content = $button
        Set-Busy $false
    }

    # $phase: 'scan' (calcular y despues copiar) o 'verify' (solo comparar)
    function Start-Work([string]$phase) {
        try {
            $src = Get-CleanPath $ui.TxtSrc.Text
            $base = Get-CleanPath $ui.TxtDst.Text
        } catch { [void](Show-Msg 'Alguna de las rutas no es válida.' 'OK' 'Warning'); return }
        if (-not $src -or -not $base) { [void](Show-Msg 'Elige la carpeta que quieres copiar y dónde guardarla.'); return }
        if (-not (Test-Path -LiteralPath $src -PathType Container)) { [void](Show-Msg "No encuentro esta carpeta:`n$src" 'OK' 'Warning'); return }
        $dst = Get-FinalPath $src $base ([bool]$ui.ChkSub.IsChecked)
        if ((Test-Inside $dst $src) -or (Test-Inside $src $dst)) {
            [void](Show-Msg 'El origen y el destino no pueden ser la misma carpeta ni estar uno dentro del otro.' 'OK' 'Warning'); return
        }
        if ($phase -eq 'scan' -and (Test-OneDrive $dst)) {
            $r = Show-Msg "El destino está dentro de OneDrive, así que la copia se volvería a subir a la nube.`n`n¿Quieres continuar?" 'YesNo' 'Warning'
            if ($r -ne 'Yes') { return }
        }
        $app.Src = $src; $app.Dst = $dst; $app.Pausing = $false
        $app.Cloud = Test-OneDrive $src; $app.Net = Test-Network $dst
        $app.Base = 0.0; $app.BaseFiles = 0; $app.Best = 0.0; $app.Tries = 0; $app.Outage = $false
        $app.Queue.Clear(); $app.Samples.Clear()
        @{ src = $src; dst = $base; sub = [bool]$ui.ChkSub.IsChecked } | ConvertTo-Json | Set-Content -LiteralPath $cfgFile -Encoding UTF8
        $app.Log = New-Object IO.StreamWriter($logFile, $false, (New-Object Text.UTF8Encoding($true)))
        $app.Log.WriteLine("Inicio: $(Get-Date)`r`nOrigen: $src`r`nDestino: $dst`r`n")
        if ($phase -eq 'verify') { $app.Log.WriteLine("Verificación. Archivos que faltan en el destino o son distintos:") }
        Set-Busy $true
        $ui.LblStatus.Text = 'Calculando lo que falta por copiar…'
        if ($phase -eq 'verify') { $ui.LblStatus.Text = 'Comparando el origen con el destino…' }
        $ui.LblPct.Text = ''; $ui.LblInfo.Text = ''; $ui.LblFile.Text = ''
        $ui.Bar.IsIndeterminate = $true
        Start-Robocopy $phase
    }

    function Test-Space {
        $msg = @()
        $dd = Get-Drive $app.Dst
        $need = @{}
        if ($dd) { $need[$dd.Name] = $app.Need }
        # OneDrive descarga primero cada archivo en el disco de origen
        if ($app.Cloud) {
            $sd = Get-Drive $app.Src
            if ($sd) { $need[$sd.Name] = [double]$need[$sd.Name] + $app.Need }
        }
        foreach ($k in $need.Keys) {
            $free = (Get-Drive $k).AvailableFreeSpace
            if ($free -lt $need[$k]) { $msg += "El disco $k tiene $(Format-Size $free) libres y podrían hacer falta hasta $(Format-Size $need[$k])." }
        }
        if ($dd -and $dd.DriveFormat -eq 'FAT32') { $msg += "El disco $($dd.Name) usa FAT32 y no admite archivos de más de 4 GB." }
        if (-not $msg) { return $true }
        return ((Show-Msg (($msg -join "`n`n") + "`n`n¿Quieres continuar de todas formas?") 'YesNo' 'Warning') -eq 'Yes')
    }

    function Update-Progress {
        $st = $app.St
        $cur = $st.Done
        if (-not $st.Multi -and -not $st.Failed) { $cur += $st.Size * $st.Pct / 100 }
        # Lo que robocopy ha escrito de verdad: avanza tambien a mitad de los archivos grandes
        try {
            $io = New-Object 'uint64[]' 6
            if ([WinRobocopy.Energia]::GetProcessIoCounters($app.Proc.Handle, $io)) { $cur = [math]::Max($cur, [double]$io[4]) }
        } catch { }
        $cur = [math]::Min($app.Base + $cur, $app.Need)
        if ($cur -gt $app.Best) { $app.Best = $cur; $st.CloudErrors = 0 }
        $cur = $app.Best
        $pct = 99.9
        if ($app.Total -gt 0) { $pct = [math]::Min(99.9, 100 * ($app.Total - $app.Need + $cur) / $app.Total) }
        $ui.Bar.Value = $pct
        $ui.LblPct.Text = '{0:N1} %' -f ([math]::Floor($pct * 10) / 10)

        $now = Get-Date
        [void]$app.Samples.Add(@($now, $cur))
        while ($app.Samples.Count -gt 2 -and ($now - $app.Samples[0][0]).TotalSeconds -gt 60) { $app.Samples.RemoveAt(0) }
        $n = [math]::Min($app.Files, $app.Files - $app.NeedFiles + $app.BaseFiles + $st.DoneFiles)
        $info = '{0} de {1}  ·  {2:N0} de {3:N0} archivos' -f (Format-Size ($app.Total - $app.Need + $cur)), (Format-Size $app.Total), $n, $app.Files
        $secs = ($now - $app.Samples[0][0]).TotalSeconds
        $rate = 0
        if ($secs -ge 5) { $rate = ($cur - $app.Samples[0][1]) / $secs }
        if ($rate -gt 0) { $info += '  ·  {0}/s  ·  quedan {1}' -f (Format-Size $rate), (Format-Time (($app.Need - $cur) / $rate)) }
        $ui.LblInfo.Text = $info

        if ($st.CloudErrors -gt 0) { $ui.LblStatus.Text = 'OneDrive no responde: comprueba que está abierto y con conexión.' }
        elseif ($app.Phase -eq 'large') { $ui.LblStatus.Text = 'Copiando los archivos grandes…' }
        else { $ui.LblStatus.Text = 'Copiando varios archivos a la vez…' }
        $ui.LblFile.Text = ''
        if ($st.Path) { $ui.LblFile.Text = [IO.Path]::GetFileName($st.Path) + '  (' + (Format-Size ([math]::Max($st.Size, [double]$st.Seen[$st.Path]))) + ')' }

        # Sin espacio o sin conexion no tiene sentido probar archivo por archivo
        if (($st.Full -or $st.CloudErrors -ge 20) -and -not $app.Skip) {
            $app.Skip = $true; $app.Queue.Clear()
            try { $app.Proc.Kill() } catch { }
        }
    }

    function Start-Next {
        $next = [string]$app.Queue[0]
        $app.Queue.RemoveAt(0)
        if ($next -eq 'check') { $ui.LblStatus.Text = 'Comprobando que está todo…'; $ui.LblFile.Text = '' }
        Start-Robocopy $next
    }

    function Start-Round {
        $app.Queue.Clear(); $app.Outage = $false
        $app.Queue.AddRange(@('small', 'large', 'check'))
        Start-Next
    }

    function Complete-Phase {
        $timer.Stop()
        $app.Proc.WaitForExit()
        $code = $app.Proc.ExitCode
        $app.Proc.Dispose(); $app.Proc = $null
        $st = $app.St
        if ($app.Pausing) {
            if ($app.Phase -eq 'verify') { Stop-All 'Verificación cancelada.' 'Copiar' }
            else { Stop-All 'En pausa. Pulsa Continuar cuando quieras.' 'Continuar' }
            return
        }
        if (-not $app.Skip -and ($code -ge 16 -or $code -lt 0 -or $st.Rows.Count -lt 3)) {
            if ($app.Phase -eq 'verify') { Stop-All 'No se ha podido verificar la copia.' 'Copiar' }
            else { Stop-All 'No se ha podido hacer la copia.' 'Continuar' }
            $detail = $st.LastError
            if (-not $detail) { $detail = 'Mira los detalles en «Ver registro».' }
            [void](Show-Msg "Robocopy se ha detenido (código $code).`n`n$detail" 'OK' 'Error')
            return
        }
        if ($app.Phase -eq 'small' -or $app.Phase -eq 'large') {
            if ($st.Cloud) { $app.Outage = $true }
            if ($st.Full) {
                Stop-All 'No queda espacio en el disco.' 'Continuar'
                [void](Show-Msg "Se ha llenado el disco de destino$(if ($app.Cloud) { ' o el disco donde OneDrive descarga los archivos' }).`n`nLibera espacio y pulsa Continuar: seguirá con lo que falta." 'OK' 'Warning')
                return
            }
            if ($st.Rows.Count -ge 3) { $app.Base += $st.Rows[2][1]; $app.BaseFiles += $st.Rows[1][1] }
            else { Complete-File $st; $app.Base += $st.Done; $app.BaseFiles += $st.DoneFiles }
            if ($app.Queue.Count -eq 0) { [void]$app.Queue.Add('check') }
            Start-Next
            return
        }
        # Columnas de cada fila: total, copiado, omitido, no coincide, error, extras
        $files = $st.Rows[1]; $bytes = $st.Rows[2]
        if ($app.Phase -eq 'scan') {
            $app.Files = $files[0]; $app.NeedFiles = $files[1]
            $app.Total = $bytes[0]; $app.Need = $bytes[1]
            $ui.Bar.IsIndeterminate = $false
            if (-not (Test-Space)) { Stop-All 'Copia cancelada. No se ha copiado nada nuevo.' 'Copiar'; return }
            $app.Missing = $app.NeedFiles
            Start-Round
            return
        }
        $ok = [math]::Max($files[0] - $files[1] - $files[3] - $files[4], 0)
        if ($app.Phase -eq 'check') {
            $left = $files[0] - $ok + $st.Rows[0][4]
            if ($left -eq 0) {
                Stop-All 'Copia completa y verificada.' 'Copiar'
                $ui.Bar.Value = 100; $ui.LblPct.Text = '100 %'
                $ui.LblInfo.Text = '{0:N0} archivos en total ({1})  ·  {2:N0} copiados ahora' -f $files[0], (Format-Size $bytes[0]), $app.NeedFiles
                $ui.LblFile.Text = 'Coinciden en nombre, tamaño y fecha.'
                return
            }
            # Reintenta lo que falta; con cortes de conexion insiste mas tiempo
            if ($left -lt $app.Missing) { $app.Tries = 0 }
            $app.Missing = $left; $app.Tries++
            $max = 3; $wait = 10
            if ($app.Outage) { $max = 20; $wait = [math]::Min(300, 30 * $app.Tries) }
            if ($app.Tries -gt $max) {
                Stop-All ('Ha terminado. Archivos que faltan: {0:N0}' -f $left) 'Copiar faltantes'
                $ui.LblInfo.Text = '{0:N0} de {1:N0} archivos están en el destino' -f $ok, $files[0]
                $ui.LblFile.Text = 'Pulsa «Copiar faltantes» para reintentarlo. La lista está en «Ver registro».'
                return
            }
            $app.Until = (Get-Date).AddSeconds($wait); $app.Phase = 'wait'
            $timer.Start()
            return
        }
        if ($app.Phase -eq 'verify') {
            $unread = $files[4] + $st.Rows[0][4]
            $pct = 100.0
            if ($files[0] -gt 0) { $pct = [math]::Floor(1000 * $ok / $files[0]) / 10 }
            $info = '{0:N0} de {1:N0} archivos están en el destino' -f $ok, $files[0]
            if ($unread -gt 0 -or $code -ge 8) {
                Stop-All ('No se han podido leer {0:N0} elementos: la verificación no es completa.' -f [math]::Max($unread, 1)) 'Continuar'
                $detail = 'Mira cuáles son en «Ver registro».'
            } elseif ($ok -lt $files[0]) {
                Stop-All ('Archivos que faltan o son distintos: {0:N0}' -f ($files[0] - $ok)) 'Copiar faltantes'
                $detail = 'Pulsa «Copiar faltantes» para copiar solo esos. La lista está en «Ver registro».'
            } elseif ($files[0] -eq 0) {
                Stop-All 'La carpeta de origen no tiene archivos.' 'Copiar'
                $detail = ''
            } else {
                Stop-All 'Verificado: están todos los archivos.' 'Copiar'
                $info = '{0:N0} archivos ({1}) en el origen y en el destino' -f $files[0], (Format-Size $bytes[0])
                $detail = 'Coinciden en nombre, tamaño y fecha.'
            }
            $ui.Bar.Value = $pct; $ui.LblPct.Text = '{0:N1} %' -f $pct
            $ui.LblInfo.Text = $info; $ui.LblFile.Text = $detail
            return
        }
    }

    $timer.Add_Tick({
        try {
            if ($app.Phase -eq 'wait') {
                $s = [math]::Ceiling(($app.Until - (Get-Date)).TotalSeconds)
                if ($s -le 0) { $app.Samples.Clear(); Start-Round; return }
                $ui.LblStatus.Text = 'Archivos que faltan: {0:N0}. Reintento en {1:N0} s…' -f $app.Missing, $s
                if ($app.Outage) { $ui.LblFile.Text = 'OneDrive no responde: comprueba que está abierto y con conexión.' }
                else { $ui.LblFile.Text = 'Puede que estén abiertos en otro programa.' }
                return
            }
            $until = (Get-Date).AddMilliseconds(120)
            while ($app.Task.IsCompleted) {
                $line = $app.Task.Result
                if ($null -eq $line) { Complete-Phase; return }
                if ((Read-Line $app.St $line) -and $app.Log) { $app.Log.WriteLine($line.Trim()) }
                $app.Task = $app.Proc.StandardOutput.ReadLineAsync()
                if ((Get-Date) -gt $until) { break }
            }
            if ($app.Log) { $app.Log.Flush() }
            if (($app.Phase -eq 'small' -or $app.Phase -eq 'large') -and -not $app.Pausing) { Update-Progress }
        } catch {
            $err = $_
            if ($app.Proc) { try { $app.Proc.Kill() } catch { } }
            Stop-All 'Se ha detenido por un error.' 'Continuar'
            [void](Show-Msg "$err" 'OK' 'Error')
        }
    })

    function Suspend-Copy {
        $app.Pausing = $true
        $ui.BtnPause.IsEnabled = $false
        if ($app.Phase -eq 'wait') { Stop-All 'En pausa. Pulsa Continuar cuando quieras.' 'Continuar'; return }
        $ui.LblStatus.Text = 'Pausando…'
        try { $app.Proc.Kill() } catch { }
    }

    $ui.BtnSrc.Add_Click({ Select-Folder $ui.TxtSrc 'Carpeta que quieres copiar' })
    $ui.BtnDst.Add_Click({ Select-Folder $ui.TxtDst 'Dónde quieres guardar la copia' })
    $reset = { Update-Final; if ($app.Phase -eq 'idle') { $ui.BtnGo.Content = 'Copiar' } }
    $ui.TxtSrc.Add_TextChanged($reset)
    $ui.TxtDst.Add_TextChanged($reset)
    $ui.ChkSub.Add_Click($reset)
    $ui.BtnGo.Add_Click({
        try { Start-Work 'scan' } catch { $err = $_; Stop-All 'No se ha podido empezar.' 'Copiar'; [void](Show-Msg "$err" 'OK' 'Error') }
    })
    $ui.BtnCheck.Add_Click({
        try { Start-Work 'verify' } catch { $err = $_; Stop-All 'No se ha podido verificar.' 'Copiar'; [void](Show-Msg "$err" 'OK' 'Error') }
    })
    $ui.BtnPause.Add_Click({ Suspend-Copy })
    $ui.BtnLog.Add_Click({
        if (Test-Path -LiteralPath $logFile) { Start-Process notepad.exe -ArgumentList (ConvertTo-Arg $logFile) }
        else { [void](Show-Msg 'Todavía no hay ningún registro.') }
    })
    $ui.BtnOpen.Add_Click({
        $f = ''
        try { $f = Get-FinalPath (Get-CleanPath $ui.TxtSrc.Text) (Get-CleanPath $ui.TxtDst.Text) ([bool]$ui.ChkSub.IsChecked) } catch { }
        if ($f -and (Test-Path -LiteralPath $f)) { Start-Process explorer.exe -ArgumentList (ConvertTo-Arg $f) }
        else { [void](Show-Msg 'La carpeta de destino todavía no existe.') }
    })
    $win.Add_Closing({
        param($s, $e)
        if ($app.Phase -eq 'idle') { return }
        $e.Cancel = $true
        if ($app.Asking) { return }
        $app.Asking = $true
        $timer.Stop()
        $r = 'Yes'   # una verificacion se puede cortar sin preguntar
        try { if ($app.Phase -ne 'verify') { $r = Show-Msg "La copia está en marcha. Si cierras, podrás continuar otro día donde la dejaste.`n`n¿Quieres pausarla y cerrar?" 'YesNo' 'Question' } }
        finally { $app.Asking = $false }
        if ($r -ne 'Yes') { $timer.Start(); return }
        if ($app.Phase -ne 'idle') {
            $app.Pausing = $true
            if ($app.Proc) { try { $app.Proc.Kill(); [void]$app.Proc.WaitForExit(5000) } catch { } }
            Stop-All 'En pausa.' 'Continuar'
        }
        $e.Cancel = $false
    })

    if (Test-Path -LiteralPath $cfgFile) {
        try {
            $c = Get-Content -LiteralPath $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $ui.ChkSub.IsChecked = [bool]$c.sub; $ui.TxtSrc.Text = $c.src; $ui.TxtDst.Text = $c.dst
        } catch { }
    } elseif ($env:OneDrive) { $ui.TxtSrc.Text = $env:OneDrive }

    [void]$win.ShowDialog()
}
catch {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show("No se ha podido abrir la ventana.`n`n$_", 'winrobocopy')
    } catch { }
}
