// SqlBLTPortal 20261130.1.2
// The published Portal: the settings of appsettings.json and their checks at start, sign-in at the customer's identity provider
// (OpenID Connect, authorisation code flow with PKCE, the Portal a confidential client), the sessions held in memory, the audit
// log, the limit on refused SQL logins and the three pages served without a session.
// The settings are described in the SqlBLT Deployment Guide (docs\), section 11.
// For the API: a program presents an access token of the same identity provider in
// the Authorization header (Bearer). The token is validated as the ID token of a sign-in is (signature against the signing keys the
// identity provider publishes, issuer, lifetime) and against the audience named in OpenIdConnect:Audience; AllowedClaim then
// decides, as for a user. Such a request is authenticated by the token alone: the session cookie is not looked at. A program has
// at most RunningRequests.Max requests running at a time.
// Impersonation for a caller who signed in at the identity provider: with --impersonate the setting OpenIdConnect:WindowsAccountClaim
// names the claim that carries the user principal name of the caller's Active Directory account; it is kept with the session or the
// caller, and a Windows registration connects as that account (Api.cs, WindowsAccounts: Kerberos protocol transition).
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Globalization;
using System.Net;
using System.Security.Claims;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.AspNetCore.DataProtection;
using Microsoft.IdentityModel.JsonWebTokens;
using Microsoft.IdentityModel.Protocols.OpenIdConnect;
using Microsoft.IdentityModel.Tokens;

// The settings of a published Portal, read from appsettings.json and checked before anything listens
sealed class PortalSettings
{
    public string? PublicAddress { get; private set; }        // https://host[:port]: the address users open
    public bool OpenIdConnect { get; private set; }           // the section OpenIdConnect is present: users sign in at the identity provider
    public string Authority { get; private set; } = "";
    public string ClientId { get; private set; } = "";
    public X509Certificate2? ClientCertificate { get; private set; }
    public string? ClientSecret { get; private set; }
    public string AllowedClaimType { get; private set; } = "";
    public string[] AllowedClaimValues { get; private set; } = [];
    public string[] Scopes { get; private set; } = [];
    public string? DisplayNameClaim { get; private set; }
    public string? Audience { get; private set; }             // the audience of the access tokens a program may present; without it no access token is accepted
    public string? WindowsAccountClaim { get; private set; }  // with --impersonate: the claim that carries the user principal name of the caller's Active Directory account
    public double SessionHours { get; private set; } = 8;
    public bool RememberMe { get; private set; } = true;      // whether the Connect form offers Remember me
    public HashSet<IPAddress> ReverseProxies { get; } = [];
    public bool Published { get; private set; }               // OpenID Connect, or Windows authentication with PublicAddress set

