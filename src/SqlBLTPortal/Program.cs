// SqlBLTPortal 20261130.1.2: the Portal with an API; sign-in at an identity provider (OpenID Connect) is in Published.cs
// One executable that connects to the SqlBLT databases a user registers, runs the report procedures (schema SqlBLTPortal) and serves the
// report page: the SqlBLT reports modelled on the SQLBench Portal v5: TopX, and the Timeline: the swim lanes of the top blockers
// with the detail of a request (its statuses, increments, statements and query plans poll by poll); both with the metrics band
// (the instance's waits, counters, cpu, schedulers, memory, sessions, tempdb and file IO that SqlBLT samples at every poll).
// The page reads through the API (Api.cs: the operations under api/v1/), and so does any program: a script, an AI agent. This file
// holds the modes of the executable, who may call in each, the page, and the registrations of the direct app.
//
//   SqlBLTPortal.exe                        the direct app: listens on http://127.0.0.1:8781 (or a free port) and opens the
//                                                      browser; the user's registrations (SQL Server instances: server, authentication,
//                                                      login name) are kept DPAPI-protected in the user's profile. It answers its own
//                                                      user only: every call of api/ presents the key of the direct app (below)
//   SqlBLTPortal.exe --no-browser           does not open the browser; the address to open, with the key, is written to the console
//   SqlBLTPortal.exe --urls http://0.0.0.0:8781   serves other machines (no TLS: put it behind a reverse proxy, or give
//                                                      Kestrel a certificate in appsettings.json beside the exe); a browser there
//                                                      needs the address with the key
//   SqlBLTPortal.exe --hosted               the service or web server: users authenticate with Windows (Negotiate on Kestrel);
//                                                      registrations are kept in each user's browser; a connection belongs to the user
//                                                      who opened it; nothing is written to disk. A program is authenticated in the same
//                                                      way, as the Windows account it runs under
//   SqlBLTPortal.exe --hosted --iis         under IIS: the ASP.NET Core Module (web.config beside the exe, hostingModel outofprocess)
//                                                      starts the executable as a separate process, forwards every request to it and,
//                                                      from the site's Windows Authentication, each user's Windows identity
//   SqlBLTPortal.exe --hosted --impersonate  Windows registrations connect as the authenticated user (Kerberos constrained
//                                                      delegation from the service account to the SQL Servers); without it they are refused
//   appsettings.json beside the exe                    "ServiceConnections": SQL Server instances the server connects to as its own account,
//                                                      the service account, listed in every user's menu (no credential of the user is
//                                                      involved; the list is the allow-list); "AllowedGroup": a Windows group the hosted
//                                                      users must belong to
//                                                      "OpenIdConnect" (with --hosted): the users sign in at the customer's identity provider
//                                                      in place of Windows authentication: Authority, ClientId, ClientCertificate (a thumbprint)
//                                                      or ClientSecret (encrypted by --encrypt-client-secret), AllowedClaim {type, values},
//                                                      Scopes, DisplayNameClaim, SessionHours; Audience: with it a program calls the API with
//                                                      an access token of that identity provider (Authorization: Bearer) whose audience it is;
//                                                      WindowsAccountClaim (with --impersonate): the claim that carries each user's Active
//                                                      Directory user principal name: Windows registrations then connect as that account,
//                                                      whose identity the Portal obtains without a password (Kerberos protocol transition).
//                                                      "PublicAddress": the HTTPS address users open (a Portal with it, or with OpenIdConnect,
//                                                      is published); "RememberMe"; "ReverseProxies"
//   The executable runs as a Windows service when started by the Service Control Manager:
//   sc.exe create SqlBLTReport binPath= "D:\SqlBLT\SqlBLTPortal.exe --hosted --urls http://0.0.0.0:8781" obj= DOMAIN\svc$
//
// Addresses outside the API
//   GET  /                        the page (embedded SqlBLTPortal-page.html); hosted with OpenID Connect and without a session:
//                                 302 to the identity provider, and every api/ call 401 "not signed in"
//   POST signout                  hosted with OpenID Connect: closes the user's connections, ends the session and answers with the
//                                 address the page then opens
//   GET  /signed-out, /sign-in-not-completed, /account-not-allowed   hosted with OpenID Connect: the pages served without a session
//   GET  api/registrations        the direct app: the user's registrations, a JSON array, from the DPAPI-protected file
//                                 %APPDATA%\SQLBench\SqlBLTPortal\registrations.dat (hosted: 404, the browser keeps them)
//   PUT  api/registrations        the direct app: replaces them (an array of objects; one with a password property is refused)
//
// The key of the direct app. The listener of the direct app is on the loopback address, which every user and process of the computer
// can reach, so the app must tell its own user from any other caller. It creates a key once for the Windows user who runs it
// (%APPDATA%\SQLBench\SqlBLTPortal\apikey.dat, DPAPI-protected like the registrations) and requires it on every call of api/ as
// Authorization: Bearer <key>. The page receives the key in the address the app opens the browser on (#key=..., which a browser
// sends to no server), keeps it in the browser's storage for that address and removes it from the address; the user sees no
// difference. A program of the same user is given the key by the user, who copies it from the page (the API window). While the app
// listens on the loopback address only, a request whose Host header names another host is refused as well: a page of another site
// that reached the app under a host name of its own would carry that name.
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
using static Api;

