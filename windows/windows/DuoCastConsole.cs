// DuoCastConsole.cs — DuoCast Windows 控制台（WPF / .NET Framework 4.8，C# 5 兼容）
// 功能：
//  1) 接收 Mac 画面（启动/停止 DuoCastReceiver.exe，显示器/全屏/窗口/键鼠回传）；
//  2) 投屏到 Mac（局域网发现 Mac 接收端，选择设备与分辨率/帧率/码率，启动/停止 DuoCastSender.exe）；
//  3) 常驻 UDP 47779 发现应答器，向 Mac 端广播本机身份与忙闲状态。

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Management;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Markup;
using System.Windows.Media;
using Ellipse = System.Windows.Shapes.Ellipse;
using System.Windows.Resources;
using System.Windows.Threading;
using Forms = System.Windows.Forms;
using Microsoft.Win32;

namespace DuoCastConsole
{
    public class DeviceInfo
    {
        public string Id = "";
        public string Name = "";
        public string Model = "";
        public string Ip = "";
        public int Port = 47777;
        public int DiscoverPort = 47779;
        public int Width = 0, Height = 0, Refresh = 60, Monitors = 1;
        public string App = "";
        public string Gpu = "";
        public bool Busy = false;
        public bool Hdr = false;
        public DateTime LastSeen = DateTime.Now;
    }

    public static class Program
    {
        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [STAThread]
        public static void Main()
        {
            Application app = new Application();
            app.ShutdownMode = ShutdownMode.OnMainWindowClose;
            Window win = null;
            try
            {
                Stream rs = typeof(Program).Assembly.GetManifestResourceStream("console.xaml");
                if (rs != null)
                {
                    win = (Window)XamlReader.Load(rs);
                }
                else
                {
                    string xamlPath = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "console.xaml");
                    if (File.Exists(xamlPath)) win = (Window)XamlReader.Load(File.OpenRead(xamlPath));
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show("界面加载失败：" + ex.ToString(), "DuoCast");
                return;
            }
            if (win == null)
            {
                MessageBox.Show("缺少界面资源 console.xaml，无法启动 DuoCast 控制台。", "DuoCast");
                return;
            }
            ConsoleController ctrl = new ConsoleController(win);
            app.Run(win);
        }
    }

    public class ConsoleController
    {
        private const int kDiscoveryPort = 47779;
        private const int kDefaultPort = 47777;
        private const string kGitHubUrl = "https://github.com/mixsad/DuoCast";

        private Window _win;
        private string _exeDir;
        private string _logDir;
        private string _receiverExe;
        private string _senderExe;
        private string _recvLogPath;
        private string _sendLogPath;

        // 本机信息
        private string _localId = "";
        private string _localName = "";
        private string _localModel = "";
        private string _localIp = "";
        private int _localW, _localH, _localRefresh, _localMonitors;

        // 元素引用
        private TextBlock _localChip, _locName, _locIp, _locId, _locModel, _footerStatus, _footerDevice;
        private Ellipse _footerDot, _scanDot;
        private RadioButton _modeReceive, _modeSend;
        private Grid _recvPanel, _sendPanel;
        private Button _btnRecv, _btnRefresh, _btnSend, _btnMin, _btnClose, _btnGitHubStar, _btnGitHubSupport;
        private TextBlock _recvStatus, _recvSub, _recvEvent, _recvStatRes, _recvStatFps, _recvStatRate, _recvGlyph;
        private StackPanel _monitorList, _deviceList;
        private Border _emptyDevices, _sendStats;
        private RadioButton _recvFull, _recvWin, _resNative, _res1080, _res720, _fps30, _fps60, _fps120, _rate10, _rate20, _rate30, _rate50;
        private CheckBox _chkInput, _chkRecvHdr, _chkSendHdr;
        private volatile bool _recvHdrWanted = false;
        private volatile bool _sendHdrWanted = false;
        private TextBlock _resHint, _selectedInfo, _sendEvent, _scanStatus, _sendFps, _sendRate, _sendDrops, _sendResText;
        private TextBlock _sendFpsVal, _sendRateVal;

        // 状态
        private int _selectedMonitor = 0;
        private bool _sendMode = false;
        private bool _recvFullscreen = false;   // 默认窗口化，避免一启动就全屏盖住其他应用
        private Process _recvProc = null;
        private Process _sendProc = null;
        private bool _receiverConnected = false;
        private bool _stoppingRecv = false;
        private bool _stoppingSend = false;
        private string _lastRecvLog = "";
        private string _lastSendLog = "";

        // 发现
        private UdpClient _udp = null;
        private volatile bool _shutdown = false;
        private Thread _recvThread = null;
        private DispatcherTimer _timer;
        private bool _discoveryBound = false;
        private int _lastQuerySecond = -100;
        private volatile bool _busyFlag = false;
        private readonly object _devLock = new object();
        private Dictionary<string, DeviceInfo> _devices = new Dictionary<string, DeviceInfo>();
        private bool _devicesDirty = true;
        private string _selectedDeviceId = "";

        public ConsoleController(Window win)
        {
            _win = win;
            _exeDir = AppDomain.CurrentDomain.BaseDirectory;
            _logDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DuoCast");
            try { Directory.CreateDirectory(_logDir); } catch { }
            // 单一客户端：接收/发送内核作为资源内嵌在 DuoCast.exe 中，运行时按大小版本释放到 LocalAppData\DuoCast\bin
            string binDir = Path.Combine(_logDir, "bin");
            try { Directory.CreateDirectory(binDir); } catch { }
            _receiverExe = ExtractEmbedded("DuoCastReceiver.exe", Path.Combine(binDir, "DuoCastReceiver.exe"), Path.Combine(_exeDir, "DuoCastReceiver.exe"));
            _senderExe = ExtractEmbedded("DuoCastSender.exe", Path.Combine(binDir, "DuoCastSender.exe"), Path.Combine(_exeDir, "DuoCastSender.exe"));
            _recvLogPath = Path.Combine(_logDir, "console_receiver.log");
            _sendLogPath = Path.Combine(_logDir, "console_sender.log");

            BindElements();
            LoadPrefs();
            InitLocalInfo();
            BuildMonitorList();
            AttachEvents();
            StartDiscovery();

            _timer = new DispatcherTimer();
            _timer.Interval = TimeSpan.FromMilliseconds(350);
            _timer.Tick += Timer_Tick;
            _timer.Start();

            _win.Closing += delegate { ShutdownAll(); };
        }

