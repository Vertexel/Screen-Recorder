<# : batch portion
@echo off
:: Screen Recorder with a custom MOV encoder (no ffmpeg) - made by Rei
powershell -NoProfile -ExecutionPolicy Bypass -STA -Command "iex (${%~f0} | out-string)"
goto :EOF
: end batch / begin PowerShell #>

$code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

public class MovRecorder
{
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);

    Thread th; volatile bool run;
    string dir; int fps, h, w;
    List<long> times = new List<long>();
    public string Error;
    public int FrameCount { get { lock (times) { return times.Count; } } }

    public static void Init() { try { SetProcessDPIAware(); } catch { } }

    // ---------- capture: saves one JPEG file per frame ----------
    public void Start(string frameDir, int framesPerSecond, int height)
    {
        dir = frameDir; fps = framesPerSecond; h = height; Error = null;
        times.Clear();
        Rectangle b = Screen.PrimaryScreen.Bounds;
        w = (int)Math.Round(b.Width * (double)h / b.Height);
        w &= ~1; if (w < 2) w = 2;
        run = true;
        th = new Thread(Loop); th.IsBackground = true; th.Start();
    }

    public void StopCapture() { run = false; if (th != null) th.Join(); }

    void Loop()
    {
        try
        {
            timeBeginPeriod(1);
            Rectangle b = Screen.PrimaryScreen.Bounds;
            ImageCodecInfo jpg = ImageCodecInfo.GetImageEncoders().First(e => e.MimeType == "image/jpeg");
            EncoderParameters ep = new EncoderParameters(1);
            ep.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, 85L);
            using (Bitmap full = new Bitmap(b.Width, b.Height, PixelFormat.Format24bppRgb))
            using (Bitmap small = new Bitmap(w, h, PixelFormat.Format24bppRgb))
            using (Graphics gf = Graphics.FromImage(full))
            using (Graphics gs = Graphics.FromImage(small))
            {
                gs.InterpolationMode = InterpolationMode.HighQualityBilinear;
                Stopwatch sw = Stopwatch.StartNew();
                int i = 0;
                while (run)
                {
                    long due = (long)i * 1000 / fps;
                    while (run && sw.ElapsedMilliseconds < due) Thread.Sleep(1);
                    if (!run) break;
                    long t = sw.ElapsedMilliseconds;
                    gf.CopyFromScreen(b.Left, b.Top, 0, 0, b.Size);
                    gs.DrawImage(full, 0, 0, w, h);
                    small.Save(Path.Combine(dir, "f_" + i.ToString("D6") + ".jpg"), jpg, ep);
                    lock (times) { times.Add(t); }
                    i++;
                }
            }
        }
        catch (Exception ex) { Error = ex.Message; }
        finally { timeEndPeriod(1); }
    }

    // ---------- custom QuickTime MOV writer (Motion-JPEG video track) ----------
    static byte[] U32(uint v) { return new byte[] { (byte)(v >> 24), (byte)(v >> 16), (byte)(v >> 8), (byte)v }; }
    static byte[] U16(int v) { return new byte[] { (byte)(v >> 8), (byte)v }; }
    static byte[] Z(int n) { return new byte[n]; }
    static byte[] Str(string s) { return Encoding.ASCII.GetBytes(s); }
    static byte[] Pascal(string s) { return Cat(new byte[] { (byte)s.Length }, Str(s)); }
    static byte[] Cat(params byte[][] parts)
    {
        List<byte> l = new List<byte>();
        foreach (byte[] p in parts) l.AddRange(p);
        return l.ToArray();
    }
    static byte[] Atom(string type, params byte[][] kids)
    {
        byte[] body = Cat(kids);
        return Cat(U32((uint)(body.Length + 8)), Str(type), body);
    }
    static byte[] Matrix()
    {
        return Cat(U32(0x00010000), U32(0), U32(0), U32(0), U32(0x00010000), U32(0), U32(0), U32(0), U32(0x40000000));
    }

    public void Encode(string outFile)
    {
        if (Error != null) throw new Exception(Error);
        int n = times.Count;
        if (n == 0) throw new Exception("No frames were captured.");

        uint[] offs = new uint[n];
        uint[] sizes = new uint[n];

        using (FileStream fs = new FileStream(outFile, FileMode.Create, FileAccess.Write))
        using (BinaryWriter bw = new BinaryWriter(fs))
        {
            bw.Write(Atom("ftyp", Str("qt  "), U32(0), Str("qt  ")));
            long mdatPos = fs.Position;
            bw.Write(U32(0)); bw.Write(Str("mdat"));

            for (int i = 0; i < n; i++)
            {
                byte[] d = File.ReadAllBytes(Path.Combine(dir, "f_" + i.ToString("D6") + ".jpg"));
                long pos = fs.Position;
                if (pos + d.Length > uint.MaxValue) throw new Exception("Recording is too big for this simple MOV writer (4 GB limit).");
                offs[i] = (uint)pos; sizes[i] = (uint)d.Length;
                bw.Write(d);
            }
            long end = fs.Position;
            bw.Flush();
            fs.Position = mdatPos; bw.Write(U32((uint)(end - mdatPos)));
            fs.Position = end;

            // per-frame durations (timescale = 1000 units/second) so playback matches real time
            List<uint> counts = new List<uint>(); List<uint> deltas = new List<uint>();
            uint total = 0;
            for (int i = 0; i < n; i++)
            {
                long dl = (i < n - 1) ? times[i + 1] - times[i] : 1000 / fps;
                if (dl < 1) dl = 1;
                uint d = (uint)dl; total += d;
                if (deltas.Count > 0 && deltas[deltas.Count - 1] == d) counts[counts.Count - 1]++;
                else { counts.Add(1); deltas.Add(d); }
            }

            List<byte> sttsBody = new List<byte>();
            for (int i = 0; i < counts.Count; i++) { sttsBody.AddRange(U32(counts[i])); sttsBody.AddRange(U32(deltas[i])); }
            List<byte> szBody = new List<byte>();
            foreach (uint s in sizes) szBody.AddRange(U32(s));
            List<byte> coBody = new List<byte>();
            foreach (uint o in offs) coBody.AddRange(U32(o));

            byte[] entry = Atom("jpeg",
                Z(6), U16(1),            // reserved + data reference index
                U16(0), U16(0), U32(0),  // version, revision, vendor
                U32(0), U32(512),        // temporal / spatial quality
                U16(w), U16(h),
                U32(0x00480000), U32(0x00480000), // 72 dpi
                U32(0), U16(1),          // data size, frames per sample
                Z(32),                   // compressor name
                U16(24), U16(0xFFFF));   // depth, color table id

            byte[] stbl = Atom("stbl",
                Atom("stsd", U32(0), U32(1), entry),
                Atom("stts", U32(0), U32((uint)counts.Count), sttsBody.ToArray()),
                Atom("stsc", U32(0), U32(1), U32(1), U32(1), U32(1)),
                Atom("stsz", U32(0), U32(0), U32((uint)n), szBody.ToArray()),
                Atom("stco", U32(0), U32((uint)n), coBody.ToArray()));

            byte[] minf = Atom("minf",
                Atom("vmhd", U32(1), U16(0), Z(6)),
                Atom("hdlr", U32(0), Str("dhlr"), Str("alis"), U32(0), U32(0), U32(0), Pascal("Handler")),
                Atom("dinf", Atom("dref", U32(0), U32(1), Atom("alis", U32(1)))),
                stbl);

            byte[] mdia = Atom("mdia",
                Atom("mdhd", U32(0), U32(0), U32(0), U32(1000), U32(total), U16(0x55C4), U16(0)),
                Atom("hdlr", U32(0), Str("mhlr"), Str("vide"), U32(0), U32(0), U32(0), Pascal("Rei Video")),
                minf);

            byte[] trak = Atom("trak",
                Atom("tkhd", U32(3), U32(0), U32(0), U32(1), U32(0), U32(total), Z(8),
                     U16(0), U16(0), U16(0), U16(0), Matrix(), U32((uint)w << 16), U32((uint)h << 16)),
                mdia);

            byte[] moov = Atom("moov",
                Atom("mvhd", U32(0), U32(0), U32(0), U32(1000), U32(total), U32(0x00010000), U16(0x0100),
                     Z(10), Matrix(), Z(24), U32(2)),
                trak);

            bw.Write(moov);
        }
    }
}
'@

