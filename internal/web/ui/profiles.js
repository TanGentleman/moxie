// Profiles: a picture of a kind of box and its way out, edited in place.
import { html, useState, secretsOf, missingFor, Select } from './lib.js';

export function Profiles({ app, arg }) {
  const { config, images } = app.state;
  const name = config.profiles[arg] ? arg : 'default';
  const p = config.profiles[name];
  const set = (change) => app.edit((c) => change(c.profiles[name]));
  const field = (key, read = (v) => v) => ({ value: p[key] ?? '', onChange: (e) => set((q) => (q[key] = read(e.target.value))) });

  const copy = () => {
    const to = prompt('Name of the new profile', name + '-2');
    if (to && !config.profiles[to]) app.edit((c) => (c.profiles[to] = structuredClone(p))).then(() => app.go('profiles/' + to));
  };
  const remove = () => confirm(`Delete profile ${name}?`)
    && app.edit((c) => delete c.profiles[name]).then(() => app.go('profiles'));

  return html`
    <div class="tabs">${Object.keys(config.profiles).map((n) =>
      html`<a href="#profiles/${n}" class=${n === name ? 'on' : ''}>${n}</a>`)}
      <button onClick=${copy}>Duplicate</button>
      ${name !== 'default' && html`<button class="danger" onClick=${remove}>Delete</button>`}
    </div>
    <input class="about" ...${field('about')} placeholder="What is this profile for?" />
    <div class="flow">
      <section class="card">
        <h3>The box</h3>
        <p><small>A VM with no network card and none of your keys. Changes apply to the next box.</small></p>
        <label>Image <${Select} options=${images?.map((i) => i.name) ?? [p.image]} value=${p.image} onChange=${(v) => set((q) => (q.image = v))} /></label>
        <label>Model <input ...${field('model')} placeholder="Pi's choice" /></label>
        <p><small>One of ${p.services.filter((s) => config.services[s].pi).join(', ')}, then / and its name for the model.
          Empty lets Pi pick. ${missingFor(p, app.state).map((s) => html`<a href="#services">Set ${s}</a> to use this one.`)}</small></p>
        <div class="fields">
          <label>CPUs <input type="number" min="1" ...${field('cpus', Number)} /></label>
          <label>Memory <input ...${field('memory')} /></label>
        </div>
        ${Object.entries(p.env ?? {}).map(([k, v]) => html`<p class="chip on">${k}=${v}</p>`)}
      </section>
      <div class="arrow"><span>one socket</span></div>
      <section class="card">
        <h3>The way out: pic, on this Mac</h3>
        <p><small>Changes apply at once, to running boxes too.</small></p>
        <h4>Services <small>pic adds the key; the box never sees it</small></h4>
        <div class="chips">${Object.entries(config.services).map(([s, service]) => {
          const on = p.services.includes(s);
          const missing = secretsOf(service, app.state).some((x) => !x.set);
          return html`<button class="chip ${on ? 'on' : ''}" onClick=${() => set((q) => (q.services = on ? q.services.filter((x) => x !== s) : [...q.services, s]))}>
            ${s}${on && missing && html` <a href="#services" onClick=${(e) => e.stopPropagation()}>no key</a>`}</button>`;
        })}</div>
        <h4>Sites <small>passed through over https, unread</small></h4>
        <${Hosts} hosts=${p.allow} set=${(allow) => set((q) => (q.allow = allow))} />
        <h4>Everything else</h4>
        <p class="refused">${p.allow.includes('*') ? 'Your Mac, its network and your tailnet are refused.' : 'Refused, and listed under the box that asked.'}</p>
      </section>
    </div>`;
}

function Hosts({ hosts, set }) {
  const [text, setText] = useState('');
  const add = (e) => {
    e.preventDefault();
    const host = text.trim().toLowerCase().replace(/^https?:\/\//, '').replace(/[/:].*$/, '');
    if (host && !hosts.includes(host)) set([...hosts, host]);
    setText('');
  };
  return html`<div class="chips">
    ${hosts.map((h) => html`<span class="chip on">${h === '*' ? 'any public site' : h}
      <button aria-label="Remove ${h}" onClick=${() => set(hosts.filter((x) => x !== h))}>×</button></span>`)}
    <form onSubmit=${add}><input value=${text} placeholder="add a site, such as pypi.org or *.npmjs.org" onInput=${(e) => setText(e.target.value)} /></form>
  </div>`;
}
