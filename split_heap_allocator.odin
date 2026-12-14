package split_heap_allocator

import "base:runtime"
import "core:slice"
import "core:log"

MIN_POOL_SIZE :: 32768

/*
 Create an Allocator structure for the pool allocator, allowing it to be used as the default allocator.
 */
init_pool_allocator :: proc (allocator: ^Allocator, pool: rawptr, pool_size: u64) -> runtime.Allocator {
	assert(uintptr(pool) >= MIN_POOL_SIZE, "pool is too small")

	// positions and sizes may need to be adjusted
	// these will be the effective values:
	eff_allocator := allocator
	eff_pool := pool
	eff_pool_size := pool_size

	// FIXME: probably not needed - adjust the pool to be on a multiple of 16 bytes
	// shift := 16 - (uintptr(eff_pool) % 16)
	// eff_pool = rawptr(uintptr(eff_pool) + shift)
	// eff_pool_size -= u64(shift)

	if allocator == nil {
		// FIXME: is this really useful?
		// Alternative way to be used when the caller cannot, for any reason,
		// put the allocator state structure on the stack.
		// Uses a small part of the pool to hold the structure itself.
		eff_allocator := cast(^Allocator)(eff_pool)
		eff_pool := rawptr(uintptr(eff_pool) + size_of(Allocator))
		eff_pool_size := eff_pool_size - size_of(Allocator)
	}

	log.info("effective pool position:", eff_pool, "size", eff_pool_size)

	init_allocator(eff_allocator, uintptr(eff_pool), eff_pool_size)
	return runtime.Allocator {
		pool_allocator_proc,
		rawptr(eff_allocator)
	}
}

/*
 Entry point to the allocator as specified by Odin runtime.
 */
pool_allocator_proc :: proc (
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size,
	alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location) -> ([]u8, runtime.Allocator_Error)
{
	allocator := cast(^Allocator)(allocator_data)

	// zero or negative alignment does not make sense, caller should fix their code
	if alignment <= 0 {
		return nil, .Invalid_Argument
	}

	#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed:
			result, err := alloc(allocator, u64(size), alignment)
			assert(alignment == 1 || (uintptr(result) % uintptr(alignment) == 0))
			if err != nil {
				return nil, err
			}
			if mode == .Alloc {
				_memset(result, 0, u64(size))
			}
			return slice.bytes_from_ptr(result, size), .None

		case .Free:
			return nil, free(allocator, old_memory)

		case .Free_All:
			return nil, free_all(allocator)

		case .Query_Features:
			set := (^runtime.Allocator_Mode_Set)(old_memory)
			if set != nil {
				set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Query_Features}
			}
			return nil, nil
	}

	return nil, .Mode_Not_Implemented
}

/*
 Allocator state.

 There are two kinds of free spaces: free blocks and the pool of unstructured free memory.
 For each block (both allocated and free) there is a descriptor structure.
 Both the blocks and the descriptors are allocated from the same pool; blocks from the top end
 (highest addresses), descriptors from the bottom end.

 ```
 +------------------+     <-- pool_top (highest address of the pool plus one)
 | allocated blocks |
 +------------------+     <-- pool_cork (grows down with every allocation)
 |                  |
 |    FREE SPACE    |
 |                  |
 +------------------+     <-- pool_top + descriptor_count * size_of(Descriptor)
 |   descriptors    |
 +------------------+     <-- pool_bottom (lowest address of the pool)
                              (this is what we usually consider "the address of the pool")
 ```

 The pool_cork value marks the bottom (starting) address of the lowest allocated block
 in the pool. The top of the descriptor area is simply descriptor_count*size_of(Descriptor).
 
 When these two values touch, the pool is full and cannot be used for further allocations.
 
 For simpler accounting, we also keep an independent count of free bytes in the pool.
 */
Allocator :: struct {
	descriptors:     uintptr,    // array of descriptors
	descriptor_count: u64,       // number of descriptors
	pool_bottom:     uintptr,    // lowest address in the pool
	pool_top:        uintptr,    // highest address in the pool
	pool_cork:       uintptr,    // the bottom of the pool area already used for blocks

	/*
	 Number of free bytes in total, i.e. free space in the pool (below cork and above
	 the end of descriptor array) plus all freed blocks. Takes into account the space
	 allocated by descriptor descriptors.
	 */
	free:        u64,
}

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

init_allocator :: proc "contextless" (allocator: ^Allocator, pool: uintptr, pool_size: u64) {
	allocator.pool_bottom = pool
	allocator.pool_top = pool + uintptr(pool_size)
	allocator.free = pool_size

	// descriptors will be added from the beginning (aka bottom) of the pool
	allocator.descriptors = allocator.pool_bottom
	allocator.descriptor_count = 0

	// blocks will be added from the end (top) of the pool
	allocator.pool_cork = allocator.pool_top
}

/*
 Allocates a block of memory and returns a pointer to the start.

 Returns null if the request cannot be fulfilled (either the pool is full,
 or fragmentation prevents creating a large enough block).
 Calling alloc() with 0 requested bytes is a safe no-op and returns nil
 (which is also safe to pass to a subsequent free()).
 */
