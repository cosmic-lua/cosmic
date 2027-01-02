// The private storage of a page as one disk: a database and its write-ahead log, for the one program that has it. Its files have the names of
// what they are, and hold the bytes as they come, so the database is opened with a key where nobody else is to read it.
//
// The log of SQLite says what a commit is, so nothing here is written twice: a stop at any moment leaves a log whose last commit is whole, or is not one.

import {refuse} from './host.mjs';

const NOSPC = 51, ACCES = 2;
/** What a browser says of a file that another worker has open. The second is Safari's. */
const HELD = ['NoModificationAllowedError', 'InvalidStateError'];
/** How much of the storage a file that grows takes at a time, so that a full one refuses a write as it is made. */
const PLACE = 2 ** 18;
/** The most that is read at once, and the space that may lie between one read and the next of a row. */
const AHEAD = 2 ** 18, GAP = 2 ** 12;

/**
 * The bytes of a file. SQLite reads and writes each page by itself, and a call of the storage takes far longer than its bytes do. So what is
 * written waits until the file is flushed or read there, and goes to the storage in pieces as long as they can be. SQLite flushes a file before it
 * writes what must come later. Who reads on gets more at a time.
 */
class DiskBytes {
  constructor(handle) {
    const size = handle.getSize();
    // What waits lies from `from` to `to`, each part at a place of its own. `row` is what was read ahead, from `row_at` on, `next` is where the last
    // read ended, and `place` is the size of the file in the storage.
    Object.assign(this, {handle, size, place: size, changed: false, parts: [], from: 0, to: 0, row: new Uint8Array(0), row_at: 0, next: 0, ahead: 0});
  }
  /** Writes what waits. */
  settle() {
    this.parts.sort((one, other) => one.at - other.at);
    while (this.parts.length) {
      const {at} = this.parts[0];
      let end = at, count = 0;
      for (; this.parts[count]?.at === end; count++) end += this.parts[count].bytes.length;
      const whole = new Uint8Array(end - at);
      for (const part of this.parts.slice(0, count)) whole.set(part.bytes, part.at - at);
      // They wait until they are written, for another try.
      if (this.handle.write(whole, {at}) !== whole.length) refuse(NOSPC);
      this.parts.splice(0, count);
    }
  }
  read(into, at) {
    const length = Math.min(into.length, this.size - at);
    if (length <= 0) return 0;
    if (this.parts.length && at < this.to && at + length > this.from) this.settle();
    if (at < this.row_at || at + length > this.row_at + this.row.length) {
      this.ahead = at >= this.next && at - this.next <= GAP ? Math.min(Math.max(2 * this.ahead, 4 * length), AHEAD) : 0;
      if (this.ahead <= length) { this.next = at + length; return this.handle.read(into.subarray(0, length), {at}); }
      const row = new Uint8Array(Math.min(this.ahead, (this.parts.length && at < this.from ? this.from : this.size) - at));
      this.row = row.subarray(0, this.handle.read(row, {at}));
      this.row_at = at;
    }
    const got = this.row.subarray(at - this.row_at, at - this.row_at + length);
    into.set(got);
    this.next = at + got.length;
    return got.length;
  }
  write(from, at) {
    const end = at + from.length;
    if (end > this.place) {
      try { this.handle.truncate(end + PLACE); this.place = end + PLACE; } catch (error) {
        if (error.name !== 'QuotaExceededError') throw error;
        this.handle.truncate(end);
        this.place = end;
      }
    }
    if (at < this.row_at + this.row.length && end > this.row_at) this.row = new Uint8Array(0);
    if (this.parts.length && at < this.to && end > this.from && !this.fills(at, end)) this.settle();
    if (!this.parts.length) this.from = this.to = at;
    this.from = Math.min(this.from, at);
    this.parts.push({at, bytes: from.slice()});
    this.to = Math.max(this.to, end);
    this.size = Math.max(this.size, end);
    this.changed = true;
    return from.length;
  }
  /** Whether nothing waits from `at` to `end`, though that is between what waits. */
  fills() { return false; }
  resize(size) {
    this.settle();
    this.changed = true;
    this.row = new Uint8Array(0);
    this.handle.truncate(size);
    this.size = this.place = size;
  }
  flush() {
    if (!this.changed) return;
    this.settle();
    this.trim();
    this.handle.flush();
    this.changed = false;
  }
  /** Gives back the place that the bytes do not take. */
  trim() { if (this.place > this.size) { this.handle.truncate(this.size); this.place = this.size; } }
}