const int DefaultPort = 8781;

if (args.Contains("--help") || args.Contains("-?") || args.Contains("/?"))
{
    Console.WriteLine($"SqlBLTPortal {AppVersion}\n  --urls http://host:port   listen address (default http://127.0.0.1:{DefaultPort}, or a free port when that is taken)\n  --no-browser              do not open the browser\n  --hosted                  the service or web server: Windows authentication of the users (Negotiate), registrations in the browser\n  --hosted --iis            the same under IIS: started out of process by the ASP.NET Core Module (web.config beside the exe), the site's Windows Authentication\n  --hosted --impersonate    Windows registrations connect as the authenticated user (Kerberos constrained delegation); with OpenIdConnect, as the Active Directory account named by the claim of OpenIdConnect:WindowsAccountClaim\n  appsettings.json          beside the exe: \"ServiceConnections\" [{{name, server}}], connected as the service account; \"AllowedGroup\"; \"OpenIdConnect\" {{Authority, ClientId, ClientCertificate or ClientSecret, AllowedClaim}}: the users sign in at the identity provider; \"PublicAddress\": the HTTPS address users open\n  --encrypt-client-secret   reads a client secret from the console and prints it encrypted, for OpenIdConnect:ClientSecret\n  The API                   api/v1/: the operations that the page and any program read through; api/v1/openapi.json describes them\n                            the direct app requires its key on every call (Authorization: Bearer): it opens the browser with the key,\n                            and with --no-browser it writes the address with the key to the console\n                            hosted with OpenIdConnect, a program presents an access token whose audience is OpenIdConnect:Audience");
    return 0;
}
// the client secret of an identity provider that issues only secrets: read from the console without echo, printed encrypted with
// Windows data protection for this computer, to be placed in appsettings.json as OpenIdConnect:ClientSecret
if (args.Contains("--encrypt-client-secret", StringComparer.OrdinalIgnoreCase))
{
    var typed = new StringBuilder();
    Console.Error.Write("Client secret: ");
    // piped in: the first line, read as UTF-8. A byte order mark is not part of the secret: Windows PowerShell writes one in front
    // of the text it pipes to a program, and a secret encrypted with it would be refused by the identity provider
    if (Console.IsInputRedirected) { using var piped = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false), true); typed.Append((piped.ReadLine() ?? "").TrimStart('﻿')); }
    else for (;;)
    {
        var k = Console.ReadKey(true);
        if (k.Key == ConsoleKey.Enter) break;
        if (k.Key == ConsoleKey.Backspace) { if (typed.Length > 0) typed.Length--; }
        else if (k.KeyChar != '\0') typed.Append(k.KeyChar);
    }
    Console.Error.WriteLine();
    if (typed.Length == 0) { Console.Error.WriteLine("no secret was entered"); return 2; }
    Console.WriteLine(Secret.Encrypt(typed.ToString()));
    return 0;
}
// the app's own switches take no value; they are kept out of the arguments the host reads as configuration, where a switch
// without "=" would take the next argument (such as --urls) as its value
var flags = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "--hosted", "--impersonate", "--iis", "--no-browser" };
var hosted = args.Contains("--hosted", StringComparer.OrdinalIgnoreCase);
var impersonate = hosted && args.Contains("--impersonate", StringComparer.OrdinalIgnoreCase);
// SqlClient's native SNI library is extracted from the single-file bundle into the process user's temp folder, which the user a request
// impersonates cannot read: it is loaded now, by the process identity, before any request connects as a user
if (impersonate && !NativeLibrary.TryLoad("Microsoft.Data.SqlClient.SNI.dll", typeof(SqlConnection).Assembly, DllImportSearchPath.AssemblyDirectory | DllImportSearchPath.SafeDirectories, out _))
    try { using var probe = new SqlConnection("Data Source=127.0.0.1,1;Connect Timeout=1;Encrypt=false"); probe.Open(); } catch { }   // SqlClient's own load of it
