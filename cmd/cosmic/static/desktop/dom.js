// What most parts of the page do with its elements.

/** The element `id` of the page. */
export const $ = id => document.getElementById(id);
/** A new element `name` that shows `text`, where there is one, with what `more` gives it. */
export function el(name, text, more = {}) { const node = document.createElement(name); if (text != null) node.textContent = text; return Object.assign(node, more); }
/** A new element `name` with what `more` gives it, which holds `parts`. */
export function made(name, more, ...parts) { const node = Object.assign(document.createElement(name), more); node.append(...parts); return node; }
/** A new element `name` of the class `className`, where there is one, that shows `text`, where there is one. */
export const classed = (name, className, text) => el(name, text, className ? {className} : {});