/** Those of the log. It keeps its place in the storage, as it grows again and a log may end with anything. */
class LogBytes extends DiskBytes {
  constructor(handle) {
    super(handle);
    // SQLite writes the seal of an encrypted page after the page, into the hole that it left before it: the last one is `hole`.
    this.hole = null;
  }
  settle() {
    this.hole = null;
    super.settle();
  }
  fills(at, end) { return this.hole?.at === at && this.hole.end === end; }
  write(from, at) {
    const fills = this.fills(at, at + from.length), to = this.parts.length ? this.to : at;
    const wrote = super.write(from, at);
    this.hole = fills ? null : at > to ? {at: to, end: at} : this.hole;
    return wrote;
  }
  trim() {}
}

/** A store of files for a `Host` that has the database `/disk.db` and what SQLite has beside it. A program opens it with [`Volume.open`]
 *  and has it for itself. What was written is kept as the program waits. */
export class Disk {
  /** Opens the disk `name`, or makes it. Where a worker that had it was just ended, the browser lets go of its files a moment later: they are
   *  waited for, `wait` milliseconds at most. */
  static async open(name, {wait = 0} = {}) {
    const disk = Object.assign(new Disk(), {files: new Map(), named: new Set()}), until = performance.now() + wait;
    const directory = await (await navigator.storage.getDirectory()).getDirectoryHandle(name, {create: true});
    try {
      // The order in which `commit` keeps them. SQLite itself has a log or a journal kept before it writes the database.
      for (const [file, Bytes] of [['disk.db-journal', DiskBytes], ['disk.db-wal', LogBytes], ['disk.db', DiskBytes]]) {
        const held = await directory.getFileHandle(file, {create: true});
        let handle;
        while (!handle) try { handle = await held.createSyncAccessHandle(); } catch (error) {
          if (!HELD.includes(error.name)) throw error;
          if (performance.now() > until) throw new Error(`the disk "${name}" is open in another tab or worker: close it, then load this page again`);
          await new Promise(done => setTimeout(done, 20));
        }
        disk.files.set('/' + file, new Bytes(handle));
      }
    } catch (error) {
      disk.close();
      throw error;
    }
    return disk;
  }
  /** An empty file is none: SQLite takes the two for the same. */
  list() {
    for (const [path, {size}] of this.files) if (size > 0) this.named.add(path);
    return [...this.named].map(path => ({path, kind: 'file', bytes: this.files.get(path)}));
  }
  /** Any other name is refused: a disk has one database. `Handle.snapshot` and `Volume.copy` give a copy another name until it is whole. On a disk
   *  that has no database, that is the database from the start, so the one who copies must wait for the end. */
  create(path, kind) {
    const name = path.replace(/^\/disk\.db\.snapshot\.[\d.]+/, '/disk.db'), bytes = this.files.get(name);
    if (kind !== 'file' || !bytes || (name !== path && this.named.has(name))) refuse(ACCES);
    this.named.add(name);
    return bytes;
  }
  move(bytes, from, to) { if (this.files.get(to) !== bytes) refuse(ACCES); }
  remove(bytes) {
    const [name] = [...this.files].find(([, one]) => one === bytes);
    if (!this.named.delete(name)) return;
    bytes.resize(0);
    bytes.flush();
  }
  commit() { for (const bytes of this.files.values()) bytes.flush(); }
  close() {
    try { this.commit(); } finally { for (const {handle} of this.files.values()) handle.close(); }
  }
}