alloc :: proc (allocator: ^Allocator, request: u64, alignment: int=1) -> (rawptr, runtime.Allocator_Error) {

	// a surprisingly frequent special case
	if request == 0 {
		return nil, .None
	}

	// first, try to find an unused block of the same or similar larger size
	// (prefer blocks of the same size)
	result := _allocate_with_existing_descriptors(allocator, request)
	if result != 0 {
		return rawptr(result), .None
	}

	// adjust the requested size to the nearest higher multiple of 16 bytes;
	// having too small allocations wastes descriptors and worsens fragmentation
	adjusted_request := (request % 16 == 0) ? request : 16*(1 + request/16)
	assert(adjusted_request >= request)

	return _allocate_from_pool_aligned(allocator, uintptr(adjusted_request), alignment)
}

/*
 Frees a block previously allocated by alloc() with the same allocator.

 Returns true normally, false if an error occurred.
 On error, no change is done to the allocations, and the error is logged.
 Calling free() with nil is a safe no-op.
 */
free :: proc (allocator: ^Allocator, address: rawptr) -> runtime.Allocator_Error {

	// accept nil without complaints; this is symmetrical to alloc() with 0
	if address == nil {
		return .None
	}

	if uintptr(address) < allocator.pool_bottom || uintptr(address) > allocator.pool_top {
		//log.error("address not from this pool:", rawptr(address))
		return .Invalid_Pointer
	}

	// peruse the descriptors to find where this address belongs
	// (start from the end because most churn happens at the end)
	candidate_block_descriptor: ^Descriptor = nil
	for i := allocator.descriptor_count-1; i32(i)>=0; i = i-1 {
		descriptor := _get_descriptor(allocator, i)

		if uintptr(address) == descriptor.block_address {
			if descriptor.block_size < 0 {
				//log.error("double free: addr", address, "size", descriptor.block_size)
				return .Invalid_Pointer
			}

			// update free size by block size, but remember that the descriptor descriptor stays
			allocator.free += u64(descriptor.block_size)

			// mark the block as free
			descriptor.block_size = -descriptor.block_size

			// if this was the last allocated block, return it into pool and try if more could be returned
			if i == allocator.descriptor_count - 1 {
				for _try_coalesce_last_block(allocator) { /* pass */ }
			}

			return .None
		}
	}

	//log.error("address does not match any block:", rawptr(address))
	return .Invalid_Pointer
}

free_all :: proc (allocator: ^Allocator) -> runtime.Allocator_Error {
	allocator.pool_cork = allocator.pool_top
	allocator.free = u64(allocator.pool_top - allocator.pool_bottom)
	allocator.descriptors = allocator.pool_bottom
	allocator.descriptor_count = 0
	return .None
}

/*
 Returns the size, in bytes, of the area used by descriptors.
 */
_get_descriptors_size :: proc (allocator: ^Allocator) -> uintptr {
	return uintptr(allocator.descriptor_count * size_of(Descriptor))
}

/*
 Returns a pointer to the descriptor with given index.
 Entries are numbered starting from 0 monotonically and never shuffled,
 but their array grows and shrinks from the end as needed.
 */
_get_descriptor :: proc (allocator: ^Allocator, index: u64) -> ^Descriptor {
	assert(index < allocator.descriptor_count)
	descriptor := (^Descriptor)(allocator.descriptors + uintptr(index*size_of(Descriptor)))
	return descriptor
}

/*
 Marks the given unused descriptor as in use, which is equivalent to allocating
 the appropriate block. Adjusts free memory count appropriately.
 Returns the address of the block, like alloc() does.
 */
_allocate_with_existing_descriptor :: proc (allocator: ^Allocator, descriptor: ^Descriptor) -> uintptr {
	assert(descriptor.block_size < 0)
	descriptor.block_size = -descriptor.block_size
	allocator.free -= u64(descriptor.block_size)
	return descriptor.block_address
}

/*
 Attempts to allocate the requested amount of memory (can allocate slightly more)
 by reusing freed blocks.
 Returns the address of the newly allocated block, or 0 if not found.
 */
_allocate_with_existing_descriptors :: proc (allocator: ^Allocator, request: u64, alignment: int = 1) -> uintptr {
	assert(request > 0)
	assert(alignment > 0)

	// in attempt to limit fragmentation,
	// we can accept blocks with similar but higher capacity
	acceptable_min_size := request
	acceptable_max_size := max(16, 3*request/2)

	// peruse the descriptors to find a free block that is both sufficiently large
	// and properly aligned (start from the end because typically there are the most free blocks)
	candidate_block_descriptor: ^Descriptor = nil
	for i in 0..<allocator.descriptor_count {
		descriptor := _get_descriptor(allocator, i)
		if descriptor.block_size < 0 &&
			-descriptor.block_size >= i64(acceptable_min_size) &&
			-descriptor.block_size <= i64(acceptable_max_size) &&
			(descriptor.block_address % uintptr(alignment)) == 0 {

			// if the block is exactly the requested size, it is an immediate match
			if -descriptor.block_size == i64(request) {
				return _allocate_with_existing_descriptor(allocator, descriptor)
			}

			// if the size does not match exactly but it's of reasonable size
			// and the alignment matches, remember it
			if descriptor.block_address % uintptr(alignment) == 0 {
				candidate_block_descriptor = descriptor
			}
		}
	}

	// we have not found an exact match, what about a sufficient-enough one?
	if candidate_block_descriptor != nil {
		return _allocate_with_existing_descriptor(allocator, candidate_block_descriptor)
	}

	// no suitable descriptor was found
	return 0
}

