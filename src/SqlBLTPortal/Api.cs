// SqlBLTPortal 20261130.1.2: the API
// The operations through which SqlBLT data is read from a database, for every caller: the page of the Portal and any program
// (a script, an AI agent). The executable serves them under api/v1/ in each of its modes. No caller opens a SQL Server connection,
// and nothing but these operations runs the report procedures (schema SqlBLTPortal). On a connection the operations run fixed
// statements only: the name and edition of the server, the list of databases and the report procedures; never a statement that a
// caller supplies, and nothing that changes a database.
//
// Who may call is decided before a request reaches this file: the key of the direct app (Program.cs), Windows authentication
// (Program.cs), or the session or the access token of a user or program that signed in at the identity provider (Published.cs).
// What a caller may read is decided by SQL Server, by the account the connection uses: the SQL login the caller supplies, the
// caller's Windows account, or the service account. A caller who signed in at the identity provider has a Windows account where
// the server runs with --impersonate and the identity provider names the account (WindowsAccounts, below).
//
// Operations (openapi.json, embedded, describes them for a program: every parameter and every column of every result set)
//   GET  api/v1/openapi.json          the description of the API (OpenAPI 3.1)
//   GET  api/v1/version               app and script versions, the hosting mode (hosted, impersonate, iis, service), the user, the
//                                     number of service connections, the allowed group and how the callers are authenticated
//   GET  api/v1/service               the service connections of appsettings.json (key, name, server, auth: service)
//   POST api/v1/connect               {server, auth: windows|sql|service, user, password} -> an instance session: its id and the
//                                     server name (@@servername). A SQL login's "Remember me": with remember: true the answer also
//                                     carries "remembered", the password sealed for that browser to keep; {.., remembered} in place
//                                     of the password connects with it. A refused login answers with credential: true
//   GET  api/v1/databases?id=         the databases of the instance session for the Add Database list: name, sqlblt (holds the report
//                                     procedures; null where that cannot be seen) and access (the login can use it); a login that
//                                     cannot enumerate gets what sys.databases shows it, or an empty list with the error
//   POST api/v1/open?id=&database=    opens a database of the instance session: a connection id for the reports, the capture bounds,
//                                     the state of the report procedures (SqlBLTPortal.portal_capture and portal_version), the SqlBLT
//                                     version and whether the aggregate set 1917 with the child wait measures is present
//   GET  api/v1/state?id=             the state of an open database read again (the capture bounds move while SqlBLT collects): what
//                                     open returns, without a new connection id; the page reads it at every Refresh
//   POST api/v1/close?id=             closes a database connection and clears its pooled connections
//   POST api/v1/disconnect?id=        closes an instance session and every database connection opened on it
//   GET  api/v1/names?id=&from=&to=   SqlBLTPortal.portal_names: the filter values of a range
//   POST api/v1/report?id=            the TopX report: the body holds the filters (see Report), the result the result sets of
//                                     SqlBLTPortal.portal_report: rows, series, totals and, where the procedure returns it,
//                                     missing_indexes (the missing index recommendations of SQL Server for the statements of the rows)
//                                     and qplan_attributes (the attributes of their query plans: the warnings of the query optimizer,
//                                     the plan guide, the forced plan and the other attributes SqlBLT logs)
//   POST api/v1/hierarchies?id=       the Timeline report: {from, to, top, filters: {statements, databases, applications, hosts,
//                                     logins, statementText}} -> lanes, segments, totals and, where the procedure returns them,
//                                     missing_indexes and qplan_attributes (SqlBLTPortal.portal_hierarchies)
//                                     filters.statementText of report and hierarchies: up to ten filters on the text of the statement,
//                                     [{text, op: starts | contains | ends, exclude}], all of which must hold
//   GET  api/v1/warnings?id=&from=&to=&top=   SqlBLTPortal.portal_qplan_warnings: the warnings of the query optimizer in the plans of the
//                                     requests captured in the range, each with the object it names (warnings), and the statements
//                                     of each (statements)
//   GET  api/v1/statement?id=&sqltextid=&from=&to=&top=   SqlBLTPortal.portal_statement: one statement, its text, totals and requests
//   GET  api/v1/request?id=&requestId=   SqlBLTPortal.portal_request: one request, its statement, roles and samples (the Timeline detail)
//   GET  api/v1/text?id=&sqltextid=      SqlBLTPortal.portal_text: one statement's text
//   GET  api/v1/plan?id=&qplanid=        SqlBLTPortal.portal_plan: one query plan's showplan XML (the raw plan when held, else the template)
//   POST api/v1/metrics?id=              SqlBLTPortal.portal_metrics: the metric dictionary, the per-database scopes and the series of
//                                        the chosen metrics
// A connection (a SQL login's credential as a SqlCredential, or the note to connect as the caller) is held in this process only,
// keyed by the id the caller receives and, when hosted, by the caller who opened it; one not used for IdleMinutes is dropped. An id
// this process no longer holds (dropped, or the process restarted) is answered with 401 "not connected": the page then connects and
// opens again by itself and repeats the request, and a program does the same. A SQL login is the exception for the page: neither the
// page nor this process keeps its password beyond the session, so the page opens its Connect form for the password, unless the user
// ticked Remember me in that form: the browser then keeps the password as this process sealed it (Seal) and connects with that.
// A request the caller abandons cancels its SQL command.
using System.Collections.Concurrent;
using System.Data;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Authentication.Negotiate;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.AspNetCore.Authorization;
using Microsoft.AspNetCore.Hosting.Server;
using Microsoft.AspNetCore.Hosting.Server.Features;
using Microsoft.AspNetCore.Server.IISIntegration;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Hosting.WindowsServices;
using Microsoft.Extensions.Options;
using Microsoft.IdentityModel.Protocols.OpenIdConnect;

sealed class Api
{
    public const string AppVersion = "20261130.1.2";
    public const string Prefix = "/api/v1";            // the addresses of the operations begin with it; a change that would break a caller gets a new prefix
    public const string scriptVersion = "20261109.1.1";   // the SqlBLT whose report procedures (schema SqlBLTPortal) this report needs: they ship with SqlBLT, the application installs nothing and never changes a database
    public const string MinSqlBLT = "20261105.1.2";   // the SqlBLT version from which the aggregate set 1917 carries the child wait measures
    public const string TextFilterSqlBLT = "20261128.1.1";   // the SqlBLT whose report procedures take filters on the text of a statement (@TextFilters); an earlier one answers every request without them
    const int IdleMinutes = 240;                      // a connection not used for this long is dropped; the caller connects again when it next needs it
    // the mode of the executable and its settings, as Program.cs read them
    readonly bool hosted, impersonate, iis, service, oidc, published;
    readonly SvcConn[] svc;
    readonly string? allowedGroup;
    readonly PortalSettings settings;
    readonly AuditLog audit;
    readonly RefusedLogins refusedLogins;
    readonly byte[] description;                      // openapi.json
    readonly ConcurrentDictionary<string, Conn> conns = new();
    readonly WindowsAccounts accounts = new();        // the Windows identities of callers who signed in at the identity provider (--impersonate with OpenID Connect)

    public Api(bool hosted, bool impersonate, bool iis, bool service, SvcConn[] svc, string? allowedGroup, PortalSettings settings, AuditLog audit, RefusedLogins refusedLogins, byte[] description)
    {
        this.hosted = hosted; this.impersonate = impersonate; this.iis = iis; this.service = service; this.svc = svc; this.allowedGroup = allowedGroup;
        this.settings = settings; this.audit = audit; this.refusedLogins = refusedLogins; this.description = description;
        oidc = settings.OpenIdConnect; published = settings.Published;
    }

