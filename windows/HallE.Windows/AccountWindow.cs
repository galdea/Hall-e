using System.Diagnostics;
using System.Reflection;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using HallE.Core;
using HallE.Windows.Services;

namespace HallE.Windows;

/// <summary>The account library is separate from local files; all uploads require a deliberate action.</summary>
internal sealed class AccountWindow : Window
{
    private readonly LibraryStore library;
    private readonly AccountSessionStore store;
    private readonly AccountClient client;
    private readonly string origin;
    private AccountCredentials? session;
    private SignInMethods? methods;
    private string? pollToken, challengeId;
    private readonly StackPanel panel = new() { Margin = new Thickness(20) };
    private readonly TextBlock status = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 8, 0, 8) };
    private readonly StackPanel calendarSyncSection = new() { Margin = new Thickness(0, 12, 0, 4), Visibility = Visibility.Collapsed };
    private readonly TextBlock calendarSyncStatus = new() { TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 0, 0, 4) };
    private readonly TextBox email = new() { ToolTip = "Email address" };
    private readonly TextBox code = new() { ToolTip = "8-digit sign-in code", MaxLength = 8 };
    private readonly ComboBox projects = new() { MinWidth = 220 };
    private readonly ComboBox meetings = new() { MinWidth = 300 };
    private readonly ComboBox upcomingMeetings = new() { MinWidth = 480, DisplayMemberPath = "Display" };
    private readonly ComboBox recordings = new() { MinWidth = 300 };
    private readonly ComboBox invitations = new() { MinWidth = 300 };
    private readonly ComboBox sharedProjects = new() { MinWidth = 300 };
    private readonly ComboBox sharedMeetings = new() { MinWidth = 300 };
    private readonly ComboBox local = new() { MinWidth = 300, DisplayMemberPath = "Title" };
    private readonly TextBox transcript = new() { IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, Height = 180, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    private readonly TextBox projectName = new() { ToolTip = "New project name" };
    private readonly Func<AccountMeeting, Task<bool>>? joinAndRecord;
    private bool calendarSyncAvailable;
    private bool calendarSyncBrowserPendingReturn;

    public AccountWindow(LibraryStore library, Func<AccountMeeting, Task<bool>>? joinAndRecord = null)
    {
        this.library = library;
        this.joinAndRecord = joinAndRecord;
        origin = typeof(AccountWindow).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().FirstOrDefault(a => a.Key == "AccountOrigin")?.Value ?? "";
        client = new AccountClient(origin);
        store = new AccountSessionStore(library.RootPath);
        session = store.Load(origin)?.Credentials;
        Title = "Imba account"; Width = 740; Height = 800; MinWidth = 540; MinHeight = 500;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        Content = new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        Closed += (_, _) => client.Dispose();
        Activated += async (_, _) =>
        {
            if (!calendarSyncBrowserPendingReturn || session == null) return;
            calendarSyncBrowserPendingReturn = false;
            await Run(() => RefreshCalendarSyncStatus(session.Token));
        };
        Render();
        Loaded += async (_, _) => await Run(async () => { if (session != null) await Refresh(); else { methods = await client.Methods(); Render(); } });
    }
    private void Label(string text) => panel.Children.Add(new TextBlock { Text = text, Margin = new Thickness(0, 12, 0, 4), FontWeight = FontWeights.SemiBold });
    private void MutedNote(string text)
    {
        var note = new TextBlock { Text = text, FontSize = 11, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(0, 4, 0, 0) };
        if (TryFindResource("MutedTextBrush") is Brush muted) note.Foreground = muted;
        panel.Children.Add(note);
    }
    private void Button(string title, Func<Task> action, bool secondary = false) => Button(panel, title, action, secondary);
    private void Button(Panel parent, string title, Func<Task> action, bool secondary = false)
    {
        var button = new Button { Content = title, Margin = new Thickness(0, 5, 0, 0), HorizontalAlignment = HorizontalAlignment.Left };
        if (secondary && TryFindResource("SecondaryButton") is Style secondaryStyle) button.Style = secondaryStyle;
        button.Click += async (_, _) => await Run(action);
        parent.Children.Add(button);
    }
    private async Task Run(Func<Task> action)
    {
        panel.IsEnabled = false;
        try { await action(); }
        catch (AccountHttpException ex) when (ex.Status == 401 && session != null)
        { store.Clear(); session = null; transcript.Clear(); projects.ItemsSource = null; meetings.ItemsSource = null; upcomingMeetings.ItemsSource = null; recordings.ItemsSource = null; invitations.ItemsSource = null; sharedProjects.ItemsSource = null; sharedMeetings.ItemsSource = null; methods = null; Render(); status.Text = "Your account session expired. Sign in again."; }
        catch (AccountHttpException ex) when (session == null && ex.Status is 403 or 409 or 410)
        { pollToken = challengeId = null; status.Text = ex.Message; }
        catch (Exception ex) when (ex is HttpRequestException or TaskCanceledException or TimeoutException)
        { status.Text = "Offline or account service unreachable. Local recordings stay safe on this PC."; }
        catch (Exception ex) { status.Text = ex.Message; }
        finally { panel.IsEnabled = true; }
    }
    private void Render()
    {
        panel.Children.Clear();
        panel.Children.Add(new TextBlock { Text = "Imba account", FontSize = 22, FontWeight = FontWeights.SemiBold });
        panel.Children.Add(status);
        if (session == null)
        {
            if (methods == null) { Label("Checking sign-in options…"); Button("Retry", async () => { methods = await client.Methods(); Render(); }, secondary: true); return; }
            if (methods.Google) { Label("Sign in with Google");
            Button("Open Google sign-in", async () => { var result = await client.StartBrowser(); pollToken = result.PollToken; challengeId = null; Process.Start(new ProcessStartInfo(result.Url) { UseShellExecute = true }); status.Text = "Finish signing in in your browser, then enter the 8-digit code shown there."; }); }
            if (methods.Email) { Label("Or request an email code"); panel.Children.Add(email);
            Button("Send email code", async () => {
                var address = email.Text.Trim();
                if (string.IsNullOrWhiteSpace(address)) { status.Text = "Enter your email address first."; return; }
                challengeId = (await client.Start(address)).ChallengeId; pollToken = null; status.Text = "Enter the 8-digit code sent to your email.";
            }); }
            Label("Eight-digit code"); panel.Children.Add(code);
            MutedNote("Enter the 8-digit code shown in your browser or email.");
            Button("Finish sign-in", async () => {
                if (!AccountClient.TryValidateSignInCode(code.Text, out var value)) { status.Text = "Enter the 8-digit numeric code."; return; }
                if (pollToken == null && challengeId == null) { status.Text = "Start sign-in with Google or email first."; return; }
                var credentials = pollToken != null ? await client.FinishBrowser(pollToken, value) : await client.Verify(challengeId!, value);
                if (string.IsNullOrWhiteSpace(credentials.Token) || string.IsNullOrWhiteSpace(credentials.UserId) || credentials.ExpiresAt <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()) throw new InvalidDataException("Invalid account session.");
                store.Save(new AccountSession(origin, credentials)); session = credentials; code.Clear(); pollToken = challengeId = null; Render(); await Refresh();
            });
            return;
        }
        Label("Signed in" + (session.Email == null ? "" : " as " + session.Email));
        Button("Refresh account library", Refresh, secondary: true);
        calendarSyncSection.Children.Clear();
        calendarSyncSection.Children.Add(new TextBlock { Text = IsSpanish ? "Protección del calendario" : "Calendar protection", FontWeight = FontWeights.SemiBold });
        calendarSyncSection.Children.Add(calendarSyncStatus);
        Button(calendarSyncSection, IsSpanish ? "Revisar configuración" : "Review settings", async () =>
        {
            var url = await client.CalendarSyncManageUrl(session.Token);
            calendarSyncBrowserPendingReturn = true;
            try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
            catch { calendarSyncBrowserPendingReturn = false; throw; }
        }, secondary: true);
        calendarSyncSection.Visibility = calendarSyncAvailable ? Visibility.Visible : Visibility.Collapsed;
        panel.Children.Add(calendarSyncSection);
        var outlookLink = new OutlookProtection(library.RootPath, origin + "|" + session.UserId);
        if (OutlookProtection.Available || outlookLink.Enabled)
            Button(outlookLink.Enabled ? (IsSpanish ? "Desactivar bloques de Outlook clásico" : "Stop classic Outlook blocks")
                : (IsSpanish ? "Compartir disponibilidad con Outlook clásico" : "Share availability in classic Outlook"),
                async () => {
                    await outlookLink.Configure(IsSpanish, origin, session.Token);
                    await RefreshCalendarSyncStatus(session.Token);
                    Render();
                    status.Text = outlookLink.Enabled
                        ? (IsSpanish ? "Protección de Outlook clásico activada." : "Classic Outlook availability sharing is on.")
                        : (IsSpanish ? "Se detuvieron los bloques de Outlook clásico." : "Classic Outlook blocks stopped.");
                });
        Button("Sign out", async () => { var token = session.Token; store.Clear(); session = null; transcript.Clear(); projects.ItemsSource = null; meetings.ItemsSource = null; upcomingMeetings.ItemsSource = null; recordings.ItemsSource = null; invitations.ItemsSource = null; sharedProjects.ItemsSource = null; sharedMeetings.ItemsSource = null; Render(); try { await client.Logout(token); status.Text = "Signed out."; } catch { status.Text = "Signed out on this device. The service could not revoke the session; try again when online."; } }, secondary: true);
        Label("Invitations"); panel.Children.Add(invitations);
        Button("Accept selected invitation…", async () => {
            if (invitations.SelectedItem is not Invitation invite) throw new InvalidOperationException("Choose an invitation.");
            var detail = $"Join ‘{invite.ProjectName}’ as {invite.Role}?\n\nInvited by: {invite.InviterName ?? invite.InviterEmail ?? "Unknown"}\n" + (invite.RequiresApproval ? "The project owner must approve your request. " : "") + (invite.SharesMeetings ? "This project shares meetings according to your access." : "Meeting sharing is currently off.");
            if (MessageBox.Show(this, detail, "Accept invitation", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            await client.AcceptInvitation(session.Token, invite.InvitationId); await Refresh(); status.Text = "Invitation accepted; approval may be required.";
        });
        Label("Shared projects"); panel.Children.Add(sharedProjects);
        Button("Show selected shared project meetings", async () => { if (sharedProjects.SelectedItem is not Membership p || p.Status != "active") throw new InvalidOperationException("Choose an active shared project."); sharedMeetings.ItemsSource = (await client.SharedMeetingsFor(session.Token, p)).Meetings; transcript.Clear(); });
        Label("Shared meetings"); panel.Children.Add(sharedMeetings);
        Button("Open shared meeting transcript", async () => { if (sharedProjects.SelectedItem is not Membership p || sharedMeetings.SelectedItem is not SharedMeeting m) throw new InvalidOperationException("Choose a shared project and meeting."); var detail = (await client.SharedMeetingFor(session.Token, p, m)).Meeting; transcript.Text = detail.TranscriptText ?? ""; });
        sharedProjects.SelectionChanged -= SharedProjectChanged; sharedProjects.SelectionChanged += SharedProjectChanged;
        Label("Projects"); panel.Children.Add(projects); panel.Children.Add(projectName);
        Button("Create account project", async () => { var name = projectName.Text.Trim(); if (name.Length == 0) throw new InvalidOperationException("Enter a project name."); await client.CreateProject(session.Token, name); projectName.Clear(); await Refresh(); });
        Label("Account meetings"); panel.Children.Add(meetings);
        Label("Upcoming meetings with a link");
        panel.Children.Add(upcomingMeetings);
        Button("Join & record", async () => {
            if (joinAndRecord is null) throw new InvalidOperationException("Recording from a meeting link is unavailable here.");
            if (upcomingMeetings.SelectedItem is not UpcomingMeetingOption selected) throw new InvalidOperationException("Choose an upcoming meeting with a link.");
            if (await joinAndRecord(selected.Meeting)) Close();
        });
        meetings.SelectionChanged -= MeetingChanged; meetings.SelectionChanged += MeetingChanged;
        Button("Assign selected project to selected meeting", async () => { if (meetings.SelectedItem is not AccountMeeting m || projects.SelectedItem is not AccountProject p) throw new InvalidOperationException("Choose an account meeting and project."); await client.AssociateProject(session.Token, m, p); await Refresh(); status.Text = "Project assigned."; });
        Label("Account transcripts"); panel.Children.Add(recordings);
        Button("Open selected transcript", async () => { if (meetings.SelectedItem is not AccountMeeting m || recordings.SelectedItem is not AccountRecording r) throw new InvalidOperationException("Select a meeting and transcript."); transcript.Text = r.Transcript ?? await client.Transcript(session.Token, m.Id, r.Id); });
        panel.Children.Add(transcript);
        Label("Local meeting to copy"); local.ItemsSource = library.ListMeetings(); panel.Children.Add(local);
        MutedNote("Nothing is sent to your account automatically. Local audio and notes always stay on this PC.");
        Button("Create account meeting (metadata only)…", async () => {
            if (local.SelectedItem is not MeetingRecord m) throw new InvalidOperationException("Choose a local meeting.");
            var targetProject = projects.SelectedItem as AccountProject;
            var projectLine = targetProject == null ? "" : $"\nProject: {targetProject.Name}";
            if (MessageBox.Show(this, $"Create an account meeting entry for ‘{m.Title}’?{projectLine}\n\nOnly the meeting title, date, and duration are sent. Your local audio, notes, and transcript remain only on this PC.", "Create account meeting", MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            await client.CreateMeeting(session.Token, m, targetProject); await Refresh(); meetings.SelectedItem = ((IEnumerable<AccountMeeting>)meetings.ItemsSource).FirstOrDefault(x => Guid.Parse(x.Id) == Guid.Parse(m.Id)); status.Text = "Account meeting created. The local recording remains on this device.";
        });
        Button("Copy local transcript to selected account meeting…", async () => {
            if (local.SelectedItem is not MeetingRecord m || meetings.SelectedItem is not AccountMeeting target) throw new InvalidOperationException("Choose a local meeting and an account meeting.");
            var text = library.GetTranscript(m.Id);
            if (string.IsNullOrWhiteSpace(text)) throw new InvalidOperationException("This local meeting has no transcript.");
            if (MessageBox.Show(this, $"Copy the transcript of ‘{m.Title}’ to ‘{target.Title}’ in your Imba account? People with access to that account meeting may be able to read it. Audio and notes are not copied.", "Copy transcript", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) != MessageBoxResult.Yes) return;
            var hash = SHA256.HashData(Encoding.UTF8.GetBytes(origin + "\n" + session.UserId + "\n" + target.Id + "\n" + m.Id));
            var importId = new Guid(hash.AsSpan(0, 16)).ToString();
            await client.Publish(session.Token, target.Id, importId, text); await Refresh(); status.Text = "Transcript copied to your account.";
        });
    }
    private void SharedProjectChanged(object sender, SelectionChangedEventArgs e) { sharedMeetings.ItemsSource = null; transcript.Clear(); }
    private void MeetingChanged(object sender, SelectionChangedEventArgs e)
    { transcript.Clear(); recordings.ItemsSource = (meetings.SelectedItem as AccountMeeting)?.Recordings ?? []; }
    private async Task Refresh()
    {
        if (session == null) return;
        var fresh = await client.Session(session.Token);
        if (fresh.UserId != session.UserId || fresh.ExpiresAt <= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()) throw new InvalidDataException("The account service returned an invalid session.");
        session = session with { ExpiresAt = fresh.ExpiresAt }; store.Save(new AccountSession(origin, session));
        var p = await client.Projects(session.Token); var m = await client.Meetings(session.Token);
        var invites = await client.PendingInvitations(session.Token); var shared = await client.SharedProjects(session.Token);
        invitations.ItemsSource = invites.Items; sharedProjects.ItemsSource = shared.Items;
        projects.ItemsSource = p.Projects.Where(x => !x.Deleted && !x.Archived).ToArray();
        var availableMeetings = m.Meetings.Where(x => !x.Deleted).ToArray();
        meetings.ItemsSource = availableMeetings;
        upcomingMeetings.ItemsSource = availableMeetings
            .Where(x => !string.IsNullOrWhiteSpace(x.MeetingUrl)
                && DateTimeOffset.TryParse(x.StartAt, out var start)
                && DateTimeOffset.TryParse(x.EndAt, out var end)
                && end > DateTimeOffset.UtcNow)
            .OrderBy(x => DateTimeOffset.Parse(x.StartAt))
            .Select(x => new UpcomingMeetingOption(x, DateTimeOffset.Parse(x.StartAt).ToLocalTime().ToString("ddd, MMM d · h:mm tt") + " · " + x.Title))
            .ToArray();
        await RefreshCalendarSyncStatus(session.Token);
        status.Text = "Account library refreshed.";
    }

    private async Task RefreshCalendarSyncStatus(string token)
    {
        try
        {
            var details = await client.CalendarSyncStatus(token);
            calendarSyncAvailable = true;
            calendarSyncStatus.Text = CalendarSyncSummary(details);
        }
        catch (AccountHttpException ex) when (ex.Status == 404)
        {
            calendarSyncAvailable = false;
        }
        calendarSyncSection.Visibility = calendarSyncAvailable ? Visibility.Visible : Visibility.Collapsed;
    }

    private static bool IsSpanish => System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "es";

    private static string CalendarSyncSummary(System.Text.Json.JsonElement details)
    {
        var mode = details.ValueKind == System.Text.Json.JsonValueKind.Object
            && details.TryGetProperty("mode", out var modeElement)
            && modeElement.ValueKind == System.Text.Json.JsonValueKind.String
                ? modeElement.GetString()?.ToLowerInvariant() : null;
        var pending = details.ValueKind == System.Text.Json.JsonValueKind.Object
            && details.TryGetProperty("pending", out var pendingElement)
            && pendingElement.ValueKind == System.Text.Json.JsonValueKind.True;
        var failed = details.ValueKind == System.Text.Json.JsonValueKind.Object
            && details.TryGetProperty("failed", out var failedElement)
            && failedElement.ValueKind == System.Text.Json.JsonValueKind.True;
        var attention = details.ValueKind == System.Text.Json.JsonValueKind.Object
            && details.TryGetProperty("attention", out var attentionElement)
            && attentionElement.TryGetInt32(out var count) && count > 0;
        if (IsSpanish)
        {
            if (failed || attention) return "La sincronización necesita atención.";
            if (pending) return "La sincronización del calendario está en curso.";
            return mode switch
            {
                "off" => "La protección del calendario está desactivada.",
                "notify" => "Recibirás un aviso si una invitación se cruza con otra reunión.",
                "decline" => "El rechazo automático de invitaciones en conflicto está activado.",
                "remove" => "La protección está desactivada y se quitarán los bloques de Imba.",
                _ => "Revisa la configuración de protección del calendario."
            };
        }
        if (failed || attention) return "Calendar sync needs attention.";
        if (pending) return "Calendar sync is in progress.";
        return mode switch
        {
            "off" => "Calendar protection is off.",
            "notify" => "You’ll be warned when an invitation overlaps another meeting.",
            "decline" => "Automatic decline of conflicting invitations is on.",
            "remove" => "Protection is off and Imba busy blocks will be removed.",
            _ => "Review your calendar protection settings."
        };
    }

    private sealed record UpcomingMeetingOption(AccountMeeting Meeting, string Display);
}
