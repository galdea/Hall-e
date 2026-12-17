using HallE.Core;

var root = Path.Combine(Path.GetTempPath(), "hall-e-core-tests-" + Guid.NewGuid().ToString("N"));
var passed = 0;
try
{
    var store = new LibraryStore(root);
    OutlookAdapterChecks.Run(Check);
    AudioCapturePolicyChecks.Run(Check, store);
    AccountLabelChecks.Run(Check);
    MsixManifestChecks.Run(Check);
    var busy = new BusySlot(DateTime.UnixEpoch, DateTime.UnixEpoch.AddMinutes(30));
    Check(BusySlot.Missing([busy, busy], [], []).SetEquals([busy]), "Deduplicate simultaneous sources");
    Check(!BusySlot.Missing([busy], [busy], []).Any() && !BusySlot.Missing([busy], [], [busy]).Any(), "No echo or duplicate");
    Check(busy.Note("device") != (busy with { EndUtc = busy.EndUtc.AddMinutes(1) }).Note("device"), "Edited block loses ownership");

    Check(store.ListMeetings().Count == 0 && store.ListProjects().Count == 0, "Fresh profile contains no personal/sample data");
    var settings = store.LoadSettings();
    Check(settings.Provider == TranscriptionProvider.Local && !settings.DeepgramConsent && !settings.SpeechmaticsConsent,
        "Fresh profile defaults to local speech with no cloud consent");
    var project = store.CreateProject("Research");
    Check(store.CreateProject("research").Id == project.Id, "Project names are deduplicated");
    var meeting = store.CreateMeeting("Team meeting", project.Id, "es-CL", CaptureMode.Microphone);
    store.SaveNotes(meeting.Id, "¿Qué decidimos?\nOne decision.\n日本語");
    store.SaveTranscript(meeting.Id, "Speaker 1: Local files survive.");
    store.SaveMeeting(meeting with { DurationSeconds = 3661, TranscriptProvider = "Local Windows speech" });
    var reopened = new LibraryStore(root);
    Check(reopened.GetNotes(meeting.Id).Contains("日本語") && reopened.GetTranscript(meeting.Id).Contains("Speaker 1"), "Unicode notes and transcripts survive restart");
    Check(reopened.GetMeeting(meeting.Id).DurationSeconds == 3661, "Metadata survives restart");
    store.SaveMeeting(store.GetMeeting(meeting.Id) with { SpeechmaticsSubmissionUncertain = true });
    reopened.SaveMeeting(reopened.GetMeeting(meeting.Id) with { Status = "transcription-cancelled" });
    Check(new LibraryStore(root).GetMeeting(meeting.Id).SpeechmaticsSubmissionUncertain,
        "Uncertain paid submission survives cancellation status updates and restart");
    Check(reopened.ListMeetings("decidimos").Count == 1 && reopened.ListMeetings("survive").Count == 1 && reopened.ListMeetings("absent").Count == 0,
        "Search covers notes and transcripts");
    var markdown = reopened.ExportMarkdown(meeting.Id);
    Check(markdown.Contains("## Notes") && markdown.Contains("## Transcript") && markdown.Contains("01:01:01") && markdown.Contains("Research"),
        "Markdown export includes notes, transcript, project and duration");
    File.WriteAllBytes(reopened.GetAudioPath(meeting.Id), new byte[44]);
    reopened.DeleteAudio(meeting.Id);
    Check(!File.Exists(reopened.GetAudioPath(meeting.Id)) && reopened.GetNotes(meeting.Id).Length > 0 && reopened.GetTranscript(meeting.Id).Length > 0,
        "Deleting audio preserves notes and transcript");
    Throws<ArgumentException>(() => reopened.GetAudioPath("../../secrets"), "Reject path traversal");
    Throws<ArgumentException>(() => reopened.SaveNotes("bad/id", "x"), "Reject invalid note identifiers");
    Throws<ArgumentException>(() => reopened.CreateMeeting("test", Guid.NewGuid().ToString("N"), "en-US", CaptureMode.Microphone), "Reject nonexistent project");
    Throws<ArgumentOutOfRangeException>(() => reopened.SaveMeeting(meeting with { DurationSeconds = double.NaN }), "Reject invalid duration");
    reopened.SaveMeeting(meeting with { Status = "recording" });
    Throws<InvalidOperationException>(() => reopened.DeleteAudio(meeting.Id), "Protect active recording from deletion");
    reopened.SaveMeeting(meeting with { Status = "ready" });
    reopened.SaveNotes(meeting.Id, "First draft");
    reopened.SaveNotes(meeting.Id, "Second draft");
    Check(File.ReadAllText(Path.Combine(reopened.GetMeetingDirectory(meeting.Id), "notes.md.bak")) == "First draft", "Notes preserve previous draft backup");
    Check(OfflineLanguagePreference.Resolve("", "es-CL", true) == "es-CL"
        && OfflineLanguagePreference.Resolve("invalid/culture", "es-CL", true) == "es-CL",
        "Cloud settings retain the saved offline language for blank or invalid edits");
    Check(OfflineLanguagePreference.Resolve(" fr-FR ", "es-CL", true) == "fr-FR",
        "Cloud settings accept a valid new offline language");
    Check(OfflineLanguagePreference.Resolve("", "invalid/culture", true) == "en-US",
        "Cloud settings recover an invalid saved offline language");
    try { OfflineLanguagePreference.Resolve("", "es-CL", false); throw new Exception("Expected invalid offline language"); }
    catch (InvalidOperationException) { Check(true, "Local settings require a valid offline language"); }

    store.SaveSettings(new AppSettings { Language = "es-ES" });
    store.SaveSettings(new AppSettings { Language = "en-US" });
    File.WriteAllText(Path.Combine(root, "settings.json"), "{truncated");
    Check(store.LoadSettings().Language == "es-ES", "Recover corrupt settings from backup without enabling cloud");
    store.SaveSettings(new AppSettings { Language = "fr-FR" });
    Check(store.LoadSettings().Language == "fr-FR" && File.ReadAllText(Path.Combine(root, "settings.json.bak")).Contains("es-ES"),
        "Saving recovered settings preserves the last valid backup");
    Parallel.For(0, 12, i => store.SaveNotes(meeting.Id, "Concurrent note " + i));
    Check(store.GetNotes(meeting.Id).StartsWith("Concurrent note "), "Concurrent note saves remain complete");
    Parallel.Invoke(
        () => store.UpdateMeeting(meeting.Id, current => current with { Title = "Edited during transcription" }),
        () => store.UpdateMeeting(meeting.Id, current => current with { Status = "ready", DurationSeconds = 42 }),
        () => store.UpdateMeeting(meeting.Id, current => current with { RemoteJobId = "saved-job", RemoteJobRegion = "eu1" }));
    var merged = store.GetMeeting(meeting.Id);
    Check(merged.Title == "Edited during transcription" && merged.DurationSeconds == 42
        && merged.RemoteJobId == "saved-job" && merged.RemoteJobRegion == "eu1",
        "Atomic status updates preserve concurrent title edits and remote job checkpoints");
    Check(!Directory.EnumerateFiles(root, "*.tmp", SearchOption.AllDirectories).Any(), "Atomic writes leave no temporary files");
    Throws<InvalidOperationException>(() => new AccountClient("http://example.test"), "Account origin fails closed without HTTPS");
    Throws<InvalidOperationException>(() => new AccountClient(""), "Account origin fails closed when absent");
    var mock = new AccountMock();
    using (var account = new AccountClient("https://account.example.test", mock))
    {
        Check(AccountClient.TryValidateSignInCode(" 00123456 ", out var trimmedCode) && trimmedCode == "00123456",
            "8-digit sign-in code trims whitespace and preserves leading zeros");
        foreach (var badCode in new[] { "", "1234567", "123456789", "1234abcd", "1234-5678" })
        {
            var beforeCount = mock.Requests.Count;
            Throws<InvalidOperationException>(() => account.FinishBrowser("poll", badCode).GetAwaiter().GetResult(),
                "Browser finish rejects non-8-digit code before network");
            Throws<InvalidOperationException>(() => account.Verify("challenge", badCode).GetAwaiter().GetResult(),
                "Email verify rejects non-8-digit code before network");
            Check(mock.Requests.Count == beforeCount, "Invalid 8-digit code makes no network request");
        }
        Throws<InvalidOperationException>(() => account.Start("   ").GetAwaiter().GetResult(),
            "Email start rejects blank address before network");

        mock.NextStatus = System.Net.HttpStatusCode.Accepted;
        mock.NextBody = "{\"status\":\"pending\"}";
        try
        {
            await account.FinishBrowser("poll", "12345678");
            throw new Exception("Expected 202 pending exception");
        }
        catch (AccountHttpException ex) when (ex.Status == 202 && ex.Message.Contains("browser", StringComparison.OrdinalIgnoreCase))
        {
            Check(true, "202 pending browser confirmation raises clear pending error");
        }

        mock.NextStatus = System.Net.HttpStatusCode.Unauthorized;
        mock.NextBody = "{\"error\":\"invalid_confirmation\"}";
        try
        {
            await account.FinishBrowser("poll", "87654321");
            throw new Exception("Expected 401 invalid_confirmation exception");
        }
        catch (AccountHttpException ex) when (ex.Status == 401 && ex.ErrorCode == "invalid_confirmation" && ex.Message.Contains("8-digit"))
        {
            Check(true, "401 invalid_confirmation reports clear 8-digit code error");
        }

        var emailChallenge = await account.Start("pilot@example.test");
        Check(emailChallenge.ChallengeId == "challenge-1", "Email sign-in starts with normalized address");
        var emailCreds = await account.Verify(emailChallenge.ChallengeId, " 00123456 ");
        Check(emailCreds.UserId == "user", "Email verify accepts trimmed 8-digit code");

        var browser = await account.StartBrowser();
        Check(browser.PollToken == "poll", "Google sign-in starts at the account service");
        var credentials = await account.FinishBrowser(browser.PollToken, "12345678");
        Check(credentials.UserId == "user", "Google confirmation returns a session");
        Check((await account.PendingInvitations(credentials.Token)).Items.Length == 1, "Invitation inbox loads");
        await account.AcceptInvitation(credentials.Token, "00000000-0000-0000-0000-000000000001");
        var shared = (await account.SharedProjects(credentials.Token)).Items.Single();
        var sharedMeeting = (await account.SharedMeetingsFor(credentials.Token, shared)).Meetings.Single();
        Check((await account.SharedMeetingFor(credentials.Token, shared, sharedMeeting)).Meeting.TranscriptText == "Shared transcript", "Shared project transcript is accessible by scoped membership");

        var requestsBeforeGated = mock.Requests.Count;
        var gatedOff = await account.SharedContext(credentials.Token, sharedProjectsEnabled: false);
        Check(!gatedOff.Enabled && gatedOff.Invitations.Length == 0 && gatedOff.Memberships.Length == 0 && mock.Requests.Count == requestsBeforeGated,
            "SharedContext skips invitations/memberships requests when sharedProjects feature is false");

        mock.NextStatus = System.Net.HttpStatusCode.Forbidden;
        mock.NextBody = "{\"error\":\"shared_projects_disabled\"}";
        var disabledFallback = await account.SharedContext(credentials.Token, sharedProjectsEnabled: true);
        Check(!disabledFallback.Enabled && disabledFallback.Invitations.Length == 0 && disabledFallback.Memberships.Length == 0,
            "SharedContext handles 403 shared_projects_disabled gracefully without throwing");

        var guestBundle = await account.ProjectBundle(credentials.Token, "00000000-0000-0000-0000-000000000002", "owner");
        Check(guestBundle.Schema == "imba.project_context.v2"
            && guestBundle.ResolvedProjectId == "00000000-0000-0000-0000-000000000002"
            && guestBundle.ResolvedRole == "guest"
            && !guestBundle.CanExport
            && guestBundle.ContextMarkdown == null
            && guestBundle.TaskItems.Length == 1
            && guestBundle.TaskItems[0].OwnerPersonId == "per_gab"
            && guestBundle.DecisionItems.Length == 1
            && guestBundle.IdeaItems.Length == 1
            && guestBundle.EvidenceItems.Length == 1
            && guestBundle.InterviewItems.Length == 1
            && guestBundle.MeetingItems.Length == 2
            && guestBundle.MeetingItems[0].Source == "owned"
            && guestBundle.EmailItems.Length == 1,
            "ProjectBundle decodes full imba.project_context.v2 guest payload with ownerPersonId, ideas, meetings, emails, and null markdown");
        var code = new string('b',64);
        var link = "https://account.example.test/calendar-sync/manage#" + code;
        mock.Link = link;
        Check(await account.CalendarSyncManageUrl(credentials.Token) == link, "Open calendar settings on the configured account service");
        foreach (var unsafeLink in new[]{link.Replace("account.", "other."), link.Replace("https:", "http:"), link.Replace("manage#", "manage?key="), link[..^1]}) {
            mock.Link = unsafeLink;
            Throws<InvalidDataException>(() => account.CalendarSyncManageUrl(credentials.Token).GetAwaiter().GetResult(), "Reject untrusted calendar settings link");
        }
        await account.CreateProject(credentials.Token, "Project");
        await account.CreateMeeting(credentials.Token, meeting, null);
        var publishRequestsBefore = mock.Requests.Count;
        Throws<InvalidOperationException>(() => account.Publish(credentials.Token, meeting.Id, Guid.NewGuid().ToString(), "Test transcript", confirmed: false).GetAwaiter().GetResult(),
            "Publish rejects unconfirmed transcript copy before network");
        Check(mock.Requests.Count == publishRequestsBefore, "Unconfirmed publish makes no network request");
        await account.Publish(credentials.Token, meeting.Id, Guid.NewGuid().ToString(), "Test transcript");
        Check(mock.Requests.Any(x => x.Contains("\"consent\":true") && x.Contains("Test transcript")), "Transcript copy sends explicit consent");
        Check(mock.Requests.All(x => !x.Contains("audio.wav") && !x.Contains("secret note")), "Account calls do not send audio or notes");
    }
    Console.WriteLine($"PASS: {passed} Windows core checks.");
    return 0;
}
catch (Exception e)
{
    Console.Error.WriteLine(e);
    return 1;
}
finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }

