// Probe driver: launches claude -p stream-json the way Ontic's adapter does, records both directions.
const { spawn } = require('child_process'); const fs = require('fs');
const cfg = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const out = fs.createWriteStream(cfg.log);
const redact = s => s
  .replace(/sk-ant-[A-Za-z0-9_-]{10,}/g, '[REDACTED]')
  .replace(/eyJ[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+/g, '[REDACTED-JWT]')
  .replace(/(Bearer\s+)[A-Za-z0-9._~+\/-]{12,}/gi, '$1[REDACTED]')
  .replace(/("(?:data|base64)"\s*:\s*")([A-Za-z0-9+\/=]{300,})"/g, (m, a, b) => a + '<base64 ' + b.length + ' chars cut>"');
const rec = (dir, msg) => out.write(redact(JSON.stringify({ dir, t: new Date().toISOString(), msg })) + '\n');
const base = ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--include-partial-messages', '--replay-user-messages'];
const perm = cfg.permission === 'ask'
  ? ['--permission-mode', 'default', '--permission-prompts', 'host', '--permission-prompt-tool', 'stdio']
  : ['--allow-dangerously-skip-permissions', '--permission-mode', 'bypassPermissions', '--permission-prompt-tool', 'stdio'];
const argv = [...base, '--model', cfg.model || 'haiku', '--mcp-config', cfg.mcp || '{"mcpServers":{}}', '--strict-mcp-config', ...(cfg.args || []), '--session-id', require('crypto').randomUUID(), ...perm];
const env = { ...process.env };
for (const k of Object.keys(env)) if (/^(CLAUDECODE|CLAUDE_CODE_|CLAUDE_PID|CLAUDE_EFFORT|CODEX_THREAD_ID|AGENT_SHELL_CONTEXT)/.test(k)) delete env[k];
Object.assign(env, cfg.env || {});
rec('note', { argv: ['claude', ...argv], cwd: cfg.cwd, config_dir: env.CLAUDE_CONFIG_DIR });
const p = spawn('claude', argv, { cwd: cfg.cwd, env, stdio: ['pipe', 'pipe', 'pipe'] });
const send = m => { rec('out', m); p.stdin.write(JSON.stringify(m) + '\n'); };
let results = 0, buf = '', finished = false, stopSent = false, lingerTimer = null, nreq = 1;
const finish = why => { if (finished) return; finished = true; rec('note', { finish: why }); try { p.stdin.end(); } catch {} setTimeout(() => p.kill('SIGTERM'), 1500); setTimeout(() => { out.end(); process.exit(0); }, 2500); };
setTimeout(() => finish('timeout'), cfg.timeoutMs || 120000);
const prompt = content => send({ type: 'user', message: { role: 'user', content }, parent_tool_use_id: null, session_id: '' });
const queue = [...(cfg.prompts || [])];
send({ type: 'control_request', request_id: 'ontic-' + (nreq++), request: { subtype: 'initialize' } });
p.stderr.on('data', d => rec('stderr', String(d)));
p.on('exit', c => { rec('note', { exit: c }); finish('exit'); });
p.stdout.on('data', d => { buf += d; let i; while ((i = buf.indexOf('\n')) >= 0) { const l = buf.slice(0, i); buf = buf.slice(i + 1); if (!l.trim()) continue; let m; try { m = JSON.parse(l); } catch { rec('in-raw', l); continue; } rec('in', m); on(m); } });
function on(m) {
  if (m.type === 'control_response' && m.response && m.response.request_id === 'ontic-1') {
    if (cfg.afterInit) for (const r of cfg.afterInit) send({ type: 'control_request', request_id: 'ontic-' + (nreq++), request: r });
    if (queue.length) prompt(queue.shift());
  }
  if (m.type === 'control_request' && m.request && m.request.subtype === 'can_use_tool') {
    send({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: { behavior: 'allow', updatedInput: m.request.input } } });
  }
  if (cfg.stopOn && !stopSent && m.type === 'system' && m.subtype === 'task_started' && m.task_type === cfg.stopOn) {
    stopSent = true;
    setTimeout(() => send({ type: 'control_request', request_id: 'ontic-' + (nreq++), request: { subtype: 'stop_task', task_id: m.task_id } }), cfg.stopDelayMs || 3000);
  }
  if (cfg.afterTaskStarted && m.type === 'system' && m.subtype === 'task_started' && !cfg._ats) {
    cfg._ats = true; setTimeout(() => { for (const r of cfg.afterTaskStarted) send({ type: 'control_request', request_id: 'ontic-' + (nreq++), request: r }); }, cfg.stopDelayMs || 3000);
  }
  if (m.type === 'result') {
    results++;
    if (queue.length) { prompt(queue.shift()); return; }
    if (results >= (cfg.maxResults || 1)) { clearTimeout(lingerTimer); lingerTimer = setTimeout(() => finish('result+linger'), cfg.lingerMs || 0); }
  }
}
