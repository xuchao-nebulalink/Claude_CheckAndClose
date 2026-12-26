using System.Text;
using System.Text.Json;
using ClaudeControl.Core;

namespace ClaudeControl.Windows;

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        // Fixed-purpose elevated entry point. It never calls the process controller,
        // writes a caller-selected file, or accepts a caller-selected service.
        if (args.Length == 1 && args[0] == WindowsOperations.ServiceHelperArgument)
        {
            ApplicationConfiguration.Initialize();
            try
            {
                if (!WindowsOperations.IsAdministrator())
                {
                    MessageBox.Show("停止 Cowork 服务需要管理员权限，请从普通窗口点击一键关闭并接受 Windows 授权提示。", "Claude 一键工具");
                    return 2;
                }
                CoworkServiceResult service = new CoworkServiceController(new CoworkServiceSystem()).Close();
                if (service.ConfirmedStopped) return 0;
                MessageBox.Show(string.Join("\r\n", service.Warnings.Append("未确认 Cowork 服务停止；没有强杀进程或更改启动方式。")), "Cowork 服务未完成");
                return 2;
            }
            catch (Exception exception)
            {
                MessageBox.Show(exception.Message, "Cowork 服务停止失败");
                return 2;
            }
        }
        // A file-based read-only smoke interface works for WinExe without console attachment.
        if (args.Length == 2 && args[0] == "--status-json")
        {
            try
            {
                DesktopResult result = new WindowsOperations().Check();
                var service = result.Service.Snapshot;
                File.WriteAllText(args[1], JsonSerializer.Serialize(new
                {
                    scan_complete = result.Warnings.Count == 0,
                    initial_count = result.Processes.InitialCount,
                    remaining_count = result.Processes.Remaining.Count,
                    processes = result.Processes.Remaining.Select(p => new { pid = p.Id, type = p.Kind, executable = p.ImagePath }),
                    cowork_service = new { installed = result.Service.Installed, name = service?.Name,
                        state = service?.State.ToString(), executable = service?.Executable,
                        verified = service?.Verified, confirmed_stopped = result.Service.ConfirmedStopped },
                    warnings = result.Warnings,
                    confirmed_closed = result.ConfirmedClosed,
                    network_isolation = false
                }, new JsonSerializerOptions { WriteIndented = true }), new UTF8Encoding(false));
                return result.Warnings.Count == 0 ? 0 : 2;
            }
            catch (Exception exception)
            {
                File.WriteAllText(args[1], JsonSerializer.Serialize(new { scan_complete = false, error = exception.Message }), new UTF8Encoding(false));
                return 2;
            }
        }
        ApplicationConfiguration.Initialize();
        if (args.Length > 1 || (args.Length == 1 && args[0] is not "--close" and not "--check"))
        {
            MessageBox.Show("无法识别的参数。请直接打开本程序，或使用 --close / --check。", "Claude 一键工具");
            return 1;
        }
        Application.Run(new MainForm(args.FirstOrDefault()));
        return 0;
    }
}

internal sealed class MainForm : Form
{
    private readonly WindowsOperations operations = new();
    private readonly Label status = new() { Dock = DockStyle.Top, Height = 48, TextAlign = ContentAlignment.MiddleLeft };
    private readonly Label[] values = new string[] { "Claude Desktop", "Claude Code", "其他 Claude 进程", "关联子进程", "Cowork 服务" }
        .Select(name => new Label { AccessibleName = name, Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleRight }).ToArray();
    private readonly Button close = new() { Text = "一键关闭", AutoSize = true, Padding = new(10, 5, 10, 5), Enabled = false };
    private readonly Button check = new() { Text = "重新检查", AutoSize = true, Padding = new(10, 5, 10, 5), Enabled = false };
    private readonly Button toggle = new() { Text = "展开详情", AutoSize = true, Padding = new(6, 5, 6, 5), Enabled = false };
    private readonly TextBox details = new() { Multiline = true, ReadOnly = true, ScrollBars = ScrollBars.Vertical, Dock = DockStyle.Fill, BackColor = SystemColors.Window, Visible = false };
    private readonly ProgressBar progress = new() { Style = ProgressBarStyle.Marquee, Height = 6, Dock = DockStyle.Bottom, Visible = false };