    // null, or why the executable does not start: the message names the setting
    public static string? Read(IConfiguration c, bool hosted, bool impersonate, out PortalSettings s)
    {
        s = new PortalSettings();
        var oidc = c.GetSection("OpenIdConnect");
        s.OpenIdConnect = oidc.Exists();
        if (s.OpenIdConnect && !hosted) return "the section OpenIdConnect of appsettings.json needs the switch --hosted";
        if (!hosted) return null;
        var address = c["PublicAddress"];
        if (string.IsNullOrWhiteSpace(address)) { if (s.OpenIdConnect) return "PublicAddress is required with the section OpenIdConnect: the HTTPS address that users open"; }
        else
        {
            if (!Uri.TryCreate(address.Trim(), UriKind.Absolute, out var u) || u.Scheme != Uri.UriSchemeHttps || u.AbsolutePath != "/" || u.Query.Length > 0 || u.Fragment.Length > 0 || u.UserInfo.Length > 0)
                return "PublicAddress must begin with https and name the host only, with no path";
            s.PublicAddress = u.GetLeftPart(UriPartial.Authority);
        }
        s.Published = s.OpenIdConnect || s.PublicAddress is not null;
        s.RememberMe = !s.Published || string.Equals(c["RememberMe"], "true", StringComparison.OrdinalIgnoreCase);
        foreach (var x in c.GetSection("ReverseProxies").GetChildren())
        {
            if (!IPAddress.TryParse(x.Value, out var ip)) return "ReverseProxies: " + x.Value + " is not an IP address";
            s.ReverseProxies.Add(ip);
        }
        if (!s.OpenIdConnect) return null;

        if (!string.IsNullOrWhiteSpace(c["AllowedGroup"])) return "AllowedGroup cannot be used with the section OpenIdConnect: a Windows group cannot be evaluated for a user who signs in at the identity provider. Use OpenIdConnect:AllowedClaim";
        s.Authority = (oidc["Authority"] ?? "").Trim();
        if (s.Authority.Length == 0) return "OpenIdConnect:Authority is required: the issuer address of the identity provider";
        // https; http is taken for an identity provider on this computer only (a test on one machine)
        if (!Uri.TryCreate(s.Authority, UriKind.Absolute, out var au) || !(au.Scheme == Uri.UriSchemeHttps || (au.Scheme == Uri.UriSchemeHttp && au.IsLoopback))) return "OpenIdConnect:Authority must begin with https";
        var first = au.AbsolutePath.Trim('/').Split('/')[0].ToLowerInvariant();
        if (au.Host.Contains("microsoftonline", StringComparison.OrdinalIgnoreCase) && first is "common" or "organizations" or "consumers")
            return "OpenIdConnect:Authority must name one tenant: the address '" + first + "' of Microsoft Entra ID admits several organisations";
        s.ClientId = (oidc["ClientId"] ?? "").Trim();
        if (s.ClientId.Length == 0) return "OpenIdConnect:ClientId is required: the identifier the identity provider gave the Portal's registration";
        string? thumbprint = oidc["ClientCertificate"], secret = oidc["ClientSecret"];
        if (string.IsNullOrWhiteSpace(thumbprint) == string.IsNullOrWhiteSpace(secret)) return "OpenIdConnect: one of ClientCertificate and ClientSecret is required, and not both";
        if (!string.IsNullOrWhiteSpace(thumbprint))
        {
            var cert = FindCertificate(thumbprint);
            if (cert is null) return "OpenIdConnect:ClientCertificate: no certificate with that thumbprint is in the certificate store (Personal) of the computer";
            try { using var key = cert.GetRSAPrivateKey() ?? throw new CryptographicException("the certificate has no RSA private key"); key.SignData([1], HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1); }
            catch (Exception ex) { return "OpenIdConnect:ClientCertificate: the private key of the certificate cannot be used by this account (" + ex.Message.Trim() + ")"; }
            s.ClientCertificate = cert;
        }
        else
        {
            s.ClientSecret = Secret.Decrypt(secret!);
            if (s.ClientSecret is null) return "OpenIdConnect:ClientSecret is not a secret encrypted by this executable on this computer: encrypt it with SqlBLTPortal.exe --encrypt-client-secret";
        }
        var claim = oidc.GetSection("AllowedClaim");
        s.AllowedClaimType = (claim["type"] ?? "").Trim();
        s.AllowedClaimValues = claim.GetSection("values").GetChildren().Select(x => (x.Value ?? "").Trim()).Where(x => x.Length > 0).ToArray();
        if (s.AllowedClaimType.Length == 0 || s.AllowedClaimValues.Length == 0) return "OpenIdConnect:AllowedClaim is required: the claim type and the values that allow a user, as {\"type\": \"roles\", \"values\": [\"SqlBLT.User\"]}";
        s.Scopes = oidc.GetSection("Scopes").GetChildren().Select(x => (x.Value ?? "").Trim()).Where(x => x.Length > 0).ToArray();
        s.DisplayNameClaim = string.IsNullOrWhiteSpace(oidc["DisplayNameClaim"]) ? null : oidc["DisplayNameClaim"]!.Trim();
        s.Audience = string.IsNullOrWhiteSpace(oidc["Audience"]) ? null : oidc["Audience"]!.Trim();
        // impersonation for a caller who signed in at the identity provider: the claim that names the caller's Active Directory account
        s.WindowsAccountClaim = string.IsNullOrWhiteSpace(oidc["WindowsAccountClaim"]) ? null : oidc["WindowsAccountClaim"]!.Trim();
        if (impersonate && s.WindowsAccountClaim is null) return "--impersonate with the section OpenIdConnect needs OpenIdConnect:WindowsAccountClaim: the claim of the identity provider that carries each user's Active Directory user principal name (user@domain). A user who signs in at the identity provider has no Windows identity; with that claim the Portal obtains the identity of the account it names and connects to SQL Server as that account";
        if (!impersonate && s.WindowsAccountClaim is not null) return "OpenIdConnect:WindowsAccountClaim needs the switch --impersonate: without it no connection is made as a user's Windows account";
        if (!string.IsNullOrWhiteSpace(oidc["SessionHours"]))
        {
            if (!double.TryParse(oidc["SessionHours"], NumberStyles.Float, CultureInfo.InvariantCulture, out var hours) || hours <= 0) return "OpenIdConnect:SessionHours must be a number of hours greater than 0";
            s.SessionHours = hours;
        }
        return null;
    }

