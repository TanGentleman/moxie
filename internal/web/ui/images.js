// Images: what boxes are made from, whether it is built, and building it.
import { html, useState, request, home, ago } from './lib.js';

const about = {
  ready: 'Built from the Dockerfile below.',
  stale: 'The Dockerfile changed since this was built. The next box rebuilds it.',
  missing: 'Not built yet. The first box builds it.',
};

export function Images({ app }) {
  const { images, home: dir, config } = app.state;
  if (!images) return html`<p class="empty">Images are listed when the container service runs.</p>`;
  return html`
    ${images.map((i) => html`<${Image} key=${i.name} app=${app} image=${i}
      users=${Object.keys(config.profiles).filter((p) => config.profiles[p].image === i.name)} />`)}
    <p class="empty">To add tools, put the lines to add in <code>${home(dir)}/images/NAME.Dockerfile</code>, such as${' '}
      <code>RUN apt-get update && apt-get install -y golang</code>, then pick NAME in a profile.</p>`;
}

function Image({ app, image, users }) {
  const [log, setLog] = useState(null);
  const [busy, setBusy] = useState(false);
  const build = async () => {
    setBusy(true);
    await app.act(async () => {
      const res = await request('POST', `images/${image.name}/build`);
      let text = '';
      for await (const chunk of res.body.pipeThrough(new TextDecoderStream())) setLog((text += chunk));
    });
    setBusy(false);
  };
  return html`<section class="card">
    <header>
      <div><h2>${image.name} <span class="state ${image.state}">${image.state}</span></h2>
        <small>${about[image.state]}${image.state !== 'missing' ? ` ${(image.size / 1e9).toFixed(2)} GB, ${ago(image.created)}.` : ''}
          ${users.length ? ` Used by ${users.join(', ')}.` : ' Not used by a profile.'}</small></div>
      <button class="primary" disabled=${busy} onClick=${build}>${busy ? 'Building…' : image.state === 'ready' ? 'Rebuild' : 'Build'}</button>
      ${image.state !== 'missing' && html`<button class="danger" onClick=${() => app.act(() => request('DELETE', 'images/' + image.name))}>Delete</button>`}
    </header>
    ${log !== null && html`<pre class="log">${log.split('\n').slice(-14).join('\n')}</pre>`}
    <details class="tool"><summary>Dockerfile</summary><pre>${image.dockerfile}</pre></details>
  </section>`;
}
