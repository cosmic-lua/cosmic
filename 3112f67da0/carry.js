// Takes the desktop elsewhere: `cosmic download` saves a cosmic with all of it inside, sealed (cmd/cosmic/tabos/carry.tl), and the
// page of `cosmic desktop`, served from such a file, opens it in a browser that has no desktop of its own there.
import {beside} from './parts.js';
const NAME = 'my-cosmic', WORK = '/tmp';
const el = (name, text, more = {}) => Object.assign(document.createElement(name), text === undefined ? {} : {textContent: text}, more);
async function bytes(name) {
  const answer = await fetch(beside(name));
  if (!answer.ok) throw new Error(`${name} did not load (${answer.status})`);
  return new Uint8Array(await answer.arrayBuffer());
}

/** Makes the file: a Blob, and the key that opens it. `program` is cosmic's (parts.js), and `alone` does the work that it is given
 *  once all is loaded. */
export async function pack(cosmic, program, alone) {
  const [head] = await Promise.all([bytes('launcher.bin'), program.ready()]);
  return alone(async () => {
    const {key, blob} = await cosmic('download', {work: WORK, give: {[WORK + '/launcher']: head, [WORK + '/cosmic.db']: {index: program.index, parts: program.parts}}});
    return {key, file: blob};
  });
}

/** Shows the key once, over all windows, and saves the file: resolves with whether it was saved once the person is done. The key is on
 *  no terminal, as an agent reads those. */
export function hand({key, file}) {
  const url = URL.createObjectURL(file), box = el('dialog', undefined, {id: 'carry'}), said = el('p', undefined, {role: 'status'});
  let saved = false;
  const save = el('a', `Save the file (${Math.ceil(file.size / 1e6)} MB)`, {href: url, download: NAME, className: 'main', onclick: () => { saved = true; said.textContent = `Where you want to go on, on a Mac or on Linux: sh ${NAME} desktop`; }});
  const copy = el('button', 'Copy the key', {onclick: () => navigator.clipboard.writeText(key).then(() => { copy.textContent = 'Copied'; }, () => { said.textContent = 'The browser did not let the page copy it: select it.'; })});
  const done = el('button', 'Done', {onclick: () => box.close()});
  const tools = el('div', undefined, {className: 'answers'});
  tools.append(copy, save, done);
  box.append(el('h1', 'Your desktop, in one file'), el('p', 'This key opens it. Keep it in your password manager: it is shown only now, and without it nobody can open the file.'), el('code', key), tools, said);
  document.body.append(box); box.showModal();
  return new Promise(over => box.addEventListener('close', () => { box.remove(); setTimeout(() => URL.revokeObjectURL(url), 60_000); over(saved); }));
}

/** Asks which desktop goes on, this one or the one that another device saved `at` that time, and does `act` with whether it is the other: resolves once
 *  that is done, or once the person puts it off. */
export function choose({at, changed}, act) {
  const box = el('dialog', undefined, {id: 'carry'}), said = el('p', undefined, {role: 'status'}), tools = el('div', undefined, {className: 'answers'});
  const both = [['Go on with that one', true, 'main'], ['Keep this one', false, '']].map(([text, theirs, className]) => el('button', text, {className, onclick: async () => {
    for (const one of both) one.disabled = true;
    said.textContent = 'One moment.';
    try { await act(theirs); box.close(); } catch (error) { said.textContent = error.message; for (const one of both) one.disabled = false; }
  }}));
  tools.append(...both);
  box.append(el('h1', 'Another device saved this desktop'), el('p', `That was at ${new Date(at).toLocaleString()}. ${changed ? 'This one changed too, or the store does not know. The files that changed on the one you leave are kept in a folder.' : 'Nothing changed here since.'}`), tools, said);
  document.body.append(box); box.showModal();
  return new Promise(over => box.addEventListener('close', () => { box.remove(); over(); }));
}

/** Asks for the key of the carried desktop at the page's gate, and opens it, or the person begins with an empty one. `name` names that desktop, and `seal`
 *  makes a passkey for what comes, where the browser has them. */
export function unpack(cosmic, {name, act, say, seal}) {
  return new Promise(over => {
    const key = el('input', undefined, {type: 'password', autocomplete: 'off', placeholder: 'xxxxx-xxxxx-xxxxx-xxxxx-xxxxx', ariaLabel: 'The key of the desktop'});
    const bare = seal ? el('button', 'Open without a passkey') : null, none = el('button', 'Begin with an empty one'), all = [key, act, none, ...(bare ? [bare] : [])];
    const end = () => { for (const one of all) if (one !== act) one.remove(); act.disabled = false; over(); };
    const open = async sealed => {
      for (const one of all) one.disabled = true;
      say('');
      try {
        const ask = {work: WORK, key: key.value, give: {[WORK + '/state.sealed']: await bytes('state.sealed')}};
        // The key alone first, so that no passkey is made for one that opens nothing.
        await cosmic('unpack', ask);
        if (sealed) await seal();
        await cosmic('unpack', {...ask, name});
        return end();
      } catch (error) { say(error.message); }
      for (const one of all) one.disabled = false;
      key.focus();
    };
    act.textContent = seal ? 'Open, sealed by a passkey here' : 'Open'; act.hidden = act.disabled = false; act.onclick = () => open(!!seal);
    key.onkeydown = event => { if (event.key === 'Enter') act.click(); };
    if (bare) bare.onclick = () => open(false);
    none.onclick = end;
    act.before(key); act.after(...(bare ? [bare] : []), none);
    key.focus();
  });
}