/*
 Returns the amount of free space (in bytes) in the pool, e.g. free memory
 that is not currently subdivided into blocks.
 */
_get_free_pool_space :: proc (allocator: ^Allocator) -> uintptr {
	return allocator.pool_cork - allocator.pool_bottom - _get_descriptors_size(allocator)
}

/*
 Allocates the requested number of bytes from the pool,
 creating a new block and a new descriptor for it
 (needed memory is the size of the block plus size of the descriptor).
 Returns the address of the block, or 0 if there was not enough space.
 */
_allocate_from_pool :: proc (allocator: ^Allocator, request: uintptr) -> (rawptr, runtime.Allocator_Error) {
	assert(request > 0)

	// we will need memory both for the new block and for its descriptor descriptor
	total_size_needed := request + size_of(Descriptor)

	// fail early if the free space is simply not enough
	if _get_free_pool_space(allocator) < total_size_needed {
		return nil, .Out_Of_Memory
	}

	// sanity check:
	// if we hit the cork by trying to add an allocator descriptor,
	// we have made a mistake in calculating free space somewhere
	assert(allocator.descriptors + _get_descriptors_size(allocator) < allocator.pool_cork)

	// take the requested amount of space from the pool
	address := allocator.pool_cork - request
	allocator.pool_cork -= request

	// add a new descriptor for the newly allocated block
	descriptor := (^Descriptor)(allocator.descriptors + _get_descriptors_size(allocator))
	allocator.descriptor_count += 1
	descriptor.block_address = address
	descriptor.block_size = i64(request)

	// reduce the free space by the size of the new block,
	// and also by the descriptor describing the new block
	allocator.free -= u64(request)
	allocator.free -= size_of(Descriptor)

	return rawptr(address), .None
}

/*
 Attempts to return the last block in the list, if free, to the pool.
 Returns true on success, false on failure.
 On success, it is useful to call this again to catch all possible coalescences.
 */
_try_coalesce_last_block :: proc (allocator: ^Allocator) -> bool {

	// special case: no memory allocated, no descriptors
	if allocator.descriptor_count == 0 {
		return false
	}

	descriptor := _get_descriptor(allocator, allocator.descriptor_count - 1)
	if descriptor.block_size < 0 {

		// last descriptor should always match the block that is the last,
		// so it should start right at the cork; if not, there is something seriously wrong
		assert(descriptor.block_address == allocator.pool_cork)

		// move the cork to reflect the freed block;
		// the free counter stays unchanged because the block is already freed
		allocator.pool_cork += uintptr(-descriptor.block_size)

		// clear the descriptor and invalidate it by reducing the array length
		descriptor.block_size = 0
		descriptor.block_address = 0
		allocator.descriptor_count -= 1

		// we have freed the descriptor so add that to the free memory
		allocator.free += size_of(Descriptor)
		return true
	}
	return false
}

_allocate_from_pool_aligned :: proc (allocator: ^Allocator, request: uintptr, alignment: int) -> (rawptr, runtime.Allocator_Error) {
	assert(request > 0)
	assert(alignment > 0)

	// how much padding we need to be aligned
	padding := allocator.pool_cork % uintptr(alignment)
	if padding == 0 {

		// we are lucky and the cork is properly aligned, so allocate normally
		return _allocate_from_pool(allocator, request)
	}

	// if the padding is smaller than the smallest allowed block size,
	// increase it - it's wasteful but we have not much choice
	if padding < 16 {
		padding = 16 + padding
	}

	// we will need memory for two blocks: the padding block
	// and the requested block itself; this means also two descriptors
	total_size_needed := request + padding + 2*size_of(Descriptor)

	// fail early if the free space is simply not enough
	if _get_free_pool_space(allocator) < total_size_needed {
		return nil, .Out_Of_Memory
	}

	_, err := _allocate_from_pool(allocator, padding)
	if err != .None {
		panic("error allocating padding even though size check passed!")
	}
	address: rawptr
	address, err = _allocate_from_pool(allocator, request)
	if err != .None {
		panic("error allocating block even though size check passed!")
	}
	return address, .None
}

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
 Marked private so as not to clash with the C runtime.
 */
@private _memset :: proc "c" (dst: rawptr, val: i32, count: u64) -> rawptr {
	if count > 0 {
		asm_memset(dst, u8(val), count)
	}
	return dst
}

main :: proc() {
	// pass, this is a library
}
