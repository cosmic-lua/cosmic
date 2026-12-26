// What the page and its workers do alike with bytes and files.

/** The page keeps a symbolic link as a file of its target, with this mode, as git does. */
export const LINK = 0o120777;
/** The bytes of `text`, which is base64. */
export const from64 = text => Uint8Array.fromBase64?.(text) ?? Uint8Array.from(atob(text), c => c.charCodeAt(0));
/** `bytes` as base64. */
export function to64(bytes) {
  if (bytes.toBase64) return bytes.toBase64();
  let text = '';
  for (let i = 0; i < bytes.length; i += 32768) text += String.fromCharCode(...bytes.subarray(i, i + 32768));
  return btoa(text);
}
