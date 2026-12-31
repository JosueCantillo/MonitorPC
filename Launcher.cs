using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

[assembly: AssemblyTitle("MonitorPC")]
[assembly: AssemblyDescription("Monitor, Optimizador y Modo Juego para Windows")]
[assembly: AssemblyProduct("MonitorPC")]
[assembly: AssemblyVersion("1.1.3.0")]
[assembly: AssemblyFileVersion("1.1.3.0")]

namespace MonitorPC {
  static class NativeMethods {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SetDllDirectory(string lpPathName);

    [DllImport("dwmapi.dll")]
    public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();
  }

  static class Program {
    public const string APP_VERSION = "1.1.3";
    static string _runtimeDir = "";

    [STAThread]
    static void Main() {
      try { NativeMethods.SetProcessDPIAware(); } catch {}
      Application.EnableVisualStyles();
      Application.SetCompatibleTextRenderingDefault(false);

      string selfExe = Assembly.GetExecutingAssembly().Location;
      string baseDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "MonitorPC"
      );
      _runtimeDir = Path.Combine(baseDir, "runtime_" + APP_VERSION);
      string profileDir = Path.Combine(baseDir, "WebView2Profile");
      string pidFile = Path.Combine(baseDir, "server.pid");
      Directory.CreateDirectory(_runtimeDir);
      Directory.CreateDirectory(profileDir);

      // Fast kill of any prior MonitorPC server via PID file (~2 ms, zero PowerShell spawn)
      StopPreviousServerFast(pidFile);

      string htmlPath = Path.Combine(_runtimeDir, "index.html");
      string psPath = Path.Combine(_runtimeDir, "server.ps1");
      string helpersPath = Path.Combine(_runtimeDir, "MonitorHelpers.dll");

      try {
        ExtractTextResourceIfChanged("index.html", htmlPath, false);
        ExtractTextResourceIfChanged("server.ps1", psPath, true);
        ExtractBinaryResourceIfChanged("MonitorHelpers.dll", helpersPath);
        ExtractBinaryResourceIfChanged("Microsoft.Web.WebView2.Core.dll", Path.Combine(_runtimeDir, "Microsoft.Web.WebView2.Core.dll"));
        ExtractBinaryResourceIfChanged("Microsoft.Web.WebView2.WinForms.dll", Path.Combine(_runtimeDir, "Microsoft.Web.WebView2.WinForms.dll"));
        ExtractBinaryResourceIfChanged("WebView2Loader.dll", Path.Combine(_runtimeDir, "WebView2Loader.dll"));
      } catch (Exception ex) {
        MessageBox.Show("No se pudieron preparar los archivos de MonitorPC:\n" + ex.Message, "MonitorPC", MessageBoxButtons.OK, MessageBoxIcon.Error);
        return;
      }

      try { NativeMethods.SetDllDirectory(_runtimeDir); } catch {}
      AppDomain.CurrentDomain.AssemblyResolve += OnResolveAssembly;

      int port = FindAvailablePort(8765);
      string url = "http://localhost:" + port + "/";

      Process serverProc = StartHiddenServer(psPath, htmlPath, helpersPath, selfExe, port);
      if (serverProc == null) {
        MessageBox.Show("No se pudo iniciar el motor local de MonitorPC.", "MonitorPC", MessageBoxButtons.OK, MessageBoxIcon.Error);
        return;
      }

      try {
        bool usedNative = RunNativeWindow(selfExe, url, profileDir, serverProc);
        if (!usedNative && !serverProc.HasExited) {
          RunFallbackBrowserLoop(url, Path.Combine(baseDir, "AppProfile"), serverProc);
        }
      } finally {
        KillQuiet(serverProc);
      }
    }

