using System.Xml.Linq;

static class MsixManifestChecks
{
    public static void Run(Action<bool, string> check)
    {
        var msixDir = FindMsixDirectory();
        var manifestPath = Path.Combine(msixDir, "AppxManifest.xml");
        check(File.Exists(manifestPath), "MSIX AppxManifest.xml exists");

        var doc = XDocument.Load(manifestPath);
        XNamespace appx = "http://schemas.microsoft.com/appx/manifest/foundation/windows10";
        XNamespace uap = "http://schemas.microsoft.com/appx/manifest/uap/windows10";
        XNamespace rescap = "http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities";

        var identity = doc.Root?.Element(appx + "Identity");
        check(identity != null, "MSIX Identity element is present");
        check(identity?.Attribute("ProcessorArchitecture")?.Value == "x64", "MSIX targets x64 processor architecture");
        check(identity?.Attribute("Version")?.Value == "__MSIX_VERSION__", "MSIX manifest uses parameterized version placeholder");
        check(identity?.Attribute("Publisher")?.Value == "__MSIX_PUBLISHER__", "MSIX manifest uses parameterized publisher placeholder");

        var props = doc.Root?.Element(appx + "Properties");
        check(props?.Element(appx + "DisplayName")?.Value == "Imba Context", "MSIX display name matches canonical Imba Context brand");
        var storeLogoRel = props?.Element(appx + "Logo")?.Value?.Replace('\\', Path.DirectorySeparatorChar);
        check(!string.IsNullOrWhiteSpace(storeLogoRel), "MSIX StoreLogo is declared");

        var targetFamily = doc.Root?.Element(appx + "Dependencies")?.Element(appx + "TargetDeviceFamily");
        check(targetFamily?.Attribute("Name")?.Value == "Windows.Desktop", "MSIX targets Windows.Desktop");
        check(targetFamily?.Attribute("MinVersion")?.Value == "10.0.19041.0", "MSIX sets Windows 10 2004 minimum SDK version");

        var application = doc.Root?.Element(appx + "Applications")?.Element(appx + "Application");
        check(application?.Attribute("Executable")?.Value == "Imba-Context.exe", "MSIX executable matches Imba-Context.exe");
        var visual = application?.Element(uap + "VisualElements");
        check(visual?.Attribute("DisplayName")?.Value == "Imba Context", "MSIX visual element display name is Imba Context");

        var capabilities = doc.Root?.Element(appx + "Capabilities");
        check(capabilities?.Elements(rescap + "Capability").Any(e => e.Attribute("Name")?.Value == "runFullTrust") == true,
            "MSIX declares restricted runFullTrust capability for desktop bridge");
        check(capabilities?.Elements(appx + "DeviceCapability").Any(e => e.Attribute("Name")?.Value == "microphone") == true,
            "MSIX declares microphone device capability");

        var expectedAssets = new Dictionary<string, (int Width, int Height)>
        {
            [storeLogoRel ?? ""] = (50, 50),
            [visual?.Attribute("Square44x44Logo")?.Value.Replace('\\', Path.DirectorySeparatorChar) ?? ""] = (44, 44),
            [visual?.Attribute("Square150x150Logo")?.Value.Replace('\\', Path.DirectorySeparatorChar) ?? ""] = (150, 150),
            [visual?.Element(uap + "DefaultTile")?.Attribute("Wide310x150Logo")?.Value.Replace('\\', Path.DirectorySeparatorChar) ?? ""] = (310, 150),
        };
        foreach (var (relPath, expected) in expectedAssets)
        {
            var fullPath = Path.Combine(msixDir, relPath);
            var (w, h) = ReadPngDimensions(fullPath);
            check(w == expected.Width && h == expected.Height, $"MSIX asset {relPath} measures {expected.Width}x{expected.Height}");
        }
    }

    static string FindMsixDirectory()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir != null)
        {
            var candidate = Path.Combine(dir.FullName, "msix");
            if (Directory.Exists(candidate)) return candidate;
            var parentWindows = Path.Combine(dir.FullName, "windows", "msix");
            if (Directory.Exists(parentWindows)) return parentWindows;
            dir = dir.Parent;
        }
        throw new DirectoryNotFoundException("Could not locate windows/msix directory from test base directory.");
    }

    static (int Width, int Height) ReadPngDimensions(string path)
    {
        if (!File.Exists(path)) return (-1, -1);
        using var fs = File.OpenRead(path);
        Span<byte> header = stackalloc byte[24];
        if (fs.Read(header) < 24) return (-1, -1);
        ReadOnlySpan<byte> sig = [0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A];
        if (!header[..8].SequenceEqual(sig)) return (-1, -1);
        int width = (header[16] << 24) | (header[17] << 16) | (header[18] << 8) | header[19];
        int height = (header[20] << 24) | (header[21] << 16) | (header[22] << 8) | header[23];
        return (width, height);
    }
}
