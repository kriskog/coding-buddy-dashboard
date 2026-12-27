// Server: loopback HTTP server for the dashboard UI and JSON API. With "https" in the config it serves HTTPS only.
// - Accepts only loopback clients with a localhost Host header (DNS-rebinding defence).
// - /api/* needs a per-install secret token (X-Dash-Token header), so other local users
//   and processes on a shared machine cannot read transcript data.
// - Strict Content-Security-Policy: the page cannot load or send anything off-host.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace CcDash
{
    public sealed class Server
    {
        readonly Store _store;
        readonly Analytics _an;
        readonly Config _cfg;
        readonly object _gate = new object();
        readonly string _token;
        HttpListener _listener;
        long? _lastFullScan;   // Environment.TickCount64
        long? _lastScan;   // Environment.TickCount64: a change of the system clock does not move it
        volatile bool _stopping;
        readonly TaskCompletionSource _stopSignal = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        static readonly Dictionary<string, (string file, string type)> Static = new Dictionary<string, (string, string)>
        {
            ["/"] = ("index.html", "text/html; charset=utf-8"),
            ["/index.html"] = ("index.html", "text/html; charset=utf-8"),
            ["/app.js"] = ("app.js", "text/javascript; charset=utf-8"),
            ["/style.css"] = ("style.css", "text/css; charset=utf-8"),
            ["/favicon.svg"] = ("favicon.svg", "image/svg+xml"),
            // Bookmarks and pinned tiles often look for an ICO or a large PNG (tools/dev/Build-Icons.ps1).
            ["/favicon.ico"] = ("favicon.ico", "image/x-icon"),
            ["/icon-192.png"] = ("icon-192.png", "image/png"),
        };

        const string Csp = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; " +
                           "connect-src 'self'; font-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

        const string ResetPath = "/api/plan-reset";
        const string ForgetPath = "/api/forget";
        const string OpenToolsPath = "/api/open-tools-folder";
        /// <summary>The header the page sends with OpenToolsPath. A page on another origin cannot add it without a CORS preflight, which gets no answer here.</summary>
        public const string OpenHeader = "X-Dash-Open";
        readonly OpenLimit _openLimit = new OpenLimit();
        /// <summary>The clock of the open-folder limit, in ms. It only goes forward. The tests put a stand-in here.</summary>
        public Func<long> OpenClock = () => Environment.TickCount64;

        /// <summary>Shows a folder in Explorer. The tests put a stand-in here.</summary>
        public static Action<string> ShowFolder = dir =>
        {
            var psi = new ProcessStartInfo(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe")) { UseShellExecute = false };
            psi.ArgumentList.Add(dir);
            using var p = Process.Start(psi);
        };

        static readonly JsonSerializerOptions JsonOpts = new JsonSerializerOptions { NumberHandling = System.Text.Json.Serialization.JsonNumberHandling.AllowNamedFloatingPointLiterals };

        public Server(Store store, Analytics an)
        {
            _store = store; _an = an; _cfg = store.Cfg;
            _store.SaveEveryMs = 30_000;
            _token = LoadOrCreateToken(Path.Combine(_cfg.DataDir, "token"));
        }

        /// <summary>The URL to open: carries the token in the fragment, which never goes to a server.</summary>
        public string Url => $"{Origin}/#t={_token}";
        public string BaseUrl => $"{Origin}/";
        /// <summary>The page's origin. With HTTPS the dashboard serves no plain HTTP at all.</summary>
        public string Origin => $"{(_cfg.Https ? "https" : "http")}://localhost:{_cfg.Port}";

        static string LoadOrCreateToken(string path)
        {
            try
            {
                if (File.Exists(path))
                {
                    var t = File.ReadAllText(path).Trim();
                    if (t.Length >= 32) return t;
                }
            }
            catch (Exception) { }
            var bytes = RandomNumberGenerator.GetBytes(32);
            var tok = Convert.ToHexString(bytes).ToLowerInvariant();
            try { File.WriteAllText(path, tok); } catch (Exception) { }
            return tok;
        }

        /// <summary>Binds the port. Call before opening the browser, so the first request does not fail.</summary>
        public void Start()
        {
            if (_listener != null) return;
            _listener = new HttpListener();
            _listener.Prefixes.Add(BaseUrl);
            _listener.Start();
            // With HTTPS, setup reserved the two loopback addresses for this account too. Hold them while the dashboard
            // runs, so no other program has them. A request to them gets 403 (HostOk). Not fatal when Windows refuses:
            // the reservations are the protection, and the start script checked them.
            if (_cfg.Https)
            {
                foreach (var p in LoopbackPrefixes(_cfg.Port))
                {
                    try { _listener.Prefixes.Add(p); }
                    catch (Exception ex) { Console.Error.WriteLine($"Could not hold {p}: {ex.Message}"); }
                }
            }
        }

        /// <summary>The loopback addresses that http.sys lets any account listen on. Held with HTTPS only, never served.</summary>
        public static string[] LoopbackPrefixes(int port) => new[] { $"https://127.0.0.1:{port}/", $"https://[::1]:{port}/" };

        public void Run()
        {
            Start();
            ConsoleCancelEventHandler onCancel = (s, e) => { e.Cancel = true; Stop(); };
            Console.CancelKeyPress += onCancel;
            Console.WriteLine($"Dashboard on {BaseUrl}  (Ctrl+C to stop)");
            // Not the sign-in link: the output can end up in a log or an agent's transcript, and the link holds the token.
            Console.WriteLine("To sign in a browser, run tools\\Open-Dashboard.ps1.");
            // Keep the store current when no page is open, so transcripts that Claude Code
            // deletes later (cleanupPeriodDays, deleted sessions) are already counted.
            if (_cfg.BackgroundScanMinutes > 0)
            {
                var period = TimeSpan.FromMinutes(_cfg.BackgroundScanMinutes);
                _bgTimer = new Timer(_ => BackgroundScan(), null, period, period);
                // Often, also with no page open: a helper can end after a few seconds, and then nothing shows what started it.
                _helperTimer = new Timer(_ => NoteHelpers(), null, 10_000, 10_000);
            }
            // The files that may wait get their write also when the page is closed and no background scan runs.
            if (_store.SaveEveryMs > 0) _saveTimer = new Timer(_ => SaveIfDue(), null, _store.SaveEveryMs, _store.SaveEveryMs);
            // Always: the texts of the feed go out of memory also when nothing else runs on a timer.
            _trimTimer = new Timer(_ => TrimFeed(Environment.TickCount64), null, 60_000, 60_000);
            int errors = 0;
            while (!_stopping)
            {
                HttpListenerContext ctx;
                // Not GetContext(): with requests under way, it sometimes does not return when the listener stops. Then Ctrl+C
                // did nothing, and the last write did not happen.
                try
                {
                    var next = _listener.GetContextAsync();
                    if (Task.WaitAny(next, _stopSignal.Task) == 1) break;
                    ctx = next.GetAwaiter().GetResult(); errors = 0;
                }
                catch (Exception)
                {
                    if (_stopping || !_listener.IsListening) break;
                    // Back off on repeated failures instead of spinning a core.
                    Thread.Sleep(Math.Min(2000, 50 * (1 << Math.Min(++errors, 6))));
                    continue;
                }
                ThreadPool.QueueUserWorkItem(_ => SafeHandle(ctx));
            }
            try { _listener.Close(); } catch { }
            SaveAtStop();
            // Else Ctrl+C would do nothing in a process that goes on after Run, such as the tests.
            Console.CancelKeyPress -= onCancel;
        }

        public void Stop()
        {
            _stopping = true;
            _stopSignal.TrySetResult();
            try { _bgTimer?.Dispose(); } catch { }
            try { _helperTimer?.Dispose(); } catch { }
            try { _saveTimer?.Dispose(); } catch { }
            try { _trimTimer?.Dispose(); } catch { }
            try { _listener?.Stop(); } catch { }
        }

        /// <summary>
        /// sessions.json and state.json may wait for their write (Store.SaveEveryMs). This writes them when their time has
        /// come, also when no page asks and no scan runs. Returns true when it had the store lock.
        /// </summary>
        public bool SaveIfDue()
        {
            if (_stopping || !Monitor.TryEnter(_gate)) return false;
            try { _store.FlushIfDue(); return true; }
            catch (Exception) { return false; /* file locked: the next pass retries */ }
            finally { Monitor.Exit(_gate); }
        }

        /// <summary>The last write, when the loop of Run has ended. Run returns only after it, so the caller still holds the instance lock.</summary>
        void SaveAtStop()
        {
            if (!Monitor.TryEnter(_gate, 5000)) return;
            try { _store.Flush(); }
            catch (Exception) { /* the next start reads the lines again */ }
            finally { Monitor.Exit(_gate); }
        }

        /// <summary>Drops the feed items and the Git diffs that no page asks for any more. Skips when a request holds the store lock. Returns true when it had the lock.</summary>
        public bool TrimFeed(long tick)
        {
            if (_stopping || !Monitor.TryEnter(_gate)) return false;
            try { _an.TrimFeed(tick); _an.TrimDiffs(tick); return true; }
            finally { Monitor.Exit(_gate); }
        }

        Timer _bgTimer, _helperTimer, _saveTimer, _trimTimer;

        /// <summary>Records which live session started which. Skips when a request holds the store lock.</summary>
        public void NoteHelpers()
        {
            if (_stopping || !Monitor.TryEnter(_gate)) return;
            try { _an.ReadLiveSessions(); }
            catch (Exception) { /* next time */ }
            finally { Monitor.Exit(_gate); }
        }

        /// <summary>One background ingest pass. Skips when a request holds the store lock (it scans anyway). Returns true when it scanned.</summary>
        public bool BackgroundScan()
        {
            if (_stopping || !Monitor.TryEnter(_gate)) return false;
            try { ScanIfDue(); _an.LearnFromReading(); return true; }
            catch (Exception) { return false; /* next pass retries */ }
            finally { Monitor.Exit(_gate); }
        }

        void SafeHandle(HttpListenerContext ctx)
        {
            try { Handle(ctx); }
            catch (Exception ex)
            {
                // Details to the console only: exception text can hold paths, and callers may be unauthenticated.
                try { Console.Error.WriteLine($"[{DateTime.Now:HH:mm:ss}] {ctx.Request.Url?.AbsolutePath}: {ex.GetType().Name}: {ex.Message}"); } catch { }
                try { Send(ctx, 500, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"internal error\"}")); } catch { }
            }
        }

        void ScanIfDue()
        {
            if (!ScanDue(_lastScan, Environment.TickCount64)) return;
            // A full scan asks Windows for every transcript. In between, only the ones that grew a short while ago are checked.
            if (FullScanDue(_lastFullScan, Environment.TickCount64))
            {
                _store.Scan();
                _lastFullScan = Environment.TickCount64;
                try { _an.ForgetOld(DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()); }
                catch (Exception ex) { Console.Error.WriteLine($"Could not forget old sessions, trying again: {ex.GetType().Name}"); }
            }
            else _store.ScanHot();
            _lastScan = Environment.TickCount64;
        }

        /// <summary>True when there was no full scan yet, or the last one is 10 s old. Both times are in ms, from a clock that only goes forward.</summary>
        public static bool FullScanDue(long? lastMs, long nowMs) => lastMs == null || nowMs - lastMs.Value >= 10_000;

        /// <summary>True when there was no scan yet, or the last one is 2.5 s old. Both times are in ms, from a clock that only goes forward.</summary>
        public static bool ScanDue(long? lastMs, long nowMs) => lastMs == null || nowMs - lastMs.Value >= 2500;

        /// <summary>Only the name localhost with the port. With HTTPS, http.sys also routes requests for the two loopback addresses here: they get 403.</summary>
        public static bool HostOk(string host, int port) => (host ?? "").ToLowerInvariant() == $"localhost:{port}";

        /// <summary>A request that names an origin must name the page's own: scheme, host and port. Browsers send none with a plain page load.</summary>
        public static bool OriginOk(string origin, string own) =>
            string.IsNullOrEmpty(origin) || string.Equals(origin, own, StringComparison.OrdinalIgnoreCase);

        /// <summary>For the route that works without the token: the request must name the page's own origin and carry the page's header.</summary>
        public static bool OpenAllowed(string origin, string own, string header) =>
            !string.IsNullOrEmpty(origin) && OriginOk(origin, own) && header == "1";

        /// <summary>
        /// How often the folder window may open: 3 s between the first ones, then one in a minute. Any local program can send
        /// that request, so a loop must not fill the desktop with windows. After some minutes with no window, it starts again.
        /// </summary>
        public sealed class OpenLimit
        {
            public const int FastMs = 3000, SlowMs = 60_000, QuietMs = 5 * 60_000, FastCount = 2;
            long? _last;
            int _count;

            /// <summary>True when a window may open now; it then counts as opened. nowMs comes from a clock that only goes forward.</summary>
            public bool Take(long nowMs)
            {
                lock (this)
                {
                    if (_last != null && nowMs - _last.Value >= QuietMs) { _last = null; _count = 0; }
                    if (_last != null && nowMs - _last.Value < (_count < FastCount ? FastMs : SlowMs)) return false;
                    _last = nowMs; _count++;
                    return true;
                }
            }
        }

        /// <summary>The tools folder next to the page's folder, or null when it is not there.</summary>
        public static string ToolsDirFor(string wwwDir)
        {
            if (string.IsNullOrEmpty(wwwDir)) return null;
            var root = Path.GetDirectoryName(Path.GetFullPath(wwwDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
            var dir = root == null ? null : Path.Combine(root, "tools");
            return dir != null && Directory.Exists(dir) ? dir : null;
        }

        /// <summary>
        /// Shows the dashboard's own tools folder in Explorer, for the "Not signed in" note: the script that signs in is there.
        /// It works without the token, because that note shows when the page has none. The request takes no input: the folder
        /// is fixed, so a caller can only make that one window open.
        /// </summary>
        void OpenTools(HttpListenerContext ctx)
        {
            var req = ctx.Request;
            if (!OpenAllowed(req.Headers["Origin"], Origin, req.Headers[OpenHeader])) { Send(ctx, 403, "text/plain", Encoding.UTF8.GetBytes("Forbidden")); return; }
            var dir = ToolsDirFor(_cfg.WwwDir);
            if (dir == null) { Send(ctx, 404, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"no tools folder\"}")); return; }
            if (!_openLimit.Take(OpenClock())) { Send(ctx, 429, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"too soon\"}")); return; }
            try { ShowFolder(dir); }
            catch (Exception) { Send(ctx, 500, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"could not open the folder\"}")); return; }
            Send(ctx, 200, "application/json", Encoding.UTF8.GetBytes("{\"ok\":true}"));
        }

        /// <summary>The token comes in a header, not a cookie: browsers send cookies to every localhost port.</summary>
        bool TokenOk(HttpListenerRequest req)
        {
            var v = req.Headers["X-Dash-Token"];
            if (string.IsNullOrEmpty(v)) return false;
            var a = Encoding.ASCII.GetBytes(v);
            var b = Encoding.ASCII.GetBytes(_token);
            return a.Length == b.Length && CryptographicOperations.FixedTimeEquals(a, b);
        }

        void Handle(HttpListenerContext ctx)
        {
            var req = ctx.Request;
            if (!IPAddress.IsLoopback(req.RemoteEndPoint.Address) || !HostOk(req.Headers["Host"], _cfg.Port) || !OriginOk(req.Headers["Origin"], Origin) ||
                (_cfg.Https && !req.IsSecureConnection)) { Send(ctx, 403, "text/plain", Encoding.UTF8.GetBytes("Forbidden")); return; }
            var path = req.Url.AbsolutePath;
            // Read-only, except the routes that record a plan limit reset, forget a session and show the tools folder: POST only,
            // so a link or an image cannot do it.
            bool write = path == ResetPath || path == ForgetPath || path == OpenToolsPath;
            if (req.HttpMethod != (write ? "POST" : "GET")) { Send(ctx, 405, "text/plain", Encoding.UTF8.GetBytes("Method not allowed")); return; }

            var q = req.QueryString;

            // Sign-in: the page reads the token from #t=<token> and keeps it in localStorage.
            if (Static.TryGetValue(path, out var st))
            {
                var file = Path.Combine(_cfg.WwwDir, st.file);
                if (!File.Exists(file)) { Send(ctx, 404, "text/plain", Encoding.UTF8.GetBytes("Not found")); return; }
                Send(ctx, 200, st.type, File.ReadAllBytes(file), CacheControlFor(path));
                return;
            }

            if (!path.StartsWith("/api/")) { Send(ctx, 404, "text/plain", Encoding.UTF8.GetBytes("Not found")); return; }
            if (path == OpenToolsPath) { OpenTools(ctx); return; }
            if (!TokenOk(req))
            {
                Send(ctx, 401, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"unauthorized\",\"message\":\"Run tools\\\\Open-Dashboard.ps1 to sign in.\"}"));
                return;
            }

            byte[] body;
            if (path == "/api/diff")
            {
                // Ask the store under the lock, read the transcript (or run git) outside it: a slow one never blocks other requests.
                Analytics.ChangesTarget target;
                lock (_gate) { target = _an.FindChanges(q["sid"]); }
                body = JsonSerializer.SerializeToUtf8Bytes(_an.Changes(target, q["open"], q["all"], q["v"]), JsonOpts);
                Send(ctx, 200, "application/json; charset=utf-8", body);
                return;
            }

            lock (_gate)
            {
                ScanIfDue();
                object result;
                switch (path)
                {
                    case "/api/live": result = _an.Live((q["pins"] ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries), q["v"], Environment.TickCount64, q["excluded"] == "1"); break;
                    case "/api/feed": result = _an.Feed(version: q["v"]); break;
                    case "/api/session":
                        result = _an.Session(q["sid"], (q["pins"] ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries), q["excluded"] == "1");
                        if (result == null) { Send(ctx, 404, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"unknown session\"}")); return; }
                        break;
                    case "/api/projects": result = _an.Projects(L(q["from"]), L(q["to"]) > 0 ? L(q["to"]) : DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()); break;
                    case "/api/report":
                        var projects = (q["projects"] ?? "").Split('|', StringSplitOptions.RemoveEmptyEntries).ToHashSet();
                        result = _an.Report(L(q["from"]), L(q["to"]), L(q["split"]), projects, q["scope"]);
                        break;
                    case ResetPath:
                        // ?at=<unix ms> records a reset at that time; with &remove=1 it removes that one.
                        if (!_an.ChangePlanReset(L(q["at"]), q["remove"] == "1"))
                        {
                            Send(ctx, 400, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"bad reset time\"}"));
                            return;
                        }
                        result = new { ok = true, resets = _an.PlanResets() };
                        break;
                    case ForgetPath:
                        var gone = _an.ForgetCard(q["sid"], (q["pins"] ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries), DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(), out var refused);
                        if (gone == null) { Send(ctx, 404, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"unknown session\"}")); return; }
                        if (gone.Count == 0) { Send(ctx, 409, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"" + refused + "\"}")); return; }
                        result = new { ok = true, sessions = gone };
                        break;
                    case "/api/config":
                        result = new
                        {
                            port = _cfg.Port, weeklyResetAnchorUtc = _cfg.WeeklyResetAnchorUtc, fiveHourBudgetUsd = _cfg.FiveHourBudgetUsd,
                            weeklyBudgetUsd = _cfg.WeeklyBudgetUsd, fableWeight = _cfg.FableWeight, feedShowText = _cfg.FeedShowText, heatThresholds = _cfg.HeatThresholds,
                            activeGapMinutes = _cfg.ActiveGapMinutes
                        };
                        break;
                    default: Send(ctx, 404, "application/json", Encoding.UTF8.GetBytes("{\"error\":\"not found\"}")); return;
                }
                body = JsonSerializer.SerializeToUtf8Bytes(result, JsonOpts);
            }
            Send(ctx, 200, "application/json; charset=utf-8", body);
        }

        static long L(string s) => long.TryParse(s, out var n) ? n : 0;

        /// <summary>Icons may be cached, so browsers can keep them for bookmarks. Everything else is no-store.</summary>
        public static string CacheControlFor(string path) =>
            path == "/favicon.ico" || path == "/favicon.svg" || path == "/icon-192.png" ? "max-age=86400" : "no-store";

        static void Send(HttpListenerContext ctx, int code, string type, byte[] body, string cacheControl = "no-store")
        {
            var res = ctx.Response;
            res.StatusCode = code;
            res.ContentType = type;
            res.Headers["Content-Security-Policy"] = Csp;
            res.Headers["X-Content-Type-Options"] = "nosniff";
            res.Headers["Referrer-Policy"] = "no-referrer";
            res.Headers["Cache-Control"] = cacheControl;
            res.Headers["Cross-Origin-Resource-Policy"] = "same-origin";
            res.ContentLength64 = body.Length;
            res.OutputStream.Write(body, 0, body.Length);
            res.OutputStream.Close();
        }
    }
}
