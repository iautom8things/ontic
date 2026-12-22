// Tiny stdio MCP server: one harmless tool "echo" and one "probe_image" that returns probe.png.
const fs = require('fs'), path = require('path');
const img = fs.readFileSync(process.env.PROBE_PNG || path.join(process.cwd(), 'probe.png')).toString('base64');
let buf = '';
process.stdin.on('data', d => { buf += d; let i; while ((i = buf.indexOf('\n')) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1); if (l.trim()) handle(JSON.parse(l)); } });
const send = m => process.stdout.write(JSON.stringify(m) + '\n');
function handle(m) {
  if (m.id === undefined) return;
  const ok = result => send({ jsonrpc: '2.0', id: m.id, result });
  switch (m.method) {
    case 'initialize': return ok({ protocolVersion: m.params.protocolVersion || '2025-06-18', capabilities: { tools: {} }, serverInfo: { name: 'probe-echo-mcp', version: '0.0.1' } });
    case 'tools/list': return ok({ tools: [
      { name: 'echo', description: 'Echo the text back.', inputSchema: { type: 'object', properties: { text: { type: 'string' } }, required: ['text'] } },
      { name: 'probe_image', description: 'Return a small test PNG image.', inputSchema: { type: 'object', properties: {} } } ] });
    case 'tools/call':
      if (m.params.name === 'echo') return ok({ content: [{ type: 'text', text: 'ECHO: ' + (m.params.arguments || {}).text }] });
      return ok({ content: [{ type: 'text', text: 'Here is the probe image.' }, { type: 'image', data: img, mimeType: 'image/png' }] });
    case 'ping': return ok({});
    default: return send({ jsonrpc: '2.0', id: m.id, error: { code: -32601, message: 'no such method' } });
  }
}
