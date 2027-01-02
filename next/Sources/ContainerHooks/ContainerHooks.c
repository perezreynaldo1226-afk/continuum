// Redirects a hosted app's keychain calls. An image calls an imported function through a pointer in one of its
// symbol-pointer sections (__got, __la_symbol_ptr); the indirect symbol table names the function each pointer is
// for. For images inside the hosted app's folder, the pointers for the four SecItem functions are replaced with
// Continuum's versions below, which set the app's access group on every query and call the real function.

#include "ContainerHooks.h"
#include <Security/Security.h>
#include <limits.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static CFStringRef confinedGroup;
static char confinedPath[PATH_MAX];
static size_t confinedPathLength;
static long sites;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

// MARK: the confined functions

static CFDictionaryRef confined(CFDictionaryRef query) {
    CFMutableDictionaryRef copy = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, query);
    CFDictionarySetValue(copy, kSecAttrAccessGroup, confinedGroup);
    return copy;
}

static OSStatus confined_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    if (attributes == NULL) return errSecParam;
    CFDictionaryRef scoped = confined(attributes);
    OSStatus status = SecItemAdd(scoped, result);
    CFRelease(scoped);
    return status;
}

static OSStatus confined_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if (query == NULL) return errSecParam;
    CFDictionaryRef scoped = confined(query);
    OSStatus status = SecItemCopyMatching(scoped, result);
    CFRelease(scoped);
    return status;
}

static OSStatus confined_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef changes) {
    if (query == NULL || changes == NULL) return errSecParam;
    CFDictionaryRef scoped = confined(query);
    // An item can't be moved to another group.
    CFMutableDictionaryRef kept = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, changes);
    CFDictionaryRemoveValue(kept, kSecAttrAccessGroup);
    OSStatus status = SecItemUpdate(scoped, kept);
    CFRelease(scoped);
    CFRelease(kept);
    return status;
}

static OSStatus confined_SecItemDelete(CFDictionaryRef query) {
    if (query == NULL) return errSecParam;
    CFDictionaryRef scoped = confined(query);
    OSStatus status = SecItemDelete(scoped);
    CFRelease(scoped);
    return status;
}

// MARK: settings asked for through Core Foundation

static CFStringRef settingsDomain, hostedIdentifier;

static CFStringRef mapped(CFStringRef application) {
    if (settingsDomain == NULL || application == NULL) return application;
    if (CFEqual(application, kCFPreferencesCurrentApplication) || (hostedIdentifier && CFEqual(application, hostedIdentifier))) return settingsDomain;
    return application;
}

static CFPropertyListRef confined_CFPreferencesCopyAppValue(CFStringRef key, CFStringRef app) { return CFPreferencesCopyAppValue(key, mapped(app)); }
static void confined_CFPreferencesSetAppValue(CFStringRef key, CFPropertyListRef value, CFStringRef app) { CFPreferencesSetAppValue(key, value, mapped(app)); }
static Boolean confined_CFPreferencesAppSynchronize(CFStringRef app) { return CFPreferencesAppSynchronize(mapped(app)); }
static Boolean confined_CFPreferencesGetAppBooleanValue(CFStringRef key, CFStringRef app, Boolean *valid) { return CFPreferencesGetAppBooleanValue(key, mapped(app), valid); }
static CFIndex confined_CFPreferencesGetAppIntegerValue(CFStringRef key, CFStringRef app, Boolean *valid) { return CFPreferencesGetAppIntegerValue(key, mapped(app), valid); }
static CFPropertyListRef confined_CFPreferencesCopyValue(CFStringRef key, CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesCopyValue(key, mapped(app), user, host); }
static void confined_CFPreferencesSetValue(CFStringRef key, CFPropertyListRef value, CFStringRef app, CFStringRef user, CFStringRef host) { CFPreferencesSetValue(key, value, mapped(app), user, host); }
static CFDictionaryRef confined_CFPreferencesCopyMultiple(CFArrayRef keys, CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesCopyMultiple(keys, mapped(app), user, host); }
static void confined_CFPreferencesSetMultiple(CFDictionaryRef set, CFArrayRef remove, CFStringRef app, CFStringRef user, CFStringRef host) { CFPreferencesSetMultiple(set, remove, mapped(app), user, host); }
static Boolean confined_CFPreferencesSynchronize(CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesSynchronize(mapped(app), user, host); }
static CFArrayRef confined_CFPreferencesCopyKeyList(CFStringRef app, CFStringRef user, CFStringRef host) { return CFPreferencesCopyKeyList(mapped(app), user, host); }

bool continuum_confine_settings(CFStringRef domain, CFStringRef identifier) {
    if (settingsDomain != NULL || domain == NULL || CFStringGetLength(domain) == 0) return false;
    settingsDomain = CFStringCreateCopy(kCFAllocatorDefault, domain);
    hostedIdentifier = identifier ? CFStringCreateCopy(kCFAllocatorDefault, identifier) : NULL;
    return true;
}

