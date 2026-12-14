# Split-heap allocator for Odin

This is my attempt on a simple, compact allocator meant for situations where the only memory
available is in a large chunk, typically when booted from EFI without an OS, or possibly
on a microcontroller.

It allows allocation and freeing of blocks of arbitrary sizes in arbitrary order,
using a predefined pool of memory as backing.

Its operation is fully deterministic, i.e. the same set of alloc/free calls will (should)
result in exactly the same structure of the pool, and the same set of allocations, when freed
in the same order (I think even in a different order but I did not try to prove it), will
(should) return the pool into exactly the same state.

## Speed

Allocation times depend mostly on the number of existing allocations, regardless of their byte size.
Both alloc() and free() should be O(n) at worst, but probably better.

## Allocation strategy and placement in memory

The metadata and allocated blocks are stored in separate sub-pools at the opposite sides
of the main pool. Both are tightly packed, making operation (hopefully) cache-friendly.
Free memory is present in two locations: the undivided free area between the sub-pools,
and freed blocks.

When a free block gets to the edge of the free space, it is coalesced with it, and if this results
in another free block on the edge, the coalescing continues. Therefore, if a set of consecutive
allocations is made, and later all the allocations are freed (regardless of their order)
without any other allocations/frees intervening, the allocator should return to exactly the same state.
(Unless I am mistaken.)

For each allocation request, a suitable free block is reused first if it exists,
searching from the end of the block list (most recent free blocks).
If no such block is found (after passing through all the list, so at that point we are O(n)),
the allocation is satisfied by carving an appropriately sized new block from the free area.

Metadata for each block (called "descriptor" in the code) are 16 bytes long (address of the block
and its size, both as 64-bit quantities). Each allocation is also rounded to at least 16 bytes.

## Error detection

The allocator is able to reliably detect and reject invalid calls to free(), that is:

* a pointer that does not belong to its pool, or is invalid altogether,
* a pointer that does belong to its pool but it is not referring to a start of a block,
* a double free (in most cases)

In all these cases, it indicates the error by returning an appropriate error value.

## Interoperation

By itself, the allocator does not use any system calls at all, and does not use any global variables.
It only uses the Allocator structure and the memory pool.

Therefore, it is completely fine to use multiple instances of the same allocator, provided that
the caller always calls free() with the same allocator that was used to allocate the block.

## Multithreading

The allocator is *not* thread safe (it is meant mostly for environments where only one processor
is running). But it is perfectly OK to run multiple threads where each thread uses its own instance
with a separate memory area.

## Future development

If time and energy permit, I intend to implement at least these features:

* using smaller descriptors if the pool is small - using 64-bit descriptors allows for huge pool
  but is a waste if the pool is so small that it could be addressed with 32 bits; this would help
  caching and especially on microchips
* enable growing the pool, allowing its use with brk()-style growable backing. This will probably
  need swapping the descriptor array with the block backing area because the descriptor array can be
  moved in memory but the allocated blocks cannot.
* enable using more than one pool, useful when the backing memory is non-contiguous.
* allow subdividing freed and uncoalesced blocks by inserting and removing zero size descriptors
  in the array (it must keep sorted).
* speed up search for a block by address by interval bisection (descriptors are sorted).
