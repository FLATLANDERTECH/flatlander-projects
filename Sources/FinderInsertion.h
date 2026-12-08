#include <CoreServices/CoreServices.h>

// ItemLast is a sentinel pointer (0x2), not a retainable CF object.
// Select it inside C so Swift ARC only handles real list items.
static inline LSSharedFileListItemRef _Nullable FPInsertFavorite(
    LSSharedFileListRef _Nonnull list, LSSharedFileListItemRef _Nullable after,
    CFStringRef _Nonnull label, CFURLRef _Nonnull target,
    CFDictionaryRef _Nonnull properties) CF_RETURNS_RETAINED {
    return LSSharedFileListInsertItemURL(list, after ? after : kLSSharedFileListItemLast,
                                         label, NULL, target, properties, NULL);
}
