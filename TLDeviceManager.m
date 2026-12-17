#import "TLDeviceManager.h"
#import "TLFlashCapability.h"
#import "TLConstants.h"
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <string.h>

/**
 * TLDeviceManager
 *
 * Manages the camera device and LED control for TrollLEDs.
 * Handles initialization, stream setup, and property setting for flashlight LEDs.
 */

@implementation TLDeviceManager

@synthesize currentError = _currentError;

/**
 * Ensures resources are cleaned up when the object is deallocated.
 * Automatically releases the camera device stream if still initialized.
 */
- (void)dealloc {
    // Ensure resources are cleaned up when the object is deallocated
    if (initialized) {
        [self releaseStream];
    }
}

/**
 * Initializes the camera device vendor.
 * Loads the required framework (CMCapture or Celestial) and obtains the vendor instance.
 * Sets currentError if initialization fails.
 */
- (void)initVendor {
    void *cmCaptureHandle = dlopen("/System/Library/PrivateFrameworks/CMCapture.framework/CMCapture", RTLD_NOW);
    if (!cmCaptureHandle) {
        void *celestialHandle = dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_NOW);
        if (!celestialHandle) {
            _currentError = @"Failed to load camera framework. Your device may not be supported.";
            return;
        }
    }

    BWFigCaptureDeviceVendorClass = NSClassFromString(@"BWFigCaptureDeviceVendor");
    if (!BWFigCaptureDeviceVendorClass) {
        _currentError = @"Camera device vendor class not found. This iOS version may not be supported.";
        return;
    }

    if ([BWFigCaptureDeviceVendorClass respondsToSelector:@selector(sharedCaptureDeviceVendor)])
        vendor = [BWFigCaptureDeviceVendorClass sharedCaptureDeviceVendor];
    else if ([BWFigCaptureDeviceVendorClass respondsToSelector:@selector(sharedInstance)])
        vendor = [BWFigCaptureDeviceVendorClass sharedInstance];

    if (!vendor) {
        _currentError = @"Failed to obtain camera device vendor. The camera may be in use by another app.";
        return;
    }

    pid = getpid();
}

static NSString *const kTLSegmentedUnavailableError =
    @"This device uses adaptive True Tone flash. Segmented LED control is not available in this "
    @"version of TrollLEDs yet.";

- (void)applyFlashAPI:(TLFlashAPI)api {
    flashAPI = api;
    legacyLEDs = (api == TLFlashAPILegacyDual);

    if (api == TLFlashAPISegmentedAdaptive && !TLFlashSegmentedControlIsAvailable())
        _currentError = kTLSegmentedUnavailableError;
    else if ([_currentError isEqualToString:kTLSegmentedUnavailableError])
        _currentError = nil;
}

/**
 * Symbol-based classification on the active ISP (see TLFlashCapability). Refined again after the flashlight stream
 * is created, because the stream property surface is what TrollLEDs actually uses.
 */
- (void)checkType {
    [self applyFlashAPI:TLDetectFlashAPI()];
}

- (BOOL)streamExposesTorchManualParameters {
    if (streamRef && streamCopyProperty) {
        CFTypeRef value = NULL;
        OSStatus status =
            streamCopyProperty((CMBaseObjectRef)streamRef, kTLPropertyTorchManualParameters, kCFAllocatorDefault, &value);
        if (value)
            CFRelease(value);
        if (status == 0)
            return YES;
    }
    if (device) {
        id manual = [self getProperty:kTLPropertyTorchManualParameters];
        if ([manual isKindOfClass:[NSDictionary class]])
            return YES;
    }
    return NO;
}

- (void)refineFlashAPIWithStream {
    if (!initialized)
        return;

    // H16 still exposes TorchManualParameters GET, but that path is remapped in firmware.
    if (flashAPI == TLFlashAPISegmentedAdaptive)
        return;

    // GET can fail even when SET of TorchManualParameters works. Only promote, never demote to legacy.
    if ([self streamExposesTorchManualParameters]) {
        NSLog(@"TrollLEDs: flashlight stream exposes TorchManualParameters; using quad-manual API");
        [self applyFlashAPI:TLFlashAPIQuadManual];
    }
}

- (TLFlashAPI)flashAPI {
    return flashAPI;
}

/**
 * Sets up the camera device stream for LED control.
 * This is the main initialization method that establishes connection to the camera device.
 *
 * @return YES if setup was successful, NO if it failed (with currentError set)
 *
 * The method handles multiple iOS versions and API variations, trying different
 * selectors based on what's available. Properly cleans up resources on failure.
 */