    static Assembly OnResolveAssembly(object sender, ResolveEventArgs args) {
      try {
        string simpleName = new AssemblyName(args.Name).Name;
        string candidate = Path.Combine(_runtimeDir, simpleName + ".dll");
        if (File.Exists(candidate)) return Assembly.LoadFrom(candidate);
      } catch {}
      return null;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static bool RunNativeWindow(string selfExe, string url, string profileDir, Process serverProc) {
      try {
        using (var form = new MonitorWindow(selfExe, url, profileDir, serverProc)) {
          Application.Run(form);
          return !form.FallbackRequested;
        }
      } catch {
        return false;
      }
    }

    static void StopPreviousServerFast(string pidFile) {
      try {
        if (!File.Exists(pidFile)) return;
        string raw = File.ReadAllText(pidFile, Encoding.ASCII).Trim();
        int pid;
        if (int.TryParse(raw, out pid) && pid > 0) {
          try {
            Process old = Process.GetProcessById(pid);
            if (old != null && !old.HasExited && old.ProcessName.Equals("powershell", StringComparison.OrdinalIgnoreCase)) {
              old.Kill();
              old.WaitForExit(800);
            }
          } catch {}
        }
      } catch {}
    }

    static Stream OpenEmbeddedResource(string resName) {
      Assembly asm = Assembly.GetExecutingAssembly();
      Stream s = asm.GetManifestResourceStream(resName);
      if (s != null) return s;
      foreach (string n in asm.GetManifestResourceNames()) {
        if (n.EndsWith(resName, StringComparison.OrdinalIgnoreCase)) {
          return asm.GetManifestResourceStream(n);
        }
      }
      throw new FileNotFoundException("Recurso no encontrado: " + resName);
    }

    static void ExtractTextResourceIfChanged(string resName, string destPath, bool withUtf8Bom) {
      using (Stream stream = OpenEmbeddedResource(resName))
      using (var sr = new StreamReader(stream, Encoding.UTF8)) {
        string text = sr.ReadToEnd();
        byte[] desired = new UTF8Encoding(withUtf8Bom).GetBytes(text);
        if (withUtf8Bom) {
          byte[] bom = new byte[] { 0xEF, 0xBB, 0xBF };
          byte[] combined = new byte[bom.Length + desired.Length];
          Buffer.BlockCopy(bom, 0, combined, 0, bom.Length);
          Buffer.BlockCopy(desired, 0, combined, bom.Length, desired.Length);
          desired = combined;
        }
        if (File.Exists(destPath) && new FileInfo(destPath).Length == desired.Length) {
          return;
        }
        File.WriteAllBytes(destPath, desired);
      }
    }

    static void ExtractBinaryResourceIfChanged(string resName, string destPath) {
      using (Stream stream = OpenEmbeddedResource(resName)) {
        if (File.Exists(destPath) && new FileInfo(destPath).Length == stream.Length) {
          return;
        }
        using (var fs = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None)) {
          stream.CopyTo(fs);
        }
      }
    }

    static int FindAvailablePort(int startPort) {
      for (int p = startPort; p < startPort + 30; p++) {
        TcpListener l = null;
        try {
          l = new TcpListener(IPAddress.Loopback, p);
          l.Start();
          return p;
        } catch {}
        finally {
          if (l != null) { try { l.Stop(); } catch {} }
        }
      }
      return startPort;
    }

    static Process StartHiddenServer(string psPath, string htmlPath, string helpersPath, string selfExe, int port) {
      try {
        var psi = new ProcessStartInfo();
        psi.FileName = "powershell.exe";
        psi.Arguments =
          "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + psPath + "\"" +
          " -Port " + port +
          " -HtmlPath \"" + htmlPath + "\"" +
          " -HelpersDll \"" + helpersPath + "\"" +
          " -ExePath \"" + selfExe + "\"" +
          " -AppVersion \"" + APP_VERSION + "\"" +
          " -ManagedByLauncher";
        psi.CreateNoWindow = true;
        psi.UseShellExecute = false;
        psi.WindowStyle = ProcessWindowStyle.Hidden;
        return Process.Start(psi);
      } catch {
        return null;
      }
    }

    public static bool WaitForServerReady(string healthUrl, Process serverProc, int timeoutMs) {
      var sw = Stopwatch.StartNew();
      while (sw.ElapsedMilliseconds < timeoutMs) {
        if (serverProc.HasExited) return false;
        try {
          var req = (HttpWebRequest)WebRequest.Create(healthUrl);
          req.Timeout = 400;
          req.Proxy = null;
          using (var resp = (HttpWebResponse)req.GetResponse()) {
            if (resp.StatusCode == HttpStatusCode.OK) return true;
          }
        } catch {}
        Thread.Sleep(80);
      }
      return false;
    }

    public static bool IsGameWatchActive(string healthUrl) {
      try {
        var req = (HttpWebRequest)WebRequest.Create(healthUrl);
        req.Timeout = 1000;
        req.Proxy = null;
        using (var resp = (HttpWebResponse)req.GetResponse())
        using (var sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) {
          string body = sr.ReadToEnd();
          return body.IndexOf("\"gameWatchActive\":true", StringComparison.OrdinalIgnoreCase) >= 0;
        }
      } catch {
        return false;
      }
    }

