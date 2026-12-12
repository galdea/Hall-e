using System.Net;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text.Json;

namespace HallE.Core;

public sealed record AccountCredentials(string UserId, string Token, double ExpiresAt, string? Email);
public sealed record AccountProject(string Id, string? Name, int Revision, bool Deleted, bool Archived)
{ public override string ToString() => Name ?? "Unnamed project"; }
public sealed record AccountRecording(string Id, string? Transcript, bool TranscriptAvailable, bool TranscriptStoredSeparately)
{ public override string ToString() => "Transcript " + Id; }
public sealed record AccountMeeting(string Id, string Title, string StartAt, string EndAt, int Revision, bool Deleted, AccountProject? Project, AccountRecording[]? Recordings, string? Kind)
{ public override string ToString() => Title + (Project?.Name is { } name ? " · " + name : ""); }
public sealed record AccountProjects(AccountProject[] Projects);
public sealed record AccountMeetings(AccountMeeting[] Meetings);
public sealed record AccountChallenge(string ChallengeId);
public sealed record Invitation(string InvitationId, string ProjectName, string? InviterEmail, string? InviterName, string Role, bool RequiresApproval, bool SharesMeetings)
{ public override string ToString() => $"{ProjectName} · {InviterName ?? InviterEmail ?? "Inviter"} · {Role}"; }
public sealed record Invitations(Invitation[] Items, string? NextCursor);
public sealed record InvitationPage(Invitation[] Invitations, string? NextCursor);
public sealed record Membership(string ProjectId, string ProjectName, string OwnerUserId, string Status, string Role, string? HistoricalScope)
{ public override string ToString() => $"{ProjectName} · {Role} · {Status}"; }
public sealed record Memberships(Membership[] Items);
public sealed record MembershipPage(Membership[] Memberships);
public sealed record SharedMeeting(string MeetingId, string Title, string StartAt, string? TranscriptText, string? SummaryMd)
{ public override string ToString() => Title; }
public sealed record SharedMeetings(SharedMeeting[] Meetings);
public sealed record SharedMeetingDetail(SharedMeeting Meeting);
public sealed record SignInMethods(bool Google, bool Email);
public sealed record AccountSessionInfo(string UserId, double ExpiresAt);
public sealed class AccountHttpException(int status) : Exception($"Account request failed ({status}). Try again.") { public int Status { get; } = status; }
public sealed record BrowserStart(string Url, string PollToken);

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
        http = new HttpClient(handler ?? new HttpClientHandler { AllowAutoRedirect = false });
    }
    public void Dispose() => http.Dispose();
    private async Task<HttpResponseMessage> Send(string method, string path, string? token = null, object? body = null)
    {
        using var req = new HttpRequestMessage(new HttpMethod(method), new Uri(endpoint, path));
        if (token != null) req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        if (body != null) req.Content = JsonContent.Create(body, options: Json);
        var response = await http.SendAsync(req);
        if (!response.IsSuccessStatusCode) { var status = response.StatusCode; response.Dispose(); throw new AccountHttpException((int)status); }
        return response;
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
    private static string SharedPath(Membership project) => $"context/projects/{Id(project.ProjectId)}/meetings/shared";
    public Task<SharedMeetings> SharedMeetingsFor(string token, Membership project) => Read<SharedMeetings>("GET", SharedPath(project) + "?ownerUserId=" + Uri.EscapeDataString(project.OwnerUserId), token);
    public Task<SharedMeetingDetail> SharedMeetingFor(string token, Membership project, SharedMeeting meeting) => Read<SharedMeetingDetail>("GET", SharedPath(project) + "/" + Id(meeting.MeetingId) + "?ownerUserId=" + Uri.EscapeDataString(project.OwnerUserId), token);
    public Task<SignInMethods> Methods() => Read<SignInMethods>("GET", "auth/methods");
    public Task<AccountSessionInfo> Session(string token) => Read<AccountSessionInfo>("GET", "auth/session", token);
    public async Task<BrowserStart> StartBrowser()
    {
        var result = await Read<BrowserStart>("POST", "auth/browser/start", body: new { provider = "google", link = false });
        if (!Uri.TryCreate(result.Url, UriKind.Absolute, out var url) || url.Scheme != "https" || url.Host != "accounts.google.com" || url.AbsolutePath != "/o/oauth2/v2/auth" || !string.IsNullOrEmpty(url.UserInfo) || url.Port != 443 || string.IsNullOrEmpty(result.PollToken))
            throw new InvalidDataException("The sign-in service returned an unexpected browser address.");
        return result;
    }
    public Task<AccountCredentials> FinishBrowser(string pollToken, string confirmationCode) => Read<AccountCredentials>("POST", "auth/browser/finish", body: new { pollToken, confirmationCode });
    public Task<AccountChallenge> Start(string email) => Read<AccountChallenge>("POST", "auth/email/start", body: new { email, link = false });
    public Task<AccountCredentials> Verify(string challengeId, string code) => Read<AccountCredentials>("POST", "auth/email/verify", body: new { challengeId, code });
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
    public async Task Publish(string token, string meetingId, string importId, string transcript)
    {
        if (string.IsNullOrWhiteSpace(transcript) || System.Text.Encoding.UTF8.GetByteCount(transcript) > 512 * 1024) throw new InvalidOperationException("Choose a non-empty transcript under 512 KiB.");
        using var response = await Send("PUT", $"meetings/{Id(meetingId)}/imports/{Id(importId)}", token, new { consent = true, transcript });
    }
    public async Task<string> Transcript(string token, string meetingId, string recordingId)
    { using var response = await Send("GET", $"meetings/{Id(meetingId)}/recordings/{Id(recordingId)}/transcript", token); return await response.Content.ReadAsStringAsync(); }
}
