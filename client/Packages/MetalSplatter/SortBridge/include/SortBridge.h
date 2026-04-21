#ifndef SortBridge_h
#define SortBridge_h

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Sorts an array of UInt64 keys in ascending order using C++ std::sort.
void sb_sort_u64(uint64_t * _Nonnull keys, size_t count);

/// Partitions so that the element at position k is what would be there in a
/// sorted array. Elements before k are ≤ keys[k], elements after are ≥ keys[k].
/// Effectively selects the top-k smallest elements (unsorted) into keys[0..<k].
void sb_nth_element_u64(uint64_t * _Nonnull keys, size_t count, size_t k);

#ifdef __cplusplus
}
#endif

#endif /* SortBridge_h */