var iis = hosted && args.Contains("--iis", StringComparer.OrdinalIgnoreCase);
if (iis && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("ASPNETCORE_PORT"))) { Console.Error.WriteLine("--iis: the executable is started by the ASP.NET Core Module of IIS through the web.config beside it; it was started directly"); return 2; }
var service = WindowsServiceHelpers.IsWindowsService();
var noBrowser = args.Contains("--no-browser", StringComparer.OrdinalIgnoreCase) || hosted || service;
var hostArgs = args.Where(a => !flags.Contains(a)).ToArray();
var page = Resource("page.html");
// the direct app's registrations: a DPAPI-protected (current user) file in the user's profile; the entropy binds it to this app
var regPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "SQLBench", "SqlBLTPortal", "registrations.dat");
var regEntropy = Encoding.UTF8.GetBytes("SqlBLTPortal registrations");
var regLock = new SemaphoreSlim(1, 1);
// the key of the direct app: created once for the Windows user who runs the app and kept beside the registrations, protected in
// the same way; every call of api/ presents it. The page learns from the mark in its head that the direct app serves it
var key = hosted ? null : DirectKey(Path.Combine(Path.GetDirectoryName(regPath)!, "apikey.dat"));
if (!hosted) page = page.Replace("<meta name=\"sqlblt-mode\" content=\"\">", "<meta name=\"sqlblt-mode\" content=\"direct\">");

var builder = WebApplication.CreateBuilder(new WebApplicationOptions { Args = hostArgs, ContentRootPath = AppContext.BaseDirectory });
// appsettings.json beside the exe: the service connections (SQL Server instances this server connects to as its own account, listed
// for every user; the list is the allow-list of what the service account will connect to) and the Windows group the hosted users must belong to
var svc = builder.Configuration.GetSection("ServiceConnections").GetChildren().Select(c => new SvcConn(c["name"] ?? "", c["server"] ?? "")).Where(c => c.Server.Length > 0).ToArray();
var allowedGroup = builder.Configuration["AllowedGroup"];
// a published Portal (Published.cs): its settings are read and checked before anything listens, and the audit log is written first;
// a wrong setting, or an audit log that cannot be written, stops the start with a message that names it
var refusal = PortalSettings.Read(builder.Configuration, hosted, impersonate, out var settings);
if (refusal is null && settings.Published) refusal = AuditLog.Check("SqlBLTPortal " + AppVersion + " started: " + (settings.OpenIdConnect ? "the users sign in at " + settings.Authority : "Windows authentication") + ", published as " + settings.PublicAddress);
if (refusal is not null) { Console.Error.WriteLine("SqlBLTPortal " + AppVersion + " does not start: " + refusal); return 2; }
bool oidc = settings.OpenIdConnect, published = settings.Published;
var audit = new AuditLog(published);
var refusedLogins = new RefusedLogins();
var sessions = new SessionStore(t => audit.Write(AuditLog.SessionEnded, "Session ended: its lifetime has passed", false, ("user", Published.AuditUser(t.Principal))));
// the API (Api.cs): the operations under api/v1/ and the connections they hold
var api = new Api(hosted, impersonate, iis, service, svc, allowedGroup, settings, audit, refusedLogins, ResourceBytes("openapi.json"));
var running = new RunningRequests();
builder.WebHost.ConfigureKestrel(o => o.AddServerHeader = false);
builder.Host.UseWindowsService();
builder.Logging.SetMinimumLevel(LogLevel.Warning);
if (!iis && !hostArgs.Any(a => a.StartsWith("--urls", StringComparison.OrdinalIgnoreCase)))
    builder.WebHost.UseUrls("http://127.0.0.1:" + (PortFree(DefaultPort) ? DefaultPort : 0));