        private string ExtractEmbedded(string resName, string destPath, string fallbackPath)
        {
            try
            {
                using (Stream rs = Assembly.GetExecutingAssembly().GetManifestResourceStream(resName))
                {
                    if (rs == null) return File.Exists(fallbackPath) ? fallbackPath : destPath;
                    // 以资源长度作为版本号，避免旧版本 exe 被占用时无法覆盖，也避免重复写盘
                    string verPath = Path.Combine(Path.GetDirectoryName(destPath),
                        Path.GetFileNameWithoutExtension(destPath) + "_" + rs.Length.ToString() + ".exe");
                    if (File.Exists(verPath)) return verPath;
                    string tmp = verPath + ".tmp";
                    using (FileStream fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
                    {
                        byte[] buf = new byte[81920];
                        int n;
                        while ((n = rs.Read(buf, 0, buf.Length)) > 0) fs.Write(buf, 0, n);
                    }
                    try { File.Move(tmp, verPath); }
                    catch { if (!File.Exists(verPath)) throw; try { File.Delete(tmp); } catch { } }
                    return verPath;
                }
            }
            catch
            {
                return File.Exists(fallbackPath) ? fallbackPath : destPath;
            }
        }

        private T N<T>(string name) where T : class
        {
            return _win.FindName(name) as T;
        }

        private void BindElements()
        {
            _localChip = N<TextBlock>("LocalChip");
            _locName = N<TextBlock>("LocName"); _locIp = N<TextBlock>("LocIp");
            _locId = N<TextBlock>("LocId"); _locModel = N<TextBlock>("LocModel");
            _footerStatus = N<TextBlock>("FooterStatus"); _footerDevice = N<TextBlock>("FooterDevice");
            _footerDot = N<Ellipse>("FooterDot"); _scanDot = N<Ellipse>("ScanDot");
            _modeReceive = N<RadioButton>("ModeReceive"); _modeSend = N<RadioButton>("ModeSend");
            _recvPanel = N<Grid>("RecvPanel"); _sendPanel = N<Grid>("SendPanel");
            _btnRecv = N<Button>("BtnRecv"); _btnRefresh = N<Button>("BtnRefresh"); _btnSend = N<Button>("BtnSend");
            _btnMin = N<Button>("BtnMin"); _btnClose = N<Button>("BtnClose");
            _btnGitHubStar = N<Button>("BtnGitHubStar"); _btnGitHubSupport = N<Button>("BtnGitHubSupport");
            _recvStatus = N<TextBlock>("RecvStatus"); _recvSub = N<TextBlock>("RecvSub"); _recvEvent = N<TextBlock>("RecvEvent");
            _recvStatRes = N<TextBlock>("RecvStatRes"); _recvStatFps = N<TextBlock>("RecvStatFps"); _recvStatRate = N<TextBlock>("RecvStatRate");
            _recvGlyph = N<TextBlock>("RecvGlyph");
            _monitorList = N<StackPanel>("MonitorList"); _deviceList = N<StackPanel>("DeviceList");
            _emptyDevices = N<Border>("EmptyDevices"); _sendStats = N<Border>("SendStats");
            _recvFull = N<RadioButton>("RecvFull"); _recvWin = N<RadioButton>("RecvWin");
            _resNative = N<RadioButton>("ResNative"); _res1080 = N<RadioButton>("Res1080"); _res720 = N<RadioButton>("Res720");
            _fps30 = N<RadioButton>("Fps30"); _fps60 = N<RadioButton>("Fps60"); _fps120 = N<RadioButton>("Fps120");
            _rate10 = N<RadioButton>("Rate10"); _rate20 = N<RadioButton>("Rate20"); _rate30 = N<RadioButton>("Rate30"); _rate50 = N<RadioButton>("Rate50");
            _chkInput = N<CheckBox>("ChkInput");
            _chkRecvHdr = N<CheckBox>("ChkRecvHdr");
            _chkSendHdr = N<CheckBox>("ChkSendHdr");
            _resHint = N<TextBlock>("ResHint"); _selectedInfo = N<TextBlock>("SelectedInfo"); _sendEvent = N<TextBlock>("SendEvent");
            _scanStatus = N<TextBlock>("ScanStatus"); _sendFps = N<TextBlock>("SendFps"); _sendRate = N<TextBlock>("SendRate");
            _sendDrops = N<TextBlock>("SendDrops"); _sendResText = N<TextBlock>("SendResText");
        }

        private void OpenGitHub()
        {
            try { Process.Start(new ProcessStartInfo(kGitHubUrl) { UseShellExecute = true }); }
            catch { }
        }

        private void AttachEvents()
        {
            Grid header = N<Grid>("Header");
            if (header != null)
            {
                header.MouseLeftButtonDown += delegate(object s, MouseButtonEventArgs e)
                {
                    if (e.ButtonState == MouseButtonState.Pressed) { try { _win.DragMove(); } catch { } }
                };
            }
            _btnMin.Click += delegate { _win.WindowState = WindowState.Minimized; };
            _btnClose.Click += delegate { _win.Close(); };
            if (_btnGitHubStar != null) _btnGitHubStar.Click += delegate { OpenGitHub(); };
            if (_btnGitHubSupport != null) _btnGitHubSupport.Click += delegate { OpenGitHub(); };
            _modeReceive.Checked += delegate { SwitchMode(false); };
            _modeSend.Checked += delegate { SwitchMode(true); };
            _btnRecv.Click += delegate { ToggleReceiver(); };
            _btnSend.Click += delegate { ToggleSender(); };
            _btnRefresh.Click += delegate { _devicesDirty = true; SendDiscoveryQuery(); };
            _recvFull.Checked += delegate { _recvFullscreen = true; };
            _recvWin.Checked += delegate { _recvFullscreen = false; };
            _resNative.Checked += delegate { UpdateSendOptionHints(); };
            _res1080.Checked += delegate { UpdateSendOptionHints(); };
            _res720.Checked += delegate { UpdateSendOptionHints(); };
            if (_chkRecvHdr != null)
            {
                _chkRecvHdr.Checked += delegate { _recvHdrWanted = true; SavePrefs(); };
                _chkRecvHdr.Unchecked += delegate { _recvHdrWanted = false; SavePrefs(); };
            }
            if (_chkSendHdr != null)
            {
                _chkSendHdr.Checked += delegate { _sendHdrWanted = true; SavePrefs(); };
                _chkSendHdr.Unchecked += delegate { _sendHdrWanted = false; SavePrefs(); };
            }
        }

        private string PrefsPath { get { return Path.Combine(_logDir, "console_prefs.txt"); } }

        private void LoadPrefs()
        {
            try
            {
                if (File.Exists(PrefsPath))
                {
                    foreach (string raw in File.ReadAllLines(PrefsPath))
                    {
                        string line = raw.Trim();
                        int eq = line.IndexOf('=');
                        if (eq <= 0) continue;
                        string k = line.Substring(0, eq).Trim();
                        string v = line.Substring(eq + 1).Trim();
                        if (k == "hdrReceiver") _recvHdrWanted = (v == "1" || v.Equals("true", StringComparison.OrdinalIgnoreCase));
                        else if (k == "hdrSender") _sendHdrWanted = (v == "1" || v.Equals("true", StringComparison.OrdinalIgnoreCase));
                    }
                }
            }
            catch { }
            if (_chkRecvHdr != null) _chkRecvHdr.IsChecked = _recvHdrWanted;
            if (_chkSendHdr != null) _chkSendHdr.IsChecked = _sendHdrWanted;
        }

        private void SavePrefs()
        {
            try
            {
                File.WriteAllText(PrefsPath,
                    "hdrReceiver=" + (_recvHdrWanted ? "1" : "0") + "\n" +
                    "hdrSender=" + (_sendHdrWanted ? "1" : "0") + "\n");
            }
            catch { }
        }

        // ------------------------------------------------------------ local identity
        private static string RegStr(RegistryKey root, string sub, string val)
        {
            try
            {
                using (RegistryKey k = root.OpenSubKey(sub))
                {
                    if (k == null) return "";
                    object v = k.GetValue(val);
                    return v == null ? "" : v.ToString();
                }
            }
            catch { return ""; }
        }

        private static string FnvDeviceId()
        {
            string guid = RegStr(Registry.LocalMachine, @"SOFTWARE\Microsoft\Cryptography", "MachineGuid");
            if (string.IsNullOrEmpty(guid)) guid = Environment.MachineName;
            byte[] bytes = Encoding.UTF8.GetBytes(guid);
            ulong h = 1469598103934665603UL;
            for (int i = 0; i < bytes.Length; i++) { h ^= bytes[i]; h *= 1099511628211UL; }
            return "win-" + h.ToString("x16");
        }

        private static string GetModel()
        {
            string man = RegStr(Registry.LocalMachine, @"HARDWARE\DESCRIPTION\System\BIOS", "SystemManufacturer");
            string prod = RegStr(Registry.LocalMachine, @"HARDWARE\DESCRIPTION\System\BIOS", "SystemProductName");
            string s = "";
            if (!string.IsNullOrEmpty(prod) && prod != "System Product Name" && prod != "To be filled by O.E.M.")
            {
                if (!string.IsNullOrEmpty(man) && prod.IndexOf(man, StringComparison.OrdinalIgnoreCase) < 0) s = man + " " + prod;
                else s = prod;
            }
            else if (!string.IsNullOrEmpty(man)) s = man;
            if (string.IsNullOrEmpty(s)) s = "Windows PC";
            return s;
        }

        private static string GetLocalIPv4()
        {
            try
            {
                NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
                string fallback = "";
                foreach (NetworkInterface nic in nics)
                {
                    if (nic.OperationalStatus != OperationalStatus.Up) continue;
                    if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                    IPInterfaceProperties props = nic.GetIPProperties();
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        string ip = ua.Address.ToString();
                        if (ip.StartsWith("169.254.")) continue;
                        if (props.GatewayAddresses.Count > 0) return ip;
                        if (fallback == "") fallback = ip;
                    }
                }
                return fallback == "" ? "127.0.0.1" : fallback;
            }
            catch { return "127.0.0.1"; }
        }