- (BOOL)setupStream {
    if (initialized)
        return YES;

    // Clear any previous errors
    _currentError = nil;

    if (!vendor && !BWFigCaptureDeviceVendorClass) {
        _currentError = @"Device vendor not initialized. Please restart the app.";
        return NO;
    }

    NSString *clientDescription = @"TrollLEDs application";
    if ([BWFigCaptureDeviceVendorClass
            respondsToSelector:@selector
            (copyDefaultVideoDeviceWithStealingBehavior:forPID:clientIDOut:withDeviceAvailabilityChangedHandler:)] &&
        ([BWFigCaptureDeviceVendorClass
             respondsToSelector:@selector(copyStreamForFlashlightWithPosition:deviceType:forDevice:)] ||
         [BWFigCaptureDeviceVendorClass respondsToSelector:@selector(copyStreamWithPosition:deviceType:forDevice:)])) {
        deviceRef = [BWFigCaptureDeviceVendorClass copyDefaultVideoDeviceWithStealingBehavior:1
                                                                                       forPID:pid
                                                                                  clientIDOut:&client
                                                         withDeviceAvailabilityChangedHandler:NULL];
        if (!deviceRef) {
            _currentError = @"Failed to access camera device. The camera may be in use by another app.";
            return NO;
        }

        if ([BWFigCaptureDeviceVendorClass
                respondsToSelector:@selector(copyStreamForFlashlightWithPosition:deviceType:forDevice:)])
            streamRef = [BWFigCaptureDeviceVendorClass copyStreamForFlashlightWithPosition:1
                                                                                deviceType:2
                                                                                 forDevice:deviceRef];
        else if ([BWFigCaptureDeviceVendorClass
                     respondsToSelector:@selector(copyStreamWithPosition:deviceType:forDevice:)])
            streamRef = [BWFigCaptureDeviceVendorClass copyStreamWithPosition:1 deviceType:2 forDevice:deviceRef];
        else {
            _currentError = @"This iOS version does not expose a compatible flashlight stream API.";
            [self releaseStream];
            return NO;
        }

        if (!streamRef) {
            _currentError = @"Failed to create flashlight stream. Your device may not have controllable LEDs.";
            [self releaseStream];
            return NO;
        }
    } else {
        SEL auditTokenRegistrationSelector =
            NSSelectorFromString(@"registerClientWithAuditToken:clientDescription:clientPriority:"
                                 @"canStealFromClientsWithSamePriority:deviceSharingWithOtherClientsAllowed:"
                                 @"clientType:deviceAvailabilityChangedHandler:");
        if ([vendor respondsToSelector:auditTokenRegistrationSelector]) {
            audit_token_t auditToken;
            mach_msg_type_number_t auditTokenCount = TASK_AUDIT_TOKEN_COUNT;
            kern_return_t taskInfoStatus =
                task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&auditToken, &auditTokenCount);
            if (taskInfoStatus != KERN_SUCCESS) {
                _currentError =
                    [NSString stringWithFormat:@"Failed to obtain process audit token (error %d).", taskInfoStatus];
                return NO;
            }

            NSMethodSignature *signature = [vendor methodSignatureForSelector:auditTokenRegistrationSelector];
            if (!signature || signature.numberOfArguments != 9 || signature.methodReturnLength != sizeof(client)) {
                _currentError = @"Unsupported audit-token camera client registration API.";
                return NO;
            }

            const char *auditTokenType = [signature getArgumentTypeAtIndex:2];
            if (!auditTokenType) {
                _currentError = @"Unsupported audit-token argument in camera client registration API.";
                return NO;
            }
            NSUInteger auditTokenArgumentSize = 0;
            NSGetSizeAndAlignment(auditTokenType, &auditTokenArgumentSize, NULL);
            const char *unqualifiedAuditTokenType = auditTokenType;
            while (strchr("rnNoORV", *unqualifiedAuditTokenType))
                unqualifiedAuditTokenType++;

            NSInvocation *invocation = [NSInvocation invocationWithMethodSignature:signature];
            invocation.selector = auditTokenRegistrationSelector;
            invocation.target = vendor;
            if (auditTokenArgumentSize == sizeof(auditToken)) {
                [invocation setArgument:&auditToken atIndex:2];
            } else if (auditTokenArgumentSize == sizeof(&auditToken) && unqualifiedAuditTokenType[0] == '^') {
                audit_token_t *auditTokenPointer = &auditToken;
                [invocation setArgument:&auditTokenPointer atIndex:2];
            } else {
                _currentError = @"Unsupported audit-token argument in camera client registration API.";
                return NO;
            }

            [invocation setArgument:&clientDescription atIndex:3];
            int clientPriority = 1;
            [invocation setArgument:&clientPriority atIndex:4];
            BOOL canStealFromSamePriority = NO;
            [invocation setArgument:&canStealFromSamePriority atIndex:5];
            BOOL deviceSharingAllowed = YES;
            [invocation setArgument:&deviceSharingAllowed atIndex:6];
            int clientType = 1;
            [invocation setArgument:&clientType atIndex:7];
            id availabilityHandler = nil;
            [invocation setArgument:&availabilityHandler atIndex:8];
            [invocation invoke];
            [invocation getReturnValue:&client];
        } else if ([vendor respondsToSelector:@selector
                    (registerClientWithPID:
                         clientDescription:clientPriority:canStealFromClientsWithSamePriority
                                          :deviceSharingWithOtherClientsAllowed:clientType
                                          :deviceAvailabilityChangedHandler:)])
            client = [vendor registerClientWithPID:pid
                                   clientDescription:clientDescription
                                      clientPriority:1
                 canStealFromClientsWithSamePriority:NO
                deviceSharingWithOtherClientsAllowed:YES
                                         clientType:1
                    deviceAvailabilityChangedHandler:NULL];
        else if ([vendor respondsToSelector:@selector
                    (registerClientWithPID:
                         clientDescription:clientPriority:canStealFromClientsWithSamePriority
                                          :deviceSharingWithOtherClientsAllowed:deviceAvailabilityChangedHandler:)])
            client = [vendor registerClientWithPID:pid
                                   clientDescription:clientDescription
                                      clientPriority:1
                 canStealFromClientsWithSamePriority:NO
                deviceSharingWithOtherClientsAllowed:YES
                    deviceAvailabilityChangedHandler:NULL];
        else if ([vendor respondsToSelector:@selector
                         (registerClientWithPID:
                              clientDescription:stealingBehavior:deviceSharingWithOtherClientsAllowed
                                               :deviceAvailabilityChangedHandler:)])
            client = [vendor registerClientWithPID:pid
                                   clientDescription:clientDescription
                                    stealingBehavior:1
                deviceSharingWithOtherClientsAllowed:YES
                    deviceAvailabilityChangedHandler:NULL];
        else if ([vendor respondsToSelector:@selector(registerClientWithPID:
                                                           stealingBehavior:deviceSharingWithOtherClientsAllowed
                                                                           :deviceAvailabilityChangedHandler:)])
            client = [vendor registerClientWithPID:pid
                                    stealingBehavior:1
                deviceSharingWithOtherClientsAllowed:YES
                    deviceAvailabilityChangedHandler:NULL];
        else {
            _currentError = @"Unsupported iOS version. Cannot register camera client.";
            return NO;
        }

        if (client == 0) {
            _currentError = @"Failed to register as camera client. Try closing other camera apps.";
            return NO;
        }

        int error = 0;
        if ([vendor respondsToSelector:@selector(copyDeviceForClient:informClientWhenDeviceAvailableAgain:error:)])
            device = [vendor copyDeviceForClient:client informClientWhenDeviceAvailableAgain:NO error:&error];
        else if ([vendor respondsToSelector:@selector(copyDeviceForClient:error:)])
            device = [vendor copyDeviceForClient:client error:&error];
        else if ([vendor respondsToSelector:@selector(copyDeviceForClient:)]) {
            deviceRef = [vendor copyDeviceForClient:client];
            if (!deviceRef) {
                _currentError = @"Failed to obtain camera device. The camera may be locked by another app.";
                return NO;
            }

            SEL selector = @selector(copyStreamForFlashlightWithPosition:deviceType:forDevice:);
            NSMethodSignature *signature = [vendor methodSignatureForSelector:selector];
            if (![vendor respondsToSelector:selector] || !signature) {
                _currentError = @"This iOS version does not expose a compatible flashlight stream API.";
                [self releaseStream];
                return NO;
            }
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:signature];
            inv.selector = selector;
            inv.target = vendor;
            int position = 1;
            [inv setArgument:&position atIndex:2];
            int deviceType = 2;
            [inv setArgument:&deviceType atIndex:3];
            [inv setArgument:&deviceRef atIndex:4];
            [inv invoke];
            [inv getReturnValue:&streamRef];

            if (!streamRef) {
                _currentError = @"Failed to create flashlight stream. Your device may not support LED control.";
                [self releaseStream];
                return NO;
            }
        } else {
            _currentError = @"Cannot access camera device on this iOS version.";
            return NO;
        }

        // Check if device was obtained successfully for non-deviceRef path
        if (!device && !deviceRef) {
            _currentError =
                error != 0
                    ? [NSString
                          stringWithFormat:@"Failed to get camera device (error code: %d). Try restarting the app.",
                                           error]
                    : @"Failed to get camera device. The camera may be in use.";
            return NO;
        }
    }

    if (streamRef) {
        @try {
            if (@available(iOS 11.0, *)) {
                const CMBaseVTable *vtable = CMBaseObjectGetVTable((CMBaseObjectRef)streamRef);
                if (vtable && vtable->baseClass) {
                    streamSetProperty = vtable->baseClass->setProperty;
                    streamCopyProperty = vtable->baseClass->copyProperty;
                }
            } else {
                const CMBaseVTable_iOS10 *vtable =
                    (const CMBaseVTable_iOS10 *)CMBaseObjectGetVTable((CMBaseObjectRef)streamRef);
                if (vtable && vtable->baseClass) {
                    streamSetProperty = vtable->baseClass->setProperty;
                    streamCopyProperty = vtable->baseClass->copyProperty;
                }
            }

            if (!streamSetProperty) {
                _currentError = @"Failed to obtain stream property setter. Device may not support this feature.";
                [self releaseStream];
                return NO;
            }
        } @catch (NSException *exception) {
            _currentError = [NSString stringWithFormat:@"Exception while setting up stream: %@", exception.reason];
            [self releaseStream];
            return NO;
        }
    } else if (device) {
        int streamError = 0;
        if ([vendor respondsToSelector:@selector(copyStreamFromDevice:position:deviceType:deviceClientPriority:allowsStreamControlLoss:error:)])
            stream = [vendor copyStreamFromDevice:device
                                         position:1
                                       deviceType:2
                             deviceClientPriority:1
                          allowsStreamControlLoss:NO
                                            error:&streamError];
        else if ([vendor respondsToSelector:@selector(copyStreamForFlashlightWithPosition:deviceType:forDevice:)])
            stream = [vendor copyStreamForFlashlightWithPosition:1 deviceType:2 forDevice:device];
        else {
            _currentError = @"This iOS version does not expose a compatible flashlight stream API.";
            [self releaseStream];
            return NO;
        }
        if (!stream) {
            _currentError =
                streamError != 0
                    ? [NSString stringWithFormat:@"Failed to create flashlight stream (error code: %d).", streamError]
                    : @"Failed to create flashlight stream. Your device may not support LED control.";
            [self releaseStream];
            return NO;
        }
    }

    if (!streamSetProperty && !stream) {
        _currentError = @"Could not initialize LED control. Your device may not be supported.";
        [self releaseStream];
        return NO;
    }

    initialized = YES;
    [self refineFlashAPIWithStream];
    return YES;
}