if (hosted)
{
    // every request, the page included, needs an authenticated Windows user: Kerberos or NTLM through the browser; under IIS the
    // identity is the one the ASP.NET Core Module forwards with each request (the Windows scheme of the IIS integration)
    // with the section OpenIdConnect the users sign in at the identity provider instead: the session of a signed-in user is then the
    // authentication of every request, and AllowedClaim, evaluated at sign-in, takes the place of the group
    if (oidc) Published.AddOpenIdConnect(builder, settings, audit, sessions);
    else if (iis) builder.Services.AddAuthentication(IISDefaults.AuthenticationScheme);
    else builder.Services.AddAuthentication(NegotiateDefaults.AuthenticationScheme).AddNegotiate();
    var policy = new AuthorizationPolicyBuilder().RequireAuthenticatedUser();
    if (!string.IsNullOrWhiteSpace(allowedGroup)) policy.RequireRole(allowedGroup);   // a Windows group: the principal's IsInRole
    builder.Services.AddAuthorizationBuilder().SetFallbackPolicy(policy.Build());
}
var app = builder.Build();
// Every response carries the protection headers. The content security policy allows the page's one script by its SHA-256 hash and
// nothing loaded from another address, and forbids framing by any site. A published Portal answers under its public address
// only: the scheme and the host of every request are those of PublicAddress, never those of the request's Host header
var csp = "default-src 'none'; script-src " + Published.ScriptHash(Published.PageScript(page)) + " " + Published.ScriptHash(FixedPages.ThemeScript) + "; style-src 'unsafe-inline'; img-src data:; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'";
var publicHost = published ? new HostString(new Uri(settings.PublicAddress!).Authority) : default;
app.Use((ctx, next) =>
{
    var h = ctx.Response.Headers;
    h["Content-Security-Policy"] = csp; h["X-Content-Type-Options"] = "nosniff"; h["Referrer-Policy"] = "no-referrer"; h["Cross-Origin-Resource-Policy"] = "same-origin"; h["Cache-Control"] = "no-store";
    if (published) { h["Strict-Transport-Security"] = "max-age=31536000"; ctx.Request.Scheme = "https"; ctx.Request.Host = publicHost; }
    return next();
});
// The direct app answers its own user only: every call of api/ presents the key of the direct app, and while the app listens on
// the loopback address only, a request whose Host header names another host is refused. The page and the description of the API
// hold nothing of the user and are served without the key
if (!hosted)
{
    var keyBytes = Encoding.ASCII.GetBytes(key!);
    bool? loopbackOnly = null;
    app.Use(async (ctx, next) =>
    {
        loopbackOnly ??= (app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()?.Addresses ?? []).All(a => IsLoopbackName(BindingAddress.Parse(a).Host));
        if (loopbackOnly == true && !IsLoopbackName(ctx.Request.Host.Host))
        {
            ctx.Response.StatusCode = 403; ctx.Response.ContentType = "application/json";
            await ctx.Response.WriteAsync("{\"error\":\"the request was refused: its Host is not the address of this SqlBLT Portal\"}");
            return;
        }
        if (ctx.Request.Path.StartsWithSegments("/api") && !ctx.Request.Path.Equals(Prefix + "/openapi.json", StringComparison.OrdinalIgnoreCase))
        {
            var given = ctx.Request.Headers.Authorization.ToString();
            given = given.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase) ? given[7..].Trim() : "";
            if (!CryptographicOperations.FixedTimeEquals(Encoding.UTF8.GetBytes(given), keyBytes))
            {
                ctx.Response.StatusCode = 401; ctx.Response.ContentType = "application/json"; ctx.Response.Headers.WWWAuthenticate = "Bearer";
                await ctx.Response.WriteAsync("{\"error\":\"the key of this SqlBLT Portal is required\",\"key\":true}");
                return;
            }
        }
        await next();
    });
}
// OpenID Connect: when the identity provider does not answer as the page is asked for (its discovery document or its keys cannot
// be read), the user gets the page "Sign-in not completed" and the audit log the cause
if (oidc) app.Use(async (ctx, next) =>
{
    try { await next(); }
    catch (Exception ex) when (!ctx.Response.HasStarted && ctx.Request.Path == "/")
    {
        api.Audit(ctx, AuditLog.SignInRefused, "Sign-in not completed", true, ("cause", ex.GetBaseException().Message));
        ctx.Response.Redirect("/sign-in-not-completed");
    }
});
if (hosted) app.UseAuthentication();
// a published Portal accepts no change that another site initiated: a request that is not a GET must carry the Origin of
// PublicAddress, as the page's own calls do. With the SameSite=Lax cookie and the GET return from the identity provider, the
// Portal then accepts no state-changing request that another site initiated. A request that presents an access token is
// authenticated by that token alone, never by the cookie, and a browser sends no token by itself: the rule does not apply to it
if (published) app.Use(async (ctx, next) =>
{
    string method = ctx.Request.Method, origin = ctx.Request.Headers.Origin.ToString();
    if (!HttpMethods.IsGet(method) && !HttpMethods.IsHead(method) && !HttpMethods.IsOptions(method) && !(oidc && Published.IsBearer(ctx.Request)) && !string.Equals(origin, settings.PublicAddress, StringComparison.OrdinalIgnoreCase))
    {
        api.Audit(ctx, AuditLog.RequestRefused, "Request refused: its Origin is not the address of this Portal", true, ("request", method + " " + ctx.Request.Path), ("origin", origin.Length > 0 ? origin : "(none)"));
        ctx.Response.StatusCode = 403; ctx.Response.ContentType = "application/json";
        await ctx.Response.WriteAsync("{\"error\":\"the request was refused: it did not come from the page of this Portal\"}");
        return;
    }
    await next();
});
if (hosted) app.UseAuthorization();
// a program that presents an access token has at most RunningRequests.Max requests running at a time: a report procedure runs on
// the instance that SqlBLT monitors, and a program can send requests faster than a user. A request above the limit is answered 429
if (oidc) app.Use(async (ctx, next) =>
{
    if (!Published.IsBearer(ctx.Request) || api.UserOf(ctx) is not { Length: > 0 } caller) { await next(); return; }
    if (!running.Enter(caller, out var report))
    {
        if (report) api.Audit(ctx, AuditLog.RequestRefused, "Request refused: the limit on the running requests of a program", true, ("request", ctx.Request.Method + " " + ctx.Request.Path), ("limit", RunningRequests.Max.ToString(CultureInfo.InvariantCulture)));
        ctx.Response.StatusCode = 429; ctx.Response.ContentType = "application/json";
        await ctx.Response.WriteAsync("{\"error\":\"too many requests of this caller are running: at most " + RunningRequests.Max.ToString(CultureInfo.InvariantCulture) + " at a time\"}");
        return;
    }
    try { await next(); } finally { running.Leave(caller); }
});
if (oidc)
{
    // the three pages served without a session
    var logo = Regex.Match(page, "<img id=\"logo\" src=\"(data:[^\"]+)\"").Groups[1].Value;
    app.MapGet("/signed-out", () => Results.Content(FixedPages.Html(logo, "You have signed out of SqlBLT Portal.", "Sign in", "/"), "text/html; charset=utf-8")).AllowAnonymous();
    app.MapGet("/sign-in-not-completed", () => Results.Content(FixedPages.Html(logo, "Sign-in was not completed.", "Try again", "/"), "text/html; charset=utf-8")).AllowAnonymous();
    app.MapGet("/account-not-allowed", () => Results.Content(FixedPages.Html(logo, "This account is not allowed to use SqlBLT Portal.", "Sign in with another account", "/?prompt=select_account"), "text/html; charset=utf-8")).AllowAnonymous();
    // sign-out: every connection the user holds is closed and its pooled connections are cleared; the session is removed, so that a
    // copy of the cookie is worthless; the answer is the address the page then opens: the identity provider's end-session address
    // where it publishes one (it returns the browser to the signed-out page), else the signed-out page
    app.MapPost("/signout", async (HttpContext ctx, IOptionsMonitor<OpenIdConnectOptions> options) =>
    {
        string owner = api.UserOf(ctx) ?? "", who = Published.AuditUser(ctx.User); var closed = api.CloseConnections(owner);
        var address = "/signed-out";
        try
        {
            var configuration = await options.Get(OpenIdConnectDefaults.AuthenticationScheme).ConfigurationManager!.GetConfigurationAsync(ctx.RequestAborted);
            if (!string.IsNullOrEmpty(configuration.EndSessionEndpoint))
                address = new OpenIdConnectMessage { IssuerAddress = configuration.EndSessionEndpoint, IdTokenHint = await ctx.GetTokenAsync("id_token"), PostLogoutRedirectUri = settings.PublicAddress + "/signout-callback-oidc", EnableTelemetryParameters = false }.CreateLogoutRequestUrl();
        }
        catch { }   // the identity provider does not answer: the session ends here all the same
        await ctx.SignOutAsync(CookieAuthenticationDefaults.AuthenticationScheme);
        audit.Write(AuditLog.SignOut, "Sign-out", false, ("user", who), ("connections closed", closed.ToString(CultureInfo.InvariantCulture)), ("client address", Published.ClientAddress(ctx, settings)));
        return Json(w => { w.WriteStartObject(); w.WriteString("address", address); w.WriteEndObject(); });
    });
}

