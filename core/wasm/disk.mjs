// The private storage of a page as one disk: a database and its write-ahead log, for the one program that has it. Its files have the names of
// what they are, and hold the bytes as they come, so the database is opened with a key where nobody else is to read it.
//
// The log of SQLite says what a commit is, so nothing here is written twice, as `PrivateFiles` of host.mjs does for files of any kind: a stop at
// any moment leaves a log whose last commit is whole, or is not one.

import {refuse} from './host.mjs';

const NOSPC = 51, ACCES = 2;
/** How much of the storage a log takes at a time, so that a full one refuses a write as it is made. */
const PLACE = 2 ** 18;

/** The bytes of a file, in the storage as they are written. */
class DiskBytes {
  constructor(handle) { Object.assign(this, {handle, size: handle.getSize(), changed: false}); }
  read(into, at) { return at < this.size ? this.handle.read(into.subarray(0, this.size - at), {at}) : 0; }
  write(from, at) {
    this.changed = true;
    const wrote = this.handle.write(from, {at});
    this.size = Math.max(this.size, at + wrote);
    if (wrote !== from.length) refuse(NOSPC);
    return wrote;
  }
  resize(size) {
    this.changed = true;
    this.handle.truncate(size);
    this.size = size;
  }
  flush() {
    if (!this.changed) return;
    this.handle.flush();
    this.changed = false;
  }
}

/** Those of the log. SQLite writes each page of a commit by itself, and a call of the storage takes far longer than its bytes do, so what is
 *  written behind the rest waits, and goes to the storage in one piece. */
class LogBytes extends DiskBytes {
  constructor(handle) {
    super(handle);
    // What waits lies from `from` to `to`, each part at a place of its own. SQLite writes the seal of an encrypted page after the page,
    // into the hole that it left before it: the last one is `hole`.
    Object.assign(this, {place: this.size, parts: [], from: 0, to: 0, hole: null});
  }
  settle() {
    this.hole = null;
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
    if (this.parts.length && at < this.to && at + into.length > this.from) this.settle();
    return super.read(into, at);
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
    const fills = this.hole?.at === at && this.hole.end === end;
    if (this.parts.length && at < this.to && end > this.from && !fills) this.settle();
    if (!this.parts.length) this.from = this.to = at;
    if (fills) this.hole = null; else if (at > this.to) this.hole = {at: this.to, end: at};
    this.from = Math.min(this.from, at);
    this.parts.push({at, bytes: from.slice()});
    this.to = Math.max(this.to, end);
    this.size = Math.max(this.size, end);
    this.changed = true;
    return from.length;
  }
  resize(size) {
    this.settle();
    super.resize(size);
    this.place = size;
  }
  flush() {
    this.settle();
    super.flush();
  }
}

/** A store of files for a `Host`, as `PrivateFiles` is, that has the database `/disk.db` and what SQLite has beside it. A program opens it with
 *  `exclusive` ([`Volume.open`]). What was written is kept as the program waits. */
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
          if (error.name !== 'NoModificationAllowedError') throw error;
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