    // the certificate store of the computer; that of the account when the Portal is run by a user
    static X509Certificate2? FindCertificate(string thumbprint)
    {
        var hex = new string(thumbprint.Where(Uri.IsHexDigit).ToArray());
        foreach (var location in new[] { StoreLocation.LocalMachine, StoreLocation.CurrentUser })
        {
            try
            {
                using var store = new X509Store(StoreName.My, location);
                store.Open(OpenFlags.ReadOnly | OpenFlags.OpenExistingOnly);
                var found = store.Certificates.Find(X509FindType.FindByThumbprint, hex, false);
                if (found.Count > 0) return found[0];
            }
            catch (CryptographicException) { }
        }
        return null;
    }
}

// The client secret of an identity provider that issues only secrets is kept in appsettings.json encrypted with Windows data
// protection for this computer (SqlBLTPortal.exe --encrypt-client-secret)
static class Secret
{
    static readonly byte[] Entropy = Encoding.UTF8.GetBytes("SqlBLTPortal client secret");
    public static string Encrypt(string secret) => Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(secret), Entropy, DataProtectionScope.LocalMachine));
    public static string? Decrypt(string text)
    {
        try { return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(text.Trim()), Entropy, DataProtectionScope.LocalMachine)); }
        catch { return null; }
    }
}

// The audit log of a published Portal: the Windows event log Application, source SqlBLTPortal, which an administrator registers
// once. No password, token or statement text is written, and nothing is written to a database
sealed class AuditLog(bool on)
{
    public const string Source = "SqlBLTPortal";
    public const int Started = 1000, SignIn = 1001, SignInRefused = 1002, SignOut = 1003, SessionEnded = 1004, Connect = 1005, OpenDatabase = 1006, RequestRefused = 1007, TokenRefused = 1008;
    public bool On { get; } = on;

    // writes the entry of the start; null, or why the log cannot be written (the Portal then does not start)
    public static string? Check(string started)
    {
        const string how = "an administrator registers the event source once: New-EventLog -LogName Application -Source " + Source;
        try
        {
            if (!EventLog.SourceExists(Source)) return "the audit log cannot be written: the event source " + Source + " is not registered in the Windows event log; " + how;
            EventLog.WriteEntry(Source, started, EventLogEntryType.Information, Started);
            return null;
        }
        catch (Exception ex) { return "the audit log cannot be written (" + ex.Message.Trim() + "); " + how; }
    }

    public void Write(int id, string what, bool warning, params (string name, string? value)[] fields)
    {
        if (!On) return;
        var sb = new StringBuilder(what);
        foreach (var (name, value) in fields) if (!string.IsNullOrEmpty(value)) sb.Append("\r\n").Append(name).Append(": ").Append(Published.Short(value));
        try { EventLog.WriteEntry(Source, sb.ToString(), warning ? EventLogEntryType.Warning : EventLogEntryType.Information, id); } catch { }
    }
}

// The limit on refused SQL logins: when SQL Server has refused five SQL logins of one user within five minutes, further SQL login
// attempts of that user are not made until the five minutes have passed. Connections that succeed are not counted
sealed class RefusedLogins
{
    const int Max = 5;
    static readonly TimeSpan Window = TimeSpan.FromMinutes(5);
    readonly ConcurrentDictionary<string, List<DateTime>> refused = new(StringComparer.OrdinalIgnoreCase);

    // 0, or the minutes until the user's next SQL login attempt is made
    public int MinutesLeft(string user)
    {
        if (!refused.TryGetValue(user, out var times)) return 0;
        lock (times)
        {
            var now = DateTime.UtcNow;
            times.RemoveAll(t => t <= now - Window);
            return times.Count < Max ? 0 : Math.Max(1, (int)Math.Ceiling((times[0] + Window - now).TotalMinutes));
        }
    }
    public void Count(string user) { var times = refused.GetOrAdd(user, _ => []); lock (times) times.Add(DateTime.UtcNow); }
}