app.MapGet("/", () => Results.Content(page, "text/html; charset=utf-8"));
api.Map(app);

// the registrations of the direct app: not part of the API; the page alone keeps the user's registrations with them

app.MapGet("/api/registrations", async () =>
{
    if (hosted) return Error("the hosted server keeps no registrations: they are kept in the browser", 404);
    try
    {
        await regLock.WaitAsync();
        try
        {
            if (!File.Exists(regPath)) return Results.Content("[]", "application/json; charset=utf-8");
            var json = ProtectedData.Unprotect(await File.ReadAllBytesAsync(regPath), regEntropy, DataProtectionScope.CurrentUser);
            return Results.Bytes(json, "application/json; charset=utf-8");
        }
        finally { regLock.Release(); }
    }
    catch (Exception ex) { return Error("the registrations could not be read: " + ex.Message); }
});
app.MapPut("/api/registrations", async (HttpContext ctx) =>
{
    if (hosted) return Error("the hosted server keeps no registrations: they are kept in the browser", 404);
    try
    {
        using var body = new MemoryStream(); await ctx.Request.Body.CopyToAsync(body); var bytes = body.ToArray();
        int count;
        using (var doc = JsonDocument.Parse(bytes))
        {
            if (doc.RootElement.ValueKind != JsonValueKind.Array) return Error("a JSON array of registrations is expected");
            count = doc.RootElement.GetArrayLength();
            foreach (var e in doc.RootElement.EnumerateArray())
            {
                if (e.ValueKind != JsonValueKind.Object) return Error("a registration must be an object");
                foreach (var p in e.EnumerateObject()) if (p.Name.Contains("password", StringComparison.OrdinalIgnoreCase)) return Error("a registration cannot hold a password");
            }
        }
        var blob = ProtectedData.Protect(bytes, regEntropy, DataProtectionScope.CurrentUser);
        await regLock.WaitAsync();
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(regPath)!);
            var tmp = regPath + ".tmp"; await File.WriteAllBytesAsync(tmp, blob); File.Move(tmp, regPath, true);
        }
        finally { regLock.Release(); }
        return Json(w => { w.WriteStartObject(); w.WriteNumber("count", count); w.WriteString("path", regPath); w.WriteEndObject(); });
    }
    catch (Exception ex) { return Error("the registrations could not be saved: " + ex.Message); }
});

