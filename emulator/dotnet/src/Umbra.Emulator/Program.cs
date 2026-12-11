using System;
using System.Text;

namespace Umbra.Emulator;

public static class Program
{
    public static int Main(string[] args)
    {
        if (!Console.IsOutputRedirected)
        {
            try
            {
                Console.OutputEncoding = new UTF8Encoding(false);
            }
            catch (Exception)
            {
                // keep the platform default when the console refuses UTF-8
            }
        }
        return Cli.Main(args);
    }
}
