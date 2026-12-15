using HallE.Core;
using System.Text.Json;
using System.Windows;
using System.Windows.Threading;

namespace HallE.Windows.Services;

// Classic Outlook only. The user must already have TWO writable, synced folders.
// No Graph registration, password collection, meeting invitations or responses.
internal sealed class OutlookProtection(string root, string owner)
{
    private sealed record Folder(string Id, string Store);
    private sealed record Link(Folder First, Folder Second, string Marker);
    private readonly string path = Path.Combine(root, ".credentials", "busy-" +
        Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(owner))) + ".json");
    private static bool running;
    public bool Enabled => File.Exists(path);
    public static bool Available => Type.GetTypeFromProgID("Outlook.Application") != null;
    private static dynamic Session()
    {
        dynamic app = Activator.CreateInstance(Type.GetTypeFromProgID("Outlook.Application", true)!)!;
        return app.Session;
    }

    private static async Task<bool> CloudOff(string origin, string token)
    {
        using var client = new AccountClient(origin);
        try
        {
            var state = await client.CalendarSyncStatus(token);
            return state.GetProperty("mode").GetString() == "off" &&
                (!state.TryGetProperty("pending", out var pending) || pending.ValueKind == JsonValueKind.False);
        }
        catch (AccountHttpException ex) when (ex.Status == 404) { return true; }
    }

    public static void Start(string root, string origin)
    {
        var store = new AccountSessionStore(root);
        var timer = new DispatcherTimer { Interval = TimeSpan.FromMinutes(1) };
        async void Tick(object? sender, EventArgs args)
        {
            if (running) return;
            running = true;
            try
            {
                var user = store.Load(origin)?.Credentials;
                if (user == null) return;
                var link = new OutlookProtection(root, origin + "|" + user.UserId);
                if (link.Enabled && await CloudOff(origin, user.Token) && store.Load(origin)?.Credentials == user)
                    link.Sync(false);
            }
            catch (Exception ex) { System.Diagnostics.Trace.WriteLine("Outlook sync paused: " + ex.GetType().Name); }
            finally { running = false; }
        }
        timer.Tick += Tick;
        timer.Start();
        Tick(null, EventArgs.Empty);
    }

    public async Task Configure(bool es, string origin, string token)
    {
        if (running) return;
        running = true;
        try
        {
            if (Enabled)
            {
                if (MessageBox.Show(es ? "¿Detener y quitar los bloques de Imba sin editar?" :
                    "Stop and remove unchanged Imba blocks?", "Imba Context", MessageBoxButton.OKCancel) != MessageBoxResult.OK) return;
                Sync(true);
                File.Delete(path);
                return;
            }
            if (!await CloudOff(origin, token)) throw new InvalidOperationException(es ?
                "Desactiva primero la sincronización del servidor." : "Turn off server sync first.");
            dynamic session = Session();
            Folder? Choose(string text)
            {
                if (MessageBox.Show(text, "Imba Context", MessageBoxButton.OKCancel) != MessageBoxResult.OK) return null;
                dynamic folder = session.PickFolder();
                if (folder == null) return null;
                if ((int)folder.DefaultItemType != 1) throw new InvalidOperationException(es ? "Elige un calendario." : "Choose a calendar.");
                // PR_ACCESS must include creation of normal folder contents.
                int rights = folder.PropertyAccessor.GetProperty("http://schemas.microsoft.com/mapi/proptag/0x0FF40003");
                if ((rights & 16) == 0) throw new InvalidOperationException(es ? "Se necesita acceso de escritura." : "Write access required.");
                return new Folder(folder.EntryID, folder.StoreID);
            }
            var a = Choose(es ? "Elige tu calendario de Outlook. Usa solo calendarios propios y editables." :
                "Choose your Outlook calendar. Only choose writable calendars you own.");
            if (a == null) return;
            var b = Choose(es ? "Elige Google Calendar ya sincronizado en ambos sentidos con Outlook clásico. Si solo figura como suscripción, cancela." :
                "Choose your Google calendar already synced both ways in classic Outlook. Cancel if it is only a subscription.");
            if (b == null || a == b) return;
            if (MessageBox.Show(es ? "¿Crear bloques privados «Ocupado» en ambos calendarios durante los próximos 21 días? Deja Imba abierto y usa un solo dispositivo para sincronizar." :
                "Create private Busy blocks on both calendars for the next 21 days? Keep Imba open and use only one device to sync.", "Imba Context", MessageBoxButton.OKCancel) != MessageBoxResult.OK) return;
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            File.WriteAllText(path, JsonSerializer.Serialize(new Link(a, b, Guid.NewGuid().ToString("N"))));
            Sync(false);
        }
        finally { running = false; }
    }

    private void Sync(bool stop)
    {
        var link = JsonSerializer.Deserialize<Link>(File.ReadAllText(path))!;
        dynamic session = Session();
        object first = session.GetFolderFromID(link.First.Id, link.First.Store);
        object second = session.GetFolderFromID(link.Second.Id, link.Second.Store);
        OutlookCalendarAdapter.Sync(first, second, link.Marker, stop, DateTime.Now);
    }
}
