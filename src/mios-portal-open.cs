// mios-portal-open.cs -- the MiOS Portal link launcher (Windows, C# 5 / .NET Framework 4).
//
// Windows runs the MiOS Portal ProgID as  "<this exe>" "%1".  Firefox accepts -osint only as exactly
// <exe> -osint -url <arg>, so the ProgID cannot carry -app / -profile and a link would start a stock
// Firefox with a new Mozilla profile. This launcher takes the one argument, validates it, and starts
//   <exe> -app <ini> -profile <profile> -url <url>
// so Firefox's remoting hands the URL to the running MiOS Portal (same identity + profile) or starts it.
//
// src/install-host-tools.ps1 (Install-MiosPortalLauncher) compiles this with the csc.exe every Windows has
// (/target:winexe: no console window) and writes mios-portal-open.json beside the exe. The rules below are
// mirrored by Test-MiosPortalOpenTarget / Join-MiosPortalArgv there; tests/test_install_portal_app.ps1
// checks that both carry the same rules.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Text;

[DataContract]
class PortalOpenConfig {
    [DataMember(Name = "exe")] public string Exe;
    [DataMember(Name = "app_ini")] public string AppIni;
    [DataMember(Name = "profile_dir")] public string ProfileDir;
    [DataMember(Name = "url_schemes")] public string[] UrlSchemes;
    [DataMember(Name = "file_types")] public string[] FileTypes;
}

static class MiOSPortalOpen {
    static int Main(string[] args) {
        if (args.Length != 1) return 2;                                   // exactly one argument
        PortalOpenConfig cfg;
        try {
            string path = Path.ChangeExtension(typeof(MiOSPortalOpen).Assembly.Location, ".json");
            using (FileStream fs = File.OpenRead(path)) {
                cfg = (PortalOpenConfig)new DataContractJsonSerializer(typeof(PortalOpenConfig)).ReadObject(fs);
            }
        } catch { return 4; }
        if (cfg == null || string.IsNullOrEmpty(cfg.Exe) || string.IsNullOrEmpty(cfg.AppIni) || string.IsNullOrEmpty(cfg.ProfileDir)) return 4;
        string url = Validate(args[0], cfg.UrlSchemes ?? new string[0], cfg.FileTypes ?? new string[0]);
        if (url == null) return 3;                                        // refused
        ProcessStartInfo psi = new ProcessStartInfo(cfg.Exe,
            JoinArgv(new string[] { "-app", cfg.AppIni, "-profile", cfg.ProfileDir, "-url", url }));
        psi.UseShellExecute = false;
        psi.WorkingDirectory = Path.GetDirectoryName(cfg.Exe);
        try { Process.Start(psi); } catch { return 5; }
        return 0;
    }

    // An http(s) URL from the allowlist, or an existing local file whose extension is allowlisted
    // (returned as a file:/// URI; a path with '%' is refused, since new Uri() would unescape it). Refuses: empty, a leading '-', a double quote, control characters.
    static string Validate(string a, string[] schemes, string[] types) {
        if (string.IsNullOrEmpty(a) || a[0] == '-') return null;
        foreach (char c in a) { if (c == '"' || c < ' ' || c == '\x7f') return null; }
        try {
            if (Path.IsPathRooted(a) && File.Exists(a)) {
                string full = Path.GetFullPath(a);
                if (full.IndexOf('%') >= 0) return null;                  // new Uri(path) would unescape %XX: another file
                string ext = Path.GetExtension(full);
                foreach (string t in types) {
                    if (string.Equals(t, ext, StringComparison.OrdinalIgnoreCase)) return new Uri(full).AbsoluteUri;
                }
                return null;
            }
        } catch { }                                                       // not a usable path: try it as a URL
        Uri u;
        if (!Uri.TryCreate(a, UriKind.Absolute, out u) || u.IsFile) return null;
        foreach (string s in schemes) {
            if (string.Equals(s, u.Scheme, StringComparison.OrdinalIgnoreCase)) {
                string r = u.AbsoluteUri;
                return (r.IndexOf('"') < 0 && r[0] != '-') ? r : null;
            }
        }
        return null;
    }

    // One command line that CommandLineToArgvW splits back into exactly these elements.
    static string JoinArgv(string[] argv) {
        StringBuilder sb = new StringBuilder();
        foreach (string a in argv) {
            if (sb.Length > 0) sb.Append(' ');
            if (a.Length > 0 && a.IndexOfAny(new char[] { ' ', '\t', '\n', '\v', '"' }) < 0) { sb.Append(a); continue; }
            sb.Append('"');
            int bs = 0;
            foreach (char c in a) {
                if (c == '\\') { bs++; continue; }
                if (c == '"') { sb.Append('\\', bs * 2 + 1); }       // backslashes before a quote: doubled, plus one
                else { sb.Append('\\', bs); }
                bs = 0;
                sb.Append(c);
            }
            sb.Append('\\', bs * 2);                                  // trailing backslashes: doubled before the closing quote
            sb.Append('"');
        }
        return sb.ToString();
    }
}