app.Lifetime.ApplicationStarted.Register(() =>
{
    var url = app.Services.GetRequiredService<IServer>().Features.Get<IServerAddressesFeature>()?.Addresses.FirstOrDefault() ?? "http://127.0.0.1:" + DefaultPort;
    url = url.Replace("0.0.0.0", "localhost").Replace("[::]", "localhost");
    var mode = (hosted ? (iis ? "hosted under IIS" : "hosted") + (oidc ? ", the users sign in at " + settings.Authority : "") + (published ? ", published as " + settings.PublicAddress : "") + (impersonate ? ", Windows registrations connect as the user" : ", SQL logins only") + (string.IsNullOrWhiteSpace(allowedGroup) ? "" : ", users of " + allowedGroup) : "the direct app, registrations in " + regPath) + (svc.Length > 0 ? $", {svc.Length} service connection(s)" : "");
    // the direct app: the page takes the key from the address the browser is opened on. The address with the key is written to the
    // console only when the app does not open the browser itself (--no-browser): the user then opens it
    var open = key is null ? url : url.TrimEnd('/') + "/#key=" + key;
    Console.WriteLine($"SqlBLTPortal {AppVersion} (procedures {scriptVersion}, SqlBLT {MinSqlBLT} or later)  {(noBrowser ? open : url)}   {mode}   Ctrl+C stops");
    if (!noBrowser) try { Process.Start(new ProcessStartInfo(open) { UseShellExecute = true }); } catch (Exception ex) { Console.WriteLine("the browser did not open: " + ex.Message + "; open " + open); }
});
app.Run();
return 0;