    // every connection a caller holds is closed and its pooled connections are cleared (sign-out); the number closed
    public int CloseConnections(string owner)
    {
        var closed = 0;
        foreach (var kv in conns) if (string.Equals(kv.Value.Owner, owner, StringComparison.OrdinalIgnoreCase) && conns.TryRemove(kv.Key, out var c)) { ClearPool(c); closed++; }
        return closed;
    }

    public void Map(WebApplication app)
    {
        // the description of the API: what a program reads before it calls
        app.MapGet(Prefix + "/openapi.json", () => Results.Bytes(description, "application/json; charset=utf-8"));

        app.MapGet(Prefix + "/version", (HttpContext ctx) => Json(w =>
        {
            w.WriteStartObject(); w.WriteString("app", AppVersion); w.WriteString("script", scriptVersion);
            w.WriteBoolean("hosted", hosted); w.WriteBoolean("impersonate", impersonate); w.WriteBoolean("iis", iis); w.WriteBoolean("service", service);
            w.WriteNumber("service_connections", svc.Length); if (string.IsNullOrWhiteSpace(allowedGroup)) w.WriteNull("group"); else w.WriteString("group", allowedGroup);
            var u = hosted ? NameOf(ctx) : Environment.UserDomainName + "\\" + Environment.UserName;
            if (u is null) w.WriteNull("user"); else w.WriteString("user", u);
            // how the users are authenticated (windows, oidc, or nothing in the direct app), whether the Portal is published, and whether the Connect form offers Remember me
            w.WriteString("auth", !hosted ? "" : oidc ? "oidc" : "windows"); w.WriteBoolean("published", published); w.WriteBoolean("remember", settings.RememberMe);
            // hosted with OpenID Connect and --impersonate: the Active Directory account as which auth windows connects for this caller (null: the caller has none)
            if (oidc && impersonate) { if (WindowsAccountOf(ctx) is { } account) w.WriteString("windows_account", account); else w.WriteNull("windows_account"); }
            w.WriteEndObject();
        }));

        // the service connections, for the menu of every user
        app.MapGet(Prefix + "/service", () => Json(w =>
        {
            w.WriteStartArray();
            foreach (var c in svc) { w.WriteStartObject(); w.WriteString("key", c.Key); w.WriteString("name", c.Name); w.WriteString("server", c.Server); w.WriteString("auth", "service"); w.WriteEndObject(); }
            w.WriteEndArray();
        }));

        // an instance session: the connection settings are verified by a connection to the instance (the login's default database), and
        // the session holds the credential for the databases opened on it
        app.MapPost(Prefix + "/connect", async (HttpContext ctx) =>
        {
            string server = "", auth = "", login = "", owner = UserOf(ctx) ?? "";
            try
            {
                using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
                var r = doc.RootElement;
                server = Str(r, "server") ?? ""; if (string.IsNullOrWhiteSpace(server)) server = ".";
                auth = Str(r, "auth") ?? "windows";
                // a published Portal connects a server name that a user registers by TCP only: without a protocol the SQL client tries named
                // pipes when TCP fails, a connection over SMB in which Windows presents this process's account to the host named. A service
                // connection is connected as appsettings.json names it
                var dataSource = server;
                if (published && auth != "service")
                {
                    var name = server.Trim();
                    if (name.StartsWith("np:", StringComparison.OrdinalIgnoreCase) || name.StartsWith("lpc:", StringComparison.OrdinalIgnoreCase) || name.StartsWith("admin:", StringComparison.OrdinalIgnoreCase) || name.StartsWith(@"\\"))
                    {
                        Audit(ctx, AuditLog.RequestRefused, "Request refused: the server name names a protocol other than TCP", true, ("instance", server));
                        return Error("this Portal connects by TCP only: the server name must not name another protocol");
                    }
                    dataSource = name.StartsWith("tcp:", StringComparison.OrdinalIgnoreCase) ? name : "tcp:" + name;
                }
                // PoolBlockingPeriod NeverBlock: after a failed connection the next attempt (the user's next Refresh) is a real one, not the cached
                // failure of the pool's blocking period; ConnectRetry: a pooled connection the server has closed is re-established on its next use
                var csb = new SqlConnectionStringBuilder { DataSource = dataSource, TrustServerCertificate = true, Encrypt = SqlConnectionEncryptOption.Optional, ConnectTimeout = 15, ApplicationName = "SqlBLTPortal " + AppVersion, PoolBlockingPeriod = PoolBlockingPeriod.NeverBlock, ConnectRetryCount = 2, ConnectRetryInterval = 2 };
                SqlCredential? cred = null; var asCaller = false; string? remembered = null;
                if (auth == "sql")
                {
                    var user = Str(r, "user") ?? ""; if (user.Length == 0) return Error("the login is required");
                    login = user;
                    // the limit on refused SQL logins (hosted): see RefusedLogins
                    if (hosted && refusedLogins.MinutesLeft(owner) is > 0 and var wait)
                    {
                        Audit(ctx, AuditLog.RequestRefused, "Request refused: the limit on refused SQL logins", true, ("instance", server), ("login", login));
                        return Error("too many SQL logins were refused: the next attempt can be made in " + wait + (wait == 1 ? " minute" : " minutes"), 429);
                    }
                    // "Remember me": the page sends the sealed password it kept in place of the password, or asks for the password it sends to be
                    // sealed for it to keep (the answer carries it once the connection has succeeded)
                    var text = Str(r, "password") ?? ""; var kept = Str(r, "remembered") ?? ""; var seal = false;
                    if (text.Length == 0 && kept.Length > 0)
                    {
                        var opened = settings.RememberMe ? Unseal(kept, server, user, UserOf(ctx)) : null;   // not offered (RememberMe): a remembered password is not taken
                        if (opened is null) return Error("the remembered password cannot be used any more", 400, true);
                        text = opened;
                    }
                    else seal = settings.RememberMe && BoolOf(r, "remember") == true;
                    var pw = new SecureString(); foreach (var ch in text) pw.AppendChar(ch); pw.MakeReadOnly();
                    cred = new SqlCredential(user, pw);   // the password stays a SecureString; the connection string carries no credential
                    if (seal) remembered = Seal(text, server, user, UserOf(ctx));
                }
                else if (auth == "service")
                {
                    // the process identity (the service account), for the instances of appsettings.json only
                    if (!svc.Any(x => x.Server.Equals(server, StringComparison.OrdinalIgnoreCase))) return Error("that instance is not a service connection of this server");
                    csb.IntegratedSecurity = true;
                }
                else if (hosted)
                {
                    if (!impersonate) return Error("Windows authentication is not enabled on this server: register the instance with a SQL login");
                    // a caller who signed in at the identity provider connects as the Active Directory account the identity provider names
                    if (oidc && WindowsAccountOf(ctx) is null)
                    {
                        Audit(ctx, AuditLog.Connect, "Connect", true, ("instance", server), ("authentication", auth), ("result", "refused: the caller's sign-in names no Windows account (" + settings.WindowsAccountClaim + ")"));
                        return Error("your sign-in names no Windows account, so this server cannot connect as you with Windows authentication: register the instance with a SQL login");
                    }
                    asCaller = true; csb.IntegratedSecurity = true; login = WindowsAccountOf(ctx) ?? "";
                }
                else csb.IntegratedSecurity = true;
                var c = new Conn(csb.ConnectionString, cred, asCaller, UserOf(ctx) ?? "", "") { Instance = true };
                await using var cn = await Open(c, ctx);
                c.Server = await ServerName(cn);
                var id = Guid.NewGuid().ToString("N");
                conns[id] = c;
                Audit(ctx, AuditLog.Connect, "Connect", false, ("instance", server), ("server name", c.Server), ("authentication", auth), ("login", login), ("result", "connected"));
                return Json(w => { w.WriteStartObject(); w.WriteString("id", id); w.WriteString("app", AppVersion); w.WriteString("server", c.Server); if (remembered is not null) w.WriteString("remembered", remembered); w.WriteEndObject(); });
            }
            // the server refused the login itself (failed, locked out, password expired or to be changed): the page forgets a remembered password and asks
            catch (Exception ex)
            {
                var refusedLogin = ex is SqlException { Number: 18456 or 18486 or 18487 or 18488 };
                if (refusedLogin && hosted && auth == "sql") refusedLogins.Count(owner);
                Audit(ctx, AuditLog.Connect, "Connect", true, ("instance", server), ("authentication", auth), ("login", login), ("result", "failed: " + Friendly(ex)));
                return Error(Friendly(ex), 400, refusedLogin);
            }
        });

        // a database of an instance session: its own connection (the session's credential, the database as the catalog) and its state
        app.MapPost(Prefix + "/open", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { Instance: true } p) return Error("not connected", 401);
            var database = q["database"].ToString(); if (string.IsNullOrWhiteSpace(database)) return Error("database is required");
            try
            {
                var csb = new SqlConnectionStringBuilder(p.ConnectionString) { InitialCatalog = database };
                var c = new Conn(csb.ConnectionString, p.Credential, p.AsCaller, p.Owner, database) { ParentId = q["id"].ToString() };
                await using var cn = await Open(c, ctx);
                var state = await State(cn, c.Schema, scriptVersion, MinSqlBLT, ctx.RequestAborted);
                c.Server = state.ServerName.Length > 0 ? state.ServerName : p.Server;
                var id = Guid.NewGuid().ToString("N");
                conns[id] = c;
                Audit(ctx, AuditLog.OpenDatabase, "Open database", false, ("server name", c.Server), ("database", database), ("result", "opened"));
                return Json(w => { w.WriteStartObject(); w.WriteString("id", id); w.WriteString("app", AppVersion); w.WriteString("database", database); state.Write(w); w.WriteEndObject(); });
            }
            catch (Exception ex) { Audit(ctx, AuditLog.OpenDatabase, "Open database", true, ("server name", p.Server), ("database", database), ("result", "failed: " + Friendly(ex))); return Error(Friendly(ex)); }
        });

        // the state of an open database read again: the capture's bounds move while SqlBLT collects, and the page's "Last N" follows them
        app.MapGet(Prefix + "/state", async (HttpContext ctx) =>
        {
            if (Get(ctx, ctx.Request.Query["id"]) is not { Instance: false } c) return Error("not connected", 401);
            try
            {
                await using var cn = await Open(c, ctx);
                var state = await State(cn, c.Schema, scriptVersion, MinSqlBLT, ctx.RequestAborted);
                return Json(w => { w.WriteStartObject(); w.WriteString("app", AppVersion); w.WriteString("database", c.Database); state.Write(w); w.WriteEndObject(); });
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        // the databases of the instance, for the Add Database list
        app.MapGet(Prefix + "/databases", async (HttpContext ctx) =>
        {
            if (Get(ctx, ctx.Request.Query["id"]) is not { Instance: true } p) return Error("not connected", 401);
            try
            {
                await using var cn = await Open(p, ctx);
                var list = await Enumerate(cn);
                return Json(w => { w.WriteStartObject(); w.WritePropertyName("databases"); w.WriteStartArray(); foreach (var d in list) { w.WriteStartObject(); w.WriteString("name", d.name); if (d.sqlblt is null) w.WriteNull("sqlblt"); else w.WriteBoolean("sqlblt", d.sqlblt.Value); w.WriteBoolean("access", d.access); w.WriteEndObject(); } w.WriteEndArray(); w.WriteEndObject(); });
            }
            catch (Exception ex) { return Json(w => { w.WriteStartObject(); w.WritePropertyName("databases"); w.WriteStartArray(); w.WriteEndArray(); w.WriteString("error", Friendly(ex)); w.WriteEndObject(); }); }
        });

        app.MapPost(Prefix + "/close", (HttpContext ctx) =>
        {
            var id = ctx.Request.Query["id"].ToString();
            if (Get(ctx, id) is not { Instance: false }) return Error("not connected", 401);
            if (conns.TryRemove(id, out var c)) ClearPool(c);
            return Json(w => { w.WriteStartObject(); w.WriteBoolean("closed", true); w.WriteEndObject(); });
        });

        app.MapPost(Prefix + "/disconnect", (HttpContext ctx) =>
        {
            var id = ctx.Request.Query["id"].ToString();
            if (Get(ctx, id) is not { Instance: true }) return Error("not connected", 401);
            var closed = 0;
            foreach (var kv in conns) if (kv.Value.ParentId == id && conns.TryRemove(kv.Key, out var child)) { ClearPool(child); closed++; }
            if (conns.TryRemove(id, out var c)) ClearPool(c);
            return Json(w => { w.WriteStartObject(); w.WriteBoolean("disconnected", true); w.WriteNumber("closed", closed); w.WriteEndObject(); });
        });

        app.MapGet(Prefix + "/names", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { } c) return Error("not connected", 401);
            try
            {
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_names", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 300 };
                cmd.Parameters.Add("@From", SqlDbType.DateTime).Value = (object?)Dt(q["from"]) ?? DBNull.Value;
                cmd.Parameters.Add("@To", SqlDbType.DateTime).Value = (object?)Dt(q["to"]) ?? DBNull.Value;
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); await WriteResultSets(w, cmd, new[] { "names" }, ctx.RequestAborted); w.WriteEndObject(); }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        app.MapGet(Prefix + "/statement", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { } c) return Error("not connected", 401);
            var sqltextid = Int(q["sqltextid"]); if (sqltextid is null) return Error("sqltextid is required");
            try
            {
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_statement", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 300 };
                cmd.Parameters.Add("@SqlTextId", SqlDbType.Int).Value = sqltextid.Value;
                cmd.Parameters.Add("@From", SqlDbType.DateTime).Value = (object?)Dt(q["from"]) ?? DBNull.Value;
                cmd.Parameters.Add("@To", SqlDbType.DateTime).Value = (object?)Dt(q["to"]) ?? DBNull.Value;
                cmd.Parameters.Add("@Top", SqlDbType.Int).Value = Int(q["top"]) ?? 200;
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); await WriteResultSets(w, cmd, new[] { "statement", "requests" }, ctx.RequestAborted); w.WriteEndObject(); }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        app.MapGet(Prefix + "/request", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { } c) return Error("not connected", 401);
            var requestId = Int(q["requestId"]); if (requestId is null) return Error("requestId is required");
            try
            {
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_request", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 300 };
                cmd.Parameters.Add("@RequestId", SqlDbType.Int).Value = requestId.Value;
                cmd.Parameters.Add("@MaxSamples", SqlDbType.Int).Value = Int(q["maxSamples"]) ?? 2000;
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); await WriteResultSets(w, cmd, new[] { "request", "roles", "samples" }, ctx.RequestAborted); w.WriteEndObject(); }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        app.MapGet(Prefix + "/text", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { } c) return Error("not connected", 401);
            var sqltextid = Int(q["sqltextid"]); if (sqltextid is null) return Error("sqltextid is required");
            try
            {
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_text", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 120 };
                cmd.Parameters.Add("@SqlTextId", SqlDbType.Int).Value = sqltextid.Value;
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); await WriteResultSets(w, cmd, new[] { "text" }, ctx.RequestAborted); w.WriteEndObject(); }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        app.MapGet(Prefix + "/plan", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { } c) return Error("not connected", 401);
            var qplanid = Int(q["qplanid"]); if (qplanid is null) return Error("qplanid is required");
            try
            {
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_plan", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 120 };
                cmd.Parameters.Add("@QPlanId", SqlDbType.Int).Value = qplanid.Value;
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); await WriteResultSets(w, cmd, new[] { "plan" }, ctx.RequestAborted); w.WriteEndObject(); }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        // the metrics band: the body is {from, to, grain: base|minute|hour|day, keys: [{m: metric_id, s: scope_id (-1 = every scope summed)}]}; an
        // empty key list returns the dictionary and the scopes only (SqlBLTPortal.portal_metrics)
        app.MapPost(Prefix + "/metrics", async (HttpContext ctx) =>
        {
            if (Get(ctx, ctx.Request.Query["id"]) is not { } c) return Error("not connected", 401);
            try
            {
                using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
                var r = doc.RootElement;
                var from = Dt(Str(r, "from")); var to = Dt(Str(r, "to"));
                var grain = Str(r, "grain") ?? "minute";
                if (grain is not ("base" or "minute" or "hour" or "day")) return Error("grain must be base, minute, hour or day");
                var tbl = new DataTable(); tbl.Columns.Add("metric_id", typeof(int)); tbl.Columns.Add("scope_id", typeof(int));
                var seen = new HashSet<(int, int)>();
                if (r.TryGetProperty("keys", out var keys) && keys.ValueKind == JsonValueKind.Array)
                    foreach (var k in keys.EnumerateArray()) { var m = IntOf(k, "m"); if (m is null) continue; var s = IntOf(k, "s") ?? -1; if (seen.Add((m.Value, s))) tbl.Rows.Add(m.Value, s); }
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_metrics", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 300 };
                var p = cmd.Parameters;
                p.Add("@From", SqlDbType.DateTime).Value = (object?)from ?? DBNull.Value; p.Add("@To", SqlDbType.DateTime).Value = (object?)to ?? DBNull.Value;
                p.Add("@Grain", SqlDbType.VarChar, 6).Value = grain;
                var tp = p.Add("@Keys", SqlDbType.Structured); tp.TypeName = c.Schema + ".portal_metric_keys"; tp.Value = tbl;
                var sw = Stopwatch.StartNew();
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms))
                {
                    w.WriteStartObject();
                    await WriteResultSets(w, cmd, new[] { "metrics", "scopes", "series" }, ctx.RequestAborted);
                    w.WritePropertyName("meta"); w.WriteStartObject(); w.WriteNumber("query_ms", sw.ElapsedMilliseconds); w.WriteString("grain", grain); w.WriteEndObject();
                    w.WriteEndObject();
                }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        // the report: the body is {from, to, grain, top, measure, aggregate, descending, blt, split: {statement, blt, database, application, host, login, waitType, resourceType},
        // filters: {statements, databases, applications, hosts, logins, waitTypes, resourceTypes: {ids: [..], exclude}, statementText: [{text, op, exclude}]}, hours: {mode, from, to}, weekdays}
        app.MapPost(Prefix + "/report", async (HttpContext ctx) =>
        {
            if (Get(ctx, ctx.Request.Query["id"]) is not { } c) return Error("not connected", 401);
            try
            {
                using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
                var r = doc.RootElement;
                var from = Dt(Str(r, "from")); var to = Dt(Str(r, "to"));
                if (from is null || to is null) return Error("from and to are required");
                if (to is { Millisecond: 0 }) to = to.Value.AddMilliseconds(997);
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_report", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 600 };
                var p = cmd.Parameters;
                p.Add("@From", SqlDbType.DateTime).Value = from.Value; p.Add("@To", SqlDbType.DateTime).Value = to.Value;
                p.Add("@Grain", SqlDbType.VarChar, 6).Value = Str(r, "grain") ?? "hour";
                p.Add("@Top", SqlDbType.Int).Value = IntOf(r, "top") ?? 10;
                p.Add("@Measure", SqlDbType.VarChar, 7).Value = Str(r, "measure") ?? "wait";
                p.Add("@Aggregate", SqlDbType.VarChar, 5).Value = Str(r, "aggregate") ?? "total";
                p.Add("@Descending", SqlDbType.Bit).Value = BoolOf(r, "descending") ?? true;
                p.Add("@BLT", SqlDbType.VarChar, 3).Value = Str(r, "blt") ?? "BTL";
                var split = r.TryGetProperty("split", out var s) ? s : default;
                p.Add("@SplitStatement", SqlDbType.Bit).Value = BoolOf(split, "statement") ?? true;
                p.Add("@SplitBLT", SqlDbType.Bit).Value = BoolOf(split, "blt") ?? true;
                p.Add("@SplitDatabase", SqlDbType.Bit).Value = BoolOf(split, "database") ?? false;
                p.Add("@SplitApplication", SqlDbType.Bit).Value = BoolOf(split, "application") ?? false;
                p.Add("@SplitHost", SqlDbType.Bit).Value = BoolOf(split, "host") ?? false;
                p.Add("@SplitLogin", SqlDbType.Bit).Value = BoolOf(split, "login") ?? false;
                p.Add("@SplitWaitType", SqlDbType.Bit).Value = BoolOf(split, "waitType") ?? false;
                p.Add("@SplitResourceType", SqlDbType.Bit).Value = BoolOf(split, "resourceType") ?? false;
                AddIdLists(p, r, c.Schema, new[] { ("statements", "Statements"), ("databases", "Databases"), ("applications", "Applications"), ("hosts", "Hosts"), ("logins", "Logins"), ("waitTypes", "WaitTypes"), ("resourceTypes", "ResourceTypes") });
                if (AddTextFilters(p, r, c.Schema) is { } badText) return Error(badText);
                var hours = r.TryGetProperty("hours", out var h) ? h : default;
                p.Add("@HoursMode", SqlDbType.VarChar, 7).Value = Str(hours, "mode") ?? "all";
                p.Add("@HourFrom", SqlDbType.Time).Value = (object?)Tm(Str(hours, "from")) ?? DBNull.Value;
                p.Add("@HourTo", SqlDbType.Time).Value = (object?)Tm(Str(hours, "to")) ?? DBNull.Value;
                p.Add("@Weekdays", SqlDbType.TinyInt).Value = (byte)(IntOf(r, "weekdays") ?? 127);
                var sw = Stopwatch.StartNew();
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms))
                {
                    w.WriteStartObject();
                    await WriteResultSets(w, cmd, new[] { "rows", "series", "totals", "missing_indexes", "qplan_attributes" }, ctx.RequestAborted);
                    w.WritePropertyName("meta"); w.WriteStartObject();
                    w.WriteNumber("query_ms", sw.ElapsedMilliseconds); w.WriteString("from", from.Value.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture)); w.WriteString("to", to.Value.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture));
                    w.WriteString("server", c.Server); w.WriteString("database", c.Database); w.WriteString("generated", DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture));
                    w.WriteEndObject();
                    w.WriteEndObject();
                }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        // the warnings of the query optimizer in the plans of the requests captured in a range (SqlBLTPortal.portal_qplan_warnings): each
        // warning with the object it names, and the statements of each
        app.MapGet(Prefix + "/warnings", async (HttpContext ctx) =>
        {
            var q = ctx.Request.Query;
            if (Get(ctx, q["id"]) is not { } c) return Error("not connected", 401);
            try
            {
                var from = Dt(q["from"]); var to = Dt(q["to"]);
                if (from is null || to is null) return Error("from and to are required");
                if (to is { Millisecond: 0 }) to = to.Value.AddMilliseconds(997);
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_qplan_warnings", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 300 };
                cmd.Parameters.Add("@From", SqlDbType.DateTime).Value = from.Value; cmd.Parameters.Add("@To", SqlDbType.DateTime).Value = to.Value;
                cmd.Parameters.Add("@Top", SqlDbType.Int).Value = int.TryParse(q["top"], NumberStyles.Integer, CultureInfo.InvariantCulture, out var top) ? top : 1000;
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); await WriteResultSets(w, cmd, new[] { "warnings", "statements" }, ctx.RequestAborted); w.WriteEndObject(); }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });

        // the Hierarchies report: the body is {from, to, top, filters: {statements, databases, applications, hosts, logins: {ids: [..], exclude}, statementText: [{text, op, exclude}]}} (the filters
        // apply to the top blockers); the result holds the lanes, their segments and the totals of SqlBLTPortal.portal_hierarchies
        app.MapPost(Prefix + "/hierarchies", async (HttpContext ctx) =>
        {
            if (Get(ctx, ctx.Request.Query["id"]) is not { } c) return Error("not connected", 401);
            try
            {
                using var doc = await JsonDocument.ParseAsync(ctx.Request.Body);
                var r = doc.RootElement;
                var from = Dt(Str(r, "from")); var to = Dt(Str(r, "to"));
                if (from is null || to is null) return Error("from and to are required");
                if (to is { Millisecond: 0 }) to = to.Value.AddMilliseconds(997);
                await using var cn = await Open(c, ctx);
                await using var cmd = new SqlCommand(c.Schema + ".portal_hierarchies", cn) { CommandType = CommandType.StoredProcedure, CommandTimeout = 600 };
                var p = cmd.Parameters;
                p.Add("@From", SqlDbType.DateTime).Value = from.Value; p.Add("@To", SqlDbType.DateTime).Value = to.Value;
                p.Add("@Top", SqlDbType.Int).Value = IntOf(r, "top") ?? 10;
                AddIdLists(p, r, c.Schema, new[] { ("statements", "Statements"), ("databases", "Databases"), ("applications", "Applications"), ("hosts", "Hosts"), ("logins", "Logins") });
                if (AddTextFilters(p, r, c.Schema) is { } badText) return Error(badText);
                var sw = Stopwatch.StartNew();
                var ms = new MemoryStream();
                await using (var w = new Utf8JsonWriter(ms))
                {
                    w.WriteStartObject();
                    await WriteResultSets(w, cmd, new[] { "lanes", "segments", "totals", "missing_indexes", "qplan_attributes" }, ctx.RequestAborted);
                    w.WritePropertyName("meta"); w.WriteStartObject();
                    w.WriteNumber("query_ms", sw.ElapsedMilliseconds); w.WriteString("from", from.Value.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture)); w.WriteString("to", to.Value.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture));
                    w.WriteString("server", c.Server); w.WriteString("database", c.Database); w.WriteString("generated", DateTime.Now.ToString("yyyy-MM-ddTHH:mm:ss", CultureInfo.InvariantCulture));
                    w.WriteEndObject();
                    w.WriteEndObject();
                }
                return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
            }
            catch (Exception ex) { return Fail(c, ex); }
        });
    }

    // the authenticated user of a hosted request (null in the direct app, where the process identity is the user): the Windows user
    // name; with OpenID Connect the issuer and the subject of the session, because a display name or an e-mail address is neither
    // certain to be unique nor permanent. A connection belongs to that user, and a remembered password is sealed for that user
    public string? UserOf(HttpContext ctx) => !hosted ? null : oidc ? ctx.User.FindFirst(Published.OwnerClaim)?.Value : ctx.User.Identity?.Name;
    // the name the page shows for that user
    string? NameOf(HttpContext ctx) => !hosted ? null : oidc ? ctx.User.FindFirst(Published.NameClaim)?.Value : ctx.User.Identity?.Name;
    // an entry of the audit log of a published Portal about a request: the user and the client address are added
    public void Audit(HttpContext ctx, int id, string what, bool warning, params (string name, string? value)[] fields)
    {
        if (audit.On) audit.Write(id, what, warning, [("user", Published.AuditUser(ctx.User)), .. fields, ("client address", Published.ClientAddress(ctx, settings))]);
    }
    // "Remember me" for a SQL login: the password, sealed, is given to the browser to keep; the browser sends it back in place of the
    // password and this process keeps nothing. Windows data protection (DPAPI) seals it: in the direct app for the Windows user who runs
    // the app, on a hosted server for that computer. The instance, the login and (hosted) the user of the browser (UserOf) are part of
    // the seal: a sealed password opens here only, and for nothing else
    string Seal(string password, string server, string user, string? owner) =>
        Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(password), SealFor(server, user, owner), hosted ? DataProtectionScope.LocalMachine : DataProtectionScope.CurrentUser));
    string? Unseal(string kept, string server, string user, string? owner)
    {
        try { return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(kept), SealFor(server, user, owner), hosted ? DataProtectionScope.LocalMachine : DataProtectionScope.CurrentUser)); }
        catch { return null; }   // not sealed here, or sealed for another instance, login or user, or damaged
    }
    static byte[] SealFor(string server, string user, string? owner) => Encoding.UTF8.GetBytes("SqlBLTPortal remembered password\n" + server.ToUpperInvariant() + "\n" + user.ToUpperInvariant() + "\n" + (owner ?? "").ToUpperInvariant());
    // the connection of an id, for its owner only when hosted; idle connections are dropped on the way
    Conn? Get(HttpContext ctx, string? id)
    {
        // idle database connections are dropped; an instance session goes when it is idle and no database connection of it remains
        var cut = DateTime.UtcNow.AddMinutes(-IdleMinutes);
        foreach (var kv in conns) if (kv.Value.LastUsed < cut && !(kv.Value.Instance && conns.Values.Any(x => x.ParentId == kv.Key)) && conns.TryRemove(kv.Key, out var old)) ClearPool(old);
        if (string.IsNullOrEmpty(id) || !conns.TryGetValue(id, out var c)) return null;
        if (hosted && !string.Equals(c.Owner, UserOf(ctx), StringComparison.OrdinalIgnoreCase)) return null;
        c.LastUsed = DateTime.UtcNow;
        if (c.ParentId is not null && conns.TryGetValue(c.ParentId, out var p)) p.LastUsed = c.LastUsed;
        return c;
    }
    // the Active Directory account of a caller who signed in at the identity provider (hosted, OpenID Connect, --impersonate): the
    // user principal name the identity provider named in the claim of the setting WindowsAccountClaim; null when it named none
    string? WindowsAccountOf(HttpContext ctx) => oidc && impersonate ? ctx.User.FindFirst(Published.WindowsClaim)?.Value : null;
    // an open SqlConnection of a connection: with the SQL login's credential, or as the process, or impersonating the caller (hosted,
    // --impersonate). With Windows authentication of the callers, the Negotiate or IIS identity is a WindowsIdentity, and Kerberos
    // constrained delegation carries it to the SQL Server. With OpenID Connect the caller has no Windows identity: the identity of
    // the caller's Active Directory account is obtained by its user principal name (WindowsAccounts: Kerberos protocol transition),
    // and constrained delegation carries that to the SQL Server; SQL Server authenticates the account as it does any Windows login
    async Task<SqlConnection> Open(Conn c, HttpContext ctx)
    {
        var cn = c.Credential is null ? new SqlConnection(c.ConnectionString) : new SqlConnection(c.ConnectionString, c.Credential);
        try
        {
            if (c.AsCaller)
            {
                if (ctx.User.Identity is WindowsIdentity wi) await WindowsIdentity.RunImpersonatedAsync(wi.AccessToken, () => cn.OpenAsync(ctx.RequestAborted));
                else if (WindowsAccountOf(ctx) is { } account)
                {
                    WindowsIdentity identity;
                    try { identity = accounts.Get(account); }
                    catch (Exception ex) { throw new WindowsAccountException("Active Directory did not provide the identity of the account " + account + " (" + ex.Message.Trim().TrimEnd('.') + "). The account must exist in the domain of this server, which must be joined to that domain", ex); }
                    // an identity for identification only cannot open anything as the account: Windows gives no more to a process whose
                    // account does not hold the right "Act as part of the operating system"
                    if (identity.ImpersonationLevel is TokenImpersonationLevel.Identification or TokenImpersonationLevel.Anonymous)
                        throw new WindowsAccountException("Windows gave this server the identity of the account " + account + " for identification only, so this server cannot connect as that account" + (accounts.HoldsRight
                            ? ", although the account that runs this server holds the right \"Act as part of the operating system\" on this computer"
                            : ": the account that runs this server needs the right \"Act as part of the operating system\" on this computer (the local system account has it)"), null);
                    try { await WindowsIdentity.RunImpersonatedAsync(identity.AccessToken, () => cn.OpenAsync(ctx.RequestAborted)); }
                    catch (Exception ex) when (ex is not SqlException and not OperationCanceledException)
                    {
                        // Windows refused to let this process act as the account: the error is named, with the level of the identity held
                        throw new WindowsAccountException("this server could not act as the account " + account + " (" + Describe(ex) + "; the identity it holds for the account is of the level " + identity.ImpersonationLevel + ")", ex);
                    }
                }
                else throw new InvalidOperationException("the user's Windows identity is not available to connect as the user");
            }
            else await cn.OpenAsync(ctx.RequestAborted);
            return cn;
        }
        catch { await cn.DisposeAsync(); throw; }
    }
    static async Task<string> ServerName(SqlConnection cn)
    {
        await using var cmd = new SqlCommand("select convert(nvarchar(256), @@servername)", cn);
        return (await cmd.ExecuteScalarAsync()) as string ?? "";
    }
    // the databases of an instance as the login sees them (sys.databases shows a login without VIEW ANY DATABASE only master, tempdb and
    // its own): whether each holds the report procedures (null on Azure SQL Database, where a database cannot look into another) and whether the
    // login can use it
    static async Task<List<(string name, bool? sqlblt, bool access)>> Enumerate(SqlConnection cn)
    {
        var list = new List<(string, bool?, bool)>();
        int edition;
        await using (var cmd = new SqlCommand("select convert(int, serverproperty('EngineEdition'))", cn)) edition = Convert.ToInt32(await cmd.ExecuteScalarAsync());
        var sql = edition == 5
            ? "select name, sqlblt = convert(bit, null), has_access = convert(bit, 1) from sys.databases where name <> N'master' order by name"
            : "select name, sqlblt = convert(bit, case when has_dbaccess(name) = 1 and object_id(quotename(name) + N'.SqlBLTPortal.portal_version', N'P') is not null then 1 else 0 end), has_access = convert(bit, has_dbaccess(name)) from sys.databases where state = 0 order by name";
        await using (var cmd = new SqlCommand(sql, cn)) await using (var r = await cmd.ExecuteReaderAsync()) while (await r.ReadAsync()) list.Add((r.GetString(0), r.IsDBNull(1) ? null : r.GetBoolean(1), !r.IsDBNull(2) && r.GetBoolean(2)));
        return list;
    }
    // an error that is not SQL Server's, as text: its message; where it has none, its kind and number, and the message beneath it
    static string Describe(Exception ex)
    {
        var text = ex.Message.Trim();
        if (text.Length > 0) return text;
        text = ex.GetType().Name + " 0x" + ex.HResult.ToString("X8", CultureInfo.InvariantCulture);
        if (ex.InnerException?.Message.Trim() is { Length: > 0 } inner) text += ": " + inner;
        return text;
    }
    // a SQL Server error as the user should read it: a permission problem names the permissions the login needs
    static string Friendly(Exception ex)
    {
        if (ex is not SqlException se) return Describe(ex);
        var m = Regex.Match(se.Message, @"database ['""]([^'""]+)['""]");
        var db = m.Success ? m.Groups[1].Value : "the database";
        var need = "the login needs, in " + db + ", membership of the database role SqlBLT_Reader (EXECUTE on the SqlBLTPortal schema)";
        return se.Number switch
        {
            // SQL Server gives the same answer for a database that is offline, restoring or recovering and for one the login may not use
            916 or 4060 => db + " cannot be opened: either the database is not available at the moment (offline, restoring or recovering), or the login has no access to it (" + need + ")",
            229 or 230 or 297 => "permission denied in " + db + " (" + se.Message.TrimEnd('.') + "): " + need,
            208 => "the report procedures were not found there (" + se.Message.TrimEnd('.') + "): install SqlBLT in that database, or choose another",
            2812 => "the SqlBLT installed in that database does not provide this report (" + se.Message.TrimEnd('.') + ")",
            // a database whose SqlBLT is earlier than the filters on the text of a statement: its procedures have no such parameter, or the table type is not there
            8145 or 2715 or 349 or 201 when se.Message.Contains("TextFilters", StringComparison.OrdinalIgnoreCase) || se.Message.Contains("portal_text_filters", StringComparison.OrdinalIgnoreCase) => "the SqlBLT installed in that database has no filters on the text of a statement: SqlBLT " + TextFilterSqlBLT + " or later provides them (" + se.Message.TrimEnd('.') + ")",
            // this server connected as the user, and SQL Server received no identity: the account of this server may not pass it on
            18456 when se.Message.Contains("ANONYMOUS LOGON", StringComparison.OrdinalIgnoreCase) => "SQL Server received no identity (" + se.Message.TrimEnd('.') + "): the account that runs this server is not permitted in Active Directory to delegate to that SQL Server. For a user who signs in at an identity provider the delegation must be constrained delegation with \"Use any authentication protocol\", or resource-based constrained delegation",
            _ => se.Message
        };
    }
    // the answer to a failed data request: the error as the user should read it; when the connection itself failed (a severed or
    // unreachable connection rather than an error of the statement), the pooled connections of that database are discarded first, so
    // that the next request, the user's next Refresh, connects afresh
    static IResult Fail(Conn c, Exception ex)
    {
        if (ex is SqlException { Class: >= 20 } or InvalidOperationException or IOException or SocketException) ClearPool(c);
        return Error(Friendly(ex));
    }
    static void ClearPool(Conn c) { try { using var cn = c.Credential is null ? new SqlConnection(c.ConnectionString) : new SqlConnection(c.ConnectionString, c.Credential); SqlConnection.ClearPool(cn); } catch { } }
    // the id-list filters of a request body ({filters: {name: {ids: [..], exclude}}}) as table-valued parameters (SqlBLTPortal.portal_ids), each with its exclude bit
    static void AddIdLists(SqlParameterCollection p, JsonElement r, string schema, (string name, string param)[] lists)
    {
        var filters = r.TryGetProperty("filters", out var f) ? f : default;
        foreach (var (name, param) in lists)
        {
            var tbl = new DataTable(); tbl.Columns.Add("id", typeof(int));
            var exclude = false;
            if (filters.ValueKind == JsonValueKind.Object && filters.TryGetProperty(name, out var fl) && fl.ValueKind == JsonValueKind.Object)
            {
                exclude = BoolOf(fl, "exclude") ?? false;
                if (fl.TryGetProperty("ids", out var ids) && ids.ValueKind == JsonValueKind.Array)
                    foreach (var v in ids.EnumerateArray()) if (v.TryGetInt32(out var i)) tbl.Rows.Add(i);
            }
            var tp = p.Add("@" + param, SqlDbType.Structured); tp.TypeName = schema + ".portal_ids"; tp.Value = tbl;
            p.Add("@" + param + "Exclude", SqlDbType.Bit).Value = exclude;
        }
    }
    // the filters on the text of a statement ({filters: {statementText: [{text, op: starts | contains | ends, exclude}]}}: up to ten, all of which must
    // hold) as the table-valued parameter @TextFilters (SqlBLTPortal.portal_text_filters). A filter without a text is none, and the parameter is passed
    // only when a filter is left, so that a database whose procedures do not have it answers every other request as before. The answer is what is
    // wrong with the list, or null
    static string? AddTextFilters(SqlParameterCollection p, JsonElement r, string schema)
    {
        var filters = r.TryGetProperty("filters", out var f) ? f : default;
        if (filters.ValueKind != JsonValueKind.Object || !filters.TryGetProperty("statementText", out var list) || list.ValueKind == JsonValueKind.Null) return null;
        if (list.ValueKind != JsonValueKind.Array) return "filters.statementText is a list of {text, op, exclude}";
        var tbl = new DataTable(); tbl.Columns.Add("seq", typeof(byte)); tbl.Columns.Add("op", typeof(string)); tbl.Columns.Add("txt", typeof(string)); tbl.Columns.Add("exclude", typeof(bool));
        foreach (var e in list.EnumerateArray())
        {
            var text = Str(e, "text"); var op = (Str(e, "op") ?? "contains").ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(text)) continue;
            if (op is not ("starts" or "contains" or "ends")) return "filters.statementText: op is starts, contains or ends";
            if (text.Length > 200) return "filters.statementText: a text has up to 200 characters";
            if (tbl.Rows.Count == 10) return "filters.statementText takes up to ten filters";
            tbl.Rows.Add((byte)(tbl.Rows.Count + 1), op, text, BoolOf(e, "exclude") ?? false);
        }
        if (tbl.Rows.Count == 0) return null;
        var tp = p.Add("@TextFilters", SqlDbType.Structured); tp.TypeName = schema + ".portal_text_filters"; tp.Value = tbl;
        return null;
    }
    static string? Str(JsonElement e, string name) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() : null;
    static int? IntOf(JsonElement e, string name) => e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number && v.TryGetInt32(out var i) ? i : null;
    // a flag as true/false, or as 1/0, or as the strings "true"/"1" (the page sends booleans; other callers may not)
    static bool? BoolOf(JsonElement e, string name)
    {
        if (e.ValueKind != JsonValueKind.Object || !e.TryGetProperty(name, out var v)) return null;
        return v.ValueKind switch
        {
            JsonValueKind.True => true,
            JsonValueKind.False => false,
            JsonValueKind.Number => v.TryGetDouble(out var d) && d != 0,
            JsonValueKind.String => v.GetString() is "1" or "true" or "True",
            _ => null
        };
    }
    static DateTime? Dt(string? s) => string.IsNullOrWhiteSpace(s) ? null : DateTime.Parse(s, CultureInfo.InvariantCulture);
    static TimeSpan? Tm(string? s) => string.IsNullOrWhiteSpace(s) ? null : TimeSpan.Parse(s.Length == 5 ? s + ":00" : s, CultureInfo.InvariantCulture);
    static int? Int(string? s) => int.TryParse(s, NumberStyles.Integer, CultureInfo.InvariantCulture, out var v) ? v : null;
    public static IResult Json(Action<Utf8JsonWriter> write)
    {
        var ms = new MemoryStream();
        using (var w = new Utf8JsonWriter(ms)) write(w);
        return Results.Bytes(ms.ToArray(), "application/json; charset=utf-8");
    }
    // credential: the login or its password was refused (the page then asks for the password)
    public static IResult Error(string message, int status = 400, bool credential = false)
    {
        var ms = new MemoryStream();
        using (var w = new Utf8JsonWriter(ms)) { w.WriteStartObject(); w.WriteString("error", message); if (credential) w.WriteBoolean("credential", true); w.WriteEndObject(); }
        return Results.Content(Encoding.UTF8.GetString(ms.ToArray()), "application/json", Encoding.UTF8, status);
    }
    // the command's result sets, each as {"cols":[...],"rows":[[...],...]} under the names given (a missing one is skipped)
    static async Task WriteResultSets(Utf8JsonWriter w, SqlCommand cmd, string[] names, CancellationToken ct = default)
    {
        await using var r = await cmd.ExecuteReaderAsync(ct);
        var k = 0;
        do
        {
            if (k >= names.Length) break;
            w.WritePropertyName(names[k++]); w.WriteStartObject();
            var n = r.FieldCount;
            w.WritePropertyName("cols"); w.WriteStartArray();
            for (var i = 0; i < n; i++) w.WriteStringValue(r.GetName(i));
            w.WriteEndArray();
            w.WritePropertyName("rows"); w.WriteStartArray();
            while (await r.ReadAsync(ct))
            {
                w.WriteStartArray();
                for (var i = 0; i < n; i++)
                {
                    if (r.IsDBNull(i)) { w.WriteNullValue(); continue; }
                    switch (r.GetValue(i))
                    {
                        case DateTime d: w.WriteStringValue(d.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture)); break;
                        case TimeSpan t: w.WriteStringValue(t.ToString(@"hh\:mm\:ss", CultureInfo.InvariantCulture)); break;
                        case bool b: w.WriteBooleanValue(b); break;
                        case string s: w.WriteStringValue(s); break;
                        case byte[] bytes: w.WriteStringValue("0x" + Convert.ToHexString(bytes)); break;
                        case int v: w.WriteNumberValue(v); break;
                        case long v: w.WriteNumberValue(v); break;
                        case short v: w.WriteNumberValue(v); break;
                        case byte v: w.WriteNumberValue(v); break;
                        case decimal v: w.WriteNumberValue(v); break;
                        case double v: w.WriteNumberValue(v); break;
                        case float v: w.WriteNumberValue(v); break;
                        case Guid g: w.WriteStringValue(g.ToString()); break;
                        case var o: w.WriteStringValue(Convert.ToString(o, CultureInfo.InvariantCulture)); break;
                    }
                }
                w.WriteEndArray();
            }
            w.WriteEndArray(); w.WriteEndObject();
        } while (await r.NextResultAsync(ct));
    }
    // the capture bounds, the SqlBLT version, the aggregate range and the state of the report procedures of a connected database, read
    // through the report procedures portal_capture and portal_version alone (the application reads no table); nothing without them
    static async Task<State> State(SqlConnection cn, string schema, string scriptVersion, string minSqlBLT, CancellationToken ct = default)
    {
        var s = new State { ScriptVersion = scriptVersion, SqlBLTRequired = minSqlBLT };
        await using (var cmd = new SqlCommand(schema + ".portal_capture", cn) { CommandType = CommandType.StoredProcedure })
        await using (var r = await cmd.ExecuteReaderAsync(ct))
        {
            if (await r.ReadAsync(ct))
            {
                var o = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase); for (var i = 0; i < r.FieldCount; i++) o[r.GetName(i)] = i;
                if (!r.IsDBNull(o["capture_from"])) { s.From = r.GetDateTime(o["capture_from"]); s.To = r.GetDateTime(o["capture_to"]); }
                s.Polls = r.GetInt32(o["polls"]); s.Versions = r.IsDBNull(o["versions"]) ? "" : r.GetString(o["versions"]); s.ServerName = r.GetString(o["server_name"]);
                s.SqlBLTVersion = r.IsDBNull(o["sqlblt_version"]) ? null : r.GetString(o["sqlblt_version"]);
                if (!r.IsDBNull(o["hour_from"])) { s.AggFrom = r.GetDateTime(o["hour_from"]); s.AggTo = r.GetDateTime(o["hour_to"]); }
                s.Requests = r.GetInt32(o["requests"]); if (o.TryGetValue("rows_hour", out var k) && !r.IsDBNull(k)) s.RowsHour = r.GetInt32(k);
                if (o.TryGetValue("aggregated_to", out var ka) && !r.IsDBNull(ka)) s.AggregatedTo = r.GetDateTime(ka);   // the last poll the aggregation job has processed (the TopX report reads the aggregates)
            }
        }
        await using (var cmd = new SqlCommand(schema + ".portal_version", cn) { CommandType = CommandType.StoredProcedure })
        await using (var r = await cmd.ExecuteReaderAsync(ct))
        {
            if (await r.ReadAsync(ct)) { s.HasVersion = true; s.ProcVersion = r.GetString(0); s.Procedures = r.GetInt32(1); s.Aggregation = r.GetInt32(r.FieldCount - 1) == 1; }
        }
        return s;
    }
}

