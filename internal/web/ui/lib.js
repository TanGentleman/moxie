// Shared by every page: the API, small helpers, small components.
import { html, useState } from './preact.js';
export * from './preact.js';

const saved = new URLSearchParams(location.hash.slice(1)).get('token');
if (saved) {
  sessionStorage.token = saved;
  history.replaceState(null, '', '#boxes');
}

export async function request(method, path, body) {
  const res = await fetch('/api/' + path, { method, body, headers: { 'X-Moxie-Token': sessionStorage.token ?? '' } });
  if (!res.ok) throw new Error((await res.text()).trim());
  return res;
}
export const getJSON = async (path) => (await request('GET', path)).json();

export const home = (path) => path.replace(/^\/(Users|home)\/[^/]+/, '~');
const quote = (s) => (/^[\w@%+=:,./-]+$/.test(s) ? s : `'${s.replaceAll("'", `'\\''`)}'`);

export const size = (n) => (n < 1000 ? n + ' B' : n < 1e6 ? Math.floor(n / 1000) + ' kB' : (n / 1e6).toFixed(1) + ' MB');

export function ago(time) {
  const s = Math.max(0, (Date.now() - new Date(time)) / 1000);
  if (s < 60) return 'just now';
  if (s < 3600) return Math.floor(s / 60) + ' min ago';
  if (s < 86400) return Math.floor(s / 3600) + ' h ago';
  return new Date(time).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
}

// The secrets that a service's auth, or a value in a profile's env, names as $NAME.
export const secretsIn = (text = '') => [...text.matchAll(/\$([A-Za-z_]\w*)/g)].map((match) => match[1]);

// The secrets that a profile's model still needs.
export const missingFor = (profile, { config, missingSecrets }) =>
  secretsIn(config.services[profile?.model?.split('/')[0]]?.auth).filter((s) => missingSecrets.includes(s));

// Whether another of the profile's providers has its key; then Pi picks a model of it.
export const otherProvider = (profile, { config, missingSecrets }) =>
  profile.services.some((name) => {
    const { pi, auth } = config.services[name];
    return pi && auth && !secretsIn(auth).some((s) => missingSecrets.includes(s));
  });

export const defaultProfile = (config) => config.default || 'default';

// An input that saves when left or on Enter. The page redraws every 2 seconds;
// what is being typed stays.
export function Field({ value, save, ...rest }) {
  const [draft, setDraft] = useState(null);
  const change = async (typed) => {
    await save(typed.trim());
    setDraft((now) => (now === typed ? null : now));
  };
  return html`<input ...${rest} value=${draft ?? value ?? ''} onInput=${(e) => setDraft(e.target.value)} onChange=${(e) => change(e.target.value)} />`;
}

// Starts Pi: shows the command, and can open a terminal with it.
export function Launch({ app, profile, dir, session, label = 'Open in Terminal' }) {
  const [copied, setCopied] = useState(false);
  const { home, homeIsSet, config } = app.state;
  const cmd = [homeIsSet && `MOXIE_HOME=${quote(home)}`, 'moxie run', profile !== defaultProfile(config) && `-p ${profile}`, `-C ${quote(dir)}`, session && `-- --session ${quote(session)}`]
    .filter(Boolean).join(' ');
  const copy = async () => {
    await navigator.clipboard.writeText(cmd);
    setCopied(true);
    setTimeout(() => setCopied(false), 1200);
  };
  return html`<div class="launch">
    <code>${cmd}</code>
    <button onClick=${copy}>${copied ? 'Copied' : 'Copy'}</button>
    <button class="primary" disabled=${!dir}
      onClick=${() => app.act(() => request('POST', 'boxes', JSON.stringify({ profile, dir, session })))}>${label}</button>
  </div>`;
}

export const Select = ({ options, value, onChange }) => html`<select onChange=${(e) => onChange(e.target.value)}>
  ${options.map((o) => html`<option value=${o} selected=${o === value}>${o}</option>`)}</select>`;
