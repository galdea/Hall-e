namespace HallE.Core;

public readonly record struct BusySlot(DateTime StartUtc, DateTime EndUtc)
{
    public static HashSet<BusySlot> Missing(IEnumerable<BusySlot> other, IEnumerable<BusySlot> local,
        IEnumerable<BusySlot> mirrors)
        => other.Where(s => s.StartUtc < s.EndUtc).Except(local).Except(mirrors).ToHashSet();

    public string Note(string marker) => $"Imba Context · {marker}:{StartUtc.Ticks}:{EndUtc.Ticks}";
}
