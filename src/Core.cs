// Core: incremental transcript ingest, local data store and analytics.
// Reads the transcripts (*.jsonl) in Claude Code's projects folder and keeps a
// compact derived store in the data directory. No network access of any kind.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace CcDash
{
    public sealed class Config
    {
        public int Port = 8787;
        /// <summary>Serve on https://localhost:port/ only (Setup.ps1 -Https made the certificate and bound it to the port).</summary>
        public bool Https;
        public string ClaudeDir = "";
        public string DataDir = "";
        public string WwwDir = "";
        public string PricingPath = "";
        public string WeeklyResetAnchorUtc = "";
        public double? FiveHourBudgetUsd;
        public double? WeeklyBudgetUsd;
        /// <summary>How much faster Fable (claude-fable-*, Mythos) uses the plan's limits per list-price dollar than other models.
        /// 2.5 is an estimate from plan readings; the plan's Fable page says only "faster".</summary>
        public double FableWeight = DefaultFableWeight;
        public const double DefaultFableWeight = 2.5;
        public bool FeedShowText = true;
        public bool DiffEnabled = true;
        /// <summary>Folders the user trusts Git in: only sessions in or below one get a Git diff. Empty = the server never starts Git.
        /// Full local paths, normalised; anything else in the config is left out.</summary>
        public List<string> GitDiffFolders = new List<string>();
        public int ActiveGapMinutes = 5;
        /// <summary>Minutes between ingest passes when no page is open; 0 = off.</summary>
        public int BackgroundScanMinutes = 5;
        /// <summary>Forget the text of a session (title, branch, names of edited files) this many days after its last use; 0 = never.</summary>
        public int ForgetAfterDays;
        public double[] HeatThresholds = new double[] { 500, 2000, 5000 };
        /// <summary>Working folder of the scheduled plan reading (tools\Update-PlanReading.ps1); its sessions are hidden. Empty = none.</summary>
        public string PlanReadingDir = "";
        /// <summary>Text file with one session id per line: sessions left out of the plan gauges. Empty or missing = none.</summary>
        public string ExcludedSessionsPath = "";
        /// <summary>Heading of their list on the page.</summary>
        public string ExcludedSessionsLabel = "Excluded";
        /// <summary>Time ranges in which the plan counts use at another rate (a promotion: 0.5 = use counts half).
        /// Sorted by start; ranges that overlap an earlier one are left out.</summary>
        public List<PlanRate> PlanRates = new List<PlanRate>();
        public const double MaxPlanRate = 10;

        public static Config FromJson(string json)
        {
            var c = new Config();
            using var doc = JsonDocument.Parse(json);
            var r = doc.RootElement;
            if (r.TryGetProperty("port", out var v))
            {
                if (v.ValueKind == JsonValueKind.Number && v.TryGetDouble(out var pd) && pd >= 1 && pd <= 65535 && pd == Math.Floor(pd)) c.Port = (int)pd;
                else if (v.ValueKind == JsonValueKind.String && int.TryParse(v.GetString(), out var ps) && ps >= 1 && ps <= 65535) c.Port = ps;
                else throw new ArgumentException("config: port must be a whole number from 1 to 65535");
            }
            // Only true and false, as the scripts read it: "true" in quotes must not pass their HTTPS check and give plain HTTP here.
            if (r.TryGetProperty("https", out v))
            {
                if (v.ValueKind != JsonValueKind.True && v.ValueKind != JsonValueKind.False) throw new ArgumentException("config: https must be true or false, without quotes");
                c.Https = v.ValueKind == JsonValueKind.True;
            }
            c.ClaudeDir = J.Str(r, "claudeDir") ?? "";
            c.DataDir = J.Str(r, "dataDir") ?? "";
            c.WwwDir = J.Str(r, "wwwDir") ?? "";
            c.PricingPath = J.Str(r, "pricingPath") ?? "";
            c.PlanReadingDir = J.Str(r, "planReadingDir") ?? "";
            c.ExcludedSessionsPath = J.Str(r, "excludedSessionsPath") ?? "";
            var label = J.Str(r, "excludedSessionsLabel")?.Trim();
            if (!string.IsNullOrEmpty(label)) c.ExcludedSessionsLabel = label.Length <= 40 ? label : label.Substring(0, 40);
            c.WeeklyResetAnchorUtc = J.Str(r, "weeklyResetAnchorUtc") ?? "";
            c.FiveHourBudgetUsd = OptNum(r, "fiveHourBudgetUsd");
            c.WeeklyBudgetUsd = OptNum(r, "weeklyBudgetUsd");
            var fw = OptNum(r, "fableWeight");
            if (fw.HasValue && double.IsFinite(fw.Value) && fw.Value > 0 && fw.Value <= 20) c.FableWeight = fw.Value;
            if (r.TryGetProperty("feedShowText", out v) && (v.ValueKind == JsonValueKind.True || v.ValueKind == JsonValueKind.False)) c.FeedShowText = v.GetBoolean();
            var gap = OptNum(r, "activeGapMinutes");
            if (gap.HasValue && gap.Value >= 1 && gap.Value <= 240) c.ActiveGapMinutes = (int)Math.Round(gap.Value);
            c.DiffEnabled = !(r.TryGetProperty("diffEnabled", out v) && v.ValueKind == JsonValueKind.False);
            if (J.Arr(r, "gitDiffFolders", out var folders)) c.GitDiffFolders = ParseFolders(folders);
            var bg = OptNum(r, "backgroundScanMinutes");
            if (bg.HasValue && bg.Value >= 0 && bg.Value <= 1440) c.BackgroundScanMinutes = (int)Math.Round(bg.Value);
            // A wrong value must not quietly keep what the user wants gone, and not remove more than they asked for.
            if (r.TryGetProperty("forgetAfterDays", out v) && v.ValueKind != JsonValueKind.Null)
            {
                if (v.ValueKind != JsonValueKind.Number || !v.TryGetInt32(out var days) || days < 0 || days > 36500)
                    throw new ArgumentException("config: forgetAfterDays must be a whole number of days from 0 (never) to 36500, or null");
                c.ForgetAfterDays = days;
            }
            if (r.TryGetProperty("heatThresholdsOutputPerMin", out v) && v.ValueKind == JsonValueKind.Array)
                c.HeatThresholds = v.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.Number).Select(x => x.GetDouble()).ToArray();
            if (J.Arr(r, "planRates", out var rates)) c.PlanRates = ParsePlanRates(rates);
            return c;
        }

        /// <summary>Full paths only ("~" is the user's home folder): a relative one would depend on where the server was started.</summary>
        static List<string> ParseFolders(JsonElement a)
        {
            var list = new List<string>();
            foreach (var x in a.EnumerateArray())
            {
                var p = x.ValueKind == JsonValueKind.String ? x.GetString().Trim() : "";
                if (p == "~" || p.StartsWith("~/") || p.StartsWith("~\\"))
                    p = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile) + p.Substring(1);
                if (p.Length == 0 || !Path.IsPathFullyQualified(p)) continue;
                try { list.Add(Path.GetFullPath(p)); } catch (Exception) { /* not a path */ }
            }
            return list;
        }

        /// <summary>True when a folder is one of GitDiffFolders or below one. ".." is resolved first, so it cannot lead out of a trusted folder.</summary>
        public bool GitDiffAllowed(string cwd)
        {
            if (GitDiffFolders.Count == 0 || string.IsNullOrEmpty(cwd) || !Path.IsPathFullyQualified(cwd)) return false;
            // The folder comes from a transcript. GetFullPath asks the disk about a path with "~", so never give it a share.
            if (Analytics.IsNetworkPath(cwd)) return false;
            string key;
            try { key = Store.ProjectKey(Path.GetFullPath(cwd)); } catch (Exception) { return false; }
            foreach (var f in GitDiffFolders)
            {
                var root = Store.ProjectKey(f);
                if (key == root || key.StartsWith(root.TrimEnd(Path.DirectorySeparatorChar) + Path.DirectorySeparatorChar, StringComparison.Ordinal)) return true;
            }
            return false;
        }

        /// <summary>Valid entries only: from and to as ISO times (no offset = UTC), from before to, rate above 0 and at most MaxPlanRate.</summary>
        static List<PlanRate> ParsePlanRates(JsonElement a)
        {
            var list = new List<PlanRate>();
            foreach (var x in a.EnumerateArray())
            {
                long from = J.ParseTs(J.Str(x, "from")), to = J.ParseTs(J.Str(x, "to"));
                var rate = x.ValueKind == JsonValueKind.Object ? OptNum(x, "rate") : null;
                if (from <= 0 || to <= from || !rate.HasValue || !double.IsFinite(rate.Value) || rate.Value <= 0 || rate.Value > MaxPlanRate) continue;
                list.Add(new PlanRate { From = from, To = to, Rate = rate.Value });
            }
            list.Sort((p, q) => p.From.CompareTo(q.From));
            var kept = new List<PlanRate>();
            foreach (var p in list) if (kept.Count == 0 || p.From >= kept[kept.Count - 1].To) kept.Add(p);
            return kept;
        }

        /// <summary>The rate at a time: the range that holds it, else 1.</summary>
        public double PlanRateAt(long ts)
        {
            foreach (var p in PlanRates) if (ts >= p.From && ts < p.To) return p.Rate;
            return 1;
        }

        /// <summary>A number given as JSON number or numeric string; null when absent, null or not a number.</summary>
        static double? OptNum(JsonElement r, string name)
        {
            if (!r.TryGetProperty(name, out var v)) return null;
            if (v.ValueKind == JsonValueKind.Number && v.TryGetDouble(out var d)) return d;
            if (v.ValueKind == JsonValueKind.String && double.TryParse(v.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out var s)) return s;
            return null;
        }
    }

    /// <summary>A time range [From, To) in which the plan counts use at Rate times the usual rate.</summary>
    public sealed class PlanRate
    {
        public long From, To; public double Rate;
    }

    /// <summary>Small JSON helpers over JsonElement.</summary>
    public static class J
    {
        /// <summary>Serializes any object (anonymous types included) with its runtime type. Handy from PowerShell.</summary>
        public static string ToJson(object o) => JsonSerializer.Serialize(o, o?.GetType() ?? typeof(object));

        public static string Str(JsonElement e, string name) =>
            e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? Text(v) : null;

        /// <summary>
        /// The text of a JSON string. GetString throws for half of a character pair (an escape like \ud83d with no partner:
        /// a text cut in the middle of an emoji). Such a half becomes U+FFFD, so one bad character costs only itself, and
        /// not the line or the request that reads it.
        /// </summary>
        public static string Text(JsonElement v)
        {
            try { return v.GetString(); }
            catch (InvalidOperationException) { return LooseText(v.GetRawText()); }
        }

        // A whole pair, half a pair, or any other escape (so the "\\" before a plain "ud83d" is not taken for one).
        static readonly Regex Escape = new Regex(@"\\u[dD][89abAB][0-9a-fA-F]{2}\\u[dD][c-fC-F][0-9a-fA-F]{2}|\\u[dD][89a-fA-F][0-9a-fA-F]{2}|\\.",
            RegexOptions.CultureInvariant | RegexOptions.Singleline);

        static string LooseText(string raw)
        {
            try { return JsonSerializer.Deserialize<string>(Escape.Replace(raw, m => m.Length == 6 ? "\\uFFFD" : m.Value)); }
            catch (Exception) { return ""; }
        }
        public static long Num(JsonElement e, string name) =>
            e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt64(out var n) ? n : 0;
        public static bool Bool(JsonElement e, string name) =>
            e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.True;
        public static bool Obj(JsonElement e, string name, out JsonElement o)
        {
            o = default;
            return e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out o) && o.ValueKind == JsonValueKind.Object;
        }
        public static bool Arr(JsonElement e, string name, out JsonElement o)
        {
            o = default;
            return e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out o) && o.ValueKind == JsonValueKind.Array;
        }
        public static long ParseTs(string s)
        {
            if (string.IsNullOrEmpty(s)) return 0;
            return DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var d) ? d.ToUnixTimeMilliseconds() : 0;
        }
        public static int CountLines(string s)
        {
            if (string.IsNullOrEmpty(s)) return 0;
            int n = 0;
            foreach (var ch in s) if (ch == '\n') n++;
            return s[s.Length - 1] == '\n' ? n : n + 1;
        }
    }

    public sealed class Price
    {
        public double In, Cw5, Cw1h, Cr, Out, FastMult = 1;
    }

    public sealed class Pricing
    {
        readonly List<KeyValuePair<string, Price>> _byPrefix = new List<KeyValuePair<string, Price>>();
        Price _fallback;

        public static Pricing Load(string path)
        {
            var p = new Pricing();
            using var doc = JsonDocument.Parse(File.ReadAllText(path));
            var r = doc.RootElement;
            if (J.Obj(r, "models", out var models))
            {
                foreach (var m in models.EnumerateObject())
                {
                    var e = m.Value;
                    if (e.ValueKind != JsonValueKind.Object) continue;
                    var price = new Price
                    {
                        In = D(e, "input"), Cw5 = D(e, "cacheWrite5m"), Cw1h = D(e, "cacheWrite1h"),
                        Cr = D(e, "cacheRead"), Out = D(e, "output"),
                        FastMult = e.TryGetProperty("fastMultiplier", out var f) && f.ValueKind == JsonValueKind.Number ? f.GetDouble() : 1
                    };
                    p._byPrefix.Add(new KeyValuePair<string, Price>(m.Name, price));
                }
            }
            p._byPrefix.Sort((a, b) => b.Key.Length.CompareTo(a.Key.Length));
            var fb = J.Str(r, "fallback");
            p._fallback = p._byPrefix.FirstOrDefault(x => x.Key == fb).Value ?? p._byPrefix.FirstOrDefault().Value ?? new Price();
            return p;
        }

        static double D(JsonElement e, string n) => e.TryGetProperty(n, out var v) && v.ValueKind == JsonValueKind.Number ? v.GetDouble() : 0;

        public Price Get(string model, out bool known)
        {
            if (!string.IsNullOrEmpty(model))
            {
                foreach (var kv in _byPrefix)
                    if (model.StartsWith(kv.Key, StringComparison.OrdinalIgnoreCase)) { known = true; return kv.Value; }
            }
            known = false;
            return _fallback;
        }
    }

    /// <summary>One deduplicated API response (a "step").</summary>
    public sealed class Step
    {
        public long Ts;
        public string Sid, Cwd, Model, Key;
        public bool Agent, Fast;
        public long In, Cw5, Cw1h, Cr, Out;
        // Valuation cache (filled by Store.ValueParts; refreshed when Out changes on upsert).
        public double[] VP;
        public long VPOut = -1;
        public bool KnownModel = true;
        /// <summary>For a line read now from a subagent transcript: the name of the session folder that the file is in. Not stored.</summary>
        internal string Folder;
        public long Cw => Cw5 + Cw1h;
        public long Raw => In + Cw5 + Cw1h + Cr + Out;
        public long Context => In + Cw5 + Cw1h + Cr;
    }

    /// <summary>The steps of one session in the order of Store.StepList, and what was counted from them.</summary>
    public sealed class SessionSteps
    {
        public readonly List<Step> Steps = new List<Step>();
        /// <summary>Counted from Steps by Analytics.Totals. The store sets it to null when one of the steps is new or changed.</summary>
        internal SessionTotals Totals;
    }

    /// <summary>Totals of one session over all time. Nothing in it depends on the clock.</summary>
    internal sealed class SessionTotals
    {
        public long Raw, Steps, LastTs, Ctx, CtxTs;
        public double Value;
        public string Model;
        /// <summary>Value split like Store.ValueParts: cache read, cache write, uncached input, output.</summary>
        public readonly double[] Mix = new double[4];
        public Analytics.CacheHistory Cache;
    }

    /// <summary>Event kinds: p = user prompt, t = tool call, c = compaction, e = file edit.</summary>
    public sealed class Ev
    {
        public long Ts;
        public string Sid, Key, File;
        public char K;
        /// <summary>An edit: the lines added and removed. A prompt: Add is the number of characters a person wrote, and Del is 1
        /// when they were counted (0: a row from an older version whose transcript is gone).</summary>
        public int Add, Del;
        public bool Agent;
        /// <summary>As Step.Folder.</summary>
        internal string Folder;
    }

    /// <summary>
    /// The Edit and Write calls in the transcript of a subagent. Claude Code writes no data about the change into the result
    /// line there, so the change is read from the input of the call. A result that says it worked finishes the call.
    /// </summary>
    internal sealed class EditCalls
    {
        readonly Dictionary<string, FileEdit> _open = new Dictionary<string, FileEdit>();
        readonly bool _text;
        /// <summary>The calls of the lines before are here, or were looked up. Once for each transcript: many results without a call must not read the file each time.</summary>
        public bool Complete;
        public int Count => _open.Count;

        /// <summary>text: keep the lines of the changes too, for the changes panel. The ingest needs only the counts.</summary>
        public EditCalls(bool text) { _text = text; }

        /// <summary>block: a tool_use block.</summary>
        public void Remember(JsonElement block)
        {
            var tool = J.Str(block, "name"); var id = J.Str(block, "id");
            if (id == null || !(tool == "Edit" || tool == "Write") || !J.Obj(block, "input", out var input)) return;
            var e = FileEdit.FromCall(tool, input);
            if (e == null) return;
            if (!_text) e.Hunks.Clear();
            _open[id] = e;
        }

        /// <summary>
        /// The change that a result line finishes, or null. path: the transcript. The call is looked up there when the
        /// dashboard was started between the call and its result.
        /// </summary>
        public FileEdit Finish(JsonElement line, JsonElement message, string path = null)
        {
            if (!J.Arr(message, "content", out var content)) return null;
            foreach (var b in content.EnumerateArray())
            {
                if (J.Str(b, "type") != "tool_result") continue;
                var id = J.Str(b, "tool_use_id"); var text = ResultText(b);
                if (id == null) continue;
                bool created = text != null && text.StartsWith("File created successfully", StringComparison.Ordinal);
                bool worked = created || (text != null && text.StartsWith("The file ", StringComparison.Ordinal) && text.Contains(" has been updated"));
                if (!_open.Remove(id, out var e))
                {
                    if (!worked || Complete || path == null) continue;
                    LookBack(path);
                    if (!_open.Remove(id, out e)) continue;
                }
                // A result with data was read before this, with no change in it.
                if (!worked || FileEdit.Failed(line) || J.Obj(line, "toolUseResult", out _)) return null;
                if (created) e.Kind = "new";
                e.Ts = J.ParseTs(J.Str(line, "timestamp"));
                return e;
            }
            return null;
        }

        static string ResultText(JsonElement block)
        {
            if (!block.TryGetProperty("content", out var c)) return null;
            if (c.ValueKind == JsonValueKind.String) return J.Text(c);
            if (c.ValueKind == JsonValueKind.Array) foreach (var x in c.EnumerateArray()) if (J.Str(x, "type") == "text") return J.Str(x, "text");
            return null;
        }

        void LookBack(string path)
        {
            Complete = true;
            foreach (var l in Store.ReadLinesShared(path))
            {
                if (!l.Contains("\"tool_use\"") || !l.Contains("\"file_path\"")) continue;
                try
                {
                    using var doc = JsonDocument.Parse(l);
                    if (!J.Obj(doc.RootElement, "message", out var m) || !J.Arr(m, "content", out var content)) continue;
                    foreach (var b in content.EnumerateArray()) if (J.Str(b, "type") == "tool_use") Remember(b);
                }
                catch (Exception) { /* torn or bad line, as in the ingest */ }
            }
        }
    }

    /// <summary>
    /// One successful file change, read from the result line of an Edit, MultiEdit, Write or NotebookEdit call. The ingest
    /// (which stores only the counts) and the changes panel both use it, so their numbers agree.
    /// </summary>
    public sealed class FileEdit
    {
        public long Ts;
        public string File;
        /// <summary>"edit", "new" (Write made the file), "replaced" (Write over a file) or "notebook".</summary>
        public string Kind = "edit";
        public int Add, Del;
        /// <summary>Lines with ' ', '-' or '+' in front, as in a diff. Not redacted.</summary>
        public readonly List<List<string>> Hunks = new List<List<string>>();

        /// <summary>Same lines kept around a change. The panel shows one, but the redaction needs to see the start of a key block.</summary>
        const int SameLines = 100;

        /// <summary>The change in a transcript line, or null: no file change, a failed call, or no line changed.</summary>
        public static FileEdit Read(JsonElement r)
        {
            if (!J.Obj(r, "toolUseResult", out var tr) || Failed(r)) return null;
            var file = J.Str(tr, "filePath");
            var notebook = file == null ? J.Str(tr, "notebook_path") : null;
            if (file == null && notebook == null) return null;
            var e = new FileEdit { File = file ?? notebook, Ts = J.ParseTs(J.Str(r, "timestamp")) };
            if (notebook != null)
            {
                if (!string.IsNullOrEmpty(J.Str(tr, "error"))) return null;
                var mode = J.Str(tr, "edit_mode");
                e.Kind = "notebook";
                e.Compare(mode == "insert" ? null : OldCell(tr), mode == "delete" ? null : J.Str(tr, "new_source"));
            }
            else
            {
                var type = J.Str(tr, "type");
                if (type == "create") e.Kind = "new"; else if (type == "update") e.Kind = "replaced";
                if (J.Arr(tr, "structuredPatch", out var patch))
                    foreach (var h in patch.EnumerateArray())
                        if (J.Arr(h, "lines", out var lines))
                            e.AddHunk(lines.EnumerateArray().Where(l => l.ValueKind == JsonValueKind.String).Select(l => J.Text(l)));
                if (e.Add + e.Del == 0)
                {
                    e.Hunks.Clear();
                    if (type == "create") e.Compare(null, J.Str(tr, "content"));
                    else e.Compare(J.Str(tr, "oldString"), J.Str(tr, "newString"));
                }
            }
            return e.Add + e.Del > 0 ? e : null;
        }

        /// <summary>
        /// The change of a call whose result line has no data, from the input of the call. Null as Read. The old text of a file
        /// that Write replaced is not in the transcript, so all its lines count as new ones. With replace_all, the call does not
        /// say how many places changed: one counts.
        /// </summary>
        internal static FileEdit FromCall(string tool, JsonElement input)
        {
            var file = J.Str(input, "file_path");
            if (string.IsNullOrEmpty(file)) return null;
            var e = new FileEdit { File = file };
            if (tool == "Write")
            {
                e.Kind = "replaced";
                e.Compare(null, J.Str(input, "content"));
            }
            else e.Compare(J.Str(input, "old_string"), J.Str(input, "new_string"), true);
            return e.Add + e.Del > 0 ? e : null;
        }

        /// <summary>True when the transcript marks the call as failed.</summary>
        internal static bool Failed(JsonElement r)
        {
            if (!J.Obj(r, "message", out var msg) || !J.Arr(msg, "content", out var content)) return false;
            foreach (var b in content.EnumerateArray()) if (J.Str(b, "type") == "tool_result" && J.Bool(b, "is_error")) return true;
            return false;
        }

        void AddHunk(IEnumerable<string> lines)
        {
            var hunk = new List<string>();
            foreach (var l in lines)
            {
                if (l.StartsWith("+")) Add++;
                else if (l.StartsWith("-")) Del++;
                else if (l.StartsWith("\\")) continue; // "\ No newline at end of file"
                hunk.Add(l.Length == 0 ? " " : l);
            }
            if (hunk.Count > 0) Hunks.Add(hunk);
        }

        /// <summary>
        /// One hunk from an old and a new text: lines that are the same at the start and the end are not a change. With inside,
        /// the same goes for lines between two changes, as in the patch that Claude Code writes for a main session.
        /// </summary>
        void Compare(string oldText, string newText, bool inside = false)
        {
            var a = Lines(oldText); var b = Lines(newText);
            int max = Math.Min(a.Length, b.Length), pre = 0, post = 0;
            while (pre < max && a[pre] == b[pre]) pre++;
            while (post < max - pre && a[a.Length - 1 - post] == b[b.Length - 1 - post]) post++;
            if (pre == a.Length && pre == b.Length) return;
            AddHunk(a.Take(pre).Skip(Math.Max(0, pre - SameLines)).Select(l => " " + l)
                .Concat(Middle(a.AsSpan(pre, a.Length - pre - post).ToArray(), b.AsSpan(pre, b.Length - pre - post).ToArray(), inside))
                .Concat(a.Skip(a.Length - post).Take(SameLines).Select(l => " " + l)));
        }

        /// <summary>Largest table for the search of same lines (old lines times new lines). A larger change counts as one block.</summary>
        const long MaxTable = 1_000_000;

        static List<string> Middle(string[] a, string[] b, bool inside)
        {
            var o = new List<string>(a.Length + b.Length);
            int i = 0, j = 0;
            if (inside && a.Length > 0 && b.Length > 0 && (long)a.Length * b.Length <= MaxTable)
            {
                // same[i, j]: the most lines that a from i and b from j have in common, in order.
                var same = new int[a.Length + 1, b.Length + 1];
                for (int x = a.Length - 1; x >= 0; x--)
                    for (int y = b.Length - 1; y >= 0; y--)
                        same[x, y] = a[x] == b[y] ? same[x + 1, y + 1] + 1 : Math.Max(same[x + 1, y], same[x, y + 1]);
                while (i < a.Length && j < b.Length)
                {
                    if (a[i] == b[j]) { o.Add(" " + a[i]); i++; j++; }
                    else if (same[i + 1, j] >= same[i, j + 1]) o.Add("-" + a[i++]);
                    else o.Add("+" + b[j++]);
                }
            }
            while (i < a.Length) o.Add("-" + a[i++]);
            while (j < b.Length) o.Add("+" + b[j++]);
            return o;
        }

        /// <summary>Counts as J.CountLines does: a line break at the end does not start another line.</summary>
        static string[] Lines(string s)
        {
            if (string.IsNullOrEmpty(s)) return new string[0];
            if (s[s.Length - 1] == '\n') s = s.Substring(0, s.Length - 1);
            var lines = s.Split('\n');
            for (int i = 0; i < lines.Length; i++) lines[i] = lines[i].TrimEnd('\r');
            return lines;
        }

        /// <summary>The text of a notebook cell before the edit, or null. Cells without an id are named "cell-N" by position.</summary>
        static string OldCell(JsonElement tr)
        {
            var id = J.Str(tr, "cell_id"); var original = J.Str(tr, "original_file");
            if (id == null || original == null) return null;
            try
            {
                using var doc = JsonDocument.Parse(original);
                if (!J.Arr(doc.RootElement, "cells", out var cells)) return null;
                int i = 0;
                foreach (var c in cells.EnumerateArray())
                {
                    if ((J.Str(c, "id") ?? "cell-" + i) == id)
                        return J.Arr(c, "source", out var parts)
                            ? string.Concat(parts.EnumerateArray().Where(p => p.ValueKind == JsonValueKind.String).Select(p => J.Text(p)))
                            : J.Str(c, "source");
                    i++;
                }
            }
            catch (JsonException) { /* not a notebook we can read: show only the new text */ }
            return null;
        }
    }

    public sealed class SessMeta
    {
        public string Sid, Cwd, Title, Branch, Entry, File;
        /// <summary>Name made from the first prompt of an untitled session (Store.NameUntitled). Not saved: it depends on feedShowText.</summary>
        internal string AutoName;
        internal long AutoNameLength = -1;
        internal bool AutoNameGone;
        string _shownTitle, _shownTitleOf;
        /// <summary>The name to show: the title, else the generated name, else null. A title is the user's text, so it is redacted like the rest.</summary>
        public string Name
        {
            get
            {
                var title = Title;
                if (string.IsNullOrEmpty(title)) return IsForgotten ? "Forgotten session" : AutoName;
                if (!ReferenceEquals(_shownTitleOf, title))
                {
                    var shown = Analytics.Redact(title);
                    if (shown == Analytics.UncheckedText) return shown;   // a busy moment: try again next time
                    _shownTitle = shown; _shownTitleOf = title;
                }
                return _shownTitle;
            }
        }
        /// <summary>First cwd seen in the main transcript; set once.</summary>
        public string Pcwd;
        public long First, Last;
        /// <summary>Fork: the session whose copied history starts this transcript (those lines keep the other session's id).</summary>
        public string ForkOf;
        /// <summary>Continued chat: the older transcript whose last messages this one repeats under its own id.</summary>
        public string ContOf;
        /// <summary>The session whose program started this one (a script that runs Claude Code), or null. See Analytics.FindOwners.</summary>
        public string HelperOf;
        /// <summary>The link check ran (it reads other transcripts, so it runs once per session and LinkVersion).</summary>
        public bool LinkChecked;
        /// <summary>When this session's transcript file was created (Unix ms), or 0 before the link check.</summary>
        public long Born;
        /// <summary>What was read up to this time (Unix ms) stays without its text: see Store.Forget. 0 = nothing was forgotten.</summary>
        public long Forgotten;
        /// <summary>Forgotten and not used since.</summary>
        public bool IsForgotten => Forgotten > 0 && Last <= Forgotten;
        /// <summary>What a forgotten title said about the links: it was a "(fork)" title, and the session that this found.</summary>
        internal bool KeptFork;
        internal string KeptParent;
        /// <summary>Cache for Store.ProjCwd (not persisted).</summary>
        internal string ProjCacheKey, ProjCacheVal;
    }

    public sealed class Store
    {
        public readonly Config Cfg;
        public readonly Pricing Pricing;
        public readonly Dictionary<string, Step> Steps = new Dictionary<string, Step>();
        public readonly Dictionary<string, Ev> Events = new Dictionary<string, Ev>();
        public readonly Dictionary<string, SessMeta> Sessions = new Dictionary<string, SessMeta>();
        readonly Dictionary<string, long> _offsets = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        // Kept between requests, so a request does not go through all steps and events. All of it can be made again from Steps and
        // Events. A new row goes to its place in each of them (rows are never removed). Load drops them, except the folder list, which only grows.
        List<Step> _stepList;
        List<Ev> _evList;
        Dictionary<string, SessionSteps> _bySid;
        Dictionary<string, long> _lastPrompts;
        int _lateRows;
        /// <summary>The folders of the steps, each spelling once, in the order of Steps.</summary>
        readonly List<string> _stepCwds = new List<string>();
        readonly HashSet<string> _stepCwdsSeen = new HashSet<string>();
        /// <summary>False: nothing is kept, and each number is counted from all rows again. Slow; the tests compare both ways.</summary>
        public bool Shortcuts = true;
        readonly List<Step> _newSteps = new List<Step>();
        readonly List<Ev> _newEvents = new List<Ev>();
        bool _sessionsDirty;
        /// <summary>Goes up when a scan or a load changed the steps, the events or the sessions. Tells an answer of the live view from an older one.</summary>
        public long Changes { get; private set; }
        // Transcripts that grew a short while ago, with the time (Environment.TickCount64). ScanHot checks only these.
        readonly Dictionary<string, long> _hot = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        public const int HotMinutes = 30;
        /// <summary>
        /// How long sessions.json and state.json may wait for the next write, in ms. 0 writes them at every scan that read something.
        /// Each write is flushed to the disk, so the server sets a wait. After a crash in between, the lines are read again from
        /// the old offsets, and steps and events are keyed, so nothing counts twice. What a crash can lose is a change of a
        /// title or a branch from the last SaveEveryMs, and only if the transcript is deleted before the next start. A new
        /// session does not wait.
        /// </summary>
        public long SaveEveryMs;
        bool _sessionsUnsaved, _stateUnsaved, _saveNow, _linksPending, _namesPending;
        /// <summary>Rows were appended to the file and are not flushed to the disk yet.</summary>
        bool _stepsUnsynced, _eventsUnsynced;
        /// <summary>What Persist wrote, in order, when a test sets a list. "sync" is a flush of a row file to the disk.</summary>
        public List<string> DiskLog;
        long? _lastSave;   // Environment.TickCount64

        /// <summary>True when the files that may wait can be written now. Both times are in ms, from a clock that only goes forward.</summary>
        public static bool SaveDue(long? lastMs, long nowMs, long everyMs) => everyMs <= 0 || lastMs == null || nowMs - lastMs.Value >= everyMs;

        public string StepsPath => Path.Combine(Cfg.DataDir, "steps.tsv");
        public string EventsPath => Path.Combine(Cfg.DataDir, "events.tsv");
        public string SessionsPath => Path.Combine(Cfg.DataDir, "sessions.json");
        public string StatePath => Path.Combine(Cfg.DataDir, "state.json");
        public string ForgottenPath => Path.Combine(Cfg.DataDir, "forgotten.json");
        public string ProjectsDir => Path.Combine(Cfg.ClaudeDir, "projects");

        /// <summary>Transcript folder of the plan reading (with a trailing separator), or null. Scan skips it. Only older
        /// versions left transcripts there: they started a session for each reading.</summary>
        public string HiddenProjectDir => string.IsNullOrEmpty(Cfg.PlanReadingDir) ? null
            : Path.Combine(ProjectsDir, EncodeProjectDir(Cfg.PlanReadingDir.TrimEnd('\\', '/'))) + Path.DirectorySeparatorChar;

        /// <summary>True for the plan reading's working folder (case-insensitive, trailing separator ignored).</summary>
        public bool IsPlanReadingCwd(string cwd) =>
            !string.IsNullOrEmpty(Cfg.PlanReadingDir) && !string.IsNullOrEmpty(cwd) && ProjectKey(cwd) == ProjectKey(Cfg.PlanReadingDir);

        /// <summary>True for plugins\data in the Claude Code folder and everything below it. Plugins start short background
        /// runs of Claude Code there; nobody works there by hand.</summary>
        public bool IsPluginDataCwd(string cwd)
        {
            if (string.IsNullOrEmpty(Cfg.ClaudeDir) || string.IsNullOrEmpty(cwd)) return false;
            var data = ProjectKey(Path.GetFullPath(Path.Combine(Cfg.ClaudeDir, "plugins", "data")));
            return (ProjectKey(cwd) + Path.DirectorySeparatorChar).StartsWith(data + Path.DirectorySeparatorChar, StringComparison.Ordinal);
        }

        public Store(Config cfg, Pricing pricing)
        {
            Cfg = cfg;
            Pricing = pricing;
            Directory.CreateDirectory(cfg.DataDir);
        }

        /// <summary>All steps by time; steps of the same time in the order they came. The list changes with the next scan: use it under the store lock.</summary>
        public List<Step> StepList
        {
            get
            {
                if (!Shortcuts) return Steps.Values.OrderBy(s => s.Ts).ToList();
                if (_stepList == null || _stepList.Count != Steps.Count) { _stepList = Steps.Values.OrderBy(s => s.Ts).ToList(); _bySid = null; _lateRows = 0; }
                return _stepList;
            }
        }

        /// <summary>All events by time, as StepList.</summary>
        public List<Ev> EventList
        {
            get
            {
                if (!Shortcuts) return Events.Values.OrderBy(e => e.Ts).ToList();
                if (_evList == null || _evList.Count != Events.Count) { _evList = Events.Values.OrderBy(e => e.Ts).ToList(); _lastPrompts = null; _lateRows = 0; }
                return _evList;
            }
        }

        static readonly Func<Step, long> StepTs = s => s.Ts;
        static readonly Func<Ev, long> EvTs = e => e.Ts;

        /// <summary>Index of the first row at or after a time, in a list by time.</summary>
        static int FirstFrom<T>(List<T> list, long ts, Func<T, long> tsOf)
        {
            int lo = 0, hi = list.Count;
            while (lo < hi) { int mid = (lo + hi) / 2; if (tsOf(list[mid]) < ts) lo = mid + 1; else hi = mid; }
            return lo;
        }

        /// <summary>Puts a new row where a stable sort by time puts it: after the rows of the same time.</summary>
        static void InsertByTime<T>(List<T> list, T row, Func<T, long> tsOf)
        {
            long ts = tsOf(row);
            if (list.Count == 0 || tsOf(list[list.Count - 1]) <= ts) list.Add(row);
            else list.Insert(FirstFrom(list, ts + 1, tsOf), row);
        }

        /// <summary>Rows older than the newest one that go in one by one. After that many, one new sort is cheaper (old transcripts are being read).</summary>
        const int LateRowsMax = 500;

        static IEnumerable<T> Slice<T>(List<T> list, long from, long to, Func<T, long> tsOf)
        {
            for (int i = FirstFrom(list, from, tsOf); i < list.Count && tsOf(list[i]) < to; i++) yield return list[i];
        }

        /// <summary>The steps with from &lt;= time &lt; to, in the order of StepList.</summary>
        public IEnumerable<Step> StepsBetween(long from, long to = long.MaxValue) =>
            Shortcuts ? Slice(StepList, from, to, StepTs) : StepList.Where(s => s.Ts >= from && s.Ts < to);

        /// <summary>The events from this time on, in the order of EventList.</summary>
        public IEnumerable<Ev> EventsFrom(long from) =>
            Shortcuts ? Slice(EventList, from, long.MaxValue, EvTs) : EventList.Where(e => e.Ts >= from);

        /// <summary>The steps of one session, or null when it has none.</summary>
        public SessionSteps StepsOf(string sid)
        {
            var all = StepList;   // first: it drops the index when the two do not match
            if (!Shortcuts)
            {
                var own = new SessionSteps();
                own.Steps.AddRange(all.Where(s => s.Sid == sid));
                return own.Steps.Count == 0 ? null : own;
            }
            if (_bySid == null)
            {
                _bySid = new Dictionary<string, SessionSteps>();
                foreach (var s in all) SessionOf(s.Sid).Steps.Add(s);
            }
            return _bySid.TryGetValue(sid, out var x) ? x : null;
        }

        SessionSteps SessionOf(string sid)
        {
            if (!_bySid.TryGetValue(sid, out var x)) _bySid[sid] = x = new SessionSteps();
            return x;
        }

        /// <summary>Time of a session's last prompt, or 0.</summary>
        public long LastPrompt(string sid)
        {
            var all = EventList;   // first, as in StepsOf
            if (!Shortcuts) return all.Where(e => e.K == 'p' && e.Sid == sid).Select(e => e.Ts).LastOrDefault();
            if (_lastPrompts == null)
            {
                _lastPrompts = new Dictionary<string, long>();
                foreach (var e in all) if (e.K == 'p') _lastPrompts[e.Sid] = e.Ts;
            }
            return _lastPrompts.TryGetValue(sid, out var ts) ? ts : 0;
        }

        // ---------- persistence ----------

        static string Clean(string s) => string.IsNullOrEmpty(s) ? "" : s.Replace('\t', ' ').Replace('\r', ' ').Replace('\n', ' ');

        public void Load()
        {
            _parentCache.Clear();
            int stepLines = 0;
            if (File.Exists(StepsPath))
            {
                foreach (var line in File.ReadLines(StepsPath))
                {
                    stepLines++;
                    var f = line.Split('\t');
                    // Exactly 12 fields and a sane timestamp; anything else is a torn or merged row.
                    if (f.Length != 12 || L(f[0]) < 1_000_000_000_000L || f[4].Length == 0) continue;
                    var s = new Step
                    {
                        Ts = L(f[0]), Sid = f[1], Cwd = f[2], Model = f[3], Key = f[4],
                        Agent = f[5] == "1", Fast = f[6] == "1",
                        In = L(f[7]), Cw5 = L(f[8]), Cw1h = L(f[9]), Cr = L(f[10]), Out = L(f[11])
                    };
                    UpsertStep(s, false);
                }
            }
            if (File.Exists(EventsPath))
            {
                foreach (var line in File.ReadLines(EventsPath))
                {
                    var f = line.Split('\t');
                    if (f.Length != 8 || L(f[0]) < 1_000_000_000_000L || f[3].Length == 0) continue;
                    var e = new Ev
                    {
                        Ts = L(f[0]), Sid = f[1], K = f[2].Length > 0 ? f[2][0] : '?', Key = f[3],
                        Add = (int)L(f[4]), Del = (int)L(f[5]), Agent = f[6] == "1", File = f[7]
                    };
                    Events[e.Key] = e;
                }
            }
            // A damaged sessions.json or state.json must not stop start-up. The bad file is kept as *.bad and all
            // transcripts are read again (steps and events are keyed, so nothing is counted twice).
            bool rescan = false;
            if (File.Exists(SessionsPath))
            {
                try
                {
                using var doc = JsonDocument.Parse(File.ReadAllText(SessionsPath));
                if (doc.RootElement.ValueKind != JsonValueKind.Object) throw new JsonException("not an object");
                foreach (var p in doc.RootElement.EnumerateObject())
                {
                    var e = p.Value;
                    if (e.ValueKind != JsonValueKind.Object) continue;
                    Sessions[p.Name] = new SessMeta
                    {
                        Sid = p.Name, Cwd = J.Str(e, "cwd"), Title = J.Str(e, "title"), Branch = J.Str(e, "branch"),
                        Entry = J.Str(e, "entry"), File = J.Str(e, "file"), First = J.Num(e, "first"), Last = J.Num(e, "last"),
                        Pcwd = J.Str(e, "pcwd"), HelperOf = J.Str(e, "helperOf"),
                        KeptFork = J.Bool(e, "keptFork"), KeptParent = J.Str(e, "keptParent"),
                        Forgotten = J.Num(e, "forgotten")
                    };
                    // Links from an older rule are found again, but not without the path of the transcript.
                    if (J.Num(e, "linkV") == LinkVersion || Sessions[p.Name].IsForgotten)
                    {
                        var sm = Sessions[p.Name];
                        sm.ForkOf = J.Str(e, "forkOf"); sm.ContOf = J.Str(e, "contOf"); sm.Born = J.Num(e, "born"); sm.LinkChecked = true;
                    }
                }
                }
                catch (Exception ex) when (ex is JsonException || ex is IOException || ex is InvalidOperationException)
                {
                    Sessions.Clear(); rescan = true; SetAside(SessionsPath);
                }
            }
            if (File.Exists(StatePath) && !rescan)
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(StatePath));
                    // Offsets from an older version: all transcripts are read once more, for what that version did not count.
                    // Nothing stored is removed, so sessions whose transcript is gone keep their counts.
                    if (J.Num(doc.RootElement, "version") >= StateVersion && J.Obj(doc.RootElement, "offsets", out var o))
                        foreach (var p in o.EnumerateObject())
                            if (p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt64(out var n)) _offsets[p.Name.StartsWith('#') ? p.Name : OffsetKey(p.Name)] = n;
                    if (_offsets.Count > 0 && !OffsetsBelong(doc.RootElement)) rescan = true;
                }
                catch (Exception ex) when (ex is JsonException || ex is IOException || ex is InvalidOperationException)
                {
                    _offsets.Clear(); SetAside(StatePath);
                }
            }
            // The first save after it does not wait: until then, each start reads everything again.
            if (rescan) { _offsets.Clear(); _sessionsDirty = true; _saveNow = true; }
            LoadForgotten();
            // Another run can have left rows that it did not flush.
            _stepsUnsynced = File.Exists(StepsPath); _eventsUnsynced = File.Exists(EventsPath);
            Changes++;
            _stepList = null; _bySid = null;
            _evList = null; _lastPrompts = null;

            // Updated steps are appended again; compact the file when duplicates pile up.
            if (stepLines > Steps.Count + Math.Max(100, Steps.Count / 20))
            {
                // Crash-safe: write a complete new file, then swap it in with one rename.
                try
                {
                    var sb = new StringBuilder();
                    foreach (var s in Steps.Values.OrderBy(s => s.Ts)) AppendStepRow(sb, s);
                    WriteAtomic(StepsPath, sb.ToString(), ".new");
                    _stepsUnsynced = false;
                    // The file is shorter now. The offsets on the disk count on its old length, and the next start would take
                    // that for lost rows.
                    if (!rescan && File.Exists(StatePath)) WriteState();
                }
                catch (Exception) { /* keep the old file; try again next start */ }
            }

            // Backfill the stable project cwd for sessions stored before it existed.
            foreach (var s in StepList)
            {
                if (s.Agent || string.IsNullOrEmpty(s.Cwd)) continue;
                if (Sessions.TryGetValue(s.Sid, out var m) && string.IsNullOrEmpty(m.Pcwd)) { m.Pcwd = s.Cwd; _sessionsDirty = true; }
            }
        }

        /// <summary>
        /// True when the offsets of state.json belong to the files next to it. The offsets say which lines are in those files
        /// already. When a file has lost what the offsets count on, the lines behind them would never be read again. So the
        /// offsets are dropped then, and all transcripts are read again: steps and events are keyed, so nothing counts twice.
        /// Not together: sessions.json is missing (set aside as damaged, or deleted), or a row file is shorter than it was when
        /// the offsets were written (deleted, or the rows did not reach the disk before a power cut).
        /// </summary>
        bool OffsetsBelong(JsonElement state)
        {
            // Persist writes sessions.json before every state.json.
            if (!File.Exists(SessionsPath)) return false;
            // A file of an older version does not say how long the row files were.
            if (!J.Obj(state, "rows", out var rows)) return true;
            return LengthOf(StepsPath) >= J.Num(rows, "steps") && LengthOf(EventsPath) >= J.Num(rows, "events");
        }

        readonly Dictionary<string, string> _offsetKeys = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        /// <summary>The name of a transcript in state.json: a hash, because its folder names the project. (An older version saved the path.)</summary>
        string OffsetKey(string path)
        {
            if (!_offsetKeys.TryGetValue(path, out var key))
                _offsetKeys[path] = key = "#" + Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(path.ToLowerInvariant()))).Substring(0, 32);
            return key;
        }

        static long LengthOf(string path)
        {
            var fi = new FileInfo(path);
            return fi.Exists ? fi.Length : 0;
        }

        /// <summary>
        /// The cwd used for project attribution: the session's first main cwd, so a `cd` mid-session does not split it.
        /// Exception: a session moved to another folder. Claude Code then files the transcript under the project
        /// folder of the new cwd, so when the transcript folder matches the current cwd, the current cwd wins.
        /// </summary>
        public string ProjCwd(string sid, string fallback)
        {
            if (sid == null || !Sessions.TryGetValue(sid, out var m)) return fallback;
            if (string.IsNullOrEmpty(m.Pcwd)) return fallback;
            if (string.IsNullOrEmpty(m.Cwd) || m.File == null || string.Equals(m.Cwd, m.Pcwd, StringComparison.OrdinalIgnoreCase)) return m.Pcwd;
            string key = m.Cwd + "|" + m.File + "|" + m.Pcwd;
            if (m.ProjCacheKey != key)
            {
                string dir = Path.GetFileName(Path.GetDirectoryName(m.File) ?? "");
                m.ProjCacheVal = m.Pcwd;
                // The current cwd or a parent of it (moved, then cd into a subfolder) owns the transcript folder.
                for (var c = m.Cwd; !string.IsNullOrEmpty(c); c = Path.GetDirectoryName(c))
                {
                    if (string.Equals(dir, EncodeProjectDir(c.TrimEnd('\\', '/')), StringComparison.OrdinalIgnoreCase)) { m.ProjCacheVal = c; break; }
                    if (string.Equals(c, m.Pcwd, StringComparison.OrdinalIgnoreCase)) break;
                }
                m.ProjCacheKey = key;
            }
            return m.ProjCacheVal;
        }

        /// <summary>Claude Code's project folder name for a cwd: every character that is not a letter or digit becomes '-'.</summary>
        public static string EncodeProjectDir(string cwd)
        {
            var chars = cwd.ToCharArray();
            for (int i = 0; i < chars.Length; i++) if (!(chars[i] < 128 && char.IsLetterOrDigit(chars[i]))) chars[i] = '-';
            return new string(chars);
        }

        static long L(string s) => long.TryParse(s, NumberStyles.Integer, CultureInfo.InvariantCulture, out var n) ? n : 0;

        static void AppendStepRow(StringBuilder sb, Step s) =>
            sb.Append(s.Ts).Append('\t').Append(Clean(s.Sid)).Append('\t').Append(Clean(s.Cwd)).Append('\t').Append(Clean(s.Model)).Append('\t')
              .Append(Clean(s.Key)).Append('\t').Append(s.Agent ? "1" : "0").Append('\t').Append(s.Fast ? "1" : "0").Append('\t')
              .Append(s.In).Append('\t').Append(s.Cw5).Append('\t').Append(s.Cw1h).Append('\t').Append(s.Cr).Append('\t').Append(s.Out).Append('\n');

        static void AppendEventRow(StringBuilder sb, Ev e) =>
            sb.Append(e.Ts).Append('\t').Append(Clean(e.Sid)).Append('\t').Append(e.K).Append('\t').Append(Clean(e.Key)).Append('\t')
              .Append(e.Add).Append('\t').Append(e.Del).Append('\t').Append(e.Agent ? "1" : "0").Append('\t').Append(Clean(e.File)).Append('\n');

        /// <summary>Writes what waits in memory: for a stop of the dashboard.</summary>
        public void Flush()
        {
            if (_newSteps.Count > 0 || _newEvents.Count > 0 || _rewriteSteps || _rewriteEvents || _dropCopies || _sessionsDirty || _sessionsUnsaved || _stateUnsaved) Persist(true);
        }

        /// <summary>Writes what waits when its time has come, also when no scan runs. Call under the store lock.</summary>
        public void FlushIfDue()
        {
            // Rows wait only after an append that failed (the file was locked): no scan may come to try it again.
            bool rows = _newSteps.Count > 0 || _newEvents.Count > 0 || _rewriteSteps || _rewriteEvents;
            if ((rows || _sessionsDirty || _sessionsUnsaved || _stateUnsaved) && SaveDue(_lastSave, Environment.TickCount64, SaveEveryMs)) Persist();
        }

        void Persist(bool now = false)
        {
            DropOldCopies();
            // Text was removed from old rows: the whole file is written again, without them.
            if (_rewriteSteps)
            {
                var all = new StringBuilder();
                foreach (var s in Steps.Values.OrderBy(s => s.Ts)) AppendStepRow(all, s);
                WriteAtomic(StepsPath, all.ToString(), ".new");
                _newSteps.Clear(); _stepsUnsynced = false; _rewriteSteps = false; _saveNow = true;
            }
            if (_rewriteEvents)
            {
                var all = new StringBuilder();
                foreach (var e in Events.Values.OrderBy(e => e.Ts)) AppendEventRow(all, e);
                WriteAtomic(EventsPath, all.ToString(), ".new");
                _newEvents.Clear(); _eventsUnsynced = false; _rewriteEvents = false; _saveNow = true;
            }
            if (_newSteps.Count > 0)
            {
                var sb = new StringBuilder();
                foreach (var s in _newSteps) AppendStepRow(sb, s);
                _stepsUnsynced = true;
                AppendRows(StepsPath, sb.ToString());
                _newSteps.Clear();
            }
            if (_newEvents.Count > 0)
            {
                var sb = new StringBuilder();
                foreach (var e in _newEvents) AppendEventRow(sb, e);
                _eventsUnsynced = true;
                AppendRows(EventsPath, sb.ToString());
                _newEvents.Clear();
            }
            // The rows above are in the files at once, so a crash of the dashboard loses none. The two files below are written
            // whole and flushed, so they may wait.
            _sessionsUnsaved |= _sessionsDirty; _sessionsDirty = false; _stateUnsaved = true;
            if (!now && !_saveNow && !SaveDue(_lastSave, Environment.TickCount64, SaveEveryMs)) return;
            // First the rows, to the disk: after a power cut, an offset must not say that lines are read whose rows are lost.
            if (_stepsUnsynced) { Sync(StepsPath); _stepsUnsynced = false; }
            if (_eventsUnsynced) { Sync(EventsPath); _eventsUnsynced = false; }
            // Also when it is missing: Load takes offsets without a sessions file for damage.
            if (_sessionsUnsaved || !File.Exists(SessionsPath))
            {
                var dict = Sessions.ToDictionary(kv => kv.Key, kv => new
                {
                    cwd = kv.Value.Cwd, title = kv.Value.Title, branch = kv.Value.Branch, entry = kv.Value.Entry,
                    file = kv.Value.File, first = kv.Value.First, last = kv.Value.Last, pcwd = kv.Value.Pcwd,
                    forkOf = kv.Value.ForkOf, contOf = kv.Value.ContOf, born = kv.Value.Born, linkV = kv.Value.LinkChecked ? LinkVersion : 0,
                    helperOf = kv.Value.HelperOf, keptFork = kv.Value.KeptFork, keptParent = kv.Value.KeptParent,
                    forgotten = kv.Value.Forgotten
                });
                WriteAtomic(SessionsPath, JsonSerializer.Serialize(dict));
                DiskLog?.Add("sessions.json");
                _sessionsUnsaved = false;
            }
            // After the sessions: an offset on the disk never runs ahead of what the sessions file knows.
            WriteState();
            _stateUnsaved = false; _saveNow = false;
            _lastSave = Environment.TickCount64;
        }

        /// <summary>The offsets, and how long the row files are now: see OffsetsBelong.</summary>
        void WriteState()
        {
            WriteAtomic(StatePath, JsonSerializer.Serialize(new
            {
                version = StateVersion, offsets = _offsets, rows = new { steps = LengthOf(StepsPath), events = LengthOf(EventsPath) }
            }));
            DiskLog?.Add("state.json");
        }

        /// <summary>Flushes a file to the disk. Windows flushes the file, not the handle, so this covers the rows of earlier appends.</summary>
        void Sync(string path)
        {
            if (!File.Exists(path)) return;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.Read)) fs.Flush(true);
            DiskLog?.Add("sync " + Path.GetFileName(path));
        }

        /// <summary>Bump when the ingest counts something new in lines it has already read. Steps and events are keyed, so a second
        /// read only adds what is missing. Version 2: notebook edits, and edits without a patch. Version 3: edits of subagents, prompts
        /// typed while Claude worked, and the session of copied subagent transcripts. Version 4: the length of prompts.</summary>
        public const int StateVersion = 4;

        /// <summary>Appends rows; if a crash left a torn last row (no newline), starts on a fresh line.</summary>
        static void AppendRows(string path, string rows)
        {
            using var fs = new FileStream(path, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.Read);
            if (fs.Length > 0)
            {
                fs.Seek(-1, SeekOrigin.End);
                if (fs.ReadByte() != '\n') fs.WriteByte((byte)'\n');
            }
            fs.Seek(0, SeekOrigin.End);
            var bytes = new UTF8Encoding(false).GetBytes(rows);
            fs.Write(bytes, 0, bytes.Length);
        }

        internal static void WriteAtomic(string path, string text, string tmpSuffix = ".tmp")
        {
            var tmp = path + tmpSuffix;
            var bytes = new UTF8Encoding(false).GetBytes(text);
            using (var fs = new FileStream(tmp, FileMode.Create, FileAccess.Write, FileShare.None))
            {
                fs.Write(bytes, 0, bytes.Length);
                fs.Flush(true); // on disk before the rename, so a power loss leaves the old or the new file
            }
            File.Move(tmp, path, true);
        }

        static void SetAside(string path)
        {
            try { File.Move(path, path + ".bad", true); } catch (Exception) { }
        }

        // ---------- ingest ----------

        bool UpsertStep(Step s, bool track)
        {
            if (Steps.TryGetValue(s.Key, out var old))
            {
                // A line that two transcripts hold (see Owns). In the file, the last row of a step names its session.
                bool moved = old.Sid != s.Sid && (track ? Owns(s.Sid, s.Agent, s.Folder, old.Sid, old.Agent) : s.Out >= old.Out);
                if (moved)
                {
                    old.Sid = s.Sid; old.Agent = s.Agent;
                    if (old.Cwd != s.Cwd)
                    {
                        old.Cwd = s.Cwd;
                        _stepCwds.Clear(); _stepCwdsSeen.Clear();
                        foreach (var x in Steps.Values) if (_stepCwdsSeen.Add(x.Cwd)) _stepCwds.Add(x.Cwd);
                    }
                    if (old.Ts != s.Ts) { old.Ts = s.Ts; _stepList = null; }
                    _bySid = null;   // the lists and totals of both sessions
                }
                // Claude Code writes one entry per content block with the same usage;
                // keep the most complete one (highest output count).
                if (old.Out >= s.Out)
                {
                    if (moved && track) _newSteps.Add(old);
                    return moved;
                }
                old.Out = s.Out; old.In = s.In; old.Cw5 = s.Cw5; old.Cw1h = s.Cw1h; old.Cr = s.Cr;
                if (track) _newSteps.Add(old);
                // The step that is there keeps its session and its time, so only the totals are wrong now.
                if (_bySid != null && _bySid.TryGetValue(old.Sid, out var changed)) changed.Totals = null;
                return true;
            }
            Steps[s.Key] = s;
            if (track) _newSteps.Add(s);
            if (_stepCwdsSeen.Add(s.Cwd)) _stepCwds.Add(s.Cwd);
            if (_stepList != null)
            {
                if (_stepList.Count > 0 && s.Ts < _stepList[_stepList.Count - 1].Ts && ++_lateRows > LateRowsMax) { _stepList = null; _bySid = null; return true; }
                InsertByTime(_stepList, s, StepTs);
                if (_bySid != null)
                {
                    var own = SessionOf(s.Sid);
                    InsertByTime(own.Steps, s, StepTs);
                    own.Totals = null;
                }
            }
            return true;
        }

        void AddEvent(Ev e)
        {
            if (string.IsNullOrEmpty(e.Key)) return;
            if (Events.TryGetValue(e.Key, out var old))
            {
                bool moved = old.Sid != e.Sid && Owns(e.Sid, e.Agent, e.Folder, old.Sid, old.Agent);
                bool measured = e.K == 'p' && old.K == 'p' && e.Del > old.Del;   // a row from before version 4 of the state has no length
                if (!moved && !measured) return;
                // In the file, the last row of an event counts.
                if (measured) { old.Add = e.Add; old.Del = e.Del; }
                if (moved)
                {
                    old.Sid = e.Sid;
                    if (old.Ts != e.Ts) { old.Ts = e.Ts; _evList = null; }
                    _lastPrompts = null;
                }
                _newEvents.Add(old);
                return;
            }
            Events[e.Key] = e;
            _newEvents.Add(e);
            if (_evList == null) return;
            if (_evList.Count > 0 && e.Ts < _evList[_evList.Count - 1].Ts && ++_lateRows > LateRowsMax) { _evList = null; _lastPrompts = null; return; }
            InsertByTime(_evList, e, EvTs);
            if (_lastPrompts != null && e.K == 'p' && (!_lastPrompts.TryGetValue(e.Sid, out var last) || last < e.Ts)) _lastPrompts[e.Sid] = e.Ts;
        }

        /// <summary>
        /// The owner of a line that two transcripts hold: a continued chat repeats the last messages of the old transcript
        /// under its own id. The session whose transcript file was created first owns the step or the event, because the
        /// line was written there. So the owner does not depend on which file is read first. True when the session of a line
        /// read now takes the row from the session that has it. The row stays where it is when a time is not known (a
        /// transcript is gone, or a session has no transcript with its own name). folder: the session folder of a subagent
        /// transcript, else null. Version 1.4.0 and older gave its lines to that folder, also when they name another session.
        /// </summary>
        bool Owns(string sid, bool agent, string folder, string oldSid, bool oldAgent)
        {
            if (agent != oldAgent) return false;
            if (folder != null && string.Equals(oldSid, folder, StringComparison.OrdinalIgnoreCase)) return true;
            long mine = CreatedOf(sid), other = CreatedOf(oldSid);
            if (mine == 0 || other == 0) return false;
            return mine < other || (mine == other && string.CompareOrdinal(sid, oldSid) < 0);
        }

        /// <summary>The main transcripts of the last full scan, by session id: the owner of a line must not depend on which file is read first.</summary>
        readonly Dictionary<string, string> _transcripts = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// The main transcript with the session's own name, also when it is not read yet. Null when there is none. A fork gets
        /// copies of the subagent transcripts of its source, and their lines still name the source: that session made them. A
        /// line that names no session with a transcript belongs to the session whose folder the file is in.
        /// </summary>
        string TranscriptOf(string sid)
        {
            if (string.IsNullOrEmpty(sid)) return null;
            if (Sessions.TryGetValue(sid, out var m) && m.File != null && string.Equals(Path.GetFileNameWithoutExtension(m.File), sid, StringComparison.OrdinalIgnoreCase)) return m.File;
            return _transcripts.TryGetValue(sid, out var f) ? f : null;
        }

        static readonly string SubagentsPart = Path.DirectorySeparatorChar + "subagents" + Path.DirectorySeparatorChar;
        static bool IsSubagentFile(string path) => path.Contains(SubagentsPart, StringComparison.OrdinalIgnoreCase);

        /// <summary>Open edit calls of each subagent transcript, until their result is read: only the paths and the counts, no text.</summary>
        readonly Dictionary<string, EditCalls> _editCalls = new Dictionary<string, EditCalls>(StringComparer.OrdinalIgnoreCase);

        EditCalls CallsOf(string path)
        {
            if (!_editCalls.TryGetValue(path, out var c)) _editCalls[path] = c = new EditCalls(false);
            return c;
        }

        /// <summary>Creation time of transcripts, for one scan.</summary>
        readonly Dictionary<string, long> _created = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);

        long CreatedOf(string sid)
        {
            var file = TranscriptOf(sid);
            if (file == null) return 0;
            if (_created.TryGetValue(file, out var t)) return t;
            try { var fi = new FileInfo(file); t = fi.Exists ? fi.CreationTimeUtc.Ticks : 0; }
            catch (Exception) { t = 0; }
            return _created[file] = t;
        }

        /// <summary>True for a junction or a symbolic link, and for a path that cannot be checked. No scan reads through one: it can lead out of the projects folder.</summary>
        internal static bool IsLink(string path)
        {
            try { return (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0; }
            catch (Exception) { return true; }
        }

        /// <summary>The folder with the subagent transcripts of a main transcript (file\..\sid\subagents), or null when there is none or a link leads to it.</summary>
        internal static string SubagentDir(string mainFile, string sid)
        {
            var own = Path.Combine(Path.GetDirectoryName(mainFile) ?? "", sid);
            var sub = Path.Combine(own, "subagents");
            return Directory.Exists(sub) && !IsLink(own) && !IsLink(sub) ? sub : null;
        }

        /// <summary>The subagent folders of a session: its own, then those that Claude Code moved aside (sid.superseded-id). sid: a plain name, no path.</summary>
        internal static IEnumerable<string> SubagentDirs(string mainFile, string sid)
        {
            var own = SubagentDir(mainFile, sid);
            if (own != null) yield return own;
            foreach (var d in Directory.EnumerateDirectories(Path.GetDirectoryName(mainFile) ?? "", sid + Aside + "*").OrderBy(d => d, StringComparer.OrdinalIgnoreCase))
                if (SubagentDir(mainFile, Path.GetFileName(d)) is string sub) yield return sub;
        }
        const string Aside = ".superseded-";

        /// <summary>Reads new transcript lines since the last scan. Returns the number of new records.</summary>
        public int Scan(Action<string> progress = null) => Scan(progress, false);

        /// <summary>Sessions with a transcript that could not be read since the last full scan: they can have newer use than the
        /// store knows. Null when that scan found no transcripts folder or could not list it.</summary>
        public HashSet<string> Unread { get; private set; }

        /// <summary>
        /// A scan of only the transcripts that grew in the last HotMinutes. A full scan asks Windows for every transcript, and
        /// that takes time with thousands of them. So the server does a full scan now and then, and this one in between: a
        /// session that works is followed closely, and one that starts or wakes up is found by the next full scan.
        /// </summary>
        public int ScanHot() => Scan(null, true);

        int Scan(Action<string> progress, bool hotOnly)
        {
            if (!hotOnly) Unread = null;
            if (!Directory.Exists(ProjectsDir)) return 0;
            int before = _newSteps.Count + _newEvents.Count, added = 0;
            long tick = Environment.TickCount64;
            _created.Clear();
            foreach (var old in _hot.Where(kv => tick - kv.Value > HotMinutes * 60_000L).Select(kv => kv.Key).ToList()) _hot.Remove(old);
            List<string> files;
            if (hotOnly)
            {
                files = _hot.Keys.ToList();
                // A session that works starts subagents, and each one writes a transcript of its own, next to the main one.
                foreach (var main in _hot.Keys.ToList())
                {
                    try
                    {
                        if (!main.EndsWith(".jsonl", StringComparison.OrdinalIgnoreCase)) continue;
                        // As the full scan: not through a link, and no file that is one.
                        var sub = SubagentDir(main, Path.GetFileNameWithoutExtension(main));
                        if (sub == null) continue;
                        var top = new EnumerationOptions { IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };
                        foreach (var f in Directory.EnumerateFiles(sub, "*.jsonl", top)) if (!_hot.ContainsKey(f)) files.Add(f);
                    }
                    catch (Exception) { /* removed just now: the full scan looks again */ }
                }
            }
            else
            {
                try
                {
                    var opts = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };
                    files = Directory.EnumerateFiles(ProjectsDir, "*.jsonl", opts).ToList();
                }
                catch (Exception) { return 0; } // folder removed mid-enumeration (cleanup); try again next scan
            }
            if (!hotOnly)
            {
                Unread = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                _transcripts.Clear();
                foreach (var f in files) if (!IsSubagentFile(f)) _transcripts[Path.GetFileNameWithoutExtension(f)] = f;
            }
            int i = 0;
            bool anyRead = false;
            var hiddenDir = HiddenProjectDir;
            // Calls whose result never came. Their transcripts no longer grow.
            if (!hotOnly) foreach (var old in _editCalls.Keys.Where(k => !_hot.ContainsKey(k)).ToList()) _editCalls.Remove(old);
            foreach (var path in files)
            {
                i++;
                if (hiddenDir != null && path.StartsWith(hiddenDir, StringComparison.OrdinalIgnoreCase)) continue;
                try
                {
                    var fi = new FileInfo(path);
                    if (!fi.Exists) continue;
                    var offKey = OffsetKey(path);
                    _offsets.TryGetValue(offKey, out var off);
                    _readOn = off > 0; _usedAgain.Clear();
                    if (fi.Length < off)
                    {
                        // File was rewritten shorter: forget the old offset now, even if no complete line exists yet.
                        // The save does not wait: after a crash, the old offset would skip lines once the file is longer than it.
                        off = 0;
                        _offsets[offKey] = 0; _readOn = false;
                        anyRead = true; _saveNow = true;
                    }
                    if (fi.Length == off) continue;
                    progress?.Invoke($"[{i}/{files.Count}] {Path.GetFileName(Path.GetDirectoryName(path))}");
                    long newOff = off;
                    // Read in chunks so a huge transcript never needs one giant buffer.
                    for (int guard = 0; guard < 10_000; guard++)
                    {
                        long next = ReadFrom(path, newOff);
                        if (next == newOff) break;
                        newOff = next;
                    }
                    if (newOff != off)
                    {
                        _offsets[offKey] = newOff; anyRead = true;
                        // Not the old transcripts that a first start or a rebuild reads.
                        if (DateTime.UtcNow - fi.LastWriteTimeUtc < TimeSpan.FromMinutes(HotMinutes)) _hot[path] = tick;
                    }
                }
                catch (Exception)
                {
                    // deleted, locked or unreadable: skip this round
                    int sub = path.IndexOf(SubagentsPart, StringComparison.OrdinalIgnoreCase);
                    Unread?.Add(sub >= 0 ? Path.GetFileName(path.Substring(0, sub)) : Path.GetFileNameWithoutExtension(path));
                }
            }
            // Rows are counted too: a transcript that failed half way added some without a new offset.
            if (anyRead || _sessionsDirty || _newSteps.Count + _newEvents.Count != before) Changes++;
            // Nothing grew: the links and names are as the last scan left them, unless that scan ran out of time for them.
            if (hotOnly && !anyRead && !_sessionsDirty && !_linksPending && !_namesPending)
            {
                if (_stateUnsaved && SaveDue(_lastSave, tick, SaveEveryMs)) { try { Persist(); } catch (Exception) { /* retried next scan */ } }
                return 0;
            }
            StripNewRows();
            if (LinkSessions() | NameUntitled(hotOnly)) Changes++;   // the links are cheap once every session is checked
            if (anyRead || _sessionsDirty) _parentCache.Clear();   // titles, times or links may have changed
            added = _newSteps.Count + _newEvents.Count - before;
            if (added > 0 || _rewriteSteps || _rewriteEvents || _dropCopies || _sessionsDirty || anyRead || (_stateUnsaved && SaveDue(_lastSave, tick, SaveEveryMs)))
            {
                try { Persist(); } catch (Exception) { /* store file locked (AV/indexer); retried next scan */ }
            }
            return added;
        }

        // ---------- excluded sessions ----------
        // Sessions that do not count towards this account's plan, for example because they were billed to an API key. Nothing in
        // a transcript says so, so the user lists their ids in a file (Cfg.ExcludedSessionsPath).

        HashSet<string> _excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        (string path, long length, DateTime mtime) _excludedKey;

        /// <summary>False when the list could not be read, so an empty list says nothing.</summary>
        public bool ExcludedKnown { get; private set; }

        /// <summary>Ids of the excluded sessions. Read again when the file changes.</summary>
        public HashSet<string> ExcludedSids()
        {
            try
            {
                var fi = string.IsNullOrEmpty(Cfg.ExcludedSessionsPath) ? null : new FileInfo(Cfg.ExcludedSessionsPath);
                if (fi == null || !fi.Exists)
                {
                    if (_excluded.Count > 0) _excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    _excludedKey = default;
                    ExcludedKnown = fi == null;   // a file that is missing can be on a drive that is not there yet
                    return _excluded;
                }
                var key = (fi.FullName, fi.Length, fi.LastWriteTimeUtc);
                if (key == _excludedKey) return _excluded;
                _excluded = new HashSet<string>(ReadLinesShared(fi.FullName).Select(l => l.Trim()).Where(l => l.Length > 0), StringComparer.OrdinalIgnoreCase);
                _excludedKey = key;
                ExcludedKnown = true;
            }
            catch (Exception) { /* locked or being written: keep the last list, try again next time */ }
            return _excluded;
        }

        public bool IsExcluded(string sid) => sid != null && ExcludedSids().Contains(sid);

        /// <summary>Time for names per scan, as for the links. Settable for tests.</summary>
        public static int NameBudgetMs = 300;
        const int PromptNameMax = 80;
        // Heading marks and a one-word label at the start of a prompt ("# Goal: …") say nothing about the session.
        static readonly Regex PromptHeading = new Regex(@"^(#+\s*)?([A-Za-z]{2,}\s*:(\s+|$))?", RegexOptions.CultureInvariant);

        /// <summary>Names untitled sessions (not every kind of run gets a title, for example "claude -p") from the first line of their first prompt.
        /// No name when feedShowText is off, or while there is no prompt yet (looked for again when the file has grown).
        /// A transcript that is gone is looked for again by the full scans only: there can be thousands.
        /// Returns true when a session got a name.</summary>
        bool NameUntitled(bool hotOnly)
        {
            if (!Cfg.FeedShowText) return false;
            bool changed = false;
            System.Diagnostics.Stopwatch sw = null;   // starts after the first read, so every scan names at least one
            _namesPending = false;
            foreach (var m in Sessions.Values)
            {
                if (m.File == null || m.Forgotten > 0 || m.AutoName != null || !string.IsNullOrEmpty(m.Title) || (hotOnly && m.AutoNameGone)) continue;
                try
                {
                    var fi = new FileInfo(m.File);
                    m.AutoNameGone = !fi.Exists;
                    if (m.AutoNameGone || fi.Length == m.AutoNameLength) continue;
                    if (sw != null && sw.ElapsedMilliseconds >= NameBudgetMs) { _namesPending = true; break; }   // the rest next scan
                    long length = fi.Length;
                    var name = FirstPromptLine(m.File);
                    sw ??= System.Diagnostics.Stopwatch.StartNew();
                    if (name == Analytics.UncheckedText) continue;   // a busy moment: try again next time
                    m.AutoName = name;
                    m.AutoNameLength = length;
                    changed |= name != null;
                }
                catch (Exception) { /* unreadable now: try again next scan */ }
            }
            return changed;
        }

        static string FirstPromptLine(string path)
        {
            foreach (var line in ReadLinesShared(path).Take(200))
            {
                if (!line.Contains("\"type\":\"user\"")) continue;
                string text;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    if (J.Str(doc.RootElement, "type") != "user" || J.Bool(doc.RootElement, "isMeta") || J.Bool(doc.RootElement, "isCompactSummary") || !J.Obj(doc.RootElement, "message", out var msg)) continue;
                    text = PromptText(msg);
                }
                catch (JsonException) { continue; }
                if (text == null) continue;
                // Redact before the cut: half a key would no longer look like one.
                foreach (var part in Analytics.Redact(text).Split('\n'))
                {
                    var t = PromptHeading.Replace(part.Trim(), "", 1).Trim();
                    if (t.Length > 0) return t.Length <= PromptNameMax ? t : t.Substring(0, PromptNameMax).TrimEnd() + "…";
                }
            }
            return null;
        }

        // ---------- forgotten sessions ----------

        /// <summary>Stands for the project of the sessions that the user forgot. No real folder: those are full paths.</summary>
        public const string ForgottenProject = "Forgotten sessions";
        /// <summary>Starts what stands for the name of a file or a project folder. No path starts with it.</summary>
        const string NoName = "?";
        public static bool IsForgottenFile(string file) => file != null && file.StartsWith(NoName, StringComparison.Ordinal);
        /// <summary>Text was removed from rows that are in the file: Persist writes the whole file again.</summary>
        bool _rewriteSteps, _rewriteEvents;

        /// <summary>Claude Code's own tools. Any other name comes from a connected server, and can say what a session was about.</summary>
        static readonly HashSet<string> OwnTools = new HashSet<string>
        {
            "Agent", "AskUserQuestion", "Bash", "BashOutput", "Edit", "EnterPlanMode", "ExitPlanMode", "Glob", "Grep", "KillBash", "KillShell", "LS", "Monitor",
            "MultiEdit", "NotebookEdit", "NotebookRead", "PowerShell", "Read", "SendMessage", "Skill", "SlashCommand", "Task", "TaskCreate", "TaskGet", "TaskList",
            "TaskOutput", "TaskStop", "TaskUpdate", "TodoRead", "TodoWrite", "ToolSearch", "WebFetch", "WebSearch", "Write", "tool"
        };
        const string OtherTool = "Other tool";

        /// <summary>
        /// Removes the text of sessions from the store, and keeps their counts: the title, the branch, the project folder, the path of the
        /// transcript, and the names of the edited files and of the tools that are not Claude Code's own.
        /// What stays are ids, times, models and numbers. at: what the transcripts say up to this time stays out, also when all
        /// of them are read again; a session that is used after it is a normal one again. There is no way back.
        /// </summary>
        public void Forget(IEnumerable<string> sids, long at)
        {
            var list = sids.Distinct().Where(Sessions.ContainsKey).Select(x => Sessions[x])
                .Where(m => !m.IsForgotten).ToList();
            if (list.Count == 0)
            {
                // The last try can have failed half way.
                Flush(); CheckCopies();
                return;
            }
            KeepTitleLinks(new HashSet<string>(list.Select(m => m.Sid)));
            var before = list.Select(m => (m, m.Forgotten)).ToList();
            foreach (var m in list) m.Forgotten = Math.Max(at, m.Last);
            // This list first: after a crash behind it, the next start removes the text (LoadForgotten).
            try { WriteForgotten(); }
            catch (Exception)
            {
                foreach (var (m, was) in before) m.Forgotten = was;
                throw;
            }
            StripAll(new HashSet<string>(list.Select(m => m.Sid)));
            _sessionsDirty = true; _saveNow = true;
            _parentCache.Clear();
            Changes++;
            // Always whole files: a row that was replaced by a newer one is still in them.
            _dropCopies = _rewriteSteps = _rewriteEvents = true;
            Persist(true);
            CheckCopies();
        }

        /// <summary>The next save tries again, but the answer must not say that all is gone.</summary>
        void CheckCopies() { if (_dropCopies) throw new IOException("An old copy of the data cannot be deleted now"); }

        /// <summary>Copies of damaged files, and what a crash left of a save, can hold the text too.</summary>
        bool _dropCopies;
        void DropOldCopies()
        {
            if (!_dropCopies) return;
            long until = Sessions.Values.Max(m => (long?)m.Forgotten) ?? 0;
            bool all = true;
            foreach (var file in new[] { SessionsPath + ".bad", SessionsPath + ".tmp", StatePath + ".bad", StatePath + ".tmp", StepsPath + ".old", StepsPath + ".new", EventsPath + ".new" })
                // A file that was written later has none of it.
                try { if (File.Exists(file) && new DateTimeOffset(File.GetLastWriteTimeUtc(file)).ToUnixTimeMilliseconds() <= until) File.Delete(file); }
                catch (Exception) { all = false; }
            _dropCopies = !all;
        }

        /// <summary>Checks the links that the scans had no time for yet, so a card is forgotten with all its parts.</summary>
        public void FinishLinks() { if (_linksPending && LinkSessions(true)) { _parentCache.Clear(); _sessionsDirty = true; Changes++; } }
        public bool LinksPending => _linksPending;

        /// <summary>Sessions with rows but no entry, because sessions.json was lost after their transcript was deleted. They get one, so they can be forgotten.</summary>
        public void AddLostSessions()
        {
            foreach (var x in Steps.Values.Select(s => (s.Sid, s.Ts, s.Cwd)).Concat(Events.Values.Select(e => (e.Sid, e.Ts, Cwd: (string)null))).Where(x => !Sessions.TryGetValue(x.Sid, out var m) || m.Last == 0)
                         .GroupBy(x => x.Sid).ToList())
            {
                var cwd = x.Where(r => !string.IsNullOrEmpty(r.Cwd)).OrderBy(r => r.Ts).Select(r => r.Cwd).FirstOrDefault();
                // An entry without times comes from the list of the forgotten ones.
                var m = Meta(x.Key);
                m.First = x.Min(r => r.Ts); m.Last = x.Max(r => r.Ts); m.Cwd ??= cwd; m.Pcwd ??= cwd;
                _sessionsDirty = true;
            }
        }

        /// <summary>The "(fork)" links are found by title. Before a title goes, its session and the forks of it keep the link itself.</summary>
        void KeepTitleLinks(HashSet<string> sids)
        {
            _parentCache.Clear();
            foreach (var m in Sessions.Values)
            {
                if (!IsForkTitle(m.Title)) continue;
                var parent = ParentOf(m.Sid);
                if (sids.Contains(m.Sid)) m.KeptFork = true;
                else if (parent.sid == null || !sids.Contains(parent.sid)) continue;
                if (parent.sid != null && parent.sid != m.ForkOf && parent.sid != m.ContOf) m.KeptParent = parent.sid;
            }
        }

        static bool IsForkTitle(string title) => title != null && title.EndsWith(ForkSuffix, StringComparison.Ordinal) && title.Length > ForkSuffix.Length;

        void WriteForgotten() => WriteAtomic(ForgottenPath, JsonSerializer.Serialize(new
        {
            sessions = Sessions.Values.Where(m => m.Forgotten > 0 || m.KeptFork || m.KeptParent != null).ToDictionary(m => m.Sid, m => new
            {
                until = m.Forgotten,
                // Without the path of the transcript, these are not found again.
                forkOf = m.ForkOf, contOf = m.ContOf, born = m.Born, helperOf = m.HelperOf, keptFork = m.KeptFork, keptParent = m.KeptParent
            })
        }));

        /// <summary>Reads which sessions are forgotten. The list is in a file of its own, so it still holds when sessions.json is lost
        /// and all transcripts are read again. Text that a crash left behind is removed here.</summary>
        void LoadForgotten()
        {
            if (File.Exists(ForgottenPath))
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(ForgottenPath));
                    if (!J.Obj(doc.RootElement, "sessions", out var all)) throw new JsonException("no sessions");
                    foreach (var p in all.EnumerateObject())
                    {
                        // 0: not forgotten, but a fork of one that is.
                        long until = J.Num(p.Value, "until");
                        if (!Sessions.TryGetValue(p.Name, out var m))
                            Sessions[p.Name] = m = new SessMeta
                            {
                                Sid = p.Name, ForkOf = J.Str(p.Value, "forkOf"), ContOf = J.Str(p.Value, "contOf"), Born = J.Num(p.Value, "born"),
                                HelperOf = J.Str(p.Value, "helperOf"),
                                LinkChecked = until > 0
                            };
                        m.KeptFork |= J.Bool(p.Value, "keptFork"); m.KeptParent ??= J.Str(p.Value, "keptParent");
                        // A crash came before the rest was saved.
                        if (until > m.Forgotten) _rewriteSteps = _rewriteEvents = _sessionsDirty = true;
                        m.Forgotten = Math.Max(m.Forgotten, until);
                    }
                }
                catch (Exception ex) when (ex is JsonException || ex is InvalidOperationException) { SetAside(ForgottenPath); }
            }
            if (!Sessions.Values.Any(m => m.Forgotten > 0)) return;
            // sessions.json has the same times: a list that is lost is written again.
            if (!File.Exists(ForgottenPath)) try { WriteForgotten(); } catch (Exception) { /* the next start tries again */ }
            _dropCopies = true;
            StripAll(null);
        }

        /// <summary>Removes the text of the forgotten sessions from everything in memory. sids: only of these; null: of all.</summary>
        void StripAll(HashSet<string> sids)
        {
            foreach (var m in Sessions.Values)
            {
                if (!m.IsForgotten || (sids != null && !sids.Contains(m.Sid))) continue;
                if (m.Title != null || m.Branch != null) { m.Title = m.Branch = null; _sessionsDirty = true; }
                m.AutoName = null;
                if (m.File == null && m.Cwd == ForgottenProject && m.Pcwd == ForgottenProject) continue;
                m.File = null; m.Cwd = m.Pcwd = ForgottenProject; m.ProjCacheKey = m.ProjCacheVal = null;
                _sessionsDirty = true;
            }
            _rewriteSteps |= Strip(Steps.Values);
            _rewriteEvents |= Strip(Events.Values);
        }

        /// <summary>The same for the rows of this scan: a transcript that is read again has the text again.</summary>
        void StripNewRows()
        {
            if (_newSteps.Count > 0) Strip(_newSteps);
            if (_newEvents.Count > 0) Strip(_newEvents);
        }

        bool Strip(ICollection<Step> steps)
        {
            bool changed = false;
            foreach (var s in steps)
            {
                if (s.Cwd == ForgottenProject || !Sessions.TryGetValue(s.Sid, out var m) || s.Ts > m.Forgotten) continue;
                s.Cwd = ForgottenProject; changed = true;
            }
            if (!changed) return false;
            _stepCwds.Clear(); _stepCwdsSeen.Clear();
            foreach (var x in Steps.Values) if (_stepCwdsSeen.Add(x.Cwd)) _stepCwds.Add(x.Cwd);
            _labels = null;
            return true;
        }

        bool Strip(ICollection<Ev> events)
        {
            bool changed = false;
            // A random name per file and session, so the number of edited files stays right.
            var names = new Dictionary<(string, string), string>();
            foreach (var e in events)
            {
                if (string.IsNullOrEmpty(e.File) || (e.K != 'e' && e.K != 't')) continue;
                if (!Sessions.TryGetValue(e.Sid, out var m) || e.Ts > m.Forgotten) continue;
                if (e.K == 't')
                {
                    if (e.File == OtherTool || OwnTools.Contains(e.File)) continue;
                    e.File = OtherTool;
                }
                else
                {
                    if (IsForgottenFile(e.File)) continue;
                    var key = (e.Sid, ProjectKey(e.File));
                    if (!names.TryGetValue(key, out var name)) names[key] = name = NoName + Guid.NewGuid().ToString("N").Substring(0, 12);
                    e.File = name;
                }
                changed = true;
            }
            return changed;
        }

        // ---------- forks and continued chats ----------

        /// <summary>File length at the last link check that found no message of the session's own: skip until it grows.</summary>
        readonly Dictionary<string, long> _linkTriedLength = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        /// <summary>Time for link checks per scan: the first pass after an upgrade reads many transcripts under the server lock.
        /// The first session of a scan always finishes, so every session gets checked in the end. Settable for tests.</summary>
        public static int LinkBudgetMs = 300;

        /// <summary>
        /// Links each new transcript once to the session it came from. A fork's transcript starts with copied lines
        /// that keep the other session's id. A continued chat (the desktop app goes on in a new transcript) repeats the
        /// old transcript's last messages under its own id: its first message is found in the old file.
        /// Returns true when it finished the check of a session.
        /// </summary>
        bool LinkSessions(bool all = false)
        {
            bool changed = false;
            var sw = System.Diagnostics.Stopwatch.StartNew();
            bool first = true;
            _linksPending = false;
            foreach (var m in Sessions.Values.ToList())
            {
                if (m.LinkChecked || m.File == null) continue;
                if (!all && !first && sw.ElapsedMilliseconds >= LinkBudgetMs) { _linksPending = true; break; }   // the rest next scan
                // The first session that reads a file has no budget; sessions with nothing to read do not use up that place.
                try { if (CheckLink(m, first || all ? null : sw)) first = false; }
                catch (Exception) { first = false; /* unreadable now: try again next scan */ }
                changed |= m.LinkChecked;
            }
            return changed;
        }

        /// <summary>All lines of a transcript, also while Claude Code has it open for writing.</summary>
        internal static IEnumerable<string> ReadLinesShared(string path)
        {
            using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var sr = new StreamReader(fs, Encoding.UTF8);
            string line;
            while ((line = sr.ReadLine()) != null) yield return line;
        }

        /// <summary>Links one session. With a stopwatch, it may stop when the budget runs out: the session stays
        /// unchecked and is checked again on the next scan. It is marked as checked only when the search is complete.
        /// Returns false when it read no file.</summary>
        bool CheckLink(SessMeta m, System.Diagnostics.Stopwatch budget)
        {
            if (!string.Equals(Path.GetFileNameWithoutExtension(m.File), m.Sid, StringComparison.OrdinalIgnoreCase)) return false;
            var fi = new FileInfo(m.File);
            if (!fi.Exists) return false;
            if (_linkTriedLength.TryGetValue(m.File, out var tried) && tried == fi.Length) return false;
            string uuid = null, lastForeign = null; long ts = 0;
            // Up to this session's own first message; the copied history of a fork comes before it.
            foreach (var line in ReadLinesShared(m.File))
            {
                if (!line.Contains("\"uuid\"") || !(line.Contains("\"type\":\"user\"") || line.Contains("\"type\":\"assistant\""))) continue;
                JsonDocument doc;
                try { doc = JsonDocument.Parse(line); } catch (JsonException) { continue; }   // torn or bad line
                using (doc)
                {
                    var r = doc.RootElement;
                    var type = J.Str(r, "type");
                    if (type != "user" && type != "assistant") continue;   // the text was nested, not the line's own type
                    var lineSid = J.Str(r, "sessionId");
                    if (string.IsNullOrEmpty(lineSid)) continue;
                    if (!string.Equals(lineSid, m.Sid, StringComparison.OrdinalIgnoreCase))
                    {
                        // The last copied part is the direct source: a fork of a fork also holds the grandparent's lines, before them.
                        if (Sessions.ContainsKey(lineSid)) lastForeign = lineSid;
                        continue;
                    }
                    uuid = J.Str(r, "uuid"); ts = J.ParseTs(J.Str(r, "timestamp"));
                }
                break;
            }
            if (uuid == null || ts == 0) { _linkTriedLength[m.File] = fi.Length; return true; }   // no message of its own yet
            _linkTriedLength.Remove(m.File);
            long born = BornOf(m);
            string forkOf = null, contOf = null;
            if (lastForeign != null)
            {
                forkOf = lastForeign;
                // After copied history, the first own message is new: a copy or restore gives the file a later creation time.
                if (ts < born) born = ts;
            }
            // A message written fresh is newer than its file; a repeated one is older (it keeps its time).
            else if (ts < born - 60_000)
            {
                var dir = Path.GetDirectoryName(m.File);
                var needle = "\"uuid\":\"" + uuid + "\"";
                // Only an older transcript can be the source: two forks that copied the same history must not point at each other.
                // Oldest first: the oldest transcript that holds the message is where it was written. Another continuation
                // of the same chat holds only a copy, and must not become the source of its sibling.
                // A forgotten one has no path, but its transcript can still be there: a chat that goes on stays linked to it.
                foreach (var (c, file) in Sessions.Values.Where(c => c.Sid != m.Sid && c.First <= ts && c.Last >= ts)
                             .Select(c => (c, file: c.File ?? TranscriptOf(c.Sid)))
                             .Where(x => x.file != null && string.Equals(Path.GetDirectoryName(x.file), dir, StringComparison.OrdinalIgnoreCase))
                             .OrderBy(x => BornOf(x.c)).ToList())
                {
                    if (budget != null && budget.ElapsedMilliseconds >= LinkBudgetMs) { _linksPending = true; return true; }   // not checked yet: next scan
                    if (!File.Exists(file) || BornOf(c) >= born) continue;
                    if (ReadLinesShared(file).Any(l => l.Contains(needle))) { contOf = c.Sid; break; }
                }
            }
            m.Born = born; m.ForkOf = forkOf; m.ContOf = contOf;
            m.LinkChecked = true; _sessionsDirty = true;
            return true;
        }

        static long BornOf(SessMeta m)
        {
            if (m.Born > 0) return m.Born;
            try { return m.File != null && File.Exists(m.File) ? new DateTimeOffset(File.GetCreationTimeUtc(m.File)).ToUnixTimeMilliseconds() : 0; }
            catch (Exception) { return 0; }
        }

        const string ForkSuffix = " (fork)";
        /// <summary>Bump to find all links again with a changed rule.</summary>
        public const int LinkVersion = 3;

        /// <summary>
        /// The session this one came from: (sid, "fork" | "continuation"), or (null, null).
        /// The source is found from copied history (ForkOf: lines that keep the other id; ContOf: messages repeated
        /// under this id). The kind does not depend on how: a "(fork)" title is a fork; otherwise it is a fork when the
        /// source was still used after this transcript was created (the two ran side by side), else a continuation
        /// (the chat went on here, for example after a move to another folder or when its context ran out).
        /// A fork with no copied history is matched by its "&lt;title&gt; (fork)" name to the latest session with that
        /// title in the same project.
        /// </summary>
        public (string sid, string kind) ParentOf(string sid)
        {
            if (sid == null) return (null, null);
            if (_parentCache.TryGetValue(sid, out var hit)) return hit;
            var p = FindParent(sid);
            _parentCache[sid] = p;
            return p;
        }

        /// <summary>ParentOf per session until the next scan or load: the "(fork)" title match looks at every session,
        /// and the live view asks for every session on each poll.</summary>
        readonly Dictionary<string, (string sid, string kind)> _parentCache = new Dictionary<string, (string, string)>();

        (string sid, string kind) FindParent(string sid)
        {
            if (!Sessions.TryGetValue(sid, out var m)) return (null, null);
            bool named = IsForkTitle(m.Title), forkTitle = named || m.KeptFork;
            var src = !string.IsNullOrEmpty(m.ForkOf) ? m.ForkOf : m.ContOf;
            if (!string.IsNullOrEmpty(src) && src != sid && Sessions.TryGetValue(src, out var sm))
                return (src, forkTitle || (m.Born > 0 && sm.Last > m.Born + 10 * 60_000L) ? "fork" : "continuation");
            if (!string.IsNullOrEmpty(m.KeptParent) && Sessions.ContainsKey(m.KeptParent)) return (m.KeptParent, "fork");
            if (named)
            {
                var baseTitle = m.Title.Substring(0, m.Title.Length - ForkSuffix.Length);
                var pk = ProjectKey(ProjCwd(sid, m.Cwd));
                var p = Sessions.Values.Where(x => x.Sid != sid && x.Title == baseTitle && x.First <= m.First && ProjectKey(ProjCwd(x.Sid, x.Cwd)) == pk)
                    .OrderByDescending(x => x.Last).FirstOrDefault();
                if (p != null) return (p.Sid, "fork");
            }
            return (null, null);
        }

        /// <summary>Records which session started this one, or null for none. Saved with the next scan. False when the store does not know the session yet.</summary>
        public bool SetHelperOf(string sid, string owner)
        {
            if (!Sessions.TryGetValue(sid, out var m)) return false;
            if (m.HelperOf != owner) { m.HelperOf = owner; _sessionsDirty = true; Changes++; }
            return true;
        }

        /// <summary>The first session of the chain this one belongs to (itself when it has no parent).</summary>
        public string RootOf(string sid)
        {
            var seen = new HashSet<string>();
            var cur = sid;
            while (cur != null && seen.Add(cur))
            {
                var p = ParentOf(cur).Item1;
                if (p == null) break;
                cur = p;
            }
            return cur;
        }

        /// <summary>RootOf for every session at once (reports call it per step).</summary>
        public Dictionary<string, string> RootMap()
        {
            var d = new Dictionary<string, string>();
            foreach (var sid in Sessions.Keys) d[sid] = RootOf(sid);
            return d;
        }

        public const int ChunkBytes = 64 * 1024 * 1024;

        /// <summary>Reads complete lines from offset (at most one chunk). Returns the new offset.</summary>
        long ReadFrom(string path, long offset)
        {
            byte[] buf;
            bool full;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                fs.Seek(offset, SeekOrigin.Begin);
                long avail = fs.Length - offset;
                if (avail <= 0) return offset;
                int len = (int)Math.Min(avail, ChunkBytes);
                full = len == ChunkBytes && avail > ChunkBytes;
                buf = new byte[len];
                int read = 0;
                while (read < len) { int n = fs.Read(buf, read, len - read); if (n <= 0) break; read += n; }
                if (read < len) Array.Resize(ref buf, read);
            }
            int lastNl = Array.LastIndexOf(buf, (byte)'\n');
            if (lastNl < 0)
            {
                // One line longer than a whole chunk: skip it rather than stall forever.
                return full ? offset + buf.Length : offset;
            }

            // <proj>\<sid>\subagents\agent-*.jsonl, also deeper (subagents\workflows\wf_*\agent-*.jsonl).
            int mi = path.IndexOf(SubagentsPart, StringComparison.OrdinalIgnoreCase);
            bool subagentFile = mi >= 0;
            string folder = subagentFile ? Path.GetFileName(path.Substring(0, mi)) : null, parentSid = folder;
            // <sid>.superseded-<id>: Claude Code moved these aside.
            int aside = subagentFile ? parentSid.IndexOf(Aside, StringComparison.OrdinalIgnoreCase) : -1;
            if (aside > 0) parentSid = parentSid.Substring(0, aside);
            if (subagentFile && offset == 0) CallsOf(path).Complete = true;

            int start = 0;
            for (int p = 0; p <= lastNl; p++)
            {
                if (buf[p] != (byte)'\n') continue;
                int len = p - start;
                if (len > 2)
                {
                    var line = Encoding.UTF8.GetString(buf, start, len);
                    try { ParseLine(line, path, folder, parentSid); } catch (Exception) { /* malformed line */ }
                }
                start = p + 1;
            }
            return offset + lastNl + 1;
        }

        static readonly string[] PromptSkipPrefixes =
        {
            "<system-reminder>", "<command-", "<local-command", "Caveat:", "[Request interrupted", "<bash-", "<task-notification", "<side-sessions"
        };

        /// <summary>
        /// The text of a prompt that a person typed while Claude worked, or null. Claude Code writes no user line for it, but an
        /// attachment. The same kind of attachment carries messages of programs and other sessions, which are not prompts.
        /// </summary>
        public static string QueuedPrompt(JsonElement r)
        {
            if (J.Str(r, "type") != "attachment" || !J.Obj(r, "attachment", out var a) || J.Str(a, "type") != "queued_command") return null;
            if (J.Str(a, "commandMode") != "prompt" || J.Bool(a, "isMeta") || J.Bool(r, "isMeta") || !J.Obj(a, "origin", out var origin) || J.Str(origin, "kind") != "human") return null;
            return a.TryGetProperty("prompt", out var p) ? TypedText(p) : null;
        }

        /// <summary>Returns the first text of a user message that looks typed by a person, or null.</summary>
        public static string PromptText(JsonElement msg) => msg.TryGetProperty("content", out var c) ? TypedText(c) : null;

        static string TypedText(JsonElement c)
        {
            if (c.ValueKind == JsonValueKind.String) { var s = J.Text(c); return IsPrompt(s) ? s : null; }
            if (c.ValueKind != JsonValueKind.Array) return null;
            string found = null;
            foreach (var b in c.EnumerateArray())
            {
                var t = J.Str(b, "type");
                if (t == "tool_result") return null;
                if (t == "text" && found == null)
                {
                    var txt = J.Str(b, "text");
                    if (IsPrompt(txt)) found = txt;
                }
            }
            return found;
        }

        /// <summary>
        /// The number of characters that a person wrote or pasted in a prompt: all its text, without the notes that Claude Code adds
        /// to it. 0 for a prompt that a program sent, such as a run of "claude -p". content: of the message or the attachment.
        /// </summary>
        static int TypedLength(JsonElement content, JsonElement origin, string entrypoint)
        {
            // Older versions of Claude Code write no origin.
            bool person = origin.ValueKind == JsonValueKind.Object ? J.Str(origin, "kind") == "human" : !IsScript(entrypoint);
            if (!person) return 0;
            if (content.ValueKind == JsonValueKind.String) return LengthWithoutNotes(J.Text(content));
            if (content.ValueKind != JsonValueKind.Array) return 0;
            long n = 0;
            foreach (var b in content.EnumerateArray()) if (J.Str(b, "type") == "text") n += LengthWithoutNotes(J.Str(b, "text"));
            return (int)Math.Min(n, int.MaxValue);
        }

        /// <summary>True for the entrypoint of a run of "claude -p" or of a program that uses the SDK.</summary>
        public static bool IsScript(string entrypoint) => entrypoint != null && entrypoint.StartsWith("sdk", StringComparison.Ordinal);

        // The notes of Claude Code in a prompt: reminders, and what is open or selected in an editor.
        static readonly Regex Note = new Regex(@"<(system-reminder|ide_[a-z_]+)(\s[^>]*)?>.*?</\1>", RegexOptions.CultureInvariant | RegexOptions.Singleline);

        static int LengthWithoutNotes(string s)
        {
            if (string.IsNullOrEmpty(s)) return 0;
            int n = 0, at = 0;
            for (var m = Note.Match(s); m.Success; m = m.NextMatch())
            {
                n += s.AsSpan(at, m.Index - at).Trim().Length;
                at = m.Index + m.Length;
            }
            // What is left can be the text of a command, which nobody typed as a message.
            return at == 0 && !IsPrompt(s) ? 0 : n + s.AsSpan(at).Trim().Length;
        }

        static bool IsPrompt(string s)
        {
            if (string.IsNullOrWhiteSpace(s)) return false;
            var t = s.TrimStart();
            foreach (var p in PromptSkipPrefixes) if (t.StartsWith(p, StringComparison.Ordinal)) return false;
            return true;
        }

        // Cheap pre-filter so huge request blobs and attachments are never parsed.
        static bool Interesting(string line) =>
            line.Contains("\"usage\"") || line.Contains("\"type\":\"user\"") || line.Contains("compact_boundary") || line.Contains("\"custom-title\"")
            || line.Contains("\"queued_command\"");

        void ParseLine(string line, string path, string folder, string parentSid)
        {
            bool subagentFile = folder != null;
            if (!Interesting(line)) return;
            using var doc = JsonDocument.Parse(line);
            var r = doc.RootElement;
            if (r.ValueKind != JsonValueKind.Object) return;
            var type = J.Str(r, "type");
            var sid = J.Str(r, "sessionId");
            // The spelling of the file name: an id in other letter case is not another session.
            if (subagentFile) sid = TranscriptOf(sid) is string own ? Path.GetFileNameWithoutExtension(own) : parentSid;
            if (string.IsNullOrEmpty(sid)) return;
            long ts = J.ParseTs(J.Str(r, "timestamp"));
            bool agent = subagentFile || J.Bool(r, "isSidechain");
            var uuid = J.Str(r, "uuid");

            if (type == "custom-title")
            {
                var m = Meta(sid);
                var title = J.Str(r, "customTitle");
                // This line has no time. In a file that is read from its start, it counts from the first line after the forgetting on.
                if (m.Forgotten > 0 && !_usedAgain.Contains(sid) && (!_readOn || m.IsForgotten)) { if (IsForkTitle(title) && !m.KeptFork) { m.KeptFork = true; _sessionsDirty = true; } return; }
                if (!string.IsNullOrEmpty(title) && m.Title != title) { m.Title = title; _sessionsDirty = true; }
                return;
            }
            if (ts == 0) return;
            TouchMeta(sid, r, ts, agent ? null : path);

            if (type == "assistant" && J.Obj(r, "message", out var msg))
            {
                if (J.Obj(msg, "usage", out var u))
                {
                    long cw5 = 0, cw1h = 0;
                    if (J.Obj(u, "cache_creation", out var cc))
                    {
                        cw5 = J.Num(cc, "ephemeral_5m_input_tokens");
                        cw1h = J.Num(cc, "ephemeral_1h_input_tokens");
                    }
                    long cwTotal = J.Num(u, "cache_creation_input_tokens");
                    if (cw5 + cw1h == 0) cw5 = cwTotal;
                    var model = J.Str(msg, "model") ?? "";
                    var mid = J.Str(msg, "id");
                    var rid = J.Str(r, "requestId");
                    var key = mid != null ? mid + ":" + (rid ?? "") : uuid;
                    var s = new Step
                    {
                        Ts = ts, Sid = sid, Cwd = J.Str(r, "cwd") ?? "", Model = model, Key = key, Agent = agent, Folder = folder,
                        Fast = J.Str(u, "speed") == "fast",
                        In = J.Num(u, "input_tokens"), Cw5 = cw5, Cw1h = cw1h, Cr = J.Num(u, "cache_read_input_tokens"), Out = J.Num(u, "output_tokens")
                    };
                    if (key != null && s.Raw > 0 && model != "<synthetic>") UpsertStep(s, true);
                }
                if (J.Arr(msg, "content", out var content))
                {
                    foreach (var b in content.EnumerateArray())
                    {
                        if (J.Str(b, "type") != "tool_use") continue;
                        AddEvent(new Ev { Ts = ts, Sid = sid, K = 't', Key = J.Str(b, "id"), File = ShortTool(J.Str(b, "name")), Agent = agent, Folder = folder });
                        if (subagentFile) CallsOf(path).Remember(b);
                    }
                }
                return;
            }

            if (type == "user" && J.Obj(r, "message", out var umsg))
            {
                // Compaction summaries are written as user lines but are not prompts.
                if (!agent && !J.Bool(r, "isMeta") && !J.Bool(r, "isCompactSummary") && uuid != null && PromptText(umsg) != null)
                    AddEvent(NewPrompt(ts, sid, uuid, umsg.GetProperty("content"), r, r));

                var ed = uuid == null ? null : FileEdit.Read(r) ?? (subagentFile ? CallsOf(path).Finish(r, umsg, path) : null);
                if (ed != null) AddEvent(new Ev { Ts = ts, Sid = sid, K = 'e', Key = uuid + ":e", Add = ed.Add, Del = ed.Del, File = ed.File, Agent = agent, Folder = folder });
                return;
            }

            if (type == "attachment")
            {
                if (!agent && uuid != null && QueuedPrompt(r) != null && J.Obj(r, "attachment", out var at))
                    AddEvent(NewPrompt(ts, sid, uuid, at.GetProperty("prompt"), at, r));
                return;
            }

            if (type == "system" && J.Str(r, "subtype") == "compact_boundary" && uuid != null)
                AddEvent(new Ev { Ts = ts, Sid = sid, K = 'c', Key = uuid, Agent = agent, Folder = folder });
        }

        /// <summary>source: the object that can have the origin. line: the whole transcript line.</summary>
        static Ev NewPrompt(long ts, string sid, string uuid, JsonElement content, JsonElement source, JsonElement line)
        {
            source.TryGetProperty("origin", out var origin);
            return new Ev { Ts = ts, Sid = sid, K = 'p', Key = uuid, Add = TypedLength(content, origin, J.Str(line, "entrypoint")), Del = 1 };
        }

        public static string ShortTool(string name)
        {
            if (string.IsNullOrEmpty(name)) return "tool";
            if (name.StartsWith("mcp__"))
            {
                int i = name.IndexOf("__", 5, StringComparison.Ordinal);
                if (i > 0) return name.Substring(i + 2);
            }
            return name;
        }

        SessMeta Meta(string sid)
        {
            if (!Sessions.TryGetValue(sid, out var m)) { m = new SessMeta { Sid = sid }; Sessions[sid] = m; _sessionsDirty = true; _saveNow = true; }
            return m;
        }

        /// <summary>Of the file that Scan reads now: it goes on where the last scan stopped, and the forgotten sessions with a line after that time.</summary>
        bool _readOn;
        readonly HashSet<string> _usedAgain = new HashSet<string>();

        void TouchMeta(string sid, JsonElement r, long ts, string mainFile)
        {
            var m = Meta(sid);
            // Decide on time, not on file order, so a cold scan and an incremental scan give the same result.
            bool latest = ts == 0 || ts >= m.Last;
            bool earliest = ts != 0 && (m.First == 0 || ts <= m.First);
            if (m.First == 0 || ts < m.First) { m.First = ts; _sessionsDirty = true; }
            if (ts > m.Last) { m.Last = ts; _sessionsDirty = true; }
            if (ts <= m.Forgotten) return;
            if (m.Forgotten > 0) _usedAgain.Add(sid);
            if (m.Pcwd == ForgottenProject) m.Pcwd = null;
            if (m.Cwd == ForgottenProject) m.Cwd = null;
            if (mainFile != null)
            {
                // Prefer <sid>.jsonl; a resumed session can also log into another file.
                bool own = string.Equals(Path.GetFileNameWithoutExtension(mainFile), sid, StringComparison.OrdinalIgnoreCase);
                bool curOwn = m.File != null && string.Equals(Path.GetFileNameWithoutExtension(m.File), sid, StringComparison.OrdinalIgnoreCase);
                if (m.File != mainFile && (own || !curOwn)) { m.File = mainFile; _sessionsDirty = true; }
                var cwd = J.Str(r, "cwd");
                if (latest && !string.IsNullOrEmpty(cwd) && m.Cwd != cwd) { m.Cwd = cwd; _sessionsDirty = true; }
                if (!string.IsNullOrEmpty(cwd) && (string.IsNullOrEmpty(m.Pcwd) || (earliest && m.Pcwd != cwd))) { m.Pcwd = cwd; _sessionsDirty = true; }
                var br = J.Str(r, "gitBranch");
                if (latest && !string.IsNullOrEmpty(br) && m.Branch != br) { m.Branch = br; _sessionsDirty = true; }
                var ep = J.Str(r, "entrypoint");
                if ((latest || string.IsNullOrEmpty(m.Entry)) && !string.IsNullOrEmpty(ep) && m.Entry != ep) { m.Entry = ep; _sessionsDirty = true; }
            }
            else if (string.IsNullOrEmpty(m.Cwd))
            {
                var cwd = J.Str(r, "cwd");
                if (!string.IsNullOrEmpty(cwd)) { m.Cwd = cwd; _sessionsDirty = true; }
            }
        }

        // ---------- valuation ----------

        public double Value(Step s)
        {
            var vp = ValueParts(s);
            return vp[0] + vp[1] + vp[2] + vp[3];
        }

        /// <summary>Value split into the four token categories (cache read, cache write, uncached input, output), in USD. Cached per step.</summary>
        public double[] ValueParts(Step s)
        {
            if (s.VP != null && s.VPOut == s.Out) return s.VP;
            var p = Pricing.Get(s.Model, out var known);
            double m = s.Fast ? p.FastMult : 1;
            s.KnownModel = known;
            s.VPOut = s.Out;
            s.VP = new[]
            {
                s.Cr * p.Cr * m / 1e6,
                (s.Cw5 * p.Cw5 + s.Cw1h * p.Cw1h) * m / 1e6,
                s.In * p.In * m / 1e6,
                s.Out * p.Out * m / 1e6
            };
            return s.VP;
        }

        /// <summary>Weighted units with fixed weights, close to the list-price ratios: input 1, cache write 1.25 (5m) / 2 (1h), cache read 0.1, output 5.</summary>
        public static double Weighted(Step s) => s.In + s.Cw5 * 1.25 + s.Cw1h * 2.0 + s.Cr * 0.1 + s.Out * 5.0;

        /// <summary>Stable project key: the full working directory, normalised (case-insensitive on Windows).</summary>
        public static string ProjectKey(string cwd)
        {
            if (string.IsNullOrEmpty(cwd)) return "";
            var t = cwd.Replace('/', Path.DirectorySeparatorChar).TrimEnd(Path.DirectorySeparatorChar);
            if (t.Length == 2 && t[1] == ':') t += Path.DirectorySeparatorChar; // drive root
            return OperatingSystem.IsWindows() ? t.ToLowerInvariant() : t;
        }

        /// <summary>
        /// True for a drive root, the top of a network share, the home folder and the folders above it. Nearly every project is
        /// below such a folder, so the page does not offer to hide it by default. Compares text only.
        /// </summary>
        public static bool IsBroadFolder(string folder, string home)
        {
            var key = ProjectKey(folder);
            if (key.Length == 0) return false;
            if (key == ProjectKey(Path.GetPathRoot(key))) return true;
            return (ProjectKey(home) + Path.DirectorySeparatorChar).StartsWith(key + Path.DirectorySeparatorChar, StringComparison.Ordinal);
        }

        Dictionary<string, string> _labels;
        int _labelsFor = -1;

        /// <summary>Display label per project key: the folder name, or parent\folder when two projects share a folder name.</summary>
        public string ProjectLabel(string cwd)
        {
            if (_labels == null || _labelsFor != Steps.Count + Sessions.Count)
            {
                // Of the steps, each folder once: the first spelling of a folder names it, and that one is the same either way.
                var keys = (Shortcuts ? _stepCwds : Steps.Values.Select(s => s.Cwd)).Concat(Sessions.Values.Select(m => m.Cwd)).Concat(Sessions.Values.Select(m => m.Pcwd))
                    .Where(c => !string.IsNullOrEmpty(c))
                    .GroupBy(ProjectKey).Select(g => g.First()).ToList();
                var byLeaf = keys.GroupBy(ProjectName, StringComparer.OrdinalIgnoreCase).ToDictionary(g => g.Key, g => g.Count(), StringComparer.OrdinalIgnoreCase);
                var map = new Dictionary<string, string>();
                foreach (var c in keys)
                {
                    var leaf = ProjectName(c);
                    string label = leaf;
                    if (byLeaf[leaf] > 1)
                    {
                        var parent = Path.GetFileName(Path.GetDirectoryName(c.TrimEnd('\\', '/')) ?? "");
                        // Never the full path: labels also go into exported reports.
                        var top = Path.GetPathRoot(c) ?? "";
                        label = !string.IsNullOrEmpty(parent) ? parent + Path.DirectorySeparatorChar + leaf
                            : leaf + (top.Length > 1 && top[1] == ':' ? " (" + top.Substring(0, 2) + ")" : " (network)");
                    }
                    map[ProjectKey(c)] = label;
                }
                _labels = map;
                _labelsFor = Steps.Count + Sessions.Count;
            }
            return _labels.TryGetValue(ProjectKey(cwd), out var l) ? l : ProjectName(cwd);
        }

        public static string ProjectName(string cwd)
        {
            if (string.IsNullOrEmpty(cwd)) return "(unknown)";
            var t = cwd.TrimEnd('\\', '/');
            var n = t.Substring(t.LastIndexOfAny(new[] { '\\', '/' }) + 1); // for \\server\share this is "share"
            return n.Length == 0 ? cwd : n;
        }
    }
}
