#ifndef COSMIC_WASM_LEASES_H
#define COSMIC_WASM_LEASES_H

/* Has each database that is opened from here keep its shared lock between
 * two reads, where the host has leases (core/wasm/leases.c). */
void cosmic_wasm_lease_locks (void);

/* Gives up the lock of the database that `fd` names if a lease alone keeps it,
 * or else once the transaction ends: SQLite keeps each descriptor of a locked
 * file open that the program closes. */
void cosmic_wasm_end_lease (int fd);

/* The descriptor that SQLite locked last (core/wasm/system.c). */
extern int cosmic_wasm_locked_fd;

#endif
