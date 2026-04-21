#import "SortBridge.h"
#include <algorithm>

void sb_sort_u64(uint64_t *keys, size_t count) {
    std::sort(keys, keys + count);
}

void sb_nth_element_u64(uint64_t *keys, size_t count, size_t k) {
    if (k >= count) return;
    std::nth_element(keys, keys + k, keys + count);
}
