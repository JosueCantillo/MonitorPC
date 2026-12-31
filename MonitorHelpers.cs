using System;
using System.IO;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

public class PowerOverlayApi {
  [DllImport("powrprof.dll", EntryPoint = "PowerGetActualOverlayScheme")]
  public static extern uint PowerGetActualOverlayScheme(out Guid activeOverlayGuid);

  [DllImport("powrprof.dll", EntryPoint = "PowerSetActiveOverlayScheme")]
  public static extern uint PowerSetActiveOverlayScheme(Guid overlaySchemeGuid);

  [DllImport("kernel32.dll")]
  static extern ulong GetTickCount64();

  public static int GetUptimeSeconds() {
    try {
      return (int)(GetTickCount64() / 1000UL);
    } catch {
      return 0;
    }
  }
}

public static class FastMetrics {
  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool GetSystemTimes(out ulong idleTime, out ulong kernelTime, out ulong userTime);

  static ulong _prevIdle = 0;
  static ulong _prevKernel = 0;
  static ulong _prevUser = 0;
  static bool _hasPrev = false;

  static volatile bool _diskInitStarted = false;
  static PerformanceCounter _diskCounter = null;
  static float _lastDiskPct = 0f;

  static volatile bool _wlanRefreshing = false;
  static string _wlanRaw = "";

  static volatile bool _gpuInitStarted = false;
  static volatile bool _gpuAvailable = false;
  static double _totalGpuPct = 0.0;
  static ConcurrentDictionary<int, double> _gpuByPid = new ConcurrentDictionary<int, double>();

  public static void PrimeAll() {
    ulong i, k, u;
    if (GetSystemTimes(out i, out k, out u)) {
      _prevIdle = i;
      _prevKernel = k;
      _prevUser = u;
      _hasPrev = true;
    }
    StartDiskCounterAsync();
    StartWlanRefreshAsync();
    StartGpuMonitorAsync();
  }