// ---- helpers
static string Resource(string name)
{
    using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name) ?? throw new InvalidOperationException("embedded resource missing: " + name);
    using var r = new StreamReader(s, Encoding.UTF8);
    return r.ReadToEnd();
}
static byte[] ResourceBytes(string name)
{
    using var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name) ?? throw new InvalidOperationException("embedded resource missing: " + name);
    using var m = new MemoryStream(); s.CopyTo(m);
    return m.ToArray();
}
static bool PortFree(int port) { try { var l = new TcpListener(IPAddress.Loopback, port); l.Start(); l.Stop(); return true; } catch { return false; } }
// a host name of the loopback address: localhost, 127.0.0.1 (any address of 127.0.0.0/8) or [::1]
static bool IsLoopbackName(string host) => host.Equals("localhost", StringComparison.OrdinalIgnoreCase) || (IPAddress.TryParse(host.Trim('[', ']'), out var ip) && IPAddress.IsLoopback(ip));
// the key of the direct app: 32 random bytes as 43 characters, kept for the Windows user in a file that Windows data protection
// (DPAPI, current user) protects, as the registrations are. Read when the file holds one, created otherwise; when the file cannot
// be written the key lasts for this run
static string DirectKey(string path)
{
    var entropy = Encoding.UTF8.GetBytes("SqlBLTPortal key of the direct app");
    for (var attempt = 0; attempt < 2; attempt++)
    {
        try
        {
            if (File.Exists(path))
            {
                var kept = Encoding.ASCII.GetString(ProtectedData.Unprotect(File.ReadAllBytes(path), entropy, DataProtectionScope.CurrentUser));
                if (kept.Length == 43 && kept.All(ch => char.IsAsciiLetterOrDigit(ch) || ch is '-' or '_')) return kept;
                File.Delete(path);   // not a key of this application: replaced
            }
        }
        catch { }
        var created = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32)).TrimEnd('=').Replace('+', '-').Replace('/', '_');
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            // CreateNew: when another start of the app wrote the file in the meantime, that key is read in the second attempt
            using (var f = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None)) { var blob = ProtectedData.Protect(Encoding.ASCII.GetBytes(created), entropy, DataProtectionScope.CurrentUser); f.Write(blob, 0, blob.Length); }
            return created;
        }
        catch (IOException) when (attempt == 0 && File.Exists(path)) { }
        catch { return created; }
    }
    return Convert.ToBase64String(RandomNumberGenerator.GetBytes(32)).TrimEnd('=').Replace('+', '-').Replace('/', '_');
}
// the script's batches: a line that is exactly GO (any case) ends one
static IEnumerable<string> Batches(string script)
{
    var sb = new StringBuilder();
    foreach (var line in script.Split('\n'))
    {
        if (line.Trim().Equals("go", StringComparison.OrdinalIgnoreCase)) { if (sb.ToString().Trim().Length > 0) yield return sb.ToString(); sb.Clear(); }
        else sb.Append(line).Append('\n');
    }
    if (sb.ToString().Trim().Length > 0) yield return sb.ToString();
}