    static void RunFallbackBrowserLoop(string url, string profileDir, Process serverProc) {
      Directory.CreateDirectory(profileDir);
      if (!WaitForServerReady(url + "api/health", serverProc, 15000)) return;
      string[] candidates = new string[] {
        @"C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
        @"C:\Program Files\Microsoft\Edge\Application\msedge.exe",
        @"C:\Program Files\Google\Chrome\Application\chrome.exe",
        @"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe"
      };
      string browserExe = null;
      foreach (string c in candidates) {
        if (File.Exists(c)) { browserExe = c; break; }
      }
      while (!serverProc.HasExited) {
        Process uiProc = null;
        if (!string.IsNullOrEmpty(browserExe)) {
          try {
            var psi = new ProcessStartInfo();
            psi.FileName = browserExe;
            psi.Arguments =
              "--app=\"" + url + "\"" +
              " --user-data-dir=\"" + profileDir + "\"" +
              " --window-size=1460,820" +
              " --disable-extensions --disable-sync --disable-component-extensions-with-background-pages" +
              " --disable-features=msHubApps,msEdgeSidebarV2" +
              " --no-first-run --no-default-browser-check";
            psi.UseShellExecute = false;
            uiProc = Process.Start(psi);
          } catch {}
        }
        if (uiProc != null) {
          uiProc.WaitForExit();
        } else {
          try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch {}
          serverProc.WaitForExit();
          break;
        }
        if (serverProc.HasExited) break;
        if (IsGameWatchActive(url + "api/health")) {
          while (!serverProc.HasExited && IsGameWatchActive(url + "api/health")) {
            Thread.Sleep(2500);
          }
          if (serverProc.HasExited) break;
          Thread.Sleep(400);
          continue;
        }
        break;
      }
    }

