// The page index.html: the microphone of the desktop and its engine alone, to try both on a phone. `trial.sh` lays it out.
import {Ear} from './hear.js';
import {hear, ready} from './voice.js';

const log = document.getElementById('log'), tell = line => { log.textContent = `${line}\n${log.textContent}`; };
const ear = new Ear(document.getElementById('text'), async (sound, _type, loaded, signal) => {
  const size = sound.length, kept = await ready(), from = performance.now(), words = await hear(sound, loaded, signal);
  if (words == null) return null;
  tell(`${kept ? 'heard' : 'loaded and heard'} in ${((performance.now() - from) / 1000).toFixed(1)} s, ${Math.ceil(size / 1000)} KB of sound`);
  if (!words) throw new Error('No words were heard.');
  return words;
}, tell);
if (ear.node) document.getElementById('ear').append(ear.node); else tell('This browser does not record.');
tell(navigator.userAgent);