  public static void StartGpuMonitorAsync() {
    if (_gpuInitStarted) return;
    _gpuInitStarted = true;
    Task.Run(() => {
      try {
        if (!PerformanceCounterCategory.Exists("GPU Engine")) return;
        var cat = new PerformanceCounterCategory("GPU Engine");
        var prevSamples = new Dictionary<string, CounterSample>(StringComparer.OrdinalIgnoreCase);

        while (true) {
          try {
            InstanceDataCollectionCollection idcc = cat.ReadCategory();
            if (idcc != null && idcc.Contains("Utilization Percentage")) {
              InstanceDataCollection col = idcc["Utilization Percentage"];
              var nextSamples = new Dictionary<string, CounterSample>(col.Count, StringComparer.OrdinalIgnoreCase);
              var byPid = new Dictionary<int, double>();
              var byEng = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase);

              foreach (System.Collections.DictionaryEntry de in col) {
                string key = de.Key as string;
                InstanceData inst = de.Value as InstanceData;
                if (string.IsNullOrEmpty(key) || inst == null) continue;
                CounterSample cur = inst.Sample;
                nextSamples[key] = cur;

                CounterSample old;
                if (prevSamples.TryGetValue(key, out old)) {
                  float val = 0f;
                  try { val = CounterSample.Calculate(old, cur); } catch {}
                  if (val > 0.05f && !float.IsNaN(val) && !float.IsInfinity(val)) {
                    if (val > 100f) val = 100f;
                    // Parse "pid_1234_..._engtype_3D"
                    if (key.StartsWith("pid_", StringComparison.OrdinalIgnoreCase)) {
                      int us2 = key.IndexOf('_', 4);
                      if (us2 > 4) {
                        int pid;
                        if (int.TryParse(key.Substring(4, us2 - 4), out pid)) {
                          double curPidVal;
                          byPid.TryGetValue(pid, out curPidVal);
                          byPid[pid] = Math.Min(100.0, curPidVal + val);
                        }
                      }
                    }
                    int engIdx = key.IndexOf("_engtype_", StringComparison.OrdinalIgnoreCase);
                    if (engIdx >= 0) {
                      string eng = key.Substring(engIdx + 9);
                      double curEngVal;
                      byEng.TryGetValue(eng, out curEngVal);
                      byEng[eng] = curEngVal + val;
                    }
                  }
                }
              }

              if (prevSamples.Count > 0) {
                double maxEng = 0.0;
                foreach (double ev in byEng.Values) {
                  if (ev > maxEng) maxEng = ev;
                }
                if (maxEng > 100.0) maxEng = 100.0;
                _totalGpuPct = Math.Round(maxEng, 1);

                var newMap = new ConcurrentDictionary<int, double>();
                foreach (KeyValuePair<int, double> kv in byPid) {
                  newMap[kv.Key] = Math.Round(kv.Value, 1);
                }
                _gpuByPid = newMap;
                _gpuAvailable = true;
              }
              prevSamples = nextSamples;
            }
          } catch {}
          Thread.Sleep(1400);
        }
      } catch {}
    });
  }

  public static double GetGpuPercent() {
    return _totalGpuPct;
  }

  public static bool IsGpuAvailable() {
    return _gpuAvailable;
  }

  public static double GetProcessGpuPercent(int pid) {
    double v;
    if (_gpuByPid.TryGetValue(pid, out v)) return v;
    return 0.0;
  }

  public static double GetCpuPercent() {
    ulong i, k, u;
    if (!GetSystemTimes(out i, out k, out u)) return 0.0;
    if (!_hasPrev) {
      _prevIdle = i; _prevKernel = k; _prevUser = u; _hasPrev = true;
      return 0.0;
    }
    ulong dIdle = i - _prevIdle;
    ulong dKernel = k - _prevKernel;
    ulong dUser = u - _prevUser;
    _prevIdle = i; _prevKernel = k; _prevUser = u;
    ulong total = dKernel + dUser;
    if (total == 0) return 0.0;
    double busy = (double)(total - dIdle) * 100.0 / (double)total;
    if (busy < 0.0) busy = 0.0;
    if (busy > 100.0) busy = 100.0;
    return Math.Round(busy, 1);
  }

  public static void StartDiskCounterAsync() {
    if (_diskInitStarted) return;
    _diskInitStarted = true;
    Task.Run(() => {
      try {
        var pc = new PerformanceCounter("PhysicalDisk", "% Disk Time", "_Total");
        pc.NextValue();
        _diskCounter = pc;
      } catch {}
    });
  }

  public static double GetDiskActivePercent() {
    var pc = _diskCounter;
    if (pc == null) return 0.0;
    try {
      float v = pc.NextValue();
      if (v < 0f) v = 0f;
      if (v > 100f) v = 100f;
      _lastDiskPct = v;
      return Math.Round(v, 1);
    } catch {
      return Math.Round(_lastDiskPct, 1);
    }
  }

  public static void StartWlanRefreshAsync() {
    if (_wlanRefreshing) return;
    _wlanRefreshing = true;
    Task.Run(() => {
      try {
        var psi = new ProcessStartInfo();
        psi.FileName = "netsh.exe";
        psi.Arguments = "wlan show interfaces";
        psi.RedirectStandardOutput = true;
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        using (var p = Process.Start(psi)) {
          if (p != null) {
            string txt = p.StandardOutput.ReadToEnd();
            p.WaitForExit(3000);
            if (!string.IsNullOrEmpty(txt)) _wlanRaw = txt;
          }
        }
      } catch {}
      finally {
        _wlanRefreshing = false;
      }
    });
  }

  public static string GetWlanRaw() {
    return _wlanRaw ?? "";
  }
}

public class BigFileItem {
  public string Name;
  public string Path;
  public string Dir;
  public long Bytes;
}

public class DiskEntryItem {
  public string Name;
  public string Path;
  public bool IsDir;
  public long Bytes;
}

