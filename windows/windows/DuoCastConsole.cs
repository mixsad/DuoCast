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
using System.IO.Compression;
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
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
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
        public bool LinkWired = false;
        public string LinkName = "";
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
        private const string kVersion = "1.11.0";
        private const string kGitHubUrl = "https://github.com/mixsad/DuoCast";
        private const string kIssuesUrl = "https://github.com/mixsad/DuoCast/issues/new";
        private const string kLatestReleaseApi = "https://api.github.com/repos/mixsad/DuoCast/releases/latest";

        private Window _win;
        private string _exeDir;
        private string _logDir;
        private string _receiverExe;
        private string _senderExe;
        private string _recvLogPath;
        private string _sendLogPath;

        // 语言 / 设置
        private string _lang = "zh";
        private bool _langSwitching = false;
        private bool _settingsOpen = false;
        private bool _donateOpen = false;
        private readonly Dictionary<FrameworkElement, string[]> _i18nText = new Dictionary<FrameworkElement, string[]>();
        private readonly Dictionary<FrameworkElement, string[]> _i18nTips = new Dictionary<FrameworkElement, string[]>();
        private Grid _hero, _mainContent, _settingsPanel;
        private Button _btnSettings, _btnSettingsBack, _btnIssue, _btnDonate, _btnUpdateCheck, _btnUpdateInstall, _btnUpdateOpen, _btnUpdateNotes, _btnAboutRepo;
        private RadioButton _langZh, _langEn;
        private Border _donatePanel, _updateStatusBar, _updateProgressTrack, _updateProgressFill;
        private Canvas _heartCanvas;
        private Image _tipQrImage;
        private TextBlock _settingsHeading, _settingsSubheading, _updateBadge, _updateStatusGlyph, _updateStatus, _updateDetail, _donateChevron;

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
        private string _recvEventZh = "", _recvEventEn = "";
        private string _sendEventZh = "", _sendEventEn = "";

        // 更新
        private class ReleaseInfo
        {
            public string Tag = "", Version = "", Notes = "", HtmlUrl = "", AssetName = "", AssetUrl = "";
        }
        private enum UpdatePhase { Idle, Checking, UpToDate, Available, Downloading, Extracting, Installing, ManualInstall, Error }
        private UpdatePhase _updatePhase = UpdatePhase.Idle;
        private ReleaseInfo _latestRelease = null;
        private string _updateMsgZh = "", _updateMsgEn = "";
        private string _updateDetailZh = "", _updateDetailEn = "";
        private string _savedUpdatePath = "";
        private double _updateProgress = 0;
        private int _updatePercent = 0;
        private bool _updateRunning = false;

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
            CollectI18n(_win);
            LoadPrefs();
            ApplyLanguage();
            InitLocalInfo();
            RefreshDynamicTexts();
            LoadQrImage();
            LoadBrandIcons();
            AttachEvents();
            InitSettingsUi();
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

        private string L(string zh, string en)
        {
            return _lang == "en" ? en : zh;
        }

        private string Tr(string zh)
        {
            switch (zh)
            {
                case "Windows 控制台": return "Windows Console";
                case "让闲置电脑互为副屏": return "Turn idle computers into second screens";
                case "Wi-Fi / 有线自动发现 · 硬件编解码 · 最高 120Hz · HDR10 双向传输": return "Wi-Fi / wired auto-discovery · Hardware codecs · Up to 120Hz · Bidirectional HDR10";
                case "接收 Mac 画面": return "Receive from Mac";
                case "投屏到 Mac": return "Cast to Mac";
                case "把 Mac 变成副屏": return "Use this PC as a second screen";
                case "点击启动后，这台电脑会等待同一局域网内的 Mac 发起投屏；默认以窗口显示，不会盖住你正在做的事。": return "Once started, this PC waits for a Mac on the same network to cast here. It opens in a window by default so it never covers what you are doing.";
                case "分辨率": return "Resolution";
                case "实时帧率": return "Live FPS";
                case "实时码率": return "Live bitrate";
                case "接收设置": return "Receiver Settings";
                case "显示位置": return "Display";
                case "显示方式": return "Display mode";
                case "全屏": return "Full screen";
                case "窗口": return "Window";
                case "键鼠控制这台电脑": return "Control this PC with Mac input";
                case "允许 Mac 端的鼠标和键盘操作本机；关闭后仅观看画面": return "Allow the Mac's mouse and keyboard to control this PC; turn off for view-only mode";
                case "HDR10 显示": return "HDR10 display";
                case "Mac 发来 HDR10 画面且本机已开启 Windows HDR 时原生显示；否则自动做 SDR 色调映射": return "Shown natively when the Mac sends HDR10 and Windows HDR is on; otherwise tone-mapped to SDR";
                case "这台电脑": return "This PC";
                case "设备名": return "Device";
                case "局域网 IP": return "LAN IP";
                case "设备 ID": return "Device ID";
                case "机型": return "Model";
                case "首次接收时，请允许 DuoCast 通过 Windows 防火墙（专用网络）。有线直连若被识别为「公用网络」，请改为专用网络或手动填写 IP。": return "On first receive, allow DuoCast through Windows Firewall (private networks). If a wired link is detected as a public network, switch it to Private or enter the IP manually.";
                case "把 Windows 投到 Mac": return "Cast Windows to Mac";
                case "选择一台在线的 Mac，把当前桌面作为它的扩展屏。": return "Select an online Mac and use this desktop as its extended display.";
                case "刷新列表": return "Refresh";
                case "正在寻找附近的 Mac": return "Looking for nearby Macs";
                case "请在 Mac 上打开 DuoCast 并进入「接收 Windows 画面」。同一局域网（Wi-Fi 或有线）下会自动出现在这里。": return "Open DuoCast on your Mac and switch to “Receive from Windows”. It will appear here automatically on the same Wi-Fi or wired LAN.";
                case "画质与编码": return "Quality & Encoding";
                case "原生": return "Native";
                case "帧率": return "Frame rate";
                case "码率上限": return "Bitrate cap";
                case "默认使用 H.264 SDR（延迟最低、兼容性最好）；开启 HDR10 后切换为 HEVC Main10 10-bit，显卡不支持时自动回退 SDR": return "Uses H.264 SDR by default (lowest latency, best compatibility). Enabling HDR10 switches to HEVC Main10 10-bit and falls back to SDR automatically if the GPU does not support it";
                case "HDR10 投屏": return "HDR10 casting";
                case "10-bit BT.2020/PQ，建议码率 30–50M；需要显卡支持 HEVC 硬件编码，接收端也需开启 HDR": return "10-bit BT.2020/PQ; 30–50M recommended; needs GPU HEVC hardware encoding and HDR enabled on the receiver";
                case "三步开始投屏": return "Cast in 3 steps";
                case "1  在 Mac 上打开 DuoCast，切到「接收 Windows 画面」\n2  在上方列表选择这台 Mac，点击「开始投屏」\n3  投屏中按 Mac 上的 Esc 可退出；点「停止投屏」结束发送":
                    return "1  Open DuoCast on your Mac and switch to “Receive from Windows”\n2  Pick that Mac above and click “Start Casting”\n3  Press Esc on the Mac to exit casting; click “Stop Casting” here to end";
                case "DuoCast 免费开源": return "DuoCast is free & open source";
                case "在 GitHub 点 Star": return "Star on GitHub";
                case "支持开发": return "Support development";
                case "在浏览器中打开 GitHub 仓库": return "Open the GitHub repository in your browser";
                case "在 GitHub 上 Star 或关注 DuoCast": return "Star or follow DuoCast on GitHub";
                case "最小化": return "Minimize";
                case "关闭": return "Close";
                case "设置": return "Settings";
                case "返回": return "Back";
                case "界面语言、软件更新与支持作者": return "Language, updates and supporting the author";
                case "界面语言": return "Language";
                case "即时切换整个控制台的中文 / English": return "Switch the whole console between 中文 and English instantly";
                case "切换后立即生效，并记住你的选择。": return "Takes effect immediately and is remembered on this PC.";
                case "联系与支持": return "Contact & Support";
                case "遇到问题或想支持作者？都可以从这里开始": return "Found a bug or want to support the author? Start here";
                case "在 GitHub 提 Issue": return "Open a GitHub Issue";
                case "报告 Bug 或提出功能建议": return "Report a bug or suggest a feature";
                case "微信打赏": return "WeChat Tip";
                case "请作者喝杯咖啡": return "Buy the author a coffee";
                case "微信扫码支持作者": return "Scan with WeChat to support";
                case "如果这个软件能帮助到你，可以考虑给作者一些支持，感激不尽": return "If DuoCast has been helpful, consider supporting the author — it truly means a lot.";
                case "打开微信 → 扫一扫 → 输入任意金额": return "Open WeChat → Scan → enter any amount you like";
                case "软件更新": return "Software Update";
                case "通过 GitHub Releases 检查并直接下载安装更新": return "Check GitHub Releases and install updates directly in the app";
                case "检查更新": return "Check for Updates";
                case "发布说明": return "Release Notes";
                case "打开文件夹": return "Open Folder";
                case "把闲置笔记本变成真正的副屏 · Apache-2.0 开源": return "Turn an idle laptop into a true second screen · Apache-2.0 open source";
                case "© 2026 mixsad · WPF / C++ · HDR10": return "© 2026 mixsad · WPF / C++ · HDR10";
                case "GitHub 仓库": return "GitHub Repository";
            }
            return null;
        }

        private bool IsDynamicElement(string name)
        {
            switch (name)
            {
                case "LocalChip": case "FooterStatus": case "FooterDevice":
                case "RecvStatus": case "RecvSub": case "RecvEvent":
                case "RecvStatRes": case "RecvStatFps": case "RecvStatRate":
                case "ResHint": case "SelectedInfo": case "SendEvent":
                case "SendFps": case "SendRate": case "SendDrops": case "SendResText":
                case "ScanStatus": case "BtnRecv": case "BtnSend": case "ResNative":
                case "UpdateBadge": case "UpdateStatus": case "UpdateDetail":
                    return true;
            }
            return false;
        }

        private void CollectI18n(DependencyObject parent)
        {
            foreach (object obj in LogicalTreeHelper.GetChildren(parent))
            {
                DependencyObject d = obj as DependencyObject;
                if (d == null) continue;
                FrameworkElement fe = d as FrameworkElement;
                TextBlock tb = d as TextBlock;
                if (tb != null && fe != null && !IsDynamicElement(fe.Name))
                {
                    string en = Tr(tb.Text);
                    if (en != null) _i18nText[tb] = new string[] { tb.Text, en };
                }
                ContentControl cc = d as ContentControl;
                if (cc != null && fe != null && !IsDynamicElement(fe.Name))
                {
                    string s = cc.Content as string;
                    if (s != null)
                    {
                        string en = Tr(s);
                        if (en != null) _i18nText[cc] = new string[] { s, en };
                    }
                }
                if (fe != null && fe.ToolTip is string)
                {
                    string tt = (string)fe.ToolTip;
                    string en = Tr(tt);
                    if (en != null) _i18nTips[fe] = new string[] { tt, en };
                }
                CollectI18n(d);
            }
        }

        private void ApplyLanguage()
        {
            foreach (KeyValuePair<FrameworkElement, string[]> kv in _i18nText)
            {
                string val = L(kv.Value[0], kv.Value[1]);
                TextBlock tb = kv.Key as TextBlock;
                if (tb != null) { tb.Text = val; continue; }
                ContentControl cc = kv.Key as ContentControl;
                if (cc != null) cc.Content = val;
            }
            foreach (KeyValuePair<FrameworkElement, string[]> kv in _i18nTips)
                kv.Key.ToolTip = L(kv.Value[0], kv.Value[1]);

            _langSwitching = true;
            if (_langZh != null) _langZh.IsChecked = (_lang == "zh");
            if (_langEn != null) _langEn.IsChecked = (_lang == "en");
            _langSwitching = false;

            if (_localName != null && _localName.Length > 0) RefreshDynamicTexts();
            RenderUpdateUi();
        }

        private void RefreshDynamicTexts()
        {
            if (_localChip != null) _localChip.Text = L("本机 · ", "This PC · ") + _localName;
            if (_footerDevice != null)
                _footerDevice.Text = string.Format("DuoCast {0} · {1}×{2}@{3}Hz", kVersion, _localW, _localH, _localRefresh);
            if (_resNative != null) _resNative.Content = L("原生", "Native");

            RefreshDiscoveryFooter();
            BuildMonitorList();
            UpdateSendOptionHints();

            if (_recvProc == null) ResetReceiverUi("接收未启动", "Receiver not started", "点击下方按钮，开始等待 Mac 连接", "Click the button below to start waiting for a Mac");
            else
            {
                _btnRecv.Content = L("停止接收", "Stop Receiving");
                _lastRecvLog = "";
                PollReceiverLog();
            }
            if (_recvEvent != null) _recvEvent.Text = L(_recvEventZh, _recvEventEn);

            if (_sendProc == null) ResetSenderUi(null, null);
            else
            {
                _btnSend.Content = L("停止投屏", "Stop Casting");
                if (_sendDrops != null) _sendDrops.Text = L("丢帧 ", "Drops ") + "0";
                _lastSendLog = "";
                PollSenderLog();
            }
            if (_sendEvent != null) _sendEvent.Text = L(_sendEventZh, _sendEventEn);

            _devicesDirty = true;
            if (_sendMode) RebuildDeviceList();
        }

        private void RefreshDiscoveryFooter()
        {
            if (_footerStatus == null) return;
            if (_udp == null) { _footerStatus.Text = L("局域网发现不可用", "LAN discovery unavailable"); return; }
            if (_discoveryBound) _footerStatus.Text = L("局域网发现已开启 · UDP " + kDiscoveryPort, "LAN discovery enabled · UDP " + kDiscoveryPort);
            else _footerStatus.Text = L("UDP " + kDiscoveryPort + " 已被占用 · 以客户端模式运行", "UDP " + kDiscoveryPort + " busy · running in client mode");
        }

        private void LoadQrImage()
        {
            try
            {
                using (Stream rs = Assembly.GetExecutingAssembly().GetManifestResourceStream("wechat_qr.jpg"))
                {
                    if (rs == null || _tipQrImage == null) return;
                    BitmapImage bi = new BitmapImage();
                    bi.BeginInit();
                    bi.StreamSource = rs;
                    bi.CacheOption = BitmapCacheOption.OnLoad;
                    bi.EndInit();
                    bi.Freeze();
                    _tipQrImage.Source = bi;
                }
            }
            catch { }
        }

        private void LoadBrandIcons()
        {
            try
            {
                using (Stream rs = Assembly.GetExecutingAssembly().GetManifestResourceStream("duocast_icon.png"))
                {
                    if (rs == null) return;
                    BitmapImage bi = new BitmapImage();
                    bi.BeginInit();
                    bi.StreamSource = rs;
                    bi.CacheOption = BitmapCacheOption.OnLoad;
                    bi.EndInit();
                    bi.Freeze();
                    Image header = N<Image>("HeaderIcon"); if (header != null) header.Source = bi;
                    Image settings = N<Image>("SettingsIcon"); if (settings != null) settings.Source = bi;
                    Image about = N<Image>("AboutIcon"); if (about != null) about.Source = bi;
                }
            }
            catch { }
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

            _hero = N<Grid>("Hero"); _mainContent = N<Grid>("MainContent"); _settingsPanel = N<Grid>("SettingsPanel");
            _btnSettings = N<Button>("BtnSettings"); _btnSettingsBack = N<Button>("BtnSettingsBack");
            _btnIssue = N<Button>("BtnIssue"); _btnDonate = N<Button>("BtnDonate");
            _btnUpdateCheck = N<Button>("BtnUpdateCheck"); _btnUpdateInstall = N<Button>("BtnUpdateInstall");
            _btnUpdateOpen = N<Button>("BtnUpdateOpen"); _btnUpdateNotes = N<Button>("BtnUpdateNotes");
            _btnAboutRepo = N<Button>("BtnAboutRepo");
            _langZh = N<RadioButton>("LangZh"); _langEn = N<RadioButton>("LangEn");
            _donatePanel = N<Border>("DonatePanel"); _updateStatusBar = N<Border>("UpdateStatusBar");
            _updateProgressTrack = N<Border>("UpdateProgressTrack"); _updateProgressFill = N<Border>("UpdateProgressFill");
            _heartCanvas = N<Canvas>("HeartCanvas"); _tipQrImage = N<Image>("TipQrImage");
            _settingsHeading = N<TextBlock>("SettingsHeading"); _settingsSubheading = N<TextBlock>("SettingsSubheading");
            _updateBadge = N<TextBlock>("UpdateBadge"); _updateStatusGlyph = N<TextBlock>("UpdateStatusGlyph");
            _updateStatus = N<TextBlock>("UpdateStatus"); _updateDetail = N<TextBlock>("UpdateDetail");
            _donateChevron = N<TextBlock>("DonateChevron");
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
            if (_btnSettings != null) _btnSettings.Click += delegate { OpenSettings(); };
            if (_btnSettingsBack != null) _btnSettingsBack.Click += delegate { CloseSettings(); };
            if (_btnIssue != null) _btnIssue.Click += delegate { OpenUrl(kIssuesUrl); };
            if (_btnDonate != null) _btnDonate.Click += delegate { ToggleDonate(); };
            if (_btnUpdateCheck != null) _btnUpdateCheck.Click += delegate { StartUpdateCheck(true); };
            if (_btnUpdateInstall != null) _btnUpdateInstall.Click += delegate { StartUpdateDownload(); };
            if (_btnUpdateNotes != null) _btnUpdateNotes.Click += delegate { if (_latestRelease != null) OpenUrl(_latestRelease.HtmlUrl); };
            if (_btnUpdateOpen != null) _btnUpdateOpen.Click += delegate { ShowUpdateInFolder(); };
            if (_btnAboutRepo != null) _btnAboutRepo.Click += delegate { OpenUrl(kGitHubUrl); };
            if (_langZh != null) _langZh.Checked += delegate { SwitchLanguage("zh"); };
            if (_langEn != null) _langEn.Checked += delegate { SwitchLanguage("en"); };
        }

        private void OpenUrl(string url)
        {
            try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
            catch { }
        }

        private void OpenSettings()
        {
            if (_settingsOpen) return;
            _settingsOpen = true;
            if (_hero != null) _hero.Visibility = Visibility.Collapsed;
            if (_mainContent != null) _mainContent.Visibility = Visibility.Collapsed;
            if (_settingsPanel != null)
            {
                _settingsPanel.Visibility = Visibility.Visible;
                AnimateIn(_settingsPanel, 10);
            }
            if (_updatePhase == UpdatePhase.Idle) StartUpdateCheck(false);
            else RenderUpdateUi();
        }

        private void CloseSettings()
        {
            if (!_settingsOpen) return;
            _settingsOpen = false;
            if (_settingsPanel != null) _settingsPanel.Visibility = Visibility.Collapsed;
            if (_hero != null) { _hero.Visibility = Visibility.Visible; AnimateIn(_hero, 6); }
            if (_mainContent != null) { _mainContent.Visibility = Visibility.Visible; AnimateIn(_mainContent, 6); }
        }

        private void AnimateIn(UIElement el, double dy)
        {
            if (el == null) return;
            el.Opacity = 0;
            TranslateTransform tt = new TranslateTransform(0, dy);
            el.RenderTransform = tt;
            Duration dur = TimeSpan.FromMilliseconds(240);
            DoubleAnimation fade = new DoubleAnimation(0, 1, dur);
            DoubleAnimation slide = new DoubleAnimation(dy, 0, dur);
            CubicEase ease = new CubicEase();
            ease.EasingMode = EasingMode.EaseOut;
            slide.EasingFunction = ease;
            el.BeginAnimation(UIElement.OpacityProperty, fade);
            tt.BeginAnimation(TranslateTransform.YProperty, slide);
        }

        private void SwitchLanguage(string lang)
        {
            if (_langSwitching) return;
            if (_lang == lang) return;
            _lang = lang;
            SavePrefs();
            ApplyLanguage();
            if (_langEn != null && lang == "en") AnimatePop(_langEn);
            if (_langZh != null && lang == "zh") AnimatePop(_langZh);
        }

        private void AnimatePop(FrameworkElement fe)
        {
            if (fe == null) return;
            fe.RenderTransformOrigin = new Point(0.5, 0.5);
            ScaleTransform st = new ScaleTransform(0.93, 0.93);
            fe.RenderTransform = st;
            BackEase ease = new BackEase();
            ease.EasingMode = EasingMode.EaseOut;
            ease.Amplitude = 0.45;
            DoubleAnimation ax = new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(300));
            DoubleAnimation ay = new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(300));
            ax.EasingFunction = ease; ay.EasingFunction = ease;
            st.BeginAnimation(ScaleTransform.ScaleXProperty, ax);
            st.BeginAnimation(ScaleTransform.ScaleYProperty, ay);
        }

        private void ToggleDonate()
        {
            _donateOpen = !_donateOpen;
            if (_donatePanel == null) return;
            if (_donateOpen)
            {
                _donatePanel.Visibility = Visibility.Visible;
                if (_donateChevron != null) _donateChevron.Text = "−";
                _donatePanel.Opacity = 0;
                ScaleTransform st = new ScaleTransform(0.94, 0.94);
                _donatePanel.RenderTransform = st;
                BackEase ease = new BackEase();
                ease.EasingMode = EasingMode.EaseOut;
                ease.Amplitude = 0.4;
                DoubleAnimation fade = new DoubleAnimation(0, 1, TimeSpan.FromMilliseconds(220));
                DoubleAnimation sx = new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(340));
                DoubleAnimation sy = new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(340));
                sx.EasingFunction = ease; sy.EasingFunction = ease;
                _donatePanel.BeginAnimation(UIElement.OpacityProperty, fade);
                st.BeginAnimation(ScaleTransform.ScaleXProperty, sx);
                st.BeginAnimation(ScaleTransform.ScaleYProperty, sy);
                SpawnHearts();
            }
            else
            {
                _donatePanel.Visibility = Visibility.Collapsed;
                if (_donateChevron != null) _donateChevron.Text = "+";
            }
        }

        private void SpawnHearts()
        {
            if (_heartCanvas == null) return;
            _heartCanvas.Children.Clear();
            Random rnd = new Random();
            for (int i = 0; i < 6; i++)
            {
                TextBlock heart = new TextBlock();
                heart.Text = "\uEB51";
                heart.FontFamily = new FontFamily("Segoe MDL2 Assets");
                heart.FontSize = 11 + rnd.Next(0, 5);
                heart.Foreground = BrushFrom(i % 2 == 0 ? "#68E391" : "#B7F5C9");
                heart.Opacity = 0.95;
                double startX = 74 + i * 17 + rnd.Next(-8, 9);
                double startY = 82 + rnd.Next(-6, 7);
                double dx = rnd.Next(-18, 19);
                double dy = -(38 + rnd.Next(0, 26));
                Canvas.SetLeft(heart, startX);
                Canvas.SetTop(heart, startY);
                _heartCanvas.Children.Add(heart);
                TranslateTransform tt = new TranslateTransform();
                heart.RenderTransform = tt;
                DoubleAnimation ax = new DoubleAnimation(dx, TimeSpan.FromMilliseconds(900));
                DoubleAnimation ay = new DoubleAnimation(dy, TimeSpan.FromMilliseconds(950));
                DoubleAnimation fade = new DoubleAnimation(0, TimeSpan.FromMilliseconds(900));
                fade.BeginTime = TimeSpan.FromMilliseconds(260);
                CubicEase ease = new CubicEase(); ease.EasingMode = EasingMode.EaseOut;
                ay.EasingFunction = ease; ax.EasingFunction = ease;
                tt.BeginAnimation(TranslateTransform.XProperty, ax);
                tt.BeginAnimation(TranslateTransform.YProperty, ay);
                heart.BeginAnimation(UIElement.OpacityProperty, fade);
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
                        else if (k == "language" && (v == "en" || v == "zh")) _lang = v;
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
                    "language=" + _lang + "\n" +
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

        private static bool IsWiredNicType(NetworkInterfaceType t)
        {
            return t != NetworkInterfaceType.Wireless80211
                && t != NetworkInterfaceType.Loopback
                && t != NetworkInterfaceType.Tunnel;
        }

        private static string NicFriendlyName(NetworkInterface nic, bool wired)
        {
            string name = !string.IsNullOrEmpty(nic.Name) ? nic.Name : nic.Description;
            try
            {
                if (wired && nic.Description != null &&
                    nic.Description.IndexOf("Thunderbolt", StringComparison.OrdinalIgnoreCase) >= 0)
                    return "Thunderbolt";
            }
            catch { }
            return name == null ? "" : name;
        }

        // 按目标 IP 匹配同网段本机网卡，优先返回有线网卡；用于识别连接类型和发送端绑定出口网卡
        private static bool TryFindLocalForPeer(IPAddress peer, out IPAddress local, out string linkName, out bool wired)
        {
            local = IPAddress.None; linkName = ""; wired = false;
            if (peer == null) return false;
            try
            {
                NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
                bool haveWifi = false; IPAddress wifiIp = IPAddress.None; string wifiName = "";
                foreach (NetworkInterface nic in nics)
                {
                    if (nic.OperationalStatus != OperationalStatus.Up) continue;
                    if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
                    IPInterfaceProperties props = nic.GetIPProperties();
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        if (ua.IPv4Mask == null) continue;
                        byte[] pb = peer.GetAddressBytes();
                        byte[] ab = ua.Address.GetAddressBytes();
                        byte[] mb = ua.IPv4Mask.GetAddressBytes();
                        if (pb.Length != 4 || ab.Length != 4 || mb.Length != 4) continue;
                        bool match = true;
                        for (int i = 0; i < 4; i++)
                        {
                            if ((pb[i] & mb[i]) != (ab[i] & mb[i])) { match = false; break; }
                        }
                        if (!match) continue;
                        bool w = IsWiredNicType(nic.NetworkInterfaceType);
                        string ln = NicFriendlyName(nic, w);
                        if (w)
                        {
                            local = ua.Address; linkName = ln; wired = true;
                            return true;
                        }
                        if (!haveWifi) { haveWifi = true; wifiIp = ua.Address; wifiName = ln; }
                    }
                }
                if (haveWifi) { local = wifiIp; linkName = wifiName; wired = false; return true; }
            }
            catch { }
            return false;
        }

        private static string FindLocalIpForPeer(string peerIp)
        {
            IPAddress peer;
            if (!IPAddress.TryParse(peerIp, out peer)) return "";
            IPAddress local; string ln; bool w;
            if (!TryFindLocalForPeer(peer, out local, out ln, out w)) return "";
            return local.ToString();
        }

        private static bool TryDescribeLinkForLocal(IPAddress localIp, out bool wired, out string linkName)
        {
            wired = false; linkName = "";
            if (localIp == null) return false;
            try
            {
                NetworkInterface[] nics = NetworkInterface.GetAllNetworkInterfaces();
                foreach (NetworkInterface nic in nics)
                {
                    if (nic.OperationalStatus != OperationalStatus.Up) continue;
                    IPInterfaceProperties props = nic.GetIPProperties();
                    foreach (UnicastIPAddressInformation ua in props.UnicastAddresses)
                    {
                        if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                        if (!ua.Address.Equals(localIp)) continue;
                        wired = IsWiredNicType(nic.NetworkInterfaceType);
                        linkName = NicFriendlyName(nic, wired);
                        return true;
                    }
                }
            }
            catch { }
            return false;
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
            string localLinkLabel = "";
            try
            {
                IPAddress localAddr;
                if (IPAddress.TryParse(_localIp, out localAddr))
                {
                    bool localWired; string localLinkName;
                    if (TryDescribeLinkForLocal(localAddr, out localWired, out localLinkName))
                        localLinkLabel = localWired && !string.IsNullOrEmpty(localLinkName)
                            ? " · " + localLinkName : " · Wi-Fi";
                }
            }
            catch { }
            _locIp.Text = _localIp + localLinkLabel;
            _locId.Text = _localId;
            _locModel.Text = _localModel;
            _localChip.Text = L("本机 · ", "This PC · ") + _localName;
            _footerDevice.Text = string.Format("DuoCast {0} · {1}×{2}@{3}Hz", kVersion, _localW, _localH, _localRefresh);
            _resNative.Content = L("原生", "Native");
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
                rb.Content = string.Format("{0} · {1}×{2}", i == 0 ? L("主屏", "Main") : L("屏 ", "Display ") + (i + 1), s.Bounds.Width, s.Bounds.Height);
                rb.Tag = i;
                rb.IsChecked = (i == _selectedMonitor && _selectedMonitor < screens.Length);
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
                tb.Text = L("未检测到显示器（将使用主屏）", "No display detected (the primary display will be used)");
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
            _resHint.Text = string.Format(L("输出 {0}×{1} · 主屏 {2}×{3} @ {4}Hz", "Output {0}×{1} · Main {2}×{3} @ {4}Hz"), rw, rh, _localW, _localH, _localRefresh);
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
                SetRecvEvent("缺少接收组件 DuoCastReceiver.exe，请重新获取完整客户端", "Missing receiver component DuoCastReceiver.exe. Please download the complete client again.");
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
                            ResetReceiverUi("接收服务已关闭", "Receiver service closed", "点击下方按钮可重新启动接收", "Click the button below to start receiving again");
                        }));
                    }
                    catch { }
                };
                _recvProc.Start();
                SetRecvEvent("接收服务已就绪，等待 Mac 发起投屏…", "Receiver ready — waiting for a Mac to cast…");
                _btnRecv.Style = (Style)_win.FindResource("StopBtn");
                _btnRecv.Content = L("停止接收", "Stop Receiving");
                _recvStatus.Text = L("等待 Mac 连接…", "Waiting for Mac…");
                _recvSub.Text = _recvFullscreen
                    ? string.Format(L("将在显示器 {0} 全屏显示 · 等待 Mac 发起投屏", "Will show full screen on display {0} · waiting for Mac"), _selectedMonitor + 1)
                    : L("保持 DuoCast 打开 · Mac 连接后弹出可缩放窗口", "Keep DuoCast open · a resizable window opens when the Mac connects");
                _recvStatRes.Text = "—"; _recvStatFps.Text = "—"; _recvStatRate.Text = "—";
                _recvGlyph.Foreground = BrushFrom("#64D2FF");
                _busyFlag = false;
                if (_chkRecvHdr != null) _chkRecvHdr.IsEnabled = false;
            }
            catch (Exception ex)
            {
                _recvProc = null;
                SetRecvEvent("启动失败：" + ex.Message, "Failed to start: " + ex.Message);
            }
        }

        private void ResetReceiverUi(string statusZh, string statusEn, string subZh, string subEn)
        {
            _recvStatus.Text = L(statusZh, statusEn);
            _recvSub.Text = L(subZh, subEn);
            _recvStatRes.Text = "—"; _recvStatFps.Text = "—"; _recvStatRate.Text = "—";
            _btnRecv.Style = (Style)_win.FindResource("PrimaryBtn");
            _btnRecv.Content = L("启动接收", "Start Receiving");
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
            ResetReceiverUi("接收未启动", "Receiver not started", "点击下方按钮，开始等待 Mac 连接", "Click the button below to start waiting for a Mac");
            if (userInitiated) SetRecvEvent("已停止接收，可随时重新启动", "Receiver stopped. You can start it again anytime.");
        }

        private void SetRecvEvent(string zh, string en)
        {
            _recvEventZh = zh; _recvEventEn = en;
            if (_recvEvent != null) _recvEvent.Text = L(zh, en);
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
                SetSendEvent("请先在上方选择一台 Mac", "Pick a Mac from the list above first");
                return;
            }
            if (!File.Exists(_senderExe))
            {
                SetSendEvent("缺少发送组件 DuoCastSender.exe，请重新获取完整客户端", "Missing sender component DuoCastSender.exe. Please download the complete client again.");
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
            string bindIp = FindLocalIpForPeer(dev.Ip);
            if (!string.IsNullOrEmpty(bindIp)) sb.Append(" --bind-ip ").Append(bindIp);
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
                            ResetSenderUi("发送端已退出，请查看运行日志", "Sender exited. Check the log for details.");
                        }));
                    }
                    catch { }
                };
                _sendProc.Start();
                try { _sendProc.BeginOutputReadLine(); _sendProc.BeginErrorReadLine(); } catch { }
                _btnSend.Style = (Style)_win.FindResource("StopBtn");
                _btnSend.Content = L("停止投屏", "Stop Casting");
                _sendStats.Visibility = Visibility.Visible;
                _sendFps.Text = "— fps"; _sendRate.Text = "— Mbps"; _sendDrops.Text = L("丢帧 0", "Drops 0");
                _sendResText.Text = string.Format("{0}×{1}@{2}", rw, rh, fps);
                _sendFps.Foreground = BrushFrom("#30D158");
                SetSendEvent("正在连接 " + dev.Name + "…", "Connecting to " + dev.Name + "…");
                _busyFlag = true;
                if (_chkSendHdr != null) _chkSendHdr.IsEnabled = false;
            }
            catch (Exception ex)
            {
                _sendProc = null;
                SetSendEvent("启动失败：" + ex.Message, "Failed to start: " + ex.Message);
            }
        }

        private void ResetSenderUi(string evZh, string evEn)
        {
            _btnSend.Style = (Style)_win.FindResource("PrimaryBtn");
            _btnSend.Content = L("开始投屏", "Start Casting");
            _sendStats.Visibility = Visibility.Collapsed;
            if (evZh != null) SetSendEvent(evZh, evEn);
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
            ResetSenderUi(userInitiated ? "已停止投屏" : "发送端已退出，请查看运行日志",
                          userInitiated ? "Casting stopped" : "Sender exited. Check the log for details.");
        }

        private void SetSendEvent(string zh, string en)
        {
            _sendEventZh = zh; _sendEventEn = en;
            if (_sendEvent != null) _sendEvent.Text = L(zh, en);
        }

        // ------------------------------------------------------------ discovery
        private static string JsonEsc(string s)
        {
            if (s == null) return "";
            return s.Replace("\\", "\\\\").Replace("\"", "\\\"").Replace("\r", "").Replace("\n", " ");
        }

        private string BuildLocalJson(string requesterIp)
        {
            string advIp = _localIp;
            if (!string.IsNullOrEmpty(requesterIp))
            {
                IPAddress peer;
                if (IPAddress.TryParse(requesterIp, out peer))
                {
                    IPAddress local; string ln; bool wiredToPeer;
                    if (TryFindLocalForPeer(peer, out local, out ln, out wiredToPeer)) advIp = local.ToString();
                }
            }
            int w = _localW, h = _localH;
            StringBuilder sb = new StringBuilder();
            sb.Append("{");
            sb.Append("\"v\":1,\"app\":\"DuoCast Windows\",\"ver\":\"" + kVersion + "\",");
            sb.Append("\"id\":\"").Append(JsonEsc(_localId)).Append("\",");
            sb.Append("\"name\":\"").Append(JsonEsc(_localName)).Append("\",");
            sb.Append("\"model\":\"").Append(JsonEsc(_localModel)).Append("\",");
            sb.Append("\"ip\":\"").Append(JsonEsc(advIp)).Append("\",");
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
                if (_footerStatus != null) _footerStatus.Text = L("局域网发现不可用：", "LAN discovery unavailable: ") + ex.Message;
                return;
            }
            _localGpu = GetGpuName();
            RefreshDiscoveryFooter();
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
                            string pkt = "DCDR1" + BuildLocalJson(from.Address.ToString());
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
                        // 多网卡时用实际来源地址：JSON 里的 ip 可能固定写的是 Wi-Fi 地址，而应答是从有线接口收到的
                        if (!from.Address.Equals(IPAddress.Loopback)) d.Ip = from.Address.ToString();
                        else if (string.IsNullOrEmpty(d.Ip) || d.Ip == "0.0.0.0") d.Ip = from.Address.ToString();
                        IPAddress localIp; string linkName; bool wired;
                        if (TryFindLocalForPeer(from.Address, out localIp, out linkName, out wired))
                        {
                            d.LinkWired = wired; d.LinkName = linkName;
                        }
                        else
                        {
                            IPAddress jsonAddr;
                            if (IPAddress.TryParse(d.Ip, out jsonAddr) && TryDescribeLinkForLocal(jsonAddr, out wired, out linkName))
                            {
                                d.LinkWired = wired; d.LinkName = linkName;
                            }
                        }
                        d.LastSeen = DateTime.Now;
                        lock (_devLock)
                        {
                            DeviceInfo old;
                            // 同一设备同时经 Wi-Fi 与有线应答时优先保留有线地址；也不让 Wi-Fi 刷新有线条目的存活时间
                            bool keepWired = _devices.TryGetValue(d.Id, out old) && old.LinkWired && !d.LinkWired;
                            if (!keepWired)
                            {
                                _devices[d.Id] = d;
                                _devicesDirty = true;
                            }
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
            if (d == null) return L("尚未选择 Mac", "No Mac selected");
            string spec = d.Width > 0
                ? string.Format("{0}×{1}", d.Width, d.Height) + (d.Refresh > 0 ? "@" + d.Refresh + "Hz" : "")
                : "Mac";
            string link = d.LinkWired ? L("有线", "Wired") : "Wi-Fi";
            if (d.LinkWired && !string.IsNullOrEmpty(d.LinkName)) link += " · " + d.LinkName;
            return string.Format(L("已选择：{0} · {1} · {2}{3} · {4}", "Selected: {0} · {1} · {2}{3} · {4}"),
                d.Name, d.Ip, spec, d.Hdr ? L(" · 支持 HDR10", " · HDR10 ready") : "", link);
        }

        private void RebuildDeviceList()
        {
            _devicesDirty = false;
            List<DeviceInfo> list = SnapshotDevices();
            _deviceList.Children.Clear();
            if (list.Count == 0)
            {
                _emptyDevices.Visibility = Visibility.Visible;
                _scanStatus.Text = L("正在搜索同一局域网内的 Mac…", "Searching for Macs on the same LAN…");
                _scanDot.Fill = BrushFrom("#3DDC84");
                _selectedInfo.Text = L("尚未选择 Mac", "No Mac selected");
                return;
            }
            _emptyDevices.Visibility = Visibility.Collapsed;
            _scanStatus.Text = string.Format(L("发现 {0} 台可投屏设备 · 同一局域网（Wi-Fi / 有线）自动刷新", "{0} castable device(s) found · auto-refreshing over Wi-Fi / wired LAN"), list.Count);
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
                Border linkBadge = new Border();
                linkBadge.Background = BrushFrom(dev.LinkWired ? "#123322" : "#182132");
                linkBadge.CornerRadius = new CornerRadius(6);
                linkBadge.Padding = new Thickness(6, 1, 6, 1); linkBadge.Margin = new Thickness(7, 0, 0, 0);
                linkBadge.VerticalAlignment = VerticalAlignment.Center;
                linkBadge.Child = new TextBlock { Text = dev.LinkWired ? L("有线", "Wired") : "Wi-Fi", FontSize = 9.5, FontWeight = FontWeights.SemiBold, Foreground = BrushFrom(dev.LinkWired ? "#6FE39A" : "#93A0B8") };
                titleRow.Children.Add(linkBadge);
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
                string linkSuffix = dev.LinkWired && !string.IsNullOrEmpty(dev.LinkName) ? " · " + dev.LinkName : "";
                ts.Text = string.Format("{0} · {1}{2}{3}", model, dev.Ip, screen, linkSuffix);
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
                    busyBadge.Child = new TextBlock { Text = L("使用中", "In use"), FontSize = 10.5, Foreground = BrushFrom("#FFC266") };
                    right.Children.Add(busyBadge);
                }
                Border badge = new Border();
                badge.Background = BrushFrom(sel ? "#0F3764" : "#152033");
                badge.BorderBrush = BrushFrom(sel ? "#2E7AD6" : "#243149");
                badge.BorderThickness = new Thickness(1);
                badge.CornerRadius = new CornerRadius(7);
                badge.Padding = new Thickness(8, 3, 8, 3);
                badge.Child = new TextBlock { Text = sel ? L("已选择", "Selected") : L("在线", "Online"), FontSize = 10.5, FontWeight = sel ? FontWeights.SemiBold : FontWeights.Normal, Foreground = BrushFrom(sel ? "#8CC8FF" : "#7FD99C") };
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
                _recvStatus.Text = hdr10Out
                    ? L("正在接收 HDR10 画面", "Receiving HDR10")
                    : (hdrToSdr ? L("正在接收 HDR 画面 · SDR 色调映射", "Receiving HDR · tone-mapped to SDR") : L("正在接收 Mac 画面", "Receiving Mac screen"));
                _recvSub.Text = hdrToSdr
                    ? L("开启 Windows HDR 并勾选「HDR10 显示」可还原本色 · 按 Esc 退出", "Enable Windows HDR and tick “HDR10 display” for true colors · press Esc to exit")
                    : (hdr10Out
                        ? L("HDR10 · 10-bit BT.2020/PQ 原生显示 · 按 Esc 退出", "HDR10 · 10-bit BT.2020/PQ native output · press Esc to exit")
                        : L("连接稳定 · 关闭窗口或按 Esc 可退出接收", "Connection stable · close the window or press Esc to exit"));
                _recvGlyph.Foreground = BrushFrom("#3DDC84");
            }
            else
            {
                _recvStatus.Text = L("等待 Mac 连接…", "Waiting for Mac…");
                _recvSub.Text = _recvFullscreen
                    ? string.Format(L("将在显示器 {0} 全屏显示 · 等待 Mac 发起投屏", "Will show full screen on display {0} · waiting for Mac"), _selectedMonitor + 1)
                    : L("保持 DuoCast 打开 · Mac 连接后弹出可缩放窗口", "Keep DuoCast open · a resizable window opens when the Mac connects");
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
                SetSendEvent(senderHdr ? "已连接 · 正在发送 HDR10 画面" : "已连接 · 正在发送画面", senderHdr ? "Connected · streaming HDR10" : "Connected · streaming now");
            else if (log.IndexOf("DCC1 sent", StringComparison.Ordinal) >= 0)
                SetSendEvent(senderHdr ? "已连接 · 正在发送 HDR10 画面" : "已连接 · 正在发送画面", senderHdr ? "Connected · streaming HDR10" : "Connected · streaming now");
            else if (log.IndexOf("TCP 连接失败", StringComparison.Ordinal) >= 0 || log.IndexOf("connect failed", StringComparison.OrdinalIgnoreCase) >= 0)
                SetSendEvent("连接失败：请确认 Mac 端已启动接收", "Connection failed: make sure the Mac is receiving");

            Match m = Regex.Match(log, @"stat:.*?fps=(\d+).*?mbps=([\d.]+).*?drops=(\d+)");
            if (m.Success)
            {
                _sendFps.Text = m.Groups[1].Value + " fps";
                _sendRate.Text = m.Groups[2].Value + " Mbps";
                _sendDrops.Text = L("丢帧 " + m.Groups[3].Value, "Drops " + m.Groups[3].Value);
            }
        }

        // ------------------------------------------------------------ settings: updates
        private void InitSettingsUi()
        {
            try { ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072; } catch { }
            RenderUpdateUi();
        }

        private string CurrentVersion
        {
            get
            {
                string ov = Environment.GetEnvironmentVariable("DUOCAST_VERSION_OVERRIDE");
                if (!string.IsNullOrEmpty(ov))
                {
                    ov = ov.Trim().TrimStart('v', 'V');
                    if (ov.Length > 0) return ov;
                }
                return kVersion;
            }
        }

        private static int[] ParseVersion(string v)
        {
            string[] parts = (v ?? "0").Trim().TrimStart('v', 'V').Split('.');
            int[] nums = new int[parts.Length];
            for (int i = 0; i < parts.Length; i++)
            {
                int n = 0;
                string digits = Regex.Match(parts[i], @"^\d+").Value;
                if (digits.Length > 0) int.TryParse(digits, out n);
                nums[i] = n;
            }
            return nums;
        }

        private static int CompareVersion(string a, string b)
        {
            int[] pa = ParseVersion(a), pb = ParseVersion(b);
            int n = Math.Max(pa.Length, pb.Length);
            for (int i = 0; i < n; i++)
            {
                int x = i < pa.Length ? pa[i] : 0;
                int y = i < pb.Length ? pb[i] : 0;
                if (x != y) return x.CompareTo(y);
            }
            return 0;
        }

        private ReleaseInfo FetchLatestRelease()
        {
            HttpWebRequest req = (HttpWebRequest)WebRequest.Create(kLatestReleaseApi);
            req.UserAgent = "DuoCast/" + kVersion + " (Windows)";
            req.Accept = "application/vnd.github+json";
            req.Timeout = 15000;
            req.ReadWriteTimeout = 15000;
            req.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
            string json;
            using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
            using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8))
                json = sr.ReadToEnd();

            Match mt = Regex.Match(json, "\"tag_name\"\\s*:\\s*\"([^\"]+)\"");
            if (!mt.Success) throw new Exception("invalid GitHub release response");
            ReleaseInfo rel = new ReleaseInfo();
            rel.Tag = Regex.Unescape(mt.Groups[1].Value);
            rel.Version = rel.Tag.Trim().TrimStart('v', 'V');
            Match mh = Regex.Match(json, "\"html_url\"\\s*:\\s*\"([^\"]+)\"");
            if (mh.Success) rel.HtmlUrl = Regex.Unescape(mh.Groups[1].Value);
            Match mb = Regex.Match(json, "\"body\"\\s*:\\s*\"((?:\\\\.|[^\"\\\\])*)\"");
            if (mb.Success)
            {
                string notes = RegeXUnescapeSafe(mb.Groups[1].Value);
                notes = notes.Replace("\r\n", "\n").Replace("\r", "\n");
                notes = Regex.Replace(notes, "[#*`>]", "");
                notes = Regex.Replace(notes, @"\s+", " ").Trim();
                rel.Notes = notes;
            }
            foreach (Match mu in Regex.Matches(json, "\"browser_download_url\"\\s*:\\s*\"([^\"]+)\""))
            {
                string url = Regex.Unescape(mu.Groups[1].Value);
                if (url.EndsWith(".zip", StringComparison.OrdinalIgnoreCase) && url.IndexOf("windows", StringComparison.OrdinalIgnoreCase) >= 0)
                {
                    rel.AssetUrl = url;
                    int slash = url.LastIndexOf('/');
                    rel.AssetName = slash >= 0 ? url.Substring(slash + 1) : url;
                    break;
                }
            }
            return rel;
        }

        private static string RegeXUnescapeSafe(string raw)
        {
            try { return Regex.Unescape(raw); } catch { return raw; }
        }

        private void StartUpdateCheck(bool userInitiated)
        {
            if (_updateRunning) return;
            _updateRunning = true;
            _updatePhase = UpdatePhase.Checking;
            _updateDetailZh = ""; _updateDetailEn = "";
            RenderUpdateUi();
            ThreadPool.QueueUserWorkItem(delegate
            {
                ReleaseInfo rel = null;
                string errZh = "", errEn = "";
                try { rel = FetchLatestRelease(); }
                catch (Exception ex)
                {
                    errZh = "检查更新失败：" + ex.Message;
                    errEn = "Update check failed: " + ex.Message;
                }
                try
                {
                    _win.Dispatcher.BeginInvoke(new Action(delegate
                    {
                        _updateRunning = false;
                        if (rel == null)
                        {
                            _latestRelease = null;
                            _updatePhase = UpdatePhase.Error;
                            _updateMsgZh = errZh;
                            _updateMsgEn = errEn;
                            RenderUpdateUi();
                            return;
                        }
                        if (string.IsNullOrEmpty(rel.AssetUrl) && CompareVersion(rel.Version, CurrentVersion) > 0)
                        {
                            _latestRelease = null;
                            _updatePhase = UpdatePhase.Error;
                            _updateMsgZh = "最新版本没有提供 Windows 安装包";
                            _updateMsgEn = "The latest release does not include a Windows package";
                            RenderUpdateUi();
                            return;
                        }
                        _latestRelease = rel;
                        string cur = CurrentVersion;
                        if (CompareVersion(rel.Version, cur) > 0)
                        {
                            _updatePhase = UpdatePhase.Available;
                        }
                        else
                        {
                            _updatePhase = UpdatePhase.UpToDate;
                        }
                        RenderUpdateUi();
                    }));
                }
                catch { }
            });
        }

        private void RenderUpdateUi()
        {
            if (_updateStatus == null || _updateStatusBar == null || _updateBadge == null) return;
            string cur = CurrentVersion;
            _updateBadge.Text = "v" + cur;

            bool canInstall = _latestRelease != null && !string.IsNullOrEmpty(_latestRelease.AssetUrl)
                && CompareVersion(_latestRelease.Version, cur) > 0
                && (_updatePhase == UpdatePhase.Available || _updatePhase == UpdatePhase.Error);

            if (_btnUpdateCheck != null)
            {
                bool busy = _updatePhase == UpdatePhase.Checking || _updatePhase == UpdatePhase.Downloading
                    || _updatePhase == UpdatePhase.Extracting || _updatePhase == UpdatePhase.Installing;
                _btnUpdateCheck.IsEnabled = !busy;
                _btnUpdateCheck.Content = _updatePhase == UpdatePhase.Checking
                    ? L("检查中…", "Checking…")
                    : L("检查更新", "Check for Updates");
            }
            if (_btnUpdateInstall != null)
            {
                _btnUpdateInstall.Visibility = canInstall ? Visibility.Visible : Visibility.Collapsed;
                if (canInstall)
                    _btnUpdateInstall.Content = L("下载并安装 v" + _latestRelease.Version, "Download & Install v" + _latestRelease.Version);
            }
            if (_btnUpdateOpen != null) _btnUpdateOpen.Visibility = _updatePhase == UpdatePhase.ManualInstall ? Visibility.Visible : Visibility.Collapsed;
            if (_btnUpdateNotes != null)
            {
                bool showNotes = _latestRelease != null && !string.IsNullOrEmpty(_latestRelease.HtmlUrl)
                    && (_updatePhase == UpdatePhase.Available || _updatePhase == UpdatePhase.UpToDate
                        || (_updatePhase == UpdatePhase.Error && CompareVersion(_latestRelease.Version, cur) > 0));
                _btnUpdateNotes.Visibility = showNotes ? Visibility.Visible : Visibility.Collapsed;
            }
            bool showProgress = _updatePhase == UpdatePhase.Downloading || _updatePhase == UpdatePhase.Extracting || _updatePhase == UpdatePhase.Installing;
            if (_updateProgressTrack != null)
            {
                _updateProgressTrack.Visibility = showProgress ? Visibility.Visible : Visibility.Collapsed;
                double tw = _updateProgressTrack.ActualWidth > 0 ? _updateProgressTrack.ActualWidth : 330;
                double pct = _updatePhase == UpdatePhase.Downloading ? _updatePercent : 100;
                if (pct < 0) pct = 0; if (pct > 100) pct = 100;
                if (_updateProgressFill != null)
                {
                    _updateProgressFill.Width = Math.Max(0, tw * pct / 100.0);
                    _updateProgressFill.Visibility = showProgress ? Visibility.Visible : Visibility.Collapsed;
                }
            }

            string bg = "#0D1828", border = "#1E3A5C", glyphColor = "#64C8FF", textColor = "#BFD7F5";
            string glyph = "\uE895";
            string textZh = "打开设置后会自动检查更新", textEn = "Updates are checked automatically when Settings opens";
            string ver = _latestRelease != null ? _latestRelease.Version : "";

            switch (_updatePhase)
            {
                case UpdatePhase.Checking:
                    glyph = "\uE895";
                    textZh = "正在检查 GitHub Releases…"; textEn = "Checking GitHub Releases…";
                    break;
                case UpdatePhase.UpToDate:
                    bg = "#10231B"; border = "#1F4A34"; glyphColor = "#37D67A"; textColor = "#7FE0A4"; glyph = "\uE73E";
                    textZh = "已是最新版本（v" + cur + "）"; textEn = "You're up to date (v" + cur + ")";
                    break;
                case UpdatePhase.Available:
                    bg = "#0D1B2E"; border = "#24568C"; glyphColor = "#64C8FF"; textColor = "#8CC8FF"; glyph = "\uE896";
                    textZh = "发现新版本 v" + ver + "，可直接下载安装。"; textEn = "Version v" + ver + " is available. Download and install it here.";
                    break;
                case UpdatePhase.Downloading:
                    glyph = "\uE896";
                    textZh = "正在下载 v" + ver + "… " + _updatePercent + "%"; textEn = "Downloading v" + ver + "… " + _updatePercent + "%";
                    break;
                case UpdatePhase.Extracting:
                    glyph = "\uE895";
                    textZh = "正在解压并校验更新包…"; textEn = "Extracting and verifying the update package…";
                    break;
                case UpdatePhase.Installing:
                    glyph = "\uE895";
                    textZh = "正在替换并重启 DuoCast…"; textEn = "Replacing DuoCast and restarting…";
                    break;
                case UpdatePhase.ManualInstall:
                    bg = "#10231B"; border = "#1F4A34"; glyphColor = "#37D67A"; textColor = "#7FE0A4"; glyph = "\uE73E";
                    textZh = "v" + ver + " 更新包已保存"; textEn = "Update v" + ver + " saved";
                    break;
                case UpdatePhase.Error:
                    bg = "#2B1518"; border = "#6E3340"; glyphColor = "#FF8A8A"; textColor = "#FFB3B3"; glyph = "\uE783";
                    textZh = _updateMsgZh; textEn = _updateMsgEn;
                    break;
            }
            _updateStatusBar.Background = BrushFrom(bg);
            _updateStatusBar.BorderBrush = BrushFrom(border);
            _updateStatusGlyph.Text = glyph;
            _updateStatusGlyph.Foreground = BrushFrom(glyphColor);
            _updateStatus.Foreground = BrushFrom(textColor);
            _updateStatus.Text = L(textZh, textEn);

            if (_updateDetail != null)
            {
                string detailZh = _updateDetailZh, detailEn = _updateDetailEn;
                if (_updatePhase == UpdatePhase.ManualInstall) { detailZh = _savedUpdatePath; detailEn = _savedUpdatePath; }
                bool showDetail = !string.IsNullOrEmpty(detailZh) && (_updatePhase == UpdatePhase.ManualInstall);
                _updateDetail.Visibility = showDetail ? Visibility.Visible : Visibility.Collapsed;
                _updateDetail.Text = showDetail ? L(detailZh, detailEn) : "";
            }
        }

        private void FailUpdate(string zhPrefix, string enPrefix, Exception ex)
        {
            _updateRunning = false;
            _updatePhase = UpdatePhase.Error;
            _updateMsgZh = zhPrefix + (ex == null ? "" : ex.Message);
            _updateMsgEn = enPrefix + (ex == null ? "" : ex.Message);
            RenderUpdateUi();
        }

        private void StartUpdateDownload()
        {
            if (_updateRunning || _latestRelease == null || string.IsNullOrEmpty(_latestRelease.AssetUrl)) return;
            _updateRunning = true;
            _updatePercent = 0; _updateProgress = 0;
            _updatePhase = UpdatePhase.Downloading;
            RenderUpdateUi();

            string stage = Path.Combine(Path.GetTempPath(), "DuoCastUpdate_" + Process.GetCurrentProcess().Id + "_" + DateTime.Now.ToString("HHmmss"));
            string zip;
            try
            {
                if (Directory.Exists(stage)) Directory.Delete(stage, true);
                Directory.CreateDirectory(stage);
                zip = Path.Combine(stage, string.IsNullOrEmpty(_latestRelease.AssetName)
                    ? ("DuoCast-v" + _latestRelease.Version + "-Windows.zip") : _latestRelease.AssetName);
            }
            catch (Exception ex)
            {
                FailUpdate("无法创建临时目录：", "Could not create the temporary folder: ", ex);
                return;
            }

            string assetUrl = _latestRelease.AssetUrl;
            ThreadPool.QueueUserWorkItem(delegate
            {
                string err = null;
                try
                {
                    DownloadUpdateWithFallback(assetUrl, zip, delegate(int pct)
                    {
                        _updatePercent = pct;
                        _updateProgress = pct;
                        try { _win.Dispatcher.BeginInvoke(new Action(delegate { RenderUpdateUi(); })); } catch { }
                    });
                }
                catch (Exception ex) { err = ex.Message; }
                if (err != null)
                {
                    try { if (Directory.Exists(stage)) Directory.Delete(stage, true); } catch { }
                    try
                    {
                        _win.Dispatcher.BeginInvoke(new Action(delegate
                        {
                            FailUpdate("下载更新失败：", "Update download failed: ", new Exception(err));
                        }));
                    }
                    catch { }
                    return;
                }
                try
                {
                    _win.Dispatcher.BeginInvoke(new Action(delegate
                    {
                        _updatePercent = 100; _updateProgress = 100;
                        _updatePhase = UpdatePhase.Extracting;
                        RenderUpdateUi();
                        ThreadPool.QueueUserWorkItem(delegate { ExtractAndInstall(zip, stage); });
                    }));
                }
                catch { }
            });
        }

        // 更新包下载：优先官方 GitHub 直连，失败后自动切换国内可用的加速镜像。
        // 使用手动重定向 + 超时控制，避免 .NET WebClient 在 GitHub 不通时无限卡在 0%。
        private static readonly string[] kUpdateMirrors = new string[]
        {
            "https://gh-proxy.com/",
            "https://gh-proxy.org/",
            "https://ghfast.top/",
            "https://ghproxy.net/"
        };

        private static IPEndPoint ForceIPv4Bind(ServicePoint servicePoint, IPEndPoint remoteEndPoint, int retryCount)
        {
            if (remoteEndPoint != null && remoteEndPoint.Address != null
                && remoteEndPoint.Address.AddressFamily == AddressFamily.InterNetworkV6)
                return new IPEndPoint(IPAddress.IPv6Any, 0);
            return new IPEndPoint(IPAddress.Any, 0);
        }

        private static void DownloadUpdateWithFallback(string assetUrl, string destFile, Action<int> report)
        {
            List<string> candidates = new List<string>();
            candidates.Add(assetUrl);
            for (int i = 0; i < kUpdateMirrors.Length; i++) candidates.Add(kUpdateMirrors[i] + assetUrl);
            Exception last = null;
            for (int i = 0; i < candidates.Count; i++)
            {
                try
                {
                    try { if (File.Exists(destFile)) File.Delete(destFile); } catch { }
                    TryDownloadUrl(candidates[i], destFile, report);
                    return;
                }
                catch (Exception ex)
                {
                    last = ex;
                    try { if (File.Exists(destFile)) File.Delete(destFile); } catch { }
                }
            }
            throw new Exception(last != null ? last.Message : "Download failed");
        }

        private static void TryDownloadUrl(string url, string destFile, Action<int> report)
        {
            Uri current = new Uri(url);
            for (int hop = 0; hop < 8; hop++)
            {
                HttpWebRequest req = (HttpWebRequest)WebRequest.Create(current);
                req.UserAgent = "DuoCast/" + kVersion;
                req.Timeout = 7000;
                req.ReadWriteTimeout = 12000;
                req.AllowAutoRedirect = false;
                req.AutomaticDecompression = DecompressionMethods.None;
                try { req.ServicePoint.BindIPEndPointDelegate = new BindIPEndPoint(ForceIPv4Bind); } catch { }
                using (HttpWebResponse resp = (HttpWebResponse)req.GetResponse())
                {
                    int code = (int)resp.StatusCode;
                    if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308)
                    {
                        string loc = resp.Headers["Location"];
                        if (string.IsNullOrEmpty(loc)) throw new WebException("Redirect without Location header");
                        current = new Uri(current, loc);
                        continue;
                    }
                    if (code != 200) throw new WebException("HTTP " + code);
                    long total = resp.ContentLength;
                    long received = 0;
                    int lastPct = -1;
                    Stopwatch sw = Stopwatch.StartNew();
                    using (Stream s = resp.GetResponseStream())
                    using (FileStream fs = new FileStream(destFile, FileMode.Create, FileAccess.Write, FileShare.None))
                    {
                        byte[] buf = new byte[32768];
                        int n;
                        while ((n = s.Read(buf, 0, buf.Length)) > 0)
                        {
                            fs.Write(buf, 0, n);
                            received += n;
                            int pct = total > 0 ? (int)Math.Min(100, received * 100 / total) : 0;
                            if (pct != lastPct && (pct == 100 || sw.ElapsedMilliseconds >= 90))
                            {
                                lastPct = pct;
                                sw.Restart();
                                if (report != null) report(pct);
                            }
                        }
                        fs.Flush();
                    }
                    if (total > 0 && received != total)
                        throw new IOException("Incomplete download (" + received + "/" + total + " bytes)");
                    if (received < 50000)
                        throw new IOException("Downloaded file is too small");
                    if (report != null) report(100);
                    return;
                }
            }
            throw new WebException("Too many redirects");
        }

        private void ExtractAndInstall(string zip, string stage)
        {
            try
            {
                string unpack = Path.Combine(stage, "unpacked");
                if (Directory.Exists(unpack)) Directory.Delete(unpack, true);
                ZipFile.ExtractToDirectory(zip, unpack);
                string newExe = null;
                foreach (string f in Directory.GetFiles(unpack, "DuoCast.exe", SearchOption.AllDirectories))
                {
                    newExe = f; break;
                }
                if (newExe == null)
                {
                    DispatchFailUpdate("更新包内没有找到 DuoCast.exe", "DuoCast.exe was not found in the update package");
                    return;
                }
                if (new FileInfo(newExe).Length < 100000)
                {
                    DispatchFailUpdate("更新包校验失败：文件不完整", "Update verification failed: incomplete file");
                    return;
                }

                string ver = _latestRelease != null ? _latestRelease.Version : "";
                string testDest = Environment.GetEnvironmentVariable("DUOCAST_UPDATE_DEST");
                if (!string.IsNullOrEmpty(testDest))
                {
                    Directory.CreateDirectory(testDest);
                    string destExe = Path.Combine(testDest, "DuoCast.exe");
                    File.Copy(newExe, destExe, true);
                    try { Directory.Delete(stage, true); } catch { }
                    DispatchManualInstall(ver, destExe);
                    return;
                }

                string target = Process.GetCurrentProcess().MainModule.FileName;
                string targetDir = Path.GetDirectoryName(target);
                string stagedNew = Path.Combine(stage, "DuoCast.new.exe");
                File.Copy(newExe, stagedNew, true);

                bool writable = false;
                try
                {
                    string probe = Path.Combine(targetDir, ".duocast_write_test");
                    File.WriteAllText(probe, "ok");
                    File.Delete(probe);
                    writable = true;
                }
                catch { writable = false; }

                if (!writable)
                {
                    string downloads = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
                    try { Directory.CreateDirectory(downloads); } catch { }
                    string savedName = string.IsNullOrEmpty(_latestRelease.AssetName)
                        ? ("DuoCast-v" + ver + "-Windows.zip") : _latestRelease.AssetName;
                    string saved = Path.Combine(downloads, savedName);
                    File.Copy(zip, saved, true);
                    try { Directory.Delete(stage, true); } catch { }
                    DispatchManualInstall(ver, saved);
                    return;
                }

                int pid = Process.GetCurrentProcess().Id;
                string bat = Path.Combine(Path.GetTempPath(), "duocast_update_" + pid + ".bat");
                StringBuilder sb = new StringBuilder();
                sb.AppendLine("@echo off");
                sb.AppendLine("set \"OLD_PID=" + pid + "\"");
                sb.AppendLine("set \"TARGET=" + target + "\"");
                sb.AppendLine("set \"NEW=" + stagedNew + "\"");
                sb.AppendLine("set \"STAGE=" + stage + "\"");
                sb.AppendLine("set /a N=0");
                sb.AppendLine(":wait");
                sb.AppendLine("tasklist /FI \"PID eq %OLD_PID%\" 2>nul | find \"%OLD_PID%\" >nul");
                sb.AppendLine("if errorlevel 1 goto install");
                sb.AppendLine("set /a N+=1");
                sb.AppendLine("if %N% GEQ 120 goto install");
                sb.AppendLine("ping -n 1 -w 250 127.0.0.1 >nul");
                sb.AppendLine("goto wait");
                sb.AppendLine(":install");
                sb.AppendLine("ping -n 2 127.0.0.1 >nul");
                sb.AppendLine("copy /Y \"%NEW%\" \"%TARGET%\" >nul 2>nul");
                sb.AppendLine("if errorlevel 1 goto fallback");
                sb.AppendLine("start \"\" \"%TARGET%\"");
                sb.AppendLine("goto cleanup");
                sb.AppendLine(":fallback");
                sb.AppendLine("start \"\" \"%TARGET%\"");
                sb.AppendLine(":cleanup");
                sb.AppendLine("rmdir /S /Q \"%STAGE%\" >nul 2>nul");
                sb.AppendLine("(goto) 2>nul & del /F /Q \"%~f0\" >nul 2>nul");
                File.WriteAllText(bat, sb.ToString(), Encoding.Default);

                ProcessStartInfo psi = new ProcessStartInfo("cmd.exe", "/c \"\"" + bat + "\"\"");
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                psi.WindowStyle = ProcessWindowStyle.Hidden;
                psi.WorkingDirectory = Path.GetTempPath();
                Process.Start(psi);

                try
                {
                    _win.Dispatcher.BeginInvoke(new Action(delegate
                    {
                        _updatePhase = UpdatePhase.Installing;
                        RenderUpdateUi();
                        DispatcherTimer dt = new DispatcherTimer();
                        dt.Interval = TimeSpan.FromMilliseconds(650);
                        dt.Tick += delegate
                        {
                            dt.Stop();
                            try { _win.Close(); } catch { }
                        };
                        dt.Start();
                    }));
                }
                catch { }
            }
            catch (Exception ex)
            {
                try
                {
                    _win.Dispatcher.BeginInvoke(new Action(delegate
                    {
                        FailUpdate("解压或安装更新失败：", "Could not extract or install the update: ", ex);
                    }));
                }
                catch { }
            }
        }

        private void DispatchFailUpdate(string zh, string en)
        {
            try
            {
                _win.Dispatcher.BeginInvoke(new Action(delegate
                {
                    _updateRunning = false;
                    _updatePhase = UpdatePhase.Error;
                    _updateMsgZh = zh; _updateMsgEn = en;
                    RenderUpdateUi();
                }));
            }
            catch { }
        }

        private void DispatchManualInstall(string ver, string savedPath)
        {
            try
            {
                _win.Dispatcher.BeginInvoke(new Action(delegate
                {
                    _updateRunning = false;
                    _updatePhase = UpdatePhase.ManualInstall;
                    _savedUpdatePath = savedPath;
                    _updateDetailZh = savedPath; _updateDetailEn = savedPath;
                    RenderUpdateUi();
                }));
            }
            catch { }
        }

        private void ShowUpdateInFolder()
        {
            if (string.IsNullOrEmpty(_savedUpdatePath)) return;
            try { Process.Start("explorer.exe", "/select,\"" + _savedUpdatePath + "\""); }
            catch { }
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


