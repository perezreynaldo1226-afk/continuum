#import <Foundation/Foundation.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <time.h>
#import <unistd.h>

@interface LCSharedUtils : NSObject
+ (nullable NSURL *)appGroupPath;
+ (BOOL)continuumMayBePreparingContainer:(NSString *)folderName;
+ (BOOL)continuumMayBePreparingContainer:(NSString *)folderName inRoot:(NSURL *)rootURL bootID:(nullable NSString *)currentBootID uptime:(double)currentUptime;
+ (BOOL)continuumKey:(NSString *)lhs conflictsWithKey:(NSString *)rhs;
+ (NSArray<NSString *> *)continuumGuestTweakKeysForRoot:(nullable NSString *)tweakRoot tweakFolder:(nullable NSString *)tweakFolder dontInjectTweakLoader:(BOOL)dontInject;
+ (BOOL)continuumMayBePreparingKeys:(NSArray<NSString *> *)keys inRoot:(NSURL *)rootURL bootID:(nullable NSString *)currentBootID uptime:(double)currentUptime;
@end

@implementation LCSharedUtils
+ (nullable NSURL *)appGroupPath { return nil; }
/* EXTRACTED_PREP_READER */
@end

static void check(BOOL cond, const char *msg) {
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", msg);
        exit(1);
    }
}

static void writeFile(NSURL *url, NSData *data) {
    check([data writeToURL:url atomically:YES], "writeFile");
}

static void writeJSON(NSURL *dir, NSString *name, id obj) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    check(data != nil, "encode JSON");
    writeFile([dir URLByAppendingPathComponent:name], data);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        check(argc == 2, "expected temp dir argument");
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *base = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]] isDirectory:YES];
        NSString *bootA = @"11111111-1111-1111-1111-111111111111";
        NSString *bootB = @"22222222-2222-2222-2222-222222222222";
        NSString *tok = @"AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA";
        NSString *tokName = [tok stringByAppendingString:@".json"];
        NSNumber *liveOtherPID = @(getppid());
        NSNumber *deadPID = @(999999);

        // 1. Missing preparations directory -> NO.
        NSURL *rMissing = [base URLByAppendingPathComponent:@"missing" isDirectory:YES];
        [fm createDirectoryAtURL:rMissing withIntermediateDirectories:YES attributes:nil error:nil];
        check(![LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rMissing bootID:bootA uptime:100], "missing dir allows launch");

        // 2. Symlink preparations directory -> YES (fail closed).
        NSURL *rSymDir = [base URLByAppendingPathComponent:@"symdir" isDirectory:YES];
        NSURL *targetDir = [base URLByAppendingPathComponent:@"targetdir" isDirectory:YES];
        [fm createDirectoryAtURL:rSymDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtURL:targetDir withIntermediateDirectories:YES attributes:nil error:nil];
        check(symlink(targetDir.fileSystemRepresentation, [rSymDir URLByAppendingPathComponent:@"ContinuumPreparing-v1"].fileSystemRepresentation) == 0, "symlink dir");
        check([LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rSymDir bootID:bootA uptime:100], "symlink dir refuses");

        // 3. Regular file in place of preparations directory -> YES.
        NSURL *rRegDir = [base URLByAppendingPathComponent:@"regdir" isDirectory:YES];
        [fm createDirectoryAtURL:rRegDir withIntermediateDirectories:YES attributes:nil error:nil];
        writeFile([rRegDir URLByAppendingPathComponent:@"ContinuumPreparing-v1"], [@"{}" dataUsingEncoding:NSUTF8StringEncoding]);
        check([LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rRegDir bootID:bootA uptime:100], "file in place of dir refuses");

        // 4. Valid live owner for same app -> YES; different app -> NO.
        NSURL *rValid = [base URLByAppendingPathComponent:@"valid" isDirectory:YES];
        NSURL *pValid = [rValid URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pValid withIntermediateDirectories:YES attributes:nil error:nil];
        writeJSON(pValid, tokName, @{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @50}});
        check([LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rValid bootID:bootA uptime:100], "live owner same app refuses");
        check(![LCSharedUtils continuumMayBePreparingContainer:@"c2" inRoot:rValid bootID:bootA uptime:100], "live owner other app allows");

        // 5. Pre-restart bootID -> NO; mismatched bootID availability (inconclusive) -> YES.
        check(![LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rValid bootID:bootB uptime:10], "different bootID allows");
        check([LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rValid bootID:nil uptime:10], "inconclusive bootID availability refuses");

        // 6. Dead PID -> NO.
        NSURL *rDead = [base URLByAppendingPathComponent:@"dead" isDirectory:YES];
        NSURL *pDead = [rDead URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pDead withIntermediateDirectories:YES attributes:nil error:nil];
        writeJSON(pDead, tokName, @{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": deadPID, @"boot": @{@"bootID": bootA, @"uptime": @50}});
        check(![LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rDead bootID:bootA uptime:100], "dead PID allows");

        // 7. FIFO .json record must NOT hang and must return YES.
        NSURL *rFifo = [base URLByAppendingPathComponent:@"fifo" isDirectory:YES];
        NSURL *pFifo = [rFifo URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pFifo withIntermediateDirectories:YES attributes:nil error:nil];
        check(mkfifo([pFifo URLByAppendingPathComponent:tokName].fileSystemRepresentation, 0600) == 0, "mkfifo");
        check([LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rFifo bootID:bootA uptime:100], "FIFO refuses without hanging");

        // 8. Symlink .json record -> YES even for unrelated app c2 (realJSON only names c1).
        NSURL *rSymFile = [base URLByAppendingPathComponent:@"symfile" isDirectory:YES];
        NSURL *pSymFile = [rSymFile URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pSymFile withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *realJSON = [pValid URLByAppendingPathComponent:tokName];
        check(symlink(realJSON.fileSystemRepresentation, [pSymFile URLByAppendingPathComponent:tokName].fileSystemRepresentation) == 0, "symlink json");
        check([LCSharedUtils continuumMayBePreparingContainer:@"c2" inRoot:rSymFile bootID:bootA uptime:100], "symlink json refuses unrelated app");

        // 9. Exact 65536-byte valid padded record allows c2; 65537-byte valid padded record refuses c2.
        NSData *validBytes = [NSJSONSerialization dataWithJSONObject:@{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @50}} options:0 error:nil];
        check(validBytes != nil && validBytes.length < 65536, "valid JSON smaller than size limit");
        NSURL *rExact = [base URLByAppendingPathComponent:@"exact" isDirectory:YES];
        NSURL *pExact = [rExact URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pExact withIntermediateDirectories:YES attributes:nil error:nil];
        NSMutableData *exactData = [validBytes mutableCopy];
        NSMutableData *exactPad = [NSMutableData dataWithLength:(65536 - validBytes.length)];
        memset(exactPad.mutableBytes, ' ', exactPad.length);
        [exactData appendData:exactPad];
        writeFile([pExact URLByAppendingPathComponent:tokName], exactData);
        check(![LCSharedUtils continuumMayBePreparingContainer:@"c2" inRoot:rExact bootID:bootA uptime:100], "65536-byte valid padded record allows unrelated app");

        NSURL *rBig = [base URLByAppendingPathComponent:@"big" isDirectory:YES];
        NSURL *pBig = [rBig URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pBig withIntermediateDirectories:YES attributes:nil error:nil];
        NSMutableData *bigData = [exactData mutableCopy];
        [bigData appendBytes:" " length:1];
        writeFile([pBig URLByAppendingPathComponent:tokName], bigData);
        check([LCSharedUtils continuumMayBePreparingContainer:@"c2" inRoot:rBig bootID:bootA uptime:100], "65537-byte valid padded record refuses unrelated app");

        // 10. Malformed schema / bool schema / token mismatch / non-string apps / bool hostPID / missing boot / negative uptime / bad bootID.
        // Query c2 (not named in valid apps) and keep bootID: bootA except where boot/bootID is under test.
        NSArray<NSDictionary *> *badRecords = @[
            @{@"schema": @2, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @1}},
            @{@"schema": @YES, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @1}},
            @{@"schema": @1, @"token": @"BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB", @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @1}},
            @{@"schema": @1, @"token": tok, @"apps": @[@123], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @1}},
            @{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": @YES, @"boot": @{@"bootID": bootA, @"uptime": @1}},
            @{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID},
            @{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @(-1)}},
            @{@"schema": @1, @"token": tok, @"apps": @[@"c1"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": @"not-a-uuid", @"uptime": @1}},
        ];
        for (NSUInteger i = 0; i < badRecords.count; i++) {
            NSURL *rBad = [base URLByAppendingPathComponent:[NSString stringWithFormat:@"bad-%lu", (unsigned long)i] isDirectory:YES];
            NSURL *pBad = [rBad URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
            [fm createDirectoryAtURL:pBad withIntermediateDirectories:YES attributes:nil error:nil];
            writeJSON(pBad, tokName, badRecords[i]);
            check([LCSharedUtils continuumMayBePreparingContainer:@"c2" inRoot:rBad bootID:bootA uptime:100], "malformed record refuses unrelated app");
        }

        // 11. Corrupt non-JSON file -> YES.
        NSURL *rCorrupt = [base URLByAppendingPathComponent:@"corrupt" isDirectory:YES];
        NSURL *pCorrupt = [rCorrupt URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pCorrupt withIntermediateDirectories:YES attributes:nil error:nil];
        writeFile([pCorrupt URLByAppendingPathComponent:tokName], [@"{not json" dataUsingEncoding:NSUTF8StringEncoding]);
        check([LCSharedUtils continuumMayBePreparingContainer:@"c1" inRoot:rCorrupt bootID:bootA uptime:100], "corrupt JSON refuses");

        // 12. Shared tweak-key conflict matching, opt-out, traversal fail-closed, and multi-key prep reader.
        check([LCSharedUtils continuumKey:@"tweak-tree:/Tweaks/Shared" conflictsWithKey:@"tweak:/Tweaks/Shared/Sub"], "subtree conflicts with nested folder");
        check(![LCSharedUtils continuumKey:@"tweak-tree:/Tweaks/Foo" conflictsWithKey:@"tweak-tree:/Tweaks/FooBar"], "sibling prefix does not falsely conflict");
        check([LCSharedUtils continuumKey:@"tweak:*" conflictsWithKey:@"tweak:/Tweaks/Any"], "wildcard conflicts with any tweak key");
        check(![LCSharedUtils continuumKey:@"tweak:/Tweaks/Any" conflictsWithKey:@"container-1"], "tweak key never conflicts with container key");
        NSArray<NSString *> *optOutKeys = [LCSharedUtils continuumGuestTweakKeysForRoot:@"/Tweaks" tweakFolder:@"Shared" dontInjectTweakLoader:YES];
        check(optOutKeys.count == 0, "opt-out guest loads no tweaks");
        NSArray<NSString *> *traversalKeys = [LCSharedUtils continuumGuestTweakKeysForRoot:@"/Tweaks" tweakFolder:@"../escape" dontInjectTweakLoader:NO];
        check([traversalKeys isEqualToArray:@[@"tweak:*"]], "traversal tweak folder fails closed to wildcard");

        NSURL *rTweak = [base URLByAppendingPathComponent:@"tweakprep" isDirectory:YES];
        NSURL *pTweak = [rTweak URLByAppendingPathComponent:@"ContinuumPreparing-v1" isDirectory:YES];
        [fm createDirectoryAtURL:pTweak withIntermediateDirectories:YES attributes:nil error:nil];
        writeJSON(pTweak, tokName, @{@"schema": @1, @"token": tok, @"apps": @[@"tweak-tree:/Tweaks/Shared"], @"hostPID": liveOtherPID, @"boot": @{@"bootID": bootA, @"uptime": @50}});
        check([LCSharedUtils continuumMayBePreparingKeys:@[@"c2", @"tweak-tree:/Tweaks/Shared/Sub"] inRoot:rTweak bootID:bootA uptime:100], "prep on shared tweak tree blocks guest loading nested folder");
        check(![LCSharedUtils continuumMayBePreparingKeys:@[@"c2", @"tweak-tree:/Tweaks/Other"] inRoot:rTweak bootID:bootA uptime:100], "prep on shared tweak tree allows unrelated folder");
        check(![LCSharedUtils continuumMayBePreparingKeys:@[@"c2"] inRoot:rTweak bootID:bootA uptime:100], "prep on shared tweak tree allows opt-out guest with no tweak keys");

        NSURL *realParent = [base URLByAppendingPathComponent:@"realParent" isDirectory:YES];
        NSURL *linkParent = [base URLByAppendingPathComponent:@"linkParent" isDirectory:YES];
        [fm createDirectoryAtURL:realParent withIntermediateDirectories:YES attributes:nil error:nil];
        check(symlink(realParent.fileSystemRepresentation, linkParent.fileSystemRepresentation) == 0, "symlink parent");
        NSURL *createdViaLink = [linkParent URLByAppendingPathComponent:@"CreatedLater" isDirectory:YES];
        NSURL *createdViaReal = [realParent URLByAppendingPathComponent:@"CreatedLater" isDirectory:YES];
        NSString *beforeViaLink = [LCSharedUtils continuumNormalizeTweakPath:createdViaLink.path];
        NSString *beforeViaReal = [LCSharedUtils continuumNormalizeTweakPath:createdViaReal.path];
        check([beforeViaLink isEqualToString:beforeViaReal], "nonexistent path normalizes symlinked ancestor identically");
        check([fm createDirectoryAtURL:createdViaReal withIntermediateDirectories:YES attributes:nil error:nil], "create folder");
        NSString *afterViaLink = [LCSharedUtils continuumNormalizeTweakPath:createdViaLink.path];
        NSString *afterViaReal = [LCSharedUtils continuumNormalizeTweakPath:createdViaReal.path];
        check([beforeViaLink isEqualToString:afterViaLink] && [afterViaLink isEqualToString:afterViaReal], "normalized key matches before and after folder creation");

        NSURL *symRoot = [base URLByAppendingPathComponent:@"symGlobalRoot" isDirectory:YES];
        NSURL *symTarget = [base URLByAppendingPathComponent:@"symTarget" isDirectory:YES];
        [fm createDirectoryAtURL:symRoot withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtURL:symTarget withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *globalLink = [symRoot URLByAppendingPathComponent:@"global"];
        check(symlink(symTarget.fileSystemRepresentation, globalLink.fileSystemRepresentation) == 0, "create global symlink");
        check([[LCSharedUtils continuumGuestTweakKeysForRoot:symRoot.path tweakFolder:nil dontInjectTweakLoader:NO] isEqualToArray:@[@"tweak:*"]], "symlinked global alias fails closed");
        check(unlink(globalLink.fileSystemRepresentation) == 0, "unlink global");
        check(symlink([base URLByAppendingPathComponent:@"missingTarget"].fileSystemRepresentation, globalLink.fileSystemRepresentation) == 0, "create dangling global symlink");
        check([[LCSharedUtils continuumGuestTweakKeysForRoot:symRoot.path tweakFolder:nil dontInjectTweakLoader:NO] isEqualToArray:@[@"tweak:*"]], "dangling global symlink fails closed");
        check(unlink(globalLink.fileSystemRepresentation) == 0, "unlink dangling global");
        NSURL *appLink = [symRoot URLByAppendingPathComponent:@"AppLink"];
        check(symlink(symTarget.fileSystemRepresentation, appLink.fileSystemRepresentation) == 0, "create app folder symlink");
        check([[LCSharedUtils continuumGuestTweakKeysForRoot:symRoot.path tweakFolder:@"AppLink" dontInjectTweakLoader:NO] isEqualToArray:@[@"tweak:*"]], "symlinked tweakFolder fails closed");
        check([[LCSharedUtils continuumGuestTweakKeysForRoot:symRoot.path tweakFolder:@"AppLink/nested" dontInjectTweakLoader:NO] isEqualToArray:@[@"tweak:*"]], "nested symlink segment fails closed");

        printf("PrepReaderTests passed (12 suites).\n");
    }
    return 0;
}
