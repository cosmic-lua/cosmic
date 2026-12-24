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
  const fit = () => {
    if (seen.scale > 1.01) return;
    const open = PHONE.matches && document.documentElement.clientHeight - seen.height > KEYBOARD_LEAST;
    document.body.classList.toggle('typing', open);
    // iOS may leave an offset behind when the keyboard goes, so none counts then.
    desk.style.setProperty('--seen-top', open ? seen.offsetTop + 'px' : '0px');
    desk.style.setProperty('--seen', open ? seen.height - BAR + 'px' : '100%');
    if (open && seen.offsetTop > 0) scrollTo(0, 0);
    const terminal = document.activeElement?.closest('.term');
    if (terminal) terminal.scrollTop = terminal.scrollHeight;
  };
  for (const what of ['resize', 'scroll']) seen.addEventListener(what, fit);
  PHONE.addEventListener('change', fit);
  addEventListener('focusin', fit);
  fit();
}
