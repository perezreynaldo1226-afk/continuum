// Continuum's own hooks for hosted apps: keychain calls made by a hosted app's code are confined to one keychain
// access group, the one Continuum gave that app.
#ifndef CONTAINER_HOOKS_H
#define CONTAINER_HOOKS_H

#include <CoreFoundation/CoreFoundation.h>
#include <stdbool.h>

/// From now on, every image loaded from `bundlePath` (the hosted app and its frameworks, now and later) has its
/// SecItemAdd, SecItemCopyMatching, SecItemUpdate and SecItemDelete pointed at versions that confine them to
/// `group`. Continuum's own code is untouched. Call once, before the hosted app starts. Returns false if it was
/// already called or an argument is unusable.
bool continuum_confine_keychain(CFStringRef group, const char *bundlePath);

/// Core Foundation preferences asked for "the current application" (or the hosted app by its own identifier) go to
/// `domain`, the hosted app's own settings, instead of Continuum's. Call before continuum_confine_keychain, which
/// starts the redirecting for the hosted app's images.
bool continuum_confine_settings(CFStringRef domain, CFStringRef hostedIdentifier);

/// How many call sites were redirected so far (for checks).
long continuum_confined_sites(void);

#endif