// The Windows identities of the callers who signed in at the identity provider (hosted, OpenID Connect, --impersonate): Kerberos
// protocol transition. The identity of an Active Directory account is obtained from a domain controller by the account's user
// principal name, without its password (S4U2Self, WindowsIdentity(upn)); a connection to SQL Server opened while impersonating it
// is authenticated by Kerberos constrained delegation (S4U2Proxy), for which the account of this process must be trusted in Active
// Directory to delegate to that SQL Server with any authentication protocol, or be named by the account of that SQL Server
// (resource-based constrained delegation). On this computer the account of this process must hold the right "Act as part of the
// operating system": without it Windows gives the identity for identification only. The local system account has the right
// enabled; for another account that holds it Windows leaves it disabled until the process asks, which is done here at the first
// use. An identity is kept for Minutes, so that a request does not log on anew; a change of the account in Active Directory
// (disabled, another group) takes effect when the kept identity has passed. A kept identity that has passed is let go, not
// disposed: a request may still be using it
sealed class WindowsAccounts
{
    const int Minutes = 10;
    readonly ConcurrentDictionary<string, (WindowsIdentity Identity, DateTime Obtained)> kept = new(StringComparer.OrdinalIgnoreCase);
    readonly Lazy<bool> right = new(EnableRight);
    // whether the account of this process holds the right "Act as part of the operating system" (enabled at the first use)
    public bool HoldsRight => right.Value;