/**
 * Releases the camera device stream and cleans up all resources.
 * Should be called when the app no longer needs to control the LEDs,
 * allowing other apps (like Camera) to use the device.
 *
 * Uses exception handling to ensure cleanup continues even if errors occur.
 * Safely releases Core Foundation objects with NULL checks.
 */
- (void)releaseStream {
    if (device || deviceRef) {
        @try {
            if (device &&
                [vendor respondsToSelector:@selector(takeBackDevice:forClient:informClientWhenDeviceAvailableAgain:)])
                [vendor takeBackDevice:device forClient:client informClientWhenDeviceAvailableAgain:NO];
            else if ([vendor respondsToSelector:@selector(takeBackFlashlightDevice:forPID:)] && deviceRef)
                [vendor takeBackFlashlightDevice:deviceRef forPID:pid];
            else if ([vendor respondsToSelector:@selector(takeBackDevice:forClient:)] && deviceRef)
                [vendor takeBackDevice:deviceRef forClient:client];
            else if ([BWFigCaptureDeviceVendorClass
                         respondsToSelector:@selector
                         (takeBackVideoDevice:forPID:requestDeviceWhenAvailableAgain:informOtherClients:)] &&
                     deviceRef)
                [BWFigCaptureDeviceVendorClass takeBackVideoDevice:deviceRef
                                                            forPID:pid
                                   requestDeviceWhenAvailableAgain:NO
                                                informOtherClients:YES];
        } @catch (NSException *exception) {
            NSLog(@"TrollLEDs: Exception while releasing device: %@", exception.reason);
        }
    }

    // Safely release Core Foundation objects
    if (deviceRef) {
        CFRelease(deviceRef);
        deviceRef = NULL;
    }
    if (streamRef) {
        CFRelease(streamRef);
        streamRef = NULL;
    }

    // Clear all state
    streamSetProperty = NULL;
    streamCopyProperty = NULL;
    device = nil;
    stream = nil;
    client = 0;
    initialized = NO;
}

