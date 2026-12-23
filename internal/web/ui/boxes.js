// Boxes: start one, see what runs and ran, and what each one tried to reach.
import { html, useState, useEffect, getJSON, request, home, ago, size, missingFor, otherProvider, defaultProfile, Launch, Select } from './lib.js';

export function Boxes({ app, arg }) {
  const { runs, boxes, config } = app.state;
  const live = new Set((boxes ?? []).map((b) => b.name));
  const run = runs.find((r) => r.id === arg) ?? runs[0];
  return html`
    <${NewBox} app=${app} profiles=${Object.keys(config.profiles)} dirs=${[...new Set(runs.map((r) => r.dir))]} />
    ${!run ? html`<p class="empty">No boxes yet. Pick a folder above, or type <code>moxie</code> in one.</p>` : html`
    <div class="split">
      <ul class="list">${runs.map((r) => html`
        <li><a href="#boxes/${r.id}" class=${r.id === run.id ? 'on' : ''}>
          <${Dot} run=${r} live=${live} /><strong>${r.dir.split('/').at(-1)}</strong><span class="tag">${r.profile}</span>
          <small>${live.has(r.id) ? 'running, started ' : ''}${ago(r.started)}</small>
        </a></li>`)}</ul>
      <${Detail} key=${run.id} app=${app} run=${run} live=${live.has(run.id)} />
    </div>`}`;
}

const Dot = ({ run, live }) =>
  html`<i class="dot ${live.has(run.id) ? 'live' : run.ended && [0, 143].includes(run.exit) ? '' : 'failed'}"></i>`;

function NewBox({ app, profiles, dirs }) {
  const [dir, setDir] = useState(null);
  const [profile, setProfile] = useState(defaultProfile(app.state.config));
  const value = dir ?? dirs[0] ?? '';
  const chosen = app.state.config.profiles[profile];
  const missing = missingFor(chosen, app.state);
  return html`<section class="card new">
    <div class="fields">
      <label class="grow">Folder to share
        <input list="dirs" value=${value} placeholder="/Users/you/code/project" onInput=${(e) => setDir(e.target.value)} />
        <datalist id="dirs">${dirs.map((d) => html`<option value=${d} />`)}</datalist></label>
      <label>Profile
        <${Select} options=${profiles} value=${profile} onChange=${setProfile} /></label>
    </div>
    <small>${chosen?.about} ${chosen?.model && `Model: ${chosen.model}.`}
      ${missing.length > 0 && (otherProvider(chosen, app.state)
        ? html` It has no key, so Pi picks a model of a provider that has one. <a href="#services">Set ${missing[0]}</a>, or <a href="#profiles/${profile}">pick another model</a>.`
        : html` <a href="#services">Set ${missing[0]}</a> or another provider's key, <a href="#profiles/${profile}">pick another model</a>, or use a profile with a model on this Mac.`)}</small>
    <${Launch} app=${app} profile=${profile} dir=${value} />
  </section>`;
}

function Detail({ app, run, live }) {
  const [events, setEvents] = useState([]);
  useEffect(() => {
    const load = () => getJSON(`runs/${run.id}/egress`).then(setEvents, () => {});
    load();
    const timer = live && setInterval(load, 1500);
    return () => clearInterval(timer);
  }, [run.id, live]);

  const profile = app.state.config.profiles[run.profile];
  return html`<section class="card">
    <header>
      <div><h2>${home(run.dir)}</h2>
        <small>${run.id} · <a href="#profiles/${run.profile}">${run.profile}</a> · image ${run.image} · ${run.command.join(' ')}</small></div>
      ${live ? html`<button class="danger" onClick=${() => app.act(() => request('DELETE', 'boxes/' + run.id))}>Stop</button>`
        : html`<small>${!run.ended ? 'lost: moxie did not see it end' : run.exit === 143 ? 'stopped' : run.exit ? `exit ${run.exit}` : 'finished'}</small>`}
    </header>
    ${run.git?.length > 0 && html`<div class="banner warn">These git settings or hooks changed while the box ran. They can make git
      run commands on this Mac; read them before you use git in that folder, or an editor or prompt that does:
      ${run.git.map((line) => html`<br /><code>${line}</code>`)}</div>`}
    <h3>What it reached</h3>
    ${events.length === 0 && html`<p class="empty">Nothing yet.</p>`}
    <table>${byHost(events).map((h) => html`
      <tr class=${h.verdict}>
        <td class="verdict">${{ allow: 'allowed', deny: 'refused', error: 'failed' }[h.verdict]}</td>
        <td><strong>${h.host}</strong> ${h.service && h.request !== 'CONNECT' && html`<span class="tag">through ${h.service}</span>`}
          <small>${h.verdict === 'error' ? h.detail : h.requests.join(', ')}</small></td>
        <td class="num">${h.count}×${h.sent > 0 && html` <small>sent ${size(h.sent)}</small>`}</td>
        <td class="num"><small>${ago(h.time)}</small></td>
        <td>${h.verdict === 'deny' && h.request === 'CONNECT' && profile && !profile.offline && (profile.allow.includes(h.host)
          ? html`<small>allowed now</small>`
          : h.service ? html`<small>only as a service</small>`
          : html`<button onClick=${() => app.allow(run.profile, h.host)} title="Also applies to running boxes of this profile">Allow in ${run.profile}</button>`)}</td>
      </tr>`)}</table>
  </section>`;
}

// One row per host, service and verdict; refusals first, then the newest.
function byHost(events) {
  const rows = new Map();
  for (const e of events) {
    const ended = e.verdict === 'end'; // of a tunnel that its own line allowed
    const key = [ended ? 'allow' : e.verdict, e.service, e.host].join();
    const row = rows.get(key) ?? { ...e, sent: 0, count: 0, requests: [] };
    if (ended) {
      if (rows.has(key)) row.sent += e.sent ?? 0;
      continue;
    }
    const request = e.request !== 'CONNECT' ? e.request + (e.status >= 400 ? ` (answered ${e.status})` : '')
      : e.verdict === 'allow' ? 'https, passed through unread' : 'https';
    if (!row.requests.includes(request) && row.requests.length < 4) row.requests.push(request);
    rows.set(key, { ...row, count: row.count + 1, sent: row.sent + (e.sent ?? 0), time: e.time, detail: e.detail });
  }
  const rank = { deny: 0, error: 1, allow: 2 };
  return [...rows.values()].sort((a, b) => rank[a.verdict] - rank[b.verdict] || b.time.localeCompare(a.time));
}
