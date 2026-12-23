// The shell: navigation, the state every page reads, and errors.
import { html, render, useState, useEffect, getJSON, request } from './lib.js';
import { Boxes } from './boxes.js';
import { Sessions } from './sessions.js';
import { Profiles } from './profiles.js';
import { Images } from './images.js';
import { Services } from './services.js';

const pages = { boxes: Boxes, sessions: Sessions, profiles: Profiles, images: Images, services: Services };

let edits = Promise.resolve();

function App() {
  const [state, setState] = useState(null);
  const [error, setError] = useState('');
  const [route, setRoute] = useState(location.hash.slice(1) || 'boxes');

  const refresh = () => getJSON('state').then(setState, (e) => setError(e.message));
  const app = {
    state,
    refresh,
    go: (to) => (location.hash = to),
    // Do something that may fail, then show the result.
    act: async (what) => {
      setError('');
      try { await what(); } catch (e) { setError(e.message); }
      await refresh();
    },
    // Change config.json; the server refuses an invalid one. Edits queue, and
    // each starts from the file as it is, so none undoes another.
    edit: (change) => app.queue(async () => {
      const config = await getJSON('config');
      change(config);
      await request('PUT', 'config', JSON.stringify(config));
    }),
    allow: (profile, host) => app.queue(() => request('POST', `profiles/${profile}/allow`, host)),
    queue: (what) => (edits = edits.then(() => app.act(what))),
  };

  useEffect(() => {
    addEventListener('hashchange', () => setRoute(location.hash.slice(1)));
    refresh();
    const timer = setInterval(() => document.hidden || refresh(), 2000);
    return () => clearInterval(timer);
  }, []);

  const [page, ...rest] = route.split('/');
  const Page = pages[page] ?? Boxes;
  return html`
    <nav>
      <a class="brand" href="#boxes"><img src="icon.svg" alt="" />pic</a>
      ${Object.keys(pages).map((p) => html`<a href="#${p}" class=${p === page ? 'on' : ''}>${p}
        ${p === 'boxes' && state?.boxes?.length > 0 && html`<b>${state.boxes.length}</b>`}</a>`)}
    </nav>
    <main>
      ${error && html`<p class="banner bad" onClick=${() => setError('')}>${error}</p>`}
      ${state?.backendError && html`<p class="banner warn">${state.backendError}</p>`}
      ${state && html`<${Page} app=${app} arg=${decodeURIComponent(rest.join('/'))} />`}
    </main>`;
}

render(html`<${App} />`, document.body);
