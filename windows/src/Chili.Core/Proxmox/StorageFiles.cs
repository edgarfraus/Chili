using System.Globalization;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;

namespace Chili.Core.Proxmox;

/// <summary>Rules for ISO images and container templates on a Proxmox storage.</summary>
public static partial class StorageFiles
{
    public const string Iso = "iso";
    public const string Template = "vztmpl";

    /// <summary>Extensions Proxmox accepts for each content type.</summary>
    public static IReadOnlyList<string> Extensions(string content) => content == Iso
        ? [".iso", ".img"]
        : [".tar.gz", ".tar.xz", ".tar.zst"];

    /// <summary>Proxmox refuses characters outside A–Z a–z 0–9 - _ . in uploaded file names.</summary>
    public static string SanitizedName(string fileName)
    {
        var sb = new StringBuilder(fileName.Length);
        foreach (var c in fileName.Trim())
            sb.Append(c is >= 'A' and <= 'Z' or >= 'a' and <= 'z' or >= '0' and <= '9' or '-' or '_' or '.' ? c : '_');
        return sb.ToString();
    }

    /// <summary>Why a file name can't be used for <paramref name="content"/>, or null.</summary>
    public static string? NameProblem(string fileName, string content)
    {
        if (fileName.Trim().Length == 0) return L.T("Enter a file name.");
        if (SanitizedName(fileName) != fileName) return L.T("Use only letters, digits, '-', '_' and '.' in the file name.");
        if (!Extensions(content).Any(e => fileName.EndsWith(e, StringComparison.OrdinalIgnoreCase)))
            return L.F("The file name must end with %@.", string.Join(", ", Extensions(content)));
        return null;
    }

    /// <summary>Progress of a download task from its log: wget prints dot lines ending in "… 45% 11.2M 21s".
    /// The last percentage wins; null when there's none yet.</summary>
    public static double? ProgressFromLog(IEnumerable<string> lines)
    {
        double? last = null;
        foreach (var line in lines)
        {
            var matches = PercentRegex().Matches(line);
            if (matches.Count > 0 && double.TryParse(matches[^1].Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var p)
                && p is >= 0 and <= 100)
                last = p / 100;
        }
        return last;
    }

    [GeneratedRegex(@"(?<![\d.])(\d{1,3}(?:\.\d+)?)%")]
    private static partial Regex PercentRegex();

    /// <summary>Cloudflare's proxy refuses request bodies over 100 MB on the free plan.</summary>
    public const long CloudflareBodyLimit = 100L * 1000 * 1000;
}

/// <summary>The multipart body of an upload, written by hand: pveproxy wants an unquoted boundary in
/// Content-Type (.NET's MultipartFormDataContent quotes it), quoted field names, and the "content"
/// field before the file. The file is streamed in 1 MB chunks; <see cref="Sent"/> counts its bytes.</summary>
public sealed class UploadContent : HttpContent
{
    private readonly Stream file;
    private readonly long fileLength;
    private readonly byte[] prefix, suffix;
    private long sent;

    public UploadContent(Stream file, long fileLength, string fileName, string content, string? boundary = null)
    {
        this.file = file;
        this.fileLength = fileLength;
        var b = boundary ?? "----ChiliUpload" + Guid.NewGuid().ToString("N");
        prefix = Encoding.UTF8.GetBytes(
            $"--{b}\r\nContent-Disposition: form-data; name=\"content\"\r\n\r\n{content}\r\n" +
            $"--{b}\r\nContent-Disposition: form-data; name=\"filename\"; filename=\"{fileName}\"\r\n" +
            "Content-Type: application/octet-stream\r\n\r\n");
        suffix = Encoding.UTF8.GetBytes($"\r\n--{b}--\r\n");
        Headers.TryAddWithoutValidation("Content-Type", $"multipart/form-data; boundary={b}");
    }

    /// <summary>File bytes handed to the network so far (thread-safe).</summary>
    public long Sent => Interlocked.Read(ref sent);
    public long FileLength => fileLength;

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
        SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken ct)
    {
        await stream.WriteAsync(prefix, ct);
        var buffer = new byte[1 << 20];
        int n;
        while ((n = await file.ReadAsync(buffer, ct)) > 0)
        {
            await stream.WriteAsync(buffer.AsMemory(0, n), ct);
            Interlocked.Add(ref sent, n);
        }
        await stream.WriteAsync(suffix, ct);
    }

    protected override bool TryComputeLength(out long length)
    {
        length = prefix.Length + fileLength + suffix.Length;
        return true;
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) file.Dispose();
        base.Dispose(disposing);
    }
}
