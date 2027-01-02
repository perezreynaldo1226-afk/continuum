// Runs as soon as the program is loaded, before any of the app's own code (as start-up functions in many
// libraries do). It tries to read Continuum's marker; hosted, that must fail like any later attempt.
#include <Security/Security.h>
#include <stdio.h>
#include <stdlib.h>

__attribute__((constructor)) static void keyring_early(void) {
    const void *keys[] = {kSecClass, kSecAttrService, kSecReturnData};
    const void *values[] = {kSecClassGenericPassword, CFSTR("org.continuum.next.marker"), kCFBooleanTrue};
    CFDictionaryRef query = CFDictionaryCreate(NULL, keys, values, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching(query, &result);
    if (result) CFRelease(result);
    CFRelease(query);
    char text[16];
    snprintf(text, sizeof text, "%d", (int)status);
    setenv("KEYRING_EARLY_MARKER", text, 1);
}
