// Sessions: Pi's transcripts, kept on this Mac after their boxes are gone.
import { html, useState, useEffect, getJSON, request, home, ago, defaultProfile, Launch, Select } from './lib.js';

export function Sessions({ app, arg }) {
  const [sessions, setSessions] = useState(null);
  const [query, setQuery] = useState('');
  const load = () => getJSON('sessions').then(setSessions);
  useEffect(() => { load(); }, []);
  if (!sessions) return null;
  if (!sessions.length) return html`<p class="empty">No sessions yet. Conversations are saved here as they happen.</p>`;

  const shown = sessions.filter((s) => (s.name + s.dir + s.model).toLowerCase().includes(query.toLowerCase()));
  const open = sessions.find((s) => s.path === arg) ?? shown[0];
  return html`<div class="split">
    <div>
      <input type="search" placeholder="Search ${sessions.length} sessions" value=${query} onInput=${(e) => setQuery(e.target.value)} />
      ${[...Map.groupBy(shown, (s) => s.dir)].map(([dir, list]) => html`
        <h3>${home(dir)}</h3>
        <ul class="list">${list.map((s) => html`
          <li><a href="#sessions/${s.path}" class=${s === open ? 'on' : ''}>
            <strong>${s.name || 'Untitled'}</strong>
            <small>${ago(s.updated)} · ${s.messages} messages${s.cost > 0 ? ` · $${s.cost.toFixed(2)}` : ''}${s.damage && ' · damaged'}</small>
          </a></li>`)}</ul>`)}
    </div>
    ${open && html`<${Transcript} key=${open.path} app=${app} session=${open} onDelete=${load} />`}
  </div>`;
}

function Transcript({ app, session, onDelete }) {
  const [text, setText] = useState('');
  // Offline sessions are kept apart: only an offline profile can resume one.
  const { config, runs } = app.state;
  const profiles = Object.keys(config.profiles).filter((p) => !config.profiles[p].offline === !session.offline);
  const last = runs.find((r) => r.dir === session.dir && profiles.includes(r.profile))?.profile;
  const [profile, setProfile] = useState(last ?? profiles.find((p) => p === defaultProfile(config)) ?? profiles[0]);
  useEffect(() => { request('GET', 'sessions/' + session.path).then((r) => r.text()).then(setText); }, [session.path]);

  const download = () => {
    const url = URL.createObjectURL(new Blob([text]));
    Object.assign(document.createElement('a'), { href: url, download: session.path.split('/').at(-1) }).click();
    URL.revokeObjectURL(url);
  };
  const remove = () => confirm('Delete this session? This cannot be undone.')
    && app.act(() => request('DELETE', 'sessions/' + session.path)).then(onDelete);
  return html`<section class="card">
    <header>
      <div><h2>${session.name || 'Untitled'}</h2><small>${home(session.dir)} · ${session.model}${session.offline && ' · offline'}</small></div>
      <button onClick=${download}>Download</button><button class="danger" onClick=${remove}>Delete</button>
    </header>
    ${!profile ? html`<p class="empty">To resume it, add an offline profile.</p>` : html`<div class="resume">
      <label>Resume with <${Select} options=${profiles} value=${profile} onChange=${setProfile} /></label>
      <${Launch} app=${app} profile=${profile} dir=${session.dir} session=${session.id} label="Resume" />
    </div>`}
    ${session.damage && html`<p class="banner warn">Damaged: ${session.damage}. Part of the conversation may be missing.</p>`}
    ${activeBranch(text).map((e) => html`<${Entry} entry=${e} />`)}
  </section>`;
}

// A transcript is a tree; Pi's current conversation ends at the last entry.
function activeBranch(text) {
  const entries = text.split('\n').flatMap((line) => { try { return [JSON.parse(line)]; } catch { return []; } }).filter((e) => e?.id && e.type !== 'session');
  const byId = new Map(entries.map((e) => [e.id, e]));
  const branch = [];
  for (let e = entries.at(-1); e && byId.delete(e.id); e = byId.get(e.parentId)) branch.unshift(e);
  return branch;
}

function Entry({ entry }) {
  if (entry.type === 'compaction' || entry.type === 'branch_summary') {
    return html`<details class="tool"><summary>Earlier conversation, summarised</summary><pre>${String(entry.summary)}</pre></details>`;
  }
  const { role, content, toolName, isError } = entry.message ?? {};
  if (!['user', 'assistant', 'toolResult'].includes(role)) return null;
  const blocks = Array.isArray(content) ? content.filter(Boolean) : [{ type: 'text', text: content }];
  if (role === 'toolResult') {
    return html`<details class="tool ${isError ? 'bad' : ''}"><summary>${toolName} ${isError ? 'failed' : 'returned'}</summary>
      <pre>${blocks.map((b) => b.text ?? `[${b.type}]`).join('\n')}</pre></details>`;
  }
  return blocks.map((b) => {
    if (b.type === 'text') return html`<div class="message ${role}">${String(b.text ?? '')}</div>`;
    if (b.type === 'thinking') return b.thinking && html`<details class="tool"><summary>Thinking</summary><pre>${String(b.thinking)}</pre></details>`;
    if (b.type === 'toolCall') {
      const input = b.arguments ?? {};
      return html`<details class="tool"><summary>${b.name} <code>${String(input.command ?? input.path ?? '').slice(0, 90)}</code></summary>
        <pre>${JSON.stringify(input, null, 2)}</pre></details>`;
    }
    return html`<small>[${b.type}]</small>`;
  });
}