Add-Type -TypeDefinition $code -ReferencedAssemblies System.Drawing,System.Windows.Forms
[MovRecorder]::Init()   # must run before any window exists (real pixel sizes)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:fps    = 30
$script:resKey = '720p'
$script:stamp  = ''
$script:dir    = ''
$script:rec    = New-Object MovRecorder
$heights = [ordered]@{ '240p'=240; '360p'=360; '480p'=480; '720p'=720; '1080p'=1080 }
$outRoot = Join-Path ([Environment]::GetFolderPath('MyVideos')) 'Recordings'
New-Item -ItemType Directory -Force -Path $outRoot | Out-Null

# ---- main window ----
$form = New-Object Windows.Forms.Form
$form.Text = 'Screen Recorder'
$form.Size = New-Object Drawing.Size(320,210)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false

function New-Btn($text,$x,$y,$w,$color) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object Drawing.Point($x,$y)
    $b.Size = New-Object Drawing.Size($w,45)
    $b.BackColor = $color
    $b.FlatStyle = 'Flat'
    $b.Font = New-Object Drawing.Font('Segoe UI',11,[Drawing.FontStyle]::Bold)
    $form.Controls.Add($b)
    return $b
}

$btnRec  = New-Btn 'Record'   20  20 130 ([Drawing.Color]::LightCoral)
$btnStop = New-Btn 'Stop'     160 20 130 ([Drawing.Color]::LightGray)
$btnSet  = New-Btn 'Settings' 20  80 270 ([Drawing.Color]::Gainsboro)
$btnStop.Enabled = $false

