// TODO: no job of CI runs this; the workflow that is to publish the modules shall, before it does.
// Holds the modules that `bin/cosmic js/generate.tl` made to what Node says: `node js/check.mjs [DIR]`.
import assert from 'node:assert/strict'; import crypto from 'node:crypto'; import {readdirSync} from 'node:fs'; import path from 'node:path'; import {pathToFileURL} from 'node:url';

const dir = path.resolve(process.argv[2] ?? import.meta.dirname + '/out'), load = file => import(pathToFileURL(`${dir}/${file}.js`));
const all = Object.assign({}, ...await Promise.all(readdirSync(dir).filter(file => file.endsWith('.js')).map(file => load(file.slice(0, -3)))));
const {Hash, Key, Cipher, Codec, Password, Jose, Rand, Srp, Webauthn, X509, Bigint, Qr, Csv, Sqlite, Json, Yaml, Regex, Compress, Html, Markdown, Time, Url, Protobuf, Vector, Mime, CosmicError, files} = all;
const bytes = text => new TextEncoder().encode(text), text = data => new TextDecoder().decode(data), same = (a, b) => assert.deepEqual(new Uint8Array(a), new Uint8Array(b));
const fails = (work, kind, words) => assert.throws(work, error => error instanceof CosmicError && error.kind === kind && words.test(error.message) || assert.fail(`${error?.name} ${error?.kind}: ${error?.message}`));

const tests = {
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
    assert.throws(() => Yaml.decode('9007199254740993'), RangeError); assert.equal(Json.encode(9007199254740993n), '9007199254740993');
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
  'every module loads and gives its values'() {
    let count = 0;
    for (const [name, module] of Object.entries(all)) if (/^[A-Z]\w+$/.test(name) && typeof module === 'object') for (const one of Object.keys(module)) { void module[one]; count++; }
    assert(count > 200, `${count}`);
  },
};
let bad = 0;
for (const [name, test] of Object.entries(tests)) try { const began = performance.now(); test(); console.log(`ok   ${name}, ${Math.round(performance.now() - began)} ms`); } catch (error) { bad++; console.log(`FAIL ${name}: ${error.stack}`); }
process.exit(bad ? 1 : 0);