    public MainForm(string? mode)
    {
        Text = $"Claude 一键工具  ·  v{typeof(Program).Assembly.GetName().Version?.ToString(3)}";
        Font = new("Microsoft YaHei UI", 10);
        AutoScaleDimensions = new(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new(560, 380);
        MinimumSize = new(500, 420);
        StartPosition = FormStartPosition.CenterScreen;
        Padding = new(20, 8, 20, 14);
        status.Font = new(Font.FontFamily, 13, FontStyle.Bold);
        var groups = new TableLayoutPanel { Dock = DockStyle.Top, Height = 178, ColumnCount = 2, RowCount = values.Length,
            BackColor = SystemColors.Window, Padding = new(10, 4, 10, 4) };
        groups.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
        groups.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50));
        for (int i = 0; i < values.Length; i++)
        {
            groups.RowStyles.Add(new RowStyle(SizeType.Percent, 100f / values.Length));
            groups.Controls.Add(new Label { Text = values[i].AccessibleName, Dock = DockStyle.Fill, TextAlign = ContentAlignment.MiddleLeft }, 0, i);
            groups.Controls.Add(values[i], 1, i);
        }
        var actions = new FlowLayoutPanel { Dock = DockStyle.Bottom, AutoSize = true, FlowDirection = FlowDirection.RightToLeft,
            WrapContents = false, Padding = new(0, 8, 0, 0) };
        // The action that appears or disappears must not displace a read-only button.
        actions.Controls.AddRange([check, toggle, close]);
        var notice = new Label { Text = "请先保存工作。关闭会中断关联任务，停止共享 Cowork 服务可能影响其他用户并需要管理员授权。检查不提供网络隔离。",
            Height = 68, Dock = DockStyle.Top, Padding = new(0, 10, 0, 0) };
        Controls.Add(details);
        Controls.Add(notice);
        Controls.Add(groups);
        Controls.Add(status);
        Controls.Add(actions);
        Controls.Add(progress);
        close.Click += async (_, _) => await Run(true);
        check.Click += async (_, _) => await Run(false);
        toggle.Click += (_, _) => ShowDetails(!details.Visible);
        // Opening only checks. Closing interrupts work, so it needs the button or an explicit option.
        Shown += async (_, _) => await Run(mode == "--close");
    }

    private void ShowDetails(bool expanded)
    {
        if (details.Visible == expanded) return;
        if (WindowState == FormWindowState.Normal)
        {
            int extra = LogicalToDeviceUnits(184);
            var area = Screen.FromControl(this).WorkingArea;
            Height = expanded ? Math.Min(area.Height, Height + extra) : Math.Max(MinimumSize.Height, Height - extra);
            if (Bottom > area.Bottom) Top = Math.Max(area.Top, area.Bottom - Height);
        }
        details.Visible = expanded;
        toggle.Text = expanded ? "收起详情" : "展开详情";
    }

    private async Task Run(bool closing)
    {
        close.Enabled = check.Enabled = toggle.Enabled = false;
        progress.Visible = true;
        status.ForeColor = SystemColors.ControlText;
        status.Text = closing ? "正在关闭并复查进程和服务…" : "正在检查本机进程和服务…";
        details.Clear();
        foreach (var value in values) value.Text = "—";
        try
        {
            DesktopResult result = closing ? await operations.CloseAsync() : await Task.Run(operations.Check);
            if (IsDisposed) return;
            var warnings = result.Warnings;
            var count = result.Processes.Remaining.Count;
            close.Visible = result.Processes.ProtectionComplete && !result.ConfirmedClosed;
            if (!SystemInformation.HighContrast)
                status.ForeColor = warnings.Count > 0 ? Color.DarkGoldenrod :
                    result.ConfirmedClosed ? Color.SeaGreen : closing ? Color.Firebrick : SystemColors.ControlText;
            status.Text = warnings.Count > 0 ? "未能完整确认，请查看详情" :
                count > 0 ? $"{(closing ? "仍有" : "发现")} {count} 个相关进程" :
                !result.Service.ConfirmedStopped ? "Cowork 服务尚未确认停止" :
                closing ? "复查未发现残留进程或运行中的服务" : "未发现相关进程或运行中的服务";
            var text = new StringBuilder();
            foreach (string warning in warnings) text.AppendLine(warning).AppendLine();
            int[] counts = new int[4];
            foreach (var process in result.Processes.Remaining)
            {
                int index = process.Kind.Contains("Claude Desktop") ? 0 :
                    process.Kind.Contains("Claude / Claude Code") ? 2 : process.Kind.Contains("Claude Code") ? 1 : 3;
                counts[index]++;
                text.AppendLine($"PID {process.Id} · {process.Kind}").AppendLine(process.ImagePath).AppendLine();
            }
            for (int i = 0; i < counts.Length; i++)
                values[i].Text = counts[i] > 0 ? $"{counts[i]} 个进程" : result.Processes.Warnings.Count > 0 ? "未确认" : "未发现";
            var service = result.Service.Snapshot;
            values[4].Text = service is null ? result.Service.Installed is false ? "未安装" : "未确认" :
                service.Verified ? ServiceState(service.State) : "身份未确认";
            text.AppendLine("Cowork 服务 · " + values[4].Text);
            if (service is not null) text.AppendLine(service.Name).AppendLine(service.Executable);
            text.AppendLine().Append("仅检查当前用户和登录会话内的进程及 Cowork 服务，不覆盖网页、虚拟机内部、WSL 或远程任务。程序仍可能自动重启。");
            details.Text = text.ToString();
            if (warnings.Count > 0 || (closing && !result.ConfirmedClosed)) ShowDetails(true);
        }
        catch (Exception exception)
        {
            if (IsDisposed) return;
            close.Visible = false;
            status.ForeColor = SystemInformation.HighContrast ? SystemColors.ControlText : Color.DarkGoldenrod;
            status.Text = "无法完成检查，请重试";
            details.Text = exception.Message;
            ShowDetails(true);
        }
        finally
        {
            if (!IsDisposed)
            {
                close.Text = closing ? "重试关闭" : "一键关闭";
                close.Enabled = check.Enabled = toggle.Enabled = true;
                progress.Visible = false;
            }
        }
    }

    private static string ServiceState(CoworkServiceState state) => state switch
    {
        CoworkServiceState.Stopped => "已停止", CoworkServiceState.Running => "运行中",
        CoworkServiceState.StopPending => "正在停止", CoworkServiceState.StartPending => "正在启动",
        CoworkServiceState.Paused => "已暂停", _ => "状态未确认（" + state + "）"
    };
}
