// Holds the modules that `bin/cosmic js/generate.tl` made to what Node says: `node js/check.mjs [DIR]`.
import assert from 'node:assert/strict'; import crypto from 'node:crypto'; import {readdirSync, readFileSync} from 'node:fs'; import path from 'node:path'; import {pathToFileURL} from 'node:url'; import v8 from 'node:v8'; import vm from 'node:vm';

const dir = path.resolve(process.argv[2] ?? import.meta.dirname + '/out'), load = file => import(pathToFileURL(`${dir}/${file}.js`));
const all = Object.assign({}, ...await Promise.all(readdirSync(dir).filter(file => file.endsWith('.js')).map(file => load(file.slice(0, -3)))));
const {Hash, Key, Cipher, Codec, Password, Jose, Rand, Srp, Webauthn, X509, Bigint, Qr, Csv, Sqlite, Json, Yaml, Regex, Compress, Html, Markdown, Time, Url, Protobuf, Vector, Svg, Stream, Zip, Tar, Mime, Http, Net, Tailnet, Agent, Attachment, Sessions, Image, CosmicError, files} = all;
const bytes = text => new TextEncoder().encode(text), text = data => new TextDecoder().decode(data), same = (a, b) => assert.deepEqual(new Uint8Array(a), new Uint8Array(b));
const fails = (work, kind, words) => assert.throws(work, error => error instanceof CosmicError && error.kind === kind && words.test(error.message) || assert.fail(`${error?.name} ${error?.kind}: ${error?.message}`));

/** Has the browser's part answer, as `answers(url)` says, while `work` runs. */
const served = async (answers, work) => { const own = globalThis.fetch; globalThis.fetch = async (url, how) => answers(url, how); try { return await work(); } finally { globalThis.fetch = own; } };
const after = (ms, value) => new Promise(done => setTimeout(done, ms, value));