    static void KillQuiet(Process p) {
      try {
        if (p != null && !p.HasExited) p.Kill();
      } catch {}
    }
  }

  sealed class MonitorWindow : Form {
    readonly string _url;
    readonly string _healthUrl;
    readonly string _profileDir;
    readonly Process _serverProc;
    readonly Panel _splashPanel;
    readonly Label _splashStatus;
    readonly WebView2 _webView;
    readonly System.Windows.Forms.Timer _sleepTimer;
    bool _allowRealClose = false;
    bool _inSleepWatch = false;
    bool _checkingSleep = false;

    public bool FallbackRequested { get; private set; }

    public MonitorWindow(string selfExe, string url, string profileDir, Process serverProc) {
      _url = url;
      _healthUrl = url + "api/health";
      _profileDir = profileDir;
      _serverProc = serverProc;
      FallbackRequested = false;

      Text = "MonitorPC  v" + Program.APP_VERSION;
      StartPosition = FormStartPosition.Manual;
      BackColor = Color.FromArgb(18, 19, 21);
      ForeColor = Color.FromArgb(236, 237, 239);
      MinimumSize = new Size(540, 420);

      Screen activeScreen = Screen.FromPoint(Cursor.Position);
      Rectangle wa = activeScreen.WorkingArea;
      bool compactMonitor = (wa.Width <= 1380 || wa.Height <= 800);

      int targetW = compactMonitor
        ? Math.Max(540, Math.Min(wa.Width - 24, (int)(wa.Width * 0.94)))
        : Math.Min(1920, Math.Max(1040, (int)(wa.Width * 0.90)));
      int targetH = compactMonitor
        ? Math.Max(420, Math.Min(wa.Height - 24, (int)(wa.Height * 0.92)))
        : Math.Min(1040, Math.Max(660, (int)(wa.Height * 0.90)));

      Size = new Size(targetW, targetH);
      Location = new Point(
        wa.Left + Math.Max(0, (wa.Width - targetW) / 2),
        wa.Top + Math.Max(0, (wa.Height - targetH) / 2)
      );
      if (compactMonitor) {
        WindowState = FormWindowState.Maximized;
      }

      try {
        Icon appIcon = Icon.ExtractAssociatedIcon(selfExe);
        if (appIcon != null) Icon = appIcon;
      } catch {}

      _webView = new WebView2();
      _webView.Dock = DockStyle.Fill;
      _webView.Visible = false;
      _webView.DefaultBackgroundColor = Color.FromArgb(18, 19, 21);
      Controls.Add(_webView);

      _splashPanel = new Panel();
      _splashPanel.Dock = DockStyle.Fill;
      _splashPanel.BackColor = Color.FromArgb(18, 19, 21);

      var titleLbl = new Label();
      titleLbl.Text = "MonitorPC";
      titleLbl.Font = new Font("Segoe UI", 22f, FontStyle.Bold);
      titleLbl.ForeColor = Color.FromArgb(236, 237, 239);
      titleLbl.AutoSize = false;
      titleLbl.TextAlign = ContentAlignment.MiddleCenter;
      titleLbl.Height = 46;
      titleLbl.Dock = DockStyle.Top;

      _splashStatus = new Label();
      _splashStatus.Text = "Iniciando motor en tiempo real…";
      _splashStatus.Font = new Font("Segoe UI", 10f, FontStyle.Regular);
      _splashStatus.ForeColor = Color.FromArgb(143, 179, 154);
      _splashStatus.AutoSize = false;
      _splashStatus.TextAlign = ContentAlignment.MiddleCenter;
      _splashStatus.Height = 28;
      _splashStatus.Dock = DockStyle.Top;

      var centerBox = new Panel();
      centerBox.Size = new Size(380, 90);
      centerBox.BackColor = Color.Transparent;
      centerBox.Controls.Add(_splashStatus);
      centerBox.Controls.Add(titleLbl);
      _splashPanel.Controls.Add(centerBox);
      _splashPanel.Resize += delegate {
        centerBox.Left = Math.Max(0, (_splashPanel.ClientSize.Width - centerBox.Width) / 2);
        centerBox.Top = Math.Max(0, (_splashPanel.ClientSize.Height - centerBox.Height) / 2);
      };

      Controls.Add(_splashPanel);
      _splashPanel.BringToFront();

      _sleepTimer = new System.Windows.Forms.Timer();
      _sleepTimer.Interval = 2500;
      _sleepTimer.Tick += OnSleepTimerTick;

      HandleCreated += delegate { ApplyDarkTitleBar(); };
      Shown += OnFormShown;
      FormClosing += OnFormClosing;
    }

    void ApplyDarkTitleBar() {
      try {
        int dark = 1;
        if (NativeMethods.DwmSetWindowAttribute(Handle, 20, ref dark, 4) != 0) {
          NativeMethods.DwmSetWindowAttribute(Handle, 19, ref dark, 4);
        }
      } catch {}
    }

    async void OnFormShown(object sender, EventArgs e) {
      try {
        // Start waiting for local HTTP engine AND initializing WebView2 IN PARALLEL
        Task<bool> serverTask = Task.Run(() => Program.WaitForServerReady(_healthUrl, _serverProc, 18000));

        var envOpts = new CoreWebView2EnvironmentOptions("--disable-extensions --disable-sync --no-first-run");
        Task<CoreWebView2Environment> envTask = CoreWebView2Environment.CreateAsync(null, _profileDir, envOpts);

        CoreWebView2Environment env = await envTask;
        await _webView.EnsureCoreWebView2Async(env);

        CoreWebView2Settings st = _webView.CoreWebView2.Settings;
        st.AreDefaultContextMenusEnabled = false;
        st.IsStatusBarEnabled = false;
        st.AreBrowserAcceleratorKeysEnabled = false;
        st.IsZoomControlEnabled = false;
        st.AreDevToolsEnabled = false;
        st.IsBuiltInErrorPageEnabled = false;

        _webView.CoreWebView2.WindowCloseRequested += OnWebWindowCloseRequested;
        _webView.NavigationCompleted += OnNavigationCompleted;

        bool ready = await serverTask;
        if (!ready) {
          _splashStatus.Text = "El servicio local tardó demasiado en responder.";
          return;
        }

        _webView.Source = new Uri(_url);
      } catch {
        // WebView2 Runtime missing or unavailable -> fall back seamlessly to clean browser window
        FallbackRequested = true;
        _allowRealClose = true;
        Close();
      }
    }

    void OnNavigationCompleted(object sender, CoreWebView2NavigationCompletedEventArgs e) {
      _webView.Visible = true;
      _splashPanel.Visible = false;
      _webView.BringToFront();
    }

    void OnWebWindowCloseRequested(object sender, object e) {
      if (!_serverProc.HasExited && Program.IsGameWatchActive(_healthUrl)) {
        EnterGameSleepMode();
      } else {
        _allowRealClose = true;
        Close();
      }
    }

    void OnFormClosing(object sender, FormClosingEventArgs e) {
      if (!_allowRealClose && e.CloseReason == CloseReason.UserClosing && !_serverProc.HasExited && Program.IsGameWatchActive(_healthUrl)) {
        e.Cancel = true;
        EnterGameSleepMode();
        return;
      }
      _sleepTimer.Stop();
    }

    void EnterGameSleepMode() {
      if (_inSleepWatch) return;
      _inSleepWatch = true;
      Hide();
      _sleepTimer.Start();
    }

    async void OnSleepTimerTick(object sender, EventArgs e) {
      if (_checkingSleep) return;
      _checkingSleep = true;
      try {
        if (_serverProc.HasExited) {
          _sleepTimer.Stop();
          _allowRealClose = true;
          Close();
          return;
        }
        bool stillWatching = await Task.Run(() => Program.IsGameWatchActive(_healthUrl));
        if (!stillWatching) {
          _sleepTimer.Stop();
          _inSleepWatch = false;
          Show();
          if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
          Activate();
          try { _webView.CoreWebView2.Reload(); } catch {}
        }
      } finally {
        _checkingSleep = false;
      }
    }
  }
}
