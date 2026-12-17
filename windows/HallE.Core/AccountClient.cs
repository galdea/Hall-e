using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace HallE.Core;

public sealed record AccountCredentials(string UserId, string Token, double ExpiresAt, string? Email);
public sealed record AccountProject(string Id, string? Name, int Revision, bool Deleted, bool Archived)
{ public override string ToString() => Name ?? AccountLabels.T("Unnamed project", "Proyecto sin nombre"); }
public sealed record AccountRecording(string Id, string? Transcript, bool TranscriptAvailable, bool TranscriptStoredSeparately)
{ public override string ToString() => AccountLabels.T("Transcript", "Transcripción") + " · " + Id; }
public sealed record AccountMeeting(string Id, string Title, string StartAt, string EndAt, int Revision, bool Deleted, AccountProject? Project, AccountRecording[]? Recordings, string? Kind, string? MeetingUrl = null)
{ public override string ToString() => Title + (Project?.Name is { } name ? " · " + name : ""); }
public sealed record AccountProjects(AccountProject[] Projects);
public sealed record AccountMeetings(AccountMeeting[] Meetings);
public sealed record AccountChallenge(string ChallengeId);
public sealed record Invitation(string InvitationId, string ProjectName, string? InviterEmail, string? InviterName, string Role, bool RequiresApproval, bool SharesMeetings)
{ public override string ToString() => $"{ProjectName} · {InviterName ?? InviterEmail ?? AccountLabels.T("Inviter", "Quien invita")} · {AccountLabels.Role(Role)}"; }
public sealed record Invitations(Invitation[] Items, string? NextCursor);
public sealed record InvitationPage(Invitation[] Invitations, string? NextCursor);
public sealed record Membership(string ProjectId, string ProjectName, string OwnerUserId, string Status, string Role, string? HistoricalScope)
{ public override string ToString() => $"{ProjectName} · {AccountLabels.Role(Role)} · {AccountLabels.Status(Status)}"; }
public sealed record Memberships(Membership[] Items);
public sealed record MembershipPage(Membership[] Memberships);
public sealed record SharedMeeting(string MeetingId, string Title, string StartAt, string? TranscriptText, string? SummaryMd)
{ public override string ToString() => Title; }
public sealed record SharedMeetings(SharedMeeting[] Meetings);
public sealed record SharedMeetingDetail(SharedMeeting Meeting);
public sealed record SignInMethods(bool Google, bool Email);
public sealed record AccountFeatures(bool AccountDeletion = false, bool LazyTranscripts = false, bool SharedProjects = false, bool IdempotentInvitations = false);
public sealed record SharedContextState(bool Enabled, Invitation[] Invitations, Membership[] Memberships);

public sealed record ProjectContextProject(string Id, string Name, string? Org = null, string? Role = null, string? HistoricalScope = null);
public sealed record ProjectContextCounts(int Blocked = 0, int OpenTasks = 0, int CompletedTasks = 0, int ActiveDecisions = 0, int UnverifiedClaims = 0, int Ideas = 0, int PendingReview = 0, int Meetings = 0, int Emails = 0);
public sealed record ProjectContextCapabilities(bool Read = true, bool Write = false, bool Export = true);
public sealed record ProjectContextSource(string? Type = null, string? Id = null, string? SegmentId = null, string? OccurredAt = null, string? Quote = null);
public sealed record ProjectContextTask(
    string Id,
    string Title,
    string? Status = null,
    string? Priority = null,
    [property: JsonPropertyName("ownerPersonId")] string? OwnerPersonId = null,
    string? OwnerName = null,
    string? DueDate = null,
    string? InitiativeTag = null,
    string[]? DependsOn = null,
    string[]? Blocks = null,
    string? GithubIssueUrl = null,
    string? UpdatedAt = null,
    ProjectContextSource? Source = null);
public sealed record ProjectContextIdea(
    string Id,
    string Title,
    string? Notes = null,
    string? Status = null,
    string? InitiativeTag = null,
    string? UpdatedAt = null,
    ProjectContextSource? Source = null);
public sealed record ProjectContextMeeting(
    string Id,
    string Title,
    string? Date = null,
    string? Source = null,
    string[]? Initiatives = null);