$status = New-Object Windows.Forms.Label
$status.Location = New-Object Drawing.Point(20,140)
$status.Size = New-Object Drawing.Size(270,25)
$status.Text = "Ready - $($script:fps) FPS, $($script:resKey)"
$form.Controls.Add($status)

# ---- settings window ----
$btnSet.Add_Click({
    $script:sf = New-Object Windows.Forms.Form
    $script:sf.Text = 'Settings'
    $script:sf.Size = New-Object Drawing.Size(280,200)
    $script:sf.StartPosition = 'CenterParent'
    $script:sf.FormBorderStyle = 'FixedDialog'
    $script:sf.MaximizeBox = $false; $script:sf.MinimizeBox = $false

    $l1 = New-Object Windows.Forms.Label
    $l1.Text = 'FPS (24 - 50):'; $l1.Location = New-Object Drawing.Point(20,25); $l1.AutoSize = $true
    $script:num = New-Object Windows.Forms.NumericUpDown
    $script:num.Minimum = 24; $script:num.Maximum = 50; $script:num.Value = $script:fps
    $script:num.Location = New-Object Drawing.Point(130,22); $script:num.Width = 100

    $l2 = New-Object Windows.Forms.Label
    $l2.Text = 'Resolution:'; $l2.Location = New-Object Drawing.Point(20,65); $l2.AutoSize = $true
    $script:combo = New-Object Windows.Forms.ComboBox
    $script:combo.DropDownStyle = 'DropDownList'
    $heights.Keys | ForEach-Object { [void]$script:combo.Items.Add($_) }
    $script:combo.SelectedItem = $script:resKey
    $script:combo.Location = New-Object Drawing.Point(130,62); $script:combo.Width = 100

    $ok = New-Object Windows.Forms.Button
    $ok.Text = 'Save'; $ok.Location = New-Object Drawing.Point(90,105); $ok.Size = New-Object Drawing.Size(90,30)
    $ok.Add_Click({
        $script:fps = [int]$script:num.Value
        $script:resKey = [string]$script:combo.SelectedItem
        $status.Text = "Ready - $($script:fps) FPS, $($script:resKey)"
        $script:sf.Close()
    })
    $script:sf.Controls.AddRange(@($l1,$script:num,$l2,$script:combo,$ok))
    [void]$script:sf.ShowDialog($form)
})

# ---- record: grabs frames ----
$btnRec.Add_Click({
    $script:stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:dir = Join-Path $outRoot "frames_$($script:stamp)"
    New-Item -ItemType Directory -Force -Path $script:dir | Out-Null
    $script:rec.Start($script:dir, $script:fps, $heights[$script:resKey])
    $btnRec.Enabled = $false; $btnSet.Enabled = $false; $btnStop.Enabled = $true
    $status.Text = 'Recording frames...'
})

# ---- stop: mashes the frames into one MOV ----
$btnStop.Add_Click({
    $btnStop.Enabled = $false
    $status.Text = 'Making your MOV...'
    [Windows.Forms.Application]::DoEvents()

    $script:rec.StopCapture()
    $outFile = Join-Path $outRoot "recording_$($script:stamp).mov"
    try {
        $script:rec.Encode($outFile)
        Remove-Item -Recurse -Force $script:dir
        $status.Text = 'Saved to Videos\Recordings'
        Start-Process explorer.exe "/select,`"$outFile`""
    } catch {
        $status.Text = 'Oops: ' + $_.Exception.Message
    }
    $btnRec.Enabled = $true; $btnSet.Enabled = $true
})

$form.Add_FormClosing({ $script:rec.StopCapture() })

[void]$form.ShowDialog()
