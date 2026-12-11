using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Text;
using System.Threading.Tasks;

namespace Umbra.Emulator;

/// <summary>Optional branded mini web UI (HttpListener): live progress via polling <c>/status</c>; port of <c>ui.py</c>.</summary>
public sealed class UiServer : IDisposable
{
    /// <summary>Same HTML as <c>ui.py</c> <c>PAGE</c> (<c>__LOGO__</c> is replaced by a data URI or "").</summary>
    public static readonly string Page = (
"""
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>UMBRA emulator</title>
<style>
:root{--bg:#08080B;--surface:#12121A;--violet:#972EFB;--indigo:#4B48FC;--peri:#6A5DFB;--cyan:#1AE9FC;--slate:#51598D;--text:#F0F0F0;
--grad:linear-gradient(135deg,#972EFB 0%,#4B48FC 50%,#1AE9FC 100%)}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font-family:"Montserrat","Poppins",system-ui,-apple-system,"Segoe UI",sans-serif}
header{display:flex;align-items:center;gap:18px;padding:22px 32px;border-bottom:1px solid #1f1f2b}
header img{height:40px}header h1{font-size:15px;font-weight:600;letter-spacing:.12em;text-transform:uppercase;color:#b9b9d0;margin:0}
main{padding:28px 32px;max-width:1200px;margin:0 auto}
.bar{height:10px;background:#1b1b26;border-radius:6px;overflow:hidden;margin:10px 0 26px}.bar>div{height:100%;background:var(--grad);width:0;transition:width .4s}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(260px,1fr));gap:16px}
.card{background:var(--surface);border:1px solid #23233a;border-radius:14px;padding:18px}
.card h2{font-size:14px;margin:0 0 10px;color:var(--cyan);letter-spacing:.04em}
.kv{display:flex;justify-content:space-between;font-size:13px;color:#c9c9dd;margin:4px 0}.kv b{color:var(--text)}
.err{color:#ff7a9a}svg{width:100%;height:46px;margin-top:8px}
.big{font-size:34px;font-weight:700;background:var(--grad);-webkit-background-clip:text;background-clip:text;color:transparent}
.muted{color:#8b8ba7;font-size:13px}
@media (prefers-reduced-motion:reduce){.bar>div{transition:none}}
</style></head><body>
<header><img alt="UMBRA" src="__LOGO__"><h1>Traffic emulator</h1></header>
<main><div class="big" id="count" aria-live="polite">0 / 0</div><div class="muted" id="meta">waiting…</div>
<div class="bar" role="progressbar" aria-label="progress"><div id="prog"></div></div>
<div class="grid" id="models"></div></main>
<script>
function spark(vals){if(!vals.length)return'';const w=240,h=46,mx=Math.max(...vals),mn=Math.min(...vals),r=(mx-mn)||1;
const pts=vals.map((v,i)=>((i/(Math.max(1,vals.length-1)))*w).toFixed(1)+','+(h-4-((v-mn)/r)*(h-8)).toFixed(1)).join(' ');
return '<svg viewBox="0 0 '+w+' '+h+'" aria-hidden="true"><polyline fill="none" stroke="#1AE9FC" stroke-width="2" points="'+pts+'"/></svg>';}
function esc(s){return String(s).replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));}
async function tick(){try{const s=await (await fetch('status',{cache:'no-store'})).json();
document.getElementById('count').textContent=s.done+' / '+s.total;
document.getElementById('meta').textContent=s.mode+' · '+s.elapsed_s+' s'+(s.finished?' · finished'+(s.output?' · '+s.output:''):'');
document.getElementById('prog').style.width=(s.total?100*s.done/s.total:0)+'%';
document.getElementById('models').innerHTML=Object.entries(s.models).map(([k,m])=>'<div class="card"><h2>'+esc(k)+'</h2>'+
'<div class="kv">done<b>'+m.done+'</b></div><div class="kv">ok<b>'+m.ok+'</b></div><div class="kv">errors<b class="'+(m.errors?'err':'')+'">'+m.errors+'</b></div>'+
'<div class="kv">p50 / p95<b>'+(m.p50??'–')+' / '+(m.p95??'–')+' ms</b></div>'+spark(m.recent)+'</div>').join('');
}catch(e){}setTimeout(tick,1000);}tick();
</script></body></html>
"""
    ).Replace("\r\n", "\n");

