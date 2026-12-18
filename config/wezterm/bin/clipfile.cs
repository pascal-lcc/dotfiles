using System;
using System.Collections.Specialized;
using System.IO;
using System.Windows.Forms;

class Program {
    [STAThread]
    static int Main(string[] args) {
        if (args.Length == 0) return 1;
        var list = new StringCollection();
        foreach (var raw in args) {
            if (File.Exists(raw) || Directory.Exists(raw)) {
                list.Add(Path.GetFullPath(raw));
            }
        }
        if (list.Count == 0) return 2;
        Clipboard.SetFileDropList(list);
        return 0;
    }
}