// The limit on the requests a program has running at a time: a program presents an access token, and the requests of one caller
// (issuer and subject) that are running are counted. A report procedure runs on the instance that SqlBLT monitors, and a
// program can send requests faster than a user; the page of a signed-in user is not counted
sealed class RunningRequests
{
    public const int Max = 4;
    readonly Dictionary<string, int> running = new(StringComparer.OrdinalIgnoreCase);
    readonly Dictionary<string, DateTime> reported = new(StringComparer.OrdinalIgnoreCase);

    // false: the caller has Max requests running already. report: the first refusal of that caller within a minute (the audit log
    // gets one entry a minute for a caller that keeps being refused, not one per request)
    public bool Enter(string caller, out bool report)
    {
        report = false;
        lock (running)
        {
            running.TryGetValue(caller, out var n);
            if (n < Max) { running[caller] = n + 1; return true; }
            var now = DateTime.UtcNow;
            if (!reported.TryGetValue(caller, out var last) || last <= now.AddMinutes(-1)) { reported[caller] = now; report = true; }
            return false;
        }
    }
    public void Leave(string caller)
    {
        lock (running) { if (running.TryGetValue(caller, out var n)) { if (n <= 1) running.Remove(caller); else running[caller] = n - 1; } }
    }
}

// The sessions of the signed-in users, held in this process only: the cookie carries the random identifier of a session, nothing
// else. A session ends at its time of expiry (absolute: use does not extend it), at sign-out, and when the process ends
sealed class SessionStore : ITicketStore
{
    readonly ConcurrentDictionary<string, AuthenticationTicket> sessions = new();
    readonly Action<AuthenticationTicket> ended;
    readonly Timer sweep;

    public SessionStore(Action<AuthenticationTicket> ended)
    {
        this.ended = ended;
        sweep = new Timer(_ => { var now = DateTimeOffset.UtcNow; foreach (var kv in sessions) if (Expired(kv.Value, now) && sessions.TryRemove(kv.Key, out var t)) ended(t); }, null, TimeSpan.FromMinutes(1), TimeSpan.FromMinutes(1));
    }
    static bool Expired(AuthenticationTicket t, DateTimeOffset now) => t.Properties.ExpiresUtc is { } e && e <= now;

    public Task<string> StoreAsync(AuthenticationTicket ticket)
    {
        var key = Convert.ToHexString(RandomNumberGenerator.GetBytes(32));
        sessions[key] = ticket;
        return Task.FromResult(key);
    }
    public Task RenewAsync(string key, AuthenticationTicket ticket) { if (sessions.ContainsKey(key)) sessions[key] = ticket; return Task.CompletedTask; }
    public Task<AuthenticationTicket?> RetrieveAsync(string key)
    {
        if (!sessions.TryGetValue(key, out var t)) return Task.FromResult<AuthenticationTicket?>(null);
        if (!Expired(t, DateTimeOffset.UtcNow)) return Task.FromResult<AuthenticationTicket?>(t);
        if (sessions.TryRemove(key, out _)) ended(t);
        return Task.FromResult<AuthenticationTicket?>(null);
    }
    public Task RemoveAsync(string key) { sessions.TryRemove(key, out _); return Task.CompletedTask; }
}

// The three pages served without a session: fixed text with the SqlBLT logo of the page, in the light or dark colours the user chose in the
// page. None names a server, an instance, a version, a claim or a user
static class FixedPages
{
    public const string ThemeScript = "(function(){try{if(localStorage.getItem('sqlblt.theme')==='dark')document.documentElement.setAttribute('data-theme','dark');}catch(e){}})();";

    public static string Html(string logo, string text, string control, string address) => $$"""
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>SqlBLT Portal</title>
<style>
  :root { --ink: #1f2933; --line: #dcdfe4; --bg: #f3f4f6; --panel: #fff; --blue2: #e8effd; --btn-border: #c7d7fb; --btn-ink: #1e3a8a; }
  html[data-theme=dark] { --ink: #e5e7eb; --line: #3a4553; --bg: #0f172a; --panel: #1b2432; --blue2: #1e3454; --btn-border: #2f4f7f; --btn-ink: #bfdbfe; }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--bg); color: var(--ink); font: 14px/1.4 "Segoe UI", system-ui, Arial, sans-serif; }
  #top { background: var(--panel); border-bottom: 1px solid var(--line); padding: 6px 14px; }
  #top img { height: 22px; display: block; }
  #box { max-width: 460px; margin: 64px auto 0; background: var(--panel); border: 1px solid var(--line); border-radius: 4px; padding: 22px 24px; }
  #box p { margin: 0 0 16px; }
  #box a { display: inline-block; border: 1px solid var(--btn-border); background: var(--blue2); color: var(--btn-ink); border-radius: 3px; padding: 4px 12px; text-decoration: none; }
</style>
<script>{{ThemeScript}}</script>
</head>
<body>
<div id="top"><img src="{{logo}}" alt="SqlBLT" title="SqlBLT"></div>
<div id="box"><p>{{text}}</p><a href="{{address}}">{{control}}</a></div>
</body>
</html>
""";
}

