// Resolve only data, never modules, via the user's working directory or picker.
#import <Cocoa/Cocoa.h>
#include <mach-o/dyld.h>
#include <limits.h>

extern "C" int AliceModulePath(char *out,size_t cap,const char *name) {
    char path[PATH_MAX],resolved[PATH_MAX]; uint32_t size=sizeof(path);
    if (_NSGetExecutablePath(path,&size) || !realpath(path,resolved)) return 0;
    char *end=strrchr(resolved,'/'); if (!end) return 0;
    *end=0;
    int n=snprintf(out,cap,"%s/%s.so",resolved,name);
    return n>0 && (size_t)n<cap;
}
// SDL's registration defaults can be outranked by an explicit global YES.
// A volatile argument-domain override affects this process only, not the user
// preferences of Alice, Terminal, or any other application.
extern "C" void AliceMovementKeys() {
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    if (![defaults boolForKey:@"ApplePressAndHoldEnabled"]) return;
    NSMutableDictionary *args=[[defaults volatileDomainForName:NSArgumentDomain] mutableCopy];
    if (!args) args=[NSMutableDictionary dictionary];
    args[@"ApplePressAndHoldEnabled"]=@NO;
    [defaults removeVolatileDomainForName:NSArgumentDomain];
    [defaults setVolatileDomain:args forName:NSArgumentDomain];
}
extern "C" int AlicePressAndHold() {
    return [NSUserDefaults.standardUserDefaults boolForKey:@"ApplePressAndHoldEnabled"];
}
static bool ready(NSString *root) {
    if (!root.length) return false;
    for (NSString *file in @[@"pak0.pk3",@"pak1_large.pk3",@"pak2.pk3",@"pak3.pk3",@"pak4_english.pk3",@"pak5_mod.pk3",
                             @"pak6_fixes.pk3",@"pak7_extra.pk3",@"bind_pc.scr",@"title_bg.tga",
                             @"INT/main2.urc",@"INT/newgame2.urc",@"INT/legalplate.tga"]) {
        NSString *path=[[root stringByAppendingPathComponent:@"base"] stringByAppendingPathComponent:file];
        if (access(path.fileSystemRepresentation,R_OK)) return false;
    }
    return true;
}
// Import to a new directory, without overwriting an installation or ever
// executing the Windows binary. Only user-selected, trusted original archives.
static NSString *importArchive(NSString *src,NSString *profile) {
    NSFileManager *fm=NSFileManager.defaultManager;
    NSString *tmp=[profile stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (![fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil]) return nil;
    NSString *dest=[profile stringByAppendingPathComponent:@"Game"];
    NSString *root=[tmp stringByAppendingPathComponent:@"Alice1/bin"];
    BOOL ok=NO;
    @try {
        NSTask *task=[NSTask new];
        task.executableURL=[NSURL fileURLWithPath:@"/usr/bin/tar"];
        task.arguments=@[@"-xf",src,@"-C",tmp,@"Alice1/bin/base/pak*.pk3",@"Alice1/bin/base/bind_pc.scr",
                         @"Alice1/bin/base/*.tga",@"Alice1/bin/base/INT/"];
        if (![task launchAndReturnError:nil]) return nil;
        [task waitUntilExit]; if (task.terminationStatus) return nil;
        for (NSString *name in @[@"pak6_fixes.pk3",@"pak7_extra.pk3"]) {
            NSString *overlay=[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:name];
            NSString *out=[[root stringByAppendingPathComponent:@"base"] stringByAppendingPathComponent:name];
            if (![fm copyItemAtPath:overlay toPath:out error:nil]) return nil;
        }
        if (ready(root)) ok=[fm moveItemAtPath:root toPath:dest error:nil];
    } @finally {
        [fm removeItemAtPath:tmp error:nil];
    }
    return ok ? dest : nil;
}
static bool hasUltra(NSString *root) {
    for (NSString *name in @[@"ultra/alice-paint.pk3",@"ultra/alice-relief.pk3"]) {
        NSString *file=[root stringByAppendingPathComponent:name];
        if (access(file.fileSystemRepresentation,R_OK)) return false;
    }
    return true;
}
static int chooseData(const char *profile,int hidden,int ultra) {
    const char *explicitPath=getenv("ALICE_DATA");
    if (explicitPath && *explicitPath) return chdir(explicitPath)==0;
    NSBundle *bundle=NSBundle.mainBundle;
    if (![bundle.bundlePath.pathExtension isEqual:@"app"]) return 1;
    NSString *sibling=[bundle.bundlePath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"game"];
    // Packaged tests use the same sibling lookup as Finder, but never read the
    // user's saved path, open a panel, or write to the interactive profile.
    if (hidden) return ready(sibling) && chdir(sibling.fileSystemRepresentation)==0;
    NSString *prefs=[NSString stringWithUTF8String:profile];
    NSString *record=[prefs stringByAppendingPathComponent:@"DataPath.txt"];
    NSString *saved=[NSString stringWithContentsOfFile:record encoding:NSUTF8StringEncoding error:nil];
    if (!(NSEvent.modifierFlags & NSEventModifierFlagOption)) {
        NSArray *roots=@[saved ?: @"",sibling,[prefs stringByAppendingPathComponent:@"Game"]];
        // A remembered stock installation must not hide a complete Ultra
        // install beside the app. Do not change the saved preference.
        if (ultra) for (NSString *path in roots)
            if (ready(path) && hasUltra(path)) return chdir(path.fileSystemRepresentation)==0;
        for (NSString *path in roots)
            if (ready(path)) return chdir(path.fileSystemRepresentation)==0;
    }
    NSOpenPanel *panel=NSOpenPanel.openPanel;
    panel.canChooseDirectories=YES; panel.canChooseFiles=YES; panel.allowsMultipleSelection=NO;
    panel.message=@"Choose a 7z archive of the English 2011 PC release (with Alice1/bin/base inside), or a prepared Mac game folder.";
    while ([panel runModal]==NSModalResponseOK) {
        NSString *root=panel.URL.path;
        if ([root.pathExtension.lowercaseString isEqual:@"7z"]) root=importArchive(root,prefs);
        if ([root.lastPathComponent isEqual:@"base"]) root=root.stringByDeletingLastPathComponent;
        if (ready(root) && chdir(root.fileSystemRepresentation)==0) {
            [root writeToFile:record atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return 1;
        }
        NSAlert *error=[NSAlert new];
        error.messageText=@"Alice could not open that installation.";
        error.informativeText=@"Choose a folder prepared with the Mac tools or a 7z archive containing Alice1/bin/base. Importing uses about 700 MB of disk space in your game profile and won’t overwrite an existing import.";
        [error runModal];
    }
    return 0;
}
extern "C" int AliceDataDirectory(const char *profile,int hidden,int ultra) {
    if (!chooseData(profile,hidden,ultra)) return 0;
    if (ultra && !hasUltra(@".")) {
        NSString *message=[NSString stringWithFormat:@"--ultra needs both alice-paint.pk3 and alice-relief.pk3 in %@/ultra. Start without --ultra to play with the original artwork.",NSFileManager.defaultManager.currentDirectoryPath];
        fprintf(stderr,"%s\n",message.UTF8String);
        if (!hidden) {
            NSAlert *error=[NSAlert new];
            error.messageText=@"Ultra artwork is not installed here.";
            error.informativeText=message;
            [error runModal];
        }
        return -1;
    }
    return 1;
}
