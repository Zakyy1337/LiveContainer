//
//  SecItem.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import "utils.h"
#import <CommonCrypto/CommonDigest.h>
#import "../../litehook/src/litehook.h"
#import "LCSharedUtils.h"

extern void* (*msHookFunction)(void *symbol, void *hook, void **old);
OSStatus (*orig_SecItemAdd)(CFDictionaryRef attributes, CFTypeRef *result) = SecItemAdd;
OSStatus (*orig_SecItemCopyMatching)(CFDictionaryRef query, CFTypeRef *result) = SecItemCopyMatching;
OSStatus (*orig_SecItemUpdate)(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) = SecItemUpdate;
OSStatus (*orig_SecItemDelete)(CFDictionaryRef query) = SecItemDelete;
SecKeyRef (*orig_SecKeyCreateRandomKey)(CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateRandomKey;
SecKeyRef (*orig_SecKeyCreateWithData)(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateWithData;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
OSStatus (*orig_SecKeyGeneratePair)(CFDictionaryRef query, SecKeyRef *publicKey, SecKeyRef *privateKey) = SecKeyGeneratePair;
#pragma clang diagnostic pop
NSString* accessGroup = nil;
NSString* containerId = nil;
// Whether the container's access group is usable (entitled). When NO, isolation relies on the container tag only.
static BOOL lcEnforceAccessGroup = YES;
// Group 0 (TEAM.com.kdt.livecontainer.shared) is the shared/default group: items added without an
// access group land there, so for group 0 the access group alone does not isolate containers.
static BOOL lcAccessGroupIsShared = NO;

// kSecAttrAlias. LiveContainer already stores the container folder name here on SecItemAdd
// (see LCUtils.removeAppKeychain), so it is used as a per-container tag.
static NSString * const lcContainerTagKey = @"alis";

// Mutable copy of a keychain dictionary with the container's access group forced
// (overwriting any group the guest app requested, e.g. its own team-prefixed group).
static NSMutableDictionary *LCKeychainIsolatedCopy(CFDictionaryRef dict) {
    NSMutableDictionary *copy = nil;
    if (dict && CFGetTypeID(dict) == CFDictionaryGetTypeID()) {
        copy = [(__bridge NSDictionary *)dict mutableCopy];
    }
    if (!copy) {
        copy = [NSMutableDictionary dictionary];
    }
    if (lcEnforceAccessGroup && accessGroup.length > 0) {
        copy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    }
    return copy;
}

static void LCKeychainApplyContainerTag(NSMutableDictionary *dict) {
    if (dict && containerId.length > 0) {
        dict[lcContainerTagKey] = containerId;
    }
}

// Dropping the container tag is only safe when a dedicated (non-shared) access group is enforced.
static BOOL LCKeychainCanDropContainerTag(void) {
    return lcEnforceAccessGroup && !lcAccessGroupIsShared && accessGroup.length > 0;
}

OSStatus new_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    NSMutableDictionary *attributesCopy = LCKeychainIsolatedCopy(attributes);
    LCKeychainApplyContainerTag(attributesCopy);

    OSStatus status = orig_SecItemAdd((__bridge CFDictionaryRef)attributesCopy, result);
    if (status == errSecParam && attributesCopy[lcContainerTagKey] && LCKeychainCanDropContainerTag()) {
        // The tag may be unsupported for this item class: drop only the tag, keep the access group.
        [attributesCopy removeObjectForKey:lcContainerTagKey];
        status = orig_SecItemAdd((__bridge CFDictionaryRef)attributesCopy, result);
    }
    // Never retry with the unrestricted original attributes.
    return status;
}

OSStatus new_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    NSMutableDictionary *queryCopy = LCKeychainIsolatedCopy(query);
    LCKeychainApplyContainerTag(queryCopy);

    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)queryCopy, result);
    if (status == errSecParam && queryCopy[lcContainerTagKey] && LCKeychainCanDropContainerTag()) {
        // if this search doesn't support the container tag, keep the access group restriction
        [queryCopy removeObjectForKey:lcContainerTagKey];
        status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)queryCopy, result);
    }
    // Never retry with the unrestricted original query.
    return status;
}

OSStatus new_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    NSMutableDictionary *queryCopy = LCKeychainIsolatedCopy(query);
    LCKeychainApplyContainerTag(queryCopy);

    NSMutableDictionary *attrCopy = nil;
    if (attributesToUpdate && CFGetTypeID(attributesToUpdate) == CFDictionaryGetTypeID()) {
        attrCopy = LCKeychainIsolatedCopy(attributesToUpdate);
        // Do not let the guest move the item into another access group or retag it.
        LCKeychainApplyContainerTag(attrCopy);
    }

    CFDictionaryRef attrRef = attrCopy ? (__bridge CFDictionaryRef)attrCopy : attributesToUpdate;
    OSStatus status = orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy, attrRef);

    if (status == errSecParam && LCKeychainCanDropContainerTag()) {
        [queryCopy removeObjectForKey:lcContainerTagKey];
        [attrCopy removeObjectForKey:lcContainerTagKey];
        attrRef = attrCopy ? (__bridge CFDictionaryRef)attrCopy : attributesToUpdate;
        status = orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy, attrRef);
    }

    return status;
}

OSStatus new_SecItemDelete(CFDictionaryRef query) {
    NSMutableDictionary *queryCopy = LCKeychainIsolatedCopy(query);
    LCKeychainApplyContainerTag(queryCopy);
    OSStatus status = orig_SecItemDelete((__bridge CFDictionaryRef)queryCopy);
    if (status == errSecParam && queryCopy[lcContainerTagKey] && LCKeychainCanDropContainerTag()) {
        [queryCopy removeObjectForKey:lcContainerTagKey];
        status = orig_SecItemDelete((__bridge CFDictionaryRef)queryCopy);
    }
    return status;
}