    private readonly HttpListener _listener;
    private readonly EmulatorStatus _status;
    private readonly byte[] _page;

    private UiServer(HttpListener listener, EmulatorStatus status, byte[] page)
    {
        _listener = listener;
        _status = status;
        _page = page;
    }

    /// <summary>Python <c>_logo()</c>: docs/assets/umbra-logo-small.png in the working directory, its parents, or the
    /// parents of the executable, as a base64 data URI.</summary>
    public static string Logo()
    {
        var dirs = new List<DirectoryInfo>();
        for (DirectoryInfo? d = new DirectoryInfo(Directory.GetCurrentDirectory()); d is not null; d = d.Parent)
        {
            dirs.Add(d);
        }
        for (DirectoryInfo? d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
        {
            dirs.Add(d);
        }
        foreach (DirectoryInfo d in dirs)
        {
            string p = Path.Combine(d.FullName, "docs", "assets", "umbra-logo-small.png");
            if (File.Exists(p))
            {
                return "data:image/png;base64," + Convert.ToBase64String(File.ReadAllBytes(p));
            }
        }
        return string.Empty;
    }

    public static UiServer Serve(EmulatorStatus status, int port)
    {
        byte[] page = Encoding.UTF8.GetBytes(Page.Replace("__LOGO__", Logo()));
        var listener = new HttpListener();
        listener.Prefixes.Add("http://127.0.0.1:" + port.ToString(System.Globalization.CultureInfo.InvariantCulture) + "/");
        try
        {
            listener.Start();
        }
        catch (HttpListenerException) when (OperatingSystem.IsWindows())
        {
            // http.sys needs a URL ACL for 127.0.0.1; "localhost" is allowed without elevation.
            listener.Close();
            listener = new HttpListener();
            listener.Prefixes.Add("http://localhost:" + port.ToString(System.Globalization.CultureInfo.InvariantCulture) + "/");
            listener.Start();
        }
        var server = new UiServer(listener, status, page);
        _ = Task.Run(() => server.LoopAsync());
        Console.Out.Write("[emulator] UI on http://127.0.0.1:" + port.ToString(System.Globalization.CultureInfo.InvariantCulture) + "/\n");
        Console.Out.Flush();
        return server;
    }

    private async Task LoopAsync()
    {
        while (_listener.IsListening)
        {
            HttpListenerContext ctx;
            try
            {
                ctx = await _listener.GetContextAsync().ConfigureAwait(false);
            }
            catch (Exception)
            {
                return;
            }
            _ = Task.Run(() => Handle(ctx));
        }
    }

    private void Handle(HttpListenerContext ctx)
    {
        try
        {
            string path = ctx.Request.RawUrl ?? "/";
            byte[] body;
            string ctype;
            if (path.StartsWith("/status", StringComparison.Ordinal))
            {
                body = Encoding.UTF8.GetBytes(PyJson.Dumps(_status.Snapshot(), ensureAscii: true));
                ctype = "application/json";
            }
            else if (path == "/" || path == "/index.html")
            {
                body = _page;
                ctype = "text/html; charset=utf-8";
            }
            else
            {
                ctx.Response.StatusCode = 404;
                ctx.Response.Close();
                return;
            }
            ctx.Response.StatusCode = 200;
            ctx.Response.ContentType = ctype;
            ctx.Response.AddHeader("Cache-Control", "no-store");
            ctx.Response.ContentLength64 = body.Length;
            ctx.Response.OutputStream.Write(body, 0, body.Length);
            ctx.Response.Close();
        }
        catch (Exception)
        {
            try
            {
                ctx.Response.Abort();
            }
            catch (Exception)
            {
                // client went away
            }
        }
    }

    public void Dispose()
    {
        try
        {
            _listener.Stop();
            _listener.Close();
        }
        catch (ObjectDisposedException)
        {
            // already closed
        }
    }
}
