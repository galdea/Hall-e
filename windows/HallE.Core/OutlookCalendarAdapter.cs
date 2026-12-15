using System.Globalization;

namespace HallE.Core;

/// Runs on the calling STA thread. Read both calendars completely before the first write.
public static class OutlookCalendarAdapter
{
    private sealed record View(object Folder, HashSet<BusySlot> Originals, List<(BusySlot Slot, object Item)> Copies);

    public static void Sync(object firstFolder, object secondFolder, string marker, bool stop, DateTime now)
    {
        if (string.IsNullOrWhiteSpace(marker)) throw new ArgumentException(nameof(marker));
        if (ReferenceEquals(firstFolder, secondFolder)) throw new ArgumentException("Choose two different calendars.");
        View Read(dynamic folder)
        {
            dynamic items = folder.Items;
            items.Sort("[Start]");
            items.IncludeRecurrences = true;
            string DateFilter(DateTime date) => date.ToString("g", CultureInfo.CurrentCulture).Replace("'", "''");
            dynamic filtered = items.Restrict($"[End] > '{DateFilter(now.Date)}' AND [Start] < '{DateFilter(now.Date.AddDays(22))}'");
            var view = new View(folder, new HashSet<BusySlot>(), new List<(BusySlot, object)>());
            int count = 0;
            foreach (dynamic item in filtered)
            {
                if (++count > 5000) throw new InvalidOperationException("Calendar too large.");
                if ((int)item.Class != 26 || (bool)item.AllDayEvent || (int)item.BusyStatus == 0 ||
                    ((int)item.MeetingStatus & 4) != 0 || (int)item.ResponseStatus is 4 or 5) continue;
                var slot = new BusySlot(item.StartUTC, item.EndUTC);
                if (slot.StartUtc >= slot.EndUtc) continue;
                string body = item.Body ?? "";
                if (body.StartsWith("Imba Context · ", StringComparison.Ordinal))
                {
                    if (Own(item, slot, body)) view.Copies.Add((slot, item));
                }
                else if (slot.EndUtc > now.ToUniversalTime() && slot.StartUtc < now.AddDays(21).ToUniversalTime()) view.Originals.Add(slot);
            }
            return view;
        }
        bool Own(dynamic item, BusySlot slot, string body) => body.TrimEnd('\r', '\n') == slot.Note(marker)
            && item.Subject == "Ocupado" && item.StartUTC == slot.StartUtc && item.EndUTC == slot.EndUtc
            && item.BusyStatus == 2 && item.Sensitivity == 2 && item.MeetingStatus == 0 && !item.IsRecurring
            && item.Recipients.Count == 0 && item.Attachments.Count == 0 && !item.ReminderSet
            && string.IsNullOrEmpty((string?)item.Location);
        var first = Read(firstFolder);
        var second = Read(secondFolder);
        foreach (var (target, source) in new[] { (first, second), (second, first) })
        {
            var seenCopies = new HashSet<BusySlot>();
            foreach (var (slot, obj) in target.Copies)
            {
                var duplicate = !seenCopies.Add(slot);
                if (stop || duplicate || (slot.EndUtc > now.ToUniversalTime() && !source.Originals.Contains(slot)))
                {
                    string currentBody = ((dynamic)obj).Body ?? "";
                    if (Own(obj, slot, currentBody)) ((dynamic)obj).Delete();
                }
            }
            if (stop) continue;
            foreach (var slot in BusySlot.Missing(source.Originals, target.Originals, target.Copies.Select(c => c.Slot)))
            {
                dynamic block = ((dynamic)target.Folder).Items.Add("IPM.Appointment");
                block.Subject = "Ocupado";
                block.StartUTC = slot.StartUtc;
                block.EndUTC = slot.EndUtc;
                block.BusyStatus = 2;
                block.Sensitivity = 2;
                block.MeetingStatus = 0;
                block.ReminderSet = false;
                block.Body = slot.Note(marker);
                block.Save();
            }
        }
    }
}
