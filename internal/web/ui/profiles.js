// Profiles: a picture of a kind of box and its way out, edited in place.
import { html, useState, secretsIn, missingFor, defaultProfile, Field, Select } from './lib.js';

export function Profiles({ app, arg }) {
  const { config, images, missingSecrets } = app.state;
  const name = config.profiles[arg] ? arg : defaultProfile(config);
  const p = config.profiles[name];
  const set = (change) => app.edit((c) => change(c.profiles[name]));
  const field = (key, read = (v) => v) => ({ key: name + key, value: p[key], save: (v) => set((q) => (q[key] = read(v))) });
  const models = p.services.filter((s) => config.services[s].pi);
  const held = Object.values(p.env ?? {}).flatMap((v) => secretsIn(v));

  const copy = () => {
    const to = prompt('Name of the new profile', name + '-2');
    if (to && !config.profiles[to]) app.edit((c) => (c.profiles[to] = structuredClone(p))).then(() => (location.hash = 'profiles/' + to));
  };
  const remove = () => confirm(`Delete profile ${name}?`)
    && app.edit((c) => delete c.profiles[name]).then(() => (location.hash = 'profiles'));

  return html`
    <div class="tabs">${Object.keys(config.profiles).map((n) =>
      html`<a href="#profiles/${n}" class=${n === name ? 'on' : ''}>${n}</a>`)}
      <button onClick=${copy}>Duplicate</button>
      ${name !== defaultProfile(config) && html`
        <button onClick=${() => app.edit((c) => (c.default = name))} title="Use it when moxie is run without -p">Make default</button>
        <button class="danger" onClick=${remove}>Delete</button>`}
    </div>
    <${Field} class="about" ...${field('about')} placeholder="What is this profile for?" />
    <div class="flow">
      <section class="card">
        <h3>The box</h3>
        <p><small>A VM with no network card and ${held.length ? `only these keys: ${held.join(', ')}` : 'none of your keys'}. Changes apply to the next box.</small></p>
        <label>Image <${Select} options=${images?.map((i) => i.name) ?? [p.image]} value=${p.image} onChange=${(v) => set((q) => (q.image = v))} /></label>
        <label>Model <${Field} ...${field('model')} placeholder="Pi's choice" /></label>
        <p><small>${models.length ? `SERVICE/MODEL, with a service from: ${models.join(', ')}.` : 'Turn on a service with models first.'}
          ${missingFor(p, app.state).map((s) => html` <a href="#services">Set ${s}</a> to use this model.`)}</small></p>
        <div class="fields">
          <label>CPUs <${Field} type="number" min="1" ...${field('cpus', Number)} /></label>
          <label>Memory <${Field} ...${field('memory')} /></label>
        </div>
        ${Object.entries(p.env ?? {}).map(([k, v]) => html`<p class="chip on">${k}=${v}</p>`)}
      </section>
      <div class="arrow"><span>one socket</span></div>
      <section class="card">
        <h3>The way out: moxie, on this Mac</h3>
        <p><small>Changes apply at once, to running boxes too. Connections already open stay open.</small></p>
        <h4>Services <small>moxie adds the key, if there is one</small></h4>
        <div class="chips">${Object.entries(config.services).map(([s, service]) => {
          const on = p.services.includes(s);
          const missing = secretsIn(service.auth).some((x) => missingSecrets.includes(x));
          return html`<button class="chip ${on ? 'on' : ''}" onClick=${() => set((q) => (q.services = on ? q.services.filter((x) => x !== s) : [...q.services, s]))}>
            ${s}${on && missing && html` <a href="#services" onClick=${(e) => e.stopPropagation()}>no key</a>`}</button>`;
        })}</div>
        <h4>Sites <small>passed through over https, unread</small></h4>
        ${p.offline ? html`<p><small>None. This profile is offline: moxie refuses to add a site, or a service that is not on this Mac.</small></p>`
          : html`<${Hosts} hosts=${p.allow} add=${(host) => app.allow(name, host)} remove=${(host) => set((q) => (q.allow = q.allow.filter((x) => x !== host)))} />`}
        <h4>Everything else</h4>
        <p class="refused">${p.allow.includes('*') ? 'Your Mac, its network and your tailnet are refused, except through a service.' : 'Refused, and listed under the box that asked.'}</p>
      </section>
    </div>`;
}

function Hosts({ hosts, add, remove }) {
  const [text, setText] = useState('');
  const submit = (e) => {
    e.preventDefault();
    if (text.trim()) add(text);
    setText('');
  };
  return html`<div class="chips">
    ${hosts.map((h) => html`<span class="chip on">${h === '*' ? 'any public site' : h}
      <button aria-label="Remove ${h}" onClick=${() => remove(h)}>×</button></span>`)}
    <form onSubmit=${submit}><input value=${text} placeholder="add a site, such as pypi.org or *.npmjs.org" onInput=${(e) => setText(e.target.value)} /></form>
  </div>`;
}