        private static string GetGpuName()
        {
            try
            {
                using (ManagementObjectSearcher s = new ManagementObjectSearcher("SELECT Name FROM Win32_VideoController"))
                {
                    foreach (ManagementObject mo in s.Get())
                    {
                        object n = mo["Name"];
                        if (n != null) return n.ToString();
                    }
                }
            }
            catch { }
            return "GPU";
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Ansi)]
        private struct DEVMODE
        {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
            public short dmSpecVersion; public short dmDriverVersion; public short dmSize; public short dmDriverExtra;
            public int dmFields; public short dmOrientation; public short dmPaperSize; public short dmPaperLength;
            public short dmPaperWidth; public short dmScale; public short dmCopies; public short dmDefaultSource;
            public short dmPrintQuality; public short dmColor; public short dmDuplex; public short dmYResolution;
            public short dmTTOption; public short dmCollate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
            public short dmLogPixels; public int dmBitsPerPel; public int dmPelsWidth; public int dmPelsHeight;
            public int dmDisplayFlags; public int dmDisplayFrequency; public int dmICMMethod; public int dmICMIntent;
            public int dmMediaType; public int dmDitherType; public int dmReserved1; public int dmReserved2;
            public int dmPanningWidth; public int dmPanningHeight;
        }

        [DllImport("user32.dll", CharSet = CharSet.Ansi)]
        private static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);

        private static int GetRefreshRate()
        {
            try
            {
                DEVMODE dm = new DEVMODE();
                dm.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
                if (EnumDisplaySettings(null, -1, ref dm)) return dm.dmDisplayFrequency;
            }
            catch { }
            return 60;
        }

        private void InitLocalInfo()
        {
            _localName = Environment.MachineName;
            _localId = FnvDeviceId();
            _localModel = GetModel();
            _localIp = GetLocalIPv4();
            _localMonitors = Forms.Screen.AllScreens.Length;
            _localW = Forms.Screen.PrimaryScreen.Bounds.Width;
            _localH = Forms.Screen.PrimaryScreen.Bounds.Height;
            _localRefresh = GetRefreshRate();

            _locName.Text = _localName;
            _locIp.Text = _localIp;
            _locId.Text = _localId;
            _locModel.Text = _localModel;
            _localChip.Text = "本机 · " + _localName;
            _footerDevice.Text = string.Format("DuoCast 1.7 · {0}×{1}@{2}Hz", _localW, _localH, _localRefresh);
            _resNative.Content = "原生";
        }

        private static Brush BrushFrom(string hex)
        {
            Color c = (Color)ColorConverter.ConvertFromString(hex);
            SolidColorBrush b = new SolidColorBrush(c);
            b.Freeze();
            return b;
        }

        private void BuildMonitorList()
        {
            _monitorList.Children.Clear();
            Forms.Screen[] screens = Forms.Screen.AllScreens;
            Style seg = _win.FindResource("Seg") as Style;
            for (int i = 0; i < screens.Length; i++)
            {
                Forms.Screen s = screens[i];
                RadioButton rb = new RadioButton();
                if (seg != null) rb.Style = seg;
                rb.GroupName = "MonitorGroup";
                rb.Content = string.Format("{0} · {1}×{2}", i == 0 ? "主屏" : "屏 " + (i + 1), s.Bounds.Width, s.Bounds.Height);
                rb.Tag = i;
                rb.IsChecked = (i == 0);
                rb.Checked += delegate(object sender, RoutedEventArgs e)
                {
                    object tag = ((RadioButton)sender).Tag;
                    if (tag != null) _selectedMonitor = Convert.ToInt32(tag);
                };
                _monitorList.Children.Add(rb);
            }
            if (screens.Length == 0)
            {
                TextBlock tb = new TextBlock();
                tb.Text = "未检测到显示器（将使用主屏）";
                tb.FontSize = 12;
                tb.Foreground = BrushFrom("#7D8598");
                _monitorList.Children.Add(tb);
            }
        }

        private void UpdateSendOptionHints()
        {
            int rw = _localW, rh = _localH;
            if (_res1080.IsChecked == true) { rw = 1920; rh = 1080; }
            else if (_res720.IsChecked == true) { rw = 1280; rh = 720; }
            _resHint.Text = string.Format("输出 {0}×{1} · 主屏 {2}×{3} @ {4}Hz", rw, rh, _localW, _localH, _localRefresh);
        }

        // ------------------------------------------------------------ mode switch
        private void SwitchMode(bool sendMode)
        {
            _sendMode = sendMode;
            if (_recvPanel != null) _recvPanel.Visibility = sendMode ? Visibility.Collapsed : Visibility.Visible;
            if (_sendPanel != null) _sendPanel.Visibility = sendMode ? Visibility.Visible : Visibility.Collapsed;
            if (sendMode)
            {
                UpdateSendOptionHints();
                _devicesDirty = true;
                SendDiscoveryQuery();
            }
        }

        // ------------------------------------------------------------ backend processes
        private static string QuoteArg(string s)
        {
            if (s == null) return "\"\"";
            if (s.IndexOf(' ') < 0 && s.IndexOf('"') < 0) return s;
            return "\"" + s.Replace("\"", "\\\"") + "\"";
        }

        private ProcessStartInfo MakePsi(string exe, string args, bool noWindow)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = exe;
            psi.Arguments = args;
            psi.WorkingDirectory = _exeDir;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = noWindow;
            return psi;
        }

        private void ToggleReceiver()
        {
            if (_recvProc != null)
            {
                StopReceiver(true);
                return;
            }
            if (!File.Exists(_receiverExe))
            {
                SetRecvEvent("缺少接收组件 DuoCastReceiver.exe，请重新获取完整客户端");
                return;
            }
            if (_sendProc != null) StopSender(true);
            try { if (File.Exists(_recvLogPath)) File.Delete(_recvLogPath); } catch { }
            _lastRecvLog = "";
            _receiverConnected = false;

            StringBuilder sb = new StringBuilder();
            sb.Append("--monitor ").Append(_selectedMonitor);
            sb.Append(" --no-discover");
            sb.Append(_recvFullscreen ? " --fullscreen" : " --windowed");
            if (_chkInput.IsChecked != true) sb.Append(" --noinput");
            if (_chkRecvHdr.IsChecked == true) sb.Append(" --hdr");
            sb.Append(" --log ").Append(QuoteArg(_recvLogPath));

            try
            {
                ProcessStartInfo psi = MakePsi(_receiverExe, sb.ToString(), false);
                _stoppingRecv = false;
                _recvProc = new Process();
                _recvProc.StartInfo = psi;
                _recvProc.EnableRaisingEvents = true;
                _recvProc.Exited += delegate
                {
                    if (_stoppingRecv) return;
                    try
                    {
                        _win.Dispatcher.BeginInvoke(new Action(delegate
                        {
                            _recvProc = null;
                            _receiverConnected = false;
                            ResetReceiverUi("接收服务已关闭", "点击下方按钮可重新启动接收");
                        }));
                    }
                    catch { }
                };
                _recvProc.Start();
                SetRecvEvent("接收服务已就绪，等待 Mac 发起投屏…");
                _btnRecv.Style = (Style)_win.FindResource("StopBtn");
                _btnRecv.Content = "停止接收";
                _recvStatus.Text = "等待 Mac 连接…";
                _recvSub.Text = _recvFullscreen ? string.Format("将在显示器 {0} 全屏显示 · 等待 Mac 发起投屏", _selectedMonitor + 1) : "保持 DuoCast 打开 · Mac 连接后弹出可缩放窗口";
                _recvStatRes.Text = "—"; _recvStatFps.Text = "—"; _recvStatRate.Text = "—";
                _recvGlyph.Foreground = BrushFrom("#64D2FF");
                _busyFlag = false;
                if (_chkRecvHdr != null) _chkRecvHdr.IsEnabled = false;
            }
            catch (Exception ex)
            {
                _recvProc = null;
                SetRecvEvent("启动失败：" + ex.Message);
            }
        }

        private void ResetReceiverUi(string status, string sub)
        {
            _recvStatus.Text = status;
            _recvSub.Text = sub;
            _recvStatRes.Text = "—"; _recvStatFps.Text = "—"; _recvStatRate.Text = "—";
            _btnRecv.Style = (Style)_win.FindResource("PrimaryBtn");
            _btnRecv.Content = "启动接收";
            _recvGlyph.Foreground = BrushFrom("#5AB2FF");
            _receiverConnected = false;
            _busyFlag = false;
            if (_chkRecvHdr != null) _chkRecvHdr.IsEnabled = true;
        }

        private void StopReceiver(bool userInitiated)
        {
            Process p = _recvProc;
            if (p == null) return;
            _stoppingRecv = true;
            _recvProc = null;
            try { if (!p.HasExited) p.Kill(); } catch { }
            try { p.WaitForExit(500); } catch { }
            _stoppingRecv = false;
            _receiverConnected = false;
            ResetReceiverUi("接收未启动", "点击下方按钮，开始等待 Mac 连接");
            if (userInitiated) SetRecvEvent("已停止接收，可随时重新启动");
        }

        private void SetRecvEvent(string text)
        {
            if (_recvEvent != null) _recvEvent.Text = text;
        }

        private void ToggleSender()
        {
            if (_sendProc != null)
            {
                StopSender(true);
                return;
            }
            DeviceInfo dev = GetSelectedDevice();
            if (dev == null)
            {
                SetSendEvent("请先在上方选择一台 Mac");
                return;
            }
            if (!File.Exists(_senderExe))
            {
                SetSendEvent("缺少发送组件 DuoCastSender.exe，请重新获取完整客户端");
                return;
            }
            if (_recvProc != null) StopReceiver(true);
            try { if (File.Exists(_sendLogPath)) File.Delete(_sendLogPath); } catch { }
            _lastSendLog = "";

            int fps = _fps30.IsChecked == true ? 30 : (_fps120.IsChecked == true ? 120 : 60);
            int rate = _rate10.IsChecked == true ? 10 : (_rate30.IsChecked == true ? 30 : (_rate50.IsChecked == true ? 50 : 20));
            int rw = _localW, rh = _localH;
            if (_res1080.IsChecked == true) { rw = 1920; rh = 1080; }
            else if (_res720.IsChecked == true) { rw = 1280; rh = 720; }

            StringBuilder sb = new StringBuilder();
            sb.Append("--host ").Append(dev.Ip);
            sb.Append(" --port ").Append(dev.Port > 0 ? dev.Port : kDefaultPort);
            sb.Append(" --fps ").Append(fps);
            sb.Append(" --bitrate ").Append(rate);
            sb.Append(" --res ").Append(rw).Append("x").Append(rh);
            sb.Append(" --monitor 0");
            if (_chkSendHdr.IsChecked == true) sb.Append(" --hdr");
            sb.Append(" --log ").Append(QuoteArg(_sendLogPath));

            try
            {
                ProcessStartInfo psi = MakePsi(_senderExe, sb.ToString(), true);
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                _stoppingSend = false;
                _sendProc = new Process();
                _sendProc.StartInfo = psi;
                _sendProc.EnableRaisingEvents = true;
                _sendProc.Exited += delegate
                {
                    if (_stoppingSend) return;
                    try
                    {
                        _win.Dispatcher.BeginInvoke(new Action(delegate
                        {
                            _sendProc = null;
                            _busyFlag = false;
                            ResetSenderUi("发送端已退出，请查看运行日志");
                        }));
                    }
                    catch { }
                };
                _sendProc.Start();
                try { _sendProc.BeginOutputReadLine(); _sendProc.BeginErrorReadLine(); } catch { }
                _btnSend.Style = (Style)_win.FindResource("StopBtn");
                _btnSend.Content = "停止投屏";
                _sendStats.Visibility = Visibility.Visible;
                _sendFps.Text = "— fps"; _sendRate.Text = "— Mbps"; _sendDrops.Text = "丢帧 0";
                _sendResText.Text = string.Format("{0}×{1}@{2}", rw, rh, fps);
                _sendFps.Foreground = BrushFrom("#30D158");
                SetSendEvent("正在连接 " + dev.Name + "…");
                _busyFlag = true;
                if (_chkSendHdr != null) _chkSendHdr.IsEnabled = false;
            }
            catch (Exception ex)
            {
                _sendProc = null;
                SetSendEvent("启动失败：" + ex.Message);
            }
        }

        private void ResetSenderUi(string ev)
        {
            _btnSend.Style = (Style)_win.FindResource("PrimaryBtn");
            _btnSend.Content = "开始投屏";
            _sendStats.Visibility = Visibility.Collapsed;
            if (ev != null) SetSendEvent(ev);
            _busyFlag = false;
            if (_chkSendHdr != null) _chkSendHdr.IsEnabled = true;
        }

        private void StopSender(bool userInitiated)
        {
            Process p = _sendProc;
            if (p == null) return;
            _stoppingSend = true;
            _sendProc = null;
            try { if (!p.HasExited) p.Kill(); } catch { }
            try { p.WaitForExit(500); } catch { }
            _stoppingSend = false;
            ResetSenderUi(userInitiated ? "已停止投屏" : "发送端已退出，请查看运行日志");
        }

        private void SetSendEvent(string text)
        {
            if (_sendEvent != null) _sendEvent.Text = text;
        }

        // ------------------------------------------------------------ discovery
        private static string JsonEsc(string s)
        {
            if (s == null) return "";
            return s.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\r", "").Replace("\n", " ");
        }

        private string BuildLocalJson()
        {
            int w = _localW, h = _localH;
            StringBuilder sb = new StringBuilder();
            sb.Append("{");
            sb.Append("\"v\":1,\"app\":\"DuoCast Windows\",\"ver\":\"1.7\",");
            sb.Append("\"id\":\"").Append(JsonEsc(_localId)).Append("\",");
            sb.Append("\"name\":\"").Append(JsonEsc(_localName)).Append("\",");
            sb.Append("\"model\":\"").Append(JsonEsc(_localModel)).Append("\",");
            sb.Append("\"ip\":\"").Append(JsonEsc(_localIp)).Append("\",");
            sb.Append("\"port\":").Append(kDefaultPort).Append(",");
            sb.Append("\"discoverPort\":").Append(kDiscoveryPort).Append(",");
            sb.Append("\"width\":").Append(w).Append(",\"height\":").Append(h).Append(",");
            sb.Append("\"refresh\":").Append(_localRefresh).Append(",\"monitors\":").Append(_localMonitors).Append(",");
            sb.Append("\"gpu\":\"").Append(JsonEsc(_localGpu)).Append("\",");
            sb.Append("\"hwdec\":true,\"busy\":").Append(_busyFlag ? "true" : "false");
            sb.Append(",\"hdr\":true,\"hdrEnabled\":").Append(_recvHdrWanted ? "true" : "false");
            sb.Append(",\"hdrDisplay\":false,\"hdrCodecs\":\"hevc-main10\",\"dv\":false");
            sb.Append("}");
            return sb.ToString();
        }
        private string _localGpu = "GPU";

        private void StartDiscovery()
        {
            try
            {
                _udp = new UdpClient();
                _udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                _udp.Client.ExclusiveAddressUse = false;
                try
                {
                    _udp.Client.Bind(new IPEndPoint(IPAddress.Any, kDiscoveryPort));
                    _discoveryBound = true;
                }
                catch
                {
                    // 47779 被别的接收端占用时退回临时端口：仍可主动发现 Mac，但本机不响应发现
                    try { _udp.Close(); } catch { }
                    _udp = new UdpClient(0);
                    _discoveryBound = false;
                }
                _udp.EnableBroadcast = true;
                _udp.Client.ReceiveTimeout = 400;
            }
            catch (Exception ex)
            {
                _udp = null;
                _discoveryBound = false;
                if (_footerStatus != null) _footerStatus.Text = "局域网发现不可用：" + ex.Message;
                return;
            }
            _localGpu = GetGpuName();
            if (_footerStatus != null)
            {
                if (_discoveryBound) _footerStatus.Text = "局域网发现已开启 · UDP " + kDiscoveryPort;
                else _footerStatus.Text = "UDP " + kDiscoveryPort + " 已被占用 · 以客户端模式运行";
            }
            _recvThread = new Thread(DiscoveryReceiveLoop);
            _recvThread.IsBackground = true;
            _recvThread.Start();
            SendDiscoveryQuery();
        }

        private void DiscoveryReceiveLoop()
        {
            while (!_shutdown)
            {
                try
                {
                    IPEndPoint from = new IPEndPoint(IPAddress.Any, 0);
                    byte[] data = _udp.Receive(ref from);
                    if (data == null || data.Length < 5) continue;
                    string head = Encoding.ASCII.GetString(data, 0, Math.Min(5, data.Length));
                    if (head == "DCDQ1")
                    {
                        if (_discoveryBound)
                        {
                            string pkt = "DCDR1" + BuildLocalJson();
                            byte[] outb = Encoding.UTF8.GetBytes(pkt);
                            try { _udp.Send(outb, outb.Length, from); } catch { }
                        }
                    }
                    else if (head.StartsWith("DCDR1"))
                    {
                        string json = Encoding.UTF8.GetString(data, 5, data.Length - 5);
                        DeviceInfo d = ParseDevice(json, from.Address.ToString());
                        if (d == null) continue;
                        if (d.Id == _localId) continue;
                        if (!string.IsNullOrEmpty(d.App) && d.App.IndexOf("Windows", StringComparison.OrdinalIgnoreCase) >= 0 && d.Id == _localId) continue;
                        // 只列出 Mac 端设备（DuoCast Mac / 或设备 id 以 mac- 开头）
                        bool isMac = d.Id.StartsWith("mac-", StringComparison.OrdinalIgnoreCase)
                            || d.App.IndexOf("Mac", StringComparison.OrdinalIgnoreCase) >= 0;
                        if (!isMac) continue;
                        if (string.IsNullOrEmpty(d.Ip) || d.Ip == "0.0.0.0") d.Ip = from.Address.ToString();
                        d.LastSeen = DateTime.Now;
                        lock (_devLock)
                        {
                            _devices[d.Id] = d;
                            _devicesDirty = true;
                        }
                    }
                }
                catch (SocketException)
                {
                    // ReceiveTimeout：继续循环
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
                catch
                {
                    Thread.Sleep(30);
                }
            }
        }

        private static string JStr(string json, string key)
        {
            Match m = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\"");
            if (!m.Success) return "";
            return Regex.Unescape(m.Groups[1].Value);
        }

        private static int JInt(string json, string key, int def)
        {
            Match m = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(-?\\d+)");
            int v;
            if (m.Success && int.TryParse(m.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out v)) return v;
            return def;
        }

        private static bool JBool(string json, string key)
        {
            Match m = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*(true|false)");
            return m.Success && m.Groups[1].Value == "true";
        }

        private static DeviceInfo ParseDevice(string json, string fromIp)
        {
            try
            {
                DeviceInfo d = new DeviceInfo();
                d.App = JStr(json, "app");
                d.Id = JStr(json, "id");
                if (string.IsNullOrEmpty(d.Id)) d.Id = JStr(json, "name") + "@" + fromIp;
                d.Name = JStr(json, "name");
                if (string.IsNullOrEmpty(d.Name)) d.Name = "Mac";
                d.Model = JStr(json, "model");
                d.Ip = JStr(json, "ip");
                d.Port = JInt(json, "port", kDefaultPort);
                d.DiscoverPort = JInt(json, "discoverPort", kDiscoveryPort);
                d.Width = JInt(json, "width", 0);
                d.Height = JInt(json, "height", 0);
                d.Refresh = JInt(json, "refresh", 60);
                d.Monitors = JInt(json, "monitors", 1);
                d.Gpu = JStr(json, "gpu");
                d.Busy = JBool(json, "busy");
                d.Hdr = JBool(json, "hdr");
                return d;
            }
            catch { return null; }
        }

        private List<IPAddress> QueryTargets()
        {
            List<IPAddress> list = new List<IPAddress>();
            list.Add(IPAddress.Broadcast);
            list.Add(IPAddress.Loopback);
            try
            {
                NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
                foreach (NetworkInterface nic in nics)
                {
                    if (nic.OperationalStatus != OperationalStatus.Up) continue;
                    if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                    IPInterfaceProperties props = nic.GetIPProperties();
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        if (ua.IPv4Mask == null) continue;
                        byte[] ipb = ua.Address.GetAddressBytes();
                        byte[] mb = ua.IPv4Mask.GetAddressBytes();
                        if (ipb.Length != 4 || mb.Length != 4) continue;
                        byte[] bb = new byte[4];
                        for (int i = 0; i < 4; i++) bb[i] = (byte)((ipb[i] & mb[i]) | (~mb[i] & 0xFF));
                        IPAddress baddr = new IPAddress(bb);
                        bool dup = false;
                        foreach (IPAddress a in list) if (a.Equals(baddr)) { dup = true; break; }
                        if (!dup) list.Add(baddr);
                    }
                }
            }
            catch { }
            return list;
        }

        private void SendDiscoveryQuery()
        {
            UdpClient u = _udp;
            if (u == null) return;
            byte[] q = Encoding.ASCII.GetBytes("DCDQ1");
            foreach (IPAddress addr in QueryTargets())
            {
                try { u.Send(q, q.Length, new IPEndPoint(addr, kDiscoveryPort)); } catch { }
            }
        }

        // ------------------------------------------------------------ timers / log parse
        private void Timer_Tick(object sender, EventArgs e)
        {
            int sec = Environment.TickCount / 1000;
            if (Math.Abs(sec - _lastQuerySecond) >= 2)
            {
                _lastQuerySecond = sec;
                SendDiscoveryQuery();
            }
            PruneDevices();
            if (_sendMode && _devicesDirty) RebuildDeviceList();
            PollReceiverLog();
            PollSenderLog();
        }

        private void PruneDevices()
        {
            lock (_devLock)
            {
                List<string> dead = new List<string>();
                DateTime now = DateTime.Now;
                foreach (KeyValuePair<string, DeviceInfo> kv in _devices)
                {
                    if ((now - kv.Value.LastSeen).TotalSeconds > 10) dead.Add(kv.Key);
                }
                foreach (string k in dead) { _devices.Remove(k); _devicesDirty = true; }
                if (_selectedDeviceId != "" && !_devices.ContainsKey(_selectedDeviceId))
                {
                    _selectedDeviceId = "";
                    _devicesDirty = true;
                }
            }
        }

        private List<DeviceInfo> SnapshotDevices()
        {
            lock (_devLock)
            {
                List<DeviceInfo> list = new List<DeviceInfo>();
                foreach (KeyValuePair<string, DeviceInfo> kv in _devices) list.Add(kv.Value);
                list.Sort(delegate(DeviceInfo a, DeviceInfo b) { return string.Compare(a.Name, b.Name, StringComparison.OrdinalIgnoreCase); });
                return list;
            }
        }

        private DeviceInfo GetSelectedDevice()
        {
            lock (_devLock)
            {
                DeviceInfo d;
                if (_selectedDeviceId != "" && _devices.TryGetValue(_selectedDeviceId, out d)) return d;
                return null;
            }
        }

        private string FormatSelectedInfo(DeviceInfo d)
        {
            if (d == null) return "尚未选择 Mac";
            string spec = d.Width > 0
                ? string.Format("{0}×{1}", d.Width, d.Height) + (d.Refresh > 0 ? "@" + d.Refresh + "Hz" : "")
                : "Mac";
            return string.Format("已选择：{0} · {1} · {2}{3}", d.Name, d.Ip, spec, d.Hdr ? " · 支持 HDR10" : "");
        }

        private void RebuildDeviceList()
        {
            _devicesDirty = false;
            List<DeviceInfo> list = SnapshotDevices();
            _deviceList.Children.Clear();
            if (list.Count == 0)
            {
                _emptyDevices.Visibility = Visibility.Visible;
                _scanStatus.Text = "正在搜索同一局域网内的 Mac…";
                _scanDot.Fill = BrushFrom("#3DDC84");
                _selectedInfo.Text = "尚未选择 Mac";
                return;
            }
            _emptyDevices.Visibility = Visibility.Collapsed;
            _scanStatus.Text = string.Format("发现 {0} 台可投屏设备 · 同一 Wi-Fi 下自动刷新", list.Count);
            _scanDot.Fill = BrushFrom("#3DDC84");

            foreach (DeviceInfo dev in list)
            {
                bool sel = (dev.Id == _selectedDeviceId);
                Border row = new Border();
                row.CornerRadius = new CornerRadius(12);
                row.Padding = new Thickness(10, 10, 12, 10);
                row.Margin = new Thickness(0, 0, 0, 7);
                row.Background = BrushFrom(sel ? "#13253F" : "#0E141F");
                row.BorderBrush = BrushFrom(sel ? "#2E7AD6" : "#212B3D");
                row.BorderThickness = new Thickness(1);
                row.Cursor = Cursors.Hand;

                Grid g = new Grid();
                g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(9) });
                g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(44) });
                g.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                g.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                Border bar = new Border();
                bar.Width = 3; bar.CornerRadius = new CornerRadius(2);
                bar.Background = sel ? BrushFrom("#4AA3FF") : Brushes.Transparent;
                bar.VerticalAlignment = VerticalAlignment.Stretch;
                bar.HorizontalAlignment = HorizontalAlignment.Left;
                bar.Margin = new Thickness(0, 3, 0, 3);
                Grid.SetColumn(bar, 0);
                g.Children.Add(bar);

                Border icon = new Border();
                icon.Width = 34; icon.Height = 34; icon.CornerRadius = new CornerRadius(9);
                LinearGradientBrush lb = new LinearGradientBrush();
                lb.StartPoint = new Point(0, 0); lb.EndPoint = new Point(1, 1);
                lb.GradientStops.Add(new GradientStop((Color)ColorConverter.ConvertFromString("#1D4E86"), 0));
                lb.GradientStops.Add(new GradientStop((Color)ColorConverter.ConvertFromString("#47307A"), 1));
                icon.Background = lb;
                TextBlock glyph = new TextBlock();
                glyph.Text = "\uE7F8"; glyph.FontFamily = new FontFamily("Segoe MDL2 Assets");
                glyph.FontSize = 15; glyph.Foreground = BrushFrom("#8BD0FF");
                glyph.HorizontalAlignment = HorizontalAlignment.Center; glyph.VerticalAlignment = VerticalAlignment.Center;
                icon.Child = glyph;
                Grid.SetColumn(icon, 1);
                g.Children.Add(icon);

                StackPanel sp = new StackPanel();
                sp.VerticalAlignment = VerticalAlignment.Center;
                sp.Margin = new Thickness(6, 0, 6, 0);
                StackPanel titleRow = new StackPanel();
                titleRow.Orientation = Orientation.Horizontal;
                TextBlock tn = new TextBlock();
                tn.Text = dev.Name; tn.FontSize = 13.5; tn.FontWeight = FontWeights.SemiBold; tn.Foreground = BrushFrom("#F0F4F9");
                tn.TextTrimming = TextTrimming.CharacterEllipsis;
                titleRow.Children.Add(tn);
                if (dev.Hdr)
                {
                    Border hdrBadge = new Border();
                    hdrBadge.Background = BrushFrom("#112B3F"); hdrBadge.CornerRadius = new CornerRadius(6);
                    hdrBadge.Padding = new Thickness(6, 1, 6, 1); hdrBadge.Margin = new Thickness(7, 0, 0, 0);
                    hdrBadge.VerticalAlignment = VerticalAlignment.Center;
                    hdrBadge.Child = new TextBlock { Text = "HDR10", FontSize = 9.5, FontWeight = FontWeights.SemiBold, Foreground = BrushFrom("#64D2FF") };
                    titleRow.Children.Add(hdrBadge);
                }
                TextBlock ts = new TextBlock();
                string model = string.IsNullOrEmpty(dev.Model) ? "Mac" : dev.Model;
                string screen = dev.Width > 0
                    ? string.Format(" · {0}×{1}", dev.Width, dev.Height) + (dev.Refresh > 0 ? "@" + dev.Refresh + "Hz" : "")
                    : "";
                ts.Text = string.Format("{0} · {1}{2}", model, dev.Ip, screen);
                ts.FontSize = 11; ts.Foreground = BrushFrom("#8792A8"); ts.Margin = new Thickness(0, 3, 0, 0);
                ts.TextTrimming = TextTrimming.CharacterEllipsis;
                sp.Children.Add(titleRow); sp.Children.Add(ts);
                Grid.SetColumn(sp, 2);
                g.Children.Add(sp);

                StackPanel right = new StackPanel();
                right.Orientation = Orientation.Horizontal;
                right.VerticalAlignment = VerticalAlignment.Center;
                if (dev.Busy)
                {
                    Border busyBadge = new Border();
                    busyBadge.Background = BrushFrom("#332612"); busyBadge.CornerRadius = new CornerRadius(7);
                    busyBadge.Padding = new Thickness(8, 3, 8, 3); busyBadge.Margin = new Thickness(0, 0, 6, 0);
                    busyBadge.Child = new TextBlock { Text = "使用中", FontSize = 10.5, Foreground = BrushFrom("#FFC266") };
                    right.Children.Add(busyBadge);
                }
                Border badge = new Border();
                badge.Background = BrushFrom(sel ? "#0F3764" : "#152033");
                badge.BorderBrush = BrushFrom(sel ? "#2E7AD6" : "#243149");
                badge.BorderThickness = new Thickness(1);
                badge.CornerRadius = new CornerRadius(7);
                badge.Padding = new Thickness(8, 3, 8, 3);
                badge.Child = new TextBlock { Text = sel ? "已选择" : "在线", FontSize = 10.5, FontWeight = sel ? FontWeights.SemiBold : FontWeights.Normal, Foreground = BrushFrom(sel ? "#8CC8FF" : "#7FD99C") };
                right.Children.Add(badge);
                Grid.SetColumn(right, 3);
                g.Children.Add(right);

                row.Child = g;
                if (!sel)
                {
                    row.MouseEnter += delegate { row.Background = BrushFrom("#151F30"); row.BorderBrush = BrushFrom("#303E57"); };
                    row.MouseLeave += delegate { row.Background = BrushFrom("#0E141F"); row.BorderBrush = BrushFrom("#212B3D"); };
                }
                string did = dev.Id;
                row.MouseLeftButtonUp += delegate
                {
                    if (_sendProc != null) return;
                    _selectedDeviceId = did;
                    _devicesDirty = true;
                    _selectedInfo.Text = FormatSelectedInfo(GetSelectedDevice());
                    RebuildDeviceList();
                };
                _deviceList.Children.Add(row);
            }

            _selectedInfo.Text = FormatSelectedInfo(GetSelectedDevice());
        }

        private static string ReadLogShared(string path)
        {
            try
            {
                if (!File.Exists(path)) return "";
                using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    if (fs.Length > 128 * 1024) fs.Seek(-128 * 1024, SeekOrigin.End);
                    using (StreamReader sr = new StreamReader(fs, Encoding.UTF8))
                    {
                        return sr.ReadToEnd();
                    }
                }
            }
            catch { return ""; }
        }

        private void PollReceiverLog()
        {
            if (_recvProc == null) return;
            string log = ReadLogShared(_recvLogPath);
            if (log == _lastRecvLog) return;
            _lastRecvLog = log;

            int a = log.LastIndexOf("accepted ", StringComparison.OrdinalIgnoreCase);
            int a2 = log.LastIndexOf("client connected", StringComparison.OrdinalIgnoreCase);   // Windows 接收端日志格式
            if (a2 > a) a = a2;
            int d = log.LastIndexOf("client disconnected", StringComparison.OrdinalIgnoreCase);
            int d2 = log.LastIndexOf("disconnected", StringComparison.OrdinalIgnoreCase);
            if (d2 > d) d = d2;
            bool conn = a >= 0 && a > d;
            _receiverConnected = conn;
            _busyFlag = conn || (_sendProc != null);

            int lastCfgIdx = log.LastIndexOf("CFG ", StringComparison.Ordinal);
            int h10Idx = log.LastIndexOf("HDR stream -> HDR10 output", StringComparison.Ordinal);
            int hsdrIdx = log.LastIndexOf("HDR stream -> SDR tone mapping", StringComparison.Ordinal);
            bool hdr10Out = conn && lastCfgIdx >= 0 && h10Idx > lastCfgIdx && h10Idx >= hsdrIdx;
            bool hdrToSdr = conn && lastCfgIdx >= 0 && hsdrIdx > lastCfgIdx && hsdrIdx > h10Idx;
            if (conn)
            {
                _recvStatus.Text = hdr10Out ? "正在接收 HDR10 画面" : (hdrToSdr ? "正在接收 HDR 画面 · SDR 色调映射" : "正在接收 Mac 画面");
                _recvSub.Text = (hdrToSdr ? "开启 Windows HDR 并勾选「HDR10 显示」可还原本色 · 按 Esc 退出"
                                          : (hdr10Out ? "HDR10 · 10-bit BT.2020/PQ 原生显示 · 按 Esc 退出"
                                                      : "连接稳定 · 关闭窗口或按 Esc 可退出接收"));
                _recvGlyph.Foreground = BrushFrom("#3DDC84");
            }
            else
            {
                _recvStatus.Text = "等待 Mac 连接…";
                _recvSub.Text = _recvFullscreen ? string.Format("将在显示器 {0} 全屏显示 · 等待 Mac 发起投屏", _selectedMonitor + 1) : "保持 DuoCast 打开 · Mac 连接后弹出可缩放窗口";
            }

            Match mcfg = Regex.Match(log, @"(\d{3,5})\s*x\s*(\d{3,5})\s*@\s*(\d+)");
            if (mcfg.Success)
                _recvStatRes.Text = mcfg.Groups[1].Value + "×" + mcfg.Groups[2].Value;

            Match mstat = Regex.Match(log, @"stat:.*?fps=(\d+).*?mbps=([\d.]+)");
            if (!mstat.Success) mstat = Regex.Match(log, @"stat:.*?dec=(\d+)\s*fps,?\s*net=([\d.]+)", RegexOptions.IgnoreCase);   // Windows 接收端日志格式
            if (mstat.Success)
            {
                _recvStatFps.Text = mstat.Groups[1].Value + " fps";
                _recvStatRate.Text = mstat.Groups[2].Value + " Mbps";
            }
        }

        private void PollSenderLog()
        {
            if (_sendProc == null) return;
            string log = ReadLogShared(_sendLogPath);
            if (log == _lastSendLog) return;
            _lastSendLog = log;

            bool senderHdr = log.IndexOf("HEVC Main10 HDR10", StringComparison.Ordinal) >= 0 || log.IndexOf("HDR10/PQ", StringComparison.Ordinal) >= 0;
            if (log.IndexOf("UDP 视频通道已建立", StringComparison.Ordinal) >= 0)
                SetSendEvent(senderHdr ? "已连接 · 正在发送 HDR10 画面" : "已连接 · 正在发送画面");
            else if (log.IndexOf("DCC1 sent", StringComparison.Ordinal) >= 0)
                SetSendEvent(senderHdr ? "已连接 · 正在发送 HDR10 画面" : "已连接 · 正在发送画面");
            else if (log.IndexOf("TCP 连接失败", StringComparison.Ordinal) >= 0 || log.IndexOf("connect failed", StringComparison.OrdinalIgnoreCase) >= 0)
                SetSendEvent("连接失败：请确认 Mac 端已启动接收");

            Match m = Regex.Match(log, @"stat:.*?fps=(\d+).*?mbps=([\d.]+).*?drops=(\d+)");
            if (m.Success)
            {
                _sendFps.Text = m.Groups[1].Value + " fps";
                _sendRate.Text = m.Groups[2].Value + " Mbps";
                _sendDrops.Text = "丢帧 " + m.Groups[3].Value;
            }
        }

        private void ShutdownAll()
        {
            _shutdown = true;
            if (_timer != null) _timer.Stop();
            try { if (_udp != null) _udp.Close(); } catch { }
            try { StopReceiver(false); } catch { }
            try { StopSender(false); } catch { }
        }
    }
}


