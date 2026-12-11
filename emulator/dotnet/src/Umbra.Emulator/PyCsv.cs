using System;
using System.Collections.Generic;
using System.Text;

namespace Umbra.Emulator;

/// <summary>Port of CPython's <c>csv.reader(io.StringIO(text))</c> with the default <c>excel</c> dialect
/// (delimiter ',', quotechar '"', doublequote, non-strict, field size limit 131072).</summary>
public static class PyCsv
{
    private const int FieldLimit = 131072;
    private const int Eol = -1;

    private enum State
    {
        StartRecord,
        StartField,
        InField,
        InQuotedField,
        QuoteInQuotedField,
        EatCrnl,
    }

    private sealed class Parser
    {
        public readonly List<string> Fields = new();
        public readonly StringBuilder Field = new();
        public State State = State.StartRecord;

        public void SaveField()
        {
            Fields.Add(Field.ToString());
            Field.Clear();
        }

        public void AddChar(char c)
        {
            if (Field.Length >= FieldLimit)
            {
                throw new InvalidOperationException("_csv.Error: field larger than field limit (" + FieldLimit + ")");
            }
            Field.Append(c);
        }

        public void Process(int c)
        {
            switch (State)
            {
                case State.StartRecord:
                    if (c == Eol)
                    {
                        return;
                    }
                    if (c == '\n' || c == '\r')
                    {
                        State = State.EatCrnl;
                        return;
                    }
                    State = State.StartField;
                    goto case State.StartField;
                case State.StartField:
                    if (c == '\n' || c == '\r' || c == Eol)
                    {
                        SaveField();
                        State = c == Eol ? State.StartRecord : State.EatCrnl;
                    }
                    else if (c == '"')
                    {
                        State = State.InQuotedField;
                    }
                    else if (c == ',')
                    {
                        SaveField();
                    }
                    else
                    {
                        AddChar((char)c);
                        State = State.InField;
                    }
                    return;
                case State.InField:
                    if (c == '\n' || c == '\r' || c == Eol)
                    {
                        SaveField();
                        State = c == Eol ? State.StartRecord : State.EatCrnl;
                    }
                    else if (c == ',')
                    {
                        SaveField();
                        State = State.StartField;
                    }
                    else
                    {
                        AddChar((char)c);
                    }
                    return;
                case State.InQuotedField:
                    if (c == Eol)
                    {
                        return;
                    }
                    if (c == '"')
                    {
                        State = State.QuoteInQuotedField;
                    }
                    else
                    {
                        AddChar((char)c);
                    }
                    return;
                case State.QuoteInQuotedField:
                    if (c == '"')
                    {
                        AddChar('"');
                        State = State.InQuotedField;
                    }
                    else if (c == ',')
                    {
                        SaveField();
                        State = State.StartField;
                    }
                    else if (c == '\n' || c == '\r' || c == Eol)
                    {
                        SaveField();
                        State = c == Eol ? State.StartRecord : State.EatCrnl;
                    }
                    else
                    {
                        AddChar((char)c);
                        State = State.InField;
                    }
                    return;
                case State.EatCrnl:
                    if (c == '\n' || c == '\r')
                    {
                        return;
                    }
                    if (c == Eol)
                    {
                        State = State.StartRecord;
                        return;
                    }
                    throw new InvalidOperationException(
                        "_csv.Error: new-line character seen in unquoted field - do you need to open the file with newline=''?");
            }
        }
    }

    public static List<List<string>> Read(string text)
    {
        var lines = new List<string>();
        int start = 0;
        for (int i = 0; i < text.Length; i++)
        {
            if (text[i] == '\n')
            {
                lines.Add(text.Substring(start, i + 1 - start));
                start = i + 1;
            }
        }
        if (start < text.Length)
        {
            lines.Add(text.Substring(start));
        }

        var rows = new List<List<string>>();
        int next = 0;
        while (true)
        {
            var p = new Parser();
            bool eof = false;
            do
            {
                if (next >= lines.Count)
                {
                    if (p.Field.Length != 0 || p.State == State.InQuotedField)
                    {
                        p.SaveField();
                        break;
                    }
                    eof = true;
                    break;
                }
                string line = lines[next++];
                foreach (char c in line)
                {
                    p.Process(c);
                }
                p.Process(Eol);
            }
            while (p.State != State.StartRecord);
            if (eof)
            {
                return rows;
            }
            rows.Add(new List<string>(p.Fields));
        }
    }
}
