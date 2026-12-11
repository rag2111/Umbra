using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using Xunit;

namespace Umbra.Emulator.Tests;

public class ConvertTests
{
    private static string Dump(IEnumerable<PyDict> cases) =>
        string.Concat(cases.Select(c => PyJson.Dumps(c, ensureAscii: false) + "\n"));

    [Fact]
    public void CsvMatchesPython()
    {
        foreach (var s in PythonSamples.Csv)
        {
            Assert.Equal(s.Converted, Dump(DatasetConverter.FromCsv(s.Input)));
        }
    }

    [Fact]
    public void CsvBasics()
    {
        List<PyDict> cases = DatasetConverter.FromCsv("prompt,expected,category\nHello?,Hi!,greeting\n\"Multi, comma\",,\n");
        Assert.Equal(2, cases.Count);
        Assert.Equal("{\"answer\":\"Hi!\",\"type\":\"text\"}", PyJson.Compact(cases[0]["expected"]));
        Assert.False(cases[1].ContainsKey("expected"));
        var msgs = (List<object?>)cases[1]["messages"]!;
        Assert.Equal("Multi, comma", ((PyDict)msgs[msgs.Count - 1]!)["content"]);
        Assert.Equal("case-0001", DatasetConverter.FromCsv("just a prompt\n")[0]["id"]);
    }

    [Fact]
    public void ChatLogJsonlMatchesPython()
    {
        Assert.Equal(PythonSamples.JsonlConverted, Dump(DatasetConverter.FromJsonl(PythonSamples.JsonlInput)));
        PyDict c = DatasetConverter.FromJsonl("{\"messages\": [{\"role\": \"user\", \"content\": \"q\"}, {\"role\": \"assistant\", \"content\": \"a\"}]}\n")[0];
        Assert.Equal("[{\"content\":\"q\",\"role\":\"user\"}]", PyJson.Compact(c["messages"]));
        Assert.Equal("a", ((PyDict)c["expected"]!)["answer"]);
    }

    [Fact]
    public void ConvertWritesFilesLikePython()
    {
        string dir = TestPaths.Scratch("convert");
        string csv = Path.Combine(dir, "in.CSV");
        File.WriteAllText(csv, "\uFEFFprompt,expected\r\nWie spät? 😀,\"zwei\r\nZeilen\"\r\n", new UTF8Encoding(false));
        string outCsv = Path.Combine(dir, "sub", "out.jsonl");
        Assert.Equal(1, DatasetConverter.Convert(csv, outCsv));
        Assert.Equal(
            "{\"id\": \"case-0001\", \"category\": \"general\", \"difficulty\": \"medium\", \"messages\": [{\"role\": \"user\", \"content\": \"Wie spät? 😀\"}], \"expected\": {\"type\": \"text\", \"answer\": \"zwei\\nZeilen\"}}\n",
            File.ReadAllText(outCsv, Encoding.UTF8));

        string jsonl = Path.Combine(dir, "log.jsonl");
        File.WriteAllText(jsonl, PythonSamples.JsonlInput, new UTF8Encoding(false));
        string outJsonl = Path.Combine(dir, "out2.jsonl");
        Assert.Equal(4, DatasetConverter.Convert(jsonl, outJsonl));
        Assert.Equal(Encoding.UTF8.GetBytes(PythonSamples.JsonlConverted), File.ReadAllBytes(outJsonl));
    }
}