public static class DiskMapEngine {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  struct WIN32_FIND_DATA {
    public uint dwFileAttributes;
    public System.Runtime.InteropServices.ComTypes.FILETIME ftCreationTime;
    public System.Runtime.InteropServices.ComTypes.FILETIME ftLastAccessTime;
    public System.Runtime.InteropServices.ComTypes.FILETIME ftLastWriteTime;
    public uint nFileSizeHigh;
    public uint nFileSizeLow;
    public uint dwReserved0;
    public uint dwReserved1;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
    public string cFileName;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)]
    public string cAlternateFileName;
  }

  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern IntPtr FindFirstFileEx(string lpFileName, int fInfoLevelId, out WIN32_FIND_DATA lpFindFileData, int fSearchOp, IntPtr lpSearchFilter, int dwAdditionalFlags);

  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern bool FindNextFile(IntPtr hFindFile, out WIN32_FIND_DATA lpFindFileData);

  [DllImport("kernel32.dll", SetLastError = true)]
  static extern bool FindClose(IntPtr hFindFile);

  const uint FILE_ATTRIBUTE_DIRECTORY = 0x10;
  const uint FILE_ATTRIBUTE_REPARSE_POINT = 0x400;
  static readonly IntPtr INVALID_HANDLE = new IntPtr(-1);

  static readonly object _lock = new object();
  static ConcurrentDictionary<string, long> _dirSizes = new ConcurrentDictionary<string, long>(StringComparer.OrdinalIgnoreCase);
  static ConcurrentBag<BigFileItem> _bigFiles = new ConcurrentBag<BigFileItem>();

  public static volatile bool IsScanning = false;
  public static volatile bool HasResult = false;
  public static string CurrentRoot = "C:\\";
  public static long ScannedBytes = 0;
  public static int ScannedDirs = 0;
  public static long ElapsedMs = 0;
  public static string LastFinished = "";

  static string Norm(string p) {
    if (string.IsNullOrEmpty(p)) return "C:\\";
    string s = p.Trim();
    if (s.Length == 2 && s[1] == ':') s += "\\";
    if (s.Length > 3 && s.EndsWith("\\")) s = s.TrimEnd('\\');
    return s;
  }

  static long ScanNodeRecursive(string dir) {
    long ownFiles = 0;
    var subDirs = new List<string>();
    WIN32_FIND_DATA data;
    string pattern = dir.EndsWith("\\") ? (dir + "*") : (dir + "\\*");
    if (!pattern.StartsWith("\\\\?\\")) pattern = "\\\\?\\" + pattern;

    IntPtr h = FindFirstFileEx(pattern, 1, out data, 0, IntPtr.Zero, 2);
    if (h != INVALID_HANDLE) {
      try {
        do {
          string name = data.cFileName;
          if (name == "." || name == "..") continue;
          if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
          string full = dir.EndsWith("\\") ? (dir + name) : (dir + "\\" + name);
          if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            subDirs.Add(full);
          } else {
            long sz = ((long)data.nFileSizeHigh << 32) | (long)data.nFileSizeLow;
            ownFiles += sz;
            if (sz >= 200L * 1024L * 1024L) {
              _bigFiles.Add(new BigFileItem { Name = name, Path = full, Dir = dir, Bytes = sz });
            }
          }
        } while (FindNextFile(h, out data));
      } finally {
        FindClose(h);
      }
    }

    if (ownFiles > 0) Interlocked.Add(ref ScannedBytes, ownFiles);
    Interlocked.Increment(ref ScannedDirs);

    long total = ownFiles;
    for (int i = 0; i < subDirs.Count; i++) {
      total += ScanNodeRecursive(subDirs[i]);
    }
    _dirSizes[Norm(dir)] = total;
    return total;
  }

  public static bool StartScan(string rootPath) {
    string root = Norm(rootPath);
    lock (_lock) {
      if (IsScanning) return false;
      IsScanning = true;
      HasResult = false;
      CurrentRoot = root;
      ScannedBytes = 0;
      ScannedDirs = 0;
      ElapsedMs = 0;
    }

    Task.Run(() => {
      var sw = Stopwatch.StartNew();
      _dirSizes = new ConcurrentDictionary<string, long>(StringComparer.OrdinalIgnoreCase);
      _bigFiles = new ConcurrentBag<BigFileItem>();

      try {
        long rootFiles = 0;
        var level1 = new List<string>();
        WIN32_FIND_DATA data;
        string pattern = "\\\\?\\" + (root.EndsWith("\\") ? (root + "*") : (root + "\\*"));
        IntPtr h = FindFirstFileEx(pattern, 1, out data, 0, IntPtr.Zero, 2);
        if (h != INVALID_HANDLE) {
          try {
            do {
              string name = data.cFileName;
              if (name == "." || name == "..") continue;
              if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
              string full = root.EndsWith("\\") ? (root + name) : (root + "\\" + name);
              if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
                level1.Add(full);
              } else {
                long sz = ((long)data.nFileSizeHigh << 32) | (long)data.nFileSizeLow;
                rootFiles += sz;
                if (sz >= 200L * 1024L * 1024L) {
                  _bigFiles.Add(new BigFileItem { Name = name, Path = full, Dir = root, Bytes = sz });
                }
              }
            } while (FindNextFile(h, out data));
          } finally {
            FindClose(h);
          }
        }
        if (rootFiles > 0) Interlocked.Add(ref ScannedBytes, rootFiles);

        var workItems = new List<string>();
        var level1DirectFiles = new ConcurrentDictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        var level1Children = new ConcurrentDictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);

        foreach (string d1 in level1) {
          long d1Files = 0;
          var kids = new List<string>();
          string p1 = "\\\\?\\" + d1 + "\\*";
          IntPtr h1 = FindFirstFileEx(p1, 1, out data, 0, IntPtr.Zero, 2);
          if (h1 != INVALID_HANDLE) {
            try {
              do {
                string name = data.cFileName;
                if (name == "." || name == "..") continue;
                if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
                string full = d1 + "\\" + name;
                if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
                  kids.Add(full);
                  workItems.Add(full);
                } else {
                  long sz = ((long)data.nFileSizeHigh << 32) | (long)data.nFileSizeLow;
                  d1Files += sz;
                  if (sz >= 200L * 1024L * 1024L) {
                    _bigFiles.Add(new BigFileItem { Name = name, Path = full, Dir = d1, Bytes = sz });
                  }
                }
              } while (FindNextFile(h1, out data));
            } finally {
              FindClose(h1);
            }
          }
          if (d1Files > 0) Interlocked.Add(ref ScannedBytes, d1Files);
          level1DirectFiles[Norm(d1)] = d1Files;
          level1Children[Norm(d1)] = kids;
        }

        int dop = Math.Max(4, Math.Min(12, Environment.ProcessorCount));
        Parallel.ForEach(workItems, new ParallelOptions { MaxDegreeOfParallelism = dop }, item => {
          ScanNodeRecursive(item);
        });

        long grandTotal = rootFiles;
        foreach (string d1 in level1) {
          string key = Norm(d1);
          long sum = level1DirectFiles.ContainsKey(key) ? level1DirectFiles[key] : 0;
          List<string> kids;
          if (level1Children.TryGetValue(key, out kids)) {
            foreach (string k in kids) {
              long ks;
              if (_dirSizes.TryGetValue(Norm(k), out ks)) sum += ks;
            }
          }
          _dirSizes[key] = sum;
          grandTotal += sum;
        }
        _dirSizes[root] = grandTotal;
        HasResult = true;
        LastFinished = DateTime.Now.ToString("HH:mm:ss");
      } catch {}
      finally {
        sw.Stop();
        ElapsedMs = sw.ElapsedMilliseconds;
        IsScanning = false;
      }
    });

    return true;
  }

  public static List<DiskEntryItem> Browse(string targetDir) {
    string dir = Norm(targetDir);
    var list = new List<DiskEntryItem>();
    WIN32_FIND_DATA data;
    string pattern = "\\\\?\\" + (dir.EndsWith("\\") ? (dir + "*") : (dir + "\\*"));
    IntPtr h = FindFirstFileEx(pattern, 1, out data, 0, IntPtr.Zero, 2);
    if (h != INVALID_HANDLE) {
      try {
        do {
          string name = data.cFileName;
          if (name == "." || name == "..") continue;
          if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
          string full = dir.EndsWith("\\") ? (dir + name) : (dir + "\\" + name);
          if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            long sz;
            if (!_dirSizes.TryGetValue(Norm(full), out sz)) sz = 0;
            list.Add(new DiskEntryItem { Name = name, Path = full, IsDir = true, Bytes = sz });
          } else {
            long sz = ((long)data.nFileSizeHigh << 32) | (long)data.nFileSizeLow;
            list.Add(new DiskEntryItem { Name = name, Path = full, IsDir = false, Bytes = sz });
          }
        } while (FindNextFile(h, out data));
      } finally {
        FindClose(h);
      }
    }
    list.Sort((a, b) => b.Bytes.CompareTo(a.Bytes));
    if (list.Count > 40) list = list.GetRange(0, 40);
    return list;
  }

  public static long GetCachedDirSize(string targetDir) {
    long sz;
    if (_dirSizes.TryGetValue(Norm(targetDir), out sz)) return sz;
    return 0;
  }

  public static List<BigFileItem> GetTopBigFiles(int maxCount) {
    var arr = new List<BigFileItem>(_bigFiles);
    arr.Sort((a, b) => b.Bytes.CompareTo(a.Bytes));
    if (arr.Count > maxCount) arr = arr.GetRange(0, maxCount);
    return arr;
  }

  public static long GetFolderSizeFast(string rootDir, int maxMs) {
    if (string.IsNullOrEmpty(rootDir) || !Directory.Exists(rootDir)) return 0;
    var sw = Stopwatch.StartNew();
    long total = 0;
    var stack = new Stack<string>(128);
    stack.Push(rootDir);
    WIN32_FIND_DATA data;
    while (stack.Count > 0) {
      if (sw.ElapsedMilliseconds > maxMs) break;
      string dir = stack.Pop();
      string pattern = dir.EndsWith("\\") ? (dir + "*") : (dir + "\\*");
      if (!pattern.StartsWith("\\\\?\\")) pattern = "\\\\?\\" + pattern;
      IntPtr h = FindFirstFileEx(pattern, 1, out data, 0, IntPtr.Zero, 2);
      if (h == INVALID_HANDLE) continue;
      try {
        do {
          string name = data.cFileName;
          if (name == "." || name == "..") continue;
          if ((data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) continue;
          if ((data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            stack.Push(dir.EndsWith("\\") ? (dir + name) : (dir + "\\" + name));
          } else {
            total += ((long)data.nFileSizeHigh << 32) | (long)data.nFileSizeLow;
          }
        } while (FindNextFile(h, out data));
      } finally {
        FindClose(h);
      }
    }
    return total;
  }

  public static int PingOnceMs(string host, int timeoutMs) {
    try {
      using (var p = new System.Net.NetworkInformation.Ping()) {
        var r = p.Send(host, timeoutMs);
        if (r != null && r.Status == System.Net.NetworkInformation.IPStatus.Success) {
          return (int)r.RoundtripTime;
        }
      }
    } catch {}
    return -1;
  }

  public static int[] PingManyParallel(string[] hosts, int timeoutMs) {
    var results = new int[hosts.Length];
    Parallel.For(0, hosts.Length, i => {
      results[i] = PingOnceMs(hosts[i], timeoutMs);
    });
    return results;
  }
}
