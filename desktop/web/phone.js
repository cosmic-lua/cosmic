// What a phone needs that a computer does not: its keyboard lies over the page, which is not told to be smaller.

/** Where windows have no room beside each other: style.css asks the same. */
export const PHONE = matchMedia('(max-width: 700px), (max-height: 500px) and (pointer: coarse)');

// iOS puts a bar with arrows and a check mark above its keyboard, and no page can take it away. Since iOS 26 the bar floats
// over the page, and what `visualViewport` calls seen goes on behind it: 58 px on an iPhone 17 Pro. Before, the bar was a
// part of the keyboard. That version is told by a CSS feature that came with it, since an installed app does not name it.
const IOS = /iP(hone|ad|od)/.test(navigator.userAgent), BAR = IOS && CSS.supports('animation-timeline: scroll()') ? 60 : 0;
/** Less than this that is not seen is no keyboard. */
const KEYBOARD_LEAST = 120;

/** Keeps `desk` where it can be seen while the keyboard is open, with what is typed at its end. */
export function phone(desk) {
  const seen = window.visualViewport;
  if (!seen) return;
  // iOS makes the page larger when a field with small letters is typed in. This stops that, and not the fingers' own zoom.
  if (IOS) document.querySelector('meta[name=viewport]').content += ', maximum-scale=1';
  let last = '100%';
  const fit = () => {
    if (seen.scale > 1.01) return;
    const open = PHONE.matches && document.documentElement.clientHeight - seen.height > KEYBOARD_LEAST, now = open ? seen.height - BAR + 'px' : '100%';
    document.body.classList.toggle('typing', open);
    desk.style.setProperty('--seen-top', open ? seen.offsetTop + 'px' : '0px');
    desk.style.setProperty('--seen', now);
    // iOS moves the page to show the field, and may leave it moved when the keyboard goes.
    if (seen.offsetTop > 0 || scrollY > 0) scrollTo(0, 0);
    // Not at other times: who has scrolled back reads there.
    const terminal = open && now !== last && document.activeElement?.closest('.term');
    if (terminal) terminal.scrollTop = terminal.scrollHeight;
    last = now;
  };
  for (const what of ['resize', 'scroll']) seen.addEventListener(what, fit);
  PHONE.addEventListener('change', fit);
  addEventListener('resize', fit);
  fit();
}
