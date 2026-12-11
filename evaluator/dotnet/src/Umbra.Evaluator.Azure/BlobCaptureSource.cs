using Azure.Identity;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;

namespace Umbra.Evaluator.Azure;

/// <summary>
/// <c>blob://&lt;container&gt;/&lt;prefix&gt;</c> capture input (Python <c>loader._iter_blob</c>): every blob whose
/// name ends with .jsonl/.ndjson/.json, in ordinal name order. Auth: <c>AZURE_STORAGE_CONNECTION_STRING</c>, else
/// <c>UMBRA_STORAGE_ACCOUNT</c> with <see cref="DefaultAzureCredential"/>.
/// </summary>
public static class BlobCaptureSource
{
    public const string Prefix = "blob://";

    /// <summary>Make <c>blob://</c> sources available to <see cref="Loader.IterRaw"/>.</summary>
    public static void Register() => CaptureSources.Register(Prefix, ReadTexts);

    public static IEnumerable<string> ReadTexts(string source)
    {
        string rest = source.Substring(Prefix.Length);
        int slash = rest.IndexOf('/');
        string container = slash < 0 ? rest : rest.Substring(0, slash);
        string prefix = slash < 0 ? "" : rest.Substring(slash + 1);
        BlobServiceClient svc;
        string? conn = Environment.GetEnvironmentVariable("AZURE_STORAGE_CONNECTION_STRING");
        if (!string.IsNullOrEmpty(conn))
        {
            svc = new BlobServiceClient(conn);
        }
        else
        {
            string? account = Environment.GetEnvironmentVariable("UMBRA_STORAGE_ACCOUNT");
            if (string.IsNullOrEmpty(account))
            {
                throw new UmbraException("set UMBRA_STORAGE_ACCOUNT (or AZURE_STORAGE_CONNECTION_STRING) for blob:// input");
            }
            svc = new BlobServiceClient(new Uri($"https://{account}.blob.core.windows.net"), new DefaultAzureCredential());
        }
        BlobContainerClient cc = svc.GetBlobContainerClient(container);
        var names = new List<string>();
        foreach (BlobItem item in cc.GetBlobs(BlobTraits.None, BlobStates.None, string.IsNullOrEmpty(prefix) ? null : prefix))
        {
            names.Add(item.Name);
        }
        names.Sort(CodePointComparer.Instance);
        foreach (string name in names)
        {
            string lower = name.ToLowerInvariant();
            if (!Loader.CaptureExts.Any(ext => lower.EndsWith(ext, StringComparison.Ordinal)))
            {
                continue;
            }
            byte[] data = cc.GetBlobClient(name).DownloadContent().Value.Content.ToArray();
            yield return Py.DecodeUtf8(data);
        }
    }
}
