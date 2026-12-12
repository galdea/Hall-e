using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using HallE.Core;

namespace HallE.Windows.Services;

internal sealed record AccountSession(string Origin, AccountCredentials Credentials);
internal sealed class AccountSessionStore(string root)
{
    private string PathName => Path.Combine(root, ".credentials", "account-session.dpapi");
    private static readonly byte[] Entropy = Encoding.UTF8.GetBytes("Imba account session v1");
    public AccountSession? Load(string origin)
    {
        if (!File.Exists(PathName)) return null;
        var bytes = ProtectedData.Unprotect(File.ReadAllBytes(PathName), Entropy, DataProtectionScope.CurrentUser);
        try
        {
            var session = JsonSerializer.Deserialize<AccountSession>(bytes);
            return session?.Origin == origin && session.Credentials.ExpiresAt > DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() ? session : null;
        }
        finally { CryptographicOperations.ZeroMemory(bytes); }
    }
    public void Save(AccountSession session)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(PathName)!);
        var bytes = JsonSerializer.SerializeToUtf8Bytes(session);
        try
        {
            var temp = PathName + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try { File.WriteAllBytes(temp, ProtectedData.Protect(bytes, Entropy, DataProtectionScope.CurrentUser)); File.Move(temp, PathName, true); }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
        finally { CryptographicOperations.ZeroMemory(bytes); }
    }
    public void Clear() { if (File.Exists(PathName)) File.Delete(PathName); }
}
