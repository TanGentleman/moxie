// Services: the APIs boxes may use through pic, and the keys pic adds.
import { html, useState, request, secretsOf } from './lib.js';

export function Services({ app }) {
  const { config } = app.state;
  return html`
    <p class="empty">pic adds these keys to requests on their way out. Boxes never hold them, and this page cannot show them again.</p>
    ${Object.entries(config.services).map(([name, s]) => html`<section class="card service">
      <div><h2>${name}</h2><small>${s.upstream}</small></div>
      <small class="kind">${[s.pi && 'Pi models', s.git && 'git clone and push'].filter(Boolean).join(', ')}</small>
      <div class="keys">${secretsOf(s, app.state).map((k) => html`<${Key} app=${app} ...${k} />`)}
        ${s.pi?.models?.length > 0 && html`<${Server} app=${app} name=${name} service=${s} />`}
        ${!s.auth && html`<small>needs no key</small>`}</div>
    </section>`)}`;
}

// A model server of your own: where it listens and what it calls its model.
function Server({ app, name, service }) {
  const model = service.pi.models[0];
  const field = (value, change) => ({ value, onChange: (e) => app.edit((c) => change(c.services[name], e.target.value.trim(), c)) });
  return html`<div class="fields">
    <label class="grow">Address <input ...${field(service.upstream, (s, v) => (s.upstream = v))} /></label>
    <label>Model <input ...${field(model.id, (s, v, c) => {
      s.pi.models[0].id = v;
      for (const p of Object.values(c.profiles)) if (p.model === `${name}/${model.id}`) p.model = `${name}/${v}`;
    })} /></label>
    <label>Context <input type="number" ...${field(model.contextWindow, (s, v) => (s.pi.models[0].contextWindow = Number(v)))} /></label>
  </div>`;
}

function Key({ app, name, set }) {
  const [value, setValue] = useState('');
  const save = (v) => app.act(() => request('PUT', 'secrets/' + name, v)).then(() => setValue(''));
  return html`<form onSubmit=${(e) => { e.preventDefault(); if (value) save(value.trim()); }}>
    <span class="state ${set ? 'ready' : 'missing'}">${set ? 'key set' : 'no key'}</span>
    <input type="password" autocomplete="off" aria-label=${name} placeholder=${name} value=${value} onInput=${(e) => setValue(e.target.value)} />
    <button class="primary" disabled=${!value}>Save</button>
    ${set && html`<button type="button" class="danger" onClick=${() => save('')}>Remove</button>`}
  </form>`;
}
