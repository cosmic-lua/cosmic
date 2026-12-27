/// <reference lib="esnext.disposable" />
/** Text, which is sent as UTF-8, or bytes. */
export type Data = string | ArrayBuffer | ArrayBufferView;
/** What JSON can say. An integer from cosmic past 2^53 is a bigint, which `JSON.stringify` refuses and `Json.encode` writes. */
export type JsonValue = null | boolean | number | bigint | string | JsonValue[] | {[key: string]: JsonValue};
/** A value of SQLite. */
export type SqlValue = null | number | bigint | string | boolean | Uint8Array;
/** Why cosmic refused. */
export declare class CosmicError extends Error {
  /** The `kind` of cosmic's `Failure`, or `raised` for a mistake of the caller. */
  readonly kind: string;
  /** The function that was called. */
  readonly call: string;
}
/** The files that `Sqlite.open` and `Hash.file` see: in memory, and of this page alone. */
export declare const files: {
  write(path: string, bytes: Data): void;
  /** The bytes of a file, or null where there is none. */
  read(path: string): Uint8Array | null;
};
