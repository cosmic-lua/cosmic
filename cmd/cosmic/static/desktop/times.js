// The times in a page of Markdown: how long ago each was, and the whole time on a hover or a press.
const UNITS = [['y', 365 * 864e5], ['mo', 365 / 12 * 864e5], ['d', 864e5], ['h', 36e5], ['m', 6e4]];
/** How far `at` is from `now`, both in ms, in its one or two largest units: "1h2m ago", "in 3d", "now". */
export function relative(at, now) {
  let left = Math.abs(now - at);
  const first = UNITS.findIndex(([, ms]) => left >= ms);
  if (first < 0) return 'now';
  const said = UNITS.slice(first, first + 2).map(([unit, ms]) => { const n = Math.floor(left / ms); left -= n * ms; return n ? n + unit : ''; }).join('');
  return at > now ? `in ${said}` : `${said} ago`;
}
const whole = new Intl.DateTimeFormat(undefined, {dateStyle: 'full', timeStyle: 'short'});
let timer = 0;
const tell = button => { const at = Date.parse(button.parentNode.dateTime); button.textContent = button.dataset.whole ? whole.format(at) : relative(at, Date.now()); };
/** Has each time of `page` say how long ago it was. One that is no time, such as the 30th of February, stays as it is written. */
export function timed(page) {
  for (const time of page.querySelectorAll('time[datetime]')) {
    const at = Date.parse(time.dateTime), day = time.dateTime.slice(0, 10);
    // Date.parse takes the 30th of February for the 2nd of March.
    if (Number.isNaN(at) || !new Date(day).toISOString().startsWith(day)) continue;
    const button = document.createElement('button');
    Object.assign(button, {className: 'when', title: whole.format(at), onclick: () => { if (button.dataset.whole) delete button.dataset.whole; else button.dataset.whole = '1'; tell(button); }});
    time.replaceChildren(button); tell(button);
    timer ||= setInterval(() => {
      const all = document.querySelectorAll('time > button.when');
      if (!all.length) { clearInterval(timer); timer = 0; }
      for (const one of all) tell(one);
    }, 2e4);
  }
}
