// Services: the APIs boxes may use through moxie, and the keys moxie adds.
import { html, useState, request, secretsIn, Field } from './lib.js';

export function Services({ app }) {
  const { config } = app.state;
  const inBoxes = [...new Set(Object.values(config.profiles).flatMap((p) => Object.values(p.env ?? {})).flatMap((v) => secretsIn(v)))];
  return html`
    <p class="empty">moxie adds these keys to requests after they leave the box. This page cannot show a saved key.</p>
    ${Object.entries(config.services).map(([name, s]) => html`<section class="card service">
      <div><h2>${name}</h2><small>${s.upstream}</small></div>
      <small>${[s.pi && 'Pi models', s.git && 'git clone and push'].filter(Boolean).join(', ')}</small>
      <div class="keys">${secretsIn(s.auth).map((k) => html`<${Key} app=${app} name=${k} />`)}
        ${s.pi?.models?.length > 0 && html`<${Server} app=${app} name=${name} service=${s} />`}
        ${!s.auth && !s.pi?.models && html`<small>needs no key</small>`}</div>
    </section>`)}
    ${inBoxes.length > 0 && html`<section class="card service">
      <div><h2>In boxes</h2><small>A profile's env puts these in its boxes.</small></div><span />
      <div class="keys">${inBoxes.map((k) => html`<${Key} app=${app} name=${k} />`)}</div>
    </section>`}`;
}

// A model server of your own: where it listens and what it calls its model.
function Server({ app, name, service }) {
  const model = service.pi.models[0];
  const set = (change) => app.edit((c) => change(c.services[name], c));
  const auth = `Authorization: Bearer $${name.toUpperCase().replaceAll('-', '_')}_API_KEY`;
  return html`<div class="fields">
    <label class="grow">Address <${Field} value=${service.upstream} save=${(v) => set((s) => (s.upstream = v))} /></label>
    <label>Model <${Field} value=${model.id} save=${(v) => set((s, c) => {
      s.pi.models[0].id = v;
      for (const p of Object.values(c.profiles)) if (p.model === `${name}/${model.id}`) p.model = `${name}/${v}`;
    })} /></label>
    <label title="In tokens, no more than the server gives. Pi needs 32768 or more to work well.">Context <${Field} type="number" min="1" value=${model.contextWindow} save=${(v) => set((s) => (s.pi.models[0].contextWindow = Number(v)))} /></label>
  </div>
  <p>${service.auth
    ? service.auth === auth && html`<button onClick=${() => set((s) => delete s.auth)}>It needs no key</button>`
    : html`<small>needs no key</small> <button onClick=${() => set((s) => (s.auth = auth))}>It needs one</button>`}</p>`;
}

function Key({ app, name }) {
  const set = !app.state.missingSecrets.includes(name);
  const [value, setValue] = useState('');
  const save = (v) => app.act(() => request('PUT', 'secrets/' + name, v)).then(() => setValue(''));
  return html`<form onSubmit=${(e) => { e.preventDefault(); if (value) save(value.trim()); }}>
    <span class="state ${set ? 'ready' : 'missing'}">${set ? 'key set' : 'no key'}</span>
    <input type="password" autocomplete="off" aria-label=${name} placeholder=${name} value=${value} onInput=${(e) => setValue(e.target.value)} />
    <button class="primary" disabled=${!value}>Save</button>
    ${set && html`<button type="button" class="danger" onClick=${() => save('')}>Remove</button>`}
  </form>`;
}
