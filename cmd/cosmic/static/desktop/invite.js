// A link that brings a key to join a tailnet with:
//   https://use.cosmic.as/#auth-key=KEY&login-server=https://headscale.example.com&control-key=mkey:…
// What follows the # is sent to no server. It leaves the address bar before anything else of the page runs, and is given
// once. The browser itself may still hold it, in its history and in what it tells this page of its own loading: a key for
// a link lives short and serves once.
let held = null;
function take() {
  if (!/[#&]auth-key=/.test(location.hash)) return;
  held = new URLSearchParams(location.hash.slice(1));
  history.replaceState(history.state, '', location.pathname + location.search);
}
take();
/** Whether a link's words wait here, which a reload would lose. */
export const waiting = () => held !== null;

const LOOPBACK = /^(127\.0\.0\.1|localhost)$/;
/** Tells `asks` once a link is there, now or later. */
export function invitations(asks) {
  if (held) asks();
  addEventListener('hashchange', () => { take(); if (held) asks(); });
}
/** The link's words, once: `{key, server, control}`, null for none. It throws where they are not what a link may say. */
export function invitation() {
  const words = held; held = null;
  if (!words) return null;
  const key = words.get('auth-key'), control = words.get('control-key') ?? undefined, given = words.get('login-server') ?? undefined;
  if (!/^[\w-]{8,300}$/.test(key)) throw new Error('its key is no key');
  if (control !== undefined && !/^mkey:[\da-f]{64}$/.test(control)) throw new Error("the control server's key in it is no key");
  if (given === undefined) return {key};
  const server = URL.canParse(given) ? new URL(given) : null;
  if (!server || !(server.protocol === 'https:' || (server.protocol === 'http:' && LOOPBACK.test(server.hostname))) || server.username || server.password || server.pathname !== '/' || server.search || server.hash) throw new Error('its control server is no https address');
  return {key, server: server.origin, control};
}
