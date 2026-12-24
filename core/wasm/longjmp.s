# The tag a longjmp throws under -wasm-enable-sjlj, and setjmp's landing pad
# catches. LLVM refers to it, and zig 0.17's wasi-libc defines none.
	.tagtype __c_longjmp i32
	.globl __c_longjmp
__c_longjmp:
