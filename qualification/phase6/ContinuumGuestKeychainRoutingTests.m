// Compile after the CONTINUUM GUEST KEYCHAIN ROUTING section of the patched LiveContainer's
// LiveContainer/Tweaks/SecItem.m (the run_continuum_account_tests.py runner puts them together). The section's own
// hooks, with the system calls replaced by recorders: what each covered call would send, exactly, and that a refused
// call is answered with the refusal and never sent again without the guest's group. Ordinary routing only: this is
// not isolation against hostile code in the same process.
#import <Foundation/Foundation.h>
#import <Security/Security.h>

static NSMutableArray<NSDictionary *> *sent;
static OSStatus nextStatus = errSecSuccess;
static int refusals = 0;

static OSStatus answer(void) {
    if (refusals > 0) { refusals--; return errSecInteractionNotAllowed; }
    return nextStatus;
}
static OSStatus fakeAdd(CFDictionaryRef a, CFTypeRef *r) { [sent addObject:(__bridge NSDictionary *)a]; return answer(); }
static OSStatus fakeCopy(CFDictionaryRef q, CFTypeRef *r) { [sent addObject:(__bridge NSDictionary *)q]; return answer(); }
static OSStatus fakeUpdate(CFDictionaryRef q, CFDictionaryRef a) {
    [sent addObject:@{@"query": (__bridge NSDictionary *)q, @"changes": (__bridge NSDictionary *)a}]; return answer();
}
static OSStatus fakeDelete(CFDictionaryRef q) { [sent addObject:(__bridge NSDictionary *)q]; return answer(); }
static SecKeyRef fakeRandom(CFDictionaryRef p, CFErrorRef *e) { [sent addObject:(__bridge NSDictionary *)p]; answer(); return NULL; }
static SecKeyRef fakeWithData(CFDataRef d, CFDictionaryRef p, CFErrorRef *e) { [sent addObject:(__bridge NSDictionary *)p]; answer(); return NULL; }
static OSStatus fakePair(CFDictionaryRef p, SecKeyRef *pub, SecKeyRef *priv) { [sent addObject:(__bridge NSDictionary *)p]; return answer(); }

OSStatus (*orig_SecItemAdd)(CFDictionaryRef, CFTypeRef *) = fakeAdd;
OSStatus (*orig_SecItemCopyMatching)(CFDictionaryRef, CFTypeRef *) = fakeCopy;
OSStatus (*orig_SecItemUpdate)(CFDictionaryRef, CFDictionaryRef) = fakeUpdate;
OSStatus (*orig_SecItemDelete)(CFDictionaryRef) = fakeDelete;
SecKeyRef (*orig_SecKeyCreateRandomKey)(CFDictionaryRef, CFErrorRef *) = fakeRandom;
SecKeyRef (*orig_SecKeyCreateWithData)(CFDataRef, CFDictionaryRef, CFErrorRef *) = fakeWithData;
OSStatus (*orig_SecKeyGeneratePair)(CFDictionaryRef, SecKeyRef *, SecKeyRef *) = fakePair;

#include "Routing.inc"

#define check(condition, what) do { if (!(condition)) { fprintf(stderr, "FAILED: %s\n", what); return 1; } } while (0)

static NSString *const guest = @"TEAM123456.com.kdt.livecontainer.shared.7";
static NSString *const continuum = @"TEAM123456.com.kdt.livecontainer.shared";

static BOOL inGuestGroup(NSDictionary *d) {
    if (![d[(__bridge id)kSecAttrAccessGroup] isEqual:guest]) return NO;
    for (id key in @[(__bridge id)kSecPrivateKeyAttrs, (__bridge id)kSecPublicKeyAttrs]) {
        if (d[key] && ![d[key][(__bridge id)kSecAttrAccessGroup] isEqual:guest]) return NO;
    }
    return YES;
}