public sealed record ProjectContextEmail(
    string Id,
    string? Subject = null,
    string? Summary = null,
    string? Date = null,
    bool? Untrusted = null);
public sealed record ProjectContextEntity(
    string Id,
    string Title,
    string? Kind = null,
    string? ArtifactKind = null,
    string? ClaimStatus = null,
    string? BodyMd = null,
    string? SupersedesId = null,
    string? SupersedesItemId = null,
    string? AddressesId = null,
    string? AddressesItemId = null,
    string[]? VerifiedByIds = null,
    string? RepoFullName = null,
    string? SourceRef = null,
    string? ExcerptQuote = null,
    bool? Untrusted = null,
    bool? UntrustedEvidence = null,
    ProjectContextSource? Source = null);
public sealed record ProjectContextEntities(
    ProjectContextTask[]? Tasks = null,
    ProjectContextEntity[]? Decisions = null,
    ProjectContextIdea[]? Ideas = null,
    ProjectContextEntity[]? Evidence = null,
    ProjectContextEntity[]? Interviews = null,
    ProjectContextMeeting[]? Meetings = null,
    ProjectContextEmail[]? Emails = null);
public sealed record ProjectContextBundle(
    string? Schema = null,
    ProjectContextProject? Project = null,
    string? ProjectId = null,
    string? ProjectName = null,
    string? OwnerUserId = null,
    string? Role = null,
    string? HistoricalScope = null,
    int PublicationsCount = 0,
    bool ImplementationVerified = false,
    ProjectContextCounts? Counts = null,
    ProjectContextCapabilities? Capabilities = null,
    ProjectContextEntities? Entities = null,
    [property: JsonPropertyName("technical_evidence")] ProjectContextEntity[]? TechnicalEvidence = null,
    [property: JsonPropertyName("technical_decisions")] ProjectContextEntity[]? TechnicalDecisions = null,
    [property: JsonPropertyName("stakeholder_interviews")] ProjectContextEntity[]? StakeholderInterviews = null,
    string? ContextMarkdown = null,
    string? TasksMarkdown = null,
    string? DecisionsMarkdown = null,
    string? ProjectMarkdown = null,
    Dictionary<string, int>? Truncated = null)
{
    public string ResolvedProjectId => ProjectId ?? Project?.Id ?? "";
    public string ResolvedProjectName => ProjectName ?? Project?.Name ?? "";
    public string ResolvedRole => Role ?? Project?.Role ?? "guest";
    public string ResolvedHistoricalScope => HistoricalScope ?? Project?.HistoricalScope ?? "from_join";
    public bool CanExport => Capabilities?.Export ?? !string.Equals(ResolvedRole, "guest", StringComparison.OrdinalIgnoreCase);
    public ProjectContextTask[] TaskItems => Entities?.Tasks ?? [];
    public ProjectContextEntity[] EvidenceItems => Entities?.Evidence ?? TechnicalEvidence ?? [];
    public ProjectContextEntity[] DecisionItems => Entities?.Decisions ?? TechnicalDecisions ?? [];
    public ProjectContextIdea[] IdeaItems => Entities?.Ideas ?? [];
    public ProjectContextEntity[] InterviewItems => Entities?.Interviews ?? StakeholderInterviews ?? [];
    public ProjectContextMeeting[] MeetingItems => Entities?.Meetings ?? [];
    public ProjectContextEmail[] EmailItems => Entities?.Emails ?? [];
}

/// <summary>
/// Display text for account items. Each screen speaks one language: Spanish when
/// Windows is in Spanish, English otherwise. Unknown server values stay as sent.
/// </summary>
public static class AccountLabels
{
    public static bool IsSpanish => System.Globalization.CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "es";

    public static string T(string english, string spanish) => IsSpanish ? spanish : english;

    public static string Role(string? role) => role?.Trim().ToLowerInvariant() switch
    {
        "owner" => T("Owner", "Propietario"),
        "admin" => T("Admin", "Administrador"),
        "member" => T("Member", "Miembro"),
        "guest" => T("Guest", "Invitado"),
        _ => role ?? ""
    };

