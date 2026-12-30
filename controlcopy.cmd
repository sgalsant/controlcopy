@echo off
rem  ControlCopy: ventana para copiar carpetas con robocopy (incluido en Windows)
rem  o directamente desde la nube de OneDrive con rclone (se descarga solo si lo usas).
rem  Doble clic para abrirla. No borra archivos.
set "CONTROLCOPY_SELF=%~f0"
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -Command "$t=[IO.File]::ReadAllText($env:CONTROLCOPY_SELF); Invoke-Expression $t.Substring($t.LastIndexOf('#=INICIO=#'))"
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

# Carpeta de la nube: "Fotos/2024". Vacio = todo OneDrive.
function Get-CloudPath([string]$p) { return $p.Trim().Trim('"').Replace('\', '/').Trim('/').Trim() }

# Interpreta una linea del registro JSON de rclone. Devuelve el texto para el registro, o $null.
function Read-CloudLine($st, [string]$line) {
    if (-not $line.Trim() -or $line -match '^\S+ \S+ DEBUG ') { return $null }
    # Del nivel debug solo interesa saber si OneDrive esta limitando las peticiones
    if ($line.Contains('"level":"debug"')) {
        if (-not ($line -match 'Too many requests\. Trying again in (\d+) seconds')) { return $null }
        $now = Get-Date
        $wait = [int]$Matches[1]
        $new = $now -gt $st.Slow
        if ($now.AddSeconds($wait) -gt $st.Slow) { $st.Slow = $now.AddSeconds($wait + 15) }
        if ($new) { return "aviso: OneDrive limita las peticiones; espera $wait s" }
        return $null
    }
    try { $j = ConvertFrom-Json $line } catch { return $line.Trim() }
    if ($j.stats) { $st.Stats = $j.stats; return $null }
    $text = [string]$j.msg
    if ($text -like 'Checks finished*') { $st.Checked = $true }
    if ($text -match '^(\d+) hashes could not be checked') { $st.NoHash = [int]$Matches[1] }
    if ($j.objectType -notlike '*.Fs' -and $j.object) { $text = "$($j.object): $text" }
    if ($j.level -eq 'error' -or $j.level -eq 'critical') {
        $st.LastError = $text
        if ($text -match 'not enough space|no space left|remaining disk space') { $st.Full = $true }
        if ($text -match "invalid_grant|couldn't fetch token|empty token|InvalidAuthenticationToken|token expired") { $st.Auth = $true }
        if ($text -match 'Too Many Requests|activityLimitReached|serviceNotAvailable|error 50[0234]\b|HTTP error (429|50[0234])|Service Unavailable|Bad Gateway') { $st.Busy = $true }
        if ($text -match 'dial tcp|no such host|timeout|connection (was|reset|refused)|forcibly closed|unreachable|TLS handshake|unexpected EOF') { $st.Net = $true }
    }
    return "$($j.level): $text"
}

function Test-PortReserved([string]$err) { return ($err -match '53682' -and $err -match 'forbidden|permission') }

# Orden que aparta el puerto de rclone. winnat (red de Hyper-V, WSL y Docker) solo se reinicia si estaba en marcha.
function Get-PortFix([bool]$winnat) {
    $sys = '%SystemRoot%\System32\'
    $fix = $sys + 'netsh.exe int ipv4 add excludedportrange protocol=tcp startport=53682 numberofports=1'
    if ($winnat) { $fix = "${sys}net.exe stop winnat <nul & $fix & ${sys}net.exe start winnat <nul" }
    return '/d /c "' + $fix + '"'
}

function Test-PortFree {
    $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 53682)
    try { $l.Start(); return $true } catch { return $false } finally { $l.Stop() }
}

# Explica por que ha fallado el inicio de sesion. rclone siempre usa el puerto 53682.
function Get-ConnectHelp([string]$err) {
    if (Test-PortReserved $err) {
        return @"
Windows tiene reservado el puerto 53682, que hace falta para iniciar sesión. Suele pasar con Hyper-V, WSL o Docker.

Para liberarlo a mano, cierra las máquinas virtuales, abre «Símbolo del sistema» como administrador y ejecuta estas tres líneas:

net stop winnat
netsh int ipv4 add excludedportrange protocol=tcp startport=53682 numberofports=1
net start winnat

Después vuelve a pulsar Conectar. Si no funciona, reinicia el ordenador y repítelo. (Pulsa Ctrl+C para copiar este mensaje.)
"@
    }
    if ($err -match '53682') {
        return "Otro programa está usando el puerto 53682, que hace falta para iniciar sesión. Puede ser otro inicio de sesión de rclone sin terminar.`n`nReinicia el ordenador y vuelve a intentarlo.`n`n$err"
    }
    return "No se ha completado el inicio de sesión.`n`nSi es una cuenta de trabajo o de estudios, puede que el administrador tenga que autorizar rclone.`n`n$err"
}

# Resume el resultado de "rclone check --combined"
function Read-Combined([string]$file) {
    $c = @{ Same = 0; Missing = 0; Different = 0; Unread = 0; Live = 0; List = (New-Object Collections.ArrayList) }
    if (-not (Test-Path -LiteralPath $file)) { return $c }
    foreach ($l in [IO.File]::ReadLines($file)) {
        if ($l.Length -lt 3) { continue }
        $name = $l.Substring(2)
        switch ($l[0]) {
            '=' { $c.Same++ }
            '+' { $c.Missing++; [void]$c.List.Add("Falta: $name") }
            '!' { $c.Unread++; [void]$c.List.Add("No se ha podido leer: $name") }
            '*' {
                # OneDrive anuncia la foto con su video, pero solo entrega la foto
                if ($name -like '*.heic') { $c.Live++; [void]$c.List.Add("Foto de iPhone, no se puede comparar: $name") }
                else { $c.Different++; [void]$c.List.Add("Distinto: $name") }
            }
        }
    }
    return $c
}

# ---------- Descarga de archivos grandes que se puede retomar ----------

$bigCode = @'
using System;
using System.Collections.Generic;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

namespace ControlCopy {
    // Descarga los archivos grandes con "rclone cat --offset" para poder retomarlos a medias.
    // Lo descargado se guarda como "nombre.xxxxxxxx.parcial" y solo recibe su nombre cuando el contenido coincide con el de la nube.
    public class Grandes {
        class Item { public string Path; public long Size; public DateTime Time; public string Hash; }

        public string Exe, Conf, Scopes, Src, Dst, Min;
        public string[] Filters = new string[0];
        public string[] Redo = new string[0];       // hay que bajarlos otra vez aunque parezcan iguales
        public int Workers = 8, RetrySeconds = 30;

        public long Need, Done;
        public int Files, DoneFiles, Failed;
        public volatile bool Listed, Finished, Auth, Full, Waiting;
        public volatile string LastError = "";
        public ConcurrentQueue<string> Log = new ConcurrentQueue<string>();
        long slow;
        public DateTime Slow { get { return new DateTime(Interlocked.Read(ref slow)); } }

        volatile bool stop;
        int active;
        readonly object gate = new object();
        readonly List<Process> procs = new List<Process>();
        readonly SortedDictionary<int, string> now = new SortedDictionary<int, string>();
        readonly ConcurrentQueue<Item> queue = new ConcurrentQueue<Item>();
        readonly List<Thread> threads = new List<Thread>();

        public string[] Names { get { lock (gate) { string[] r = new string[now.Count]; now.Values.CopyTo(r, 0); return r; } } }

        public void Start() { Run(Main); }

        void Run(ThreadStart f) { Thread t = new Thread(f); t.IsBackground = true; lock (gate) threads.Add(t); t.Start(); }

        // Corta las descargas y espera a que lo recibido quede guardado
        public void Stop() {
            stop = true;
            Process[] p; Thread[] t;
            lock (gate) { p = procs.ToArray(); t = threads.ToArray(); }
            foreach (Process x in p) Kill(x);
            DateTime end = DateTime.UtcNow.AddSeconds(5);
            foreach (Thread x in t) { double ms = (end - DateTime.UtcNow).TotalMilliseconds; if (ms > 0) x.Join((int)ms); }
            Clean();
        }

        static void Kill(Process p) { try { if (!p.HasExited) p.Kill(); } catch { } }

        // Cada descarga usa su copia de la sesion: varias a la vez no pueden escribir en la misma
        string SlotConf(int slot) { return Conf + "." + slot; }
        void Clean() { for (int i = 0; i <= Workers; i++) try { File.Delete(SlotConf(i)); } catch { } }

        void Pause(int seconds) {
            Waiting = true;
            for (int i = 0; i < seconds * 10 && !stop; i++) Thread.Sleep(100);
            Waiting = false;
        }

        void Main() {
            try {
                List<Item> list = null;
                for (int n = 1; list == null && !stop && !Auth; n++) {
                    list = List();
                    if (list == null && !stop && !Auth) { if (n > 20) { Failed++; break; } Pause(Math.Min(300, RetrySeconds * n)); }
                }
                if (list != null && !stop) {
                    Dictionary<string, bool> redo = new Dictionary<string, bool>();
                    foreach (string r in Redo) redo[r] = true;
                    list.Sort(delegate(Item a, Item b) { return b.Size.CompareTo(a.Size); });
                    foreach (Item f in list) {
                        try { if (!redo.ContainsKey(f.Path) && Same(f)) continue; } catch { }
                        long have = 0;
                        try { FileInfo p = new FileInfo(Part(f)); if (p.Exists && p.Length <= f.Size) have = p.Length; } catch { }
                        Need += f.Size - have; Files++;
                        queue.Enqueue(f);
                    }
                }
                Listed = true;
                active = Workers;
                for (int i = 0; i < Workers; i++) { int slot = i; Run(delegate { Work(slot); }); }
            } catch (Exception e) { Fail(null, e.Message); Listed = true; Finished = true; }
        }

        void Work(int slot) {
            try {
                Item f;
                while (!stop && !Auth && !Full && queue.TryDequeue(out f)) {
                    lock (gate) now[slot] = Path.GetFileName(f.Path);
                    try { One(f, slot); }
                    catch (Exception e) { if (stop || Full || Auth) Fail(f, e.Message); else Plain(f, slot, e.Message); }
                    lock (gate) now.Remove(slot);
                }
            } finally {
                if (Interlocked.Decrement(ref active) == 0) { if (!stop) Clean(); Finished = true; }
            }
        }

        // Rutas o nombres demasiado largos para guardar el archivo a medias: lo copia rclone de una vez
        void Plain(Item f, int slot, string why) {
            Log.Enqueue("aviso: " + f.Path + ": se copia sin poder retomarlo (" + why + ")");
            StringBuilder err = new StringBuilder();
            Process p = Launch("copy " + Arg("onedrive:" + Src) + " " + Arg(Dst) + " --files-from-raw - --no-traverse --inplace --retries 1 --modify-window 2s --checksum", slot, f.Path + "\n", err);
            if (p == null) return;
            p.StandardOutput.ReadToEnd();
            if (End(p, err) != 0) { if (!stop) Fail(f, err.ToString()); return; }
            Interlocked.Add(ref Done, f.Size); Interlocked.Increment(ref DoneFiles);
            Log.Enqueue("info: " + f.Path + ": copiado y comprobado");
        }

        void Fail(Item f, string why) {
            Interlocked.Increment(ref Failed);
            LastError = (f == null ? "" : f.Path + ": ") + why;
            Log.Enqueue("error: " + LastError);
        }

        static string Local(string dst, string path) {
            // Mismos sustitutos que usa rclone para los caracteres que Windows no admite
            StringBuilder b = new StringBuilder();
            foreach (char c in path) b.Append("\"*:<>?\\|".IndexOf(c) >= 0 ? (char)(c + 0xFEE0) : c == '/' ? Path.DirectorySeparatorChar : c);
            return Path.Combine(dst, b.ToString());
        }

        string Final(Item f) { return Long(Local(Dst, f.Path)); }

        static string Long(string p) {
            if (p.Length < 230 || Path.DirectorySeparatorChar != '\\' || p.StartsWith("\\\\?\\")) return p;
            return p.StartsWith("\\\\") ? "\\\\?\\UNC\\" + p.Substring(2) : "\\\\?\\" + p;
        }

        // El nombre depende de la version del archivo: si cambia en la nube, no se mezcla con lo descargado antes
        string Part(Item f) {
            uint h = 2166136261;
            foreach (char c in f.Size + "|" + f.Time.Ticks + "|" + f.Hash) h = unchecked((h ^ c) * 16777619);
            return Final(f) + "." + h.ToString("x8") + ".parcial";
        }

        bool Same(Item f) {
            FileInfo i = new FileInfo(Final(f));
            return i.Exists && i.Length == f.Size && Math.Abs((i.LastWriteTimeUtc - f.Time).TotalSeconds) <= 2;
        }

        static string Arg(string s) {
            return "\"" + Regex.Replace(Regex.Replace(s, "(\\\\*)\"", "$1$1\\\""), "(\\\\+)$", "$1$1") + "\"";
        }

        Process Launch(string args, int slot, string input, StringBuilder err) {
            if (File.Exists(Conf)) File.Copy(Conf, SlotConf(slot), true);
            ProcessStartInfo s = new ProcessStartInfo(Exe, args + " --use-json-log --log-level DEBUG --stats 0 --timeout 30s --low-level-retries 10");
            s.UseShellExecute = false; s.CreateNoWindow = true;
            s.RedirectStandardOutput = true; s.RedirectStandardError = true; s.RedirectStandardInput = true;
            s.StandardOutputEncoding = Encoding.UTF8; s.StandardErrorEncoding = Encoding.UTF8;
            s.EnvironmentVariables["RCLONE_CONFIG"] = SlotConf(slot);
            s.EnvironmentVariables["RCLONE_ONEDRIVE_ACCESS_SCOPES"] = Scopes;
            Process p = new Process(); p.StartInfo = s;
            p.ErrorDataReceived += delegate(object o, DataReceivedEventArgs e) {
                if (e.Data == null) return;
                Match m = Regex.Match(e.Data, "Too many requests\\. Trying again in (\\d+) seconds");
                if (m.Success) {
                    long t = DateTime.Now.AddSeconds(int.Parse(m.Groups[1].Value) + 15).Ticks;
                    if (t > Interlocked.Read(ref slow)) Interlocked.Exchange(ref slow, t);
                }
                if (Regex.IsMatch(e.Data, "\"level\":\"(error|critical)\"")) lock (err) { err.Length = 0; Match k = Regex.Match(e.Data, "\"msg\":\"((?:[^\"\\\\]|\\\\.)*)\""); err.Append(k.Success ? Regex.Unescape(k.Groups[1].Value) : e.Data); }
            };
            lock (gate) { if (stop) return null; p.Start(); procs.Add(p); }
            p.BeginErrorReadLine();
            try {
                if (input != null) { byte[] b = new UTF8Encoding(false).GetBytes(input); p.StandardInput.BaseStream.Write(b, 0, b.Length); }
                if (!args.StartsWith("hashsum")) p.StandardInput.Close();
            } catch (IOException) { }
            return p;
        }

        int End(Process p, StringBuilder err) {
            p.WaitForExit();
            int code = p.ExitCode;
            lock (gate) procs.Remove(p);
            p.Dispose();
            string e; lock (err) e = err.ToString();
            if (code != 0 && !stop && Regex.IsMatch(e, "invalid_grant|couldn't fetch token|empty token|InvalidAuthenticationToken|token expired")) Auth = true;
            return code;
        }

        List<Item> List() {
            StringBuilder a = new StringBuilder("lsf " + Arg("onedrive:" + Src) + " -R --files-only --format sthp --separator \"|\" --hash quickxor --time-format RFC3339 --checkers 8 --retries 1");
            foreach (string x in Filters) a.Append(" --filter " + Arg(x));
            a.Append(" --min-size " + Min);
            StringBuilder err = new StringBuilder();
            Process p = Launch(a.ToString(), 0, null, err);
            if (p == null) return null;
            List<Item> r = new List<Item>(); string l;
            while ((l = p.StandardOutput.ReadLine()) != null) {
                string[] c = l.Split(new char[] { '|' }, 4);
                if (c.Length < 4) continue;
                Item f = new Item(); f.Size = long.Parse(c[0], CultureInfo.InvariantCulture); f.Path = c[3];
                f.Time = DateTimeOffset.Parse(c[1], CultureInfo.InvariantCulture).UtcDateTime;
                f.Hash = Regex.IsMatch(c[2], "^[0-9a-f]{8,}$") ? c[2] : "";
                r.Add(f);
            }
            int code = End(p, err);
            if (code == 0) return r;
            if (code == 3) return new List<Item>();     // la carpeta no existe: ya lo dice la copia principal
            if (!stop) { LastError = err.ToString(); Log.Enqueue("error: " + LastError); }
            return null;
        }

        void One(Item f, int slot) {
            string final = Final(f), part = Part(f);
            Directory.CreateDirectory(Path.GetDirectoryName(final));
            // Restos de versiones anteriores de este mismo archivo
            foreach (string old in Directory.GetFiles(Path.GetDirectoryName(final), "*.parcial"))
                if (old != part && old.Length == part.Length && old.StartsWith(final + ".") && Regex.IsMatch(old, "\\.[0-9a-f]{8}\\.parcial$")) File.Delete(old);
            int tries = 0, wrong = 0;
            while (!stop) {
                long have = File.Exists(part) ? new FileInfo(part).Length : 0;
                if (have > f.Size) { File.Delete(part); have = 0; }
                if (have < f.Size) {
                    if (have > 0) Log.Enqueue("info: " + f.Path + ": retomado en " + (have / 1048576) + " MB de " + (f.Size / 1048576) + " MB");
                    string why = Fetch(f, part, have, slot);
                    if (stop) return;
                    if (Auth || Full) { Fail(f, why); return; }
                    long got = new FileInfo(part).Length;
                    if (got < f.Size) {
                        if (got > have) tries = 0;
                        tries++;
                        LastError = f.Path + ": " + why;
                        Log.Enqueue("aviso: " + LastError);
                        if (tries > 20) { Fail(f, why); return; }
                        if (tries > 3 && Regex.IsMatch(why, "^$|itemNotFound|not found|accessDenied|malware")) { Fail(f, why); return; }
                        Pause(got > have ? 2 : Math.Min(300, RetrySeconds * tries));
                    }
                    continue;
                }
                if (f.Hash != "") {
                    string h = HashOf(part, slot);
                    if (stop) return;
                    if (h == null) { Fail(f, "no se ha podido comprobar el contenido"); return; }
                    if (h != f.Hash) {
                        File.Delete(part);
                        Log.Enqueue("aviso: " + f.Path + ": el contenido no coincide; se descarga otra vez");
                        if (++wrong > 1) { Fail(f, "el contenido no coincide con el de la nube"); return; }
                        Interlocked.Add(ref Need, f.Size);
                        continue;
                    }
                }
                File.SetLastWriteTimeUtc(part, f.Time);
                if (File.Exists(final)) File.Delete(final);
                File.Move(part, final);
                Interlocked.Increment(ref DoneFiles);
                Log.Enqueue("info: " + f.Path + ": copiado y comprobado");
                return;
            }
        }

        string Fetch(Item f, string part, long from, int slot) {
            StringBuilder err = new StringBuilder();
            string disk = null;
            using (FileStream o = new FileStream(part, FileMode.Append, FileAccess.Write, FileShare.Read, 1 << 16)) {
                Process p = Launch("cat " + Arg("onedrive:" + Src) + " --files-from-raw - --no-traverse --retries 1 --offset " + from, slot, f.Path + "\n", err);
                if (p == null) return "";
                byte[] b = new byte[1 << 18]; int n;
                Stream s = p.StandardOutput.BaseStream;
                long left = f.Size - from;
                try {
                    while (left > 0 && (n = s.Read(b, 0, (int)Math.Min(b.Length, left))) > 0) {
                        try { o.Write(b, 0, n); }
                        catch (IOException e) {
                            int c = e.HResult & 0xFFFF;
                            if (c == 112 || c == 39 || c == 28) Full = true;
                            disk = e.Message; break;
                        }
                        left -= n; Interlocked.Add(ref Done, n);
                    }
                } catch (IOException) { }
                Kill(p);
                End(p, err);
            }
            if (disk != null) return disk;
            lock (err) return err.ToString();
        }

        string HashOf(string file, int slot) {
            StringBuilder err = new StringBuilder();
            // El contenido va por la entrada: asi no importa como sea el nombre del archivo
            Process p = Launch("hashsum quickxor -", slot, null, err);
            if (p == null) return null;
            try {
                using (FileStream i = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16))
                using (Stream o = p.StandardInput.BaseStream) i.CopyTo(o, 1 << 18);
            } catch (IOException) { }
            string t = p.StandardOutput.ReadToEnd();
            End(p, err);
            Match m = Regex.Match(t, "^\\\\?([0-9a-f]{8,})\\s");
            return m.Success ? m.Groups[1].Value : null;
        }
    }
}
'@

