"""End-to-end test of the website's deposit flow in a real (headless) Chrome, against a running local chain.

Prerequisites: anvil running with the stack deployed (see the README), and the site on http://localhost:5173
(cd frontend && npm run dev). Clicks: Use demo account -> Get test tokens -> Deposit -> Withdraw 50%, printing the
on-screen message and balances after each step, and saves a screenshot.

Usage: python3 frontend/scripts/e2e.py [output-dir]     (needs: pip install websockets; Google Chrome)
"""

import asyncio, json, base64, os, subprocess, sys, tempfile, time, urllib.request
import websockets
S=sys.argv[1] if len(sys.argv) > 1 else tempfile.mkdtemp()
chrome=subprocess.Popen(["google-chrome","--headless=new","--no-sandbox","--disable-gpu","--remote-debugging-port=9333",
    "--window-size=1300,1400","--user-data-dir="+S+"/chrome-prof","about:blank"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
for _ in range(50):
    try:
        tabs=json.load(urllib.request.urlopen("http://127.0.0.1:9333/json")); break
    except Exception: time.sleep(0.3)
ws_url=[t for t in tabs if t["type"]=="page"][0]["webSocketDebuggerUrl"]
async def main():
    async with websockets.connect(ws_url, max_size=2**25) as ws:
        n=[0]
        async def cdp(method, **params):
            n[0]+=1; i=n[0]
            await ws.send(json.dumps({"id":i,"method":method,"params":params}))
            while True:
                m=json.loads(await ws.recv())
                if m.get("id")==i: return m.get("result",{})
        async def js(expr):
            r=await cdp("Runtime.evaluate", expression=expr, awaitPromise=True, returnByValue=True)
            return r.get("result",{}).get("value")
        click='''(t)=>{const b=[...document.querySelectorAll("button")].find(b=>b.textContent.trim().startsWith(t)); if(!b) return "no button "+t; b.scrollIntoView(); b.click(); return "clicked "+t}'''
        async def press(t): print(await js(f"({click})({json.dumps(t)})"))
        async def wait_notice(prev=None, timeout=60):
            for _ in range(timeout*2):
                txt=await js('(document.querySelector(".notice")||{}).textContent||""')
                busy=await js('[...document.querySelectorAll("#deposit button")].some(b=>b.disabled)')
                if txt and txt!=prev and not busy: return txt
                await asyncio.sleep(0.5)
            return "(timeout) "+str(txt)
        async def kv():
            return await js('[...document.querySelectorAll("#deposit .kv dt")].map((d,i)=>d.textContent+": "+document.querySelectorAll("#deposit .kv dd")[i].textContent).join(" | ")')
        await cdp("Page.enable"); await cdp("Runtime.enable")
        await cdp("Page.navigate", url="http://localhost:5173/#deposit"); await asyncio.sleep(6)
        await press("Use demo account"); print(" ->", await wait_notice()); await asyncio.sleep(6); print("   ", await kv())
        prev=await js('(document.querySelector(".notice")||{}).textContent')
        await press("Get 100 test tokens"); n1=await wait_notice(prev); print(" ->", n1); await asyncio.sleep(6); print("   ", await kv())
        await press("Deposit"); n2=await wait_notice(n1, 90); print(" ->", n2); await asyncio.sleep(6); print("   ", await kv())
        await press("50%"); n3=await wait_notice(n2); print(" ->", n3); await asyncio.sleep(6); print("   ", await kv())
        shot=await cdp("Page.captureScreenshot", format="png")
        open(S+"/deposit.png","wb").write(base64.b64decode(shot["data"]))
        print("screenshot:", os.path.join(S, "deposit.png"))
asyncio.run(main()); chrome.terminate()
