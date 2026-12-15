package split_heap_allocator

import "base:runtime"
import "core:testing"
import "core:fmt"
import "core:log"
import "core:strings"

TESTING_POOL_SIZE :: 65536
TESTING_POOL: [TESTING_POOL_SIZE]u8 = {}

log_allocator_stats :: proc (allocator: ^Allocator) {
    log.info("allocator: pool@", rawptr(allocator.pool_bottom),
        allocator.descriptor_count, "descr,",
        allocator.pool_top - allocator.pool_cork, "B alloc'd,",
        allocator.free, "B free"
    )
}

/*
 Performs some consistency checks on the allocator, asserting out if something is incorrect.
 */
check_allocator_sanity :: proc (allocator: ^Allocator) {

    // check if all blocks (both free and occupied) are of proper size
    for i in 0..<allocator.descriptor_count {
        descriptor := _get_descriptor(allocator, i)
        if descriptor.block_size < 0 {
            assert(descriptor.block_size <= -16, "descriptor with size -15..0 should not appear!")
        }
        else {
            assert(descriptor.block_size >= 16, "descriptor with size 0..15 should not appear!")
        }
    }

    // check if precalculated free memory size is equal to reality
    real_mem_free := u64(allocator.pool_top - allocator.pool_bottom - _get_descriptors_size(allocator))
    for i in 0..<allocator.descriptor_count {
        descriptor := _get_descriptor(allocator, i)
        if _is_block_occupied(descriptor) {
            real_mem_free -= _get_block_size(descriptor)
        }
    }
    assert(real_mem_free == allocator.free, "precalculated memory does not match real")

    // check if all descriptors refer to addresses in descending order
    // (because the block allocation area grows downwards)
    prev_address := allocator.pool_top + 1
    for i in 0..<allocator.descriptor_count {
        descriptor := _get_descriptor(allocator, i)
        assert(descriptor.block_address < prev_address)
        prev_address = descriptor.block_address
    }
}

/*
 Test the initialization and simplest possible allocations of 16 byte blocks.
 */
@(test)
test1 :: proc(t: ^testing.T) {
	allocator: Allocator

    split_heap_allocator_init(&allocator, uintptr(&TESTING_POOL), TESTING_POOL_SIZE)

    testing.expect(t, allocator.free == TESTING_POOL_SIZE)
    testing.expect(t, allocator.descriptor_count == 0)

    // three consecutive allocations
    // they should be nicely ordered in the pool one after another

    err: runtime.Allocator_Error
    first_16, second_16, second_16_again, third_16: rawptr

    first_16, err = alloc(&allocator, 16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, first_16, rawptr(uintptr(&TESTING_POOL) + TESTING_POOL_SIZE - 16))
    testing.expect_value(t, allocator.descriptor_count, 1)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 16 - size_of(Descriptor))

    second_16, err = alloc(&allocator, 16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, second_16, rawptr(uintptr(&TESTING_POOL) + TESTING_POOL_SIZE - 32))
    testing.expect_value(t, allocator.descriptor_count, 2)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 32 - 2*size_of(Descriptor))

    third_16, err = alloc(&allocator, 16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, third_16, rawptr(uintptr(&TESTING_POOL) + TESTING_POOL_SIZE - 48))
    testing.expect_value(t, allocator.descriptor_count, 3)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 48 - 3*size_of(Descriptor))

    // try freeing the middle one
    // free memory should increase by 16 but not more because the block is freed
    // but its descriptor entry still stands

    err = free(&allocator, second_16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, allocator.descriptor_count, 3)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 32 - 3*size_of(Descriptor))

    // next allocation of the same size should be satisfied using the same entry
    // so the free space should return to the same value and the block should have the same address

    second_16_again, err = alloc(&allocator, 16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, second_16_again, second_16)
    testing.expect_value(t, allocator.descriptor_count, 3)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 48 - 3*size_of(Descriptor))

    log_allocator_stats(&allocator)

    // deallocate the two last allocations
    // the allocator is (should be) smart enough to be able to return the last allocated block
    // to the pool, remove the appropriate descriptor entry, *and* detect that the previous block
    // also became eligible for returning; so there should be only 1 descriptor entry remaining,
    // and a block of 16 bytes allocated.

    err = free(&allocator, second_16_again)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, allocator.descriptor_count, 3)
    err = free(&allocator, third_16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, allocator.descriptor_count, 1)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 16 - size_of(Descriptor))

    // free the last item, checking if something stupid does not happen
    err = free(&allocator, first_16)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE)
    testing.expect_value(t, allocator.descriptor_count, 0)

    log_allocator_stats(&allocator)
    check_allocator_sanity(&allocator)
}

