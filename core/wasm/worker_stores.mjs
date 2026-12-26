// The stores of Cloudflare's that a Worker is given (its D1 databases and KV namespaces), at an address that its program alone
// knows (worker.mjs), in the words of Cloudflare's own API: cosmic/cloudflare/ is the client of both.

export const HOST = 'stores.internal';

const json = (result, more) => Response.json({success: true, errors: [], result, ...more});
const refusal = (status, message) => Response.json({success: false, errors: [{message}], result: null}, {status});

/** `/raw` of D1: one statement with its rows, or a batch, in one transaction, with what each did. */
async function d1(database, request) {
  const {sql, params, batch} = await request.json();
  if (batch) {
    const done = await database.batch(batch.map(one => database.prepare(one.sql).bind(...one.params)));
    return json(done.map(({meta}) => ({success: true, meta: {changes: meta.changes, last_row_id: meta.last_row_id}})));
  }
  const near = request.headers.has('x-stale') ? database.withSession('first-unconstrained') : database;
  const rows = await near.prepare(sql).bind(...params).raw();
  return json([{success: true, results: {rows}}]);
}

async function kv(space, request, path, query) {
  if (path === 'keys') {
    const said = await space.list({prefix: query.get('prefix') || null, cursor: query.get('cursor') || null});
    return json(said.keys.map(({name}) => ({name})), {result_info: {cursor: said.list_complete ? '' : said.cursor}});
  }
  const key = decodeURIComponent(/^values[/]([^/]+)$/.exec(path)[1]);
  if (request.method === 'GET') {
    const value = await space.get(key, 'stream');
    return value === null ? refusal(404, 'key not found') : new Response(value);
  }
  if (request.method === 'DELETE') await space.delete(key);
  else if (request.method !== 'PUT') return refusal(405, `no ${request.method} here`);
  else await space.put(key, await request.arrayBuffer(), query.has('expiration_ttl') ? {expirationTtl: Number(query.get('expiration_ttl'))} : {});
  return json({});
}

/** The stores among the bindings `env`: `words`, the variables that tell the program of them, and `fetch`, which answers a request
 *  at `HOST` that proves with `words` that it is the program's own, and not one that somebody has it make. */
export function stores(env) {
  const key = crypto.randomUUID() + crypto.randomUUID(), at = {d1: {}, kv: {}}, words = {};
  for (const [name, bound] of Object.entries(env)) {
    const kind = typeof bound?.prepare === 'function' ? 'd1' : typeof bound?.getWithMetadata === 'function' ? 'kv' : null;
    if (!kind) continue;
    at[kind][name] = bound;
    words[name] = `https://${HOST}/${kind}/${name}`;
    words.CLOUDFLARE_STORES_KEY = key;
  }
  return {words, async fetch(url, how) {
    const request = new Request(url, how), {pathname, searchParams} = new URL(url), [, kind, name, path] = /^[/](d1|kv)[/]([^/]+)[/](.*)$/.exec(pathname) ?? [];
    if (request.headers.get('authorization') !== `Bearer ${key}`) return refusal(403, 'not a request of the program itself');
    const bound = Object.hasOwn(at, kind ?? '') && Object.hasOwn(at[kind], name) ? at[kind][name] : null;
    if (!bound) return refusal(404, 'no such store');
    try { return await (kind === 'd1' ? d1(bound, request) : kv(bound, request, path, searchParams)); } catch (error) { return refusal(400, error.message); }
  }};
}