    public static string Status(string? status) => status?.Trim().ToLowerInvariant() switch
    {
        "active" => T("Active", "Activo"),
        "pending_approval" => T("Pending approval", "Pendiente de aprobación"),
        _ => status ?? ""
    };
}
public sealed record AccountSessionInfo(string UserId, double ExpiresAt, AccountFeatures? Features = null);
public sealed class AccountHttpException : Exception
{
    public int Status { get; }
    public string? ErrorCode { get; }

    public AccountHttpException(int status) : this(status, null) { }

    public AccountHttpException(int status, string? errorCode)
        : base(Describe(status, errorCode))
    {
        Status = status;
        ErrorCode = errorCode;
    }

    private static string Describe(int status, string? errorCode) => (status, errorCode) switch
    {
        (202, _) => "Finish signing in in your browser, then enter the 8-digit code.",
        (401, "invalid_confirmation" or "invalid_proof") => "The 8-digit code was incorrect or expired. Check the code and try again.",
        (403, "tester_required") => "This account is not enabled for the pilot.",
        (403, "shared_projects_disabled") => "Shared projects are not enabled on this account service.",
        (403, _) => "Sign-in was denied.",
        (409 or 410, _) => "This sign-in attempt expired or had too many failed attempts. Start sign-in again.",
        (429, _) => "Too many requests. Wait a few minutes and try again.",
        _ => $"Account request failed ({status}). Try again."
    };
}
public sealed record BrowserStart(string Url, string PollToken);
public sealed record CalendarSyncManageResponse(string Url);