TESTING_POOL_2: [TESTING_POOL_SIZE]u8 = {}

/*
 Test slightly more complex allocations.
 */
@(test)
test2 :: proc(t: ^testing.T) {
    allocator: Allocator

    split_heap_allocator_init(&allocator, uintptr(&TESTING_POOL_2), TESTING_POOL_SIZE)

    err: runtime.Allocator_Error
    first_block, second_block, third_block: rawptr

    // request 17 bytes; the allocator should allocate a block of 32 bytes
    // (from the pool) and 1 descriptor for it
    first_block, err = alloc(&allocator, 17)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect(t, first_block != nil)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 32 - size_of(Descriptor))

    // request 323 bytes; the allocator should allocate a block of 336 bytes
    // (from the pool) and another descriptor from it
    second_block, err = alloc(&allocator, 323)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect(t, second_block != nil)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 336 - 32 - 2*size_of(Descriptor))

    // a jumbo-sized (relatively) allocation
    third_block, err = alloc(&allocator, 20000)
    testing.expect_value(t, err, runtime.Allocator_Error.None)
    testing.expect(t, second_block != nil)
    testing.expect_value(t, allocator.free, TESTING_POOL_SIZE - 20000 - 336 - 32 - 3*size_of(Descriptor))
    testing.expect_value(t, allocator.descriptor_count, 3)

    log_allocator_stats(&allocator)
    check_allocator_sanity(&allocator)
}

TESTING_POOL_3: [TESTING_POOL_SIZE]u8 = {}

/*
 Test many small allocations.
 */
@(test)
test3 :: proc(t: ^testing.T) {
    allocator: Allocator

    split_heap_allocator_init(&allocator, uintptr(&TESTING_POOL_3), TESTING_POOL_SIZE)

    blocks: [256]rawptr
    err: runtime.Allocator_Error
    for i in 0..<len(blocks) {
        blocks[i], err = alloc(&allocator, u64(i))
        testing.expect_value(t, err, runtime.Allocator_Error.None)
    }

    log_allocator_stats(&allocator)
    check_allocator_sanity(&allocator)

    for i in 0..<len(blocks) {
        if i & 0x1 == 0 {
            free(&allocator, blocks[i])
            testing.expect_value(t, err, runtime.Allocator_Error.None)
        }
    }

    log_allocator_stats(&allocator)
    check_allocator_sanity(&allocator)
}

TESTING_POOL_4: [TESTING_POOL_SIZE]u8

/*
 Use the allocator within normal Odin code.
 */
@(test)
test4 :: proc (t: ^testing.T) {

    // arrange for previous allocator to be restored automatically at return
    // (this plays no role in test but it would in real life)
    prev_allocator := context.allocator
    defer context.allocator = prev_allocator

    // install our allocator
    allocator: Allocator
    context.allocator = split_heap_allocator_init(&allocator, uintptr(&TESTING_POOL_4), TESTING_POOL_SIZE)

    p := new(int)
    p^ = 42

    s := strings.clone("Hellope!")
    fmt.printfln("%s", s)

    // maps are special in that they allocate cache-aligned blocks
    ponies_by_element: map[string]string
    ponies_by_element["bravery"]    = "Rainbow Dash"
    ponies_by_element["generosity"] = "Rarity"
    ponies_by_element["honesty"]    = "Applejack"
    ponies_by_element["kindness"]   = "Fluttershy"
    ponies_by_element["laughter"]   = "Pinkie Pie"
    ponies_by_element["magic"]      = "Twilight Sparkle"

    carebears_by_element: map[string]string
    carebears_by_element["bravery"]     = "Brave Heart Lion"
    carebears_by_element["caregiving"]  = "Gramps Bear"
    carebears_by_element["confidence"]  = "Champ Bear"
    carebears_by_element["curiosity"]   = "Tugs Bear"
    carebears_by_element["determination"] = "Oopsy Bear"
    carebears_by_element["friendship"]  = "Friend Bear"
    carebears_by_element["honesty"]     = "Grumpy Bear"
    carebears_by_element["hope"]        = "Wish Bear"
    carebears_by_element["innocence"]   = "Hugs Bear"
    carebears_by_element["laughter"]    = "Funshine Bear"
    carebears_by_element["love"]        = "Love-A-Lot Bear"
    carebears_by_element["reason"]      = "Bright Heart Raccoon"
    carebears_by_element["safety"]      = "Bedtime Bear"
    carebears_by_element["serendipity"] = "Good Luck Bear"
    carebears_by_element["trust"]       = "Secret Bear"
    carebears_by_element["understanding"] = "Tenderheart Bear"

    log_allocator_stats(cast(^Allocator)&allocator)
    check_allocator_sanity(cast(^Allocator)&allocator)
}