/**
 * Returns whether the device uses legacy LED control (dual-LEDs).
 *
 * @return YES if device uses legacy LED API, NO for modern quad-LED API
 */
- (BOOL)isLegacyLEDs {
    return legacyLEDs;
}

- (BOOL)isSegmentedLEDs {
    return flashAPI == TLFlashAPISegmentedAdaptive;
}

/**
 * Returns whether the device stream is currently initialized.
 * When initialized, the app has exclusive control over the LEDs.
 *
 * @return YES if stream is initialized, NO otherwise
 */
- (BOOL)isInitialized {
    return initialized;
}

/**
 * Gets a property value from the camera device.
 * Can only retrieve properties when the device stream is active (initialized).
 *
 * @param property Core Foundation string key for the property to get
 * @return The property value, or nil if not available or an error occurred
 *
 * Note: This only works when the device is locked (stream is initialized).
 * If the device is not locked, returns nil.
 */
- (id)getProperty:(CFStringRef)property {
    if (!property) {
        NSLog(@"TrollLEDs: Attempted to get property with nil property key");
        return nil;
    }

    if (!initialized) {
        NSLog(@"TrollLEDs: Cannot get property - stream not initialized");
        return nil;
    }

    @try {
        if (device) {
            int error = 0;
            id value = [device getProperty:property error:&error];
            if (error != 0) {
                NSLog(@"TrollLEDs: Error getting property (error code: %d)", error);
                return nil;
            }
            return value;
        } else {
            NSLog(@"TrollLEDs: Device object not available for property reading");
            return nil;
        }
    } @catch (NSException *exception) {
        NSLog(@"TrollLEDs: Exception while getting property: %@", exception.reason);
        return nil;
    }
}