const tests = {
  'the program is the one that a browser is to hold it to'() {
    const hash = crypto.createHash('sha256').update(readFileSync(`${dir}/cosmic.wasm`)).digest('base64'); assert(readFileSync(`${dir}/core.js`, 'utf8').includes(`'sha256-${hash}'`));
  },
  'digests and codes are those of Node'() {
    const data = crypto.randomBytes(100_000);
    for (const name of ['sha256', 'sha384', 'sha512', 'sha3-256']) same(Hash.digest(name, data), crypto.createHash(name).update(data).digest());
    same(Hash.hmac('sha256', 'key', data), crypto.createHmac('sha256', 'key').update(data).digest());
    same(Hash.hkdf('sha256', 'key', 'salt', 'info', 42), crypto.hkdfSync('sha256', 'key', 'salt', 'info', 42));
    assert(Hash.sha256('x') instanceof Uint8Array); assert.equal(Hash.hex_sha256('é'), crypto.createHash('sha256').update('é').digest('hex'));
    const h = Hash.hasher('sha256'); h.update('a'); h.update(bytes('b')); same(h.digest(), Hash.sha256('ab')); assert.throws(() => h.digest(), CosmicError);
  },
  'what one side seals the other opens'() {
    const key = Rand.entropy(32), nonce = Rand.entropy(12), sealed = Cipher.seal('chacha20-poly1305', key, nonce, 'hello', 'more');
    const theirs = crypto.createDecipheriv('chacha20-poly1305', key, nonce, {authTagLength: 16});
    theirs.setAAD(Buffer.from('more')); theirs.setAuthTag(sealed.subarray(-16));
    assert.equal(Buffer.concat([theirs.update(sealed.subarray(0, -16)), theirs.final()]).toString(), 'hello');
    assert.equal(text(Cipher.open('chacha20-poly1305', key, nonce, sealed, 'more')), 'hello');
    sealed[0] ^= 1; assert.throws(() => Cipher.open('chacha20-poly1305', key, nonce, sealed, 'more'), CosmicError);
    const a = Rand.entropy(32), b = Rand.entropy(32), mine = Cipher.channel(a, b), other = Cipher.channel(b, a);
    for (const word of ['one', 'two']) assert.equal(text(other.open(mine.seal(word))), word);
  },
  'signatures and shared secrets are those of Node'() {
    for (const [name, digest] of [['ed25519', null], ['p256', 'sha256'], ['rsa', 'sha256']]) {
      const key = Key.generate(name), signature = key.sign('message'), dsaEncoding = 'ieee-p1363';
      assert(crypto.verify(digest, Buffer.from('message'), {key: crypto.createPublicKey(key.pem()), dsaEncoding}, signature), name);
      assert(key.public.verify('message', crypto.sign(digest, Buffer.from('message'), {key: key.pem(), dsaEncoding})), name);
      assert(!key.public.verify('massage', signature)); same(key.public.spki(), crypto.createPublicKey(key.pem()).export({type: 'spki', format: 'der'}));
      assert.equal(Key.decode(key.pem()).public.thumbprint(), key.public.thumbprint());
    }
    const mine = Key.generate('x25519'), theirs = crypto.generateKeyPairSync('x25519'), raw = theirs.publicKey.export({type: 'spki', format: 'der'}).subarray(-32);
    same(mine.agree(Key.public('x25519', raw)), crypto.diffieHellman({privateKey: theirs.privateKey, publicKey: crypto.createPublicKey(mine.pem())}));
    const pq = Key.generate('ml-kem-768'), [ciphertext, secret] = pq.public.encapsulate(); same(pq.decapsulate(ciphertext), secret); assert.equal(ciphertext.length, 1088);
    const dsa = Key.generate('ml-dsa-65'); assert(dsa.public.verify('m', dsa.sign('m')));
  },
  'a secret key shows nothing of itself'() {
    const key = Key.generate('ed25519');
    assert.equal(key.secret, undefined); assert.equal(String(key), 'Key.Secret (ed25519)'); assert.equal(JSON.stringify(key), '{}'); assert.equal(key.alg, 'ed25519'); assert.equal(key.public.bytes.length, 32);
  },
  'passwords, tokens, logins and passkeys'() {
    const kept = Password.hash('hunter2'); assert.equal(Password.verify('hunter2', kept), undefined); assert.throws(() => Password.verify('hunter3', kept), CosmicError);
    const key = Key.generate('p256'), token = Jose.sign(key, {sub: 'me', n: 1, list: [null, true, 1.5]}, {kid: 'k'}), jwk = {...Jose.jwk(key.public, 'k'), alg: 'ES256'};
    const got = Jose.verify(token, [Jose.key(jwk)]); assert.deepEqual(JSON.parse(text(got.payload)), {sub: 'me', n: 1, list: [null, true, 1.5]}); assert.equal(got.kid, 'k');
    const group = {group: Srp.group_3072, hash: 'sha256', rules: 'rfc5054'}, salt = Rand.entropy(16), verifier = Srp.verifier(group, 'me', 'secret', salt);
    const client = Srp.client(group, 'me', 'secret'), server = Srp.server(group, 'me', salt, verifier), mine = client.prove(salt, server.public), theirs = server.verify(client.public, mine.proof);
    same(mine.key, theirs.key); assert(client.verify(theirs.proof));
    assert.equal(Webauthn.challenge().length, 32); same(Bigint.powmod(new Uint8Array([2]), new Uint8Array([10]), new Uint8Array([3, 233])), [23]);
    fails(() => X509.pem_chain('no'), 'other', /./);
  },
  'data'() {
    assert.equal(Qr.decode_text(Qr.text(Qr.encode('héllo'))).text, 'héllo'); assert.match(Qr.svg(Qr.encode('x')), /^<svg/);
    assert.deepEqual(Csv.decode('a,b\n1,"x, y"\n'), [['a', 'b'], ['1', 'x, y']]);
    assert.deepEqual(Yaml.decode('{a: [1, 2.5, ~, {b: false}, ~], __proto__: x, l: [], m: {}}'), JSON.parse('{"a": [1, 2.5, null, {"b": false}, null], "__proto__": "x", "l": [], "m": {}}'));
    assert.equal(Json.encode({b: [], a: {}}), '{"a":{},"b":[]}');
    assert.equal(Yaml.decode('9007199254740993'), 9007199254740993n); assert.equal(Json.encode(9007199254740993n), '9007199254740993');
    assert.deepEqual(Yaml.decode('a: [1, two]\nb: ~\n'), {a: [1, 'two'], b: null});
    const pattern = Regex.compile('(\\w+)@(\\w+)'); assert.equal(pattern.find('to me@here now').text, 'me@here'); assert.equal(pattern.find('nobody'), null);
    const packed = Compress.encode('gzip', 'a'.repeat(1000)); assert(packed.length < 100);
    assert.equal(Html.raw(Html.escape('<b>')), '&lt;b&gt;'); assert.match(Html.raw(Markdown.html('# Hi *you*')), /<h1.*<em>you<\/em>/);
    assert.equal(Codec.base64url(Codec.unhex('fbff')), '-_8');
  },
  'a database'() {
    files.write('/a.csv', 'x'); assert.equal(text(files.read('/a.csv')), 'x'); assert.equal(files.read('/no'), null);
    const db = Sqlite.memory(); db.exec('CREATE TABLE t(a, b)'); db.run('INSERT INTO t VALUES (?, ?)', [1, new Uint8Array([1, 0, 255])]); db.run('INSERT INTO t VALUES (?, ?)', [2.5, null]);
    assert.deepEqual(db.rows('SELECT a, b, ? FROM t ORDER BY a', ['é']), [[1, new Uint8Array([1, 0, 255]), 'é'], [2.5, null, 'é']]);
    const query = db.query('SELECT a FROM t ORDER BY a'), seen = []; for (let row; (row = query.next());) seen.push(row[0]); assert.deepEqual(seen, [1, 2.5]);
    assert.throws(() => db.rows('SELEC'), CosmicError); db[Symbol.dispose ?? Symbol.for('Symbol.dispose')](); assert.throws(() => db.rows('SELECT 1'), CosmicError);
  },
  'a mistake says what is wrong, and the next call works'() {
    assert.throws(() => Hash.digest('md6', 'x'), /Hash\.digest, argument 1: want one of .*got "md6"/); assert.throws(() => Hash.sha256(), /want text or bytes, got nothing/);
    assert.throws(() => Key.generate('rsa', {bit: 2048}), /has no `bit`: it has bits/); assert.throws(() => Key.generate('p256').agree(Key.generate('p256')), /argument 1: want Key\.Public, got/);
    assert.throws(() => Codec.unhex('\ud800'), /surrogate/); fails(() => Codec.unhex('x'), 'other', /./); assert.equal(Codec.hex('a'), '61');
  },
  'a call within what another call is given leaves that one whole'() {
    assert.equal(Hash.blake2s('data', {get size() { Codec.hex('a'); return 16; }}).length, 16);
    assert.equal(Csv.encode([['q'], (function* () { yield Codec.hex('a'); })()]).trim().replace(/\r/, ''), 'q\n61');
    assert.throws(() => Csv.encode([['q'], (function* () { yield Codec.unhex('x'); })()]), CosmicError); assert.equal(Codec.hex('a'), '61');
  },
  'a large call, and one that is too large'() {
    const large = new Uint8Array(100 << 20); large[large.length - 1] = 1;
    same(Hash.sha256(large), crypto.createHash('sha256').update(large).digest());
    const words = 'a'.repeat(90e6); assert.equal(Hash.hex_sha256(words), crypto.createHash('sha256').update(words).digest('hex'));
    assert.throws(() => Hash.sha256(new Uint8Array(1 << 28)), /more than 256 MiB/); assert.equal(Codec.hex('a'), '61');
  },
  'what a value holds is never dropped or rounded'() {
    assert.throws(() => Json.encode([1, , 3]), /\[1\]: want what JSON can say, got nothing/); assert.throws(() => Json.encode(new Map([['a', 1]])), /got Map/);
    assert.throws(() => Json.encode({d: new Date(0)}), /d: want/); assert.throws(() => Json.encode(1, new Map()), /argument 2/);
    assert.throws(() => Json.number_of(9007199254740993n), /9007199254740993 is past/); assert.equal(Json.number_of(1.5), 1.5);
    assert.deepEqual(Json.diff({a: null}, {a: 1}), [{path: '/a', want: null, got: 1}]); assert.deepEqual(Json.diff({}, {a: 1}), [{path: '/a', got: 1}]);
    const loop = []; loop.push(loop); assert.throws(() => Json.encode(loop), error => error instanceof RangeError && error.message.length < 400);
    assert.throws(() => Json.encode({['j'.repeat(1e6)]: () => 1}), error => error instanceof TypeError && error.message.length < 400);
    const grows = [1]; grows[0] = {get x() { grows.push('more'); return 1; }}; assert.deepEqual(Json.diff(grows, [{x: 1}]), []);
    const shrinks = [1, 2]; shrinks[0] = {get x() { shrinks.pop(); return 1; }}; assert.throws(() => Json.encode(shrinks), /\[1\]: want what JSON can say, got nothing/);
  },
  'bytes in lists and unions, and moments'() {
    const [field] = Protobuf.decode(new Uint8Array([0x0a, 2, 255, 254])).unfit(new Map([[1, 0]])); same(field.value, [255, 254]);
    assert(Mime.gzip('a.txt', 'a'.repeat(5000)) instanceof Uint8Array); assert.equal(Mime.gzip('a.png', 'a'), null);
    assert.deepEqual(Sqlite.blob(new Uint8Array([255, 0])), {blob: new Uint8Array([255, 0])});
    const db = Sqlite.memory(), row = new Uint8Array(new Float32Array([1, 0]).buffer); assert(Vector.load(db, 'SELECT 7, ?', [row]));
    const moment = Time.parse_rfc3339('2024-01-01T00:00:00Z'), zone = Time.zone('Europe/Berlin'); assert.equal(moment, 1704067200000000000n);
    assert.equal(Time.format_rfc3339(moment, zone), '2024-01-01T01:00:00+01:00'); assert.equal(Time.civil(moment, zone).hour, 1); assert.equal(zone.name, 'Europe/Berlin');
    assert.equal(Time.civil(moment, Time.UTC).year, 2024); assert.equal(Time.parse_rfc3339_zoned('2024-01-01T01:00:00+01:00').ns, moment);
  },
  'the end of a block closes what is open, and changes no message'() {
    const end = Symbol.dispose ?? Symbol.for('Symbol.dispose'), w = Protobuf.writer(); w.open(3); w.int(1, 5)[end](); w.int(2, 2); w.close();
    assert.equal(Codec.hex(w.encode()[0]), '1a0408051002');
  },
  'cosmic calls functions of the page, which call cosmic'() {
    const word = Regex.compile('\\w+'), db = Sqlite.memory(), mine = new Error('mine'); db.exec('CREATE TABLE t(a)');
    assert.deepEqual(word.replace_with('one two', m => Codec.hex(m.text)), ['6f6e65 74776f', 2]);
    assert.deepEqual([...word.find_all('a bc')].map(m => m.text), ['a', 'bc']); assert.deepEqual([...word.spans('a bc')].map(([start, stop]) => [start, stop]), [[1, 1], [3, 4]]);
    db.transact(() => { db.run('INSERT INTO t VALUES (1)'); }); assert.throws(() => db.transact(() => { db.run('INSERT INTO t VALUES (2)'); throw mine; }), error => error === mine);
    db.transact(() => { assert.throws(() => db.run('nonsense'), CosmicError); db.run('INSERT INTO t VALUES (3)'); }); assert.deepEqual(db.rows('SELECT a FROM t'), [[1], [3]]);
    assert.throws(() => word.replace_with('one', async () => 'x'), /cannot be async/); assert.throws(() => word.replace_with('one', () => 1), /what the function gave: want text or bytes, got number 1/);
    assert.throws(() => word.replace_with('one', () => { throw Symbol('x'); }), error => typeof error === 'symbol'); assert.equal(Codec.hex('a'), '61');
    const maker = Rand.uuid_maker(count => new Uint8Array(count), () => 0); assert.equal(maker(4), '00000000-0000-4000-8000-000000000000'); assert.equal(maker(4), maker(4));
    let inner; db.transact(() => { inner = Rand.uuid_maker(count => new Uint8Array(count), () => 0); }); assert.equal(inner(4), maker(4));
    assert.throws(() => db.transact(() => { throw new Error('a'.repeat(1 << 28)); }), error => error.message.length === 1 << 28); assert.equal(db.in_transaction(), false);
    const pair = new Error('a'.repeat(499) + '😀'); assert.throws(() => db.transact(() => { throw pair; }), error => error === pair); assert.equal(db.in_transaction(), false);
    const again = () => word.replace_with('x', again)[0]; assert.throws(again, /more than 100 deep/); assert.equal(Codec.hex('a'), '61');
  },
  'any number of arguments, and a record for an interface'() {
    assert.equal(Svg.f('{}-{}', 1, 'x'), '1-x'); assert.throws(() => Svg.f('{}-{}', 1, null), /argument 2: value 2 of the last: got null/); assert(Svg.svg(10, 10, null, Svg.el('g', {}, Svg.el('b'), Svg.el('c')), Svg.el('d')));
    assert.equal(Time.from_civil({year: 2024, month: 1, day: 1, hour: 0, minute: 0, second: 0, ns: 0}), 1704067200000000000n);
  },
  'archives, by streams'() {
    const kept = Stream.collect(), zip = Zip.writer(kept), data = crypto.randomBytes(300_000); zip.add_file('a/b.txt', 'héllo'); zip.add_file('c', data); zip.add_file('d', Stream.from_string('streamed'), {size: 8}); zip.close();
    const reader = Zip.open_string(kept.result()), read = name => Stream.read_all(reader.entry(name).open());
    assert.deepEqual(reader.entries().map(one => [one.path, one.kind, one.size]), [['a/b.txt', 'file', 6], ['c', 'file', 300_000], ['d', 'file', 8]]);
    assert.equal(text(read('a/b.txt')), 'héllo'); same(read('c'), data); assert.equal(text(read('d')), 'streamed');
    const tar = Stream.collect(), w = Tar.writer(tar); w.add_dir('x'); w.add_file('x/y', data); w.close();
    const entries = Tar.reader(Stream.from_string(tar.result())), names = []; for (let one; (one = entries.next());) { names.push(one.path); if (one.kind === 'file') same(Stream.read_all(one.open()), data); }
    assert.equal(names.length, 2); assert.throws(() => Zip.writer(Stream.from_string('x')), /want Stream\.Writer, got/);
    const end = Symbol.dispose ?? Symbol.for('Symbol.dispose'), given = Stream.create('/given-up'); given.write('x'); given[end](); assert.equal(files.read('/given-up'), null);
    const sticky = Stream.sticky(kept, 'n'); assert.throws(() => sticky.put('q'), CosmicError); const a = Stream.collect(), fine = Stream.sticky(a, 'n'); fine.put('q'); fine.usable(); fine.close('!'); fine[end](); assert.equal(text(a.result()), 'q!');
    const one = Stream.collect(), two = Stream.collect(), both = Stream.tee(one, two); both.write('q'); both.close(); both[end](); assert.equal(text(one.result()) + text(two.result()), 'qq');
    const stays = Stream.create('/kept'); stays.write('x'); stays.close(); stays[end](); assert.equal(text(files.read('/kept')), 'x');
  },
  async 'a call that waits gives a promise, and holds up no other'() {
    const order = [], ns = 5e9;
    await served(async url => { if (url.endsWith('/slow')) await after(60); return new Response(new Uint8Array([255, +url.endsWith('/slow')])); }, async () => {
      const slow = Http.fetch('https://a.example/slow').then(got => { order.push('slow'); return got; }), quick = Http.get('https://a.example/quick', {timeout_ns: ns}).then(got => { order.push('quick'); return got; });
      assert(slow instanceof Promise); assert.equal(Codec.hex('a'), '61'); order.push('direct');
      const got = await slow; assert.equal(got.status, 200); same(got.body, [255, 1]); same((await quick).body, [255, 0]);
    });
    assert.deepEqual(order, ['direct', 'quick', 'slow']);
    await assert.rejects(served(() => new Response('no', {status: 404}), () => Http.fetch('https://a.example/')), error => error instanceof CosmicError && error.kind !== 'raised' && /status 404: no/.test(error.message));
    await assert.rejects(Http.get('https://a.example/', {timeout_ns: 0}), error => error.kind === 'raised'); await assert.rejects(Http.get('https://a.example/', {}), /timeout_ns: want an integer/);
    await assert.rejects(served(() => after(1000, new Response('late')), () => Http.fetch('https://a.example/', {timeout_ns: 30e6})), error => error.kind === 'timeout');
  },
  async 'a call that is direct and waits says so, and the next ones work'() {
    await served(() => new Response(new ReadableStream({async start(to) { await after(20); to.enqueue(bytes('late')); to.close(); }})), async () => {
      const [one, two] = await Promise.all([1, 2].map(() => Http.open('https://a.example/', {timeout_ns: 5e9}))); assert.equal(one.status, 200);
      fails(() => Stream.read_all(one), 'raised', /Stream\.read_all waits for something, and gives no promise/);
      const db = Sqlite.memory(), word = Regex.compile('.'); assert.throws(() => word.replace_with('x', () => { db.exec('CREATE TABLE t(a)'); return Stream.read_all(one); }), CosmicError);
      assert.equal(Codec.hex('a'), '61'); assert.deepEqual(word.replace_with('ab', m => m.text + '-'), ['a-b-', 2]);
      same(await two.read(), bytes('late')); assert.equal(await two.read(), null); await two.close();
    });
  },
  async 'what waits calls functions of the page, which may be async'() {
    const mine = new Error('mine'), asked = [], ns = 5e9;
    for (const dial of [async (host, port) => { await after(5); asked.push(host, port, Codec.hex('a')); throw mine; }, () => { throw mine; }]) await assert.rejects(Http.get('http://peer:81/', {timeout_ns: ns, dial}), error => error instanceof CosmicError && error.cause === mine && /mine/.test(error.message));
    assert.deepEqual(asked, ['peer', 81, '61']); await assert.rejects(Http.get('http://peer/', {timeout_ns: ns, dial: async () => 1}), /what the function gave: want Net\.Conn, got number 1/);
    const node = await Tailnet.new({ephemeral: true, control_url: 'https://control.example', log: () => {}}); assert.deepEqual(await node.addresses(), []);
    await assert.rejects(node.dial('peer', 80), CosmicError); assert.equal(node[Symbol.dispose ?? Symbol.for('Symbol.dispose')], undefined);
    await node[Symbol.asyncDispose ?? Symbol.for('Symbol.asyncDispose')](); await node[Symbol.asyncDispose ?? Symbol.for('Symbol.asyncDispose')](); await assert.rejects(node.addresses(), /released/);
  },
  async 'an agent takes a turn, with a tool of the page'() {
    const asked = [], seen = [], said = (type, more) => `event: ${type}\ndata: ${JSON.stringify({type, ...more})}\n\n`;
    const reply = (block, delta, stop_reason) => new Response(said('message_start', {message: {id: 'm', role: 'assistant', model: 'm', content: [], usage: {input_tokens: 1}}}) + said('content_block_start', {index: 0, content_block: block}) +
      said('content_block_delta', {index: 0, delta}) + said('content_block_stop', {index: 0}) + said('message_delta', {delta: {stop_reason}, usage: {output_tokens: 1}}) + said('message_stop'), {headers: {'content-type': 'text/event-stream'}});
    const run = async ({a, b}, context) => { await after(5); assert.equal(await context.stopped(), false); return {text: `${a + b}`, is_error: false}; };
    const agent = await Agent.new({cwd: '/', sign: async () => ({'x-api-key': 'k'}), tools: [{name: 'add', snippet: 'Adds', guidelines: [], description: 'Adds a and b.', schema: {type: 'object'}, run}]});
    agent.on = event => { seen.push(event.kind); if (event.kind === 'message') assert.equal(typeof event.at, 'bigint'); }; agent.before = async call => call.input.a === 2 ? null : 'no'; agent.model = 'claude-haiku-5-5';
    await served(async (url, how) => {
      asked.push({headers: new Headers(how.headers), ...JSON.parse(await new Response(how.body).text())});
      return asked.length === 1 ? reply({type: 'tool_use', id: 't', name: 'add', input: {}}, {type: 'input_json_delta', partial_json: '{"a": 2, "b": 3}'}, 'tool_use') : reply({type: 'text', text: ''}, {type: 'text_delta', text: 'five'}, 'end_turn');
    }, () => agent.prompt('2 and 3?'));
    assert.equal(asked[0].headers.get('x-api-key'), 'k'); assert.equal(asked[0].headers.get('anthropic-dangerous-direct-browser-access'), 'true'); assert.equal(asked[0].model, 'claude-haiku-5-5');
    assert.equal(asked[1].messages.at(-1).content[0].content, '5'); assert.equal(agent.on_failed, null); assert.equal(agent.messages.length, 4); assert.equal(agent.messages[3].content[0].text, 'five');
    assert.deepEqual(seen, ['message', 'message', 'request', 'tool', 'result', 'message', 'delta', 'message', 'request', 'text']);
    // One that throws is an error that the model reads, and what is kept goes on in another agent.
    const db = await Sessions.open('/sessions.db'), id = await Sessions.start(db, '/', 'm', 1), big = 9007199254740993n;
    const png = Image.encode({width: 1, height: 1, rgba: new Uint8Array([1, 2, 3, 4])});
    const kept = await Agent.new({cwd: '/', sign: () => ({'x-api-key': 'k'}), db, id, tools: [{name: 'add', snippet: 'Adds', guidelines: [], description: 'Adds.', schema: {type: 'object'}, run() { throw new Error('mine'); }}]});
    asked.length = 0;
    await served(async (url, how) => {
      asked.push(JSON.parse(await new Response(how.body).text()));
      return asked.length === 1 ? reply({type: 'tool_use', id: 't', name: 'add', input: {}}, {type: 'input_json_delta', partial_json: `{"a": ${big}}`}, 'tool_use') : reply({type: 'text', text: ''}, {type: 'text_delta', text: 'ok'}, 'end_turn');
    }, async () => kept.prompt('go', [await Attachment.new(png)]));
    assert.match(asked[1].messages.at(-1).content[0].content, /add raised: .*mine/); assert.equal(asked[0].messages[0].content.find(one => one.type === 'image').source.data, Buffer.from(png).toString('base64'));
    assert.equal(kept.messages[1].content[0].input.a, big); assert.equal((await Sessions.load(db, id)).messages.length, 4); assert.equal(typeof kept.on, 'object'); await kept.close();
    agent.on = null; await agent.close(); await agent[Symbol.asyncDispose ?? Symbol.for('Symbol.asyncDispose')]();
  },
  async 'what a page throws in a task of the library is an uncaught error, and ends nothing'() {
    const mine = new Error('mine'), uncaught = new Promise(done => process.once('uncaughtException', done));
    await Net.with_loopback(() => { throw mine; }, async port => { const conn = await Net.dial('127.0.0.1', port, {timeout_ns: 5e9}); await conn.read(); await conn.close(); });
    assert.equal(await uncaught, mine); assert.equal(Codec.hex('a'), '61');
    // The server ends while the function has not.
    await Net.with_loopback(() => new Promise(() => {}), async port => { await Net.dial('127.0.0.1', port, {timeout_ns: 5e9}); await after(5); }); assert.equal(Codec.hex('a'), '61');
    for (const thrown of [0, null]) await assert.rejects(Http.get('http://peer/', {timeout_ns: 5e9, dial: () => { throw thrown; }}), error => 'cause' in error && error.cause === thrown);
  },
  async 'the functions of the page that nothing holds are let go'() {
    v8.setFlagsFromString('--expose-gc'); let held = 0; const gc = vm.runInNewContext('gc'), count = new FinalizationRegistry(() => { held--; });
    await served(() => new Response('x'), async () => {
      for (let i = 0; i < 20; i++) { const log = () => i; count.register(log); held++; const node = await Tailnet.new({ephemeral: true, control_url: 'https://control.example', log}); await node[Symbol.asyncDispose ?? Symbol.for('Symbol.asyncDispose')](); }
    });
    for (let i = 0; i < 200 && held > 2; i++) { Stream.collect().write('a'.repeat(1 << 20)); gc(); await after(1); }
    assert(held <= 2, `${held} held`);
  },
  async 'what a fetch cut says so'() {
    const got = await served(() => new Response(new Uint8Array(1 << 20)), () => Http.fetch('https://a.example/', {method: 'GET'})); assert.equal(got.cut, true);
    assert.equal('cut' in await served(() => new Response('x'), () => Http.fetch('https://a.example/')), false);
  },
  'every module loads and gives its values'() {
    let count = 0;
    for (const [name, module] of Object.entries(all)) if (/^[A-Z]\w+$/.test(name) && typeof module === 'object') for (const one of Object.keys(module)) { void module[one]; count++; }
    assert(count > 200, `${count}`);
  },
};
/** Cosmic itself, as a page runs it: its commands do what they do elsewhere, and read nothing that the page did not wait for. */
async function tool() {
  const folder = `${dir}/cosmic`, {Host, PartedBytes} = await import(pathToFileURL(`${folder}/host.mjs`)), index = JSON.parse(readFileSync(`${folder}/program/index.json`));
  const count = readdirSync(`${folder}/program`).length - 1, part = number => new Uint8Array(readFileSync(`${folder}/program/${number}.wasm`)), late = [];
  const module = await WebAssembly.compile(readFileSync(`${folder}/core.wasm`)), bytes = new PartedBytes({...index, url: folder}, Array.from({length: index.start}, (_, number) => part(number)));
  bytes.load = url => { const number = Number(/(\d+)\.wasm(\?|$)/.exec(url)[1]); late.push(number); return part(number); };
  const whole = Buffer.alloc(index.size), source = 'local function main(): integer\n  print("ran", 6 * 7)\n  return 3\nend\nreturn main\n'; const given = one => new TextEncoder().encode(one); let said = '';
  const tree = 'local Env = require("cosmic.env")\nlocal One = require("lib.one")\nlocal typed = assert(require("cosmic.stream").read_all(require("cosmic.stream").from_fd(0))):sub(1, -2)\nprint(typed .. " " .. table.concat(arg, "|") .. " " .. tostring(Env.get("COSMIC_RUN_BUILT")) .. " " .. require("cosmic.stream").read_all(require("cosmic.stream").from_fd(3))! .. (if collectgarbage("count") < 4096 then " small" else " large" end))\nrequire("cosmic.proc").exit(2 + One.two)\n';
  const run = async (words, input = '', last = null, more = {}, says = () => {}) => {
    said = ''; late.length = 0;
    const host = new Host({args: ['cosmic', '--database', '/cosmic.db', ...words], env: {HOME: '/root', PWD: '/work', PATH: '/bin'}, out: (_, some) => { said += text(some); says(host); if (last?.test(said)) host.stdin.end(); }, ...more,
      files: {'/cosmic.db': bytes, '/work/good.tl': given(source), '/work/far': given('#!page\n'), '/work/bad.tl': given(source.replace('3', '"3"')), '/tree/main.tl': given(tree), '/tree/word': given('given'), '/tree/lib/one.tl': given('local record One\n  two: integer\nend\nOne.two = 2\nreturn One\n')}});
    host.stdin.opened(); host.stdin.push(given(input)); if (!last) host.stdin.end();
    return host.run(module);
  };
  // A late part costs time alone, so it holds back no release: only the pull request that changes this.
  const slow = (word, late) => { if (late.length) { const why = `${word} loads parts that a page does not wait for (${late}): FIRST of js/generate.tl lacks a module`; if (process.env.GITHUB_REF === 'refs/heads/main') console.log(why); else assert.fail(why); } };
  const runs = [[['--version'], 0, /^cosmic /], [['-e', 'print(1 + 1)'], 0, /^2$/m], [['good.tl'], 3, /^ran\t42$/m], [['check', 'good.tl'], 0, /./], [['check', 'bad.tl'], 1, /integer/],
    [['sh', '-i'], 0, /hello/, 'echo hello\nexit\n'],
    [['machine'], 0, /"output":"Mgo=".*"exit":0/s, '{"id":"1","start":{"words":["-e","print(1 + 1)"]}}\n', /"(exit|error)"/],
    // The first program, by words, has the input and the output of the page.
    [['machine', '/m.db', 'sh', '-c', 'read x; echo "$PWD $x"; exit 4'], 4, /^\/machine typed\n$/, 'typed\n'],
    // With a screen, it draws, and stores what it has once the page's input has ended.
    [['machine', '--screen', '/m.db', 'sh', '-c', `mount /dev/machine/draw /dev/draw; { read id; echo '{"kind":"ready"}' > /dev/draw/$id/data; read x < /dev/draw/$id/data; echo $PWD; mount /dev/machine/prog /prog; mount /dev/machine/cmd /cmd; [ -e /prog/self/status ] && [ -e /cmd/clone ] && echo both; exit 3; } < /dev/draw/clone`], 3, /^{"id":"(\w+)","draw":{"kind":"ready"}}\n\/machine\nboth\n{"id":"\1","eof":true}\n$/, '', /"draw"/]];
  for (const [words, code, says, input, last] of runs) { assert.equal(await run(words, input, last), code, said); assert.match(said, says); slow(words[0], late); }
  // The last program of a shell takes its place, with its number, streams and directory, where the shell has nothing to do after it.
  const pid = 'cosmic -e \'print(require("cosmic.proc").pid(), require("cosmic.env").get("X"), require("cosmic.sys").getcwd())\'';
  for (const [line, same, says] of [[pid, true, '\tnil\t/work\n'], [`f() { (mkdir /in && cd /in && X=1 ${pid} "$@"); }; f a`, true, '\t1\t/in\n'], [`true && if true; then { ${pid}; }; fi`, true, '\tnil\t/work\n'], [`exec ${pid}\n\n`, true, '\tnil\t/work\n'],
    [`${pid}; echo after`, false, '\tnil\t/work\nafter\n'], [`(${pid}); echo after`, false, '\tnil\t/work\nafter\n'], [`trap 'echo bye' EXIT; (${pid})`, false, '\tnil\t/work\nbye\n'], [`! ${pid}`, false, '\tnil\t/work\n', 1], [`${pid} | cat`, false, '\tnil\t/work\n'], [`x=$(${pid}); echo "$x"`, false, '\tnil\t/work\n'],
    [`{ sleep 0.1; echo late; } & ${pid}`, false, '\tnil\t/work\nlate\n'], [`f() { ${pid}; echo in; }; f`, false, '\tnil\t/work\nin\n'], [`for i in 1; do ${pid}; done`, false, '\tnil\t/work\n'], [`${pid} 2>&1`, false, '\tnil\t/work\n']]) {
    assert.equal(await run(['sh', '-c', `echo $$; ${line}`]), line.startsWith('!') ? 1 : 0, said);
    const [, shell, program, rest] = /^(\d+)\n(\d+)([^]*)$/.exec(said) ?? assert.fail(`${line}: ${said}`); assert.deepEqual([line, shell === program, rest], [line, same, says]);
  }
  assert.equal(await run(['sh', '-c', 'cosmic -e \'require("cosmic.proc").exit(5)\'']), 5, said);
  // What the program cannot be given in the shell's place: a file of a volume, or a program that the page runs itself.
  const volume = 'local Child = require("cosmic.child") local Fs = require("cosmic.fs") local safe <close> = assert(require("cosmic.volume").open("/v.db")) assert(safe:mount("/v")) assert(Fs.write("/v/in", "INPUT")) ' +
    'local ran = assert(Child.run({ assert(require("cosmic.proc").executable()), "sh", "-c", [[cosmic -e \'local Fs = require("cosmic.fs") assert(Fs.stdout:write(tostring(Fs.stdin:read(9)!)))\' < /v/in > /v/out]] }, { stderr = "inherit", timeout_ns = 20000000000 })) print(ran.code, assert(Fs.read("/v/out")))';
  assert.equal(await run(['-e', volume]), 0, said); assert.equal(said, '0\tINPUT\n');
  const away = ({program, args}) => (program === '/work/far' || args.includes('far')) && (({said, over}) => ({input() {}, end() { setTimeout(() => { said(1, given('far says\n')); over(5, 0); }); }}));
  assert.equal(await run(['sh', '-c', 'chmod +x far; ./far'], '', null, {away}), 5, said); assert.equal(said, 'far says\n');
  assert.equal(await run(['sh', '-c', 'cosmic far'], '', null, {away}), 5, said); assert.equal(said, 'far says\n');
  // A signal that has come ends the shell, which then starts the program beside it.
  let sent = false; assert.equal(await run(['sh', '-c', `echo first; ${pid}`], '', null, {}, host => { if (!sent) { sent = true; host.guards(15) || host.stop(15); } }), -1, said);
  // A file run in a tree builds first. Its program then starts anew, without the Lua that the build held, some 7 MB; all else is as it was.
  assert.equal(await run(['sh', '-c', 'echo typed | cosmic /tree/main.tl a "b c" 3</tree/word']), 4, said); assert.match(said, /^typed a\|b c nil given small$/m);
  assert(index.start < count / 4, `a page waits for ${index.start} of ${count} parts`);
  assert.equal(bytes.read(whole, 0), index.size); assert.equal(crypto.createHash('sha256').update(whole).digest('hex'), index.sha256);
}
tests['cosmic itself runs from the parts that a page waits for'] = tool;
let bad = 0;
for (const [name, test] of Object.entries(tests)) try { const began = performance.now(); await test(); console.log(`ok   ${name}, ${Math.round(performance.now() - began)} ms`); } catch (error) { bad++; console.log(`FAIL ${name}: ${error.stack}`); }
process.exit(bad ? 1 : 0);