int main(void) {
    @autoreleasepool {
        sent = [NSMutableArray array];
        accessGroup = guest;
        containerId = @"container";
        // A guest naming Continuum's own group, at the top and inside each key's attributes.
        NSDictionary *item = @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword, (__bridge id)kSecAttrAccount: @"a",
                               (__bridge id)kSecAttrAccessGroup: continuum};
        NSDictionary *key = @{(__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom,
                              (__bridge id)kSecAttrAccessGroup: continuum,
                              (__bridge id)kSecPrivateKeyAttrs: @{(__bridge id)kSecAttrIsPermanent: @YES, (__bridge id)kSecAttrAccessGroup: continuum},
                              (__bridge id)kSecPublicKeyAttrs: @{(__bridge id)kSecAttrAccessGroup: continuum}};
        NSDictionary *keyNoNested = @{(__bridge id)kSecAttrKeyType: (__bridge id)kSecAttrKeyTypeECSECPrimeRandom};

        check(new_SecItemAdd((__bridge CFDictionaryRef)item, NULL) == errSecSuccess, "add");
        check(new_SecItemCopyMatching((__bridge CFDictionaryRef)item, NULL) == errSecSuccess, "copy");
        check(new_SecItemUpdate((__bridge CFDictionaryRef)item, (__bridge CFDictionaryRef)item) == errSecSuccess, "update");
        check(new_SecItemDelete((__bridge CFDictionaryRef)item) == errSecSuccess, "delete");
        CFErrorRef error = NULL;
        new_SecKeyCreateRandomKey((__bridge CFDictionaryRef)key, &error);
        new_SecKeyCreateWithData((__bridge CFDataRef)[NSData data], (__bridge CFDictionaryRef)key, &error);
        check(new_SecKeyGeneratePair((__bridge CFDictionaryRef)key, NULL, NULL) == errSecSuccess, "pair");
        new_SecKeyCreateRandomKey((__bridge CFDictionaryRef)keyNoNested, &error);
        check(sent.count == 8, "each covered call is sent exactly once");
        check(inGuestGroup(sent[0]) && [sent[0][@"alis"] isEqual:@"container"], "an added item isn't in the guest's group");
        check(inGuestGroup(sent[1]) && inGuestGroup(sent[3]), "a search or delete reaches another group");
        check(inGuestGroup(sent[2][@"query"]) && inGuestGroup(sent[2][@"changes"]), "an update reaches or moves into another group");
        for (NSUInteger i = 4; i < 7; i++) {
            check(inGuestGroup(sent[i]), "a key, or its private or public attributes, goes to another group");
            check([sent[i][(__bridge id)kSecPrivateKeyAttrs][(__bridge id)kSecAttrIsPermanent] isEqual:@YES], "a key's other attributes are lost");
        }
        check(inGuestGroup(sent[7]) && !sent[7][(__bridge id)kSecPrivateKeyAttrs], "key attributes are added that weren't asked for");
        check([item[(__bridge id)kSecAttrAccessGroup] isEqual:continuum], "the caller's own dictionary is changed");

        // Refused once: the refusal is the answer; nothing is sent again, with or without the group.
        [sent removeAllObjects];
        refusals = 1;
        check(new_SecItemCopyMatching((__bridge CFDictionaryRef)item, NULL) == errSecInteractionNotAllowed && sent.count == 1, "a refused search is sent again");
        refusals = 1;
        check(new_SecItemAdd((__bridge CFDictionaryRef)item, NULL) == errSecInteractionNotAllowed && sent.count == 2, "a refused add is sent again");
        refusals = 1;
        check(new_SecKeyCreateRandomKey((__bridge CFDictionaryRef)key, &error) == NULL && sent.count == 3, "a refused key is made again");
        nextStatus = errSecMissingEntitlement;
        check(new_SecItemDelete((__bridge CFDictionaryRef)item) == errSecMissingEntitlement && sent.count == 4, "a delete without the entitlement is sent again");
        nextStatus = errSecSuccess;
        for (NSDictionary *d in sent) check(inGuestGroup(d), "a retried call left the guest's group");

        // Key attributes that can't be routed are refused, not passed on.
        [sent removeAllObjects];
        NSDictionary *bad = @{(__bridge id)kSecPrivateKeyAttrs: @"not a dictionary"};
        error = NULL;
        check(new_SecKeyCreateRandomKey((__bridge CFDictionaryRef)bad, &error) == NULL && error && CFErrorGetCode(error) == errSecParam, "bad key attributes");
        CFRelease(error); error = NULL;
        check(new_SecKeyCreateWithData((__bridge CFDataRef)[NSData data], (__bridge CFDictionaryRef)bad, &error) == NULL && error, "bad key attributes");
        CFRelease(error);
        check(new_SecKeyCreateRandomKey((__bridge CFDictionaryRef)bad, NULL) == NULL, "a refusal with nowhere to report it");
        check(new_SecKeyGeneratePair((__bridge CFDictionaryRef)@{(__bridge id)kSecPublicKeyAttrs: @[]}, NULL, NULL) == errSecParam, "bad pair attributes");
        check(new_SecItemAdd((__bridge CFDictionaryRef)bad, NULL) == errSecParam, "bad item attributes");
        check(sent.count == 0, "a call that can't be routed is sent");

        // A guest with no group of its own: every call goes to a group nobody is signed for.
        accessGroup = @"continuum.no-keychain-group";
        new_SecItemCopyMatching((__bridge CFDictionaryRef)item, NULL);
        new_SecKeyGeneratePair((__bridge CFDictionaryRef)key, NULL, NULL);
        check([sent[0][(__bridge id)kSecAttrAccessGroup] isEqual:accessGroup]
              && [sent[1][(__bridge id)kSecPrivateKeyAttrs][(__bridge id)kSecAttrAccessGroup] isEqual:accessGroup], "a guest without a group reaches one");
    }
    puts("Guest keychain routing passed: every covered call, and each key's private and public attributes, go to the guest's own group; a refusal isn't retried; unroutable attributes are refused.");
    return 0;
}