/**
 * Sets a property on the camera device stream.
 * Used to control LED levels and behavior.
 *
 * @param property Core Foundation string key for the property to set
 * @param value The value to set for the property
 *
 * Handles both object-based and function pointer-based stream property setting.
 * Includes error handling to prevent crashes from invalid parameters.
 */
- (void)setSegmentedLEDCenter:(int)center corners:(int)corners sides:(int)sides {
    int c = MIN(MAX(center, 0), kTLQuadLEDMaxLevel);
    int corner = MIN(MAX(corners, 0), kTLQuadLEDMaxLevel);
    int side = MIN(MAX(sides, 0), kTLQuadLEDMaxLevel);
    int sum = c + corner + side;
    if (sum > kTLSegmentedTorchLevelSumMax) {
        c = (c * kTLSegmentedTorchLevelSumMax) / sum;
        corner = (corner * kTLSegmentedTorchLevelSumMax) / sum;
        side = (side * kTLSegmentedTorchLevelSumMax) / sum;
    }

    NSDictionary *params;
    if (c == 0 && corner == 0 && side == 0) {
        params = @{
            @"SegmentLEDSignature" : @0,
            @"SegmentLEDMode" : @0,
            @"SegmentLEDGroups" : @0,
            @"SegmentLEDLevels" : @[],
            @"SegmentLEDBitmasks" : @[]
        };
    } else {
        params = @{
            @"SegmentLEDSignature" : @0,
            @"SegmentLEDMode" : @0,
            @"SegmentLEDGroups" : @3,
            @"SegmentLEDLevels" : @[ @(c), @(corner), @(side) ],
            @"SegmentLEDBitmasks" : @[
                @(kTLSegmentLEDCenterMask), @(kTLSegmentLEDCornerMask), @(kTLSegmentLEDSideMask)
            ]
        };
    }

    [self setProperty:kTLPropertyTorchSegmentParameters value:params];
}

- (void)setProperty:(CFStringRef)property value:(id)value {
    if (!property || !value) {
        NSLog(@"TrollLEDs: Attempted to set property with nil property or value");
        return;
    }

    @try {
        if (stream) {
            [stream setProperty:property value:value];
        } else if (streamRef && streamSetProperty) {
            streamSetProperty((CMBaseObjectRef)streamRef, property, (__bridge CFTypeRef)value);
        } else {
            NSLog(@"TrollLEDs: Cannot set property - stream not initialized");
        }
    } @catch (NSException *exception) {
        NSLog(@"TrollLEDs: Exception while setting property: %@", exception.reason);
    }
}

@end
