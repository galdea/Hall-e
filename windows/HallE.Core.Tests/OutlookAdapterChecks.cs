using HallE.Core;

public static class OutlookAdapterChecks
{
    public static void Run(Action<bool, string> check)
    {
        var now = new DateTime(2026, 12, 14, 12, 0, 0, DateTimeKind.Utc);
        var google = new Folder();
        var outlook = new Folder();
        void Sync(bool stop = false) => OutlookCalendarAdapter.Sync(google, outlook, "trial", stop, now);
        foreach (var (source, target, name) in new[] { (google, outlook, "Google to Outlook"), (outlook, google, "Outlook to Google") })
        {
            var original = source.Items.Add("IPM.Appointment");
            original.Subject = "Confidential";
            original.Body = "Sensitive notes";
            original.StartUTC = now.AddDays(1);
            original.EndUTC = original.StartUTC.AddHours(1);
            original.Save();
            Sync();
            Sync();
            var block = target.Items.Single();
            check(block.BusyStatus == 2 && block.Sensitivity == 2 && block.Subject == "Ocupado" &&
                block.StartUTC == original.StartUTC && block.EndUTC == original.EndUTC &&
                !block.Body.Contains(original.Body) && !block.ReminderSet && source.Items.Count == 1,
                name + " mirrors only busy times without echo");
            original.StartUTC = original.StartUTC.AddHours(2);
            original.EndUTC = original.EndUTC.AddHours(2);
            Sync();
            check(target.Items.Single().StartUTC == original.StartUTC, name + " releases rescheduled time");
            original.MeetingStatus = 5;
            Sync();
            check(target.Items.Count == 0, name + " cancellation releases block");
            original.MeetingStatus = 0;
            Sync();
            var edited = target.Items.Single();
            edited.Location = "Manual edit";
            original.Delete();
            Sync();
            Sync(true);
            check(target.Items.Single() == edited, name + " preserves manual changes on cleanup");
            edited.Delete();
        }

        // Same-folder protection, zero-duration skip, other-device marker isolation, and duplicate owned cleanup.
        try
        {
            OutlookCalendarAdapter.Sync(google, google, "trial", false, now);
            check(false, "Reject syncing a folder with itself");
        }
        catch (ArgumentException)
        {
            check(true, "Reject syncing a folder with itself");
        }

        var zeroDuration = google.Items.Add("IPM.Appointment");
        zeroDuration.Subject = "Zero";
        zeroDuration.StartUTC = now.AddDays(2);
        zeroDuration.EndUTC = now.AddDays(2);
        zeroDuration.Save();
        Sync();
        check(outlook.Items.Count == 0, "Zero-duration appointment is ignored");
        zeroDuration.Delete();

        var foreignMarker = google.Items.Add("IPM.Appointment");
        foreignMarker.Subject = "Ocupado";
        foreignMarker.StartUTC = now.AddDays(2);
        foreignMarker.EndUTC = foreignMarker.StartUTC.AddMinutes(30);
        foreignMarker.Body = new BusySlot(foreignMarker.StartUTC, foreignMarker.EndUTC).Note("other-device");
        foreignMarker.Sensitivity = 2;
        foreignMarker.Save();
        Sync();
        Sync(true);
        check(google.Items.Single() == foreignMarker && outlook.Items.Count == 0,
            "Other-device Imba blocks are neither modified nor echoed");
        foreignMarker.Delete();

        var sourceMeeting = google.Items.Add("IPM.Appointment");
        sourceMeeting.Subject = "Team sync";
        sourceMeeting.StartUTC = now.AddDays(3);
        sourceMeeting.EndUTC = sourceMeeting.StartUTC.AddMinutes(45);
        sourceMeeting.Save();
        var dupSlot = new BusySlot(sourceMeeting.StartUTC, sourceMeeting.EndUTC);
        for (var i = 0; i < 2; i++)
        {
            var dup = outlook.Items.Add("IPM.Appointment");
            dup.Subject = "Ocupado";
            dup.StartUTC = dupSlot.StartUtc;
            dup.EndUTC = dupSlot.EndUtc;
            dup.BusyStatus = 2;
            dup.Sensitivity = 2;
            dup.Body = dupSlot.Note("trial");
            dup.Save();
        }
        Sync();
        check(outlook.Items.Count == 1 && sourceMeeting.Subject == "Team sync",
            "Duplicate owned mirror blocks are deduplicated without touching source");
        sourceMeeting.Delete();
        Sync(true);
        check(outlook.Items.Count == 0, "Cleanup removes deduplicated owned block");
    }

    public sealed class Folder { public Appointments Items { get; } = new(); }
    public sealed class Appointments : List<Appointment>
    {
        public bool IncludeRecurrences { get; set; }
        public void Sort(string field) { if (field != "[Start]") throw new InvalidDataException(); }
        public Appointment[] Restrict(string filter) => IncludeRecurrences && filter.Contains("[End]") ?
            ToArray() : throw new InvalidOperationException();
        public Appointment Add(string type) => type == "IPM.Appointment" ? new(this) : throw new InvalidOperationException();
    }

    public sealed class Appointment(Appointments parent)
    {
        public int Class => 26;
        public int MeetingStatus, ResponseStatus, Sensitivity, BusyStatus = 2;
        public bool AllDayEvent, IsRecurring, ReminderSet;
        public List<object> Recipients = new(), Attachments = new();
        public string Body = "", Location = "", Subject = "";
        public DateTime StartUTC, EndUTC;
        public void Save() => parent.Add(this);
        public void Delete() => parent.Remove(this);
    }
}