void Check(bool condition, string description)
{
    if (!condition) throw new Exception("FAIL: " + description);
    Console.WriteLine("PASS: " + description);
    passed++;
}
void Throws<T>(Action action, string description) where T : Exception
{
    try { action(); }
    catch (T) { Check(true, description); return; }
    throw new Exception("FAIL (expected " + typeof(T).Name + "): " + description);
}

sealed class AccountMock : HttpMessageHandler
{
    public string Link { get; set; } = "";
    public System.Net.HttpStatusCode? NextStatus { get; set; }
    public string? NextBody { get; set; }
    public List<string> Requests { get; } = [];
    protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        var body = request.Content == null ? "" : await request.Content.ReadAsStringAsync(cancellationToken);
        Requests.Add(request.RequestUri + " " + body);
        if (NextStatus is { } status)
        {
            var overrideBody = NextBody ?? "{}";
            NextStatus = null;
            NextBody = null;
            return new HttpResponseMessage(status) { Content = new StringContent(overrideBody, System.Text.Encoding.UTF8, "application/json") };
        }
        var path = request.RequestUri!.AbsolutePath;
        var json = path.EndsWith("/calendar-sync/manage") ? System.Text.Json.JsonSerializer.Serialize(new { url = Link }) :
            path.EndsWith("/invitations/pending") ? "{\"invitations\":[{\"invitationId\":\"00000000-0000-0000-0000-000000000001\",\"projectName\":\"Project\",\"role\":\"member\"}]}" :
            path.EndsWith("/memberships/mine") ? "{\"memberships\":[{\"projectId\":\"00000000-0000-0000-0000-000000000002\",\"projectName\":\"Project\",\"ownerUserId\":\"owner\",\"status\":\"active\",\"role\":\"member\"}]}" :
            path.EndsWith("/meetings/shared") ? "{\"meetings\":[{\"meetingId\":\"00000000-0000-0000-0000-000000000003\",\"title\":\"Meeting\",\"startAt\":\"2026-01-01T00:00:00Z\"}]}" :
            path.EndsWith("/shared/00000000-0000-0000-0000-000000000003") ? "{\"meeting\":{\"meetingId\":\"00000000-0000-0000-0000-000000000003\",\"title\":\"Meeting\",\"startAt\":\"2026-01-01T00:00:00Z\",\"transcriptText\":\"Shared transcript\"}}" :
            path.EndsWith("/bundle") ? "{\"schema\":\"imba.project_context.v2\",\"project\":{\"id\":\"00000000-0000-0000-0000-000000000002\",\"name\":\"Project\",\"role\":\"guest\",\"historicalScope\":\"from_join\"},\"capabilities\":{\"read\":true,\"write\":false,\"export\":false},\"implementationVerified\":true,\"counts\":{\"blocked\":0,\"openTasks\":1,\"completedTasks\":0,\"activeDecisions\":1,\"unverifiedClaims\":0,\"ideas\":1,\"pendingReview\":0,\"meetings\":2,\"emails\":1},\"entities\":{\"tasks\":[{\"id\":\"tsk_1\",\"title\":\"Check Windows\",\"status\":\"open\",\"ownerPersonId\":\"per_gab\",\"ownerName\":\"Gabriel\"}],\"decisions\":[{\"id\":\"dec_1\",\"kind\":\"technical_decision\",\"claimStatus\":\"accepted\",\"title\":\"Use v2\"}],\"ideas\":[{\"id\":\"ida_1\",\"title\":\"Weekly lint\",\"status\":\"exploring\"}],\"evidence\":[{\"id\":\"ev_1\",\"claimStatus\":\"implemented_verified\",\"title\":\"Verified\",\"untrusted\":true}],\"interviews\":[{\"id\":\"int_1\",\"claimStatus\":\"observed_need\",\"title\":\"Quote\",\"untrusted\":true}],\"meetings\":[{\"id\":\"mtg_1\",\"title\":\"Prod Sync\",\"date\":\"2026-12-17\",\"source\":\"owned\",\"initiatives\":[\"mcp-v2\"]},{\"id\":\"mtg_2\",\"title\":\"Shared Sync\",\"date\":\"2026-12-16\",\"source\":\"publication\",\"initiatives\":[]}],\"emails\":[{\"id\":\"eml_1\",\"subject\":\"Re: Auth\",\"summary\":\"Checked\",\"date\":\"2026-12-16\",\"untrusted\":true}]},\"contextMarkdown\":null,\"tasksMarkdown\":null,\"decisionsMarkdown\":null}" :
            path.EndsWith("/auth/email/start") ? "{\"challengeId\":\"challenge-1\"}" :
            path.EndsWith("/auth/email/verify") ? "{\"userId\":\"user\",\"token\":\"token\",\"expiresAt\":9999999999999}" :
            request.RequestUri!.AbsolutePath.EndsWith("/start") ? "{\"url\":\"https://accounts.google.com/o/oauth2/v2/auth?state=test\",\"pollToken\":\"poll\"}" :
            request.RequestUri.AbsolutePath.EndsWith("/finish") ? "{\"userId\":\"user\",\"token\":\"token\",\"expiresAt\":9999999999999}" : "{}";
        return new HttpResponseMessage(System.Net.HttpStatusCode.OK) { Content = new StringContent(json, System.Text.Encoding.UTF8, "application/json") };
    }
}