# ---------- Programa ----------

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

    $canAwake = $false
    try {
        Add-Type -Namespace ControlCopy -Name Energia -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f); [System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern bool GetProcessIoCounters(System.IntPtr h, [System.Runtime.InteropServices.Out] ulong[] c);
            // Siguiente linea util de rclone. Escribe varias por archivo y leerlas todas desde PowerShell lo frenaria.
            public static System.Threading.Tasks.Task<string> Next(System.IO.TextReader r) {
                return System.Threading.Tasks.Task.Run(() => {
                    string l;
                    while ((l = r.ReadLine()) != null) {
                        bool debug = l.StartsWith("{") ? l.Contains("\"level\":\"debug\"") : l.Contains(" DEBUG ");
                        if (!debug || l.Contains("Too many requests. Trying")) return l;
                    }
                    return null;
                });
            }'
        $canAwake = $true
    } catch { }

    $dataDir = Join-Path $env:LOCALAPPDATA 'ControlCopy'
    # Conserva la configuracion y la sesion de cuando se llamaba winrobocopy
    $oldDir = Join-Path $env:LOCALAPPDATA 'winrobocopy'
    if ((Test-Path -LiteralPath $oldDir) -and -not (Test-Path -LiteralPath $dataDir)) {
        try { Move-Item -LiteralPath $oldDir -Destination $dataDir } catch { }
    }
    [void][IO.Directory]::CreateDirectory($dataDir)
    $cfgFile = Join-Path $dataDir 'config.json'
    $logFile = Join-Path $dataDir 'registro.txt'

    # rclone: version fija y su huella oficial (SHA256SUMS de la publicacion)
    $rcVersion = 'v1.76.1'
    $rcUrl = "https://github.com/rclone/rclone/releases/download/$rcVersion/rclone-$rcVersion-windows-amd64.zip"
    $rcSha = 'dd427474e0cdb8bf1461c742340c893f153ec7bede92e5c1c80659248ec1dfa8'
    $rcSize = 31728496
    $rcExe = Join-Path $dataDir "rclone-$rcVersion.exe"
    $rcZip = Join-Path $dataDir 'rclone.zip'
    $rcConf = Join-Path $dataDir 'rclone.conf'
    $rcList = Join-Path $dataDir 'comparacion.txt'
    $rcAuthLog = Join-Path $dataDir 'conexion.txt'
    $rcScopes = 'Files.Read Files.Read.All offline_access'    # solo lectura
    $graphUrl = 'https://graph.microsoft.com/v1.0'

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ControlCopy" Width="680" SizeToContent="Height" ResizeMode="CanMinimize"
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
    <TextBlock Text="ControlCopy" FontSize="24" FontWeight="SemiBold" Foreground="#1B2A3A"/>
    <TextBlock Text="Puedes pausar o cerrar cuando quieras: al continuar, se salta lo ya copiado."
               Foreground="#51606F" Margin="0,2,0,18" TextWrapping="Wrap"/>

    <TextBlock Text="Copiar desde" FontWeight="SemiBold" Margin="0,0,0,5"/>
    <DockPanel Margin="0,0,0,14" LastChildFill="False" Height="36">
      <RadioButton x:Name="RadPc" GroupName="Modo" IsChecked="True" Content="Este ordenador" VerticalAlignment="Center"/>
      <RadioButton x:Name="RadCloud" GroupName="Modo" Content="La nube de OneDrive, sin ocupar su carpeta local" Margin="22,0,0,0" VerticalAlignment="Center"/>
      <Button x:Name="BtnAcct" Content="Conectar" DockPanel.Dock="Right" Visibility="Hidden"/>
    </DockPanel>

    <TextBlock x:Name="LblSrc" Text="Carpeta que quieres copiar" FontWeight="SemiBold" Margin="0,0,0,5"/>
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
    foreach ($n in 'RadPc','RadCloud','BtnAcct','LblSrc','TxtSrc','BtnSrc','TxtDst','BtnDst','ChkSub','LblFinal','LblStatus','LblPct','Bar','LblInfo','LblFile','BtnGo','BtnPause','BtnCheck','BtnOpen','BtnLog') {
        $ui[$n] = $win.FindName($n)
    }

    $app = @{ Phase = 'idle'; Proc = $null; Task = $null; St = $null; Pausing = $false; Asking = $false
              Src = ''; Dst = ''; Total = 0.0; Need = 0.0; Files = 0; NeedFiles = 0
              Cloud = $false; Net = $false; Base = 0.0; BaseFiles = 0; Best = 0.0; Skip = $false; Outage = $false
              Mode = 'pc'; Texts = @{ pc = ''; cloud = '' }; After = ''; Web = $null; Token = ''; Asked = $false; DeepFor = ''; DeepArgs = ''; First = $null; FirstCode = 0; FirstNoHash = 0; Fix = $null
              Big = $null; Bad = @(); MainCode = 0
              Tries = 0; Missing = 0; Until = $null; Queue = (New-Object Collections.ArrayList)
              Log = $null; Samples = (New-Object Collections.ArrayList) }
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)

    function Show-Msg([string]$text, [string]$buttons = 'OK', [string]$icon = 'Information') {
        return [Windows.MessageBox]::Show($win, $text, 'ControlCopy', $buttons, $icon)
    }

    function Set-Awake([bool]$on) {
        if (-not $canAwake) { return }
        $f = [uint32]2147483648                 # ES_CONTINUOUS
        if ($on) { $f = [uint32]2147483649 }    # + ES_SYSTEM_REQUIRED
        [void][ControlCopy.Energia]::SetThreadExecutionState($f)
    }

    function Set-Busy([bool]$busy) {
        foreach ($n in 'RadPc','RadCloud','BtnAcct','TxtSrc','BtnSrc','TxtDst','BtnDst','ChkSub','BtnGo','BtnCheck') { $ui[$n].IsEnabled = -not $busy }
        $ui.BtnPause.IsEnabled = $busy
        if (-not $busy) { $ui.BtnPause.Content = 'Pausar' }
        Set-Awake $busy
    }

    function Get-Target {
        $base = Get-CleanPath $ui.TxtDst.Text
        if ($app.Mode -eq 'cloud') {
            $src = Get-CloudPath $ui.TxtSrc.Text
            if (-not $src) { $src = 'OneDrive' }
        } else { $src = Get-CleanPath $ui.TxtSrc.Text }
        return (Get-FinalPath $src $base ([bool]$ui.ChkSub.IsChecked))
    }

    function Update-Final {
        try {
            $f = Get-Target
            if ($f) { $ui.LblFinal.Text = "Se guardará en: $f" } else { $ui.LblFinal.Text = '' }
        } catch { $ui.LblFinal.Text = '' }
    }

    function Update-Mode {
        $new = 'pc'
        if ($ui.RadCloud.IsChecked) { $new = 'cloud' }
        if ($new -ne $app.Mode) {
            $app.Texts[$app.Mode] = $ui.TxtSrc.Text
            $app.Mode = $new
            $ui.TxtSrc.Text = $app.Texts[$new]
        }
        $ui.LblSrc.Text = 'Carpeta que quieres copiar'
        $ui.BtnAcct.Visibility = 'Hidden'
        if ($new -eq 'cloud') {
            $ui.LblSrc.Text = 'Carpeta de tu OneDrive (vacío = todo)'
            $ui.BtnAcct.Visibility = 'Visible'
            $ui.BtnAcct.Content = 'Conectar'
            if (Test-Path -LiteralPath $rcConf) { $ui.BtnAcct.Content = 'Desconectar' }
        }
        Update-Final
    }

    function Save-Config {
        $app.Texts[$app.Mode] = $ui.TxtSrc.Text
        @{ src = $app.Texts.pc; cloudSrc = $app.Texts.cloud; mode = $app.Mode; dst = $ui.TxtDst.Text; sub = [bool]$ui.ChkSub.IsChecked } |
            ConvertTo-Json | Set-Content -LiteralPath $cfgFile -Encoding UTF8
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
        $app.Reader = $app.Proc.StandardOutput
        $app.Task = $app.Reader.ReadLineAsync()
        $timer.Start()
    }

    function Stop-All([string]$status, [string]$button) {
        $timer.Stop()
        Stop-Big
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
        if ($app.Mode -eq 'cloud') { Start-Cloud $phase; return }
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
        $app.Src = $src; $app.Dst = $dst
        $app.Pausing = $false; $app.Cloud = Test-OneDrive $src; $app.Net = Test-Network $dst
        $app.Base = 0.0; $app.BaseFiles = 0; $app.Best = 0.0; $app.Tries = 0; $app.Outage = $false
        $app.Queue.Clear(); $app.Samples.Clear()
        Save-Config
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
            if ([ControlCopy.Energia]::GetProcessIoCounters($app.Proc.Handle, $io)) { $cur = [math]::Max($cur, [double]$io[4]) }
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

    # ---------- Copia directa desde la nube con rclone ----------

    function Read-Next {
        if ($canAwake -and $app.Phase -like 'cloud*') { return [ControlCopy.Energia]::Next($app.Reader) }
        return $app.Reader.ReadLineAsync()
    }

    function Start-Rclone([string]$phase, [string]$arguments, [bool]$readOut) {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = $rcExe
        $psi.Arguments = $arguments
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.EnvironmentVariables['RCLONE_CONFIG'] = $rcConf
        $psi.EnvironmentVariables['RCLONE_ONEDRIVE_ACCESS_SCOPES'] = $rcScopes
        if ($readOut) { $psi.RedirectStandardOutput = $true; $psi.StandardOutputEncoding = [Text.Encoding]::UTF8 }
        else { $psi.RedirectStandardError = $true; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8 }
        $proc = [Diagnostics.Process]::Start($psi)
        if ($phase -eq 'list') { return $proc }
        $app.St = @{ Stats = $null; Checked = $false; LastError = ''; Full = $false; Auth = $false; Net = $false; Busy = $false; NoHash = 0; Slow = [datetime]::MinValue; Mark = $null }
        $app.Phase = $phase
        $app.Proc = $proc
        $app.Skip = $false
        if ($readOut) { $app.Reader = $proc.StandardOutput } else { $app.Reader = $proc.StandardError }
        $app.Task = Read-Next
        $timer.Start()
    }

    function Show-Busy([string]$status, [string]$detail, [string]$cancel = 'Cancelar') {
        $ui.LblStatus.Text = $status; $ui.LblFile.Text = $detail
        $ui.LblPct.Text = ''; $ui.LblInfo.Text = ''
        $ui.Bar.Value = 0; $ui.Bar.IsIndeterminate = $true
        $ui.BtnPause.Content = $cancel
        Set-Busy $true
    }

    function New-Web {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072    # TLS 1.2
        return (New-Object Net.WebClient)
    }

    # Prepara lo necesario (rclone y la conexion) y despues hace $phase: 'scan', 'verify', 'browse' o nada
    function Start-Cloud([string]$phase) {
        $app.After = $phase; $app.Pausing = $false
        if ($phase -eq 'scan' -or $phase -eq 'verify') {
            $app.Src = Get-CloudPath $ui.TxtSrc.Text
            try { $app.Dst = Get-Target } catch { [void](Show-Msg 'La ruta de destino no es válida.' 'OK' 'Warning'); return }
            if (-not $app.Dst) { [void](Show-Msg 'Elige dónde guardar la copia.'); return }
        }
        if (-not (Test-Path -LiteralPath $rcExe)) {
            $r = Show-Msg "Para copiar directamente de la nube hace falta rclone, un programa gratuito y de código abierto (30 MB).`n`nSe descargará de su página oficial en GitHub y se guardará en:`n$dataDir`n`n¿Quieres descargarlo?" 'YesNo' 'Question'
            if ($r -ne 'Yes') { return }
            Show-Busy 'Descargando rclone…' ''
            $app.Web = New-Web
            $app.Task = $app.Web.DownloadFileTaskAsync($rcUrl, $rcZip)
            $app.Phase = 'download'
            $timer.Start()
            return
        }
        if (-not (Test-Path -LiteralPath $rcConf)) {
            Show-Busy 'Inicia sesión en la ventana del navegador…' 'Solo pide permiso de lectura: no puede cambiar ni borrar nada en tu OneDrive.'
            $app.Token = ''
            Remove-Item -LiteralPath $rcAuthLog -ErrorAction SilentlyContinue
            Start-Rclone 'connect' ('authorize onedrive --log-file ' + (ConvertTo-Arg $rcAuthLog)) $true
            return
        }
        $app.After = ''
        if ($phase -eq 'browse') { Select-CloudFolder; return }
        if ($phase -ne 'scan' -and $phase -ne 'verify') { return }

        if ($phase -eq 'scan' -and (Test-OneDrive $app.Dst)) {
            $r = Show-Msg "El destino está dentro de OneDrive, así que la copia se volvería a subir a la nube.`n`n¿Quieres continuar?" 'YesNo' 'Warning'
            if ($r -ne 'Yes') { return }
        }
        Save-Config
        $app.Log = New-Object IO.StreamWriter($logFile, $false, (New-Object Text.UTF8Encoding($true)))
        $app.Log.WriteLine("Inicio: $(Get-Date)`r`nOrigen: OneDrive (nube): /$($app.Src)`r`nDestino: $($app.Dst)`r`n")
        $app.Tries = 0; $app.Asked = $false; $app.Cloud = $false; $app.Big = $null
        if ($phase -eq 'verify') {
            Show-Busy 'Comparando el contenido con la nube…' ''
            $app.First = $null
            Start-CloudCheck $false
        } else { Start-CloudCopy }
    }

    function Get-CloudArgs {
        $a = (ConvertTo-Arg ('onedrive:' + $app.Src)) + ' ' + (ConvertTo-Arg $app.Dst) + ' --use-json-log --stats 1s --modify-window 2s --retries 1 --low-level-retries 10 --timeout 60s --checkers 16'
        # El almacen personal no se puede leer desde fuera y haria fallar la copia de todo OneDrive
        if (-not $app.Src) { $a += ' --filter "- /Personal Vault/**" --filter "- /Almacén personal/**"' }
        return $a
    }

    # $live: solo las fotos de iPhone (Live Photos), sin mirar el tamano porque OneDrive anuncia tambien el del video
    function Start-CloudCheck([bool]$live) {
        Remove-Item -LiteralPath $rcList -ErrorAction SilentlyContinue
        $extra = ''
        if ($live) { $extra = ' --ignore-size --ignore-case --filter "+ *.heic" --filter "- *"' }
        Start-Rclone 'cloudcheck' ('check ' + (Get-CloudArgs) + $extra + ' --one-way --combined ' + (ConvertTo-Arg $rcList) + ' --log-level NOTICE --stats-log-level NOTICE') $false
    }

    # Los archivos de 20 MB o mas van aparte, para poder retomarlos a medias
    $bigMin = 20971520

    function Start-Big {
        try { if (-not ('ControlCopy.Grandes' -as [type])) { Add-Type -TypeDefinition $bigCode } } catch { return }
        $b = New-Object ControlCopy.Grandes
        $b.Exe = $rcExe; $b.Conf = $rcConf; $b.Scopes = $rcScopes; $b.Src = $app.Src; $b.Dst = $app.Dst; $b.Min = "${bigMin}B"
        if (-not $app.Src) { $b.Filters = [string[]]('- /Personal Vault/**', '- /Almacén personal/**') }
        if ($app.DeepFor -eq "$($app.Src)|$($app.Dst)") { $b.Redo = [string[]]$app.Bad }
        $app.Big = $b
        $b.Start()
    }

    function Sync-Big {
        if (-not $app.Big) { return }
        $l = ''
        while ($app.Big.Log.TryDequeue([ref]$l)) { if ($app.Log) { $app.Log.WriteLine($l) } }
        if ($app.St -and $app.St.ContainsKey('Auth')) {
            if ($app.Big.Full) { $app.St.Full = $true }
            if ($app.Big.Auth) { $app.St.Auth = $true }
            if ($app.Big.Slow -gt $app.St.Slow) { $app.St.Slow = $app.Big.Slow }
        }
    }

    # Lo pequeno ha terminado: espera a los grandes y despues sigue en Complete-Cloud
    function Wait-Big([int]$code) {
        $app.MainCode = $code; $app.Phase = 'grandes'
        $timer.Start()
    }

    # Copias de la sesion que hayan quedado de un cierre inesperado
    function Clear-Slots { Get-ChildItem -LiteralPath $dataDir -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^rclone\.conf\.\d+$' } | Remove-Item -ErrorAction SilentlyContinue }

    function Stop-Big {
        if (-not $app.Big) { return }
        $app.Big.Stop()
        Sync-Big
        $app.Big = $null
    }

    function Start-CloudCopy {
        Show-Busy 'Comparando la nube con el destino…' 'Con muchos archivos puede tardar unos minutos.' 'Pausar'
        $app.Samples.Clear()
        if (-not $app.Big) { Start-Big }
        # Primero compara todo (para saber el total) y mezcla grandes y pequenos para aprovechar la conexion
        # Sin mirar el tamano: las fotos de iPhone (Live Photos) nunca coinciden y se bajarian otra vez en cada copia.
        # Un archivo a medias se detecta por la fecha, que solo se pone al terminarlo.
        # Tras una verificacion con contenido distinto, compara el contenido
        $deep = ' --ignore-size'
        if ($app.DeepFor -eq "$($app.Src)|$($app.Dst)") { $deep = $app.DeepArgs }
        if ($app.Big) { $deep += " --max-size $($bigMin - 1)B" }
        Start-Rclone 'cloud' ('copy ' + (Get-CloudArgs) + $deep + ' --log-level ' + $(if ($canAwake) { 'DEBUG' } else { 'INFO' }) + ' --check-first --order-by size,mixed,25 --transfers 16 --inplace --create-empty-src-dirs') $false
    }

    function Update-Cloud {
        $s = $app.St.Stats; $big = $app.Big
        $alone = $app.Phase -eq 'grandes'    # ya solo quedan archivos grandes
        if (-not $s) {
            if (-not $alone) { return }
            $s = @{ bytes = 0; totalBytes = 0; transfers = 0; totalTransfers = 0; transferring = @() }
        }
        if ($app.Phase -eq 'cloudcheck') { $ui.LblInfo.Text = '{0:N0} archivos comparados' -f $s.checks; return }
        if (-not $app.St.Checked -and -not $alone) { $ui.LblInfo.Text = '{0:N0} elementos encontrados en la nube' -f $s.listed; return }
        $cur = [double]$s.bytes; $total = [double]$s.totalBytes
        $n = [double]$s.transfers; $all = [double]$s.totalTransfers
        $names = @($s.transferring | Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFileName($_.name) })
        if ($big) {
            $cur += $big.Done; $total += $big.Need; $n += $big.DoneFiles; $all += $big.Files
            $names = @($big.Names) + $names
        }
        $pct = 0.0
        if ($total -gt 0) { $pct = [math]::Min(99.9, 100 * $cur / $total) }
        $ui.Bar.IsIndeterminate = $false
        $ui.Bar.Value = $pct
        $ui.LblPct.Text = '{0:N1} %' -f ([math]::Floor($pct * 10) / 10)
        $ui.LblStatus.Text = 'Copiando directamente de la nube…'
        if ((Get-Date) -lt $app.St.Slow) { $ui.LblStatus.Text = 'OneDrive está limitando la velocidad. Sigue solo…' }
        elseif ($alone -and $big.Waiting) { $ui.LblStatus.Text = 'OneDrive no responde. Se volverá a intentar solo…' }
        $now = Get-Date
        [void]$app.Samples.Add(@($now, $cur))
        while ($app.Samples.Count -gt 2 -and ($now - $app.Samples[0][0]).TotalSeconds -gt 60) { $app.Samples.RemoveAt(0) }
        $info = '{0} de {1}  ·  {2:N0} de {3:N0} archivos' -f (Format-Size $cur), (Format-Size $total), $n, $all
        $secs = ($now - $app.Samples[0][0]).TotalSeconds
        if ($secs -ge 5 -and $cur -gt $app.Samples[0][1]) {
            $rate = ($cur - $app.Samples[0][1]) / $secs
            $info += '  ·  {0}/s  ·  quedan {1}' -f (Format-Size $rate), (Format-Time (($total - $cur) / $rate))
        }
        $ui.LblInfo.Text = $info
        # Una linea por minuto en el registro, para saber despues por que ha ido lenta
        $slow = $now -lt $app.St.Slow
        if (-not $app.St.Mark) { $app.St.Mark = @($now, $cur, $n) }
        $secs = ($now - $app.St.Mark[0]).TotalSeconds
        if ($secs -ge 60) {
            $app.Log.WriteLine(('ritmo: {0:HH:mm}  {1:N1} %  {2}/s  {3:N1} archivos/s{4}' -f $now, $pct, (Format-Size (($cur - $app.St.Mark[1]) / $secs)), (($n - $app.St.Mark[2]) / $secs), $(if ($slow) { '  OneDrive limita la velocidad' })))
            $app.St.Mark = @($now, $cur, $n)
        }
        $ui.LblFile.Text = (@($names | Select-Object -First 3) -join '  ·  ')
        if (($app.St.Full -or $app.St.Auth) -and $app.Proc -and -not $app.Skip) { $app.Skip = $true; try { $app.Proc.Kill() } catch { } }
        if (-not $app.Asked -and (-not $big -or $big.Listed)) {
            $app.Asked = $true
            $app.Need = $total - $cur
            $timer.Stop()
            $go = Test-Space
            $timer.Start()
            if (-not $go) { Suspend-Copy }
        }
    }

    function Complete-Cloud([int]$code) {
        $st = $app.St
        $ui.Bar.IsIndeterminate = $false
        if ($app.Phase -eq 'connect') {
            $err = ''
            if (Test-Path -LiteralPath $rcAuthLog) {
                $err = [string](Get-Content -LiteralPath $rcAuthLog -Encoding UTF8 | Where-Object { $_ -match 'ERROR|CRITICAL|Failed' } | Select-Object -Last 1)
                Remove-Item -LiteralPath $rcAuthLog -ErrorAction SilentlyContinue
            }
            if ($code -ne 0 -or -not $app.Token) {
                Stop-All 'No se ha podido conectar con OneDrive.' 'Copiar'
                if (Test-PortReserved $err) { Request-PortFix } else { [void](Show-Msg (Get-ConnectHelp $err) 'OK' 'Warning') }
                return
            }
            # Pregunta a OneDrive cual es la unidad principal de la cuenta
            $app.Web = New-Web
            $app.Web.Encoding = [Text.Encoding]::UTF8
            $app.Web.Headers.Add('Authorization', 'Bearer ' + (ConvertFrom-Json $app.Token).access_token)
            $app.Task = $app.Web.DownloadStringTaskAsync("$graphUrl/me/drive")
            $app.Phase = 'drive'
            $ui.LblStatus.Text = 'Terminando la conexión…'
            $timer.Start()
            return
        }
        if ($st.Auth) {
            Remove-Item -LiteralPath $rcConf -ErrorAction SilentlyContinue
            Stop-All 'La conexión con OneDrive ha caducado.' 'Continuar'
            Update-Mode
            [void](Show-Msg 'La conexión con OneDrive ha caducado. Pulsa Continuar para volver a iniciar sesión: seguirá con lo que falta.' 'OK' 'Warning')
            return
        }
        if ($code -eq 3) {
            Stop-All 'No encuentro esa carpeta en OneDrive.' 'Copiar'
            $ui.LblFile.Text = 'Pulsa «Elegir…» para buscarla.'
            if ($app.After -eq '' -and $st.LastError -match 'Local file system') { $ui.LblStatus.Text = 'La carpeta de destino todavía no existe.'; $ui.LblFile.Text = '' }
            return
        }
        if ($app.Phase -eq 'cloudcheck') {
            $c = Read-Combined $rcList
            Remove-Item -LiteralPath $rcList -ErrorAction SilentlyContinue
            if ($app.First) {
                # Segunda pasada: si el contenido de unas fotos coincide, las que no coinciden estan mal
                $two = $c; $c = $app.First; $app.First = $null
                $hash = $st.NoHash -eq 0
                $st.NoHash = $app.FirstNoHash
                if ($two.Same -gt 0 -and $hash -and $two.Unread -eq 0 -and -not $st.Net -and -not $st.Busy) {
                    $c.Same += $two.Same; $c.Different += $two.Live; $c.Live = 0
                    $c.List = @($c.List | Where-Object { $_ -notlike 'Foto de iPhone*' }) + @($two.List | ForEach-Object { $_ -replace '^Foto de iPhone, no se puede comparar:', 'Distinto:' })
                }
                # Con diferencias rclone siempre termina con error; sin ellas, un error es un fallo de verdad
                elseif ($code -eq 0 -or $two.Live -gt 0) { $code = $app.FirstCode }
            } elseif ($c.Live -gt 0 -and $c.Unread -eq 0 -and -not $st.Net -and -not $st.Busy) {
                $app.First = $c; $app.FirstCode = $code; $app.FirstNoHash = $st.NoHash
                Start-CloudCheck $true
                return
            }
            foreach ($l in $c.List) { $app.Log.WriteLine($l) }
            $left = $c.Missing + $c.Different
            $app.DeepFor = ''
            if ($c.Different -gt 0) {
                $app.Bad = @($c.List | Where-Object { $_ -like 'Distinto: *' } | ForEach-Object { $_.Substring(10) })
                $app.DeepFor = "$($app.Src)|$($app.Dst)"
                $app.DeepArgs = ' --checksum'
                if ($st.NoHash -eq 0) { $app.DeepArgs += ' --ignore-size' }    # sin repetir las fotos de iPhone que estan bien
            }
            $all = $c.Same + $c.Live + $left + $c.Unread
            $ui.Bar.Value = 0; $ui.LblPct.Text = ''
            if ($all -gt 0) { $ui.Bar.Value = 100 * ($c.Same + $c.Live) / $all; $ui.LblPct.Text = '{0:N1} %' -f ([math]::Floor($ui.Bar.Value * 10) / 10) }
            $ui.LblInfo.Text = '{0:N0} de {1:N0} archivos están en el destino' -f ($c.Same + $c.Live), $all
            if ($c.Unread -gt 0 -or $st.Net -or $st.Busy -or ($code -ne 0 -and $left -eq 0 -and $c.Live -eq 0)) {
                Stop-All 'La verificación no se ha podido completar.' 'Continuar'
                $ui.LblFile.Text = 'Comprueba la conexión y vuelve a pulsar Verificar. El detalle está en «Ver registro».'
            } elseif ($left -gt 0) {
                Stop-All ('Archivos que faltan o son distintos: {0:N0}' -f $left) 'Copiar faltantes'
                $ui.LblFile.Text = 'Pulsa «Copiar faltantes» para copiar solo esos. La lista está en «Ver registro».'
            } elseif ($all -eq 0) {
                Stop-All 'La carpeta de OneDrive no tiene archivos.' 'Copiar'
            } else {
                Stop-All 'Verificado: están todos los archivos.' 'Copiar'
                $ui.LblFile.Text = 'El contenido es idéntico al de la nube.'
                if ($st.NoHash -gt 0) { $ui.LblFile.Text = 'Coinciden nombre y tamaño. De {0:N0} archivos no se ha podido comparar el contenido.' -f $st.NoHash }
                elseif ($c.Live -gt 0) { $ui.LblFile.Text = 'Contenido idéntico, salvo {0:N0} fotos de iPhone que no se pueden comparar (ver registro).' -f $c.Live }
            }
            return
        }
        # Fase 'cloud'
        if ($st.Full) {
            Stop-All 'No queda espacio en el disco.' 'Continuar'
            [void](Show-Msg "Se ha llenado el disco de destino.`n`nLibera espacio y pulsa Continuar: seguirá con lo que falta." 'OK' 'Warning')
            return
        }
        $n = 0; $b = 0.0; $bad = 0
        if ($st.Stats) { $n = [double]$st.Stats.transfers; $b = [double]$st.Stats.bytes; $bad = [double]$st.Stats.errors }
        $big = $app.Big
        if ($big -and $big.Finished) {
            Sync-Big
            $n += $big.DoneFiles; $b += $big.Done
            if ($big.Failed -gt 0) {
                $bad += $big.Failed; $code = 1; $st.LastError = $big.LastError
                Stop-Big    # se vuelve a crear en el siguiente intento
            }
        } elseif ($big -and $code -eq 0) { Wait-Big $code; return }
        if ($code -eq 0) {
            $app.DeepFor = ''
            Stop-All 'Copia completa y verificada.' 'Copiar'
            $ui.Bar.Value = 100; $ui.LblPct.Text = '100 %'
            $ui.LblInfo.Text = '{0:N0} archivos copiados ahora ({1})' -f $n, (Format-Size $b)
            $ui.LblFile.Text = 'Se ha comprobado cada archivo al copiarlo. Los que ya estaban no se han tocado.'
            return
        }
        $out = $st.Net -or $st.Busy    # sin conexion u OneDrive saturado: se resuelve esperando
        if ($out -and $n -gt 0) { $app.Tries = 0 }
        $app.Tries++
        $max = 3; $wait = 10
        if ($out) { $max = 20; $wait = [math]::Min(300, 30 * $app.Tries) }
        if ($app.Tries -gt $max) {
            if ($app.Big -and -not $app.Big.Finished) { Wait-Big $code; return }
            Stop-All 'Ha terminado, pero algunos archivos no se han copiado.' 'Copiar faltantes'
            $ui.LblInfo.Text = $st.LastError
            $ui.LblFile.Text = 'Pulsa «Copiar faltantes» para reintentarlo. La lista está en «Ver registro».'
            return
        }
        $app.Missing = [math]::Max($bad, 1); $app.Outage = $out
        $app.Until = (Get-Date).AddSeconds($wait); $app.Phase = 'wait'
        $timer.Start()
    }

    $portHelp = Get-ConnectHelp 'port 53682 forbidden'

    # Ofrece liberar el puerto como administrador y despues sigue con el inicio de sesion
    function Request-PortFix {
        $r = Show-Msg "Windows tiene reservado el puerto que hace falta para iniciar sesión (53682). Suele pasar con Hyper-V, WSL o Docker.`n`nControlCopy puede apartarlo para que no vuelva a ocurrir. Windows te pedirá permiso de administrador.`n`nLas máquinas virtuales, WSL y Docker pueden quedarse un momento sin red: guarda antes tu trabajo en ellos.`n`n¿Quieres arreglarlo ahora?" 'YesNo' 'Question'
        if ($r -ne 'Yes') { return }
        $svc = Get-Service winnat -ErrorAction SilentlyContinue
        $on = [bool]($svc -and $svc.Status -eq 'Running')
        try {
            $app.Fix = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -ArgumentList (Get-PortFix $on) -Verb RunAs -WindowStyle Hidden -PassThru
        } catch {
            $ui.LblStatus.Text = 'No se ha liberado el puerto: falta el permiso de administrador.'
            [void](Show-Msg $portHelp 'OK' 'Warning')
            return
        }
        Show-Busy 'Liberando el puerto…' ''
        $ui.BtnPause.IsEnabled = $false
        $app.Until = (Get-Date).AddSeconds(60)
        $app.Phase = 'fixport'
        $timer.Start()
    }

    function Complete-PortFix {
        $done = $true
        try { $done = $app.Fix.HasExited } catch { }
        if (-not $done -and (Get-Date) -lt $app.Until) { return }
        $timer.Stop()
        $app.Fix = $null
        if (Test-PortFree) {
            Stop-All 'Puerto liberado.' 'Copiar'
            Start-Cloud $app.After
            return
        }
        Stop-All 'No se ha podido liberar el puerto.' 'Copiar'
        [void](Show-Msg $portHelp 'OK' 'Warning')
    }

    # Descarga de rclone y consulta de la unidad: tareas de red sin proceso
    function Complete-Web {
        $timer.Stop()
        $phase = $app.Phase; $task = $app.Task
        $app.Web.Dispose(); $app.Web = $null
        if ($task.IsFaulted -or $task.IsCanceled) {
            Remove-Item -LiteralPath $rcZip -ErrorAction SilentlyContinue
            $why = 'cancelado'
            if ($task.Exception) { $why = $task.Exception.GetBaseException().Message }
            Stop-All 'No se ha podido completar la conexión con Internet.' 'Copiar'
            [void](Show-Msg "No se ha podido completar.`n`n$why" 'OK' 'Warning')
            return
        }
        if ($phase -eq 'download') {
            $sha = [Security.Cryptography.SHA256]::Create()
            $f = [IO.File]::OpenRead($rcZip)
            try { $hash = [BitConverter]::ToString($sha.ComputeHash($f)).Replace('-', '').ToLowerInvariant() } finally { $f.Dispose(); $sha.Dispose() }
            if ($hash -ne $rcSha) {
                Remove-Item -LiteralPath $rcZip
                Stop-All 'La descarga de rclone no es válida.' 'Copiar'
                [void](Show-Msg 'El archivo descargado no coincide con el original de rclone, así que se ha borrado sin usarlo. Vuelve a intentarlo.' 'OK' 'Error')
                return
            }
            Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
            $zip = [IO.Compression.ZipFile]::OpenRead($rcZip)
            try {
                $e = $zip.Entries | Where-Object { $_.Name -eq 'rclone.exe' } | Select-Object -First 1
                [IO.Compression.ZipFileExtensions]::ExtractToFile($e, "$rcExe.tmp", $true)
            } finally { $zip.Dispose() }
            Move-Item -LiteralPath "$rcExe.tmp" -Destination $rcExe -Force
            Remove-Item -LiteralPath $rcZip
        } else {
            $d = ConvertFrom-Json $task.Result
            $conf = "[onedrive]`ntype = onedrive`naccess_scopes = $rcScopes`ntoken = $($app.Token)`ndrive_id = $($d.id)`ndrive_type = $($d.driveType)`n"
            $app.Token = ''
            [IO.File]::WriteAllText($rcConf, $conf, (New-Object Text.UTF8Encoding($false)))
        }
        $after = $app.After
        Stop-All 'Conectado con OneDrive.' 'Copiar'
        Update-Mode
        Start-Cloud $after
    }

    function Select-CloudFolder {
        $x = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Elegir carpeta de OneDrive" Width="520" Height="480" WindowStartupLocation="CenterOwner" ShowInTaskbar="False"
        Background="#F5F7FA" FontFamily="Segoe UI" FontSize="14">
  <DockPanel Margin="18">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
      <Button x:Name="Up" Content="Subir" Padding="14,6" Background="White" BorderBrush="#B8C2CE"/>
      <TextBlock x:Name="Path" VerticalAlignment="Center" Margin="12,0,0,0" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
    </DockPanel>
    <DockPanel DockPanel.Dock="Bottom" Margin="0,12,0,0" LastChildFill="False">
      <Button x:Name="Ok" Content="Elegir esta carpeta" Padding="16,7" Background="#0F6CBD" BorderBrush="#0F6CBD" Foreground="White" FontWeight="SemiBold"/>
      <Button x:Name="No" Content="Cancelar" IsCancel="True" Padding="16,7" Margin="8,0,0,0" Background="White" BorderBrush="#B8C2CE"/>
    </DockPanel>
    <TextBlock x:Name="Note" DockPanel.Dock="Bottom" Foreground="#51606F" Margin="0,8,0,0" TextWrapping="Wrap" Text="Doble clic para entrar en una carpeta."/>
    <ListBox x:Name="List" BorderBrush="#B8C2CE" Padding="4"/>
  </DockPanel>
</Window>
"@
        $dlg = [Windows.Markup.XamlReader]::Parse($x)
        $dlg.Owner = $win
        $nav = @{ Path = (Get-CloudPath $ui.TxtSrc.Text); Proc = $null; Out = $null; Err = $null; Ok = $false }
        $c = @{}
        foreach ($n in 'Up','Path','Ok','No','Note','List') { $c[$n] = $dlg.FindName($n) }
        $tick = New-Object Windows.Threading.DispatcherTimer
        $tick.Interval = [TimeSpan]::FromMilliseconds(150)
        $stop = {
            $tick.Stop()
            if ($nav.Proc) { try { if (-not $nav.Proc.HasExited) { $nav.Proc.Kill() } } catch { }; $nav.Proc = $null }
        }
        $load = {
            & $stop
            $c.Path.Text = 'OneDrive'
            if ($nav.Path) { $c.Path.Text = 'OneDrive / ' + $nav.Path.Replace('/', ' / ') }
            $c.Up.IsEnabled = [bool]$nav.Path
            $c.List.Items.Clear()
            $c.Note.Text = 'Cargando…'
            Remove-Item -LiteralPath $rcAuthLog -ErrorAction SilentlyContinue
            $nav.Proc = Start-Rclone 'list' ('lsf --dirs-only --retries 1 --low-level-retries 3 --contimeout 15s --log-file ' + (ConvertTo-Arg $rcAuthLog) + ' ' + (ConvertTo-Arg ('onedrive:' + $nav.Path))) $true
            $nav.Out = $nav.Proc.StandardOutput.ReadToEndAsync()
            $tick.Start()
        }
        $enter = {
            if ($c.List.SelectedItem) {
                $nav.Path = ($nav.Path + '/' + $c.List.SelectedItem).Trim('/')
                & $load
            }
        }
        $tick.Add_Tick({
            if (-not $nav.Proc -or -not $nav.Out.IsCompleted -or -not $nav.Proc.HasExited) { return }
            $tick.Stop()
            $code = $nav.Proc.ExitCode; $nav.Proc = $null
            foreach ($d in ($nav.Out.Result -split "`r?`n" | Where-Object { $_ } | Sort-Object)) { [void]$c.List.Items.Add($d.TrimEnd('/')) }
            $err = ''
            if (Test-Path -LiteralPath $rcAuthLog) { $err = [IO.File]::ReadAllText($rcAuthLog); Remove-Item -LiteralPath $rcAuthLog -ErrorAction SilentlyContinue }
            if ($code -eq 0) {
                $c.Note.Text = 'Doble clic para entrar en una carpeta.'
                if ($c.List.Items.Count -eq 0) { $c.Note.Text = 'No hay más carpetas dentro.' }
            } elseif ($err -match "invalid_grant|couldn't fetch token|empty token") {
                $c.Note.Text = 'La conexión ha caducado. Cierra esta ventana, pulsa Desconectar y vuelve a conectar.'
            } elseif ($code -eq 3 -and $nav.Path) { $nav.Path = ''; & $load }
            else { $c.Note.Text = 'No se ha podido leer esta carpeta. Comprueba la conexión a Internet.' }
        })
        $c.List.Add_MouseDoubleClick($enter)
        $c.Up.Add_Click({
            $i = $nav.Path.LastIndexOf('/')
            if ($i -lt 0) { $nav.Path = '' } else { $nav.Path = $nav.Path.Substring(0, $i) }
            & $load
        })
        $c.Ok.Add_Click({
            # Si hay una carpeta marcada, es la elegida
            if ($c.List.SelectedItem) { $nav.Path = ($nav.Path + '/' + $c.List.SelectedItem).Trim('/') }
            $nav.Ok = $true
            $dlg.Close()
        })
        & $load
        [void]$dlg.ShowDialog()
        & $stop
        if ($nav.Ok) { $ui.TxtSrc.Text = $nav.Path; Update-Final }
    }

    function Complete-Phase {
        $timer.Stop()
        $app.Proc.WaitForExit()
        $code = $app.Proc.ExitCode
        $app.Proc.Dispose(); $app.Proc = $null
        $st = $app.St
        if ($app.Pausing) {
            if ($app.Phase -eq 'connect') { $app.Token = ''; Remove-Item -LiteralPath $rcAuthLog -ErrorAction SilentlyContinue; Stop-All 'Conexión cancelada.' 'Copiar' }
            elseif ($app.Phase -eq 'verify' -or $app.Phase -eq 'cloudcheck') { Stop-All 'Verificación cancelada.' 'Copiar' }
            else { Stop-All 'En pausa. Pulsa Continuar cuando quieras.' 'Continuar' }
            return
        }
        if ($app.Phase -eq 'connect' -or $app.Phase -like 'cloud*') { Complete-Cloud $code; return }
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
                Sync-Big
                $s = [math]::Ceiling(($app.Until - (Get-Date)).TotalSeconds)
                if ($s -le 0) {
                    $app.Samples.Clear()
                    if ($app.Mode -eq 'cloud') { Start-CloudCopy } else { Start-Round }
                    return
                }
                $ui.LblStatus.Text = 'Archivos que faltan: {0:N0}. Reintento en {1:N0} s…' -f $app.Missing, $s
                $ui.Bar.IsIndeterminate = $false
                if ($app.Outage -and $app.Mode -eq 'cloud') { $ui.LblFile.Text = $(if ($app.St.Busy) { 'OneDrive está saturado o limita la velocidad: hay que esperar un poco.' } else { 'No hay conexión con OneDrive: comprueba Internet.' }) }
                elseif ($app.Outage) { $ui.LblFile.Text = 'OneDrive no responde: comprueba la conexión a Internet y que esté abierto.' }
                elseif ($app.Mode -eq 'cloud') { $ui.LblFile.Text = 'El detalle está en «Ver registro».' }
                else { $ui.LblFile.Text = 'Puede que estén abiertos en otro programa.' }
                return
            }
            if ($app.Phase -eq 'fixport') { Complete-PortFix; return }
            if ($app.Phase -eq 'grandes') {
                $end = $app.Big.Finished
                Sync-Big
                $app.Log.Flush()
                if ($end) { $timer.Stop(); $app.Phase = 'cloud'; Complete-Cloud $app.MainCode } else { Update-Cloud }
                return
            }
            if ($app.Phase -eq 'download' -or $app.Phase -eq 'drive') {
                if ($app.Task.IsCompleted) { Complete-Web; return }
                if ($app.Phase -eq 'download' -and (Test-Path -LiteralPath $rcZip)) {
                    $ui.Bar.IsIndeterminate = $false
                    $ui.Bar.Value = [math]::Min(100, 100 * (New-Object IO.FileInfo($rcZip)).Length / $rcSize)
                }
                return
            }
            $until = (Get-Date).AddMilliseconds(120)
            while ($app.Task.IsCompleted) {
                $line = $app.Task.Result
                if ($null -eq $line) { Complete-Phase; return }
                if ($app.Phase -eq 'connect') { if ($line.StartsWith('{')) { $app.Token = $line.Trim() } }
                elseif ($app.Phase -like 'cloud*') {
                    $text = Read-CloudLine $app.St $line
                    if ($text) { $app.Log.WriteLine($text) }
                }
                elseif ((Read-Line $app.St $line) -and $app.Log) { $app.Log.WriteLine($line.Trim()) }
                $app.Task = Read-Next
                # La siguiente linea suele estar lista enseguida: sin esta espera solo se leeria una por paso
                if ($app.Phase -like 'cloud*') { [void]$app.Task.Wait(5) }
                if ((Get-Date) -gt $until) { break }
            }
            if ($app.Phase -eq 'cloud') { Sync-Big }
            if ($app.Log) { $app.Log.Flush() }
            if (($app.Phase -eq 'small' -or $app.Phase -eq 'large') -and -not $app.Pausing) { Update-Progress }
            if ($app.Phase -like 'cloud*' -and -not $app.Pausing) { Update-Cloud }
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
        if ($app.Phase -eq 'download' -or $app.Phase -eq 'drive') { try { $app.Web.CancelAsync() } catch { }; return }
        if ($app.Phase -eq 'wait' -or $app.Phase -eq 'grandes') { Stop-All 'En pausa. Pulsa Continuar cuando quieras.' 'Continuar'; return }
        $ui.LblStatus.Text = 'Pausando…'
        try { $app.Proc.Kill() } catch { }
    }

    $ui.BtnSrc.Add_Click({
        try {
            if ($app.Mode -eq 'cloud') { Start-Cloud 'browse' } else { Select-Folder $ui.TxtSrc 'Carpeta que quieres copiar' }
        } catch { $err = $_; Stop-All 'No se ha podido abrir la lista de carpetas.' 'Copiar'; [void](Show-Msg "$err" 'OK' 'Error') }
    })
    $ui.RadPc.Add_Checked({ Update-Mode; $ui.BtnGo.Content = 'Copiar' })
    $ui.RadCloud.Add_Checked({ Update-Mode; $ui.BtnGo.Content = 'Copiar' })
    $ui.BtnAcct.Add_Click({
        try {
            if (Test-Path -LiteralPath $rcConf) {
                Remove-Item -LiteralPath $rcConf
                Clear-Slots
                $ui.LblStatus.Text = 'Desconectado. La sesión guardada en este ordenador se ha borrado.'
                Update-Mode
            } else { Start-Cloud '' }
        } catch { $err = $_; Stop-All 'No se ha podido conectar.' 'Copiar'; [void](Show-Msg "$err" 'OK' 'Error') }
    })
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
        try { $f = Get-Target } catch { }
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
        try { if ($app.Phase -notin 'verify', 'cloudcheck', 'connect', 'download', 'drive', 'fixport') { $r = Show-Msg "La copia está en marcha. Si cierras, podrás continuar otro día donde la dejaste.`n`n¿Quieres pausarla y cerrar?" 'YesNo' 'Question' } }
        finally { $app.Asking = $false }
        if ($r -ne 'Yes') { $timer.Start(); return }
        if ($app.Phase -ne 'idle') {
            $app.Pausing = $true
            if ($app.Web) { try { $app.Web.CancelAsync() } catch { } }
            if ($app.Proc) { try { $app.Proc.Kill(); [void]$app.Proc.WaitForExit(5000) } catch { } }
            Stop-All 'En pausa.' 'Continuar'
        }
        $e.Cancel = $false
    })

    if (Test-Path -LiteralPath $cfgFile) {
        try {
            $c = Get-Content -LiteralPath $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json
            $ui.ChkSub.IsChecked = [bool]$c.sub; $ui.TxtSrc.Text = $c.src; $ui.TxtDst.Text = $c.dst
            $app.Texts.pc = [string]$c.src; $app.Texts.cloud = [string]$c.cloudSrc
            if ($c.mode -eq 'cloud') { $ui.RadCloud.IsChecked = $true }
        } catch { }
    } elseif ($env:OneDrive) { $ui.TxtSrc.Text = $env:OneDrive }

    if (-not (Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($rcExe)) -ErrorAction SilentlyContinue)) { Clear-Slots }

    [void]$win.ShowDialog()
}
catch {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [void][Windows.Forms.MessageBox]::Show("No se ha podido abrir la ventana.`n`n$_", 'ControlCopy')
    } catch { }
}
