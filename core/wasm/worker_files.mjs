// The files of a program that runs in a Durable Object at Cloudflare (worker.mjs), kept in the object's own SQLite: a store as
// `PrivateFiles` of host.mjs is, mounted by `Host.mount`. A file is a row, and its bytes are rows of 64 KiB.
//
// What the program writes waits in memory until `commit`, which puts all of it in place or none. So what is kept is what the
// program's files were at one moment, as if the machine had stopped there, and a sync has nothing to do. The host commits
// where the program waits, and worker.mjs before anything that the program says goes out.

const BLOCK = 1 << 16;
/** How many blocks written wait for a commit at most, and how many are held in memory, of the 128 MB that an object has. */
const DIRTY_MOST = 128, HELD_MOST = 384;

class Bytes {
  /** `cut`: the first block that is not to be read of the store, as a commit is to take it and those behind it away. */
  constructor(files, {id, path, kind, mode, size}, cut = 0) {
    Object.assign(this, {files, id, path, kind, mode: mode ?? undefined, size, cut, blocks: new Map(), dirty: new Set()});
  }
  block(number) {
    let block = this.blocks.get(number);
    if (block) return block;
    block = new Uint8Array(BLOCK);
    if (number < this.cut) for (const {data} of this.files.sql.exec('SELECT data FROM blocks WHERE file = ? AND number = ?', this.id, number)) block.set(new Uint8Array(data));
    this.blocks.set(number, block);
    this.files.hold(this, number);
    return block;
  }
  read(into, at) {
    const end = Math.min(at + into.length, this.size);
    let done = 0;
    while (at + done < end) {
      const from = (at + done) % BLOCK, length = Math.min(BLOCK - from, end - at - done);
      into.set(this.block(Math.floor((at + done) / BLOCK)).subarray(from, from + length), done);
      done += length;
    }
    return done;
  }
  write(from, at) {
    let done = 0;
    while (done < from.length) {
      const number = Math.floor((at + done) / BLOCK), to = (at + done) % BLOCK, part = from.subarray(done, done + BLOCK - to);
      this.block(number).set(part, to);
      done += part.length;
      this.size = Math.max(this.size, at + done);
      this.files.change(this, number);
    }
    return done;
  }
  resize(size) {
    if (size < this.size) {
      const last = Math.ceil(size / BLOCK);
      for (const number of [...this.blocks.keys()]) if (number >= last) { this.blocks.delete(number); this.dirty.delete(number); }
      this.cut = Math.min(this.cut, last);
      if (size % BLOCK > 0) {
        this.block(last - 1).fill(0, size % BLOCK);
        this.size = size;
        this.files.change(this, last - 1);
      }
    }
    this.size = size;
    this.files.change(this);
  }
  flush() {}
}

export class DurableFiles {
  /** `storage` is the object's, `ctx.storage`. */
  constructor(storage) {
    Object.assign(this, {storage, sql: storage.sql, named: new Map(), changed: new Set(), held: new Map(), waiting: 0, next: 1});
    this.sql.exec('CREATE TABLE IF NOT EXISTS files (id INTEGER PRIMARY KEY, path TEXT NOT NULL, kind TEXT NOT NULL, mode INTEGER, size INTEGER NOT NULL)');
    this.sql.exec('CREATE TABLE IF NOT EXISTS blocks (file INTEGER, number INTEGER, data BLOB NOT NULL, PRIMARY KEY (file, number)) WITHOUT ROWID');
    // Those of a file that had no name any more, and was open as the object ended.
    this.sql.exec('DELETE FROM blocks WHERE file NOT IN (SELECT id FROM files)');
    for (const row of this.sql.exec('SELECT * FROM files')) {
      this.named.set(row.path, new Bytes(this, row, Infinity));
      this.next = Math.max(this.next, row.id + 1);
    }
  }
  list() { return [...this.named].map(([path, bytes]) => ({path, kind: bytes.kind, mode: bytes.mode, bytes})); }
  create(path, kind, mode) {
    const bytes = new Bytes(this, {id: this.next++, path, kind, mode, size: 0});
    this.named.set(path, bytes);
    this.change(bytes);
    return bytes;
  }
  chmod(bytes, mode) { bytes.mode = mode; this.change(bytes); }
  move(bytes, from, to) {
    this.named.delete(from);
    // The host takes the name off the file that had it only after this.
    const old = this.named.get(to);
    if (old) { old.path = null; this.change(old); }
    this.named.set(to, bytes);
    bytes.path = to;
    this.change(bytes);
  }
  /** Takes the name off; the bytes stay until `release`, for a program that has the file open. */
  remove(bytes) {
    if (this.named.get(bytes.path) === bytes) this.named.delete(bytes.path);
    bytes.path = null;
    this.change(bytes);
  }
  release(bytes) { bytes.resize(0); }
  change(bytes, number) {
    this.changed.add(bytes);
    if (number === undefined || bytes.dirty.has(number)) return;
    bytes.dirty.add(number);
    if (++this.waiting > DIRTY_MOST) this.commit();
  }
  /** Notes that a block is in memory, and lets the oldest that are kept go. */
  hold(bytes, number) {
    this.held.set(`${bytes.id} ${number}`, [bytes, number]);
    if (this.held.size <= HELD_MOST) return;
    for (const [key, [other, at]] of this.held) {
      if (other.dirty.has(at) || (other === bytes && at === number)) continue;
      other.blocks.delete(at);
      this.held.delete(key);
      if (this.held.size <= HELD_MOST) return;
    }
  }
  commit() {
    if (this.changed.size === 0) return;
    try { this.storage.transactionSync(() => this.put()); } catch (error) {
      // What a full disk is to the program; what waits is tried again.
      throw new DOMException(`the files could not be kept: ${error.message}`, 'QuotaExceededError');
    }
    for (const bytes of this.changed) { bytes.cut = Infinity; bytes.dirty.clear(); }
    this.changed.clear();
    this.waiting = 0;
  }
  put() {
    for (const {id, path, kind, mode, size, cut, dirty, blocks} of this.changed) {
      if (path === null) this.sql.exec('DELETE FROM files WHERE id = ?', id);
      else this.sql.exec('INSERT OR REPLACE INTO files VALUES (?, ?, ?, ?, ?)', id, path, kind, mode ?? null, size);
      if (cut !== Infinity) this.sql.exec('DELETE FROM blocks WHERE file = ? AND number >= ?', id, cut);
      for (const number of dirty) this.sql.exec('INSERT OR REPLACE INTO blocks VALUES (?, ?, ?)', id, number, blocks.get(number).slice(0, size - number * BLOCK));
    }
  }
}