SecKeyRef new_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    NSMutableDictionary *paramsCopy = LCKeychainIsolatedCopy(parameters);
    LCKeychainApplyContainerTag(paramsCopy);
    SecKeyRef key = orig_SecKeyCreateRandomKey((__bridge CFDictionaryRef)paramsCopy, error);
    if (!key && paramsCopy[lcContainerTagKey] && LCKeychainCanDropContainerTag() && error && *error && CFErrorGetCode(*error) == errSecParam) {
        CFRelease(*error);
        *error = NULL;
        [paramsCopy removeObjectForKey:lcContainerTagKey];
        key = orig_SecKeyCreateRandomKey((__bridge CFDictionaryRef)paramsCopy, error);
    }
    return key;
}

SecKeyRef new_SecKeyCreateWithData(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) {
    NSMutableDictionary *paramsCopy = LCKeychainIsolatedCopy(parameters);
    LCKeychainApplyContainerTag(paramsCopy);
    SecKeyRef key = orig_SecKeyCreateWithData(keyData, (__bridge CFDictionaryRef)paramsCopy, error);
    if (!key && paramsCopy[lcContainerTagKey] && LCKeychainCanDropContainerTag() && error && *error && CFErrorGetCode(*error) == errSecParam) {
        CFRelease(*error);
        *error = NULL;
        [paramsCopy removeObjectForKey:lcContainerTagKey];
        key = orig_SecKeyCreateWithData(keyData, (__bridge CFDictionaryRef)paramsCopy, error);
    }
    return key;
}

OSStatus new_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    NSMutableDictionary *queryCopy = LCKeychainIsolatedCopy(parameters);
    LCKeychainApplyContainerTag(queryCopy);
    OSStatus status = orig_SecKeyGeneratePair((__bridge CFDictionaryRef)queryCopy, publicKey, privateKey);
    if (status == errSecParam && queryCopy[lcContainerTagKey] && LCKeychainCanDropContainerTag()) {
        [queryCopy removeObjectForKey:lcContainerTagKey];
        status = orig_SecKeyGeneratePair((__bridge CFDictionaryRef)queryCopy, publicKey, privateKey);
    }
    return status;
}

void SecItemGuestHooksInit(void)  {
    // HuntX 3.8.20: envProfile.isolateKeychain=false -> no keychain isolation hooks (guest sees the host keychain).
    NSDictionary *hxInfo = [NSUserDefaults guestContainerInfo];
    NSDictionary *hxEnv = [hxInfo[@"envProfile"] isKindOfClass:[NSDictionary class]] ? hxInfo[@"envProfile"] : nil;
    if ([hxEnv[@"isolateKeychain"] isKindOfClass:[NSNumber class]] && ![hxEnv[@"isolateKeychain"] boolValue]) {
        NSLog(@"[LC] keychain isolation disabled by slot env (isolate_keychain=false)");
        return;
    }
    const char *homePath = getenv("HOME");
    containerId = homePath ? [NSString stringWithUTF8String:homePath].lastPathComponent : nil;

    NSDictionary* infoDict = [NSUserDefaults guestContainerInfo];
    id groupValue = infoDict[@"keychainGroupId"];
    int keychainGroupId = [groupValue respondsToSelector:@selector(intValue)] ? [groupValue intValue] : 0;
    NSString* groupId = [LCSharedUtils teamIdentifier];
    lcAccessGroupIsShared = (keychainGroupId == 0);
    if (keychainGroupId == 0) {
        accessGroup = [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared", groupId];
    } else {
        accessGroup = [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared.%d", groupId, keychainGroupId];
    }

    if (groupId.length == 0) {
        NSLog(@"[LC] keychain isolation: team identifier is unavailable, access group = %@", accessGroup);
    }
    if (!groupValue) {
        NSLog(@"[LC] keychain isolation: container %@ has no keychainGroupId, falling back to shared group 0", containerId);
    }
    if (containerId.length == 0) {
        NSLog(@"[LC] keychain isolation: container id is empty, per-container tag cannot be applied");
    }

    // check if the keychain access group is available
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: @"NonExistentKey",
        (__bridge id)kSecAttrService: @"NonExistentService",
        (__bridge id)kSecAttrAccessGroup: accessGroup,
        (__bridge id)kSecReturnData: @NO
    };

    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL);
    if (status == errSecMissingEntitlement) {
        // Previously hooks were skipped entirely here, leaving the guest with the unrestricted keychain.
        // Keep hooks installed and isolate by the container tag instead.
        lcEnforceAccessGroup = NO;
        NSLog(@"[LC] keychain isolation: access group %@ is not entitled (errSecMissingEntitlement); hooks installed, isolating by container tag %@ only", accessGroup, containerId);
    } else {
        lcEnforceAccessGroup = YES;
        NSLog(@"[LC] keychain isolation: container %@ keychainGroupId=%d accessGroup=%@ probeStatus=%d shared=%d", containerId, keychainGroupId, accessGroup, (int)status, (int)lcAccessGroupIsShared);
    }

    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemAdd, new_SecItemAdd, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemCopyMatching, new_SecItemCopyMatching, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemUpdate, new_SecItemUpdate, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemDelete, new_SecItemDelete, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateRandomKey, new_SecKeyCreateRandomKey, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateWithData, new_SecKeyCreateWithData, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyGeneratePair, new_SecKeyGeneratePair, nil);
}
