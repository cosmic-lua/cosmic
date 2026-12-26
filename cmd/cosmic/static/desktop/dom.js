// What most parts of the page do with its elements.

/** The element `id` of the page. */
export const $ = id => document.getElementById(id);
/** A new element `name` that shows `text`, where there is one, with what `more` gives it. */
export function el(name, text, more = {}) { const node = document.createElement(name); if (text != null) node.textContent = text; return Object.assign(node, more); }