static const struct { const char *symbol; void *replacement; } replacements[] = {
    {"_CFPreferencesCopyAppValue", (void *)confined_CFPreferencesCopyAppValue},
    {"_CFPreferencesSetAppValue", (void *)confined_CFPreferencesSetAppValue},
    {"_CFPreferencesAppSynchronize", (void *)confined_CFPreferencesAppSynchronize},
    {"_CFPreferencesGetAppBooleanValue", (void *)confined_CFPreferencesGetAppBooleanValue},
    {"_CFPreferencesGetAppIntegerValue", (void *)confined_CFPreferencesGetAppIntegerValue},
    {"_CFPreferencesCopyValue", (void *)confined_CFPreferencesCopyValue},
    {"_CFPreferencesSetValue", (void *)confined_CFPreferencesSetValue},
    {"_CFPreferencesCopyMultiple", (void *)confined_CFPreferencesCopyMultiple},
    {"_CFPreferencesSetMultiple", (void *)confined_CFPreferencesSetMultiple},
    {"_CFPreferencesSynchronize", (void *)confined_CFPreferencesSynchronize},
    {"_CFPreferencesCopyKeyList", (void *)confined_CFPreferencesCopyKeyList},
    {"_SecItemAdd", (void *)confined_SecItemAdd},
    {"_SecItemCopyMatching", (void *)confined_SecItemCopyMatching},
    {"_SecItemUpdate", (void *)confined_SecItemUpdate},
    {"_SecItemDelete", (void *)confined_SecItemDelete},
};

// MARK: rewriting an image's pointers

static void rewrite(const struct section_64 *section, intptr_t slide, const struct nlist_64 *symbols, uint32_t symbolCount,
                    const char *strings, uint32_t stringsSize, const uint32_t *indirect, uint32_t indirectCount) {
    void **pointers = (void **)(slide + (intptr_t)section->addr);
    uint64_t count = section->size / sizeof(void *);
    for (uint64_t i = 0; i < count; i++) {
        uint64_t slot = (uint64_t)section->reserved1 + i;
        if (slot >= indirectCount) return;
        uint32_t index = indirect[slot];
        if (index & (INDIRECT_SYMBOL_LOCAL | INDIRECT_SYMBOL_ABS) || index >= symbolCount) continue;
        uint32_t offset = symbols[index].n_un.n_strx;
        if (offset >= stringsSize) continue;
        const char *name = strings + offset;
        for (size_t r = 0; r < sizeof(replacements) / sizeof(replacements[0]); r++) {
            if (strcmp(name, replacements[r].symbol) != 0) continue;
            vm_address_t page = (vm_address_t)&pointers[i] & ~(vm_address_t)(vm_page_size - 1);
            if (vm_protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) break;
            pointers[i] = replacements[r].replacement;
            sites++;
            break;
        }
    }
}

static void confine_image(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *h = (const struct mach_header_64 *)header;
    const struct segment_command_64 *linkedit = NULL;
    const struct symtab_command *symtab = NULL;
    const struct dysymtab_command *dysymtab = NULL;
    const uint8_t *command = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)command;
        if (lc->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64 *)lc)->segname, SEG_LINKEDIT) == 0) linkedit = (const void *)lc;
        else if (lc->cmd == LC_SYMTAB) symtab = (const void *)lc;
        else if (lc->cmd == LC_DYSYMTAB) dysymtab = (const void *)lc;
        command += lc->cmdsize;
    }
    if (!linkedit || !symtab || !dysymtab || dysymtab->nindirectsyms == 0) return;
    uintptr_t base = (uintptr_t)slide + linkedit->vmaddr - linkedit->fileoff;
    const struct nlist_64 *symbols = (const void *)(base + symtab->symoff);
    const char *strings = (const char *)(base + symtab->stroff);
    const uint32_t *indirect = (const uint32_t *)(base + dysymtab->indirectsymoff);
    command = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)command;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const void *)lc;
            const struct section_64 *section = (const struct section_64 *)(segment + 1);
            for (uint32_t s = 0; s < segment->nsects; s++) {
                uint32_t type = section[s].flags & SECTION_TYPE;
                if (type == S_LAZY_SYMBOL_POINTERS || type == S_NON_LAZY_SYMBOL_POINTERS) {
                    rewrite(&section[s], slide, symbols, symtab->nsyms, strings, symtab->strsize, indirect, dysymtab->nindirectsyms);
                }
            }
        }
        command += lc->cmdsize;
    }
}

static void added(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (!dladdr(header, &info) || !info.dli_fname) return;
    char resolved[PATH_MAX];
    if (!realpath(info.dli_fname, resolved)) return;
    // Only images inside the hosted app's own folder.
    if (strncmp(resolved, confinedPath, confinedPathLength) != 0 || resolved[confinedPathLength] != '/') return;
    pthread_mutex_lock(&lock);
    confine_image(header, slide);
    pthread_mutex_unlock(&lock);
}

bool continuum_confine_keychain(CFStringRef group, const char *bundlePath) {
    if (confinedGroup != NULL || group == NULL || bundlePath == NULL || CFStringGetLength(group) == 0) return false;
    if (!realpath(bundlePath, confinedPath)) return false;
    confinedPathLength = strlen(confinedPath);
    confinedGroup = CFStringCreateCopy(kCFAllocatorDefault, group);
    // Called at once for every image already loaded, then for each new one.
    _dyld_register_func_for_add_image(added);
    return true;
}

long continuum_confined_sites(void) { return sites; }
