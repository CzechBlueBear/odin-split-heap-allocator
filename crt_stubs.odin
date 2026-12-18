package split_heap_allocator

@private asm_memset :: asm (dst: rawptr, byte_value: u8, count: u64) [
	dst = %rdi,
	byte_value = %al,
	count = %rcx,
	#clobber %flags,
	#clobber memory,
] {
	cld
	rep
	stosb
}

/*
 Set a block of memory to the given byte value.
 */
our_memset :: proc "c" (dst: rawptr, val: i32, count: u64) -> rawptr {
	if count > 0 {
		asm_memset(dst, u8(val), count)
	}
	return dst
}