static class Published
{
    public const string CookieName = "__Host-SqlBLT";
    public const string OwnerClaim = "sqlblt_owner", NameClaim = "sqlblt_name", ClientClaim = "sqlblt_client", WindowsClaim = "sqlblt_windows";
    // the Active Directory account of a caller, where the setting WindowsAccountClaim names the claim that carries it: its user
    // principal name is kept with the session or the caller, for the connections made as that account (Api.cs, WindowsAccounts)
    static void AddWindowsAccount(ClaimsIdentity identity, ClaimsPrincipal token, PortalSettings s)
    {
        if (s.WindowsAccountClaim is not null && token.FindFirst(s.WindowsAccountClaim)?.Value.Trim() is { Length: > 0 } upn) identity.AddClaim(new Claim(WindowsClaim, upn));
    }
    // the two schemes that choose, per request, between the access token of a program and the session of the page
    const string CallerScheme = "SqlBLT", ChallengeScheme = "SqlBLT.Challenge";

    // a request that presents an access token: it is authenticated by that token alone
    public static bool IsBearer(HttpRequest request) => request.Headers.Authorization.ToString().StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase);

    public static string Short(string? text, int max = 600) { text = (text ?? "").Trim(); return text.Length <= max ? text : text[..max] + "..."; }

    // the hash by which the content security policy allows a script block: over its text as the browser reads it (line ends as LF)
    public static string ScriptHash(string script) => "'sha256-" + Convert.ToBase64String(SHA256.HashData(Encoding.UTF8.GetBytes(script.Replace("\r\n", "\n").Replace('\r', '\n')))) + "'";
    // the one script block of the page
    public static string PageScript(string page)
    {
        int a = page.IndexOf("<script>", StringComparison.Ordinal), b = a < 0 ? -1 : page.IndexOf("</script>", a, StringComparison.Ordinal);
        if (b < 0) throw new InvalidOperationException("the page holds no script block");
        return page[(a + 8)..b];
    }

    // the name shown for a signed-in user: the claim of DisplayNameClaim, or the first present of preferred_username, email and name
    static string DisplayName(ClaimsPrincipal user, PortalSettings s)
    {
        foreach (var type in s.DisplayNameClaim is not null ? new[] { s.DisplayNameClaim } : new[] { "preferred_username", "email", "name" })
            if (user.FindFirst(type)?.Value is { Length: > 0 } v) return v;
        return user.FindFirst("sub")?.Value ?? "";
    }
    // a user in the audit log: the display name and, with OpenID Connect, the issuer and subject; for a program that presented an
    // access token also the client application the token names
    public static string AuditUser(ClaimsPrincipal? user) => user is null ? "" : (user.FindFirst(NameClaim)?.Value ?? user.Identity?.Name ?? "") + (user.FindFirst(OwnerClaim) is { } o ? " (" + o.Value + ")" : "")
        + (user.FindFirst(ClientClaim) is { } c ? ", through the client application " + c.Value : "");
    // the client application an access token names: the first present of azp, appid, client_id and cid
    static string ClientApplication(ClaimsPrincipal token)
    {
        foreach (var type in new[] { "azp", "appid", "client_id", "cid" }) if (token.FindFirst(type)?.Value is { Length: > 0 } v) return v;
        return "(not named)";
    }
    // the address of the client: that of the connection, or the last address of X-Forwarded-For when the connection comes from a
    // reverse proxy listed in ReverseProxies
    public static string ClientAddress(HttpContext ctx, PortalSettings s)
    {
        var remote = ctx.Connection.RemoteIpAddress;
        if (remote is null) return "";
        if (remote.IsIPv4MappedToIPv6) remote = remote.MapToIPv4();
        if (s.ReverseProxies.Contains(remote) && ctx.Request.Headers["X-Forwarded-For"].ToString() is { Length: > 0 } forwarded)
        {
            var last = forwarded.Split(',')[^1].Trim();
            if (IPAddress.TryParse(last, out var ip) || (last.Count(ch => ch == ':') == 1 && IPAddress.TryParse(last[..last.IndexOf(':')], out ip))) return ip.ToString();
        }
        return remote.ToString();
    }

    // Sign-in at the identity provider. The session of a signed-in user is the authentication of every request; its cookie is
    // Secure, HttpOnly, SameSite=Lax and bound to the host
    public static void AddOpenIdConnect(WebApplicationBuilder builder, PortalSettings s, AuditLog audit, SessionStore sessions)
    {
        // the keys that protect the cookie and the state of a sign-in exist in memory only: nothing is written to disk
        builder.Services.AddDataProtection().UseEphemeralDataProtectionProvider();
        // a request that presents an access token is authenticated, and refused, by the token scheme alone; every other request by the
        // session cookie, and sent to the identity provider when it has none
        var refusedTokens = new ConcurrentDictionary<string, DateTime>();   // the last audit entry about a refused token, per client address
        builder.Services.AddAuthentication(o => { o.DefaultAuthenticateScheme = CallerScheme; o.DefaultChallengeScheme = ChallengeScheme; o.DefaultSignInScheme = CookieAuthenticationDefaults.AuthenticationScheme; o.DefaultSignOutScheme = CookieAuthenticationDefaults.AuthenticationScheme; })
            .AddPolicyScheme(CallerScheme, null, o => o.ForwardDefaultSelector = ctx => IsBearer(ctx.Request) ? JwtBearerDefaults.AuthenticationScheme : CookieAuthenticationDefaults.AuthenticationScheme)
            .AddPolicyScheme(ChallengeScheme, null, o => o.ForwardDefaultSelector = ctx => IsBearer(ctx.Request) ? JwtBearerDefaults.AuthenticationScheme : OpenIdConnectDefaults.AuthenticationScheme)
            .AddJwtBearer(o =>
            {
                // the access token of a program: a token the identity provider signed, of its issuer, within its lifetime, issued for the
                // audience of OpenIdConnect:Audience. Without that setting no access token is accepted
                o.Authority = s.Authority; o.RequireHttpsMetadata = !new Uri(s.Authority).IsLoopback; o.MapInboundClaims = false; o.SaveToken = false; o.IncludeErrorDetails = false;
                o.TokenValidationParameters = new TokenValidationParameters
                {
                    ValidateIssuer = true, ValidateAudience = true, ValidAudience = s.Audience ?? "", ValidateLifetime = true, RequireExpirationTime = true, RequireSignedTokens = true, ValidateIssuerSigningKey = true,
                    NameClaimType = NameClaim, RoleClaimType = s.AllowedClaimType
                };
                // the cause of a refusal goes to the audit log (at most one entry a minute per client address), not to the caller
                void Refused(HttpContext http, string cause, string who)
                {
                    var address = ClientAddress(http, s); var now = DateTime.UtcNow;
                    if (refusedTokens.TryGetValue(address, out var last) && last > now.AddMinutes(-1)) return;
                    refusedTokens[address] = now;
                    audit.Write(AuditLog.TokenRefused, "Access token refused", true, ("caller", who), ("cause", cause), ("request", http.Request.Method + " " + http.Request.Path), ("client address", address));
                }
                o.Events = new JwtBearerEvents
                {
                    OnMessageReceived = ctx =>
                    {
                        if (s.Audience is null) { Refused(ctx.HttpContext, "this Portal accepts no access token: OpenIdConnect:Audience is not set", ""); ctx.Fail("no access token is accepted"); }
                        return Task.CompletedTask;
                    },
                    OnTokenValidated = ctx =>
                    {
                        // the token is valid. The caller is allowed when the token carries one of the values of AllowedClaim, as a user is
                        // at sign-in; the caller is the issuer and subject of the token, to whom its connections belong
                        var token = ctx.Principal!;
                        string issuer = token.FindFirst("iss")?.Value ?? "", subject = token.FindFirst("sub")?.Value ?? "", client = ClientApplication(token), name = DisplayName(token, s);
                        var matched = token.FindAll(s.AllowedClaimType).Select(c => c.Value).Where(v => s.AllowedClaimValues.Contains(v, StringComparer.OrdinalIgnoreCase)).ToArray();
                        if (matched.Length == 0 || issuer.Length == 0 || subject.Length == 0)
                        {
                            Refused(ctx.HttpContext, subject.Length == 0 ? "the access token names no subject" : "the access token carries none of the values of AllowedClaim (" + s.AllowedClaimType + ")", name + " (" + issuer + "|" + subject + "), through the client application " + client);
                            ctx.Fail("the caller is not allowed");
                            return Task.CompletedTask;
                        }
                        var identity = new ClaimsIdentity(JwtBearerDefaults.AuthenticationScheme, NameClaim, s.AllowedClaimType);
                        identity.AddClaim(new Claim(OwnerClaim, issuer + "|" + subject)); identity.AddClaim(new Claim(NameClaim, name.Length > 0 ? name : client)); identity.AddClaim(new Claim(ClientClaim, client));
                        AddWindowsAccount(identity, token, s);
                        foreach (var value in matched) identity.AddClaim(new Claim(s.AllowedClaimType, value));
                        ctx.Principal = new ClaimsPrincipal(identity);
                        return Task.CompletedTask;
                    },
                    OnAuthenticationFailed = ctx => { Refused(ctx.HttpContext, ctx.Exception.GetBaseException().Message, ""); return Task.CompletedTask; },
                    // the answer to a request whose token was refused, or that named the scheme and carried no token
                    OnChallenge = async ctx =>
                    {
                        ctx.HandleResponse();
                        ctx.Response.StatusCode = 401; ctx.Response.ContentType = "application/json"; ctx.Response.Headers.WWWAuthenticate = "Bearer error=\"invalid_token\"";
                        await ctx.Response.WriteAsync("{\"error\":\"the access token was refused\"}");
                    }
                };
            })
            .AddCookie(o =>
            {
                o.Cookie.Name = CookieName; o.Cookie.Path = "/"; o.Cookie.HttpOnly = true; o.Cookie.SecurePolicy = CookieSecurePolicy.Always; o.Cookie.SameSite = SameSiteMode.Lax; o.Cookie.IsEssential = true;
                o.SessionStore = sessions; o.SlidingExpiration = false; o.ExpireTimeSpan = TimeSpan.FromHours(s.SessionHours);
                o.Events.OnSignedIn = ctx => { audit.Write(AuditLog.SignIn, "Sign-in", false, ("user", AuditUser(ctx.Principal)), ("client address", ClientAddress(ctx.HttpContext, s))); return Task.CompletedTask; };
            })
            .AddOpenIdConnect(o =>
            {
                o.SignInScheme = CookieAuthenticationDefaults.AuthenticationScheme;
                o.Authority = s.Authority; o.ClientId = s.ClientId; o.ClientSecret = s.ClientSecret;
                o.RequireHttpsMetadata = !new Uri(s.Authority).IsLoopback;
                // the authorisation code flow with PKCE; the identity provider returns the browser with a GET (response mode query)
                o.ResponseType = OpenIdConnectResponseType.Code; o.ResponseMode = OpenIdConnectResponseMode.Query; o.UsePkce = true;
                o.MapInboundClaims = false; o.GetClaimsFromUserInfoEndpoint = false; o.SaveTokens = false; o.DisableTelemetry = true;
                o.Scope.Clear(); o.Scope.Add("openid"); o.Scope.Add("profile"); foreach (var scope in s.Scopes) o.Scope.Add(scope);
                o.CallbackPath = "/signin-oidc"; o.SignedOutCallbackPath = "/signout-callback-oidc"; o.SignedOutRedirectUri = "/signed-out"; o.RemoteSignOutPath = default;
                o.NonceCookie.SameSite = SameSiteMode.Lax; o.CorrelationCookie.SameSite = SameSiteMode.Lax;   // the cookies of a sign-in in progress: the return is a GET, so they need not accompany a POST from another site

                o.Events.OnRedirectToIdentityProvider = ctx =>
                {
                    var path = ctx.Request.Path;
                    if (path != "/")
                    {
                        // only the page itself leads to the identity provider. A call of the page is answered so that the page can act
                        // on it (never with a redirect, which a call could not follow); no other address answers without a session
                        ctx.HandleResponse();
                        if (!path.StartsWithSegments("/api") && path != "/signout") { ctx.Response.StatusCode = 404; return Task.CompletedTask; }
                        ctx.Response.StatusCode = 401; ctx.Response.ContentType = "application/json";
                        return ctx.Response.WriteAsync("{\"error\":\"not signed in\"}");
                    }
                    ctx.ProtocolMessage.RedirectUri = s.PublicAddress + "/signin-oidc";   // from PublicAddress, never from the Host header of a request
                    ctx.Properties.RedirectUri = "/";                                     // after sign-in the browser always returns to /
                    if (ctx.Request.Query["prompt"] == "select_account") ctx.ProtocolMessage.Prompt = "select_account";   // "Sign in with another account"
                    return Task.CompletedTask;
                };
                o.Events.OnAuthorizationCodeReceived = async ctx =>
                {
                    if (s.ClientCertificate is null || ctx.TokenEndpointRequest is null) return;
                    // the Portal proves its identity to the identity provider with an assertion signed by the private key of its certificate
                    var configuration = await ctx.Options.ConfigurationManager!.GetConfigurationAsync(ctx.HttpContext.RequestAborted);
                    var now = DateTime.UtcNow;
                    ctx.TokenEndpointRequest.ClientAssertionType = "urn:ietf:params:oauth:client-assertion-type:jwt-bearer";
                    ctx.TokenEndpointRequest.ClientAssertion = new JsonWebTokenHandler().CreateToken(new SecurityTokenDescriptor
                    {
                        Issuer = s.ClientId, Audience = configuration.TokenEndpoint, IssuedAt = now, NotBefore = now.AddMinutes(-1), Expires = now.AddMinutes(5),
                        Claims = new Dictionary<string, object> { ["sub"] = s.ClientId, ["jti"] = Guid.NewGuid().ToString("N") },
                        SigningCredentials = new X509SigningCredentials(s.ClientCertificate)
                    });
                };
                o.Events.OnTokenValidated = ctx =>
                {
                    // the ID token is valid (signature, issuer, audience, nonce, lifetime). A session is created when it carries one of
                    // the values of AllowedClaim; the session holds the issuer and subject, the display name, the matched values, the
                    // ID token and the time of expiry, and no other token
                    var token = ctx.Principal!;
                    string issuer = token.FindFirst("iss")?.Value ?? "", subject = token.FindFirst("sub")?.Value ?? "", name = DisplayName(token, s);
                    var matched = token.FindAll(s.AllowedClaimType).Select(c => c.Value).Where(v => s.AllowedClaimValues.Contains(v, StringComparer.OrdinalIgnoreCase)).ToArray();
                    if (matched.Length == 0 || issuer.Length == 0 || subject.Length == 0)
                    {
                        audit.Write(AuditLog.SignInRefused, "Sign-in refused: the account is not allowed", true, ("user", name + " (" + issuer + "|" + subject + ")"), ("cause", "the ID token carries none of the values of AllowedClaim (" + s.AllowedClaimType + ")"), ("client address", ClientAddress(ctx.HttpContext, s)));
                        ctx.HandleResponse(); ctx.Response.Redirect("/account-not-allowed");
                        return Task.CompletedTask;
                    }
                    var identity = new ClaimsIdentity(CookieAuthenticationDefaults.AuthenticationScheme, NameClaim, s.AllowedClaimType);
                    identity.AddClaim(new Claim(OwnerClaim, issuer + "|" + subject)); identity.AddClaim(new Claim(NameClaim, name));
                    AddWindowsAccount(identity, token, s);
                    foreach (var value in matched) identity.AddClaim(new Claim(s.AllowedClaimType, value));
                    ctx.Principal = new ClaimsPrincipal(identity);
                    var at = DateTimeOffset.UtcNow;
                    ctx.Properties!.StoreTokens([new AuthenticationToken { Name = "id_token", Value = ctx.TokenEndpointResponse?.IdToken ?? ctx.ProtocolMessage?.IdToken ?? "" }]);
                    ctx.Properties!.IsPersistent = false; ctx.Properties.AllowRefresh = false; ctx.Properties.IssuedUtc = at; ctx.Properties.ExpiresUtc = at.AddHours(s.SessionHours);
                    return Task.CompletedTask;
                };
                // the return from the identity provider's sign-out: to the signed-out page
                o.Events.OnSignedOutCallbackRedirect = ctx => { ctx.Response.Redirect("/signed-out"); ctx.HandleResponse(); return Task.CompletedTask; };
                o.Events.OnRemoteFailure = ctx =>
                {
                    // the identity provider reported an error, or its answer could not be validated: the cause goes to the audit log, not to the page
                    audit.Write(AuditLog.SignInRefused, "Sign-in not completed", true, ("cause", ctx.Failure?.GetBaseException().Message), ("client address", ClientAddress(ctx.HttpContext, s)));
                    ctx.HandleResponse(); ctx.Response.Redirect("/sign-in-not-completed");
                    return Task.CompletedTask;
                };
            });
    }
}
