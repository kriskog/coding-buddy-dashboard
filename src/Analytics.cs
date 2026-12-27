// Analytics: live view, activity feed, changes of a session and period reports.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace CcDash
{
    public sealed class LiveSession
    {
        public int Pid;
        public string Sid, Name, Cwd, Status, Kind, Entry;
        /// <summary>The live session whose program started this one, or null. See Analytics.FindOwners.</summary>
        public string Owner;
        public long StartedAt, UpdatedAt, StatusUpdatedAt;
        internal long ProcStart;
        /// <summary>The user gave the session its name.</summary>
        internal bool NamedByUser;
    }

    public sealed class Analytics
    {
        readonly Store S;
        readonly Config C;
        public readonly long ServerStart = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

        public Analytics(Store s) { S = s; C = s.Cfg; }

        static long Now() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        static long LocalMidnight(long now) => new DateTimeOffset(DateTimeOffset.FromUnixTimeMilliseconds(now).LocalDateTime.Date).ToUnixTimeMilliseconds();

        // ---------- live sessions (from ~/.claude/sessions/<pid>.json) ----------

        public List<LiveSession> ReadLiveSessions()
        {
            var list = new List<LiveSession>();
            _liveMissed = false;
            var dir = Path.Combine(C.ClaudeDir, "sessions");
            if (!Directory.Exists(dir)) return list;
            foreach (var f in Directory.EnumerateFiles(dir, "*.json"))
            {
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(f));
                    var r = doc.RootElement;
                    var ls = new LiveSession
                    {
                        Pid = (int)J.Num(r, "pid"), Sid = J.Str(r, "sessionId"), Name = Redact(J.Str(r, "name")), Cwd = J.Str(r, "cwd"),
                        Status = J.Str(r, "status") ?? "unknown", Kind = J.Str(r, "kind"), Entry = J.Str(r, "entrypoint"),
                        StartedAt = J.Num(r, "startedAt"), UpdatedAt = J.Num(r, "updatedAt"), StatusUpdatedAt = J.Num(r, "statusUpdatedAt"),
                        NamedByUser = J.Str(r, "nameSource") == "user"
                    };
                    if (ls.Pid <= 0 || string.IsNullOrEmpty(ls.Sid) || !Alive(ls.Pid, ls.StartedAt, out ls.ProcStart)) continue;
                    if (S.IsPlanReadingCwd(ls.Cwd)) continue; // the plan reading task's /usage command (or an older version's session)
                    if (S.IsPluginDataCwd(ls.Cwd)) continue; // a plugin's own background run
                    list.Add(ls);
                }
                catch (Exception)
                {
                    // File being rewritten or not a session file. The name is the process id: a file that a dead one left says nothing.
                    if (File.Exists(f) && int.TryParse(Path.GetFileNameWithoutExtension(f), out var pid) && pid > 0 && Alive(pid, 0, out _)) _liveMissed = true;
                }
            }
            FindOwners(list);
            return list;
        }

        /// <summary>The last ReadLiveSessions could not read the file of a process that runs.</summary>
        bool _liveMissed;

        /// <summary>Ids of the sessions that run. An error when one cannot be read: what is forgotten does not come back.</summary>
        HashSet<string> LiveForSure()
        {
            for (int i = 0; ; i++)
            {
                var live = ReadLiveSessions();
                if (!_liveMissed) return new HashSet<string>(live.Select(l => l.Sid));
                if (i == 3) throw new IOException("The list of running sessions cannot be read now");
                System.Threading.Thread.Sleep(50);
            }
        }

        // ---------- helpers: sessions that another session started ----------

        /// <summary>The programs above a live session, nearest first. Read once per process: they can end before it does.</summary>
        sealed class Lineage { public long Start; public List<ProcInfo> Above; public string Owner; }
        readonly Dictionary<int, Lineage> _lineage = new Dictionary<int, Lineage>();
        /// <summary>Owners of sessions that the store does not know yet (no transcript read so far).</summary>
        readonly Dictionary<string, (string owner, long at)> _ownerOf = new Dictionary<string, (string, long)>();

        /// <summary>
        /// Sets Owner: the live session whose program started this one, for example through a script that runs Claude Code.
        /// A fork, a background session and a session that the user named have none, whatever started them.
        /// The store keeps the answer, for when the session has ended.
        /// </summary>
        void FindOwners(List<LiveSession> live)
        {
            foreach (var pid in _lineage.Keys.Except(live.Select(l => l.Pid)).ToList()) _lineage.Remove(pid);
            // Sessions of one process: the one that was used last.
            var byPid = live.GroupBy(l => l.Pid).ToDictionary(g => g.Key, g => g.OrderByDescending(x => x.UpdatedAt).First());
            Dictionary<int, ProcInfo> table = null;
            var own = new HashSet<string>(); // not helpers, whatever a scan found before
            foreach (var l in live)
            {
                if (!_lineage.TryGetValue(l.Pid, out var line) || line.Start != l.ProcStart)
                {
                    table ??= ProcessTree.Read();
                    _lineage[l.Pid] = line = new Lineage { Start = l.ProcStart, Above = ProcessTree.Above(l.Pid, l.ProcStart, table) };
                }
                if (l.NamedByUser || !(string.IsNullOrEmpty(l.Kind) || l.Kind == "interactive") || S.ParentOf(l.Sid).Item2 == "fork") { own.Add(l.Sid); continue; }
                foreach (var p in line.Above)
                {
                    if (byPid.TryGetValue(p.Pid, out var o) && o.ProcStart == p.Start) { if (o.Sid != l.Sid) line.Owner = l.Owner = o.Sid; break; }
                    // The user resumed it there. Not when it had an owner in this same process: that one has ended.
                    if (ProcessTree.StartsOwnSessions(p.Name)) { if (line.Owner == null) own.Add(l.Sid); break; }
                }
            }
            foreach (var l in live) if (own.Contains(l.Sid)) l.Owner = null; // also when it runs twice and only one of them is a helper
            foreach (var g in live.GroupBy(l => l.Sid))
            {
                // No owner found is no reason to forget one: it can end first, or the program between the two.
                var owner = own.Contains(g.Key) ? null : g.Select(l => l.Owner).FirstOrDefault(x => x != null);
                if (owner == null && !own.Contains(g.Key)) continue;
                // An owner with no transcript is gone when it ends. The one that started it stays.
                var seen = new HashSet<string> { g.Key };
                while (owner != null && !S.Sessions.ContainsKey(owner) && seen.Add(owner) && live.FirstOrDefault(l => l.Sid == owner)?.Owner is string up && !seen.Contains(up)) owner = up;
                if (S.SetHelperOf(g.Key, owner)) _ownerOf.Remove(g.Key);
                else if (owner != null) _ownerOf[g.Key] = (owner, Now());
                else _ownerOf.Remove(g.Key);
            }
            long old = Now() - Math.Max(10, 2 * C.BackgroundScanMinutes) * 60_000L;
            foreach (var x in _ownerOf.ToList())
                if (S.SetHelperOf(x.Key, x.Value.owner) || x.Value.at < old) _ownerOf.Remove(x.Key);
        }

        /// <summary>True if the PID runs and was started before the session (so a reused PID does not count).</summary>
        static bool Alive(int pid, long sessionStartedAt, out long procStart)
        {
            procStart = 0;
            try
            {
                using var p = Process.GetProcessById(pid);
                if (p.HasExited) return false;
                if (sessionStartedAt <= 0) return true;
                procStart = new DateTimeOffset(p.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds();
                return procStart <= sessionStartedAt + 10_000;
            }
            catch (Exception) { return false; }
        }

        static string StatusGroup(string status)
        {
            switch ((status ?? "").ToLowerInvariant())
            {
                case "busy": case "working": case "running": case "streaming": return "working";
                case "waiting": case "requires_action": case "needs_input": case "permission": case "blocked": case "awaiting_input": return "waiting";
                default: return "idle"; // "idle", "ready" and anything unknown
            }
        }

        // ---------- 5-hour and weekly windows ----------

        /// <summary>
        /// 5-hour windows: a window opens at the first step after the previous window ended,
        /// snapped down to the full hour (observed plan behaviour), and lasts five hours.
        /// </summary>
        public (long start, long end) CurrentFiveHourWindow(long now, long knownEnd = 0)
        {
            const long W = 5 * 3600_000L, H = 3600_000L;
            // knownEnd: the reset time of a real window the plan reported; later windows follow from it.
            long start = 0, end = knownEnd;
            // From window to window: only the first step after the end of one counts.
            var excluded = S.ExcludedSids();
            while (S.StepsBetween(end).FirstOrDefault(x => excluded.Count == 0 || !excluded.Contains(x.Sid)) is Step s) { start = Math.Max(knownEnd, s.Ts - (s.Ts % H)); end = start + W; }
            return now < end ? (start, end) : (0, 0);
        }

        public (long start, long end) CurrentWeek(long now)
        {
            const long W = 7 * 24 * 3600_000L;
            // The weekly reset is fixed per plan: a reset time learned from a real reading wins over the config anchor.
            long anchor = Memory().WeekAnchor;
            if (anchor <= 0) anchor = J.ParseTs(C.WeeklyResetAnchorUtc);
            if (anchor <= 0) return (now - W, now);
            long k = (long)Math.Floor((now - anchor) / (double)W);
            long start = anchor + k * W;
            return (start, start + W);
        }

        // ---------- real plan limits (written by tools/statusline.ps1 and tools/Update-PlanReading.ps1) ----------

        /// <summary>One window of a reading. CapturedAt: when the plan last reported this %; the status line keeps a window's
        /// older, higher reading and its time when a session repeats a stale one.</summary>
        public sealed class PlanWindow { public double UsedPct; public long ResetsAt, CapturedAt; }
        public sealed class PlanLimits { public long CapturedAt; public PlanWindow Five, Week; }

        const long FiveHourMs = 5 * 3600_000L, WeekMs = 7 * 24 * 3600_000L;
        /// <summary>Ended sessions in the live list: those of the last 7 days, the latest RecentEndedMax of them.</summary>
        public const long RecentEndedMs = 7 * 24 * 3600_000L;
        public const int RecentEndedMax = 30;
        /// <summary>Below this share the reading is too coarse to derive a budget from.</summary>
        const double MinPctForBudget = 5;

        PlanLimits _plan;
        DateTime _planMtime;
        public string PlanLimitsPath => Path.Combine(C.DataDir, "ratelimits.json");

        /// <summary>Last reading of the plan's own limits, or null. Cached until the file changes.</summary>
        public PlanLimits ReadPlanLimits()
        {
            try
            {
                var fi = new FileInfo(PlanLimitsPath);
                if (!fi.Exists) { _plan = null; return null; }
                if (_plan != null && fi.LastWriteTimeUtc == _planMtime) return _plan;
                using var doc = JsonDocument.Parse(File.ReadAllText(fi.FullName));
                var r = doc.RootElement;
                long at = J.Num(r, "capturedAt");
                if (at <= 0) return null;
                var p = new PlanLimits { CapturedAt = at, Five = PlanWin(r, "fiveHour", at), Week = PlanWin(r, "sevenDay", at) };
                _plan = p; _planMtime = fi.LastWriteTimeUtc;
                return p;
            }
            catch (Exception) { return _plan; /* being replaced, or bad JSON: keep the last good reading */ }
        }

        // ---------- per-model weekly limits (data/ratelimits-models.json, written by tools/Update-PlanReading.ps1) ----------

        public sealed class ModelWindow { public string Name; public double UsedPct; public long ResetsAt; }
        /// <summary>FiveBefore, WeekBefore: the reading of the 5-hour window and the week from before /usage showed a lower % in
        /// the same window (a limit reset), or null. ratelimits.json then has the lower one.</summary>
        public sealed class ModelLimits { public long CapturedAt; public PlanWindow FiveBefore, WeekBefore; public List<ModelWindow> Windows = new List<ModelWindow>(); }
        ModelLimits _models;
        DateTime _modelsMtime;
        public string ModelLimitsPath => Path.Combine(C.DataDir, "ratelimits-models.json");

        /// <summary>Last /usage reading of the per-model weekly limits (for example Fable), or null. Cached until the file changes.</summary>
        public ModelLimits ReadModelLimits()
        {
            try
            {
                var fi = new FileInfo(ModelLimitsPath);
                if (!fi.Exists) { _models = null; return null; }
                if (_models != null && fi.LastWriteTimeUtc == _modelsMtime) return _models;
                using var doc = JsonDocument.Parse(File.ReadAllText(fi.FullName));
                var r = doc.RootElement;
                var p = new ModelLimits { CapturedAt = J.Num(r, "capturedAt") };
                if (p.CapturedAt <= 0) return null;
                if (J.Obj(r, "before", out var before))
                {
                    // Their own times count: the per-model part can be older than they are.
                    p.FiveBefore = PlanWin(before, "fiveHour", long.MaxValue);
                    p.WeekBefore = PlanWin(before, "sevenDay", long.MaxValue);
                }
                if (r.TryGetProperty("windows", out var ws) && ws.ValueKind == JsonValueKind.Array)
                {
                    foreach (var w in ws.EnumerateArray())
                    {
                        if (w.ValueKind != JsonValueKind.Object || !w.TryGetProperty("name", out var n) || n.ValueKind != JsonValueKind.String) continue;
                        if (!w.TryGetProperty("usedPct", out var u) || u.ValueKind != JsonValueKind.Number) continue;
                        double pct = u.GetDouble(); string name = n.GetString().Trim();
                        if (!double.IsFinite(pct) || pct < 0 || name.Length == 0 || name.Length > 40) continue;
                        p.Windows.Add(new ModelWindow { Name = name, UsedPct = pct, ResetsAt = J.Num(w, "resetsAt") });
                    }
                }
                _models = p; _modelsMtime = fi.LastWriteTimeUtc;
                return p;
            }
            catch (Exception) { return _models; /* being replaced, or bad JSON: keep the last good reading */ }
        }

        /// <summary>One gauge per model window. Value: this computer's steps whose model id holds the first word of the
        /// window's name (Fable: claude-fable-*), in the week before the reset. A window whose reset has passed has no
        /// current %. One with no known reset (0: /usage text the job could not read) keeps its % but has no value.
        /// listBudgetUsd: what the whole limit is worth at list prices, from the value and the % at the reading. It needs no
        /// Fable weight, because all use in the window is of one model. dropped: a % fell with no recorded reset (PlanDrop).
        /// Then the value may hold use from before a reset that the % leaves out, so the worth is not known.</summary>
        List<object> ModelSummaries(long now, bool dropped)
        {
            var m = ReadModelLimits();
            var list = new List<object>();
            if (m == null) return list;
            foreach (var w in m.Windows)
            {
                bool known = w.ResetsAt > 0;
                bool current = !known || w.ResetsAt > now;
                long start = known ? w.ResetsAt - WeekMs : 0;
                string key = w.Name.Split(' ', StringSplitOptions.RemoveEmptyEntries)[0];
                double value = 0, since = 0, planValue = 0, planAtReading = 0; // the last two at the plan rates
                // A recorded limit reset clears this window too. After the reading, its % is from before the reset: 0 until the next one.
                long reset = current && known ? ResetIn(start, Math.Min(now, w.ResetsAt)) : 0;
                bool resetAfterReading = reset > m.CapturedAt;
                long countFrom = Math.Max(start, reset), sinceFrom = resetAfterReading ? reset : m.CapturedAt;
                if (current && known)
                {
                    foreach (var s in PlanSteps(countFrom, w.ResetsAt))
                    {
                        if (s.Model == null || s.Model.IndexOf(key, StringComparison.OrdinalIgnoreCase) < 0) continue;
                        double v = S.Value(s);
                        double pv = v * C.PlanRateAt(s.Ts);
                        value += v; planValue += pv;
                        if (s.Ts >= sinceFrom) since += v; else planAtReading += pv;
                    }
                }
                double budget = !dropped && !resetAfterReading && w.UsedPct >= MinPctForBudget ? planAtReading / (w.UsedPct / 100) : 0;
                list.Add(new
                {
                    listBudgetUsd = budget > 0 ? Math.Round(ListBudget(budget, value, planValue, value, now, w.ResetsAt), 2) : (double?)null,
                    name = w.Name, current, resetKnown = known, start, end = w.ResetsAt, planPct = resetAfterReading ? 0 : w.UsedPct, capturedAt = m.CapturedAt,
                    valueUsd = Math.Round(value, 4), sinceUsd = Math.Round(since, 4), resetAt = reset, resetAfterReading
                });
            }
            return list;
        }

        // ---------- plan memory (data/plan-memory.json, written by the server) ----------
        // Without the plan reading task, readings come only from CLI sessions, so they can be rare. The memory keeps what one good
        // reading taught us: the weekly reset time and the budget per window. A newer good reading replaces it.

        public sealed class PlanMemory
        {
            public long WeekAnchor; public double FiveBudgetUsd, WeekBudgetUsd;
            /// <summary>One implied five-hour budget per window (key: the window's reset time), oldest first.</summary>
            public readonly List<(long ResetsAt, double Budget)> FiveSamples = new List<(long, double)>();
            /// <summary>The excluded sessions the budgets were learned with. Null: not known, so the list of now is taken.</summary>
            internal HashSet<string> Excluded;
            /// <summary>The list of the store that was compared last (the store makes a new one when the file changes).</summary>
            internal HashSet<string> ExcludedSeen;
        }
        /// <summary>Five-hour windows kept for the median. The plan counts use this dashboard cannot see (claude.ai,
        /// the phone, other devices), so one window can imply a budget far too small or large.</summary>
        const int FiveSamplesKept = 20;

        static double Median(IEnumerable<double> values)
        {
            var v = values.OrderBy(x => x).ToList();
            if (v.Count == 0) return 0;
            int mid = v.Count / 2;
            return v.Count % 2 == 1 ? v[mid] : (v[mid - 1] + v[mid]) / 2;
        }
        PlanMemory _mem;
        public string PlanMemoryPath => Path.Combine(C.DataDir, "plan-memory.json");

        public PlanMemory Memory()
        {
            _mem ??= LoadMemory();
            ForgetExcluded(_mem);
            return _mem;
        }

        /// <summary>
        /// The budgets are our own value divided by the plan's %, and the value leaves out the excluded sessions. So when
        /// the list of excluded sessions changes, a budget learned over the steps of a session that came or went is on
        /// another scale. Those are dropped: the five-hour samples of the windows that hold such a step, and the weekly
        /// budget. The next reading learns them again. A session with no steps changes nothing.
        /// </summary>
        void ForgetExcluded(PlanMemory m)
        {
            var now = S.ExcludedSids();
            if (!S.ExcludedKnown || ReferenceEquals(now, m.ExcludedSeen)) return;
            m.ExcludedSeen = now;
            var before = m.Excluded;
            m.Excluded = new HashSet<string>(now, StringComparer.OrdinalIgnoreCase);
            if (before == null) return;
            var changed = new HashSet<string>(now.Where(x => !before.Contains(x)).Concat(before.Where(x => !now.Contains(x))), StringComparer.OrdinalIgnoreCase);
            if (changed.Count == 0) return;
            var times = S.StepList.Where(s => changed.Contains(s.Sid)).Select(s => s.Ts).ToList();
            if (times.Count > 0)
            {
                // A budget from an older file has no samples: its windows are not known.
                int had = m.FiveSamples.Count;
                m.FiveSamples.RemoveAll(x => times.Any(t => t >= x.ResetsAt - FiveHourMs && t < x.ResetsAt));
                if (m.FiveSamples.Count < had || had == 0) m.FiveBudgetUsd = m.FiveSamples.Count > 0 ? Median(m.FiveSamples.Select(x => x.Budget)) : 0;
                m.WeekBudgetUsd = 0;
            }
            SaveMemory(m);
        }

        PlanMemory LoadMemory()
        {
            var m = new PlanMemory();
            try
            {
                if (File.Exists(PlanMemoryPath))
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(PlanMemoryPath));
                    var r = doc.RootElement;
                    m.WeekAnchor = J.Num(r, "weekAnchor");
                    // Budgets are in weighted dollars (Fable x FableWeight). Ones learned with another weight, or before
                    // weights (version 1), are on another scale: drop them; the next reading learns them again.
                    // Before version 3, excluded sessions were counted in them.
                    if (J.Num(r, "version") < 3 || Math.Abs(PositiveDouble(r, "fableWeight") - C.FableWeight) > 1e-9) return m;
                    // A file from before this list was kept: null, so the list of now is taken as the one it was learned with.
                    if (J.Arr(r, "excluded", out var ex)) m.Excluded = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    if (m.Excluded != null)
                        foreach (var x in ex.EnumerateArray()) if (x.ValueKind == JsonValueKind.String) m.Excluded.Add(J.Text(x));
                    m.FiveBudgetUsd = PositiveDouble(r, "fiveBudgetUsd");
                    m.WeekBudgetUsd = PositiveDouble(r, "weekBudgetUsd");
                    if (r.TryGetProperty("fiveSamples", out var fs) && fs.ValueKind == JsonValueKind.Array)
                    {
                        foreach (var x in fs.EnumerateArray())
                        {
                            if (x.ValueKind != JsonValueKind.Object) continue;
                            long at = J.Num(x, "resetsAt"); double b = PositiveDouble(x, "budgetUsd");
                            if (at > 0 && b > 0) m.FiveSamples.Add((at, b));
                        }
                        m.FiveSamples.Sort((a, b) => a.ResetsAt.CompareTo(b.ResetsAt));
                    }
                    // Plan rate ranges changed since the budgets were learned: a window that reaches into a changed range was
                    // counted at the wrong rate. Keep the five-hour samples of windows that ended before it; the weekly
                    // budget comes back with the next reading.
                    long changedFrom = ChangedRateStart(ReadRates(r), C.PlanRates);
                    if (changedFrom <= Now())
                    {
                        // A range that has not started yet changes no learned budget.
                        m.WeekBudgetUsd = 0;
                        m.FiveSamples.RemoveAll(x => x.ResetsAt > changedFrom);
                        m.FiveBudgetUsd = 0;
                    }
                    if (m.FiveSamples.Count > 0) m.FiveBudgetUsd = Median(m.FiveSamples.Select(x => x.Budget));
                }
            }
            catch (Exception) { m = new PlanMemory(); /* damaged: start empty, the next reading fills it again */ }
            return m;
        }

        /// <summary>The plan rate ranges a memory file was learned with (none in files from before them).</summary>
        static List<PlanRate> ReadRates(JsonElement r)
        {
            var list = new List<PlanRate>();
            if (!J.Arr(r, "planRates", out var a)) return list;
            foreach (var x in a.EnumerateArray())
            {
                if (x.ValueKind != JsonValueKind.Object || !x.TryGetProperty("rate", out var rv) || rv.ValueKind != JsonValueKind.Number) continue;
                list.Add(new PlanRate { From = J.Num(x, "from"), To = J.Num(x, "to"), Rate = rv.GetDouble() });
            }
            return list;
        }

        /// <summary>Earliest start of a range that is in one list and not the other; long.MaxValue when both are the same.</summary>
        static long ChangedRateStart(List<PlanRate> a, List<PlanRate> b)
        {
            static bool Same(PlanRate x, PlanRate y) => x.From == y.From && x.To == y.To && Math.Abs(x.Rate - y.Rate) < 1e-9;
            long first = long.MaxValue;
            foreach (var x in a) if (!b.Any(y => Same(x, y))) first = Math.Min(first, x.From);
            foreach (var y in b) if (!a.Any(x => Same(x, y))) first = Math.Min(first, y.From);
            return first;
        }

        static double PositiveDouble(JsonElement r, string name)
        {
            if (!r.TryGetProperty(name, out var v) || v.ValueKind != JsonValueKind.Number) return 0;
            double d = v.GetDouble();
            return double.IsFinite(d) && d > 0 ? d : 0;
        }

        public string PlanJobPath => Path.Combine(C.DataDir, "plan-reading.json");
        const int UnreadableRunsToWarn = 2;

        /// <summary>State of the scheduled plan reading job (tools\Update-PlanReading.ps1). Unreadable after two runs in a row
        /// that did not find a limit line in the /usage text: one can be a network problem.</summary>
        public object PlanJob()
        {
            try
            {
                if (File.Exists(PlanJobPath))
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(PlanJobPath));
                    var r = doc.RootElement;
                    long runs = J.Num(r, "unreadableCount"), since = J.Num(r, "unreadableSince");
                    if (runs >= UnreadableRunsToWarn && since > 0) return new { unreadable = true, since, runs };
                }
            }
            catch (Exception) { /* damaged or being written: no problem as far as we know */ }
            return new { unreadable = false, since = 0L, runs = 0L };
        }

        /// <summary>Learns from the current reading without a page request (the server's background pass).</summary>
        public void LearnFromReading() => Remember(CurrentPlan(out _));

        /// <summary>A % that fell inside one window: only a limit reset does that. Weekly: in the week, else in the 5-hour
        /// window. From, to: the readings before and after it. SuggestedAt: a guess at the reset time, from the use since it
        /// at the learned budget.</summary>
        public sealed class PlanDrop { public bool Weekly; public long From, To, ResetsAt, SuggestedAt; public double FromPct, ToPct; }
        /// <summary>A drop smaller than this is rounding (/usage prints whole percents).</summary>
        const double DropPct = 3;
        /// <summary>/usage prints the reset to the minute in a named zone, the status line exactly: the same window within this.</summary>
        const long SameWindowMs = 90 * 60_000L;

        /// <summary>The reading to use: ratelimits.json, which the status line and /usage both write (tools/lib/Plan-Reading.ps1 has
        /// the rule). After a limit reset it has the lower % of /usage. That one is used once a reset between it and the
        /// reading before it is recorded, because the use from before the reset would give a far too high budget.
        /// Until then the reading from before the fall stays, and drop says what fell.</summary>
        public PlanLimits CurrentPlan(out PlanDrop drop)
        {
            drop = null;
            var p = ReadPlanLimits();
            var m = ReadModelLimits();
            if (p == null || m == null) return p;
            bool weekFell = FellUnrecorded(p.Week, m.WeekBefore), fiveFell = FellUnrecorded(p.Five, m.FiveBefore);
            if (!weekFell && !fiveFell) return p;
            var before = weekFell ? m.WeekBefore : m.FiveBefore;
            var after = weekFell ? p.Week : p.Five;
            // One reset clears both windows, so it came after the later one of the two readings before it.
            long from = weekFell && fiveFell ? Math.Max(before.CapturedAt, m.FiveBefore.CapturedAt) : before.CapturedAt;
            drop = new PlanDrop
            {
                Weekly = weekFell, From = from, To = after.CapturedAt, ResetsAt = after.ResetsAt, FromPct = before.UsedPct, ToPct = after.UsedPct,
                SuggestedAt = SuggestResetTime(from, after.CapturedAt, after.UsedPct, weekFell ? Memory().WeekBudgetUsd : Memory().FiveBudgetUsd)
            };
            return new PlanLimits { CapturedAt = p.CapturedAt, Five = fiveFell ? m.FiveBefore : p.Five, Week = weekFell ? m.WeekBefore : p.Week };
        }

        /// <summary>True when a window's % is clearly lower than the reading before it in the same window, and no reset
        /// between the two is recorded.</summary>
        bool FellUnrecorded(PlanWindow w, PlanWindow before) =>
            w != null && before != null && Math.Abs(w.ResetsAt - before.ResetsAt) <= SameWindowMs && before.CapturedAt < w.CapturedAt &&
            w.UsedPct <= before.UsedPct - DropPct && ResetIn(before.CapturedAt, w.CapturedAt) == 0;

        /// <summary>Walks back from the reading after the drop until the use reaches its % at the budget: the reset came
        /// just before that step. Without a budget, or when the use never reaches it: just after the reading before.</summary>
        long SuggestResetTime(long from, long to, double pctAfter, double budget)
        {
            long fallback = from + 60_000;
            if (budget <= 0) return Math.Min(fallback, to);
            double target = pctAfter / 100 * budget, sum = 0;
            foreach (var s in PlanSteps(from + 1, to + 1).OrderByDescending(x => x.Ts))
            {
                sum += PlanValue(s);
                if (sum >= target) return Math.Max(fallback, s.Ts - 60_000);
            }
            return Math.Min(fallback, to);
        }

        /// <summary>Learns the weekly reset and the budgets from a reading. Writes the file only when something changed.</summary>
        void Remember(PlanLimits plan)
        {
            if (plan == null) return;
            var m = Memory();
            bool changed = false;
            if (plan.Week != null && plan.Week.ResetsAt > 0 && plan.Week.ResetsAt != m.WeekAnchor) { m.WeekAnchor = plan.Week.ResetsAt; changed = true; }
            var five = ImpliedBudget(plan.Five, FiveHourMs);
            if (five.HasValue)
            {
                // One sample per window: a later reading in the same window replaces it (it has seen more use).
                // Same window within a minute: the reset time comes from the CLI and may drift a little between readings.
                int i = m.FiveSamples.FindIndex(x => Math.Abs(x.ResetsAt - plan.Five.ResetsAt) < 60_000);
                if (i < 0 || Math.Abs(m.FiveSamples[i].Budget - five.Value) >= 0.005)
                {
                    if (i >= 0) m.FiveSamples[i] = (plan.Five.ResetsAt, five.Value);
                    else
                    {
                        m.FiveSamples.Add((plan.Five.ResetsAt, five.Value));
                        m.FiveSamples.Sort((a, b) => a.ResetsAt.CompareTo(b.ResetsAt));
                        if (m.FiveSamples.Count > FiveSamplesKept) m.FiveSamples.RemoveRange(0, m.FiveSamples.Count - FiveSamplesKept);
                    }
                    m.FiveBudgetUsd = Median(m.FiveSamples.Select(x => x.Budget));
                    changed = true;
                }
            }
            var week = ImpliedBudget(plan.Week, WeekMs);
            if (week.HasValue && Math.Abs(week.Value - m.WeekBudgetUsd) >= 0.005) { m.WeekBudgetUsd = week.Value; changed = true; }
            if (changed) SaveMemory(m);
        }

        void SaveMemory(PlanMemory m)
        {
            try
            {
                Directory.CreateDirectory(C.DataDir);
                Store.WriteAtomic(PlanMemoryPath, JsonSerializer.Serialize(new
                {
                    version = 3, fableWeight = C.FableWeight, weekAnchor = m.WeekAnchor,
                    fiveBudgetUsd = Math.Round(m.FiveBudgetUsd, 4), weekBudgetUsd = Math.Round(m.WeekBudgetUsd, 4),
                    fiveSamples = m.FiveSamples.Select(x => new { resetsAt = x.ResetsAt, budgetUsd = Math.Round(x.Budget, 4) }),
                    planRates = C.PlanRates.Select(x => new { from = x.From, to = x.To, rate = x.Rate }),
                    excluded = (m.Excluded ?? S.ExcludedSids()).OrderBy(x => x, StringComparer.OrdinalIgnoreCase)
                }));
            }
            catch (Exception) { /* locked (AV/indexer): kept in memory, written on the next change */ }
        }

        /// <summary>A window of a reading. Its own capturedAt (newer status lines) wins over the reading's.</summary>
        static PlanWindow PlanWin(JsonElement r, string name, long readingAt)
        {
            if (!J.Obj(r, name, out var o) || !o.TryGetProperty("usedPct", out var u) || u.ValueKind != JsonValueKind.Number) return null;
            double pct = u.GetDouble();
            if (double.IsNaN(pct) || pct < 0) return null;
            long at = J.Num(o, "capturedAt");
            return new PlanWindow { UsedPct = pct, ResetsAt = J.Num(o, "resetsAt"), CapturedAt = at > 0 && at <= readingAt ? at : readingAt };
        }

        /// <summary>Fable models: claude-fable-*, and Mythos if it shows up.</summary>
        public static bool IsFableModel(string model) =>
            model != null && (model.StartsWith("claude-fable", StringComparison.OrdinalIgnoreCase) || model.IndexOf("mythos", StringComparison.OrdinalIgnoreCase) >= 0);

        /// <summary>A step's weight in the plan's % math: list value, times FableWeight for Fable, times the plan rate at
        /// its time (planRates). The plan limits count Fable faster per list-price dollar than other models. Budgets are
        /// in these weighted dollars; the page still shows the plain list value.</summary>
        double PlanValue(Step s) => S.Value(s) * ModelWeight(s) * C.PlanRateAt(s.Ts);
        double ModelWeight(Step s) => IsFableModel(s.Model) ? C.FableWeight : 1;

        /// <summary>The plan rate over a time range: the average by time.</summary>
        double AverageRate(long from, long to)
        {
            if (to <= from) return C.PlanRateAt(from);
            double sum = to - from;
            foreach (var p in C.PlanRates) sum += Math.Max(0, Math.Min(to, p.To) - Math.Max(from, p.From)) * (p.Rate - 1);
            return sum / (to - from);
        }

        /// <summary>What a whole window is worth at list prices: the value so far, and what is left of the budget with the
        /// same share of Fable as so far, at the plan rates of the time that is left.</summary>
        double ListBudget(double budget, double value, double planValue, double modelValue, long now, long end)
        {
            // The budget is used up: there is nothing left to convert.
            if (planValue >= budget) return value * budget / planValue;
            double weight = value > 0 ? modelValue / value : 1;
            return value + (budget - planValue) / (weight * AverageRate(now, end));
        }

        // ---------- recorded limit resets (data/plan-resets.json, written from the page) ----------
        // A plan can offer a one-time reset that clears the five-hour and weekly use (Fable included) without moving the
        // reset times. Nothing in the readings shows it, so the page records it. A window that holds a reset counts
        // its value from the reset on.

        public string PlanResetsPath => Path.Combine(C.DataDir, "plan-resets.json");
        /// <summary>Resets older than this are dropped: no window reaches back that far.</summary>
        const long ResetsKeptMs = 30L * 24 * 3600_000;
        List<long> _resets;
        DateTime _resetsMtime;

        /// <summary>Recorded resets, oldest first. Cached until the file changes.</summary>
        public List<long> PlanResets()
        {
            try
            {
                var fi = new FileInfo(PlanResetsPath);
                if (!fi.Exists) return _resets = new List<long>();
                if (_resets != null && fi.LastWriteTimeUtc == _resetsMtime) return _resets;
                using var doc = JsonDocument.Parse(File.ReadAllText(fi.FullName));
                var list = new List<long>();
                if (J.Arr(doc.RootElement, "resets", out var a))
                    foreach (var x in a.EnumerateArray()) if (x.ValueKind == JsonValueKind.Number && x.TryGetInt64(out var t) && t > 0) list.Add(t);
                list.Sort();
                _resetsMtime = fi.LastWriteTimeUtc;
                return _resets = list;
            }
            catch (Exception)
            {
                if (_resets != null) return _resets; // being replaced: keep the last good list
                // Damaged, and nothing read before: keep a copy, so the next recorded reset does not overwrite it unseen.
                try { File.Move(PlanResetsPath, PlanResetsPath + ".bad", true); } catch (Exception) { }
                return new List<long>();
            }
        }

        /// <summary>Latest recorded reset in (start, end], or 0.</summary>
        long ResetIn(long start, long end)
        {
            long r = 0;
            foreach (var t in PlanResets()) if (t > start && t <= end) r = t;
            return r;
        }

        /// <summary>Records a reset at a time in the last 7 days (not in the future), or removes one. Then learns again
        /// from the current reading, which may already be after the reset. False when the time is out of range or the
        /// file cannot be written.</summary>
        public bool ChangePlanReset(long at, bool remove)
        {
            long now = Now();
            if (at <= 0 || (!remove && (at > now + 60_000 || at < now - WeekMs))) return false;
            var list = new List<long>(PlanResets());
            if (remove) { if (list.RemoveAll(t => t == at) == 0) return true; }
            else if (!list.Contains(at)) list.Add(at);
            list = list.Where(t => t >= now - ResetsKeptMs).OrderBy(t => t).ToList();
            if (list.Count > ResetsKeptMax) list.RemoveRange(0, list.Count - ResetsKeptMax);
            try
            {
                Directory.CreateDirectory(C.DataDir);
                Store.WriteAtomic(PlanResetsPath, JsonSerializer.Serialize(new { resets = list }));
            }
            catch (Exception) { return false; }
            _resets = null;
            // Five-hour samples of windows that hold this time were learned without (or with) it. The current window's
            // sample comes back from the current reading below; older ones have no reading left, so they go.
            var m = Memory();
            if (m.FiveSamples.RemoveAll(x => at > x.ResetsAt - FiveHourMs && at <= x.ResetsAt) > 0)
            {
                m.FiveBudgetUsd = Median(m.FiveSamples.Select(x => x.Budget));
                SaveMemory(m);
            }
            LearnFromReading();
            return true;
        }
        const int ResetsKeptMax = 50;

        /// <summary>The steps with from &lt;= time &lt; to that count towards this account's plan: all but the excluded sessions.</summary>
        IEnumerable<Step> PlanSteps(long from, long to = long.MaxValue)
        {
            var excluded = S.ExcludedSids();
            var steps = S.StepsBetween(from, to);
            return excluded.Count == 0 ? steps : steps.Where(s => !excluded.Contains(s.Sid));
        }

        double ValueIn(long start, long end)
        {
            double v = 0;
            foreach (var s in PlanSteps(start, end)) v += PlanValue(s);
            return v;
        }

        /// <summary>
        /// Budget implied by a real reading: our own value in that window up to the reading, divided by the
        /// share the plan reported. Still valid after the window has reset. Null when the reading is too small.
        /// A recorded reset before the reading: the plan counts from the reset, so the value does too.
        /// </summary>
        double? ImpliedBudget(PlanWindow pw, long span)
        {
            long capturedAt = pw?.CapturedAt ?? 0;
            if (pw == null || pw.ResetsAt <= 0 || capturedAt <= 0 || pw.UsedPct < MinPctForBudget) return null;
            long upTo = Math.Min(capturedAt, pw.ResetsAt);
            long start = pw.ResetsAt - span;
            start = Math.Max(start, ResetIn(start, upTo));
            double v = ValueIn(start, upTo);
            return v > 0 ? v / (pw.UsedPct / 100) : (double?)null;
        }

        /// <summary>
        /// One plan window. With a current real reading: the plan's own bounds, and its % plus our value
        /// since the reading at the implied budget. Otherwise: the estimated bounds and value / budget.
        /// </summary>
        object WindowSummary(PlanWindow pw, long span, long estStart, long estEnd, bool estActive, double learned, double? cfgBudget, long now,
            bool fiveHour = false)
        {
            long capturedAt = pw?.CapturedAt ?? 0;
            // Budget: from the current reading, else the last good reading (plan memory), else config.
            // Five-hour: the memory's median over recent windows, which already holds the current reading.
            double? fromMemory = learned > 0 ? learned : (double?)null;
            double? implied = fiveHour ? fromMemory ?? ImpliedBudget(pw, span) : ImpliedBudget(pw, span) ?? fromMemory;
            double? budget = implied ?? (cfgBudget.HasValue && cfgBudget.Value > 0 ? cfgBudget : null);
            bool real = pw != null && pw.ResetsAt > now && capturedAt > 0;
            long start = real ? pw.ResetsAt - span : estStart, end = real ? pw.ResetsAt : estEnd;
            bool active = real || estActive;
            // A recorded reset in this window: count from it. After the reading, the reading's % is from before the reset.
            long reset = active ? ResetIn(start, Math.Min(now, end)) : 0;
            bool resetAfterReading = real && reset > capturedAt;
            long countFrom = Math.Max(start, reset), sinceFrom = resetAfterReading ? reset : capturedAt;

            // value and since: plain list value, shown on the page. planValue and planSince: weighted, for the % math.
            // modelValue: the list value with the Fable weight, without the plan rates.
            double value = 0, planValue = 0, modelValue = 0, weighted = 0, since = 0, planSince = 0; long raw = 0, steps = 0;
            bool hasFable = false, rated = false; // what made the plan value differ from the list value, for the tooltip
            if (active)
            {
                foreach (var s in PlanSteps(countFrom, end))
                {
                    hasFable |= IsFableModel(s.Model);
                    rated |= C.PlanRateAt(s.Ts) != 1;
                    double v = S.Value(s), pv = PlanValue(s);
                    value += v; planValue += pv; modelValue += v * ModelWeight(s); weighted += Store.Weighted(s); raw += s.Raw; steps++;
                    if (s.Ts >= sinceFrom) { since += v; planSince += pv; }
                }
            }
            double? pct;
            bool capped = false;
            if (resetAfterReading) pct = budget.HasValue ? planSince / budget.Value * 100 : (double?)null;
            else if (real)
            {
                pct = pw.UsedPct + (budget.HasValue ? planSince / budget.Value * 100 : 0);
                // Five-hour only: a projection over 100 % that the plan has not reported is more likely a bad budget than a real
                // overrun: show the reading itself and the use since it (the page adds "+").
                if (fiveHour && pct > 100 && pw.UsedPct < 100) { pct = pw.UsedPct; capped = true; }
            }
            else pct = budget.HasValue ? planValue / budget.Value * 100 : (double?)null;
            double rateNow = C.PlanRateAt(now);
            return new
            {
                active, start, end, valueUsd = Math.Round(value, 4), planValueUsd = Math.Round(planValue, 4), weighted = Math.Round(weighted), raw, steps,
                budgetUsd = budget.HasValue ? Math.Round(budget.Value, 2) : (double?)null,
                listBudgetUsd = budget.HasValue ? Math.Round(ListBudget(budget.Value, value, planValue, modelValue, now, end), 2) : (double?)null,
                budgetSource = implied.HasValue ? "plan" : budget.HasValue ? "config" : null,
                pct = pct.HasValue ? Math.Round(pct.Value, 1) : (double?)null,
                source = real ? "plan" : "estimate",
                planPct = real ? pw.UsedPct : (double?)null,
                capped, sinceUsd = real ? Math.Round(since, 4) : 0,
                capturedAt = real ? capturedAt : 0,
                resetAt = reset, resetAfterReading, hasFable, rated,
                rate = rateNow, rateUntil = rateNow != 1 ? C.PlanRates.First(x => now >= x.From && now < x.To).To : 0
            };
        }

        // ---------- versions of /api/live and /api/feed ----------
        // An answer has a version: a hash of all its inputs, and the time it was made. The page sends the version back, and
        // while the inputs are the same the answer is only "unchanged". Some values also move with the clock (rates, windows,
        // the state of a cache), so that holds for a short time only.

        /// <summary>How long an answer stands for the ones after it when no input changed, in ms.</summary>
        public const int UnchangedMs = 10_000;
        /// <summary>In every version, so none from before a restart counts: the config and the prices are read at the start.</summary>
        readonly string _run = Guid.NewGuid().ToString("N");

        /// <summary>True when a version has these inputs and its answer is younger than UnchangedMs. tick: Environment.TickCount64, which only goes forward.</summary>
        public static bool SameAnswer(string version, string inputs, long tick)
        {
            if (string.IsNullOrEmpty(version) || !version.StartsWith(inputs + "-", StringComparison.Ordinal)) return false;
            return long.TryParse(version.AsSpan(inputs.Length + 1), NumberStyles.None, CultureInfo.InvariantCulture, out var at) && tick >= at && tick - at < UnchangedMs;
        }

        static string VersionOf(string inputs, long tick) => inputs + "-" + tick.ToString(CultureInfo.InvariantCulture);

        /// <summary>Hash of a list of inputs. Each goes in with its length, so two lists never look the same.</summary>
        static string HashInputs(IEnumerable<object> inputs)
        {
            var sb = new StringBuilder();
            foreach (var x in inputs)
            {
                var s = x == null ? null : Convert.ToString(x, CultureInfo.InvariantCulture);
                sb.Append(s == null ? "-" : s.Length.ToString(CultureInfo.InvariantCulture)).Append(':').Append(s).Append('|');
            }
            return Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(sb.ToString()))).Substring(0, 32);
        }

        /// <summary>Everything the live view is made from, except the clock and the Git branch of a folder (GitInfo keeps that
        /// for 60 s anyway). What was read counts, not the state of the file: a file that cannot be read now then shows as
        /// changed when the read works again.</summary>
        string LiveInputs(List<LiveSession> live, object planJob, List<string> pins, long now, bool withExcluded)
        {
            var x = new List<object> { _run, S.Changes, LocalMidnight(now), withExcluded, pins.Count };
            x.AddRange(pins);
            x.Add(live.Count);
            foreach (var l in live)
                x.AddRange(new object[] { l.Pid, l.Sid, l.Name, l.Cwd, l.Status, l.Kind, l.Entry, l.StartedAt, l.UpdatedAt, l.StatusUpdatedAt, l.Owner });
            var excluded = S.ExcludedSids();
            x.Add(excluded.Count); x.AddRange(excluded);
            // These two are kept until the file has another time.
            x.Add(ReadPlanLimits() == null ? null : _planMtime.Ticks);
            x.Add(ReadModelLimits() == null ? null : _modelsMtime.Ticks);
            var resets = PlanResets();
            x.Add(resets.Count); x.AddRange(resets.Cast<object>());
            var m = Memory();
            x.AddRange(new object[] { m.WeekAnchor, m.FiveBudgetUsd, m.WeekBudgetUsd });
            x.Add(J.ToJson(planJob));
            return HashInputs(x);
        }

        // ---------- /api/live ----------

        public object Live() => Live(null);

        /// <summary>Live view data. pins: session ids the page keeps listed however long ago they ended. version: the one of the
        /// answer that the page shows (see SameAnswer).</summary>
        public object Live(IEnumerable<string> pins, string version = null) => Live(pins, version, Environment.TickCount64);

        public object Live(IEnumerable<string> pins, string version, long tick) => Live(pins, version, tick, Now());

        public object Live(IEnumerable<string> pins, string version, long tick, bool withExcluded) => Live(pins, version, tick, Now(), withExcluded);

        /// <summary>now: the time to make the answer for. withExcluded: see GroupCards. The cost follows the recent use, not the
        /// whole history: what is summed over all time comes from Totals, the rest from the steps and events of a time range.</summary>
        public object Live(IEnumerable<string> pins, string version, long tick, long now, bool withExcluded = false)
        {
            var pinList = (pins ?? Enumerable.Empty<string>()).ToList();
            // Read once: the version and the answer must be about the same state.
            var live = ReadLiveSessions();
            var planJob = PlanJob();
            var inputs = LiveInputs(live, planJob, pinList, now, withExcluded);
            if (SameAnswer(version, inputs, tick)) return new { unchanged = true, version, now };
            long midnight = LocalMidnight(now);
            var liveBySid = live.GroupBy(l => l.Sid).ToDictionary(g => g.Key, g => g.OrderByDescending(x => x.UpdatedAt).First());

            // Per-session aggregates over all time plus recent rates.
            var outLast5 = new Dictionary<string, long>();
            foreach (var s in S.StepsBetween(now - 5 * 60_000)) { outLast5.TryGetValue(s.Sid, out var o); outLast5[s.Sid] = o + s.Out; }
            (long raw, double value, long steps, long outLast5, long lastTs, string model, long ctx, long ctxTs, double[] mix) Agg(string sid)
            {
                var t = Totals(sid);
                if (t == null) return default;
                outLast5.TryGetValue(sid, out var o);
                return (t.Raw, t.Value, t.Steps, o, t.LastTs, t.Model, t.Ctx, t.CtxTs, t.Mix);
            }
            double todayValue = 0; long todayRaw = 0, todaySteps = 0;
            foreach (var s in S.StepsBetween(midnight)) { todayValue += S.Value(s); todayRaw += s.Raw; todaySteps++; }

            int prompts = 0, tools = 0, linesAdd = 0, linesDel = 0, compactions = 0;
            foreach (var e in S.EventsFrom(midnight))
            {
                switch (e.K)
                {
                    case 'p': prompts++; break;
                    case 't': tools++; break;
                    case 'c': compactions++; break;
                    case 'e': linesAdd += e.Add; linesDel += e.Del; break;
                }
            }

            var sessions = new List<object>();
            var shown = new HashSet<string>();
            CacheInfo Cache(string sid) => CacheState(Totals(sid)?.Cache, now);
            // A new array each time: the ones of the sessions are kept.
            double[] AddMix(double[] x, double[] y) => x == null ? y : y == null ? x : x.Zip(y, (p, q) => p + q).ToArray();
            var cards = GroupCards(liveBySid, pinList, now, withExcluded: withExcluded);
            (long raw, double value, long steps, long outLast5, long lastTs, string model, long ctx, long ctxTs, double[] mix) Combined(string sid, out int parts)
            {
                var a = Agg(sid);
                var chat = cards.Parts(sid);
                parts = chat.Count;
                foreach (var older in chat.Skip(1))
                {
                    var pa = Agg(older);
                    a.raw += pa.raw; a.value += pa.value; a.steps += pa.steps; a.mix = AddMix(a.mix, pa.mix);
                }
                return a;
            }
            object ForkLabel(string sid)
            {
                if (!cards.Parents.TryGetValue(sid, out var p) || p.kind != "fork") return null;
                S.Sessions.TryGetValue(p.sid, out var pm);
                var name = liveBySid.TryGetValue(p.sid, out var pl) && !string.IsNullOrEmpty(pl.Name) ? pl.Name : pm?.Name ?? Store.ProjectName(pm?.Cwd);
                return new { sid = p.sid, name, projectKey = Store.ProjectKey(S.ProjCwd(p.sid, pm?.Cwd)), cwdKey = Store.ProjectKey(pm?.Cwd) };
            }
            List<string> PinsOf(string sid) => cards.Pins.TryGetValue(sid, out var list) ? list : new List<string>();
            (long raw, double value, long steps, long outLast5, long lastTs, string model, long ctx, long ctxTs, double[] mix) CardTotals(string sid, out int parts, out int forks)
            {
                var a = Combined(sid, out parts);
                forks = 0;
                if (!cards.Folds.TryGetValue(sid, out var list)) return a;
                foreach (var f in list)
                {
                    if (cards.Apart(f, sid)) continue;
                    var fa = Combined(f, out _);
                    a.raw += fa.raw; a.value += fa.value; a.steps += fa.steps; a.mix = AddMix(a.mix, fa.mix);
                    if (liveBySid.ContainsKey(f)) a.outLast5 += fa.outLast5;
                    if (!cards.Helpers.Contains(f)) forks++;
                }
                return a;
            }
            object HelpersOf(string card) => HelpersIn(cards, liveBySid, card);
            foreach (var l in liveBySid.Values.Where(x => !cards.Folded.Contains(x.Sid)).OrderByDescending(x => x.UpdatedAt))
            {
                var a = CardTotals(l.Sid, out var lparts, out var lforks);
                S.Sessions.TryGetValue(l.Sid, out var m);
                sessions.Add(SessionRow(l.Sid, true, l.Name ?? m?.Name, l.Cwd ?? m?.Cwd, l.Status, StatusGroup(l.Status), l.Kind, l.Entry ?? m?.Entry,
                    m?.Branch, l.StartedAt, Math.Max(l.UpdatedAt, a.lastTs), a, S.LastPrompt(l.Sid), l.Pid, Cache(l.Sid),
                    lparts, ForkLabel(l.Sid), PinsOf(l.Sid), lforks, HelpersOf(l.Sid)));
                shown.Add(l.Sid);
            }
            // A card is as recent as its latest fork, so a fork's use does not drop out of the list with an older main session.
            long LastUse(SessMeta x) => !cards.Folds.TryGetValue(x.Sid, out var list) ? x.Last
                : Math.Max(x.Last, list.Max(f => S.Sessions.TryGetValue(f, out var fm) ? fm.Last : 0));
            // Ended: every pinned one, then the latest of the last 7 days (pins do not use up those places).
            // Excluded sessions have a list of their own, so they do not push other sessions out.
            // One without a single step used nothing: no card. The excluded ones are all counted in their summary.
            var cardsLeft = cards.Recent.Where(x => !cards.Folded.Contains(x.Sid) && (cards.Excluded.Contains(x.Sid) || CardTotals(x.Sid, out _, out _).steps > 0))
                .OrderByDescending(LastUse).ToList();
            var excludedCards = cardsLeft.Where(x => cards.Excluded.Contains(x.Sid)).ToList();
            // A card that includes excluded sessions stays past the limit: they are not in the list of the excluded ones then.
            bool HoldsExcluded(string sid) => withExcluded && cards.Folds.TryGetValue(sid, out var list) && list.Any(cards.Excluded.Contains);
            foreach (var m in cards.Ended.Where(x => cards.Pins.ContainsKey(x.Sid)).Concat(cardsLeft.Where(x => !cards.Excluded.Contains(x.Sid)).Where((x, i) => i < RecentEndedMax || HoldsExcluded(x.Sid)))
                         .Concat(excludedCards.Take(RecentEndedMax)))
            {
                var a = CardTotals(m.Sid, out var eparts, out var eforks);
                sessions.Add(SessionRow(m.Sid, false, m.Name, m.Cwd, "ended", "ended", null, m.Entry, m.Branch, m.First, m.Last, a,
                    S.LastPrompt(m.Sid), 0, Cache(m.Sid), eparts, ForkLabel(m.Sid), PinsOf(m.Sid), eforks, HelpersOf(m.Sid)));
            }

            // Token heat: output and cache-read tokens per minute for the last hour.
            var outPerMin = new long[60];
            var crPerMin = new long[60];
            long hourAgo = now - 60 * 60_000;
            foreach (var s in S.StepsBetween(hourAgo, now + 1))
            {
                int idx = 59 - (int)((now - s.Ts) / 60_000);
                if (idx < 0 || idx > 59) continue;
                outPerMin[idx] += s.Out; crPerMin[idx] += s.Cr;
            }
            double current = (outPerMin[57] + outPerMin[58] + outPerMin[59]) / 3.0;
            int peakIdx = Array.IndexOf(outPerMin, outPerMin.Max());
            long peakTs = outPerMin[peakIdx] > 0 ? now - (59 - peakIdx) * 60_000L : 0;

            // Files touched today.
            var rootOf = new Dictionary<string, string>();
            string RootCached(string sid) { if (!rootOf.TryGetValue(sid, out var r)) rootOf[sid] = r = S.RootOf(sid); return r; }
            var touched = S.EventsFrom(midnight).Where(e => e.K == 'e' && !Store.IsForgottenFile(e.File))
                .GroupBy(e => e.File, StringComparer.OrdinalIgnoreCase)
                .OrderByDescending(g => g.Max(x => x.Ts)).Take(30)
                .Select(g => new
                {
                    file = RedactPath(g.Key), folder = FolderKey(g.Key, null), name = RedactPath(Path.GetFileName(g.Key)), add = g.Sum(x => x.Add), del = g.Sum(x => x.Del),
                    ts = g.Max(x => x.Ts), roots = g.Select(x => RootCached(x.Sid)).Distinct().ToList(),
                    projectKey = Store.ProjectKey(S.ProjCwd(g.First().Sid, S.Sessions.TryGetValue(g.First().Sid, out var mk) ? mk.Cwd : null)),
                    project = S.ProjectLabel(S.ProjCwd(g.First().Sid, S.Sessions.TryGetValue(g.First().Sid, out var mm) ? mm.Cwd : null))
                })
                .ToList();

            var plan = CurrentPlan(out var drop);
            Remember(plan);
            // A drop the user can still record: its window has not reset yet.
            if (drop != null && drop.ResetsAt <= now) drop = null;
            var mem = Memory();
            var five = CurrentFiveHourWindow(now, plan?.Five?.ResetsAt ?? 0);
            var week = CurrentWeek(now);
            var groups = live.Where(l => !cards.Folded.Contains(l.Sid)).GroupBy(l => StatusGroup(l.Status)).ToDictionary(g => g.Key, g => g.Count());

            return new
            {
                now, version = VersionOf(inputs, tick), serverStart = ServerStart,
                windows = new
                {
                    fiveHour = WindowSummary(plan?.Five, FiveHourMs, five.start, five.end, five.end > 0, mem.FiveBudgetUsd, C.FiveHourBudgetUsd, now, fiveHour: true),
                    weekly = WindowSummary(plan?.Week, WeekMs, week.start, week.end, true, mem.WeekBudgetUsd, C.WeeklyBudgetUsd, now),
                    planDrop = drop == null ? null : new { weekly = drop.Weekly, from = drop.From, to = drop.To, fromPct = drop.FromPct, toPct = drop.ToPct, suggestedAt = drop.SuggestedAt },
                    weeklyAnchorSet = mem.WeekAnchor > 0 || J.ParseTs(C.WeeklyResetAnchorUtc) > 0 || (plan?.Week != null && plan.Week.ResetsAt > now),
                    models = ModelSummaries(now, drop != null),
                    fableWeight = C.FableWeight,
                    // Recorded limit resets of the last 7 days, so the page can offer to remove one.
                    planResets = PlanResets().Where(t => t > now - WeekMs).ToList()
                },
                planJob,
                counts = new
                {
                    working = groups.TryGetValue("working", out var w) ? w : 0,
                    idle = groups.TryGetValue("idle", out var i) ? i : 0,
                    waiting = groups.TryGetValue("waiting", out var wt) ? wt : 0
                },
                today = new { prompts, toolCalls = tools, linesAdded = linesAdd, linesRemoved = linesDel, compactions, valueUsd = Math.Round(todayValue, 4), raw = todayRaw, steps = todaySteps },
                sessions,
                // All ended excluded sessions of the last 7 days, also those past the card limit.
                excludedSummary = new { label = C.ExcludedSessionsLabel, count = excludedCards.Count, valueUsd = Math.Round(excludedCards.Sum(x => CardTotals(x.Sid, out _, out _).value), 4) },
                heat = new { outPerMin, crPerMin, current = Math.Round(current), peak = outPerMin.Max(), peakTs, thresholds = C.HeatThresholds },
                touched,
                store = new { steps = S.Steps.Count, events = S.Events.Count, sessions = S.Sessions.Count }
            };
        }

        /// <summary>Which sessions share a card. The cards and the session panel both add up what this says, so their numbers agree.</summary>
        sealed class CardGroups
        {
            public HashSet<string> Excluded;
            public Dictionary<string, (string sid, string kind)> Parents;
            /// <summary>Pins by the session that shows them.</summary>
            public Dictionary<string, List<string>> Pins;
            /// <summary>Ended sessions, latest first, and those of them that can have a card without a pin.</summary>
            public List<SessMeta> Ended, Recent;
            /// <summary>What folds into a card: ended forks, and helpers. By the session of the card.</summary>
            public Dictionary<string, List<string>> Folds = new Dictionary<string, List<string>>();
            /// <summary>All that folds into some card, and the helpers (or what came from one) among them.</summary>
            public HashSet<string> Folded = new HashSet<string>(), Helpers = new HashSet<string>();
            /// <summary>The session's transcript and the older ones that it continues, newest first.</summary>
            public Func<string, List<string>> Parts;
            /// <summary>The transcript that shows a chat.</summary>
            public Func<string, string> NewestOf;

            /// <summary>An excluded session on a normal card: it is listed there, but adds nothing to the numbers.</summary>
            public bool Apart(string sid, string card) => !WithExcluded && Excluded.Contains(sid) && !Excluded.Contains(card);
            public bool WithExcluded;
        }

        /// <summary>also: a session to group as if it had a card, for one that is too old for the list. withExcluded: an excluded
        /// helper counts in the card of the normal session that started it, as any other helper. The plan gauges never count it.</summary>
        CardGroups GroupCards(Dictionary<string, LiveSession> liveBySid, IEnumerable<string> pins, long now, string also = null, bool withExcluded = false)
        {
            // Forks and continued chats. An ended older transcript folds into the card of the chat that continues it;
            // a fork keeps its own card with a label.
            var excluded = S.ExcludedSids();
            var (parents, heir) = Chats(excluded);
            var g = new CardGroups { Excluded = excluded, Parents = parents, WithExcluded = withExcluded };
            var continued = new HashSet<string>(heir.Keys);
            List<string> Parts(string sid)
            {
                var parts = new List<string> { sid };
                for (var cur = sid; parents.TryGetValue(cur, out var p) && p.kind == "continuation" && heir.TryGetValue(p.sid, out var h) && h == cur
                         && !parts.Contains(p.sid) && !liveBySid.ContainsKey(p.sid); cur = p.sid) parts.Add(p.sid);
                return parts;
            }
            // The transcript that shows a chat: the newest one that continues it, unless the older one is running.
            string NewestOf(string sid)
            {
                var seen = new HashSet<string> { sid };
                while (!liveBySid.ContainsKey(sid) && heir.TryGetValue(sid, out var next) && seen.Add(next)) sid = next;
                return sid;
            }
            // Pins by the session that shows them. A pinned chat that went on in a newer transcript shows there.
            var pinsBySid = new Dictionary<string, List<string>>();
            foreach (var pin in pins.Distinct())
            {
                if (string.IsNullOrEmpty(pin)) continue;
                var target = NewestOf(pin);
                if (!liveBySid.ContainsKey(target) && S.Sessions.TryGetValue(target, out var pm) && pm.IsForgotten) continue;
                if (!pinsBySid.TryGetValue(target, out var list)) { list = new List<string>(); pinsBySid[target] = list; }
                list.Add(pin);
            }
            // Ended sessions that can have a card of their own: pinned, or ended in the last 7 days.
            // A plugin's own background runs are never listed, neither while they run (ReadLiveSessions) nor after.
            var ended = S.Sessions.Values.Where(x => !liveBySid.ContainsKey(x.Sid) && !S.IsPluginDataCwd(S.ProjCwd(x.Sid, x.Cwd)))
                .OrderByDescending(x => x.Last).ToList();
            // A forgotten one has no card, but its use still counts in the card that it folds into.
            var recent = ended.Where(x => !x.IsForgotten && !pinsBySid.ContainsKey(x.Sid) && !continued.Contains(x.Sid) && x.Last >= now - RecentEndedMs && x.File != null).ToList();
            var visible = new HashSet<string>(liveBySid.Keys.Concat(pinsBySid.Keys).Concat(recent.Select(x => x.Sid)));
            if (also != null) visible.Add(NewestOf(also));
            // An ended fork folds into its main session's card, whatever its age (so the total does not drop when the fork gets old).
            // Forks of forks go to the top-most session that has a card. Running and pinned forks keep their own card.
            string ForkTarget(string sid)
            {
                string top = null;
                bool fork = false;
                var seen = new HashSet<string>();
                for (var cur = sid; seen.Add(cur) && parents.TryGetValue(cur, out var p); cur = p.sid)
                {
                    if (p.kind == "fork") fork = true;
                    var card = NewestOf(p.sid);
                    if (fork && card != sid && visible.Contains(card)) top = card;
                }
                return top;
            }
            // A helper (see FindOwners) folds into the card of the session that started it, running or ended. One that waits for
            // the user, or is pinned, keeps its own card. An excluded one that runs folds into a normal card too, but adds nothing to
            // its totals; when it has ended, it is in the list of the excluded ones.
            var host = new Dictionary<string, (string sid, bool helper)>();
            bool SameList(string x, string y) => excluded.Contains(x) == excluded.Contains(y) || (withExcluded && excluded.Contains(x));
            foreach (var l in liveBySid.Values)
                if (l.Owner != null && liveBySid.ContainsKey(l.Owner) && !pinsBySid.ContainsKey(l.Sid) && StatusGroup(l.Status) != "waiting" && (SameList(l.Sid, l.Owner) || g.Apart(l.Sid, l.Owner)))
                    host[l.Sid] = (l.Owner, true);
            foreach (var m in ended)
            {
                if (pinsBySid.ContainsKey(m.Sid) || continued.Contains(m.Sid)) continue;
                var target = ForkTarget(m.Sid);
                bool helper = target == null && (target = HelperTarget(m.Sid)) != null;
                if (target != null) host[m.Sid] = (target, helper);
            }
            // The nearest session with a card above an ended helper, or above what came from one. The sessions between them can be too old for a card.
            string HelperTarget(string sid)
            {
                bool helper = false;
                var seen = new HashSet<string>();
                for (var cur = sid; cur != null && seen.Add(cur);)
                {
                    var up = S.Sessions.TryGetValue(cur, out var m) ? m.HelperOf : null;
                    if (up != null) helper = true; else up = S.ParentOf(cur).Item1;
                    cur = up;
                    var card = cur == null ? null : NewestOf(cur);
                    if (helper && card != null && card != sid && visible.Contains(card)) return SameList(sid, card) ? card : null;
                }
                return null;
            }
            // The card that a session ends up in: a helper can have forks and helpers of its own.
            foreach (var sid in liveBySid.Keys.Concat(ended.Select(x => x.Sid)).Where(host.ContainsKey))
            {
                var seen = new HashSet<string>();
                bool helper = false;
                var card = sid;
                while (seen.Add(card) && host.TryGetValue(card, out var h)) { helper |= h.helper; card = h.sid; }
                if (host.ContainsKey(card)) continue; // a circle
                if (g.Apart(sid, card) && !liveBySid.ContainsKey(sid)) continue; // ended: in the list of the excluded ones
                if (!g.Folds.TryGetValue(card, out var list)) { list = new List<string>(); g.Folds[card] = list; }
                list.Add(sid); g.Folded.Add(sid);
                if (helper) g.Helpers.Add(sid);
            }
            g.Pins = pinsBySid; g.Ended = ended; g.Recent = recent; g.Parts = Parts; g.NewestOf = NewestOf;
            return g;
        }

        /// <summary>The helpers in a card. keys: what the page needs to see whether one of them is incognito.</summary>
        object HelpersIn(CardGroups g, Dictionary<string, LiveSession> liveBySid, string card)
        {
            var all = g.Folds.TryGetValue(card, out var list) ? list.Where(g.Helpers.Contains).ToList() : new List<string>();
            if (all.Count == 0) return null;
            var running = all.Where(liveBySid.ContainsKey).Select(x => liveBySid[x]).OrderBy(x => x.StartedAt).ToList();
            return new
            {
                live = running.Count, working = running.Count(x => StatusGroup(x.Status) == "working"), ended = all.Count - running.Count, apart = all.Count(x => g.Apart(x, card)),
                list = running.Take(20).Select(x => new { name = !string.IsNullOrEmpty(x.Name) ? x.Name : (S.Sessions.TryGetValue(x.Sid, out var hm) ? hm.Name : null) ?? "(untitled)", group = StatusGroup(x.Status) }).ToList(),
                keys = KeysOf(liveBySid, all.SelectMany(g.Parts).Distinct())   // the amount has their older transcripts too
            };
        }

        /// <summary>The excluded sessions that a normal card counts, or could count. Null when there are none.</summary>
        object ExcludedIn(string sid, CardGroups cards, Dictionary<string, LiveSession> liveBySid, List<string> pins, long now)
        {
            if (cards.Excluded.Count == 0 || cards.Excluded.Contains(sid)) return null;
            var all = cards.WithExcluded ? cards : GroupCards(liveBySid, pins, now, sid, true);
            var list = all.Folds.TryGetValue(sid, out var folds) ? folds.Where(cards.Excluded.Contains).ToList() : new List<string>();
            if (list.Count == 0) return null;
            var sids = list.SelectMany(all.Parts).Distinct().ToList();
            return new { label = C.ExcludedSessionsLabel, included = cards.WithExcluded, count = list.Count, valueUsd = Math.Round(sids.Sum(x => Totals(x)?.Value ?? 0), 4), keys = KeysOf(liveBySid, sids) };
        }

        /// <summary>What the page needs to see whether one of these sessions is incognito or in a hidden project.</summary>
        object KeysOf(Dictionary<string, LiveSession> liveBySid, IEnumerable<string> sids)
        {
            string CwdOf(string sid) => liveBySid.TryGetValue(sid, out var l) && l.Cwd != null ? l.Cwd : S.Sessions.TryGetValue(sid, out var m) ? m.Cwd : null;
            return sids.Select(x => (root: S.RootOf(x), projectKey: Store.ProjectKey(S.ProjCwd(x, CwdOf(x))), cwdKey: Store.ProjectKey(CwdOf(x)))).Distinct()
                .Select(x => new { x.root, x.projectKey, x.cwdKey }).ToList();
        }

        /// <summary>What a session's steps add up to, or null when it has none. Kept until one of its steps is new or changed (the
        /// store drops it then), and counted again from all of its steps, in the same order, so the sums are the same to the last bit.</summary>
        SessionTotals Totals(string sid)
        {
            var own = S.StepsOf(sid);
            if (own == null) return null;
            if (own.Totals != null) return own.Totals;
            var t = new SessionTotals();
            foreach (var s in own.Steps)
            {
                t.Raw += s.Raw; t.Value += S.Value(s); t.Steps++;
                if (s.Ts >= t.LastTs) { t.LastTs = s.Ts; t.Model = s.Model; }
                if (!s.Agent && s.Ts >= t.CtxTs) { t.Ctx = s.Context; t.CtxTs = s.Ts; }
                var parts = S.ValueParts(s);
                for (int i = 0; i < t.Mix.Length; i++) t.Mix[i] += parts[i];
            }
            t.Cache = CacheHistoryOf(own.Steps.Where(s => !s.Agent));
            return own.Totals = t;
        }

        object SessionRow(string sid, bool live, string name, string cwd, string status, string group, string kind, string entry, string branch,
            long started, long last, (long raw, double value, long steps, long outLast5, long lastTs, string model, long ctx, long ctxTs, double[] mix) a, long lastPrompt, int pid,
            CacheInfo cache, int parts, object forkOf, List<string> pins, int forks, object helpers)
        {
            bool git = InGitRepo(cwd);
            var mix = a.mix ?? new double[4];
            return new
            {
                sid, live, pid, name = string.IsNullOrEmpty(name) ? "(untitled)" : name, cwd, project = S.ProjectLabel(S.ProjCwd(sid, cwd)),
                projectKey = Store.ProjectKey(S.ProjCwd(sid, cwd)), cwdKey = Store.ProjectKey(cwd), status, group, kind, entry, git, branch = BranchLabel(cwd, branch), startedAt = started, lastActivity = last, lastPrompt,
                raw = a.raw, valueUsd = Math.Round(a.value, 4), steps = a.steps, outPerMin = Math.Round(a.outLast5 / 5.0), model = a.model, context = a.ctx,
                // What valueUsd consists of.
                valueMix = MixOut(mix),
                cache = cache.ToJson(),
                parts, forkOf, pins, forks, helpers, excluded = S.IsExcluded(sid),
                // Shared by a chat and all its forks and continuations.
                root = S.RootOf(sid)
            };
        }

        // ---------- git or not ----------

        readonly System.Collections.Concurrent.ConcurrentDictionary<string, (long at, bool git, string branch)> _gitDirCache =
            new System.Collections.Concurrent.ConcurrentDictionary<string, (long, bool, string)>(StringComparer.OrdinalIgnoreCase);

        static readonly System.Collections.Concurrent.ConcurrentDictionary<string, bool> _netRoot =
            new System.Collections.Concurrent.ConcurrentDictionary<string, bool>(StringComparer.OrdinalIgnoreCase);

        /// <summary>
        /// UNC path, device path, or a drive letter mapped to a share. Those are skipped: slow, and not ours. Only a
        /// plain drive path that Windows calls local counts as local; what cannot be judged counts as network.
        /// </summary>
        public static bool IsNetworkPath(string path)
        {
            if (string.IsNullOrEmpty(path)) return false;
            var p = path.Trim().Replace('/', '\\');
            // \\host\share, and the device forms \\?\, \\.\ and \??\ that can also name a share.
            if (p.StartsWith(@"\\") || p.StartsWith(@"\??\")) return true;
            if (!OperatingSystem.IsWindows()) return false;
            if (p.Length < 2 || p[1] != ':') return false; // relative, or on the current drive
            if (!char.IsAsciiLetter(p[0])) return true;
            return _netRoot.GetOrAdd(p.Substring(0, 2) + "\\", r =>
            {
                try { return new DriveInfo(r).DriveType == DriveType.Network; } catch (Exception) { return true; }
            });
        }

        /// <summary>True when the folder or a parent has .git. See GitInfo.</summary>
        public bool InGitRepo(string cwd) => GitInfo(cwd).git;

        /// <summary>
        /// Repo state of a folder from the file system, no git process: is there a .git in it or a parent (a folder,
        /// or a file for worktrees), and the branch from HEAD ("detached" for a bare commit). Only the session's own
        /// folder counts, so a commit into another repo does not make a session a repo session. Cached for 60 s.
        /// </summary>
        public (bool git, string branch) GitInfo(string cwd)
        {
            // Not a full path: it would be looked for in the dashboard's own folder.
            if (string.IsNullOrEmpty(cwd) || IsNetworkPath(cwd) || !Path.IsPathFullyQualified(cwd)) return (false, null);
            long now = Now();
            if (_gitDirCache.TryGetValue(cwd, out var c) && now - c.at < 60_000) return (c.git, c.branch);
            bool git = false; string branch = null;
            try
            {
                for (var d = new DirectoryInfo(cwd); d != null; d = d.Parent)
                {
                    var g = Path.Combine(d.FullName, ".git");
                    string gitDir = null;
                    if (Directory.Exists(g)) gitDir = g;
                    else if (File.Exists(g))
                    {
                        // Worktree: ".git" is a file with "gitdir: <path>".
                        var line = File.ReadAllText(g).Trim();
                        if (line.StartsWith("gitdir:")) gitDir = Path.GetFullPath(Path.Combine(d.FullName, line.Substring(7).Trim()));
                        // A .git file must not point the dashboard at a share (SMB connect leaks an NTLM hash).
                        if (gitDir == null || IsNetworkPath(gitDir) || IsNetworkPath(line.Substring(7).Trim())) gitDir = "";
                    }
                    if (gitDir == null) continue;
                    git = true;
                    var head = gitDir.Length > 0 ? Path.Combine(gitDir, "HEAD") : null;
                    if (head != null && File.Exists(head))
                    {
                        var h = File.ReadAllText(head).Trim();
                        branch = h.StartsWith("ref: refs/heads/") ? h.Substring(16) : h.Length > 0 ? "detached" : null;
                    }
                    break;
                }
            }
            catch (Exception) { /* unreadable: keep what we found */ }
            _gitDirCache[cwd] = (now, git, branch);
            return (git, branch);
        }

        /// <summary>
        /// True when a config file includes other files (an include can pull in a file from anywhere), or has a value
        /// that names a share (core.worktree, core.excludesFile and more make git connect to it). Git itself reads the
        /// file, from a neutral folder and without following includes, so no way of writing a value can hide it.
        /// </summary>
        static bool ConfigUnsafe(string file)
        {
            var r = Git(Environment.SystemDirectory, "config", "-f", file, "--no-includes", "-z", "--list");
            if (r.code != 0) return true; // not readable as config: do not let git try
            foreach (var item in r.output.Split('\0', StringSplitOptions.RemoveEmptyEntries))
            {
                var kv = item.Split('\n', 2);
                if (kv[0].StartsWith("include.") || kv[0].StartsWith("includeif.")) return true;
                if (kv.Length > 1 && IsNetworkPath(kv[1])) return true;
            }
            return false;
        }

        /// <summary>Alternate object stores: git follows them from store to store. A quoted entry can hide its slashes, so it counts.</summary>
        static bool AlternatesOnNetwork(string objects, int depth)
        {
            var file = Path.Combine(objects, "info", "alternates");
            if (!File.Exists(file)) return false;
            if (depth > 5) return true;
            foreach (var raw in File.ReadAllLines(file))
            {
                var l = raw.Trim();
                if (l.Length == 0 || l[0] == '#') continue;
                if (l[0] == '"' || IsNetworkPath(l)) return true;
                var next = Path.GetFullPath(Path.Combine(objects, l));
                if (IsNetworkPath(next) || AlternatesOnNetwork(next, depth + 1)) return true;
            }
            return false;
        }

        /// <summary>
        /// Why git must not run for a folder, or null. Git would connect to a share when the repo keeps its data on one
        /// (through a .git file, commondir or alternates), or when its own config names one or includes other files.
        /// Every parent is checked, as git walks up past a .git that it does not accept.
        /// </summary>
        static string GitRefusal(string cwd)
        {
            const string net = "Network path: diff skipped";
            try
            {
                for (var d = new DirectoryInfo(cwd); d != null; d = d.Parent)
                {
                    var g = Path.Combine(d.FullName, ".git");
                    if (File.Exists(g))
                    {
                        var line = File.ReadAllText(g).Trim();
                        if (!line.StartsWith("gitdir:")) continue;
                        var target = line.Substring(7).Trim();
                        if (IsNetworkPath(target)) return net;
                        g = Path.GetFullPath(Path.Combine(d.FullName, target));
                        if (IsNetworkPath(g)) return net;
                    }
                    else if (!Directory.Exists(g)) continue;
                    var common = g;
                    var commonFile = Path.Combine(g, "commondir");
                    if (File.Exists(commonFile))
                    {
                        var target = File.ReadAllText(commonFile).Trim();
                        if (IsNetworkPath(target)) return net;
                        common = Path.GetFullPath(Path.Combine(g, target));
                        if (IsNetworkPath(common)) return net;
                    }
                    if (AlternatesOnNetwork(Path.Combine(common, "objects"), 0)) return net;
                    foreach (var cfg in new[] { Path.Combine(common, "config"), Path.Combine(g, "config.worktree"), Path.Combine(common, "config.worktree") })
                        if (File.Exists(cfg) && ConfigUnsafe(cfg)) return "Diff skipped: this repository's Git config includes other files or names a network path";
                }
                return null;
            }
            catch (Exception) { return net; } // unreadable: do not let git try
        }

        /// <summary>
        /// Branch to show: none outside a repo (Claude Code logs "HEAD" there too). Inside a repo the branch read
        /// from HEAD wins, because the transcript's gitBranch belongs to the folder the session started in.
        /// </summary>
        string BranchLabel(string cwd, string logged)
        {
            var gi = GitInfo(cwd);
            if (!gi.git) return null;
            if (!string.IsNullOrEmpty(gi.branch)) return gi.branch;
            if (string.IsNullOrEmpty(logged)) return null;
            return logged == "HEAD" ? "detached" : logged;
        }

        // ---------- /api/feed ----------

        // Every pattern has a match timeout: Redact runs on transcript text, partly under the server lock.
        static readonly TimeSpan RxTimeout = TimeSpan.FromMilliseconds(250);
        static Regex Rx(string pattern) => new Regex(pattern, RegexOptions.Compiled | RegexOptions.CultureInvariant, RxTimeout);


        const string Mark = "[redacted]";

        static readonly Regex[] SecretPatterns =
        {
            Rx(@"sk-ant-[A-Za-z0-9_\-]{8,}"),
            Rx(@"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}"),
            Rx(@"github_pat_[A-Za-z0-9_]{20,}"),
            Rx(@"\bAKIA[0-9A-Z]{16}\b"),
            Rx(@"\bxox[abprs]-[A-Za-z0-9\-]{10,}"),
            Rx(@"\bxapp-[A-Za-z0-9\-]{10,}"),
            Rx(@"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"),
            Rx(@"\bsk-(?:proj-|live_|test_)?[A-Za-z0-9_\-]{20,}"),
            Rx(@"\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"),
            Rx(@"\bAIza[0-9A-Za-z_\-]{30,}"),
            Rx(@"\bglpat-[A-Za-z0-9_\-]{16,}"),
            Rx(@"\bnpm_[A-Za-z0-9]{30,}"),
            Rx(@"\bhf_[A-Za-z0-9]{30,}"),
            Rx(@"\bSG\.[A-Za-z0-9_\-]{16,}\.[A-Za-z0-9_\-]{16,}"),
            Rx(@"\bpypi-[A-Za-z0-9_\-]{30,}"),
            Rx(@"\bdo[opr]_v1_[A-Za-z0-9]{30,}"),
            Rx(@"\bshp(?:at|ca|pa|ss)_[A-Za-z0-9]{30,}"),
            Rx(@"\bya29\.[A-Za-z0-9_\-.]{20,}"),
            Rx(@"\bgsk_[A-Za-z0-9]{30,}"),
            Rx(@"\bwhsec_[A-Za-z0-9+/=]{20,}"),
        };
        // The address of a chat webhook: its path is the secret.
        static readonly Regex Webhook = Rx(@"(?i)(\bhooks\.[a-z0-9\-]{1,40}\.com/(?:services|workflows|triggers)/|/api/webhooks/[0-9]{5,}/)[A-Za-z0-9_/\-]{20,}");

        /// <summary>Builds the masked text: the parts between the cuts, and one mark for each cut. The cuts come in order.</summary>
        sealed class Masked
        {
            readonly string _s;
            StringBuilder _sb;
            int _copied, _markEnd = -1;
            public Masked(string s) { _s = s; }
            public void Cut(int from, int to)
            {
                if (to <= _copied) return;
                if (from < _copied) from = _copied;
                _sb ??= new StringBuilder(_s.Length);
                // A cut right after the last one shares its mark.
                if (!(from == _copied && _markEnd == _copied)) _sb.Append(_s, _copied, from - _copied).Append(Mark);
                _copied = _markEnd = to;
            }
            public override string ToString() => _sb == null ? _s : _sb.Append(_s, _copied, _s.Length - _copied).ToString();
        }

        static bool IsIndent(char c) => c == ' ' || c == '\t' || c == '\v' || c == '\f';
        static bool IsSpace(char c) => c == ' ' || c == '\t' || c == '\v' || c == '\f' || c == '\r' || c == '\n';
        static int LineStart(string s, int i) => i <= 0 ? 0 : s.LastIndexOf('\n', i - 1) + 1;
        /// <summary>The end of the line, before its line break.</summary>
        static int LineEnd(string s, int i)
        {
            int e = s.IndexOf('\n', i);
            if (e < 0) e = s.Length;
            return e > i && s[e - 1] == '\r' ? e - 1 : e;
        }
        static int SkipIndent(string s, int i) { while (i < s.Length && IsIndent(s[i])) i++; return i; }

        // ---------- key blocks ----------

        const string KeyBlockName = "[A-Z ]*" + "PRIVATE KEY(?: BLOCK)?-----";
        static readonly Regex KeyBlockBegin = Rx("-----BEGIN " + KeyBlockName);
        // Two or more lines of base64 only, the first one 40 characters or longer: the body of a key with no marker in sight.
        static readonly Regex Base64Lines = Rx(
            @"(?m)^([ \t\v\f]*)(?>[A-Za-z0-9+/]{40,})={0,2}[ \t]*\r?\n(?:[ \t\v\f]*(?>[A-Za-z0-9+/]{4,})={0,2}[ \t]*(?:(\r?\n)|\z))+");
        static readonly Regex PuttyKey = Rx(
            @"(Private-Lines:[ \t]*[0-9]+[ \t]*\r?\n[ \t\v\f]*)(?>[A-Za-z0-9+/=]+)(?:[ \t]*\r?\n[ \t\v\f]*(?>[A-Za-z0-9+/=]+)(?![^\s]))*");

        /// <summary>A line of a key body: base64 (also the URL kind) and nothing else, at least the given length.</summary>
        static bool IsKeyBody(string s, int from, int to, int min)
        {
            from = SkipIndent(s, from);
            while (to > from && (s[to - 1] == ' ' || s[to - 1] == '\t' || s[to - 1] == '\r')) to--;
            if (to - from < min) return false;
            for (int i = from; i < to; i++)
            {
                char c = s[i];
                if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/' || c == '=' || c == '_' || c == '-')) return false;
            }
            return true;
        }

        /// <summary>
        /// A line of a key body, also inside code or a comment: after "#", "//", ">" or a quote, and before a quote, an escaped
        /// line break or a plus sign. bare: the line has none of these. empty: nothing is left of it.
        /// </summary>
        static bool IsKeyLine(string s, int from, int to, int min, int minWrapped, out bool bare, out bool empty)
        {
            int a = SkipIndent(s, from), e = to;
            while (e > a && IsSpace(s[e - 1])) e--;
            int a0 = a, e0 = e;
            if (a < e && IsKeyBody(s, a, e, min)) { bare = true; empty = false; return true; }
            while (a < e && (IsSpace(s[a]) || "#/>*|\"'`+-,".IndexOf(s[a]) >= 0) && !IsMarker(s, a)) a++;
            while (true)
            {
                while (e > a && (IsSpace(s[e - 1]) || "\"'`,;.\\)".IndexOf(s[e - 1]) >= 0 || (s[e - 1] == '+' && e - 2 >= a && IsSpace(s[e - 2])))) e--;
                if (e - 2 >= a && s[e - 2] == '\\' && (s[e - 1] == 'n' || s[e - 1] == 'r')) e -= 2; else break;
            }
            empty = a >= e; bare = a == a0 && e == e0;
            return !empty && IsKeyBody(s, a, e, bare ? min : minWrapped);
        }

        static bool IsMarker(string s, int i) => string.CompareOrdinal(s, i, "-----", 0, 5) == 0;

        static readonly Regex KeyHeader = Rx(@"\G[ \t\v\f]*[A-Za-z][A-Za-z\-]{0,30}:[ \t]");

        /// <summary>
        /// The end of a key block that has no closing marker: the line of the opening marker, and the lines after it that
        /// look like a key body. So a marker in a sentence does not hide the rest of the text.
        /// </summary>
        static int KeyBodyEnd(string s, int at)
        {
            int end = LineEnd(s, at), p = end, wrapped = 16;
            while (true)
            {
                int line = s.IndexOf('\n', p) + 1;
                if (line <= 0) break;
                int e = LineEnd(s, line);
                bool body = IsKeyLine(s, line, e, 1, wrapped, out bool bare, out bool empty);
                if (!empty)
                {
                    if (!body && !KeyHeader.IsMatch(s, line)) break;
                    if (body && !bare) wrapped = 4;   // the last line of a key can be short
                    end = e;
                }
                p = e;
            }
            return end;
        }

        /// <summary>Masks key blocks: from the opening marker to the closing one, a block with one of the two, and body lines alone.</summary>
        static string MaskKeyBlocks(string s)
        {
            var b = KeyBlockBegin.Match(s);
            if (b.Success)
            {
                var o = new Masked(s);
                bool noEnd = false;
                while (b.Success)
                {
                    int body = b.Index + b.Length, to;
                    var e = noEnd ? Match.Empty : KeyBlockEnd.Match(s, body);
                    if (e.Success) to = e.Index + e.Length;
                    else { noEnd = true; to = KeyBodyEnd(s, body); }
                    o.Cut(b.Index, to);
                    b = KeyBlockBegin.Match(s, to);
                }
                s = o.ToString();
            }
            var end = KeyBlockEnd.Match(s);
            if (end.Success)
            {
                // A closing marker with no opening one (a hunk from the middle of a key): the body lines before it.
                var o = new Masked(s);
                int seen = 0;
                for (; end.Success; end = KeyBlockEnd.Match(s, end.Index + end.Length))
                {
                    // Only the first marker of a line: so a long line is read once.
                    bool again = seen > 0 && s.IndexOf('\n', seen, end.Index - seen) < 0;
                    seen = end.Index;
                    if (again) continue;
                    int line = LineStart(s, end.Index), top = line, first = line;
                    while (first < end.Index && (IsSpace(s[first]) || "#/>*|\"'`+".IndexOf(s[first]) >= 0)) first++;
                    if (first != end.Index) continue;
                    while (top > 0)
                    {
                        int before = LineStart(s, top - 1);
                        if (!IsKeyLine(s, before, top - 1, 16, 16, out _, out _)) break;
                        top = before;
                    }
                    if (top < line) o.Cut(SkipIndent(s, top), end.Index + end.Length);
                }
                s = o.ToString();
            }
            s = PuttyKey.Replace(s, "$1" + Mark);
            return Base64Lines.Replace(s, m =>
            {
                bool digit = false, upper = false, lower = false, sign = false;
                foreach (char c in m.Value)
                {
                    if (c >= '0' && c <= '9') digit = true;
                    else if (c >= 'A' && c <= 'Z') upper = true;
                    else if (c >= 'a' && c <= 'z') lower = true;
                    else if (c == '+' || c == '/') sign = true;
                }
                // Not a list of hashes or of words.
                return (digit && upper && lower) || (sign && digit) ? m.Groups[1].Value + Mark + m.Groups[2].Value : m.Value;
            });
        }

        // ---------- names ----------

        // The name of a key, with what can stand between it and the operator: a closing quote (also escaped, as inside a
        // JSON string), Markdown marks, the bracket of an index (x["name"] = ...), a Go type. Then the operator, also
        // "+=", "?=", "||=", "??=", "?:" and "!=". The name is one identifier (atomic, and it starts only at an identifier
        // boundary, with up to two dashes or dots before it), so the match is linear, however long the name is. It can
        // start with an underscore or a digit (_authToken). KeyIsSecret then decides on the words of the name: PGPASSWORD,
        // adminPassword, DB_PASSWORD, accessToken, AWS_SECRET_ACCESS_KEY and api-key match; max_tokens and tokenizer do not.
        // The value is read only after a secret key: MaskAssigned looks for more keys inside any other value.
        const string KeyPattern =
            @"[.\-]{0,2}((?>(?i:encryption[ ]key)|[A-Za-z0-9_$][A-Za-z0-9_.\-]*))(?![A-Za-z0-9_.\-])" +
            @"(?>(?:\\{0,7}[""'`]|\*\*|\]|\[[0-9]{0,6}\]){0,4})(?:[ \t]+(?:string|\[\]byte))?\s*((?:\?\?|\|\||[?+!])?[:=]{1,3}>?)(?:\*\*)?[ \t]*";
        static readonly Regex AssignKey = Rx(@"(?<![A-Za-z0-9_.\-])" + KeyPattern);
        // A key right here: the text is the next pair, not a part of the value before it.
        static readonly Regex KeyAhead = Rx(@"\G(?:-[ \t]+)?(?:\\{0,7}[""'`])?" + KeyPattern);
        // An unquoted value after "==", "!=" or "=>" that is not a word, a variable or a call: 8 characters or more with a digit,
        // or 20 or more, as in AuthRaw. The length is capped, and a longer value counts as a secret, so each try is short.
        static readonly Regex CodeSecret = Rx(
            @"\G(?!https?://)(?=[^\s""',;\\]{20}|[^\s""',;\\0-9]{0,19}[0-9])[^\s""',;\\$<>{}()\[\]=](?:(?>[^\s""',;\\$<>{}()\[\]]{7,511})(?=[\s""',;\\]|$)|[^\s""',;\\$<>{}()\[\]]{512})");
        static readonly Regex KeyWords = Rx(@"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+");
        static readonly string[] SecretWordEnds = { "password", "passwd", "passphrase", "pwd", "secret", "token", "apikey", "accesskey", "accountkey", "sharedaccesskey", "privatekey", "encryptionkey" };
        static readonly string[] SecretPairs = { "api key", "access key", "account key", "private key", "encryption key", "client secret", "shared access", "signing key", "app key", "master key", "auth key", "rediscli auth" };
        // Weaker names. As the last word of a name: DB_PASS, aws_credentials. As the whole name: auth, sig (the signature in a
        // signed URL). A plain word or a small number after one of them stays ("pass: 12", "auth: true").
        static readonly string[] WeakLastWords = { "creds", "credential", "credentials" };
        static readonly string[] WeakNames = { "auth", "sig" };
        static readonly string[] NotPass = { "bypass", "compass", "encompass", "surpass", "trespass", "overpass", "underpass" };
        /// <summary>Keys checked in one text. A text with more is hidden. The largest diff (2 MB) stays below this in normal code.</summary>
        public const int RedactMaxKeys = 100_000;
        internal const string UncheckedText = "[hidden: text too large to check for secrets]";

        static List<string> WordsOf(string key) => KeyWords.Matches(key).Cast<Match>().Select(m => m.Value.ToLowerInvariant()).ToList();

        static bool KeyIsSecret(string key) => SecretKind(key) > 0;

        /// <summary>2: the name of a secret. 1: a weaker name. 0: neither.</summary>
        static int SecretKind(string key) => SecretKind(WordsOf(key));

        static int SecretKind(List<string> words)
        {
            if (WordsAreSecret(words)) return 2;
            if (words.Count == 0) return 0;
            var last = words[words.Count - 1];
            if (Array.IndexOf(WeakLastWords, last) >= 0 || (last.EndsWith("pass", StringComparison.Ordinal) && Array.IndexOf(NotPass, last) < 0)) return 1;
            return words.Count == 1 && Array.IndexOf(WeakNames, last) >= 0 ? 1 : 0;
        }

        static bool WordsAreSecret(List<string> words)
        {
            for (int i = 0; i < words.Count; i++)
            {
                foreach (var e in SecretWordEnds) if (words[i].EndsWith(e, StringComparison.Ordinal)) return true;
                if (i + 1 < words.Count && Array.IndexOf(SecretPairs, words[i] + " " + words[i + 1]) >= 0) return true;
            }
            // Only as the last word: SESSION_COOKIE holds a credential, cookieBanner does not.
            return words.Count > 0 && words[words.Count - 1].EndsWith("cookie", StringComparison.Ordinal);
        }

        /// <summary>
        /// The name of a flag is stricter: the secret word must be at its end, so "--password_file x" shows its path.
        /// The same goes for a key whose value is in the lines below it (secretKeyRef: is not such a key).
        /// </summary>
        static bool FlagIsSecret(string name)
        {
            var words = WordsOf(name);
            return words.Count > 0 && (SecretKind(words.GetRange(words.Count - 1, 1)) > 0 ||
                (words.Count > 1 && Array.IndexOf(SecretPairs, words[words.Count - 2] + " " + words[words.Count - 1]) >= 0));
        }

        // ---------- values ----------

        static readonly char[] UrlHostEnds = { '@', '/', ' ', '\t', '\r', '\n' };
        // A call: the name stays, and the tail scan masks the quoted arguments.
        static readonly Regex CallHead = Rx(@"\G((?>[A-Za-z_$][A-Za-z0-9_$]{0,127}))(?:(?:\?\.|\.|::|->)(?>[A-Za-z_$][A-Za-z0-9_$]{0,127})){0,8}(?:\?\.)?[(\[]");
        // After "name:" these are types, not values (name: string, name: Optional[str] = "x").
        static readonly Regex TypeWord = Rx(
            @"\G(?:Optional\[)?(?:string|str|String|int|integer|number|float|double|bool|boolean|Boolean|bytes|any|Any|object|unknown|char|None|null|undefined|void|SecretStr|SecureString)\]?(?:\[\])?\??(?=[\s=,;)|\]}>]|$)");
        static readonly Regex PlainValue = Rx(@"\G(?i:true|false|null|none|nil|undefined)(?=[\s,;)\]}]|$)");
        static readonly Regex WeakValue = Rx(@"\G(?i:true|false|null|none|nil|undefined|yes|no|on|off|required|optional|include|omit|same-origin|[0-9]{1,4})(?=[\s,;)\]}]|$)");
        static readonly Regex WeakQuoted = Rx(@"\G([""'])(?i:true|false|null|none|yes|no|on|off|required|optional|include|omit|same-origin|[0-9]{1,4})\1");
        static readonly Regex PairWord = Rx(@"(?<![A-Za-z0-9_])(?:export|const|let|var|val|pub|private|public|protected|internal|static|readonly|final|def|set|local|declare|my|our)$");
        static readonly Regex ValueLead = Rx(@"\G(?:await|new|yield|return)[ \t]+");
        // YAML: "name: |" and "name: >-" put the text in the lines below.
        static readonly Regex BlockMark = Rx(@"\G[|>][+\-]?[0-9]?[+\-]?[ \t]*(?:#[^\r\n]{0,200})?(?=\r?\n)");
        static readonly Regex ChildKey = Rx(@"\G(?:-[ \t]+)?\\{0,3}[""']?[A-Za-z0-9_.\-/$]{1,128}\\{0,3}[""']?[ \t]*:(?=[ \t\r\n]|$)[ \t]*");
        // "if token:" starts a block of code, not of values.
        static readonly Regex CodeLine = Rx(
            @"\G(?:[}\])][ \t]*)?(?:if|elif|else|while|for|foreach|with|async|def|class|except|case|switch|when|match|unless|until|function|fn)\b(?![^\r\n]{0,200}\b(?i:the|this|that|your|my|our|an?|you)\b)");
        static readonly string[] TailWords = { "or", "and", "if", "else", "-or", "-and", "-eq", "-ne" };
        // The operators that a line can start with, so that it goes on with the statement above it.
        static readonly Regex GoesOnBelow = Rx(@"\G(?:\|\||\?\?|&&|\+[ \t]|\?[ \t]|:[ \t]|or[ \t]|and[ \t])");
        // A value after ":" that goes on in the next line.
        static readonly Regex GoesOnAfter = Rx(@"(?:\|\||\?\?|&&|\+|[ \t](?:or|and|else))\z");
        // More lines than a part of the changes panel or the shown part of a Git diff has.
        const int TailMaxLines = MaskLinesMax + MaskLinesMore, TailMaxChars = 100_000, GroupMaxChars = 512, BlockMaxLines = 2000;

        /// <summary>
        /// Reads the value of a secret key and masks it. A value is a quoted text (also over more lines, with a prefix, in
        /// triple quotes, escaped as in a JSON string), a word, a group in brackets or a call. After it comes the tail: the
        /// rest of the statement, where each quoted text is masked too ("a" + "b", x or "b", f("a", "b"), a list over more
        /// lines). Every step moves forward, so the time is linear in the length of the text.
        /// </summary>
        sealed class ValueScan
        {
            readonly string s;
            readonly int n;
            readonly bool _path;
            readonly Masked o;
            // Per kind of quote: the place from which no closing one was found, so a text with many open quotes is read once.
            readonly int[] _noClose = { int.MaxValue, int.MaxValue, int.MaxValue, int.MaxValue, int.MaxValue, int.MaxValue, int.MaxValue, int.MaxValue };
            bool _tail, _needOp, _afterAssign;
            int _tailPos, _tailStart, _depth, _tailLines, _operandEnd;

            public ValueScan(string text, bool path = false) { s = text; n = text.Length; _path = path; o = new Masked(text); }
            public string Text => s;
            public string Result() => o.ToString();
            public void Cut(int from, int to) => o.Cut(from, to);

            public int Eol(int i) => LineEnd(s, i);
            bool AtEol(int i) => i >= n || s[i] == '\n' || (s[i] == '\r' && (i + 1 >= n || s[i + 1] == '\n'));
            bool MarkAt(int i) => string.CompareOrdinal(s, i, Mark, 0, Mark.Length) == 0;
            static bool IsTerm(char c) => IsSpace(c) || c == ',' || c == ';' || c == ')' || c == ']' || c == '}';
            static readonly char[] Quotes = { '"', '\'', '`' };
            // After a group: byte("x"), string{"x"}, [string]("x").
            static readonly Regex TypedHead = Rx(@"\G(?:[A-Za-z_][A-Za-z0-9_.]{0,63})?[({](?=[ \t]*(?:\\{0,3}[""'`]|\[redacted\]|\r?\n))");
            static readonly Regex GroupWord = Rx(@"\G[(\[{]+(?:function|async|await|new|not|lambda|yield|typeof)\b");
            static bool IsSep(char c) => c == ';' || c == ',' || c == '"' || c == '\'' || c == '\\';
            static bool IsTokenStart(char c) => char.IsLetterOrDigit(c) || "_-+/=$@!#%^&*~.".IndexOf(c) >= 0;

            /// <summary>A quote at i: bare, after up to 7 backslashes, or after a string prefix (b, f, r, u, @, $). at: the quote character.</summary>
            public bool QuoteAt(int i, out int at, out int slashes)
            {
                at = i; slashes = 0;
                if (i >= n) return false;
                char c = s[i];
                if (c == '"' || c == '\'' || c == '`') return true;
                if (c == '\\')
                {
                    while (at < n && s[at] == '\\' && slashes < 7) { at++; slashes++; }
                    return at < n && (s[at] == '"' || s[at] == '\'');
                }
                int p = i;
                while (p < n && p - i < 2 && "bBfFrRuU@$".IndexOf(s[p]) >= 0) p++;
                if (p > i && p < n && (s[p] == '"' || s[p] == '\'')) { at = p; return true; }
                return false;
            }

            /// <summary>
            /// The end of the quoted text whose quote is at "at". A text that goes over more lines takes the rest of the line
            /// where it closes: that quote can be the opening one of another value. A quote that never closes ends with its line.
            /// </summary>
            public int QuotedEnd(int open, int at, int slashes)
            {
                char q = s[at];
                int kind = (q == '"' ? 0 : q == '\'' ? 1 : 2) + (slashes > 0 ? 3 : 0), b = at + 1;
                if (slashes == 0 && q != '`' && b + 1 < n && s[b] == q && s[b + 1] == q)
                {
                    int triple = q == '"' ? 6 : 7;
                    int c = open >= _noClose[triple] ? -1 : s.IndexOf(q == '"' ? "\"\"\"" : "'''", b + 2, StringComparison.Ordinal);
                    if (c >= 0) return c + 3;
                    _noClose[triple] = Math.Min(_noClose[triple], open);
                    return Eol(b + 2);
                }
                if (slashes == 0 && b < n && s[b] == q && (b + 1 >= n || IsTerm(s[b + 1]))) return b + 1;
                if (open >= _noClose[kind]) return Eol(at);
                bool lines = false;
                for (int j = b; j < n; j++)
                {
                    char c = s[j];
                    if (c == '\n') { lines = true; continue; }
                    if (slashes == 0)
                    {
                        if (c == '\\')
                        {
                            // In single quotes a backslash is a plain character, unless the text clearly goes on after \'.
                            if (q != '\'') j++;
                            else if (j + 1 < n && s[j + 1] == '\'' && LaterOnLine('\'', j + 2)) j++;
                            continue;
                        }
                        if (c != q) continue;
                        // A doubled quote stands for one: 'it''s', @"say ""x""".
                        if (q != '`' && j + 2 < n && s[j + 1] == q && !IsTerm(s[j + 2])) { j++; continue; }
                        return lines ? Eol(j + 1) : j + 1;
                    }
                    if (c != q) continue;
                    int run = 0;
                    while (run < 16 && j - 1 - run >= b && s[j - 1 - run] == '\\') run++;
                    if (run == slashes) return lines ? Eol(j + 1) : j + 1;
                    if (run < slashes) return Eol(at); // the string around it has ended: as a quote that never closes
                }
                _noClose[kind] = open;
                return Eol(at);
            }

            bool LaterOnLine(char c, int from)
            {
                if (from >= n) return false;
                int e = s.IndexOf(c, from);
                return e >= 0 && s.IndexOf('\n', from, e - from) < 0;
            }

            /// <summary>
            /// The end of an unquoted value after "=": up to whitespace or a separator. One separator with more text right
            /// after it is part of the value (a,b  a;b  a'b  a\b), unless that text is the next pair (a;Database=x).
            /// </summary>
            int BareEnd(int i)
            {
                int e = i;
                while (true)
                {
                    while (e < n && !IsSpace(s[e]) && !IsSep(s[e])) e++;
                    if (e >= n || !IsSep(s[e]) || (_path && s[e] == '\\')) break;
                    int g = e + 1;
                    if (g >= n || !IsTokenStart(s[g]) || KeyAhead.IsMatch(s, g)) break;
                    e = g;
                }
                return e;
            }

            /// <summary>
            /// The end of an unquoted value after ":": the rest of the line, because such a value can have spaces. It ends
            /// before ", " and "; ", before a bracket that closes something opened earlier, and before a quote that closes a
            /// text around the pair ("name: value" -d "data").
            /// </summary>
            int ColonEnd(int i)
            {
                int depth = 0, e = i, doubles = 0, singles = 0, ticks = 0;
                for (; e < n; e++)
                {
                    char c = s[e];
                    if (c == '\r' || c == '\n') break;
                    bool last = e + 1 >= n;
                    if (c == '(' || c == '[' || c == '{') depth++;
                    else if (c == ')' || c == ']' || c == '}')
                    {
                        if (depth > 0) depth--;
                        else if (last || IsTerm(s[e + 1])) break;
                    }
                    else if (c == ',' || c == ';') { if (depth == 0 && (last || IsSpace(s[e + 1]) || s[e + 1] == '"' || s[e + 1] == '\'')) break; }
                    else if (c == '"' || c == '\'' || c == '`')
                    {
                        // The quote that closes one opened inside the value is part of it.
                        ref int count = ref (c == '"' ? ref doubles : ref (c == '\'' ? ref singles : ref ticks));
                        if (count % 2 == 0 && (last || IsTerm(s[e + 1]))) break;
                        count++;
                        // A comma inside a quoted text does not end the value.
                        if (count % 2 == 1 && (e == i || IsSpace(s[e - 1]) || s[e - 1] == '('))
                        {
                            int q = s.IndexOf(c, e + 1, Math.Min(n - e - 1, 1000));
                            if (q > 0 && s.IndexOf('\n', e, q - e) < 0) { count++; e = q; }
                        }
                    }
                }
                while (e > i && (s[e - 1] == ' ' || s[e - 1] == '\t')) e--;
                return e;
            }

            /// <summary>The bracket that closes the group at i, when it is near on the same line and no quote is inside. Else -1.</summary>
            int GroupEnd(int i)
            {
                int depth = 0, stop = Math.Min(n, i + GroupMaxChars);
                for (int e = i; e < stop; e++)
                {
                    char c = s[e];
                    if (c == '\r' || c == '\n' || c == '"' || c == '\'' || c == '`' || (c == '[' && MarkAt(e))) return -1;
                    if (c == '(' || c == '[' || c == '{') depth++;
                    else if ((c == ')' || c == ']' || c == '}') && --depth == 0) return e;
                }
                return -1;
            }

            /// <summary>
            /// True when the key stands where a pair starts: first on its line, or after a bracket, a comma, a quote or a
            /// declaration word. In the middle of a sentence ("works without the token: see below") it is not a pair.
            /// </summary>
            bool StartsPair(int key)
            {
                int j = key - 1;
                while (j >= 0 && (s[j] == '"' || s[j] == '\'' || s[j] == '`' || s[j] == '*' || s[j] == '\\')) j--;
                int word = j;
                while (j >= 0 && (s[j] == ' ' || s[j] == '\t')) j--;
                if (j < 0 || j == word || !(char.IsLetterOrDigit(s[j]) || s[j] == '.' || s[j] == ')')) return true;
                var before = PairWord.Match(s, Math.Max(0, j - 12), j + 1 - Math.Max(0, j - 12));
                return before.Success;
            }

            void StartTail(int at)
            {
                _tail = true; _needOp = true; _afterAssign = false;
                _tailPos = _tailStart = _operandEnd = at; _depth = 0; _tailLines = 0;
            }

            /// <summary>The value of the key in m. Returns the place where the search for keys goes on.</summary>
            public int Value(Match m, bool weak)
            {
                var op = m.Groups[2];
                string sign = op.Value, name = m.Groups[1].Value;
                int pre = 0;
                while (pre < sign.Length && sign[pre] != ':' && sign[pre] != '=') pre++;
                string core = sign.Substring(pre);
                int i = m.Index + m.Length, opEnd = op.Index + op.Length, at, slashes;
                // "token == x", "token != x" and "token => x" are code. A quoted value after them is masked: 'token' => 'x' is a hash.
                // So is an unquoted one that looks like a secret. "token==x" with no space is "token=" and a value that starts with "=".
                bool code = core == "=>" || (pre == 1 && sign[0] == '!') || (pre == 0 && core.StartsWith("==", StringComparison.Ordinal) &&
                    (char.IsWhiteSpace(s[op.Index - 1]) || (opEnd < n && char.IsWhiteSpace(s[opEnd]))));
                if (code)
                {
                    if (QuoteAt(i, out at, out slashes)) { int end = QuotedEnd(i, at, slashes); o.Cut(i, end); return end; }
                    var literal = CodeSecret.Match(s, i);
                    if (literal.Success) { int end = Math.Max(BareEnd(i), literal.Index + literal.Length); o.Cut(i, end); return end; }
                    return i;
                }
                _tail = false;
                if (i >= n) return i;
                bool url = m.Index >= 3 && string.CompareOrdinal(s, m.Index - 3, "://", 0, 3) == 0;
                // https://user:[redacted]@host: UrlCreds masked the password, and the host stays.
                if (url && MarkAt(i) && i + Mark.Length < n && s[i + Mark.Length] == '@')
                {
                    int stop = s.IndexOfAny(UrlHostEnds, i + Mark.Length + 1);
                    if (stop < 0 || s[stop] != '@') { o.Cut(i, i + Mark.Length); return i + Mark.Length; }
                }
                bool colon = !url && core == ":" && StartsPair(m.Index);
                // A passphrase is several words, so it goes to the end of the line, except in a long flag (--passphrase=x), which takes one word.
                bool phrase = !m.Value.StartsWith("--", StringComparison.Ordinal) && WordsOf(name).Any(w => w.EndsWith("passphrase", StringComparison.Ordinal));
                if (colon)
                {
                    var block = BlockMark.Match(s, i);
                    if (block.Success) return Block(m.Index, block.Index + block.Length);
                }
                int j = s[i] == '\\' && AtEol(i + 1) ? i + 1 : i;
                // A backtick at the end of a line that no other one closes: the statement goes on in the next line.
                if (s[i] == '`' && AtEol(i + 1) && QuotedEnd(i, i, 0) <= i + 1) j = i + 1;
                if (AtEol(j)) return NextLine(m.Index, j, colon && FlagIsSecret(name), weak, core == ":");
                return ValueAt(i, colon, phrase, weak);
            }

            int ValueAt(int i, bool colon, bool phrase, bool weak)
            {
                int end;
                if (weak)
                {
                    var word = WeakQuoted.Match(s, i);
                    if (word.Success) return word.Index + word.Length;
                }
                if (QuoteAt(i, out int at, out int slashes)) { end = QuotedEnd(i, at, slashes); o.Cut(i, end); StartTail(end); return end; }
                if (phrase) { end = Eol(i); o.Cut(i, end); return end; }
                // Masked before, with a type in front: [redacted]byte([redacted]).
                if (MarkAt(i))
                {
                    var typed = TypedHead.Match(s, i + Mark.Length);
                    if (typed.Success) { o.Cut(i, i + Mark.Length); end = typed.Index + typed.Length - 1; StartTail(end); return end; }
                }
                // Masked before: the mark is the whole value.
                if (MarkAt(i) && (i + Mark.Length >= n || IsTerm(s[i + Mark.Length]) || IsSep(s[i + Mark.Length])))
                {
                    end = i + Mark.Length; o.Cut(i, end);
                    if (!colon) StartTail(end);
                    return end;
                }
                var lead = ValueLead.Match(s, i);
                if (lead.Success && !AtEol(lead.Index + lead.Length)) i = lead.Index + lead.Length;
                char c = s[i];
                if ((c == '(' || c == '[' || c == '{') && !MarkAt(i))
                {
                    // A short group with no quote in it is the value: PWD={a;b}. Any other one is for the tail scan: ["a", "b"].
                    int close = GroupEnd(i);
                    if (close < 0)
                    {
                        // A word that only starts with a bracket is a value: (abc. Not a keyword, a call or a quoted text after the
                        // bracket. The look ahead is capped, and a longer word is a value, so many of them stay fast.
                        int w = i;
                        while (w < n && w - i < GroupMaxChars && !IsSpace(s[w]) && Array.IndexOf(Quotes, s[w]) < 0 && !(s[w] == '[' && MarkAt(w))) w++;
                        bool word = w - i >= GroupMaxChars || ((w >= n || IsSpace(s[w])) && "([{,".IndexOf(s[w - 1]) < 0 && !GroupWord.IsMatch(s, i));
                        if (!word) { StartTail(i); return i; }
                        end = BareEnd(i);
                        o.Cut(i, end); StartTail(end);
                        // (NAME or "x"): still inside the bracket.
                        if (end < n && (s[end] == ' ' || s[end] == ',') && !AtEol(SkipIndent(s, end))) _depth = 1;
                        return end;
                    }
                    end = close + 1;
                    int after = SkipIndent(s, end);
                    // A cast or a type before the value: [string]"x", (string) "x", []byte("x").
                    if (QuoteAt(after, out _, out _)) { o.Cut(i, end); return ValueAt(after, colon, false, false); }
                    if (end < n && !IsTerm(s[end]))
                    {
                        var typed = TypedHead.Match(s, end);
                        if (typed.Success) { o.Cut(i, end); end = typed.Index + typed.Length - 1; StartTail(end); return end; }
                        end = Math.Max(end, colon ? ColonEnd(i) : BareEnd(end));
                    }
                    o.Cut(i, end); StartTail(end);
                    return end;
                }
                var call = CallHead.Match(s, i);
                if (call.Success)
                {
                    int p = call.Index + call.Length;
                    bool quoted = MarkAt(p) || QuoteAt(p, out _, out _);
                    // "ab()x" is not a call.
                    bool none = s[p - 1] == '(' && p < n && s[p] == ')' && (p + 1 >= n || IsTerm(s[p + 1]) || ".?[(\"'`\\:|&+=>".IndexOf(s[p + 1]) >= 0);
                    if (quoted || none || (s[p - 1] == '(' && AtEol(p)))
                    {
                        // A single name with a digit can be a password that has a bracket in it.
                        var head = call.Groups[1];
                        if (head.Length == call.Length - 1 && head.Value.Any(char.IsDigit))
                        {
                            if (quoted) o.Cut(i, p - 1);
                            else { o.Cut(i, p); StartTail(p); _depth = 1; return p; }
                        }
                        StartTail(p - 1);
                        return p - 1;
                    }
                }
                if (colon)
                {
                    var type = TypeWord.Match(s, i);
                    if (type.Success) { end = type.Index + type.Length; StartTail(end); return end; }
                }
                var plain = (weak ? WeakValue : PlainValue).Match(s, i);
                if (plain.Success) return plain.Index + plain.Length;
                end = colon ? ColonEnd(i) : BareEnd(i);
                if (end <= i) return i;
                o.Cut(i, end);
                if (!colon)
                {
                    StartTail(end);
                    // f(NAME, "x"): the value ended inside the brackets.
                    if (!AtEol(end)) for (int k = i; k < end; k++) if ("([{".IndexOf(s[k]) >= 0) _depth++; else if (")]}".IndexOf(s[k]) >= 0 && _depth > 0) _depth--;
                }
                else if (AtEol(end))
                {
                    if ("([{".IndexOf(s[end - 1]) >= 0) { StartTail(end); _depth = 1; }
                    else if (GoesOnAfter.IsMatch(s.Substring(Math.Max(i, end - 8), end - Math.Max(i, end - 8)))) { StartTail(end); _needOp = false; }
                }
                return end;
            }

            /// <summary>
            /// The next pair at k, and not a value. A quoted text is a name only with an operator after it. A word with "=" at
            /// its end is base64: always with two of them, and with one when it has all kinds of characters.
            /// </summary>
            bool PairAt(int k)
            {
                if (QuoteAt(k, out int at, out int slashes))
                {
                    int e = SkipIndent(s, QuotedEnd(k, at, slashes));
                    return e < n && (s[e] == ':' || s[e] == '=');
                }
                var pair = KeyAhead.Match(s, k);
                if (!pair.Success) return false;
                var op = pair.Groups[2];
                if (op.Index != pair.Groups[1].Index + pair.Groups[1].Length || !(AtEol(op.Index + op.Length) || ",;)\"'".IndexOf(s[op.Index + op.Length]) >= 0)) return true;
                var name = pair.Groups[1].Value;
                if (op.Value == "==") return false;
                return op.Value != "=" || name.Contains('_') || !(name.Any(char.IsDigit) && name.Any(char.IsUpper) && name.Any(char.IsLower));
            }

            /// <summary>
            /// A key with nothing after it on its line. The value can be on the next line: a quoted text or one word, but not
            /// the next pair (so an empty NAME= does not take the line below it). Below a YAML key whose name ends in a
            /// secret word, the lines with more indentation are its children, and each of them loses its value.
            /// </summary>
            int NextLine(int key, int j, bool children, bool weak, bool colonOnly)
            {
                int k = j, line = -1;
                while (k < n && IsSpace(s[k])) { if (s[k] == '\n') line = k + 1; k++; }
                if (k >= n || line < 0) return j;
                int keyLine = LineStart(s, key), keyIndent = SkipIndent(s, keyLine) - keyLine;
                if (colonOnly && CodeLine.IsMatch(s, keyLine + keyIndent))
                {
                    // Code does not have a text alone on a line there, or a word that looks like a secret.
                    if (!QuoteAt(k, out _, out _) && !CodeSecret.IsMatch(s, k)) return j;
                    children = false;
                }
                if (children && k - line > keyIndent) return Children(line, keyIndent);
                if (PairAt(k)) return j;
                int end = ValueAt(k, false, false, weak);
                // In a diff the value line can be there twice: removed, and added again with a new value and the same indentation.
                int added = s[line] == '\v' ? s.IndexOf('\n', Math.Max(end, k)) + 1 : 0;
                if (added > 0 && added < n && s[added] == '\f')
                {
                    int k2 = SkipIndent(s, added);
                    if (k2 - added == k - line && !AtEol(k2) && !PairAt(k2))
                    {
                        RunTail(added);
                        end = ValueAt(k2, false, false, weak);
                    }
                }
                return end;
            }

            int Children(int p, int keyIndent)
            {
                for (int lines = 0; p < n && lines < BlockMaxLines; lines++)
                {
                    int e = Eol(p), c = SkipIndent(s, p);
                    if (c < e)
                    {
                        if (c - p <= keyIndent) break;
                        var child = ChildKey.Match(s, c);
                        if (child.Success) { if (child.Index + child.Length < e) o.Cut(child.Index + child.Length, e); }
                        else
                        {
                            if (s[c] == '-' && c + 1 < e && (s[c + 1] == ' ' || s[c + 1] == '\t')) c = SkipIndent(s, c + 1);
                            if (c < e) o.Cut(c, e);
                        }
                    }
                    int next = s.IndexOf('\n', e);
                    if (next < 0) return n;
                    p = next + 1;
                }
                return p;
            }

            /// <summary>The text of a YAML block: every line below the key with more indentation than the line of the key.</summary>
            int Block(int key, int p)
            {
                int keyLine = LineStart(s, key), keyIndent = SkipIndent(s, keyLine) - keyLine;
                int next = s.IndexOf('\n', p);
                for (int lines = 0; next >= 0 && lines < BlockMaxLines; lines++)
                {
                    p = next + 1;
                    int e = Eol(p), c = SkipIndent(s, p);
                    if (c < e)
                    {
                        if (c - p <= keyIndent) return p;
                        o.Cut(c, e);
                    }
                    next = s.IndexOf('\n', e);
                }
                return next < 0 ? n : next + 1;
            }

            /// <summary>The length of an operator that makes the statement go on, or 0.</summary>
            int OpAt(int i, out bool assign)
            {
                assign = false;
                char c = s[i], d = i + 1 < n ? s[i + 1] : '\0';
                switch (c)
                {
                    case '|': return d == '|' ? 2 : 1;
                    case '?': return d == '?' ? 2 : 1;
                    case '&': return d == '&' ? 2 : 0;
                    case '+': case '%': case '.': return 1;
                    case ':': if (d != '=') return 1; assign = true; return 2;
                    case '=':
                        if (d == '>' || d == '~') return 0;
                        if (d == '=') return i + 2 < n && s[i + 2] == '=' ? 3 : 2;
                        assign = true; return 1;
                    case '!': return d != '=' ? 0 : i + 2 < n && s[i + 2] == '=' ? 3 : 2;
                }
                foreach (var w in TailWords)
                    if (string.CompareOrdinal(s, i, w, 0, w.Length) == 0 && i + w.Length < n && IsSpace(s[i + w.Length])) return w.Length;
                return 0;
            }

            /// <summary>
            /// Goes on with the tail of the last value, up to "stop": the place of the next key. Returns where it is. That is
            /// after "stop" when a quoted text went past it: the key was inside that text.
            /// </summary>
            public int RunTail(int stop)
            {
                while (_tail && _tailPos < stop)
                {
                    int i = _tailPos;
                    char c = s[i];
                    if (c == ' ' || c == '\t' || c == '\v' || c == '\f' || c == '\r') { _tailPos++; continue; }
                    if (i - _tailStart > TailMaxChars) { _tail = false; break; }
                    if (c == '\n' || (c == '\\' && AtEol(i + 1)))
                    {
                        // The statement goes on in the next line inside brackets, after an operator and after a backslash.
                        if (c == '\n' && _depth == 0 && _needOp)
                        {
                            int below = SkipIndent(s, i + 1);
                            // In a diff the lines of a statement that were removed can come again, with other values.
                            if (_tailLines > 0 && i + 1 < n && s[i + 1] == '\f' && s[LineStart(s, i)] == '\v') _needOp = false;
                            else if (below >= n || !GoesOnBelow.IsMatch(s, below)) { _tail = false; break; }
                        }
                        if (++_tailLines > TailMaxLines) { _tail = false; break; }
                        if (c == '\\') _needOp = false;
                        _tailPos++;
                        continue;
                    }
                    bool quote = QuoteAt(i, out int at, out int slashes);
                    if (_depth > 0)
                    {
                        if (quote) { int end = QuotedEnd(i, at, slashes); o.Cut(i, end); _tailPos = end; continue; }
                        // A function in the brackets is code, not a list of values.
                        if ((c == '=' && i + 1 < n && s[i + 1] == '>') || (c == 'f' && string.CompareOrdinal(s, i, "function", 0, 8) == 0)) { _tail = false; break; }
                        if (c == '(' || c == '[' || c == '{') _depth++;
                        else if ((c == ')' || c == ']' || c == '}') && --_depth == 0) { _needOp = true; _operandEnd = i + 1; }
                        _tailPos++;
                        continue;
                    }
                    // A bracket right after a name or a text belongs to it: f("a"), x["a"]. After a space it starts something new.
                    if ((c == '(' || c == '[' || c == '{') && (!_needOp || i == _operandEnd)) { _depth = 1; _tailPos++; continue; }
                    if (_needOp)
                    {
                        int length = OpAt(i, out _afterAssign);
                        if (length == 0) { _tail = false; break; }
                        _tailPos = i + length; _needOp = false;
                        continue;
                    }
                    _needOp = true;
                    if (quote) { int end = QuotedEnd(i, at, slashes); o.Cut(i, end); _tailPos = _operandEnd = end; continue; }
                    if (c == ')' || c == ']' || c == '}' || c == ',' || c == ';') { _tail = false; break; }
                    int e = i;
                    if (_afterAssign)
                    {
                        // name: type = value
                        _afterAssign = false;
                        var call = CallHead.Match(s, i);
                        var plain = call.Success ? Match.Empty : PlainValue.Match(s, i);
                        if (call.Success) e = call.Index + call.Length - 1;
                        else if (plain.Success) e = plain.Index + plain.Length;
                        else { e = BareEnd(i); if (e > i) o.Cut(i, e); }
                    }
                    else while (e < n && !IsSpace(s[e]) && !IsSep(s[e]) && "()[]{}`".IndexOf(s[e]) < 0) e++;
                    _tailPos = _operandEnd = Math.Max(e, i + 1);
                }
                return _tailPos;
            }

            /// <summary>Runs the tail from a bracket to the end of its statement. For a call with a secret name: set_password("a", "b").</summary>
            public int Group(int at)
            {
                StartTail(at);
                RunTail(n);
                _tail = false;
                return _tailPos;
            }
        }

        /// <summary>
        /// Masks the value of each secret key. After any other key the scan goes on at the start of its value, because the
        /// real key can be in there: "$env:DB_PASSWORD=x", "https://host/?access_token=x". The scan only moves forward.
        /// path: the text is a file path, where a backslash ends a value.
        /// </summary>
        static string MaskAssigned(string s, bool path)
        {
            var scan = new ValueScan(s, path);
            int keys = 0;
            var m = AssignKey.Match(s);
            while (true)
            {
                int at = scan.RunTail(m.Success ? m.Index : s.Length);
                if (m.Success && at > m.Index) { m = AssignKey.Match(s, at); continue; }
                if (!m.Success) break;
                if (++keys > RedactMaxKeys) return UncheckedText;
                int next = m.Index + m.Length, kind = SecretKind(m.Groups[1].Value);
                // "sig" is a secret only as a part of a query string: ?sv=1&sig=x.
                if (kind == 1 && m.Groups[1].Length == 3 && !(m.Index > 0 && (s[m.Index - 1] == '&' || s[m.Index - 1] == '?'))) kind = 0;
                if (kind > 0) next = Math.Max(next, scan.Value(m, kind == 1));
                m = AssignKey.Match(s, next);
            }
            return scan.Result();
        }

        // ---------- a name and its value in separate places ----------

        // "NAME", "value": define('NAME', 'x'), setenv("NAME", "x"), ["--password", "x"].
        static readonly Regex QuotedPair = Rx(@"(?<![A-Za-z0-9_\\])(?<q>\\{0,3}[""'])((?>-{0,2}[A-Za-z0-9_$][A-Za-z0-9_.\-]{0,127}))\k<q>[ \t]*,\s{0,200}(?=\\{0,3}[""'])");
        // <password>x</password>
        static readonly Regex XmlElement = Rx(@"<((?>[A-Za-z_][A-Za-z0-9_.:\-]{0,127}))>(?=[^<\s;,.)(\]\[{}>=])");
        // name="NAME" value="x", {"name":"NAME","value":"x"}, and "name: NAME" with "value: x" in the next line.
        static readonly Regex NameValue = Rx(
            @"(?i)(?<![A-Za-z0-9_])(?:name|key)\\{0,3}[""']?[ \t]*[:=][ \t]*\\{0,3}[""']?((?>[A-Za-z0-9_$][A-Za-z0-9_.\-]{0,127}))\\{0,3}[""']?[ \t]*[,;]?\s{0,200}(?:-[ \t]+)?\\{0,3}[""']?(?:value|val|default)\\{0,3}[""']?[ \t]*[:=][ \t]*");
        // ENV NAME x (Dockerfile), setx NAME x, setenv NAME x.
        static readonly Regex EnvCommand = Rx(
            @"(?im)(?:^[ \t\v\f]*(?-i:ENV|ARG)|(?<![A-Za-z0-9_\-])(?:setx|setenv)(?:\.exe)?)[ \t]+(?:/[a-z][ \t]+)?[""']?((?>[A-Za-z_][A-Za-z0-9_.\-]{0,127}))[""']?[ \t]+(?=[^\s=])");
        // A secret word and a quoted text: PASSWORD 'x' and IDENTIFIED BY 'x' in SQL, the password "x" in a sentence.
        static readonly Regex WordQuoted = Rx(
            @"(?i)(?<![A-Za-z0-9_\-])(?:password|passwd|passphrase|pwd|secret|token|identified[ \t]+(?:with[ \t]+[A-Za-z0-9_]{1,64}[ \t]+)?by)[ \t]+(?=\\{0,3}[""'])");
        // .netrc: machine x login y password z, on one line or on three.
        static readonly Regex NetrcPassword = Rx(
            @"(?im)((?:\bmachine[ \t]+\S{1,256}\s{1,40}|\bdefault\s{1,40}|^[ \t\v\f]*)login[ \t]+\S{1,256}\s{1,40}(?:password|passwd)[ \t]+)(\S+)");
        // set_password("x"), builder.password("x"), PSCredential("user", "x"): the quoted arguments.
        static readonly Regex SecretCall = Rx(@"(?<![A-Za-z0-9_$])((?>[A-Za-z_$][A-Za-z0-9_$]*))\((?=[ \t]*(?:\\{0,3}[""'`]|[bBfFrRuU@$]{1,2}[""']))");
        // | name | value | in a Markdown table.
        static readonly Regex TableRow = Rx(@"(?m)^[ \t\v\f]*\|[ \t]*[`*_]{0,3}((?>[A-Za-z0-9_$][A-Za-z0-9_.\-]{0,127}))[`*_]{0,3}[ \t]*\|[ \t]*(?=[^|\s])");
        // Terraform: variable "db_password" { default = "x" }
        static readonly Regex TerraformDefault = Rx(@"\bvariable[ \t]+""([A-Za-z0-9_\-]{1,128})""\s{0,20}\{[^{}]{0,1000}?\bdefault[ \t]*=[ \t]*(?=\S)");
        // aws configure set NAME x, npm config set NAME x, dotnet user-secrets set NAME x.
        static readonly Regex ConfigSet = Rx(@"(?i)\b(?:configure|config|user-secrets)[ \t]+set[ \t]+[""']?([^\s""'=]{1,200})[""']?(?:[ \t]+|=)(?=[^\s\-])");
        static readonly char[] XmlValueEnds = { '<', '\r', '\n' }, TableValueEnds = { '|', '\r', '\n' };

        /// <summary>After each match of "key" whose first group is a secret name, masks the value that starts there. valueEnd gives its end, or less for no value.</summary>
        static string MaskValueAfter(string s, Regex key, Func<ValueScan, int, int> valueEnd)
        {
            var m = key.Match(s);
            if (!m.Success) return s;
            var scan = new ValueScan(s);
            while (m.Success)
            {
                int i = m.Index + m.Length, next = i;
                if (KeyIsSecret(m.Groups[1].Value))
                {
                    int end = valueEnd(scan, i);
                    if (end > i) next = end;
                }
                m = key.Match(s, next);
            }
            return scan.Result();
        }

        static int QuotedValue(ValueScan scan, int i)
        {
            if (!scan.QuoteAt(i, out int at, out int slashes)) return -1;
            int end = scan.QuotedEnd(i, at, slashes);
            scan.Cut(i, end);
            return end;
        }

        static int QuotedOrLine(ValueScan scan, int i)
        {
            int end = QuotedValue(scan, i);
            if (end < 0 && string.CompareOrdinal(scan.Text, i, Mark, 0, Mark.Length) != 0) scan.Cut(i, end = scan.Eol(i));
            return end;
        }

        static string MaskPairs(string s)
        {
            s = MaskValueAfter(s, QuotedPair, (scan, i) =>
            {
                // Not "NAME","value": the second text is the name of the next pair there.
                if (!scan.QuoteAt(i, out int at, out int slashes)) return -1;
                int end = scan.QuotedEnd(i, at, slashes), after = end;
                while (after < s.Length && (s[after] == ' ' || s[after] == '\t')) after++;
                if (after < s.Length && s[after] == ':') return -1;
                scan.Cut(i, end);
                return end;
            });
            s = MaskValueAfter(s, XmlElement, (scan, i) =>
            {
                // Only with the closing tag right after the text: "<token>" alone is a placeholder in a sentence.
                int end = s.IndexOfAny(XmlValueEnds, i);
                if (end < 0 || end + 1 >= s.Length || s[end] != '<' || s[end + 1] != '/') return -1;
                scan.Cut(i, end);
                return end;
            });
            s = MaskValueAfter(s, NameValue, QuotedOrLine);
            s = MaskValueAfter(s, EnvCommand, QuotedOrLine);
            s = MaskValueAfter(s, TerraformDefault, QuotedOrLine);
            s = MaskValueAfter(s, ConfigSet, (scan, i) =>
            {
                int end = QuotedValue(scan, i);
                if (end >= 0 || string.CompareOrdinal(s, i, Mark, 0, Mark.Length) == 0) return end;
                for (end = i; end < s.Length && !IsSpace(s[end]);) end++;
                scan.Cut(i, end);
                return end;
            });
            s = MaskValueAfter(s, TableRow, (scan, i) =>
            {
                int end = s.IndexOfAny(TableValueEnds, i);
                if (end < 0) end = s.Length;
                while (end > i && (s[end - 1] == ' ' || s[end - 1] == '\t')) end--;
                scan.Cut(i, end);
                return end;
            });
            s = MaskValueAfter(s, SecretCall, (scan, i) => scan.Group(i - 1));
            s = NetrcPassword.Replace(s, "$1" + Mark);
            // The pattern has no group: every match is a secret word.
            var word = WordQuoted.Match(s);
            if (!word.Success) return s;
            var quoted = new ValueScan(s);
            while (word.Success)
            {
                int i = word.Index + word.Length, end = QuotedValue(quoted, i);
                word = WordQuoted.Match(s, Math.Max(i, end));
            }
            return quoted.Result();
        }

        // ---------- headers, URLs, command lines ----------

        // The header name makes a short value certain enough. BearerToken takes a longer one anywhere.
        static readonly Regex AuthHeader = Rx(@"(?i)(\bauthorization\\?[""']?\s*[:=]\s*\\?[""']?(?:bearer|basic|token|api-?key)\s+)(?!(?:tokens?|auth|authentication)(?:\s|$))[^\s""',;\\$<{\[(][^\s""',;\\]*");
        // The rest of a header with name=value pairs: up to a quote or the end of the line. A quoted value is part of it: a
        // quote right after "=", closed before the next pair or never closed.
        const string HeaderPairs = @"[^\r\n""'\\]*(?:(?<==)\\?""(?:[^""\\\r\n]*\\?""(?=\s*(?:[;,""'\\]|$))|[^""\r\n]*(?=[\r\n]|$))[^\r\n""'\\]*)*";
        // Cookie: a=b; c="d". The whole list.
        static readonly Regex CookieHeader = Rx(@"(?i)(\bcookie\\?[""']?\s*:\s*\\?[""']?)[^\s=;,""'\\]{1,128}=" + HeaderPairs);
        const string AuthName = @"(?i)(\bauthorization\\?[""']?[ \t]*[:=][ \t]*\\?[""']?";
        // Authorization: Digest username="x", response="y", and other schemes with pairs.
        static readonly Regex AuthPairs = Rx(AuthName + @"[a-z][\w\-]{0,30}[ \t]+)(?=[a-z][\w\-]{0,30}=[^\s=>])" + HeaderPairs);
        // Authorization: <value>, or with a scheme not named above. Only a value that does not look like a word or code:
        // 8 characters or more with a digit, or 20 or more.
        static readonly Regex AuthRaw = Rx(AuthName + @"(?:[a-z][\w\-]{0,30}[ \t]+)?)(?!https?://)(?=[^\s""',;\\]{20}|[^\s""',;\\0-9]{0,19}[0-9])[^\s""',;\\$<>{}()\[\]=][^\s""',;\\$<>{}()\[\]]{7,}(?=[\s""',;\\]|$)");
        static readonly Regex BearerToken = Rx(@"(?i)\b(bearer)\s+[A-Za-z0-9._~+/\-]{12,}=*");
        // Basic auth only for a base64 blob, so prose like "basic configuration" stays.
        static readonly Regex BasicAuth = Rx(@"(?i)\b(basic)\s+[A-Za-z0-9+/]{16,}={0,2}(?![A-Za-z0-9+/=])");
        // scheme://user:password@host. The user can be empty (redis://:x@host). A password can hold "@" (the last one before
        // the path ends it) or "/" (then it goes to the next "@"). Digits and then the path are a port, not a password.
        static readonly Regex UrlCreds = Rx(
            @"(?i)\b([a-z][a-z0-9+.\-]*://[^\s:/@]*):(?![0-9]{1,5}(?:[/\s]|$))(?![/\\])(?:[^\s@/]+(?:@[^\s@/?#]+)*|[^\s@""'<>]{1,512})@");
        // A token as the user of a URL: a long one, or one with a known prefix. Runs after UrlCreds. A "?" or "#" ends the
        // host, so an e-mail address in a query is not a user.
        static readonly Regex UrlUserToken = Rx(@"(://)(?:[^\s:/@?#""'<>\\()\[\]]{21,}|(?:sk-|[sr]k_|gh[pousr]_|github_pat_|glpat-|npm_|xox[abprs]-|AKIA|AIza|eyJ)[^\s:/@?#""'<>\\()\[\]]*)(?=(?::(?:\[redacted\])?)?@)");
        static readonly Regex JdbcThin = Rx(@"(?i)(\bjdbc:oracle:thin:[^\s/@:]{1,128}/)[^\s@]{1,512}(?=@)");
        // The value of a flag: a group in brackets (-Password (Get-It "x")), a quoted text, or a word.
        const string FlagArg = @"\((?>(?:[^()\r\n]|\([^()\r\n]{0,200}\)){0,400})\)|""[^""]*""|'[^']*'|[""'][^\r\n]*|\S+";
        const string QuotedOrWord = @"(""[^""]*""|'[^']*'|\S+)";
        // Not after a letter or a dash: "the change-password form" is a sentence, not a flag.
        static readonly Regex FlagSecret = Rx(
            @"(?i)(?<![A-Za-z0-9_\-])(--?(?:password|passwd|passphrase|pwd|pw|token|secret|api-key|apikey|access-key|secret-key|encryption-key|client-secret)(?:[ \t]*[:?]?=[ \t]*|\s+))(?!-[ \t])(" + FlagArg + ")");
        // Any other flag, when FlagIsSecret says so: --db_password x, -DbPassword x. One dash only at the start of a line or
        // after whitespace (also the stand-in for the sign of a changed line). A value that starts with a dash counts only
        // when it looks like a secret.
        // The value is matched only after a secret flag: MaskFlags looks for more flags inside any other value (sh -c "tool --db_password x").
        static readonly Regex FlagName = Rx(
            @"(?:(?<![A-Za-z0-9_\-])--|(?<=[ \t\v\f\n]|^)-)((?>[A-Za-z0-9][A-Za-z0-9_\-]*))[ \t]+(?=[^\s\-=|;&<>]|-(?=[^\s]{0,19}[0-9]|[^\s]{20})[^\s\-][^\s]{7})");
        static readonly Regex FlagValue = Rx(@"\G(?:" + FlagArg + ")");
        // A YAML list of arguments: "- --password" and the value in the next item.
        static readonly Regex YamlArgument = Rx(@"(?m)^([ \t\v\f]*-[ \t]+[""']?--?([A-Za-z][A-Za-z0-9_\-]{0,63})[""']?[ \t]*\r?\n[ \t\v\f]*-[ \t]+)([^\r\n]+)");
        // curl -u user:pw / --user user:pw, also quoted as a whole, and sshpass -p pw gitleaks:allow (redaction pattern description)
        static readonly Regex UserFlag = Rx(@"(?i)((?:\s|^)(?:-u|--(?:proxy-)?user)(?:=|\s+))(\\{0,3}[""']|)((?:[^\s:""'\\]|\\(?![""']))+):");
        static readonly Regex UserValue = Rx(@"\G(?:""[^""]*""|'[^']*'|[^\s""']+)");
        static readonly Regex CurlUser = Rx(@"(\bcurl(?:\.exe)?(?=\s)[^\r\n|;&]{0,400}?\s-u[^\s:""'\-=][^\s:""']{0,127}:)(\S+)");
        // tool -u user -p pw. Not for mysql and psql, where "-p name" asks for the password and names the database.
        static readonly Regex UserThenPass = Rx(@"(?i)(\s-u(?:ser(?:name)?)?\s+\S{1,256}\s+-p(?:ass(?:word)?)?[ \t]+)(?!-)" + QuotedOrWord);
        static readonly Regex AsksForPass = Rx(@"(?i)\b(?:mysql|mariadb|psql|pg_dump|pg_restore)");
        static readonly Regex CommandPass = Rx(
            @"(?i)(\b(?:docker|podman|nerdctl)\s+login\b[^\r\n|;&]{0,200}?\s(?:-p|--password)\s+|\b(?:psexec(?:64)?|plink|pscp|psftp|smbclient|winexe)(?:\.exe)?\b[^\r\n|;&]{0,200}?\s-(?:p|pw)\s+|\bredis-cli(?:\.exe)?\b[^\r\n|;&]{0,200}?\s(?:-a|--pass)\s+)(?!-)" + QuotedOrWord);
        // echo "x" | docker login --password-stdin. A variable stays.
        static readonly Regex StdinPass = Rx(
            @"(?i)(""[^""\r\n]{1,1000}""|'[^'\r\n]{1,1000}'|(?<=\b(?:echo|printf)[ \t]{1,8}(?:-n[ \t]{1,8})?)[^\s""'|]{1,1000})(?=[ \t]*\|[^\r\n|]{0,300}[ \t]--password-stdin\b)");
        static readonly Regex OneVariable = Rx(@"\A[""']?\$[A-Za-z0-9_:{}]+[""']?\z");
        static readonly Regex SshPass = Rx(@"(?i)(\bsshpass\s+-p\s*)" + QuotedOrWord);
        // mysql, mysqldump, mysqladmin, mysqlimport, mariadb -pSECRET (no space: with a space, -p only prompts). -P is the port.
        static readonly Regex MysqlPass = Rx(@"(?i)(\b(?:mysql[a-z_]*|mariadb[a-z_\-]*)\b[^\r\n|;&]{0,200}?\s(?-i:-p))(?=[^\s\-])(?!(?:ort|rompt|rotocol|ipe|ager)\b)" + QuotedOrWord);
        static readonly Regex ArchivePass = Rx(@"(\b(?:7z[ar]?|7za|rar|unrar)(?:\.exe)?(?=\s)[^\r\n|;&]{0,200}?\s-h?p)(?=[^\s\-])" + QuotedOrWord);
        static readonly Regex ZipPass = Rx(@"(\b(?:zip|unzip)(?=\s)[^\r\n|;&]{0,200}?\s-P[ \t]*)(?![\s\-])" + QuotedOrWord);
        static readonly Regex OpensslPass = Rx(@"(?i)(\s-{1,2}pass(?:in|out|word)?[ \t]+pass:)(\S+)");
        // Windows: cmdkey /pass:x, schtasks /rp x, net user name x, net use \\host\share x.
        static readonly Regex SlashFlag = Rx(@"(?i)(\s/(?:pass|password|passwd|pwd|pw|rp)(?::|[ \t]+))(?![/\s])" + QuotedOrWord);
        static readonly Regex SchtasksPass = Rx(@"(?i)(\bschtasks(?:\.exe)?\b[^\r\n|;&]{0,300}?\s/p[ \t]+)(?![/\s])" + QuotedOrWord);
        static readonly Regex NetUser = Rx(@"(?i)(\bnet1?(?:\.exe)?[ \t]+user[ \t]+(?:""[^""\r\n]*""|\S+)[ \t]+)(?![/\s])" + QuotedOrWord);
        static readonly Regex NetUse = Rx(@"(?i)(\bnet1?(?:\.exe)?[ \t]+use[ \t]+(?:[a-z*]:[ \t]+)?\\\\\S+[ \t]+)(?![/\s])" + QuotedOrWord);
        static readonly Regex FromLiteral = Rx(@"(--from-literal(?:=|\s+)[^\s=]{1,128}=)" + QuotedOrWord);
        // curl -b "name=value". A value with no "=" is the name of a file.
        static readonly Regex CurlCookie = Rx(
            @"(?i)(\b(?:curl|wget|http|https|xh)(?:\.exe)?(?=\s)[^\r\n|;&]{0,400}?\s(?-i:-b|--cookie)(?:=|\s+))(""[^""\r\n]*=[^""\r\n]*""|'[^'\r\n]*=[^'\r\n]*'|[^\s""'=]+=\S*)");
        static readonly Regex SecureCall = Rx(@"(?i)\bConvertTo-SecureString\b");
        static readonly Regex SecurePiped = Rx(@"(?i)(""[^""\r\n]*""|'[^'\r\n]*')(\s*\|\s*ConvertTo-SecureString\b)");

        /// <summary>Masks the value of each flag with a secret name. After any other flag the scan goes on right after its name.</summary>
        static string MaskFlags(string s)
        {
            StringBuilder sb = null;
            int copied = 0, flags = 0;
            var m = FlagName.Match(s);
            while (m.Success)
            {
                if (++flags > RedactMaxKeys) return UncheckedText;
                int next = m.Index + m.Length;
                if (FlagIsSecret(m.Groups[1].Value))
                {
                    var v = FlagValue.Match(s, next);
                    if (v.Success)
                    {
                        sb ??= new StringBuilder(s.Length);
                        sb.Append(s, copied, next - copied).Append(Mark);
                        copied = next = v.Index + v.Length;
                    }
                }
                m = FlagName.Match(s, next);
            }
            return sb == null ? s : sb.Append(s, copied, s.Length - copied).ToString();
        }

        /// <summary>
        /// The plain text given to ConvertTo-SecureString, wherever it stands: before or after the switches, after -String,
        /// with or without quotes, or piped in. Names of parameters and variables stay.
        /// </summary>
        static string MaskSecureString(string s)
        {
            var m = SecureCall.Match(s);
            if (!m.Success) return s;
            s = SecurePiped.Replace(s, Mark + "$2");
            var o = new Masked(s);
            int n = s.Length;
            for (m = SecureCall.Match(s); m.Success;)
            {
                int i = m.Index + m.Length;
                while (i < n)
                {
                    char c = s[i];
                    if (IsIndent(c) || c == '(' || c == '`' || (c == '\r' && s[i - 1] == '`') || (c == '\n' && (s[i - 1] == '`' || s[i - 1] == '\r'))) { i++; continue; }
                    if (c == ')' || c == '|' || c == ';' || c == '}' || c == '\r' || c == '\n') break;
                    int e = i + 1;
                    if (c == '"' || c == '\'')
                    {
                        while (e < n && s[e] != c && s[e] != '\n') e++;
                        if (e < n && s[e] == c) e++;
                        o.Cut(i, e);
                    }
                    else
                    {
                        while (e < n && !IsSpace(s[e]) && s[e] != ')' && s[e] != '|' && s[e] != ';') e++;
                        if (c != '-' && c != '$' && c != '@' && string.CompareOrdinal(s, i, Mark, 0, Mark.Length) != 0) o.Cut(i, e);
                    }
                    i = e;
                }
                m = SecureCall.Match(s, i);
            }
            return o.ToString();
        }

        static bool AllDigits(string s, int from, int to)
        {
            for (int i = from; i < to; i++) if (s[i] < '0' || s[i] > '9') return false;
            return to > from;
        }

        /// <summary>-u user:password. In quotes the password goes to the closing one. Two numbers are a user id and a group id.</summary>
        static string MaskUserPass(string s)
        {
            var m = UserFlag.Match(s);
            if (!m.Success) return s;
            var o = new Masked(s);
            while (m.Success)
            {
                int i = m.Index + m.Length, end = i;
                if (m.Groups[2].Length > 0)
                {
                    char q = m.Groups[2].Value[^1];
                    while (end < s.Length && s[end] != q && s[end] != '\r' && s[end] != '\n') end++;
                    if (m.Groups[2].Length > 1) while (end > i && s[end - 1] == '\\') end--;
                }
                else
                {
                    var v = UserValue.Match(s, i);
                    if (v.Success) end = v.Index + v.Length;
                }
                var user = m.Groups[3];
                bool ids = m.Groups[2].Length == 0 && AllDigits(s, user.Index, user.Index + user.Length) && AllDigits(s, i, end);
                if (end > i && !ids) o.Cut(i, end);
                m = UserFlag.Match(s, Math.Max(end, i));
            }
            return o.ToString();
        }

        /// <summary>Best-effort masking of common secret formats in text shown in the UI.</summary>
        public static string Redact(string s) => Redact(s, false);

        static string Redact(string s, bool path)
        {
            if (string.IsNullOrEmpty(s)) return s;
            try
            {
                s = MaskKeyBlocks(s);
                foreach (var r in SecretPatterns) s = r.Replace(s, Mark);
                s = Webhook.Replace(s, "$1" + Mark);
                s = AuthHeader.Replace(s, "$1[redacted]");
                s = AuthPairs.Replace(s, "$1[redacted]");
                s = AuthRaw.Replace(s, "$1[redacted]");
                s = CookieHeader.Replace(s, "$1[redacted]");
                s = BearerToken.Replace(s, "$1 [redacted]");
                s = BasicAuth.Replace(s, "$1 [redacted]");
                s = UrlCreds.Replace(s, "$1:[redacted]@");
                s = UrlUserToken.Replace(s, "$1[redacted]");
                s = JdbcThin.Replace(s, "$1[redacted]");
                // Before the flags: in "-Password (ConvertTo-SecureString "x" ...)" the flag would take the name of the cmdlet as its value.
                s = MaskSecureString(s);
                s = FlagSecret.Replace(s, "$1[redacted]");
                s = MaskFlags(s);
                if ((object)s == UncheckedText) return s;
                s = YamlArgument.Replace(s, m => FlagIsSecret(m.Groups[2].Value) ? m.Groups[1].Value + Mark : m.Value);
                s = MaskUserPass(s);
                s = CurlUser.Replace(s, "$1[redacted]");
                var text = s;
                s = UserThenPass.Replace(s, m =>
                {
                    int from = Math.Max(0, m.Index - 200);
                    from = m.Index == 0 ? 0 : Math.Max(from, text.LastIndexOf('\n', m.Index - 1, m.Index - from) + 1);
                    return AsksForPass.Match(text, from, m.Index - from).Success ? m.Value : m.Groups[1].Value + Mark;
                });
                s = CommandPass.Replace(s, "$1[redacted]");
                if (s.Contains("--password-stdin", StringComparison.OrdinalIgnoreCase)) s = StdinPass.Replace(s, m => OneVariable.IsMatch(m.Value) ? m.Value : Mark);
                s = SshPass.Replace(s, "$1[redacted]");
                s = MysqlPass.Replace(s, "$1[redacted]");
                s = ArchivePass.Replace(s, "$1[redacted]");
                s = ZipPass.Replace(s, "$1[redacted]");
                s = OpensslPass.Replace(s, "$1[redacted]");
                s = SlashFlag.Replace(s, "$1[redacted]");
                s = SchtasksPass.Replace(s, "$1[redacted]");
                s = NetUser.Replace(s, "$1[redacted]");
                s = NetUse.Replace(s, "$1[redacted]");
                s = FromLiteral.Replace(s, "$1[redacted]");
                s = CurlCookie.Replace(s, "$1[redacted]");
                s = MaskPairs(s);
                return MaskAssigned(s, path);
            }
            catch (RegexMatchTimeoutException)
            {
                // Fail closed: do not show text we could not check.
                return UncheckedText;
            }
        }

        static string Trunc(string s, int n)
        {
            if (string.IsNullOrEmpty(s)) return s;
            s = Regex.Replace(s, @"\s+", " ").Trim();
            return s.Length <= n ? s : s.Substring(0, n - 1) + "…";
        }

        /// <summary>The file or folder that a tool call names, or null.</summary>
        static string ToolPath(JsonElement input)
        {
            if (input.ValueKind != JsonValueKind.Object) return null;
            foreach (var k in new[] { "file_path", "notebook_path", "path" })
            {
                var v = J.Str(input, k);
                if (!string.IsNullOrEmpty(v)) return v;
            }
            return null;
        }

        static string ToolDetail(JsonElement input)
        {
            if (input.ValueKind != JsonValueKind.Object) return null;
            var path = ToolPath(input);
            if (path != null) return Path.GetFileName(path.TrimEnd('\\', '/')) is var n && n.Length > 0 ? n : path;
            var cmd = J.Str(input, "command");
            if (!string.IsNullOrEmpty(cmd)) return cmd;
            var url = J.Str(input, "url");
            if (!string.IsNullOrEmpty(url) && Uri.TryCreate(url, UriKind.Absolute, out var u)) return u.Host;
            foreach (var k in new[] { "description", "pattern", "query", "skill", "title", "recap" })
            {
                var v = J.Str(input, k);
                if (!string.IsNullOrEmpty(v)) return v;
            }
            return null;
        }

        public const int FeedWindowMinutes = 120;

        /// <summary>One line of the feed. Text is masked and cut. Tool (the name of the tool) and PathKey are not masked: the page compares
        /// PathKey with the hidden projects, and it is null when the masking would change it (see FolderKey).</summary>
        sealed class FeedItem { public long Ts; public string Kind, Tool, Text, PathKey; public bool HasPath; }

        /// <summary>The feed items of one transcript, kept until the file changes or no feed was asked for (TrimFeed). Its texts are masked, see FeedItem.</summary>
        sealed class FeedPart
        {
            /// <summary>Key: the file and what else the items depend on. Stamp: new for each read. Since: older lines were left out.</summary>
            public string Key, Stamp;
            public long Since, ReadTick;
            /// <summary>A text or a folder could not be checked for secrets, maybe only because the computer was busy: read again after a while.</summary>
            public bool Unchecked;
            public readonly List<FeedItem> Items = new List<FeedItem>();
        }

        /// <summary>By session id. Holds the sessions of the last feed only.</summary>
        Dictionary<string, FeedPart> _feedParts = new Dictionary<string, FeedPart>();
        long _feedTick;
        /// <summary>The feed items go out of memory when no feed was asked for in this time, in ms.</summary>
        public const int FeedIdleMs = 10 * 60_000;
        /// <summary>Drops the feed items when no page asks for them any more. Returns how many sessions are left. Use it under the store lock.</summary>
        public int TrimFeed(long tick)
        {
            if (_feedParts.Count > 0 && tick - _feedTick >= FeedIdleMs) _feedParts = new Dictionary<string, FeedPart>();
            return _feedParts.Count;
        }
        /// <summary>Transcripts read for the feed, for the tests.</summary>
        public int FeedReads { get; private set; }

        /// <summary>The latest activity. version: the one of the answer that the page shows (see SameAnswer).</summary>
        public object Feed(int max = 80, string version = null) => Feed(max, version, Environment.TickCount64);

        public object Feed(int max, string version, long tick) => Feed(max, version, tick, Now());

        /// <summary>now: the time to make the answer for.</summary>
        public object Feed(int max, string version, long tick, long now)
        {
            long since = now - FeedWindowMinutes * 60_000L;
            var live = ReadLiveSessions().GroupBy(l => l.Sid).ToDictionary(g => g.Key, g => g.First());
            var sids = new HashSet<string>(live.Keys);
            foreach (var m in S.Sessions.Values) if (m.Last >= now - 30 * 60_000 && m.File != null) sids.Add(m.Sid);

            var parts = new Dictionary<string, FeedPart>();
            var items = new List<(FeedItem item, string sid, string root, string projectKey, string cwdKey, string name)>();
            var inputs = new List<object> { _run, max };
            foreach (var sid in sids)
            {
                if (!S.Sessions.TryGetValue(sid, out var m) || m.File == null || m.IsForgotten) continue;
                var part = ReadFeedPart(sid, m, since, tick);
                if (part == null) continue;
                parts[sid] = part;
                var root = S.RootOf(sid);
                // So the page can leave out a hidden project: the session's project, and the folder it is in now.
                string projectKey = Store.ProjectKey(S.ProjCwd(sid, m.Cwd)), cwdKey = Store.ProjectKey(m.Cwd);
                var name = live.TryGetValue(sid, out var l) && !string.IsNullOrEmpty(l.Name) ? l.Name : (m.Name ?? Store.ProjectName(m.Cwd));
                inputs.AddRange(new object[] { sid, root, projectKey, cwdKey, name, part.Stamp });
                foreach (var x in part.Items) if (x.Ts >= since && x.Ts > m.Forgotten) items.Add((x, sid, root, projectKey, cwdKey, name));
            }
            _feedParts = parts;
            _feedTick = tick;
            // Items leave the window at the old end only, so their number says which ones are left.
            inputs.Add(items.Count);
            var hash = HashInputs(inputs);
            if (SameAnswer(version, hash, tick)) return new { unchanged = true, version, now };
            return new
            {
                now, version = VersionOf(hash, tick), windowMinutes = FeedWindowMinutes,
                items = items.OrderBy(x => x.item.Ts).Skip(Math.Max(0, items.Count - max))
                    .Select(x => FeedRow(x.item, x.sid, x.root, x.projectKey, x.cwdKey, x.name)).ToList()
            };
        }

        static object FeedRow(FeedItem x, string sid, string root, string projectKey, string cwdKey, string session) => x.Kind == "tool"
            ? new { ts = x.Ts, sid, root, projectKey, cwdKey, session, kind = x.Kind, tool = x.Tool, hasPath = x.HasPath, pathKey = x.PathKey, text = x.Text }
            : new { ts = x.Ts, sid, root, projectKey, cwdKey, session, kind = x.Kind, text = x.Text };

        /// <summary>The items at the end of a transcript, from memory while the file is the same. Null when it is gone or cannot be read now.</summary>
        FeedPart ReadFeedPart(string sid, SessMeta m, long since, long tick)
        {
            try
            {
                var fi = new FileInfo(m.File);
                if (!fi.Exists) return null;
                // Before the read: lines that come during it give the file another length, and it is read again.
                var key = HashInputs(new object[] { m.File, fi.Length, fi.LastWriteTimeUtc.Ticks, m.Cwd, C.FeedShowText });
                if (_feedParts.TryGetValue(sid, out var old) && old.Key == key && old.Since <= since && !(old.Unchecked && tick - old.ReadTick >= UnchangedMs)) return old;
                var part = new FeedPart { Key = key, Stamp = Guid.NewGuid().ToString("N"), Since = since, ReadTick = tick };
                FeedReads++;
                foreach (var line in TailLines(m.File, 512 * 1024)) AddFeedItems(part, line, m.Cwd);
                return part;
            }
            // A transcript deleted or locked (cleanup, AV, backup) between the check and the read skips only this session.
            catch (Exception ex) when (ex is IOException || ex is UnauthorizedAccessException) { return null; }
        }

        void AddFeedItems(FeedPart part, string line, string sessionCwd)
        {
            if (!(line.Contains("\"type\":\"assistant\"") || line.Contains("\"type\":\"user\"") || line.Contains("compact_boundary") || line.Contains("\"queued_command\""))) return;
            string Shown(string text, int length)
            {
                if (!C.FeedShowText) return null;
                var s = Redact(text);
                if (s == UncheckedText) part.Unchecked = true;
                return Trunc(s, length);
            }
            try
            {
                using var doc = JsonDocument.Parse(line);
                var r = doc.RootElement;
                if (J.Bool(r, "isSidechain")) return;
                long ts = J.ParseTs(J.Str(r, "timestamp"));
                if (ts < part.Since) return;
                var type = J.Str(r, "type");
                if (type == "user" && J.Obj(r, "message", out var um) && !J.Bool(r, "isMeta") && !J.Bool(r, "isCompactSummary"))
                {
                    var t = Store.PromptText(um);
                    if (t != null) part.Items.Add(new FeedItem { Ts = ts, Kind = "prompt", Text = Shown(t, 400) });
                }
                else if (type == "assistant" && J.Obj(r, "message", out var am) && J.Arr(am, "content", out var content))
                {
                    foreach (var b in content.EnumerateArray())
                    {
                        var bt = J.Str(b, "type");
                        if (bt == "text")
                        {
                            var txt = J.Str(b, "text");
                            if (!string.IsNullOrWhiteSpace(txt)) part.Items.Add(new FeedItem { Ts = ts, Kind = "text", Text = Shown(txt, 400) });
                        }
                        else if (bt == "tool_use")
                        {
                            var tool = Store.ShortTool(J.Str(b, "name"));
                            string detail = null, path = null;
                            if (b.TryGetProperty("input", out var inp)) { detail = ToolDetail(inp); path = C.FeedShowText ? ToolPath(inp) : null; }
                            // The file or folder the tool worked on can be in another project than the session. It is named as a
                            // project key, so it goes in as the folder of something in it.
                            bool notChecked = false;
                            var pathKey = path == null ? null : FolderKey(path + "\\_", J.Str(r, "cwd") ?? sessionCwd, out notChecked);
                            if (notChecked) part.Unchecked = true;
                            part.Items.Add(new FeedItem { Ts = ts, Kind = "tool", Tool = tool, HasPath = path != null, PathKey = pathKey, Text = Shown(detail, 160) });
                        }
                    }
                }
                else if (type == "attachment")
                {
                    var t = Store.QueuedPrompt(r);
                    if (t != null) part.Items.Add(new FeedItem { Ts = ts, Kind = "prompt", Text = Shown(t, 400) });
                }
                else if (type == "system" && J.Str(r, "subtype") == "compact_boundary")
                {
                    part.Items.Add(new FeedItem { Ts = ts, Kind = "compact", Text = "Context compacted" });
                }
            }
            // The second one: a line that System.Text.Json parses and then cannot read costs only that line, not the feed.
            catch (Exception ex) when (ex is JsonException || ex is InvalidOperationException) { }
        }

        static IEnumerable<string> TailLines(string path, int bytes)
        {
            byte[] buf;
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                long start = Math.Max(0, fs.Length - bytes);
                fs.Seek(start, SeekOrigin.Begin);
                buf = new byte[fs.Length - start];
                int read = 0;
                while (read < buf.Length) { int n = fs.Read(buf, read, buf.Length - read); if (n <= 0) break; read += n; }
                if (start > 0)
                {
                    int nl = Array.IndexOf(buf, (byte)'\n');
                    if (nl < 0) yield break;
                    buf = buf.Skip(nl + 1).ToArray();
                }
            }
            var text = Encoding.UTF8.GetString(buf);
            foreach (var l in text.Split('\n')) if (l.Length > 2) yield return l;
        }

        // ---------- /api/diff ----------

        /// <summary>What the changes panel shows for a session. The server uses the two parts, so it reads files outside the store lock.</summary>
        public object Diff(string sid, string open = null, string all = null, string version = null) => Changes(FindChanges(sid), open, all, version);

        /// <summary>tick: see Changes.</summary>
        public object Diff(string sid, string open, string all, string version, long tick) => Changes(FindChanges(sid), open, all, version, tick);

        /// <summary>What Changes needs from the store.</summary>
        public sealed class ChangesTarget
        {
            public string Sid, Cwd, File;
            /// <summary>Forgotten and not used since.</summary>
            public bool Forgotten;
            /// <summary>Edits up to this time were forgotten.</summary>
            public long ForgottenUntil;
            /// <summary>The folder is in gitDiffFolders: show the Git diff.</summary>
            public bool Git;
            /// <summary>Keys of edits that the store counts for another session (a continued chat repeats messages of the old transcript).</summary>
            internal HashSet<string> Others = new HashSet<string>();
        }

        /// <summary>Call under the store lock.</summary>
        public ChangesTarget FindChanges(string sid)
        {
            if (sid != null && S.Sessions.TryGetValue(sid, out var gone) && gone.IsForgotten) return new ChangesTarget { Sid = sid, Forgotten = true };
            var t = new ChangesTarget { Sid = sid, Cwd = SessionCwd(sid) };
            t.Git = C.DiffEnabled && C.GitDiffAllowed(t.Cwd);
            if (!C.DiffEnabled || t.Git || string.IsNullOrEmpty(sid) || !S.Sessions.TryGetValue(sid, out var m) || m.File == null) return t;
            t.File = m.File; t.ForgottenUntil = m.Forgotten;
            foreach (var e in S.Events.Values) if (e.K == 'e' && e.Sid != sid) t.Others.Add(e.Key);
            return t;
        }

        /// <summary>
        /// The changes of a session: from its transcript, or from Git in a folder the user trusts. Safe to call outside the store lock.
        /// "open" has the ids of the files that are open on the page: only those get lines. Null: the page does not know the ids
        /// yet, and the first files count as open. "all" has the ids of the files to show whole. "version" is the version of the
        /// answer that the page shows: when the new one would be the same, the answer only says so.
        /// </summary>
        public object Changes(ChangesTarget t, string open = null, string all = null, string version = null) =>
            Changes(t, open, all, version, Environment.TickCount64);

        /// <summary>tick: the time in ms on a clock that only goes forward (Environment.TickCount64). The age of what is kept is
        /// counted on it, as for the live view and the feed: a system clock that is set back must not keep an old list.</summary>
        public object Changes(ChangesTarget t, string open, string all, string version, long tick)
        {
            if (t.Forgotten) return NoChanges(null, "This session was forgotten");
            if (!C.DiffEnabled || t.Git) return DiffForCwd(t.Cwd);
            if (t.File == null) return NoChanges(t.Cwd, "No transcript for this session yet");
            try
            {
                var entry = CacheEntry(t.Sid, tick);
                var list = entry.List;
                if (list == null || tick - list.At >= ChangesFreshMs)
                    lock (entry.Reading)
                    {
                        // Another request can have read it in the meantime.
                        list = entry.List;
                        if (list == null || tick - list.At >= ChangesFreshMs)
                        {
                            if (!File.Exists(t.File))
                            {
                                Forget(entry);
                                return NoChanges(t.Cwd, "The transcript of this session is gone (Claude Code deletes old ones), so its changes cannot be shown");
                            }
                            long at = tick;
                            var files = TranscriptFiles(t);
                            // A transcript that did not grow is not read again.
                            var sig = t.Cwd + "|" + string.Join("|", files.Select(f => { var fi = new FileInfo(f); return f + ":" + fi.Length + ":" + fi.LastWriteTimeUtc.Ticks; }));
                            list = list?.Sig == sig ? new ChangesList(at, sig, list.Stamp, list.Files) : new ChangesList(at, sig, Guid.NewGuid().ToString("N"), ReadChanges(t, files));
                            entry.List = list;
                        }
                    }
                var openIds = FileIds(open, ChangesMaxFiles);
                var allIds = FileIds(all, ChangesMaxWhole);
                var next = AnswerVersion(list, openIds, allIds);
                // Before the whole files are looked up: a page that only checks for news costs no read.
                if (version == next) { TrimCache(tick, entry, allIds); return new { source = "transcript", unchanged = true, version = next }; }
                var answer = ChangesAnswer(t, entry, list, openIds, allIds, next, tick);
                TrimCache(tick, entry, allIds);
                return answer;
            }
            catch (Exception ex) when (ex is IOException || ex is UnauthorizedAccessException)
            {
                return NoChanges(t.Cwd, "The transcript of this session cannot be read now");
            }
        }

        /// <summary>Tells one answer from another. An answer depends on what was read, and on the files that are open and whole.</summary>
        static string AnswerVersion(ChangesList list, HashSet<string> open, HashSet<string> all)
        {
            string Ids(HashSet<string> ids) => ids == null ? "-" : string.Join(",", ids.OrderBy(x => x, StringComparer.Ordinal));
            return Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(list.Stamp + "|" + Ids(open) + "|" + Ids(all)))).Substring(0, 32);
        }

        /// <summary>
        /// The file ids in a request, or null when it names no list. They are only compared with the ids of the session's files,
        /// so an unknown one does nothing. A list that is too long counts as empty, and a part that is no id is skipped.
        /// </summary>
        public static HashSet<string> FileIds(string list, int max)
        {
            if (list == null) return null;
            var ids = new HashSet<string>();
            if (list.Length > max * (FileIdLength + 1)) return ids;
            foreach (var id in list.Split(',')) if (PlainFileId.IsMatch(id) && ids.Count < max) ids.Add(id);
            return ids;
        }
        const int FileIdLength = 16;
        static readonly Regex PlainFileId = Rx(@"^[0-9A-F]{16}\z");

        static object NoChanges(string cwd, string reason) => new { source = "transcript", repo = false, cwd, reason };

        /// <summary>How long a list counts as new, before the size and time of the transcripts are looked at again.</summary>
        const int ChangesFreshMs = 4000;
        /// <summary>What the caches hold at most, next to what the current request uses: sessions, whole files, and characters of each.</summary>
        const int CacheSessions = 6, CacheWhole = 4 * ChangesMaxWhole;
        const long CacheListChars = 40_000_000, CacheWholeChars = 20_000_000;
        /// <summary>Text of edits that nobody asked for in this time is dropped: it is not redacted before it is shown.</summary>
        public const long ChangesIdleMs = 10 * 60_000;

        class CacheItem { public long Used, Order; }

        /// <summary>The changed files of a session as read, latest first. The rows are made for each request, because they depend on the open files.</summary>
        sealed class ChangesList
        {
            public readonly long At, Chars;
            /// <summary>Sig: the state of the transcripts. Stamp: new for each read.</summary>
            public readonly string Sig, Stamp;
            public readonly List<ChangedFile> Files;
            public ChangesList(long at, string sig, string stamp, List<ChangedFile> files) { At = at; Sig = sig; Stamp = stamp; Files = files; Chars = files.Sum(f => (long)f.KeptChars); }
        }

        sealed class WholeText : CacheItem
        {
            /// <summary>Tells whether the file has edits since the read.</summary>
            public string Stamp;
            public ShownText Text;
        }

        sealed class ChangesEntry : CacheItem
        {
            /// <summary>Held for a read of the transcripts, so requests for the same session do not all read them. A cached answer does not need it.</summary>
            public readonly object Reading = new object();
            public volatile ChangesList List;
            /// <summary>The lines of files shown whole, by file id.</summary>
            public readonly System.Collections.Concurrent.ConcurrentDictionary<string, WholeText> Whole = new System.Collections.Concurrent.ConcurrentDictionary<string, WholeText>();
        }

        /// <summary>By session id. Also the lock for this dictionary and for the CacheItem fields, held only for a moment.</summary>
        readonly Dictionary<string, ChangesEntry> _changesCache = new Dictionary<string, ChangesEntry>();
        long _cacheOrder;
        System.Threading.Timer _cacheTimer;

        /// <summary>tick: Environment.TickCount64, as all times of these caches.</summary>
        void Touch(CacheItem x, long tick) { x.Used = tick; x.Order = ++_cacheOrder; }

        ChangesEntry CacheEntry(string sid, long tick)
        {
            lock (_changesCache)
            {
                if (!_changesCache.TryGetValue(sid, out var e)) _changesCache[sid] = e = new ChangesEntry();
                Touch(e, tick);
                // Runs once, and again while the cache holds something. So the text also goes when no more requests come.
                _cacheTimer ??= new System.Threading.Timer(_ => TrimCache(Environment.TickCount64));
                _cacheTimer.Change(60_000, System.Threading.Timeout.Infinite);
                return e;
            }
        }

        void Forget(ChangesEntry entry)
        {
            lock (_changesCache) foreach (var k in _changesCache.Where(x => x.Value == entry).Select(x => x.Key).ToList()) _changesCache.Remove(k);
        }

        /// <summary>
        /// Drops what was not used for some time, and the least recently used parts above the limits. What the current request
        /// uses stays. Returns how many sessions and whole files are left.
        /// </summary>
        (int sessions, int whole) TrimCache(long now, ChangesEntry current = null, HashSet<string> ids = null)
        {
            lock (_changesCache)
            {
                if (current != null && ids != null) foreach (var id in ids) if (current.Whole.TryGetValue(id, out var w)) Touch(w, now);
                foreach (var x in _changesCache.Where(x => x.Value != current && now - x.Value.Used >= ChangesIdleMs).ToList()) _changesCache.Remove(x.Key);
                var sessions = _changesCache.OrderBy(x => x.Value.Order).ToList();
                int count = sessions.Count;
                long chars = sessions.Sum(x => x.Value.List?.Chars ?? 0);
                foreach (var x in sessions)
                {
                    if (count <= CacheSessions && chars <= CacheListChars) break;
                    if (x.Value == current) continue;
                    _changesCache.Remove(x.Key); count--; chars -= x.Value.List?.Chars ?? 0;
                }
                var whole = _changesCache.Values.SelectMany(e => e.Whole.Select(w => (entry: e, id: w.Key, item: w.Value))).OrderBy(w => w.item.Order).ToList();
                int left = whole.Count;
                chars = whole.Sum(w => (long)w.item.Text.Chars);
                foreach (var w in whole)
                {
                    if (w.entry == current && ids != null && ids.Contains(w.id)) continue;
                    if (left <= CacheWhole && chars <= CacheWholeChars && now - w.item.Used < ChangesIdleMs) continue;
                    w.entry.Whole.TryRemove(w.id, out _); left--; chars -= w.item.Text.Chars;
                }
                if (_changesCache.Count > 0) _cacheTimer?.Change(60_000, System.Threading.Timeout.Infinite);
                return (_changesCache.Count, left);
            }
        }

        /// <summary>Drops the text that is too old at the given time (as Environment.TickCount64), and says what is left. For the tests.</summary>
        public string TrimChanges(long now) { var (sessions, whole) = TrimCache(now); return sessions + " " + whole; }

        int _changesReads;
        /// <summary>How often the transcript of a session was read for its changes. For the tests.</summary>
        public int ChangesReads => _changesReads;

        static readonly Regex PlainSid = Rx(@"^[A-Za-z0-9-]+\z");

        /// <summary>The session's transcript, then those of its subagents.</summary>
        static List<string> TranscriptFiles(ChangesTarget t)
        {
            var list = new List<string> { t.File };
            // The id comes from the transcript. One like "\\host\share" or "..\x" would lead out of the project folder.
            if (!PlainSid.IsMatch(t.Sid)) return list;
            // Not through a link, as the scans of the store.
            var opts = new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint };
            foreach (var sub in Store.SubagentDirs(t.File, t.Sid))
            {
                list.AddRange(Directory.EnumerateFiles(sub, "*.jsonl", opts).OrderBy(f => f, StringComparer.OrdinalIgnoreCase));
            }
            return list;
        }

        public const int ChangesMaxFiles = 50, ChangesMaxFileLines = 300, ChangesMaxLines = 2000, ChangesMaxLineLength = 1000;
        /// <summary>Files that count as open when the page names none (OPEN_FILES in app.js), files shown whole at a time (WHOLE_FILES), and lines of such a file.</summary>
        public const int ChangesOpenFiles = 3, ChangesMaxWhole = 5, ChangesMaxWholeLines = 20000;
        /// <summary>Characters in a file shown whole, and in all of them in one answer. The other open files are bounded by their lines.</summary>
        public const int ChangesMaxWholeChars = 2_000_000, ChangesMaxAllWholeChars = 5_000_000;
        /// <summary>
        /// Text kept while reading, per file and for all. More than is shown, because lines are cut after the redaction: half a
        /// key does not look like one. No file keeps more than its limit, and half of the limit for all stays when it is full:
        /// enough for every file in the list, as the page can open any of them.
        /// </summary>
        const int KeepFileLines = 2 * ChangesMaxFileLines, KeepLines = 2 * ChangesMaxFiles * KeepFileLines, KeepLineLength = 4 * ChangesMaxLineLength, KeepWholeLines = 2 * ChangesMaxWholeLines;
        const int KeepFileChars = 200_000, KeepChars = 2 * ChangesMaxFiles * KeepFileChars, KeepWholeChars = 2 * ChangesMaxWholeChars;

        sealed class ChangedFile
        {
            public string Key, Id, File;
            public long Last;
            public int Add, Del, Edits, Kept, KeptChars;
            public bool New, Replaced, Shortened;
            /// <summary>The latest edits, oldest first.</summary>
            public readonly List<EditText> Text = new List<EditText>();
            public void DropOldest() { Kept -= Text[0].Lines; KeptChars -= Text[0].Chars; Text.RemoveAt(0); Shortened = true; }
        }

        sealed class EditText
        {
            public long Ts;
            public int Lines, Chars;
            /// <summary>Only the first lines of the edit were kept.</summary>
            public bool Cut;
            public List<List<string>> Hunks;
            ShownEdit _shown;
            /// <summary>
            /// The edit for the page. Redacted once, and only when the file is open. The text as it was is not needed after that.
            /// Text that could not be checked is hidden, and the next request tries again.
            /// </summary>
            public ShownEdit Show()
            {
                lock (this)
                {
                    if (_shown != null) return _shown;
                    var e = new ShownEdit { Ts = Ts, Cut = Cut };
                    foreach (var h in Hunks) e.Hunks.AddRange(ShowHunk(h, ref e.NotChecked));
                    if (!e.NotChecked) { _shown = e; Hunks = null; }
                    return e;
                }
            }
        }

        /// <summary>An edit for the page. Cut: only its first lines. NotChecked: a part is hidden, because the check for secrets did not finish.</summary>
        sealed class ShownEdit
        {
            public long Ts;
            public bool Cut, NotChecked;
            public readonly List<List<string>> Hunks = new List<List<string>>();
            public int Lines => Hunks.Sum(h => h.Count);
            public long Chars { get { long n = 0; foreach (var h in Hunks) foreach (var l in h) n += l.Length; return n; } }
        }

        /// <summary>The changed files in the transcripts, latest first. With a set of file keys: only those files, with the high limit per file and none for all.</summary>
        List<ChangedFile> ReadChanges(ChangesTarget t, List<string> transcripts, HashSet<string> only = null)
        {
            System.Threading.Interlocked.Increment(ref _changesReads);
            var files = new Dictionary<string, ChangedFile>();
            var seen = new HashSet<string>();
            int kept = 0, chars = 0;
            foreach (var path in transcripts)
            {
                // Null for the main transcript: its result lines have the change.
                var calls = path == t.File ? null : new EditCalls(true);
                foreach (var line in Store.ReadLinesShared(path))
                {
                    bool call = calls != null && line.Contains("\"tool_use\"") && line.Contains("\"file_path\"");
                    bool plain = calls != null && calls.Count > 0 && line.Contains("\"tool_result\"");
                    if (!call && !plain && !(line.Contains("\"toolUseResult\"") && (line.Contains("\"structuredPatch\"") || line.Contains("\"notebook_path\"") || line.Contains("\"create\"") || line.Contains("\"newString\"")))) continue;
                    FileEdit e;
                    try
                    {
                        using var doc = JsonDocument.Parse(line);
                        var r = doc.RootElement;
                        if (call && J.Str(r, "type") == "assistant" && J.Obj(r, "message", out var am) && J.Arr(am, "content", out var blocks))
                        {
                            foreach (var b in blocks.EnumerateArray()) if (J.Str(b, "type") == "tool_use") calls.Remember(b);
                            continue;
                        }
                        // A fork's transcript starts with lines of the other session. Subagents have ids of their own.
                        if (J.Str(r, "type") != "user" || (path == t.File && J.Str(r, "sessionId") != t.Sid)) continue;
                        var uuid = J.Str(r, "uuid");
                        if (uuid == null || t.Others.Contains(uuid + ":e") || !seen.Add(uuid)) continue;
                        e = FileEdit.Read(r) ?? (calls != null && J.Obj(r, "message", out var um) ? calls.Finish(r, um) : null);
                    }
                    catch (Exception) { continue; } // torn or bad line, also half a surrogate pair: skipped, as the ingest does
                    if (e == null || e.Ts == 0 || e.Ts <= t.ForgottenUntil) continue;
                    var key = Store.ProjectKey(e.File);
                    if (only != null && !only.Contains(key)) continue;
                    if (!files.TryGetValue(key, out var f)) files[key] = f = new ChangedFile { Key = key, Id = FileId(e.File), File = e.File };
                    f.Add += e.Add; f.Del += e.Del; f.Edits++;
                    f.New |= e.Kind == "new"; f.Replaced |= e.Kind == "replaced";
                    f.Last = Math.Max(f.Last, e.Ts);
                    kept -= f.Kept; chars -= f.KeptChars;
                    if (only == null) Keep(f, e, KeepFileLines, KeepFileChars); else Keep(f, e, KeepWholeLines, KeepWholeChars);
                    kept += f.Kept; chars += f.KeptChars;
                    if (only == null && (kept > KeepLines || chars > KeepChars))
                        foreach (var old in files.Values.OrderBy(x => x.Last).ToList())
                        {
                            while (old.Text.Count > 0 && (kept > KeepLines / 2 || chars > KeepChars / 2)) { kept -= old.Text[0].Lines; chars -= old.Text[0].Chars; old.DropOldest(); }
                            if (kept <= KeepLines / 2 && chars <= KeepChars / 2) break;
                        }
                }
            }
            return files.Values.OrderByDescending(f => f.Last).ToList();
        }

        /// <summary>The answer for one set of open files. They share the lines in the order of the list. A folded file, and one shown whole, takes none of them.</summary>
        object ChangesAnswer(ChangesTarget t, ChangesEntry entry, ChangesList read, HashSet<string> open, HashSet<string> all, string version, long tick)
        {
            var files = read.Files;
            var list = files.Take(ChangesMaxFiles).ToList();
            open ??= list.Take(ChangesOpenFiles).Select(f => f.Id).ToHashSet();
            var whole = WholeFiles(t, entry, all == null ? new List<ChangedFile>() : list.Where(f => all.Contains(f.Id)).ToList(), tick);
            int left = ChangesMaxLines, wholeChars = ChangesMaxAllWholeChars;
            bool notChecked = false;
            var rows = new List<object>();
            foreach (var f in list)
            {
                bool isWhole = whole.TryGetValue(f.Id, out var text), isOpen = isWhole || open.Contains(f.Id), noRoom = false;
                if (isOpen && !isWhole)
                {
                    noRoom = left == 0 && f.Text.Count > 0;
                    text = TakeLines(f, Math.Min(ChangesMaxFileLines, left), int.MaxValue);
                    left -= text.Lines;
                }
                else if (isWhole)
                {
                    if (text.Chars > wholeChars) { var full = text; text = TakeLines(full.Edits.Count, i => full.Edits[i], full.Shortened, int.MaxValue, wholeChars); }
                    wholeChars -= text.Chars;
                }
                notChecked |= text != null && text.NotChecked;
                rows.Add(FileRow(f, t.Cwd, text, isOpen, isWhole, noRoom));
            }
            return new
            {
                source = "transcript", repo = false, cwd = t.Cwd, reason = (string)null, files = rows, fileTotal = files.Count,
                add = files.Sum(f => f.Add), del = files.Sum(f => f.Del),
                // With hidden text the next answer can be better, so the page must not keep this one.
                version = notChecked ? null : version
            };
        }

        /// <summary>
        /// All lines of these files, by id. The list keeps only the latest lines of a file, so this reads the transcript again,
        /// but only when one of the files changed since the last time.
        /// </summary>
        Dictionary<string, ShownText> WholeFiles(ChangesTarget t, ChangesEntry entry, List<ChangedFile> files, long tick)
        {
            var result = new Dictionary<string, ShownText>();
            List<ChangedFile> Missing()
            {
                var list = new List<ChangedFile>();
                foreach (var f in files)
                    if (entry.Whole.TryGetValue(f.Id, out var w) && w.Stamp == Stamp(f)) result[f.Id] = w.Text; else list.Add(f);
                return list;
            }
            if (Missing().Count == 0) return result;
            lock (entry.Reading)
            {
                var stale = Missing();
                if (stale.Count == 0) return result;
                var read = ReadChanges(t, TranscriptFiles(t), stale.Select(f => f.Key).ToHashSet()).ToDictionary(f => f.Id);
                foreach (var f in stale)
                {
                    if (!read.TryGetValue(f.Id, out var full)) continue;
                    var text = result[f.Id] = TakeLines(full, ChangesMaxWholeLines, ChangesMaxWholeChars);
                    // Not when a part could not be checked: that can go well the next time.
                    if (text.NotChecked) { entry.Whole.TryRemove(f.Id, out _); continue; }
                    var w = new WholeText { Stamp = Stamp(f), Text = text };
                    lock (_changesCache) Touch(w, tick);
                    entry.Whole[f.Id] = w;
                }
            }
            return result;
        }

        /// <summary>
        /// The start of a line that is too long to keep. The cut can go through a token, and the redaction does not know
        /// half a token, so the last word goes too. Not when that word is very long: such a line has no words.
        /// </summary>
        static string CutLine(string l, int length)
        {
            int word = length;
            while (word > 1 && length - word < KeepCutWord && !char.IsWhiteSpace(l[word - 1])) word--;
            return l.Substring(0, length - word < KeepCutWord ? word : length);
        }
        const int KeepCutWord = 1000;

        static string Stamp(ChangedFile f) => f.Edits + "|" + f.Last + "|" + f.Add + "|" + f.Del;

        /// <summary>
        /// Keeps the text of an edit, within the limits per file. An edit that is too large keeps its first lines, not its last:
        /// without the start of a key block, the redaction would not know the rest of it.
        /// </summary>
        static void Keep(ChangedFile f, FileEdit e, int maxLines, int maxChars)
        {
            var edit = new EditText { Ts = e.Ts, Hunks = new List<List<string>>() };
            foreach (var h in e.Hunks)
            {
                var part = new List<string>();
                foreach (var l in h)
                {
                    int length = Math.Min(l.Length, KeepLineLength);
                    if (edit.Lines == maxLines || edit.Chars + length > maxChars) { edit.Cut = f.Shortened = true; break; }
                    part.Add(length == l.Length ? l : CutLine(l, length));
                    edit.Lines++; edit.Chars += length;
                }
                if (part.Count > 0) edit.Hunks.Add(part);
                if (edit.Cut) break;
            }
            int at = f.Text.Count;
            while (at > 0 && f.Text[at - 1].Ts > e.Ts) at--;
            f.Text.Insert(at, edit);
            f.Kept += edit.Lines; f.KeptChars += edit.Chars;
            while (f.Text.Count > 1 && (f.Kept > maxLines || f.KeptChars > maxChars)) f.DropOldest();
        }

        /// <summary>The lines of a file for the page. Shortened: the file has more. Cut: they are the first lines of its latest edit.</summary>
        sealed class ShownText
        {
            /// <summary>Oldest first.</summary>
            public readonly List<ShownEdit> Edits = new List<ShownEdit>();
            public bool Shortened, Cut, NotChecked;
            public int Lines, Chars;
        }

        static ShownText TakeLines(ChangedFile f, int maxLines, int maxChars) => TakeLines(f.Text.Count, i => f.Text[i].Show(), f.Shortened, maxLines, maxChars);

        /// <summary>
        /// Takes the latest edits, up to the limits. An edit is shown whole or not at all, except the latest one: of that, the
        /// first lines. Changes nothing in the edits: other requests use them too.
        /// </summary>
        static ShownText TakeLines(int count, Func<int, ShownEdit> edit, bool shortened, int maxLines, int maxChars)
        {
            var text = new ShownText { Shortened = shortened };
            for (int i = count - 1; i >= 0; i--)
            {
                if (text.Lines == maxLines) { text.Shortened = true; break; }
                var e = edit(i);
                if (text.Edits.Count > 0 && (e.Cut || e.Lines > maxLines - text.Lines || e.Chars > maxChars - text.Chars)) { text.Shortened = true; break; }
                var part = new ShownEdit { Ts = e.Ts, Cut = e.Cut, NotChecked = e.NotChecked };
                foreach (var h in e.Hunks)
                {
                    int n = 0;
                    while (n < h.Count && text.Lines < maxLines && text.Chars + (long)h[n].Length <= maxChars) { text.Lines++; text.Chars += h[n].Length; n++; }
                    if (n > 0) part.Hunks.Add(n == h.Count ? h : h.GetRange(0, n));
                    if (n < h.Count) { part.Cut = true; break; }
                }
                text.NotChecked |= part.NotChecked;
                text.Shortened |= part.Cut; text.Cut |= part.Cut && part.Hunks.Count > 0;
                if (part.Hunks.Count > 0) text.Edits.Insert(0, part);
                if (part.Cut) break;
            }
            return text;
        }

        /// <summary>One file for the page. A folded file has no text.</summary>
        static object FileRow(ChangedFile f, string cwd, ShownText text, bool open, bool all, bool noRoom) => new
        {
            // A file name can hold a key too, so the page gets an id to tell files apart, not the raw path.
            id = f.Id, file = RedactPath(f.File), path = RedactPath(RelativeTo(f.File, cwd)), folder = FolderKey(f.File, cwd), add = f.Add, del = f.Del, edits = f.Edits, ts = f.Last,
            tag = f.New ? "new file" : f.Replaced ? "replaced" : null, open, all, noRoom,
            hunks = text == null ? new List<object>() : text.Edits.SelectMany(e => e.Hunks.Select(lines => (object)new { ts = e.Ts, lines })).ToList(),
            shortened = text?.Shortened ?? false, cut = text?.Cut ?? false, notChecked = text?.NotChecked ?? false
        };

        /// <summary>
        /// Redacts a hunk, then keeps one line of context at each change. Lines further apart become hunks of their own.
        /// The sign in front of a line would change how the redaction reads it ("-password x" is a command line flag), so
        /// whitespace stands in for it.
        /// </summary>
        static List<List<string>> ShowHunk(List<string> hunk, ref bool notChecked)
        {
            var raw = hunk.Select(l => (l[0] == '-' ? '\v' : l[0] == '+' ? '\f' : l[0] == '\\' ? '\\' : ' ') + l.Substring(1).Replace('\n', ' ')).ToList();
            var list = new List<List<string>>();
            foreach (var (lines, done) in MaskSides(raw)) { AddParts(list, lines, done); notChecked |= !done; }
            // The value took all changed lines of both texts: once is enough.
            if (list.Count == 2 && list[0].Count == 1 && list[1].Count == 1 && list[0][0] == list[1][0]) list.RemoveAt(1);
            return list;
        }

        /// <summary>
        /// Masks the lines of a hunk, with a stand-in for each sign. The old text and the new one are checked apart, each as it is
        /// in its file: mixed, the end of an old value would close a new one, and the rest of the new one would show. One list, or
        /// two when a value over more lines became one line and the two texts no longer pair: the old text, then the new one.
        /// </summary>
        static List<(List<string> lines, bool done)> MaskSides(List<string> hunk)
        {
            // "\ No newline at end of file" is not text of the file. It goes back to its place when no line is gone.
            var raw = hunk.Where(l => l[0] != '\\').ToList();
            var parts = MaskTexts(raw);
            if (raw.Count < hunk.Count && parts.Count == 1 && parts[0].lines.Count == raw.Count)
                for (int i = 0; i < hunk.Count; i++) if (hunk[i][0] == '\\') parts[0].lines.Insert(i, hunk[i]);
            return parts;
        }

        static List<(List<string> lines, bool done)> MaskTexts(List<string> raw)
        {
            if (!raw.Exists(l => l[0] == '\v') || !raw.Exists(l => l[0] == '\f'))
            {
                bool all = Mask(raw, out var one);
                return new List<(List<string>, bool)> { (one, all) };
            }
            var before = raw.Where(l => l[0] != '\f').ToList();
            var after = raw.Where(l => l[0] != '\v').ToList();
            bool beforeDone = Mask(before, out var old), afterDone = Mask(after, out var now);
            if (!beforeDone || !afterDone || old.Count != before.Count || now.Count != after.Count)
            {
                // A line that stays is in both texts. Masked in one of them, it must not show in the other.
                var hidden = new HashSet<string>(raw.Where(l => l[0] != '\v' && l[0] != '\f' && l.Any(char.IsLetterOrDigit)));
                var hiddenOld = new HashSet<string>(hidden.Except(old)); var hiddenNow = new HashSet<string>(hidden.Except(now));
                return new List<(List<string>, bool)>
                {
                    (old.Select(l => hiddenNow.Contains(l) ? " " + Mark : l).ToList(), beforeDone),
                    (now.Select(l => hiddenOld.Contains(l) ? " " + Mark : l).ToList(), afterDone)
                };
            }
            var masked = new List<string>();
            int o = 0, n = 0;
            foreach (var l in raw)
            {
                if (l[0] == '\v') { masked.Add(old[o++]); continue; }
                if (l[0] == '\f') { masked.Add(now[n++]); continue; }
                string x = old[o++], y = now[n++];
                masked.Add(x == y || y == l ? x : x == l ? y : " " + Mark);
            }
            return new List<(List<string>, bool)> { (masked, true) };
        }

        /// <summary>Adds the lines near the changes to the list, as one or more hunks. Not done: a part of the text could not be checked, and is missing.</summary>
        static void AddParts(List<List<string>> all, List<string> masked, bool done)
        {
            var lines = masked.Select(l =>
            {
                var s = l.Length == 0 ? " " : l[0] == '\v' ? "-" + l.Substring(1) : l[0] == '\f' ? "+" + l.Substring(1) : l[0] == ' ' ? l : " " + l;
                return s.Length <= ChangesMaxLineLength ? s : s.Substring(0, ChangesMaxLineLength) + "…";
            }).ToList();
            bool Changed(int i) => i >= 0 && i < lines.Count && lines[i][0] != ' ';
            var list = new List<List<string>>();
            List<string> cur = null;
            for (int i = 0; i < lines.Count; i++)
            {
                if (!Changed(i - 1) && !Changed(i) && !Changed(i + 1)) { cur = null; continue; }
                if (cur == null) list.Add(cur = new List<string>());
                cur.Add(lines[i]);
            }
            if (list.Count == 0 && lines.Count > 0) list.Add(new List<string> { lines.Find(l => l.Contains(Mark)) ?? lines[0] }); // the redaction took all changed lines
            if (!done)
            {
                if (list.Count == 0) list.Add(new List<string>());
                list[list.Count - 1].Add(" " + UncheckedText);
            }
            all.AddRange(list);
        }

        static bool Mask(List<string> lines, out List<string> masked)
        {
            masked = new List<string>();
            try { return MaskLines(lines, masked); }
            catch (RegexMatchTimeoutException) { return false; }
        }

        /// <summary>Checks the text of the changes for secrets. The tests put another one here, to see what a check that fails does.</summary>
        public static Func<string, string> RedactChange = Redact;

        /// <summary>
        /// Lines and characters in one call of the redaction, and by how many lines a part can grow to end at a better place.
        /// So few that a part stays below RedactMaxKeys, and that the time limit is far away.
        /// </summary>
        const int MaskLinesMax = 600, MaskCharsMax = 100_000, MaskLinesMore = 20;
        // Lines that stand for the text after a part. The quotes close a value that is open there: 'x, \"x and "x.
        const string MaskNext = "zqNextLine", MaskAfter = "zqLineAfter", MaskTail = "\n" + MaskNext + "\n" + MaskAfter + "'\\\"\"`\"\"\"'''";
        const string KeyBlockStart = "-----BEGIN " + "PRIVATE KEY-----";
        static readonly Regex KeyBlockEnd = Rx(@"-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----");
        // A line whose secret can be on the next one, and a line that can belong to a name before it.
        static readonly Regex MaskGoesOn = Rx(@"(?i)(?:\s--?[\w\-]+|securestring|-string|bearer|basic|token|key|authorization|cookie|password|secret|passphrase|pwd|[:=\\`^])\\?[""']?\s*\z");
        // A statement that goes on in the next line, and the start of a part with the rest of it.
        static readonly Regex MaskMore = Rx(@"(?:\+|\\|`|\|\||\?\?|&&|\?|:|,|=|\bor|\band)\s*\z");
        const string MaskRest = "password=\"x\"+";
        static readonly Regex MaskBelongs = Rx(@"\A\s*(?:[:=]|\z)");

        /// <summary>
        /// Redacts the lines of a hunk in parts, so a long one is checked too. A value that starts in one part and ends in a
        /// later one (a key block, a quoted text) stays masked: its lines are left out up to the line where it ends, and the
        /// next part begins there, with the start of such a value in front. False: a part could not be checked. That part and
        /// everything after it is missing then, because it is not known whether a value goes on there.
        /// </summary>
        static bool MaskLines(List<string> lines, List<string> masked)
        {
            const string mask = "[redacted]";
            string before = "";
            for (int i = 0; i < lines.Count;)
            {
                int end = i, chars = 0, next;
                while (end < lines.Count && end - i < MaskLinesMax && (end == i || chars + lines[end].Length <= MaskCharsMax)) chars += lines[end++].Length + 1;
                // Indented lines too: they can be the children of a key, or the text of a block.
                for (int more = 0; more < MaskLinesMore && end < lines.Count && (MaskGoesOn.IsMatch(lines[end - 1]) || MaskBelongs.IsMatch(lines[end]) || Indented(lines[end])); more++) end++;
                next = end;
                var text = before + string.Join("\n", lines.GetRange(i, end - i));
                string shown, goesOn = "";
                if (end == lines.Count) shown = RedactChange(text + OpenQuote(text));
                else
                {
                    shown = RedactChange(text + MaskTail);
                    if (shown.EndsWith(MaskTail, StringComparison.Ordinal))
                    {
                        shown = shown.Substring(0, shown.Length - MaskTail.Length);
                        if (MaskMore.IsMatch(lines[end - 1]))
                        {
                            var more = RedactChange(text + "\n\"x\"\n" + MaskAfter);
                            if (more == UncheckedText) return false;
                            if (more.EndsWith("\n" + mask + "\n" + MaskAfter, StringComparison.Ordinal)) goesOn = MaskRest;
                        }
                    }
                    else
                    {
                        if (shown == UncheckedText || !FindOpenValue(text, lines, ref next, out goesOn, out var close)) return false;
                        shown = RedactChange(text + close);
                        if (close.Length > 0 && !shown.EndsWith(mask, StringComparison.Ordinal)) return false;
                    }
                }
                if (shown == UncheckedText) return false;
                if (before == MaskRest)
                {
                    if (!shown.StartsWith("password=" + mask + "+", StringComparison.Ordinal)) return false;
                    shown = shown.Substring("password=".Length + mask.Length + 1);
                }
                else if (before.Length > 0)
                {
                    // Only the rest of the first line is new: the mask for the value is already there.
                    int at = shown.IndexOf(mask, StringComparison.Ordinal);
                    if (at < 0) return false;
                    shown = shown.Substring(at + mask.Length);
                    int stop = shown.IndexOf('\n');
                    var rest = stop < 0 ? shown : shown.Substring(0, stop);
                    if (rest.Trim().Length > 0) masked.Add(lines[i][0] + mask + rest);
                    shown = stop < 0 ? null : shown.Substring(stop + 1);
                }
                if (shown != null) masked.AddRange(shown.Split('\n'));
                before = goesOn; i = next;
            }
            return true;
        }

        /// <summary>
        /// The quote of a value that is still open at the end of a hunk, or nothing. The value goes on below the hunk, so its
        /// lines are masked up to the end. In a whole text, a quote that never closes ends with its line.
        /// </summary>
        static string OpenQuote(string text)
        {
            if (RedactChange(text + MaskTail).EndsWith(MaskTail, StringComparison.Ordinal)) return "";
            foreach (var quote in OpenQuotes)
            {
                var r = RedactChange(text + "\n" + MaskNext + quote);
                if (r == UncheckedText) return "";
                // Not when the value is only the next line: "password =" at the end.
                if (!r.EndsWith(MaskNext + quote, StringComparison.Ordinal) && RedactChange(text + "\n" + MaskNext).EndsWith(MaskNext, StringComparison.Ordinal)) return quote;
            }
            return "";
        }

        static readonly string[] OpenQuotes = { "'", "\"", "\\\"", "`", "\"\"\"", "'''" };

        static bool Indented(string line) => line.Length > 1 && (line[1] == ' ' || line[1] == '\t');

        /// <summary>
        /// The value that is still open at the end of a part. "next" becomes the line where it ends, "before" the start of a value
        /// of that kind, and "close" what ends the value in this part. False: not known, or not checked.
        /// </summary>
        static bool FindOpenValue(string text, List<string> lines, ref int next, out string before, out string close)
        {
            before = close = "";
            var r = RedactChange(text + "\n" + MaskNext + "\n" + MaskAfter);
            if (r == UncheckedText) return false;
            if (!r.EndsWith(MaskAfter, StringComparison.Ordinal))
            {
                next = lines.FindIndex(next, l => KeyBlockEnd.IsMatch(l));
                if (next < 0) next = lines.Count; // no end: the key takes the rest
                before = KeyBlockStart;
                return true;
            }
            if (!r.EndsWith(MaskNext + "\n" + MaskAfter, StringComparison.Ordinal)) { before = "passphrase="; return true; } // the value is on the next line
            // Inside the brackets of a value (a list, an object) only the quoted texts are masked. The next part starts in them too.
            r = RedactChange(text + "\n" + MaskNext + " \"x\"\n" + MaskAfter);
            if (r == UncheckedText) return false;
            if (r.EndsWith(MaskNext + " " + Mark + "\n" + MaskAfter, StringComparison.Ordinal)) 
            {
                // As many brackets as are open.
                for (int depth = 1; depth <= 12; depth++)
                {
                    before = "password=" + new string('[', depth) + "\"x\"\n";
                    r = RedactChange(text + "\n" + new string(']', depth) + "\n" + MaskNext + " \"x\"\n" + MaskAfter);
                    if (r == UncheckedText) return false;
                    if (r.EndsWith(MaskNext + " \"x\"\n" + MaskAfter, StringComparison.Ordinal)) break;
                }
                return true;
            }
            foreach (var quote in OpenQuotes)
            {
                r = RedactChange(text + "\n" + MaskNext + quote);
                if (r == UncheckedText) return false;
                if (r.EndsWith(MaskNext + quote, StringComparison.Ordinal)) continue;
                int at = ClosingLine(lines, next, quote);
                // A quote that never closes ends with its line, as for the redaction of the whole text.
                if (at >= 0) { next = at; before = "password=" + quote + "\n"; close = quote; }
                return true;
            }
            return false;
        }

        /// <summary>The first line, from the given one, with the quote that closes a value, or -1.</summary>
        static int ClosingLine(List<string> lines, int from, string quote)
        {
            if (quote == "'") return lines.FindIndex(from, l => l.Contains('\''));
            if (quote.Length == 3 || quote == "`") return lines.FindIndex(from, l => l.Contains(quote));
            if (quote.Length == 2)
            {
                // Such a value has no other quote in it.
                int first = lines.FindIndex(from, l => l.Contains('"'));
                return first >= 0 && lines[first].IndexOf('"') is var q && q > 0 && lines[first][q - 1] == '\\' ? first : -1;
            }
            int at = lines.FindIndex(from, l =>
            {
                for (int i = 0; i < l.Length; i++) if (l[i] == '\\') i++; else if (l[i] == '"') return true;
                return false;
            });
            return at >= 0 ? at : lines.FindIndex(from, l => l.Contains('"')); // a flag takes any quote
        }

        /// <summary>Redacts a path with backslashes: they end a value, and a slash does not ("password=y/a.txt" would lose the file name).</summary>
        static string RedactPath(string path) => Redact(path?.Replace('/', '\\'), true);

        static string FileId(string file) =>
            Convert.ToHexString(System.Security.Cryptography.SHA256.HashData(Encoding.UTF8.GetBytes(Store.ProjectKey(file)))).Substring(0, FileIdLength);

        /// <summary>
        /// The folder of an edited file, spelled as a project key, so the page can tell whether the file is in a hidden project.
        /// Null when the folder is not known, or when its name looks like a secret: the page then leaves the file out while a
        /// project is hidden. Works on the text only (no Path.GetFullPath, which can ask the disk): the path comes from a transcript.
        /// </summary>
        static string FolderKey(string file, string cwd) => FolderKey(file, cwd, out _);

        /// <summary>notChecked: null only because the name could not be checked for secrets, so another try can give the folder.</summary>
        static string FolderKey(string file, string cwd, out bool notChecked)
        {
            notChecked = false;
            if (string.IsNullOrEmpty(file)) return null;
            const char sep = '\\';
            var p = file.Replace('/', sep);
            bool drive = p.Length > 2 && p[1] == ':' && p[2] == sep;
            if (!drive && !p.StartsWith(@"\\"))
            {
                if (string.IsNullOrEmpty(cwd) || p[0] == sep || (p.Length > 1 && p[1] == ':')) return null;
                p = cwd.Replace('/', sep).TrimEnd(sep) + sep + p;
            }
            // The device form of a drive path (\\?\C:\x) names the same file. A device form of anything else is not known.
            if (p.StartsWith(@"\\?\") || p.StartsWith(@"\\.\"))
            {
                p = p.Substring(4);
                if (p.Length < 3 || p[1] != ':' || p[2] != sep) return null;
            }
            // What ".." cannot remove: the drive, or \\server\share.
            int fix = p.StartsWith(@"\\") ? 4 : 1;
            var parts = new List<string>();
            foreach (var part in p.Split(sep))
            {
                if (parts.Count >= fix && (part.Length == 0 || part == ".")) continue;
                if (parts.Count >= fix && part == "..") { if (parts.Count > fix) parts.RemoveAt(parts.Count - 1); }
                else parts.Add(part);
            }
            if (parts.Count <= fix) return null;
            var key = Store.ProjectKey(string.Join(sep, parts.Take(parts.Count - 1)));
            var shown = Redact(key);
            notChecked = shown == UncheckedText;
            return shown == key ? key : null;
        }

        /// <summary>The path below the session's folder, or the full path. Compares text only: the paths come from a transcript.</summary>
        static string RelativeTo(string file, string cwd)
        {
            if (string.IsNullOrEmpty(cwd)) return file;
            var f = file.Replace('/', '\\'); var root = cwd.Replace('/', '\\').TrimEnd('\\') + "\\";
            return f.Length > root.Length && f.StartsWith(root, StringComparison.OrdinalIgnoreCase) && !f.Contains("\\..") ? f.Substring(root.Length) : file;
        }

        // ---------- Git diff, only in gitDiffFolders ----------

        /// <summary>Working directory for a session id (live session file first, then the store). Call under the store lock.</summary>
        public string SessionCwd(string sid)
        {
            if (string.IsNullOrEmpty(sid)) return null;
            var live = ReadLiveSessions().FirstOrDefault(l => l.Sid == sid);
            if (live != null && !string.IsNullOrEmpty(live.Cwd)) return live.Cwd;
            return S.Sessions.TryGetValue(sid, out var m) ? m.Cwd : null;
        }

        readonly System.Collections.Concurrent.ConcurrentDictionary<string, (long at, object result)> _diffCache =
            new System.Collections.Concurrent.ConcurrentDictionary<string, (long, object)>(StringComparer.OrdinalIgnoreCase);

        static object NoGitDiff(string cwd, string reason) => new { source = "git", repo = false, cwd, reason };

        /// <summary>git diff for a working directory in gitDiffFolders. Safe to call outside the store lock; cached for 4 s per directory.</summary>
        public object DiffForCwd(string cwd)
        {
            if (!C.DiffEnabled) return new { source = (string)null, repo = false, cwd, reason = "This panel is turned off (diffEnabled: false)" };
            if (string.IsNullOrEmpty(cwd)) return NoGitDiff(cwd, "No working directory");
            // No git on network paths: slow, and the repo config there is not ours.
            if (IsNetworkPath(cwd)) return NoGitDiff(cwd, "Network path: diff skipped");
            // Checked here too, not only by the caller: everything below can start git, also GitRefusal.
            if (!C.GitDiffAllowed(cwd)) return NoGitDiff(cwd, "Git is not used in this folder (gitDiffFolders)");
            if (!Directory.Exists(cwd)) return NoGitDiff(cwd, "No working directory");
            var refusal = GitRefusal(cwd);
            if (refusal != null) return NoGitDiff(cwd, refusal);
            long now = Environment.TickCount64;
            if (_diffCache.TryGetValue(cwd, out var c) && now - c.at < 4000) return c.result;
            var r = DiffUncached(cwd);
            _diffCache[cwd] = (now, r);
            return r;
        }

        /// <summary>Drops the Git diffs that no page asked for in ChangesIdleMs. tick: Environment.TickCount64. Returns how many are left.</summary>
        public int TrimDiffs(long tick)
        {
            foreach (var x in _diffCache) if (tick - x.Value.at >= ChangesIdleMs) _diffCache.TryRemove(x);
            return _diffCache.Count;
        }

        /// <summary>
        /// The top folder of the repository as a project key: the session's folder without its path inside the repository, so it is
        /// spelled like the other keys. Null when the two do not match (for example a junction): the page then hides the diff while a project is hidden.
        /// </summary>
        static string RepoFolderKey(string cwd, string folder)
        {
            var r = Git(cwd, "rev-parse", "--show-prefix");
            if (r.code != 0) return null;
            var inside = Store.ProjectKey(r.output.TrimEnd('\r', '\n'));
            if (inside.Length == 0) return folder;
            var tail = Path.DirectorySeparatorChar + inside;
            return folder.EndsWith(tail, StringComparison.Ordinal) ? Store.ProjectKey(folder.Substring(0, folder.Length - tail.Length)) : null;
        }

        object DiffUncached(string cwd)
        {
            var inside = Git(cwd, "rev-parse", "--is-inside-work-tree");
            if (inside.code == -2) return NoGitDiff(cwd, "git timed out");
            if (inside.code != 0 || inside.output.Trim() != "true") return NoGitDiff(cwd, "Not a git repository");
            var branch = Git(cwd, "rev-parse", "--abbrev-ref", "HEAD").output.Trim();
            bool hasHead = Git(cwd, "rev-parse", "--verify", "--quiet", "HEAD").code == 0;
            // A diff covers the whole repository, so the page must know which folders are in it.
            var folder = Store.ProjectKey(Path.GetFullPath(cwd));
            var repoFolder = RepoFolderKey(cwd, folder);
            var baseArgs = FilterOverrides(cwd);
            if (baseArgs == null) return new { source = "git", repo = true, cwd, folder, repoFolder, branch, reason = "Diff skipped: the filters in this repository's Git config cannot be turned off safely", stat = "", lines = new List<string>(), truncated = false, totalLines = 0, untracked = new List<string>(), untrackedTotal = 0 };
            // A submodule has a config of its own, with filters that are not in the list: never look at its files.
            baseArgs.AddRange(new[] { "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty", "--submodule=short" });
            var stat = Git(cwd, baseArgs.Concat(new[] { "--stat" }).Concat(hasHead ? new[] { "HEAD" } : new string[0]).ToArray());
            var diff = Git(cwd, baseArgs.Concat(new[] { "-U1" }).Concat(hasHead ? new[] { "HEAD" } : new string[0]).ToArray());
            if (diff.code > 0) return new { source = "git", repo = true, cwd, folder, repoFolder, branch, reason = "git diff failed (exit " + diff.code + ")", stat = "", lines = new List<string>(), truncated = false, totalLines = 0, untracked = new List<string>(), untrackedTotal = 0 };
            if (stat.code == -2 || diff.code == -2) return new { source = "git", repo = true, cwd, folder, repoFolder, branch, reason = "git diff timed out (large repository?)", stat = "", lines = new List<string>(), truncated = false, totalLines = 0, untracked = new List<string>(), untrackedTotal = 0 };
            var untrackedAll = Git(cwd, "ls-files", "--others", "--exclude-standard").output.Split('\n', StringSplitOptions.RemoveEmptyEntries);
            bool cut = diff.code == GitTruncated;
            // The last line of a diff that was cut can be half a line, and the redaction does not know half a token.
            var text = cut ? diff.output.Substring(0, diff.output.LastIndexOf('\n') + 1) : diff.output;
            // Each hunk first, with its old and its new text apart. Then the whole text, so a value is also masked as a block here.
            var redacted = Redact(MaskHunks(HideSigns(text)));
            var lines = redacted.Length == 0 ? new string[0] : redacted.TrimEnd('\n').Split('\n').Select(ShowSign).ToArray();
            int total = lines.Length;
            return new
            {
                source = "git", repo = true, cwd, folder, repoFolder, branch,
                reason = cut ? "The diff is larger than 2 MB: only the start is shown" : hasHead ? null : "No commits yet: showing changes against the index",
                stat = Redact(stat.output),
                lines = lines.Take(400).ToList(),
                truncated = total > 400 || cut, totalLines = total,
                untracked = untrackedAll.Take(50).Select(Redact).ToList(), untrackedTotal = untrackedAll.Length
            };
        }

        /// <summary>
        /// The text of a Git diff with a stand-in for the sign of each changed line, as in ShowHunk: with the sign, the
        /// redaction reads "+NAME =" and the value in the next line as two lines that do not belong together.
        /// </summary>
        static string HideSigns(string diff)
        {
            var sb = new StringBuilder(diff.Length);
            bool hunk = false;
            for (int i = 0; i < diff.Length;)
            {
                int e = diff.IndexOf('\n', i);
                if (e < 0) e = diff.Length - 1;
                char c = diff[i];
                if (c == '@') hunk = true;
                else if (c != '+' && c != '-' && c != ' ' && c != '\\' && c != '\n' && c != '\r') hunk = false;   // an empty line can be context
                if (hunk && (c == '+' || c == '-')) sb.Append(c == '-' ? '\v' : '\f').Append(diff, i + 1, e - i);
                else sb.Append(diff, i, e - i + 1);
                i = e + 1;
            }
            return sb.ToString();
        }

        /// <summary>Masks each hunk of a Git diff on its own. The signs are hidden already.</summary>
        static string MaskHunks(string diff)
        {
            var sb = new StringBuilder(diff.Length);
            var hunk = new List<string>();
            bool inHunk = false;
            void Flush()
            {
                foreach (var (lines, done) in MaskSides(hunk))
                {
                    foreach (var l in lines) sb.Append(l).Append('\n');
                    if (!done) sb.Append(' ').Append(UncheckedText).Append('\n');
                }
                hunk.Clear();
            }
            bool end = diff.EndsWith('\n');
            foreach (var l in (end ? diff.Substring(0, diff.Length - 1) : diff).Split('\n'))
            {
                // The same test as in HideSigns. An empty line can be context.
                bool part = inHunk && (l.Length == 0 || l[0] == '\v' || l[0] == '\f' || l[0] == ' ' || l[0] == '\\' || l[0] == '\r');
                if (part) { hunk.Add(l.Length == 0 ? " " : l); continue; }
                Flush();
                inHunk = l.Length > 0 && l[0] == '@';
                sb.Append(l).Append('\n');
            }
            Flush();
            if (!end && sb.Length > 0) sb.Length--;
            return sb.ToString();
        }

        static string ShowSign(string line) => line.Length > 0 && (line[0] == '\v' || line[0] == '\f') ? (line[0] == '\v' ? "-" : "+") + line.Substring(1) : line;

        /// <summary>
        /// git diff against the worktree runs clean/process filters from repo config and .gitattributes, and the
        /// other hardening flags do not stop that. Reading the config runs nothing, so list every filter driver
        /// and blank its commands for this call (an empty command makes git skip the filter). Null when that is not
        /// possible: git splits "-c name=value" at the first "=", so a name with "=" would keep its command. The same goes for a name that is not UTF-8.
        /// </summary>
        static List<string> FilterOverrides(string cwd)
        {
            var list = new List<string>();
            var names = new HashSet<string>(StringComparer.Ordinal);
            // -z: each entry is "key\nvalue\0", so spaces in a name and line breaks in a value cannot hide a driver.
            var cfg = Git(cwd, "config", "-z", "--get-regexp", @"^filter\..*\.(clean|smudge|process|required)$");
            if (cfg.code != 0 && cfg.code != 1) return null; // 1 = no filters; anything else = the list is not complete
            foreach (var item in cfg.output.Split('\0', StringSplitOptions.RemoveEmptyEntries))
            {
                var key = item.Split('\n', 2)[0];
                int last = key.LastIndexOf('.');
                if (!key.StartsWith("filter.") || last < 7) continue; // last == 7: a driver with an empty name
                // U+FFFD: the name has bytes that are not UTF-8, so it cannot be passed on as it is.
                if (key.Contains('=') || key.Contains('\uFFFD')) return null;
                names.Add(key.Substring(7, last - 7));
            }
            foreach (var n in names)
                foreach (var kv in new[] { "clean=", "smudge=", "process=", "required=false" })
                { list.Add("-c"); list.Add("filter." + n + "." + kv); }
            return list;
        }

        static string _gitPath;

        /// <summary>Full path of git.exe from PATH only (never the current directory).</summary>
        static string GitPath()
        {
            if (!string.IsNullOrEmpty(_gitPath)) return _gitPath;
            foreach (var raw in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    var dir = raw.Trim().Trim('"');
                    if (!Path.IsPathFullyQualified(dir) || dir.StartsWith(@"\\")) continue;
                    var cand = Path.Combine(dir, OperatingSystem.IsWindows() ? "git.exe" : "git");
                    if (File.Exists(cand)) return _gitPath = cand;
                }
                catch (Exception) { }
            }
            return ""; // not cached: git may be installed later
        }

        const int GitTimeoutMs = 4000;
        const int GitMaxOutput = 2 * 1024 * 1024;

        const int GitTruncated = -3;

        static int _gitRuns;
        /// <summary>Git processes started so far. Git() is the only place in the server that starts a process; the tests check that.</summary>
        public static int GitRuns => _gitRuns;

        /// <summary>Runs a read-only git command. code -2 = timeout, -1 = could not run, -3 = output cut at the cap.</summary>
        static (int code, string output) Git(string cwd, params string[] args)
        {
            var git = GitPath();
            if (git.Length == 0) return (-1, "");
            try
            {
                var psi = new ProcessStartInfo(git)
                {
                    RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true,
                    StandardOutputEncoding = Encoding.UTF8, WorkingDirectory = cwd
                };
                // Repo-local config must not be able to run programs: no fsmonitor, no external diff, no textconv.
                // No hooks, no remote transports (no lazy fetch in partial clones).
                foreach (var a in new[] { "-C", cwd, "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false",
                                          "-c", "core.hooksPath=" + (OperatingSystem.IsWindows() ? "NUL" : "/dev/null"),
                                          "-c", "protocol.allow=never", "-c", "safe.bareRepository=explicit", "--no-pager" }) psi.ArgumentList.Add(a);
                foreach (var a in args) psi.ArgumentList.Add(a);
                psi.Environment["GIT_TERMINAL_PROMPT"] = "0";
                psi.Environment["GIT_OPTIONAL_LOCKS"] = "0";
                psi.Environment["GIT_NO_LAZY_FETCH"] = "1";
                // Wins over protocol.<name>.allow in the repo config, which "-c protocol.allow=never" does not.
                psi.Environment["GIT_ALLOW_PROTOCOL"] = "none";
                psi.Environment["GIT_ASKPASS"] = "";
                psi.Environment["SSH_ASKPASS"] = "";
                System.Threading.Interlocked.Increment(ref _gitRuns);
                using var p = Process.Start(psi);
                // Drain stderr without keeping it (unbounded otherwise; the pipe must not fill up and block git).
                var errTask = Task.Run(() => { var eb = new char[4096]; try { while (p.StandardError.Read(eb, 0, eb.Length) > 0) { } } catch { } });
                // Stream stdout with a cap: a huge diff must not fill memory.
                var sb = new StringBuilder();
                bool overflow = false;
                var outTask = Task.Run(() =>
                {
                    var buf = new char[16384];
                    int n;
                    while ((n = p.StandardOutput.Read(buf, 0, buf.Length)) > 0)
                    {
                        int take = Math.Min(n, GitMaxOutput - sb.Length);
                        if (take > 0) sb.Append(buf, 0, take);
                        if (sb.Length >= GitMaxOutput) { overflow = true; try { p.Kill(true); } catch { } break; }
                    }
                });
                var sw = Stopwatch.StartNew();
                if (!p.WaitForExit(GitTimeoutMs)) { try { p.Kill(true); } catch { } return (-2, ""); }
                int left = Math.Max(100, GitTimeoutMs - (int)sw.ElapsedMilliseconds);
                if (!outTask.Wait(left)) return (-2, ""); // a grandchild kept stdout open
                return (overflow ? GitTruncated : p.ExitCode, sb.ToString());
            }
            catch (Exception) { return (-1, ""); }
        }

        // ---------- /api/projects and /api/report ----------

        public object Projects(long from, long to)
        {
            var roots = S.RootMap();
            var rows = S.StepList.Where(s => s.Ts >= from && s.Ts < to)
                .GroupBy(s => Store.ProjectKey(S.ProjCwd(s.Sid, s.Cwd)))
                .Select(g => new { project = S.ProjectLabel(S.ProjCwd(g.First().Sid, g.First().Cwd)), projectKey = g.Key, steps = g.Count(), raw = g.Sum(x => x.Raw), valueUsd = Math.Round(g.Sum(x => S.Value(x)), 4), sessions = g.Select(x => roots.TryGetValue(x.Sid, out var r) ? r : x.Sid).Distinct().Count(), last = g.Max(x => x.Ts) })
                .OrderByDescending(x => x.valueUsd).ToList();
            return new { from, to, projects = rows };
        }

        /// <summary>A rough mean for English text and code.</summary>
        const double CharsPerToken = 4;

        sealed class Period
        {
            public string Label;
            public long From, To;
            public long Raw, Cr, Cw, In, Out, Steps, AgentSteps, ActiveMs, Compactions, Prompts, TypedChars, NotMeasured, ToolCalls, LinesAdd, LinesDel, ColdStarts;
            public double Recache;
            public double Weighted, WCr, WCw, WIn, WOut, Value, VCr, VCw, VIn, VOut, AgentValue;
            public HashSet<string> Sids = new HashSet<string>();
            public Dictionary<string, (long steps, long raw, double value, double[] mix)> Models = new Dictionary<string, (long, long, double, double[])>();
            public Dictionary<string, (long steps, long raw, double value, HashSet<string> sids)> Projects = new Dictionary<string, (long, long, double, HashSet<string>)>();
            public SortedDictionary<string, double[]> Daily = new SortedDictionary<string, double[]>(StringComparer.Ordinal);
            public Dictionary<string, int> Tools = new Dictionary<string, int>();
        }

        /// <summary>Adds the value parts of a step (Store.ValueParts) to a sum. A null sum starts a new one.</summary>
        static double[] AddParts(double[] sum, double[] parts)
        {
            sum ??= new double[4];
            for (int i = 0; i < 4; i++) sum[i] += parts[i];
            return sum;
        }

        static object MixOut(double[] mix) => new { cacheRead = Math.Round(mix[0], 6), cacheWrite = Math.Round(mix[1], 6), input = Math.Round(mix[2], 6), output = Math.Round(mix[3], 6) };

        public object Report(long from, long to, long split, HashSet<string> projects, string scope)
        {
            long now = Now();
            if (to <= 0 || to > now) to = now;
            if (from <= 0 || from >= to) from = to - 7 * 24 * 3600_000L;
            var periods = new List<Period>();
            if (split > from && split < to)
            {
                periods.Add(new Period { Label = "Before", From = from, To = split });
                periods.Add(new Period { Label = "After", From = split, To = to });
            }
            else periods.Add(new Period { Label = "Period", From = from, To = to });

            // The filter accepts project keys (full path) or labels.
            var projSet = projects == null ? null : new HashSet<string>(projects, StringComparer.OrdinalIgnoreCase);
            bool ProjOk(string cwd) => projSet == null || projSet.Count == 0 || projSet.Contains(Store.ProjectKey(cwd)) || projSet.Contains(S.ProjectLabel(cwd));
            var allProjects = new Dictionary<string, (string label, long steps, long raw, double value, double[] mix, HashSet<string> sids)>();
            var allTools = new Dictionary<string, int[]>();
            bool ScopeOk(bool agent) => scope == "main" ? !agent : scope == "sub" ? agent : true;
            Period Find(long ts) => periods.FirstOrDefault(p => ts >= p.From && ts < p.To);

            long gapMs = Math.Max(1, C.ActiveGapMinutes) * 60_000L;
            var lastTsBySidPeriod = new Dictionary<(string, int), long>();
            var sidsAny = new HashSet<string>();
            var unknownModels = new HashSet<string>();
            // Forks and continued chats count as one session with their main session.
            var roots = S.RootMap();

            foreach (var s in S.StepList)
            {
                if (s.Ts < from || s.Ts >= to || !ProjOk(S.ProjCwd(s.Sid, s.Cwd)) || !ScopeOk(s.Agent)) continue;
                var p = Find(s.Ts);
                if (p == null) continue;
                int pi = periods.IndexOf(p);
                var vp = S.ValueParts(s);
                double v = vp.Sum();
                S.Pricing.Get(s.Model, out var known);
                if (!known) unknownModels.Add(s.Model);

                p.Raw += s.Raw; p.Cr += s.Cr; p.Cw += s.Cw; p.In += s.In; p.Out += s.Out; p.Steps++;
                p.WCr += s.Cr * 0.1; p.WCw += s.Cw5 * 1.25 + s.Cw1h * 2.0; p.WIn += s.In; p.WOut += s.Out * 5.0;
                p.Weighted += Store.Weighted(s);
                p.VCr += vp[0]; p.VCw += vp[1]; p.VIn += vp[2]; p.VOut += vp[3]; p.Value += v;
                if (s.Agent) { p.AgentSteps++; p.AgentValue += v; }
                var root = roots.TryGetValue(s.Sid, out var rr) ? rr : s.Sid;
                p.Sids.Add(root); sidsAny.Add(root);

                var mk = string.IsNullOrEmpty(s.Model) ? "(unknown)" : s.Model;
                p.Models.TryGetValue(mk, out var mv); p.Models[mk] = (mv.steps + 1, mv.raw + s.Raw, mv.value + v, AddParts(mv.mix, vp));

                var pcwd = S.ProjCwd(s.Sid, s.Cwd);
                var pk = Store.ProjectKey(pcwd);
                if (!p.Projects.TryGetValue(pk, out var pv)) pv = (0, 0, 0, new HashSet<string>());
                pv.sids.Add(root);
                p.Projects[pk] = (pv.steps + 1, pv.raw + s.Raw, pv.value + v, pv.sids);
                if (!allProjects.TryGetValue(pk, out var ap)) ap = (S.ProjectLabel(pcwd), 0, 0, 0, null, new HashSet<string>());
                ap.sids.Add(root);
                allProjects[pk] = (ap.label, ap.steps + 1, ap.raw + s.Raw, ap.value + v, AddParts(ap.mix, vp), ap.sids);

                var day = DateTimeOffset.FromUnixTimeMilliseconds(s.Ts).ToLocalTime().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                if (!p.Daily.TryGetValue(day, out var d)) { d = new double[9]; p.Daily[day] = d; }
                d[0] += vp[0]; d[1] += vp[1]; d[2] += vp[2]; d[3] += vp[3]; d[4] += s.Raw;
                d[5] += s.Cr; d[6] += s.Cw; d[7] += s.In; d[8] += s.Out;

                var key = (s.Sid, pi);
                if (lastTsBySidPeriod.TryGetValue(key, out var last) && s.Ts - last <= gapMs) p.ActiveMs += s.Ts - last;
                lastTsBySidPeriod[key] = s.Ts;
            }

            // Cold starts: a main-thread step after the cache TTL ran out that wrote cache again (see CacheState).
            foreach (var kv in MainStepsBySid(s => s.Ts >= from && s.Ts < to && ProjOk(S.ProjCwd(s.Sid, s.Cwd))))
            {
                if (scope == "sub") break;
                long ttl = Ttl5m; Step prev = null;
                foreach (var s in kv.Value)
                {
                    if (prev != null && s.Ts - prev.Ts > ttl && s.Cw > 0) { var cp = Find(s.Ts); if (cp != null) { cp.ColdStarts++; cp.Recache += S.ValueParts(s)[1]; } }
                    if (s.Cw1h > 0) ttl = Ttl1h; else if (s.Cw5 > 0) ttl = Ttl5m;
                    prev = s;
                }
            }

            var promptsByRoot = new Dictionary<string, int>();   // for the session rows, with the filters of the totals
            foreach (var e in S.EventList)
            {
                if (e.Ts < from || e.Ts >= to || !ScopeOk(e.Agent)) continue;
                S.Sessions.TryGetValue(e.Sid, out var m);
                if (!ProjOk(S.ProjCwd(e.Sid, m?.Cwd))) continue;
                var p = Find(e.Ts);
                if (p == null) continue;
                switch (e.K)
                {
                    case 'p':
                        p.Prompts++;
                        p.TypedChars += e.Add; if (e.Del == 0 && !Store.IsScript(m?.Entry)) p.NotMeasured++;
                        var pr = roots.TryGetValue(e.Sid, out var per) ? per : e.Sid;
                        promptsByRoot.TryGetValue(pr, out var pn); promptsByRoot[pr] = pn + 1;
                        break;
                    case 't':
                        p.ToolCalls++;
                        var tn = e.File ?? "tool";
                        p.Tools.TryGetValue(tn, out var tc); p.Tools[tn] = tc + 1;
                        if (!allTools.TryGetValue(tn, out var at)) { at = new int[periods.Count]; allTools[tn] = at; }
                        at[periods.IndexOf(p)]++;
                        break;
                    case 'c': p.Compactions++; break;
                    case 'e': p.LinesAdd += e.Add; p.LinesDel += e.Del; break;
                }
            }

            object Out(Period p)
            {
                double calH = Math.Max(1e-9, (p.To - p.From) / 3600_000.0);
                double actH = p.ActiveMs / 3600_000.0;
                return new
                {
                    label = p.Label, from = p.From, to = p.To, calendarHours = Math.Round(calH, 2), activeHours = Math.Round(actH, 2),
                    raw = p.Raw, inputTotal = p.Cr + p.Cw + p.In, cacheRead = p.Cr, cacheWrite = p.Cw, uncachedInput = p.In, output = p.Out,
                    weighted = Math.Round(p.Weighted), wCacheRead = Math.Round(p.WCr), wCacheWrite = Math.Round(p.WCw), wUncachedInput = Math.Round(p.WIn), wOutput = Math.Round(p.WOut),
                    valueUsd = Math.Round(p.Value, 4), vCacheRead = Math.Round(p.VCr, 4), vCacheWrite = Math.Round(p.VCw, 4), vUncachedInput = Math.Round(p.VIn, 4), vOutput = Math.Round(p.VOut, 4),
                    sessions = p.Sids.Count, steps = p.Steps, agentSteps = p.AgentSteps, agentValueUsd = Math.Round(p.AgentValue, 4),
                    compactions = p.Compactions, prompts = p.Prompts, toolCalls = p.ToolCalls, linesAdded = p.LinesAdd, linesRemoved = p.LinesDel,
                    // An estimate: Claude Code records no tokens for a message. Null when no prompt of the period has a length.
                    typedTokens = p.Prompts > 0 && p.NotMeasured == p.Prompts ? (long?)null : (long)Math.Round(p.TypedChars / CharsPerToken),
                    typedMissing = p.NotMeasured,
                    // Rates are null (not 0) when their denominator is 0.
                    rawPerStep = p.Steps > 0 ? Math.Round((double)p.Raw / p.Steps) : (double?)null,
                    rawPerActiveHour = actH > 0 ? Math.Round(p.Raw / actH) : (double?)null,
                    weightedPerActiveHour = actH > 0 ? Math.Round(p.Weighted / actH) : (double?)null,
                    weightedPerCalendarHour = Math.Round(p.Weighted / calH),
                    valuePerActiveHour = actH > 0 ? Math.Round(p.Value / actH, 4) : (double?)null,
                    valuePerCalendarHour = Math.Round(p.Value / calH, 4),
                    valuePerPrompt = p.Prompts > 0 ? Math.Round(p.Value / p.Prompts, 4) : (double?)null,
                    cacheHitRate = p.Cr + p.Cw + p.In > 0 ? Math.Round((double)p.Cr / (p.Cr + p.Cw + p.In), 4) : (double?)null,
                    coldStarts = p.ColdStarts, recacheUsd = Math.Round(p.Recache, 4),
                    models = p.Models.OrderByDescending(x => x.Value.value).Select(x => new { model = x.Key, steps = x.Value.steps, raw = x.Value.raw, valueUsd = Math.Round(x.Value.value, 4), valueMix = MixOut(x.Value.mix) }).ToList(),
                    projects = p.Projects.OrderByDescending(x => x.Value.value).Select(x => new { project = allProjects.TryGetValue(x.Key, out var ap2) ? ap2.label : x.Key, projectKey = x.Key, steps = x.Value.steps, raw = x.Value.raw, valueUsd = Math.Round(x.Value.value, 4), sessions = x.Value.sids.Count }).ToList(),
                    daily = p.Daily.Select(x => new { day = x.Key, vCacheRead = Math.Round(x.Value[0], 4), vCacheWrite = Math.Round(x.Value[1], 4), vUncachedInput = Math.Round(x.Value[2], 4), vOutput = Math.Round(x.Value[3], 4), raw = (long)x.Value[4], cacheRead = (long)x.Value[5], cacheWrite = (long)x.Value[6], uncachedInput = (long)x.Value[7], output = (long)x.Value[8] }).ToList(),
                    tools = p.Tools.OrderByDescending(x => x.Value).Take(15).Select(x => new { tool = x.Key, calls = x.Value }).ToList()
                };
            }

            return new
            {
                generatedAt = now, from, to, split = periods.Count > 1 ? split : 0, scope = scope ?? "all",
                projectsFilter = projects?.ToList() ?? new List<string>(),
                sessionsTotal = sidsAny.Count,
                // Whole-range rollups, so the UI does not have to merge per-period top lists.
                projectsAll = allProjects.OrderByDescending(x => x.Value.value).Select(x => new { project = x.Value.label, projectKey = x.Key, steps = x.Value.steps, raw = x.Value.raw, valueUsd = Math.Round(x.Value.value, 4), valueMix = MixOut(x.Value.mix), sessions = x.Value.sids.Count }).ToList(),
                toolsAll = allTools.OrderByDescending(x => x.Value.Sum()).Take(40).Select(x => new { tool = x.Key, calls = x.Value.Sum(), perPeriod = x.Value }).ToList(),
                unknownModels = unknownModels.ToList(),
                pricingNote = "Value is an estimate at API list prices from pricing.json, not what a subscription costs.",
                weightNote = "Weighted units use fixed weights, close to the list-price ratios: uncached input 1, cache write 1.25 (5 min) or 2 (1 h), cache read 0.1, output 5.",
                periods = periods.Select(Out).ToList(),
                sessionsAll = SessionRollup(from, to, periods.Select(p => (p.From, p.To)).ToList(), s => ProjOk(S.ProjCwd(s.Sid, s.Cwd)) && ScopeOk(s.Agent), promptsByRoot)
            };
        }

        // ---------- prompt cache ----------

        public const long Ttl5m = 5 * 60_000L, Ttl1h = 3600_000L;

        /// <summary>Estimated prompt-cache state of one session from its main-thread steps (ordered by time).</summary>
        public sealed class CacheInfo
        {
            public string State = "none";         // hot | cooling | cold | none
            public long TtlMs, LastRequestTs, ExpiresAt, RemainingMs, Context;
            public string Model;
            public double WarmNextUsd, ColdNextUsd, RecacheUsd;
            public int ColdStarts;
            public object ToJson() => new
            {
                state = State, ttlMs = TtlMs, lastRequestTs = LastRequestTs, expiresAt = ExpiresAt, remainingMs = Math.Max(0, RemainingMs),
                context = Context, model = Model, warmNextUsd = Math.Round(WarmNextUsd, 4), coldNextUsd = Math.Round(ColdNextUsd, 4),
                coldStarts = ColdStarts, recacheUsd = Math.Round(RecacheUsd, 4)
            };
        }

        /// <summary>
        /// The cache lives TTL after the last request, and every request resets it. TTL is 1 h after a step that wrote
        /// 1-hour entries, 5 min after one that wrote 5-minute entries, otherwise unchanged. A cold start is a step that
        /// came after the TTL ran out and wrote cache again; its cache-write value is the re-cache cost.
        /// </summary>
        public CacheInfo CacheState(IReadOnlyList<Step> main, long now) => CacheState(main == null ? null : CacheHistoryOf(main), now);

        /// <summary>The part of CacheState that the clock does not change. Last: the last request.</summary>
        internal sealed class CacheHistory { public long TtlMs; public int ColdStarts; public double RecacheUsd; public Step Last; }

        /// <summary>Null when there is no step.</summary>
        CacheHistory CacheHistoryOf(IEnumerable<Step> main)
        {
            var h = new CacheHistory();
            long ttl = Ttl5m;
            Step prev = null;
            foreach (var s in main)
            {
                if (prev != null && s.Ts - prev.Ts > ttl && s.Cw > 0) { h.ColdStarts++; h.RecacheUsd += S.ValueParts(s)[1]; }
                if (s.Cw1h > 0) ttl = Ttl1h; else if (s.Cw5 > 0) ttl = Ttl5m;
                prev = s;
            }
            h.TtlMs = ttl; h.Last = prev;
            return prev == null ? null : h;
        }

        CacheInfo CacheState(CacheHistory h, long now)
        {
            var ci = new CacheInfo();
            if (h == null) return ci;
            var last = h.Last;
            long ttl = h.TtlMs;
            ci.ColdStarts = h.ColdStarts; ci.RecacheUsd = h.RecacheUsd;
            ci.TtlMs = ttl;
            ci.LastRequestTs = last.Ts;
            ci.ExpiresAt = last.Ts + ttl;
            ci.RemainingMs = ci.ExpiresAt - now;
            long coolMs = ttl == Ttl1h ? 600_000L : 120_000L;
            ci.State = ci.RemainingMs <= 0 ? "cold" : ci.RemainingMs <= coolMs ? "cooling" : "hot";
            ci.Context = last.Context;
            ci.Model = last.Model;
            var p = S.Pricing.Get(last.Model, out _);
            ci.WarmNextUsd = ci.Context * p.Cr / 1e6;
            ci.ColdNextUsd = ci.Context * (ttl == Ttl1h ? p.Cw1h : p.Cw5) / 1e6;
            return ci;
        }

        Dictionary<string, List<Step>> MainStepsBySid(Func<Step, bool> keep)
        {
            var d = new Dictionary<string, List<Step>>();
            foreach (var s in S.StepList)
            {
                if (s.Agent || !keep(s)) continue;
                if (!d.TryGetValue(s.Sid, out var l)) { l = new List<Step>(); d[s.Sid] = l; }
                l.Add(s);
            }
            return d;
        }

        /// <summary>The session this one came from, and the forks and continued chats that came from it.</summary>
        object Links(string sid, List<LiveSession> live)
        {
            string Name(string id) => S.Sessions.TryGetValue(id, out var m) ? m.Name ?? Store.ProjectName(m.Cwd) : null;
            string Cwd(string id) => S.Sessions.TryGetValue(id, out var m) ? m.Cwd : null;
            string Proj(string id) => Store.ProjectKey(S.ProjCwd(id, Cwd(id)));
            var p = S.ParentOf(sid);
            var children = new List<object>();
            foreach (var other in S.Sessions.Keys)
            {
                if (other == sid) continue;
                var cp = S.ParentOf(other);
                if (cp.Item1 != sid) continue;
                double v = 0; foreach (var s in S.StepList) if (s.Sid == other) v += S.Value(s);
                children.Add(new { sid = other, name = Name(other), projectKey = Proj(other), cwdKey = Store.ProjectKey(Cwd(other)), kind = cp.Item2, valueUsd = Math.Round(v, 4) });
            }
            // The helpers that run now, and theirs. An ended one is in the reports as a session of its own.
            var above = new HashSet<string> { sid };
            for (int n = 0; n < above.Count;) { n = above.Count; foreach (var l in live) if (l.Owner != null && above.Contains(l.Owner)) above.Add(l.Sid); }
            foreach (var l in live.Where(x => x.Sid != sid && above.Contains(x.Sid)))
                children.Add(new { sid = l.Sid, root = S.RootOf(l.Sid), name = string.IsNullOrEmpty(l.Name) ? null : l.Name, projectKey = Store.ProjectKey(S.ProjCwd(l.Sid, l.Cwd)), cwdKey = Store.ProjectKey(l.Cwd), kind = "helper", valueUsd = Math.Round(Totals(l.Sid)?.Value ?? 0, 4) });
            var owner = p.Item1 == null && S.Sessions.TryGetValue(sid, out var own) ? own.HelperOf : null;
            if (owner != null)
                return new { parent = (object)new { sid = owner, root = S.RootOf(owner), name = live.FirstOrDefault(x => x.Sid == owner)?.Name ?? Name(owner), projectKey = Proj(owner), cwdKey = Store.ProjectKey(Cwd(owner)), kind = "helper" }, children };
            return new { parent = p.Item1 == null ? (object)null : new { sid = p.Item1, name = Name(p.Item1), projectKey = Proj(p.Item1), cwdKey = Store.ProjectKey(Cwd(p.Item1)), kind = p.Item2 }, children };
        }

        /// <summary>What each session came from, and for an older transcript the newest one that continues it: it folds into one card only.
        /// Excluded and other sessions never share a card: only one of them is in the gauges.</summary>
        (Dictionary<string, (string sid, string kind)> parents, Dictionary<string, string> heir) Chats(HashSet<string> excluded)
        {
            var parents = new Dictionary<string, (string sid, string kind)>();
            foreach (var sid in S.Sessions.Keys)
            {
                var p = S.ParentOf(sid);
                if (p.Item1 != null && excluded.Contains(sid) == excluded.Contains(p.Item1)) parents[sid] = (p.Item1, p.Item2);
            }
            var heir = new Dictionary<string, string>();
            foreach (var x in parents.Where(x => x.Value.kind == "continuation"))
            {
                long born = S.Sessions.TryGetValue(x.Key, out var xm) ? xm.Born : 0;
                if (!heir.TryGetValue(x.Value.sid, out var cur) || (S.Sessions.TryGetValue(cur, out var cm) ? cm.Born : 0) < born) heir[x.Value.sid] = x.Key;
            }
            return (parents, heir);
        }

        // ---------- /api/forget ----------

        /// <summary>
        /// Forgets a session with all that its card stands for: the older transcripts of the chat, and the ended forks and helpers
        /// in it. pins: sessions with a card of their own, which stay. Returns the ids of what was forgotten, null for an unknown
        /// session, or an empty list when it is refused: "running" (Claude Code would go on writing), or "pinned" for an older part
        /// of a chat whose card is pinned.
        /// </summary>
        public List<string> ForgetCard(string sid, IEnumerable<string> pins, long now, out string refused)
        {
            refused = null;
            if (string.IsNullOrEmpty(sid)) return null;
            if (!S.Sessions.ContainsKey(sid)) S.AddLostSessions();
            if (!S.Sessions.ContainsKey(sid)) return null;
            S.FinishLinks();
            var live = LiveForSure();
            var excluded = S.ExcludedSids();
            var (parents, heir) = Chats(excluded);
            // The session whose card shows this one, as in the live view.
            string CardOf(string x)
            {
                var seen = new HashSet<string> { x };
                while (!live.Contains(x) && heir.TryGetValue(x, out var next) && seen.Add(next)) x = next;
                return x;
            }
            var card = CardOf(sid);
            if (live.Contains(card)) { refused = "running"; return new List<string>(); }
            var pinned = (pins ?? Enumerable.Empty<string>()).Where(p => p != sid).Select(CardOf).ToList();
            if (card != sid && pinned.Contains(card)) { refused = "pinned"; return new List<string>(); }
            var stay = new HashSet<string>(pinned.Concat(live));
            var chats = S.Sessions.Keys.GroupBy(CardOf).ToDictionary(g => g.Key, g => g.ToList());
            var all = new HashSet<string>(chats[card]);
            chats.Remove(card);
            // A chat goes too when it, or an older part of it, is a fork or a helper of what goes.
            bool From(string x) => (parents.TryGetValue(x, out var p) && p.kind == "fork" && all.Contains(p.sid))
                || (S.Sessions[x].HelperOf is string owner && all.Contains(owner) && excluded.Contains(x) == excluded.Contains(sid));
            for (bool more = true; more;)
            {
                more = false;
                foreach (var x in chats.Where(x => !stay.Contains(x.Key) && x.Value.Any(From)).ToList()) { all.UnionWith(x.Value); chats.Remove(x.Key); more = true; }
            }
            S.Forget(all, now);
            lock (_changesCache) foreach (var x in all) _changesCache.Remove(x);
            foreach (var x in all) _feedParts.Remove(x);
            return all.ToList();
        }

        public List<string> ForgetCard(string sid, IEnumerable<string> pins, long now) => ForgetCard(sid, pins, now, out _);

        bool _lostAdded;
        /// <summary>Forgets sessions that nobody used for forgetAfterDays, as ForgetCard does, also pinned ones. Not one that is still open.</summary>
        public void ForgetOld(long now)
        {
            // The links of a session are found in its transcript and by its title, so they come first.
            if (C.ForgetAfterDays <= 0 || S.LinksPending || S.Unread == null) return;
            if (!_lostAdded) { S.AddLostSessions(); _lostAdded = true; }
            long before = now - C.ForgetAfterDays * 24L * 3600_000;
            var old = S.Sessions.Values.Where(m => m.Last > 0 && m.Last < before && !m.IsForgotten && !S.Unread.Contains(m.Sid)).Select(m => m.Sid).ToList();
            if (old.Count == 0) return;
            var live = LiveForSure();
            S.Forget(old.Where(x => !live.Contains(x)), now);
        }

        // ---------- /api/session ----------

        static object TokenSplit(long cr, long cw5, long cw1h, long inp, long outp) =>
            new { cacheRead = cr, cacheWrite5m = cw5, cacheWrite1h = cw1h, input = inp, output = outp };

        public object Session(string sid) => Session(sid, null);

        /// <summary>
        /// Everything about one session: token and value split, cache, models, context growth, tools. Null if unknown. The amount,
        /// tokens, steps, prompts and tools are those of its card: with the older transcripts, ended forks and helpers in it. The
        /// cache, context, compactions and edits are of this transcript only. pins, withExcluded: as in Live, they decide what is in the card.
        /// </summary>
        public object Session(string sid, IEnumerable<string> pins, bool withExcluded = false)
        {
            if (string.IsNullOrEmpty(sid)) return null;
            long now = Now();
            var own = S.StepsOf(sid)?.Steps ?? new List<Step>();
            S.Sessions.TryGetValue(sid, out var m);
            if (own.Count == 0 && m == null) return null;
            var allLive = ReadLiveSessions();
            var liveBySid = allLive.GroupBy(l => l.Sid).ToDictionary(x => x.Key, x => x.OrderByDescending(l => l.UpdatedAt).First());
            liveBySid.TryGetValue(sid, out var live);
            var pinList = (pins ?? Enumerable.Empty<string>()).ToList();
            var cards = GroupCards(liveBySid, pinList, now, sid, withExcluded);
            var chat = cards.Parts(sid);
            var folds = cards.Folds.TryGetValue(sid, out var fl) ? fl.Where(x => !cards.Apart(x, sid)).ToList() : new List<string>();
            var members = new HashSet<string>(chat.Concat(folds.SelectMany(cards.Parts)));
            var steps = members.Count == 1 ? own : S.StepList.Where(s => members.Contains(s.Sid)).ToList();

            long cr = 0, cw5 = 0, cw1h = 0, inp = 0, outp = 0, raw = 0, last5 = 0;
            double vCr = 0, vCw5 = 0, vCw1h = 0, vIn = 0, vOut = 0, weighted = 0;
            long mainSteps = 0, subSteps = 0, mainRaw = 0, subRaw = 0; double mainV = 0, subV = 0;
            var models = new Dictionary<string, (long steps, long raw, double value)>();
            long gapMs = Math.Max(1, C.ActiveGapMinutes) * 60_000L, activeMs = 0, prevTs = 0;
            foreach (var s in steps)
            {
                var p = S.Pricing.Get(s.Model, out _);
                double mult = s.Fast ? p.FastMult : 1;
                cr += s.Cr; cw5 += s.Cw5; cw1h += s.Cw1h; inp += s.In; outp += s.Out; raw += s.Raw;
                vCr += s.Cr * p.Cr * mult / 1e6; vCw5 += s.Cw5 * p.Cw5 * mult / 1e6; vCw1h += s.Cw1h * p.Cw1h * mult / 1e6;
                vIn += s.In * p.In * mult / 1e6; vOut += s.Out * p.Out * mult / 1e6;
                weighted += Store.Weighted(s);
                double v = S.Value(s);
                if (s.Agent) { subSteps++; subRaw += s.Raw; subV += v; } else { mainSteps++; mainRaw += s.Raw; mainV += v; }
                var mk = string.IsNullOrEmpty(s.Model) ? "(unknown)" : s.Model;
                models.TryGetValue(mk, out var mv); models[mk] = (mv.steps + 1, mv.raw + s.Raw, mv.value + v);
                if (prevTs > 0 && s.Ts - prevTs <= gapMs) activeMs += s.Ts - prevTs;
                prevTs = s.Ts;
                // As on the card: the rate is of what runs.
                if (s.Ts >= now - 5 * 60_000L && (s.Sid == sid || liveBySid.ContainsKey(s.Sid))) last5 += s.Out;
            }
            double value = vCr + vCw5 + vCw1h + vIn + vOut;

            var main = own.Where(s => !s.Agent).ToList();
            var cache = CacheState(main, now);
            // Context per main step, thinned to at most 300 points (keep the last one).
            int stride = Math.Max(1, (int)Math.Ceiling(main.Count / 300.0));
            var series = main.Where((s, i) => i % stride == 0 || i == main.Count - 1).Select(s => new[] { s.Ts, s.Context }).ToList();

            var evs = S.EventList.Where(e => members.Contains(e.Sid)).ToList();
            var tools = evs.Where(e => e.K == 't').GroupBy(e => e.File ?? "tool").Select(g => new { tool = g.Key, calls = g.Count() })
                .OrderByDescending(x => x.calls).Take(10).ToList();
            int prompts = evs.Count(e => e.K == 'p');
            var edits = evs.Where(e => e.K == 'e' && e.Sid == sid).ToList();
            long first = steps.Count > 0 ? steps[0].Ts : (m?.First ?? 0);
            long lastTs = own.Count > 0 ? own[own.Count - 1].Ts : (m?.Last ?? 0);
            long denom = cr + cw5 + cw1h + inp;
            var cwd = live?.Cwd ?? m?.Cwd;

            return new
            {
                sid, root = S.RootOf(sid), forgotten = m?.IsForgotten == true, live = live != null, pid = live?.Pid ?? 0, links = Links(sid, allLive),
                // What the numbers include, and the transcript that shows this chat.
                parts = chat.Count, forks = folds.Count(x => !cards.Helpers.Contains(x)), helpers = HelpersIn(cards, liveBySid, sid), keys = KeysOf(liveBySid, members.Where(x => x != sid)), newest = cards.NewestOf(sid),
                excluded = ExcludedIn(sid, cards, liveBySid, pinList, now),
                name = live?.Name ?? m?.Name ?? Store.ProjectName(cwd),
                cwd, project = S.ProjectLabel(S.ProjCwd(sid, cwd)), projectKey = Store.ProjectKey(S.ProjCwd(sid, cwd)), cwdKey = Store.ProjectKey(cwd),
                broadFolder = Store.IsBroadFolder(S.ProjCwd(sid, cwd), Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)), git = InGitRepo(cwd), branch = BranchLabel(cwd, m?.Branch), entry = live?.Entry ?? m?.Entry,
                status = live?.Status ?? "ended", group = live != null ? StatusGroup(live.Status) : "ended",
                startedAt = live?.StartedAt > 0 ? live.StartedAt : first, firstStep = first, lastActivity = Math.Max(lastTs, live?.UpdatedAt ?? 0),
                lastStep = steps.Count > 0 ? steps[steps.Count - 1].Ts : lastTs,
                activeMs, steps = steps.Count, raw, weighted = Math.Round(weighted), valueUsd = Math.Round(value, 4),
                tokens = TokenSplit(cr, cw5, cw1h, inp, outp),
                value = new { cacheRead = Math.Round(vCr, 4), cacheWrite5m = Math.Round(vCw5, 4), cacheWrite1h = Math.Round(vCw1h, 4), input = Math.Round(vIn, 4), output = Math.Round(vOut, 4) },
                cacheHitRate = denom > 0 ? Math.Round((double)cr / denom, 4) : (double?)null,
                prompts, valuePerPrompt = prompts > 0 ? Math.Round(value / prompts, 4) : (double?)null,
                toolCalls = evs.Count(e => e.K == 't'),
                linesAdded = edits.Sum(e => e.Add), linesRemoved = edits.Sum(e => e.Del),
                filesEdited = edits.Select(e => e.File).Where(f => f != null).Distinct(StringComparer.OrdinalIgnoreCase).Count(),
                compactions = evs.Where(e => e.K == 'c' && e.Sid == sid).Select(e => e.Ts).ToList(),
                outPerMin = Math.Round(last5 / 5.0),
                main = new { steps = mainSteps, raw = mainRaw, valueUsd = Math.Round(mainV, 4) },
                sub = new { steps = subSteps, raw = subRaw, valueUsd = Math.Round(subV, 4) },
                models = models.OrderByDescending(x => x.Value.value).Select(x => new { model = x.Key, steps = x.Value.steps, raw = x.Value.raw, valueUsd = Math.Round(x.Value.value, 4) }).ToList(),
                tools,
                contextSeries = series,
                cache = cache.ToJson()
            };
        }

        // ---------- per-session rollup for the report ----------

        object SessionRollup(long from, long to, List<(long from, long to)> periods, Func<Step, bool> keep, Dictionary<string, int> prompts)
        {
            // One row per chain: a fork or continued chat rolls up under its main session.
            var roots = S.RootMap();
            string Root(string sid) => roots.TryGetValue(sid, out var r) ? r : sid;
            var parts = new Dictionary<string, HashSet<string>>();
            var bySid = new Dictionary<string, (long steps, long raw, double value, double[] mix, long cr, long denom, double[] per, long first, long last)>();
            foreach (var s in S.StepList)
            {
                if (s.Ts < from || s.Ts >= to || !keep(s)) continue;
                var root = Root(s.Sid);
                if (!parts.TryGetValue(root, out var ps)) { ps = new HashSet<string>(); parts[root] = ps; }
                ps.Add(s.Sid);
                bySid.TryGetValue(root, out var a);
                if (a.per == null) { a.per = new double[periods.Count]; a.first = s.Ts; }
                var vp = S.ValueParts(s);
                double v = vp.Sum();
                a.steps++; a.raw += s.Raw; a.value += v; a.mix = AddParts(a.mix, vp); a.cr += s.Cr; a.denom += s.Cr + s.Cw + s.In; a.last = s.Ts;
                for (int i = 0; i < periods.Count; i++) if (s.Ts >= periods[i].from && s.Ts < periods[i].to) { a.per[i] += v; break; }
                bySid[root] = a;
            }
            // The same filter as the period totals, so the rows add up to them.
            var mainBySid = MainStepsBySid(s => s.Ts >= from && s.Ts < to && keep(s));
            long now = Now();
            // Cold starts per transcript (each has its own cache), summed per chain.
            var cold = new Dictionary<string, (int n, double usd)>();
            foreach (var kv in mainBySid)
            {
                var ci0 = CacheState(kv.Value, now);
                var root = Root(kv.Key);
                cold.TryGetValue(root, out var c0); cold[root] = (c0.n + ci0.ColdStarts, c0.usd + ci0.RecacheUsd);
            }
            return bySid.OrderByDescending(x => x.Value.value).Take(50).Select(x =>
            {
                // A chat whose first part is forgotten by age shows as its newest part that is not.
                var id = !S.Sessions.TryGetValue(x.Key, out var m) || !m.IsForgotten ? x.Key
                    : parts[x.Key].Where(p => S.Sessions.TryGetValue(p, out var pm) && !pm.IsForgotten).OrderByDescending(p => S.Sessions[p].Last).FirstOrDefault() ?? x.Key;
                S.Sessions.TryGetValue(id, out m);
                cold.TryGetValue(x.Key, out var ci);
                var a = x.Value;
                return (object)new
                {
                    // autoName: the name is text of the prompt, which an exported report leaves out.
                    sid = id, root = x.Key, name = m?.Name ?? Store.ProjectName(m?.Cwd), autoName = m?.Name != null && !m.IsForgotten && string.IsNullOrEmpty(m.Title), project = S.ProjectLabel(S.ProjCwd(id, m?.Cwd)),
                    projectKey = Store.ProjectKey(S.ProjCwd(id, m?.Cwd)), cwdKey = Store.ProjectKey(m?.Cwd),
                    first = a.first, last = a.last, steps = a.steps, raw = a.raw, valueUsd = Math.Round(a.value, 4), valueMix = MixOut(a.mix),
                    cacheHitRate = a.denom > 0 ? Math.Round((double)a.cr / a.denom, 4) : (double?)null,
                    prompts = prompts.TryGetValue(x.Key, out var pc) ? pc : 0,
                    coldStarts = ci.n, recacheUsd = Math.Round(ci.usd, 4),
                    perPeriod = a.per.Select(v => Math.Round(v, 4)).ToArray(),
                    parts = parts.TryGetValue(x.Key, out var pp) ? pp.Count : 1
                };
            }).ToList();
        }
    }
}
