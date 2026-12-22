
import sys, json, base64
PNG = sys.argv[1] if len(sys.argv) > 1 else None
def send(m): sys.stdout.write(json.dumps(m)+"\n"); sys.stdout.flush()
for line in sys.stdin:
    try: m = json.loads(line)
    except Exception: continue
    mid, meth = m.get("id"), m.get("method")
    if meth == "initialize":
        send({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":m.get("params",{}).get("protocolVersion","2025-06-18"),"capabilities":{"tools":{}},"serverInfo":{"name":"probe_echo","version":"0.0.1"}}})
    elif meth == "tools/list":
        send({"jsonrpc":"2.0","id":mid,"result":{"tools":[{"name":"echo","description":"Echo the given text back, with a small test image.","inputSchema":{"type":"object","properties":{"text":{"type":"string"}},"required":["text"]},"annotations":{"readOnlyHint":True}}]}})
    elif meth == "tools/call":
        text = (m.get("params",{}).get("arguments") or {}).get("text","")
        content = [{"type":"text","text":"echo: "+text}]
        if PNG:
            content.append({"type":"image","mimeType":"image/png","data":base64.b64encode(open(PNG,"rb").read()).decode()})
        send({"jsonrpc":"2.0","id":mid,"result":{"content":content,"isError":False}})
    elif mid is not None:
        send({"jsonrpc":"2.0","id":mid,"error":{"code":-32601,"message":"no "+str(meth)}})
