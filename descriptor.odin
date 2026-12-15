package split_heap_allocator

/*
 Information about an allocated or freed block that was separated
 from the main pool.
 */
Descriptor :: struct {
	/*
	 Address of the block.
	 */
	block_address: uintptr,

	/*
	 Size of the block in bytes; positive if the block is allocated,
	 negative if it is free.
	 */
	block_size:    i64,
}

/*
 Checks whether the block described by the descriptor is free.
 */
_is_block_free :: proc (descriptor: ^Descriptor) -> bool {
	return (descriptor.block_size < 0)
}

/*
 Checks whether the block described by the descriptor is occupied.
 */
_is_block_occupied :: proc (descriptor: ^Descriptor) -> bool {
	return (descriptor.block_size > 0)
}

/*
 Returns the size of the block (which may be either free or occupied)
 as recorded in the descriptor.
 */
_get_block_size :: proc (descriptor: ^Descriptor) -> u64 {
	if descriptor.block_size < 0 {
		return u64(-descriptor.block_size)
	}
	return u64(descriptor.block_size)
}

/*
 Marks the block referenced by the descriptor as free.
 */
_mark_block_as_free :: proc (descriptor: ^Descriptor) {
	assert(descriptor.block_size > 0, "negative size means the block is already free")
	descriptor.block_size = -descriptor.block_size
}

/*
 Marks the block referenced by the descriptor as occupied.
 */
_mark_block_as_occupied :: proc (descriptor: ^Descriptor) {
	assert(descriptor.block_size < 0, "positive size means the block is already occupied")
	descriptor.block_size = -descriptor.block_size
}