/// <summary>Account calls never follow redirects or send credentials to a different origin.</summary>
public sealed class AccountClient : IDisposable
{
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);
    private readonly HttpClient http;
    private readonly Uri endpoint;
    public AccountClient(string? origin, HttpMessageHandler? handler = null)
    {
        if (!Uri.TryCreate(origin, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps ||
            !string.IsNullOrEmpty(uri.UserInfo) || !string.IsNullOrEmpty(uri.Query) || !string.IsNullOrEmpty(uri.Fragment) ||
            uri.AbsolutePath.TrimEnd('/') is not ("" or "/account/v1"))
            throw new InvalidOperationException("Account service is not configured for this build.");
        endpoint = new Uri(uri.GetLeftPart(UriPartial.Authority) + "/account/v1/");
        http = new HttpClient(handler ?? new HttpClientHandler { AllowAutoRedirect = false })
        {
            Timeout = TimeSpan.FromSeconds(25)
        };
    }
    public void Dispose() => http.Dispose();
    public static bool TryValidateSignInCode(string? code, out string normalized)
    {
        normalized = (code ?? string.Empty).Trim();
        return normalized.Length == 8 && normalized.All(c => c is >= '0' and <= '9');
    }
    public static string ValidateSignInCode(string? code) =>
        TryValidateSignInCode(code, out var normalized)
            ? normalized
            : throw new InvalidOperationException("Enter the 8-digit numeric code.");
    private async Task<HttpResponseMessage> Send(string method, string path, string? token = null, object? body = null)
    {
        using var req = new HttpRequestMessage(new HttpMethod(method), new Uri(endpoint, path));
        if (token != null) req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        if (body != null) req.Content = JsonContent.Create(body, options: Json);
        var response = await http.SendAsync(req);
        if (!response.IsSuccessStatusCode || response.StatusCode == HttpStatusCode.Accepted)
        {
            var status = (int)response.StatusCode;
            var errorCode = await TryReadErrorCodeAsync(response);
            response.Dispose();
            throw new AccountHttpException(status, errorCode);
        }
        return response;
    }
    private static async Task<string?> TryReadErrorCodeAsync(HttpResponseMessage response)
    {
        try
        {
            var text = await response.Content.ReadAsStringAsync();
            if (string.IsNullOrWhiteSpace(text) || text.Length > 4096) return null;
            using var doc = JsonDocument.Parse(text);
            if (doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("error", out var err)
                && err.ValueKind == JsonValueKind.String)
                return err.GetString();
        }
        catch { }
        return null;
    }
    private async Task<T> Read<T>(string method, string path, string? token = null, object? body = null)
    {
        using var response = await Send(method, path, token, body);
        return await response.Content.ReadFromJsonAsync<T>(Json) ?? throw new InvalidDataException("The account service returned an invalid response.");
    }
    private static string Id(string id) => Guid.TryParse(id, out var parsed) ? parsed.ToString() : throw new InvalidDataException("Invalid account identifier.");
    public async Task<Invitations> PendingInvitations(string token)
    {
        var all = new List<Invitation>(); string? cursor = null;
        do { var page = await Read<InvitationPage>("GET", "context/invitations/pending" + (cursor == null ? "" : "?cursor=" + Uri.EscapeDataString(cursor)), token); all.AddRange(page.Invitations); cursor = page.NextCursor; if (all.Count > 1000) throw new InvalidDataException("Too many invitations to display."); } while (cursor != null);
        return new Invitations(all.ToArray(), null);
    }
    public async Task AcceptInvitation(string token, string invitationId) { using var response = await Send("POST", "context/invitations/accept", token, new { invitationId = Id(invitationId) }); }
    public async Task<Memberships> SharedProjects(string token) => new((await Read<MembershipPage>("GET", "context/memberships/mine", token)).Memberships);
    public async Task<SharedContextState> SharedContext(string token, bool sharedProjectsEnabled)
    {
        if (!sharedProjectsEnabled) return new SharedContextState(false, [], []);
        try
        {
            var invites = await PendingInvitations(token);
            var shared = await SharedProjects(token);
            return new SharedContextState(true, invites.Items, shared.Items);
        }
        catch (AccountHttpException ex) when (ex.Status == 403 && ex.ErrorCode == "shared_projects_disabled")
        {
            return new SharedContextState(false, [], []);
        }
    }
    public Task<ProjectContextBundle> ProjectBundle(string token, string projectId, string? ownerUserId = null)
    {
        var query = string.IsNullOrWhiteSpace(ownerUserId) ? "" : "?ownerUserId=" + Uri.EscapeDataString(ownerUserId.Trim());
        return Read<ProjectContextBundle>("GET", $"context/projects/{Id(projectId)}/bundle{query}", token);
    }
    private static string SharedPath(Membership project) => $"context/projects/{Id(project.ProjectId)}/meetings/shared";
    public Task<SharedMeetings> SharedMeetingsFor(string token, Membership project) => Read<SharedMeetings>("GET", SharedPath(project) + "?ownerUserId=" + Uri.EscapeDataString(project.OwnerUserId), token);
    public Task<SharedMeetingDetail> SharedMeetingFor(string token, Membership project, SharedMeeting meeting) => Read<SharedMeetingDetail>("GET", SharedPath(project) + "/" + Id(meeting.MeetingId) + "?ownerUserId=" + Uri.EscapeDataString(project.OwnerUserId), token);
    public Task<SignInMethods> Methods() => Read<SignInMethods>("GET", "auth/methods");
    public Task<AccountSessionInfo> Session(string token) => Read<AccountSessionInfo>("GET", "auth/session", token);
    public Task<JsonElement> CalendarSyncStatus(string token) => Read<JsonElement>("GET", "calendar-sync", token);
    public async Task<string> CalendarSyncManageUrl(string token)
    {
        var result = await Read<CalendarSyncManageResponse>("POST", "calendar-sync/manage", token, new { });
        if (!Uri.TryCreate(result.Url, UriKind.Absolute, out var url)
            || url.Scheme != Uri.UriSchemeHttps
            || !string.IsNullOrEmpty(url.UserInfo)
            || !string.IsNullOrEmpty(url.Query)
            || url.AbsolutePath != "/calendar-sync/manage"
            || url.Fragment.Length != 65
            || url.Fragment[0] != '#'
            || !url.Fragment.Skip(1).All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f')
            || !string.Equals(url.GetLeftPart(UriPartial.Authority), endpoint.GetLeftPart(UriPartial.Authority), StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException("The account service returned an unexpected calendar settings address.");
        return url.AbsoluteUri;
    }
    public async Task<BrowserStart> StartBrowser()
    {
        var result = await Read<BrowserStart>("POST", "auth/browser/start", body: new { provider = "google", link = false });
        if (!Uri.TryCreate(result.Url, UriKind.Absolute, out var url) || url.Scheme != "https" || url.Host != "accounts.google.com" || url.AbsolutePath != "/o/oauth2/v2/auth" || !string.IsNullOrEmpty(url.UserInfo) || url.Port != 443 || string.IsNullOrEmpty(result.PollToken))
            throw new InvalidDataException("The sign-in service returned an unexpected browser address.");
        return result;
    }
    public Task<AccountCredentials> FinishBrowser(string pollToken, string confirmationCode)
    {
        if (string.IsNullOrWhiteSpace(pollToken)) throw new InvalidOperationException("Start sign-in first.");
        return Read<AccountCredentials>("POST", "auth/browser/finish", body: new { pollToken, confirmationCode = ValidateSignInCode(confirmationCode) });
    }
    public Task<AccountChallenge> Start(string email)
    {
        var trimmed = (email ?? string.Empty).Trim();
        if (string.IsNullOrWhiteSpace(trimmed)) throw new InvalidOperationException("Enter your email address first.");
        return Read<AccountChallenge>("POST", "auth/email/start", body: new { email = trimmed, link = false });
    }
    public Task<AccountCredentials> Verify(string challengeId, string code)
    {
        if (string.IsNullOrWhiteSpace(challengeId)) throw new InvalidOperationException("Start sign-in first.");
        return Read<AccountCredentials>("POST", "auth/email/verify", body: new { challengeId, code = ValidateSignInCode(code) });
    }
    public async Task Logout(string token) { using var response = await Send("POST", "auth/logout", token, new { }); }
    public Task<AccountProjects> Projects(string token) => Read<AccountProjects>("GET", "projects", token);
    public Task<AccountMeetings> Meetings(string token) => Read<AccountMeetings>("GET", "meetings?transcripts=lazy", token);
    public async Task CreateProject(string token, string name) { using var response = await Send("PUT", "projects/" + Guid.NewGuid(), token, new { name, baseRevision = 0 }); }
    public async Task CreateMeeting(string token, MeetingRecord meeting, AccountProject? project)
    {
        var end = meeting.CreatedUtc.AddSeconds(Math.Max(1, meeting.DurationSeconds));
        using var response = await Send("PUT", "meetings/" + Id(meeting.Id), token, new { title = meeting.Title, startAt = meeting.CreatedUtc.ToString("O"), endAt = end.ToString("O"), kind = "capture", project = project == null ? null : new { id = Id(project.Id), name = project.Name }, baseRevision = 0, mutationId = StableMutation(meeting, project) });
    }
    private static string StableMutation(MeetingRecord meeting, AccountProject? project)
    {
        var input = JsonSerializer.Serialize(new { meeting.Id, meeting.Title, meeting.CreatedUtc, meeting.DurationSeconds, project });
        return new Guid(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(input)).AsSpan(0, 16)).ToString();
    }
    public async Task AssociateProject(string token, AccountMeeting meeting, AccountProject? project)
    {
        using var response = await Send("PUT", "meetings/" + Id(meeting.Id), token, new { title = meeting.Title, startAt = meeting.StartAt, endAt = meeting.EndAt, kind = meeting.Kind ?? "meeting", project = project == null ? null : new { id = Id(project.Id), name = project.Name }, baseRevision = meeting.Revision, mutationId = Guid.NewGuid().ToString() });
    }
    public async Task Publish(string token, string meetingId, string importId, string transcript, bool confirmed = true)
    {
        if (!confirmed) throw new InvalidOperationException("Confirm before copying this transcript to your account.");
        if (string.IsNullOrWhiteSpace(transcript) || System.Text.Encoding.UTF8.GetByteCount(transcript) > 512 * 1024) throw new InvalidOperationException("Choose a non-empty transcript under 512 KiB.");
        using var response = await Send("PUT", $"meetings/{Id(meetingId)}/imports/{Id(importId)}", token, new { consent = true, transcript });
    }
    public async Task<string> Transcript(string token, string meetingId, string recordingId)
    { using var response = await Send("GET", $"meetings/{Id(meetingId)}/recordings/{Id(recordingId)}/transcript", token); return await response.Content.ReadAsStringAsync(); }
}