    [StructLayout(LayoutKind.Sequential)] struct TokenPrivilege { public uint Count; public uint LuidLow; public int LuidHigh; public uint Attributes; }
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool LookupPrivilegeValueW(string? system, string name, out long luid);
    [DllImport("advapi32.dll", SetLastError = true)] static extern bool AdjustTokenPrivileges(IntPtr token, bool disableAll, ref TokenPrivilege state, uint length, IntPtr previous, IntPtr returned);
    [DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    // enables the right in this process; false when the account of the process does not hold it
    static bool EnableRight()
    {
        const uint AdjustPrivileges = 0x20, Query = 0x8, Enabled = 0x2; const int NotAllAssigned = 1300;
        if (!OpenProcessToken(GetCurrentProcess(), AdjustPrivileges | Query, out var token)) return false;
        try
        {
            if (!LookupPrivilegeValueW(null, "SeTcbPrivilege", out var luid)) return false;
            var state = new TokenPrivilege { Count = 1, LuidLow = (uint)(luid & 0xFFFFFFFF), LuidHigh = (int)(luid >> 32), Attributes = Enabled };
            return AdjustTokenPrivileges(token, false, ref state, 0, IntPtr.Zero, IntPtr.Zero) && Marshal.GetLastWin32Error() != NotAllAssigned;
        }
        finally { CloseHandle(token); }
    }

    public WindowsIdentity Get(string userPrincipalName)
    {
        _ = right.Value;
        var now = DateTime.UtcNow;
        foreach (var kv in kept) if (kv.Value.Obtained < now.AddMinutes(-Minutes)) kept.TryRemove(kv.Key, out _);
        if (kept.TryGetValue(userPrincipalName, out var k)) return k.Identity;
        var identity = new WindowsIdentity(userPrincipalName);   // refused with a SecurityException when the account is not known, or this computer is in no domain
        kept[userPrincipalName] = (identity, now);
        return identity;
    }
}
// Active Directory did not provide the identity of a caller's account, or this server cannot act with the identity it was given
sealed class WindowsAccountException(string message, Exception? inner) : Exception(message, inner);

// a service connection of appsettings.json: a SqlBLT database this server connects to as its own account
sealed record SvcConn(string Name, string Server) { public string Key => "svc:" + Server.ToLowerInvariant(); }
// a connection the page holds by id: the connection string without any credential, the SQL login's credential when there is one,
// whether to connect as the calling user (hosted, --impersonate), the user who opened it (hosted), and when it was last used; an
// instance session (Instance) holds the credential for the database connections opened on it (ParentId = the session's id)
sealed class Conn(string connectionString, SqlCredential? credential, bool asCaller, string owner, string database)
{
    public string ConnectionString { get; } = connectionString;
    public SqlCredential? Credential { get; } = credential;
    public bool AsCaller { get; } = asCaller;
    public string Owner { get; } = owner;
    public string Database { get; } = database;
    public string Schema { get; } = "SqlBLTPortal";   // the schema of the report procedures
    public string Server { get; set; } = "";
    public DateTime LastUsed { get; set; } = DateTime.UtcNow;
    public bool Instance { get; init; }
    public string? ParentId { get; init; }
}
class State
{
    public DateTime? From, To, AggFrom, AggTo, AggregatedTo; public int Polls, Procedures, Requests, RowsHour; public string Versions = "", ServerName = "", ScriptVersion = ""; public string? ProcVersion, SqlBLTVersion; public string SqlBLTRequired = ""; public bool HasVersion, Aggregation;
    public void Write(Utf8JsonWriter w)
    {
        w.WriteString("server", ServerName); w.WriteNumber("polls", Polls); w.WriteString("versions", Versions);
        WriteDt(w, "from", From); WriteDt(w, "to", To);
        w.WriteNumber("procedures", Procedures); if (ProcVersion is null) w.WriteNull("proc_version"); else w.WriteString("proc_version", ProcVersion); w.WriteString("script_version", ScriptVersion);
        if (SqlBLTVersion is null) w.WriteNull("sqlblt_version"); else w.WriteString("sqlblt_version", SqlBLTVersion); w.WriteString("sqlblt_required", SqlBLTRequired);
        w.WriteBoolean("aggregation", Aggregation); WriteDt(w, "agg_from", AggFrom); WriteDt(w, "agg_to", AggTo); WriteDt(w, "aggregated_to", AggregatedTo); w.WriteNumber("requests", Requests); w.WriteNumber("rows_hour", RowsHour);
    }
    static void WriteDt(Utf8JsonWriter w, string name, DateTime? d) { if (d is null) w.WriteNull(name); else w.WriteString(name, d.Value.ToString("yyyy-MM-ddTHH:mm:ss.fff", CultureInfo.InvariantCulture)); }
}
